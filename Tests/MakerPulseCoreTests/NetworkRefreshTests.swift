import XCTest
@testable import MakerPulseCore

private actor RefreshTransport: HTTPTransport {
    private let respond: @Sendable (_ type: Int, _ offset: Int, _ index: Int) throws -> HTTPResult
    private(set) var offsets: [Int: [Int]] = [:]
    private(set) var times: [ContinuousClock.Instant] = []

    init(_ respond: @escaping @Sendable (Int, Int, Int) throws -> HTTPResult) { self.respond = respond }

    func send(_ request: URLRequest) throws -> HTTPResult {
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ key: String) -> Int {
            Int(query.first(where: { $0.name == key })?.value ?? "") ?? 0
        }
        let type = value("type"), offset = value("offset")
        offsets[type, default: []].append(offset)
        times.append(.now)
        return try respond(type, offset, times.count)
    }
}

private func page(_ text: String) -> HTTPResult { HTTPResult(data: Data(text.utf8), status: 200) }

private func inboxPage(_ ids: [Int], total: Int? = nil) throws -> HTTPResult {
    let formatter = ISO8601DateFormatter()
    let hits: [[String: Any]] = ids.map { id in
        ["id": id, "createTime": formatter.string(from: Date(timeIntervalSince1970: 1_700_000_000 + Double(id)))]
    }
    return HTTPResult(data: try JSONSerialization.data(withJSONObject: ["hits": hits, "total": total ?? ids.count]), status: 200)
}

