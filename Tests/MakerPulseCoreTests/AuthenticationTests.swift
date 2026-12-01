import XCTest
@testable import MakerPulseCore

private actor SessionSpy: SessionBackend, SessionStorage {
    var calls: [String] = []
    let userID: String
    let rejectValidation: Bool
    let rejectStorage: Bool
    init(userID: String = "42", rejectValidation: Bool = false, rejectStorage: Bool = false) {
        self.userID = userID; self.rejectValidation = rejectValidation; self.rejectStorage = rejectStorage
    }
    func validate(token: String) throws -> Profile {
        calls.append("validate")
        if rejectValidation { throw PulseError.authentication }
        return Profile(id: userID, name: "Test", handle: "example", counts: Counts())
    }
    func saveSession(_ token: String) throws {
        calls.append("save")
        if rejectStorage { throw PulseError.database("Synthetic storage failure") }
    }
    func useSession(_ token: String?) { calls.append("activate") }
    func stage(_ value: ConnectionStage) { calls.append(value.rawValue) }
}

private actor PausedInboxTransport: HTTPTransport {
    private var started: CheckedContinuation<Void, Never>?
    private var responseGate: CheckedContinuation<Void, Never>?
    private(set) var requests = 0

    func send(_ request: URLRequest) async throws -> HTTPResult {
        requests += 1
        if requests == 1 {
            await withCheckedContinuation { continuation in
                responseGate = continuation
                started?.resume()
                started = nil
            }
        }
        return HTTPResult(data: Data(#"{"hits":[],"total":0}"#.utf8), status: 200)
    }

    func waitForFirstRequest() async {
        if requests == 0 { await withCheckedContinuation { started = $0 } }
    }

    func releaseResponse() {
        responseGate?.resume()
        responseGate = nil
    }
}

final class AuthenticationTests: XCTestCase {
    func testOpaqueTokensAndPastedPrefixes() throws {
        for input in ["unit-test-session", "  unit-test-session\n", "Bearer unit-test-session", "token=\"unit-test-session\"", "'Bearer unit-test-session'"] {
            XCTAssertEqual(try SessionInput.normalize(input), "unit-test-session")
        }
        for input in ["", " \n", "Cookie: token=x; other=y", "abc\ndef", "abc def", "abc\u{0}def"] {
            XCTAssertThrowsError(try SessionInput.normalize(input))
        }
    }
    func testValidatesAndStoresBeforeActivatingWithImmediateProgress() async throws {
        let spy = SessionSpy()
        _ = try await SessionConnection.connect(raw: "Bearer unit-test-session", expectedUserID: "42",
            backend: spy, storage: spy, progress: { await spy.stage($0) })
        let calls = await spy.calls
        XCTAssertEqual(calls, ["validating", "validate", "saving", "save", "activate", "connected"])
    }
    func testRejectedOrWrongAccountNeverSavesOrActivates() async {
        for spy in [SessionSpy(rejectValidation: true), SessionSpy(userID: "other")] {
            do { _ = try await SessionConnection.connect(raw: "unit-test-session", expectedUserID: "42", backend: spy, storage: spy); XCTFail("Should reject") } catch {}
            let calls = await spy.calls
            XCTAssertEqual(calls, ["validate"])
        }
    }
    func testStorageFailureNeverActivatesSession() async {
        let spy = SessionSpy(rejectStorage: true)
        do { _ = try await SessionConnection.connect(raw: "unit-test-session", expectedUserID: "42", backend: spy, storage: spy); XCTFail("Should reject") } catch {}
        let calls = await spy.calls
        XCTAssertEqual(calls, ["validate", "save"])
    }
    func testFailedOwnerBindingCannotSaveOrActivateAValidatedToken() async {
        let spy = SessionSpy()
        do {
            _ = try await SessionConnection.connect(raw: "unit-test-session", expectedUserID: "",
                backend: spy, storage: spy, prepareOwner: { _ in throw PulseError.accountMismatch })
            XCTFail("Conflicting local ownership must reject the token")
        } catch {
            XCTAssertEqual(error.localizedDescription, PulseError.accountMismatch.localizedDescription)
        }
        let calls = await spy.calls
        XCTAssertEqual(calls, ["validate"])
    }
    func testDisconnectInvalidatesInFlightInboxAndStopsFurtherRequests() async {
        let transport = PausedInboxTransport()
        let api = MakerWorldAPI(transport: transport, minimumInterval: 0)
        await api.useSession("unit-test-session")
        let fetch = Task { try await api.accountEvents() }
        await transport.waitForFirstRequest()
        await api.useSession(nil)
        await transport.releaseResponse()
        do {
            _ = try await fetch.value
            XCTFail("The response from the disconnected session must be discarded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests, 1)
    }
    func testFirstConnectionIdentifiesTheAccountButRejectsInvalidServerIDs() async throws {
        let spy = SessionSpy()
        let profile = try await SessionConnection.connect(raw: "unit-test-session", expectedUserID: "", backend: spy, storage: spy)
        XCTAssertEqual(profile.id, "42")
        let invalid = SessionSpy(userID: "invalid-id")
        do { _ = try await SessionConnection.connect(raw: "unit-test-session", expectedUserID: "", backend: invalid, storage: invalid); XCTFail("Must reject unsupported identity") } catch {}
        let calls = await invalid.calls; XCTAssertEqual(calls, ["validate"])
    }
    func testSchemaDiagnosticsContainFieldNamesWithoutPrivateValues() {
        let report = SchemaDiagnostics.describe(Data(#"{"total":2,"hits":[{"id":"private-transaction","reason":"private-reason","pointChangeExclusive":7123.456}]}"#.utf8))
        XCTAssertTrue(report.contains("pointChangeExclusive"))
        for privateValue in ["private-transaction", "private-reason", "7123.456"] { XCTAssertFalse(report.contains(privateValue)) }
    }
}