final class NetworkRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testShortModelPagesWithoutTotalRequireTerminalPage() async throws {
        let transport = RefreshTransport { _, offset, _ in
            switch offset {
            case 0: return page(#"{"hits":[{"id":1,"title":"Model A"}]}"#)
            case 1: return page(#"{"hits":[{"id":2,"title":"Model B"}]}"#)
            default: return page(#"{"hits":[]}"#)
            }
        }
        let models = try await MakerWorldAPI(transport: transport, minimumInterval: 0).models(userID: "42")
        let offsets = await transport.offsets[0]
        XCTAssertEqual(models.map(\.id), ["1", "2"])
        XCTAssertEqual(offsets, [0, 1, 2])
    }

    func testNullTotalRequiresEmptyTerminalPageForModelsAndFollowers() async throws {
        for models in [true, false] {
            let transport = RefreshTransport { _, offset, _ in
                if offset == 2 { return page(#"{"hits":[],"total":null}"#) }
                return page(#"{"hits":[{"id":\#(offset + 1),"uid":\#(offset + 1),"title":"Model"}],"total":null}"#)
            }
            let api = MakerWorldAPI(transport: transport, minimumInterval: 0)
            let ids = models ? try await api.models(userID: "42").map(\.id)
                             : try await api.followers(userID: "42").map(\.id)
            let offsets = await transport.offsets[0]
            XCTAssertEqual(ids, ["1", "2"])
            XCTAssertEqual(offsets, [0, 1, 2])
        }
    }

    func testChangingMalformedAndContradictoryModelTotalsAreNotSnapshots() async throws {
        for (first, second) in [(2, 3), (3, 2), (0, 1)] {
            let transport = RefreshTransport { _, offset, _ in
                page(#"{"hits":[{"id":\#(offset + 1),"title":"A"}],"total":\#(offset == 0 ? first : second)}"#)
            }
            do {
                _ = try await MakerWorldAPI(transport: transport, minimumInterval: 0).models(userID: "42")
                XCTFail("An inconsistent count cannot replace the saved collection")
            } catch PulseError.incomplete { }
        }
        for value in ["false", "-1", "1.25", #""invalid""#] {
            let body = Data(#"{"hits":[],"total":\#(value)}"#.utf8)
            XCTAssertThrowsError(try APIParser.models(body))
            XCTAssertThrowsError(try APIParser.followers(body))
        }
    }

    func testLastRateLimitedGETAndNonRetriedPOSTDelayNextRequest() async throws {
        for post in [false, true] {
            let attempts = post ? 1 : 4
            let transport = RefreshTransport { _, _, index in
                if index <= attempts {
                    return HTTPResult(data: Data(), status: 429, headers: ["retry-after": index == attempts ? "0.05" : "0"])
                }
                return page(#"{"uid":42,"handle":"sample","fanCount":0}"#)
            }
            let api = MakerWorldAPI(transport: transport, minimumInterval: 0)
            do {
                if post { try await api.sendEmailCode(email: "fixture@example.invalid") }
                else { _ = try await api.models(userID: "42") }
                XCTFail("Rate limit must be reported")
            } catch PulseError.http(429) { }
            _ = try await api.profile(userID: "42")
            let times = await transport.times
            XCTAssertEqual(times.count, attempts + 1)
            if times.count == attempts + 1 {
                XCTAssertGreaterThanOrEqual(times[attempts - 1].duration(to: times[attempts]), .milliseconds(45))
            }
        }
    }

    private func fetch(_ transport: RefreshTransport, state: LibraryState, after seconds: Double = 0,
                       forceFull: Bool = false) async throws -> InboxBatch {
        let api = MakerWorldAPI(transport: transport, minimumInterval: 0)
        await api.useSession("unit-test-session")
        return try await api.inboxBatch(known: state.account?.inboxCheckpoints,
                                        forceFull: forceFull, at: now.addingTimeInterval(seconds))
    }

    private func inbox(_ ids: [Int]) -> RefreshTransport {
        RefreshTransport { type, offset, _ in
            if type != 1 { return try inboxPage([]) }
            return try inboxPage(Array(ids.dropFirst(offset).prefix(50)), total: ids.count)
        }
    }

    func testCommittedOrderedInboxUsesOverlapAcrossRestartAndReconcilesHourly() async throws {
        var state = LibraryState()
        let ids = Array((1...120).reversed())
        let first = inbox(ids)
        let baseline = try await fetch(first, state: state)
        let fullOffsets = await first.offsets[1]
        XCTAssertEqual(fullOffsets, [0, 50, 100])
        XCTAssertTrue(AccountAnalytics.ingestInbox(baseline, into: &state, at: now).isEmpty)
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))

        let same = inbox(ids)
        let unchanged = try await fetch(same, state: state, after: 600)
        let calls = await same.times.count
        XCTAssertEqual(calls, 6, "One page per category is enough for stable ordered feeds")
        XCTAssertTrue(AccountAnalytics.ingestInbox(unchanged, into: &state, at: now.addingTimeInterval(600)).isEmpty)
        XCTAssertEqual(state.account?.events.count, 120)

        let updated = Array((1...160).reversed())
        let more = inbox(updated)
        let delta = try await fetch(more, state: state, after: 1200)
        let incrementalOffsets = await more.offsets[1]
        XCTAssertEqual(incrementalOffsets, [0, 50], "40 arrivals plus the 25-ID overlap span two pages")
        let alerts = AccountAnalytics.ingestInbox(delta, into: &state, at: now.addingTimeInterval(1200))
        XCTAssertEqual(alerts.count, 40)
        XCTAssertEqual(state.account?.events.count, 160)

        // A backfill outside the overlap replaces one older entry without
        // changing the total. A forced or hourly full scan must find it.
        var backfilled = updated
        backfilled[125] = 0
        for (delay, forced) in [(1800.0, true), (3600.0, false)] {
            var copy = state
            let history = inbox(backfilled)
            let full = try await fetch(history, state: copy, after: delay, forceFull: forced)
            let offsets = await history.offsets[1]
            XCTAssertEqual(offsets, [0, 50, 100, 150])
            let caught = AccountAnalytics.ingestInbox(full, into: &copy, at: now.addingTimeInterval(delay))
            XCTAssertEqual(caught.map(\.id), ["remote:0"])
        }
    }

    func testReorderedShrinkingAndMissingTimestampInboxesFallBackToFullScan() async throws {
        var state = LibraryState()
        let ids = Array((1...110).reversed())
        let first = try await fetch(inbox(ids), state: state)
        AccountAnalytics.ingestInbox(first, into: &state, at: now)
        var reordered = ids
        reordered.swapAt(38, 39)
        for incoming in [reordered, Array(ids.dropLast()), [110, 109, 108, 106] + Array(ids.dropFirst(5)) + [0]] {
            let transport = inbox(incoming)
            let result = try await fetch(transport, state: state, after: 60)
            XCTAssertEqual(result.categories[1]?.events.count, incoming.count)
            let offsets = await transport.offsets[1]
            XCTAssertEqual(offsets, [0, 50, 100])
        }
        let unordered = try await fetch(inbox(reordered), state: state, after: 60)
        AccountAnalytics.ingestInbox(unordered, into: &state, at: now.addingTimeInterval(60))
        let next = try await fetch(inbox(ids), state: state, after: 120)
        XCTAssertEqual(next.categories[1]?.events.count, 110, "A bad prior order cannot be used as an anchor")
        let unknown = AccountEvent(id: "missing", kind: .comment, title: "Comment", detail: "")
        XCTAssertFalse(InboxHead.newestFirst([unknown]))
    }

    func testFailureOnSecondPageDoesNotAdvanceThatCategoryOrReplayItsBaseline() async throws {
        var state = LibraryState()
        let first = RefreshTransport { type, offset, _ in
            if type == 1 { return try inboxPage([1]) }
            if type == 2 { return try inboxPage([10 + offset], total: offset == 0 ? 2 : 3) }
            return try inboxPage([])
        }
        let partial = try await fetch(first, state: state)
        XCTAssertEqual(partial.failures.count, 1)
        XCTAssertNil(partial.categories[2])
        XCTAssertTrue(AccountAnalytics.ingestInbox(partial, into: &state, at: now).isEmpty)
        XCTAssertEqual(state.account?.seenEventIDs, ["1"])
        XCTAssertNil(state.account?.lastEventSync)
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        let repaired = RefreshTransport { type, _, _ in
            try inboxPage(type == 1 ? [2, 1] : type == 2 ? [11, 10] : [])
        }
        let recovered = try await fetch(repaired, state: state, after: 600)
        let alerts = AccountAnalytics.ingestInbox(recovered, into: &state, at: now.addingTimeInterval(600))
        XCTAssertEqual(alerts.map(\.id), ["remote:2"])
        XCTAssertEqual(Set(state.activity.filter(\.isRead).map(\.id)), ["remote:1", "remote:10", "remote:11"])
        XCTAssertEqual(state.account?.lastEventSync, now.addingTimeInterval(600))
    }

    func testSharedIDInRecoveringCategoryDoesNotSilenceAnEstablishedFeed() async throws {
        var state = LibraryState()
        let first = RefreshTransport { type, _, _ in
            type == 1 ? page(#"{"missing":[]}"#) : try inboxPage([])
        }
        let partial = try await fetch(first, state: state)
        AccountAnalytics.ingestInbox(partial, into: &state, at: now)
        let next = RefreshTransport { type, _, _ in
            try inboxPage(type == 1 ? [12, 11] : type == 2 ? [12] : [])
        }
        let recovered = try await fetch(next, state: state, after: 60)
        let alerts = AccountAnalytics.ingestInbox(recovered, into: &state, at: now.addingTimeInterval(60))
        XCTAssertEqual(alerts.map(\.id), ["remote:12"])
        XCTAssertEqual(alerts.first?.presentation?.kind, .model)
        XCTAssertEqual(state.activity.filter(\.isRead).map(\.id), ["remote:11"])
        XCTAssertEqual(state.activity.count, 2)
        XCTAssertTrue(AccountAnalytics.ingestInbox(recovered, into: &state, at: now.addingTimeInterval(120)).isEmpty)
    }

    func testUpgradeKeepsPreviouslyImportedCategoriesLiveEvenIfFirstRefreshIsPartial() async throws {
        var state = LibraryState()
        state.account = AccountState()
        state.account?.eventsImported = true
        state.account?.lastEventSync = now
        let failed = RefreshTransport { type, _, _ in
            type == 2 ? page(#"{"missing":[]}"#) : try inboxPage(type == 1 ? [41] : [])
        }
        let batch = try await fetch(failed, state: state, after: 60)
        let first = AccountAnalytics.ingestInbox(batch, into: &state, at: now.addingTimeInterval(60))
        XCTAssertEqual(first.map(\.id), ["remote:41"])
        XCTAssertEqual(state.account?.lastEventSync, now)
        let next = RefreshTransport { type, _, _ in try inboxPage(type == 2 ? [42] : []) }
        let recovered = try await fetch(next, state: state, after: 120)
        let alerts = AccountAnalytics.ingestInbox(recovered, into: &state, at: now.addingTimeInterval(120))
        XCTAssertEqual(alerts.map(\.id), ["remote:42"])
        XCTAssertEqual(state.account?.seenEventIDs, ["41", "42"])
    }

    func testNetworkLossDefersOtherCategoriesAndKeepsTheCompletedPage() async throws {
        var state = LibraryState()
        let transport = RefreshTransport { type, _, _ in
            guard type == 1 else { throw URLError(.notConnectedToInternet) }
            return try inboxPage([101])
        }
        let result = try await fetch(transport, state: state)
        let calls = await transport.times.count
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(AccountAnalytics.ingestInbox(result, into: &state, at: now).isEmpty)
        XCTAssertEqual(state.account?.inboxCheckpoints?.imported, [1])
        XCTAssertEqual(state.account?.seenEventIDs, ["101"])
        XCTAssertNil(state.account?.lastEventSync)
    }

    func testTotalFailureAndAuthenticationFailureDoNotProduceBatches() async throws {
        for status in [400, 401] {
            let transport = RefreshTransport { _, _, _ in HTTPResult(data: Data(), status: status) }
            do {
                _ = try await fetch(transport, state: LibraryState())
                XCTFail("A failed refresh must not appear successful")
            } catch PulseError.authentication {
                XCTAssertEqual(status, 401)
            } catch PulseError.http(400) {
                XCTAssertEqual(status, 400)
            }
            let calls = await transport.times.count
            XCTAssertEqual(calls, status == 401 ? 1 : 6)
        }
    }
}
