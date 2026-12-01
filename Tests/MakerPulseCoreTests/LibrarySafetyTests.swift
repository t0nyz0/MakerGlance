import CSQLite
import Foundation
import XCTest
@testable import MakerPulseCore

func withRawLibrary(_ url: URL, _ operation: (OpaquePointer) throws -> Void) throws {
    var pointer: OpaquePointer?
    let result = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READWRITE, nil)
    defer { sqlite3_close(pointer) }
    guard result == SQLITE_OK, let pointer else { throw PulseError.database("Cannot open test fixture") }
    try operation(pointer)
}

func seedLibraryState(_ state: LibraryState, in db: OpaquePointer) throws {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let data = try JSONEncoder().encode(state)
    guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO state(id,payload) VALUES(1,?)", -1, &statement, nil) == SQLITE_OK else {
        throw PulseError.database("Cannot prepare test fixture")
    }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let bound = data.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32(data.count), transient) }
    guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_DONE else {
        throw PulseError.database("Cannot save test fixture")
    }
}

@MainActor
private final class WriteTestGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

final class LibrarySafetyTests: XCTestCase {
    func testPreferencesOnlyLibraryCanAdoptOwnerAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("test.sqlite")
        let storage = try Storage(url: url)
        var library = LibraryState()
        var account = AccountState()
        account.preferences.directMessageNotifications = false
        account.preferences.eventNotifications.remove(.comment)
        library.account = account
        try await storage.commit(library)

        let reopened = try Storage(url: url)
        var restored = try await reopened.load()
        let rewardHistory = try await reopened.balanceHistory()
        RewardLedger.repair(&restored, history: rewardHistory)
        AccountAnalytics.repairEventDescriptions(in: &restored)
        try await reopened.commit(restored)
        restored = try await reopened.load()
        XCTAssertEqual(restored.account?.rewardChanges, [])

        let profile = Profile(id: "42", name: "Example", handle: "example", counts: Counts())
        var withRewardHistory = restored
        let start = Date(timeIntervalSince1970: 1)
        withRewardHistory.account?.rewardChanges = [
            RewardChange(activityID: "balance:exclusivePoints:2", metric: .exclusivePoints, delta: 1,
                         start: start, end: start.addingTimeInterval(1))
        ]
        XCTAssertThrowsError(try ProfileSetup.adopt(profile, into: &withRewardHistory)) { error in
            guard case PulseError.accountMismatch = error else { return XCTFail("Unexpected setup error: \(error)") }
        }
        XCTAssertTrue(withRewardHistory.preferences.userID.isEmpty)

        try ProfileSetup.adopt(profile, into: &restored)
        try await reopened.commit(restored)
        let persisted = try await storage.load()
        XCTAssertEqual(persisted.preferences.userID, "42")
        XCTAssertEqual(persisted.account?.preferences, account.preferences)
    }

    func testNewerLibraryIsRejectedOnReadAndCannotBeReplacedBySettingsSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("test.sqlite")
        let storage = try Storage(url: url)
        var newer = LibraryState()
        newer.schema = 3
        newer.preferences.userID = "42"
        newer.activity = [Activity(id: "saved", date: Date(), title: "Saved", detail: "", symbol: "bell")]
        try withRawLibrary(url) { try seedLibraryState(newer, in: $0) }
        var blank = LibraryState()
        blank.preferences.textScalePercent = 125
        for _ in 0..<2 {
            do { _ = try await storage.load(); XCTFail("A newer library must be rejected") }
            catch { XCTAssertTrue(error.localizedDescription.contains("newer MakerGlance")) }
            do { try await storage.commit(blank); XCTFail("No write may replace a newer library") }
            catch { XCTAssertTrue(error.localizedDescription.contains("different format")) }
        }
        // Inspect the raw stored state because the normal reader must reject it.
        try withRawLibrary(url) { db in
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT payload FROM state", -1, &query, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
            let bytes = try XCTUnwrap(sqlite3_column_blob(query, 0))
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 0)))
            let actual = try JSONDecoder().decode(LibraryState.self, from: data)
            XCTAssertEqual(actual.schema, 3)
            XCTAssertEqual(actual.preferences.userID, "42")
            XCTAssertEqual(actual.activity, newer.activity)
        }
    }

    func testSQLiteReadFailureIsNotAnEmptyLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("test.sqlite")
        let storage = try Storage(url: url)
        try withRawLibrary(url) { db in
            // Prepare succeeds; stepping this query triggers an SQLite overflow.
            let sql = "DROP TABLE state; CREATE VIEW state AS SELECT 1 AS id, abs(-9223372036854775808) AS payload"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        do { _ = try await storage.load(); XCTFail("A failed read must not return blank state") }
        catch { XCTAssertTrue(error.localizedDescription.contains("integer overflow"), error.localizedDescription) }
    }

    func testFailedLegacySampleReadDoesNotAdvanceSchema() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("test.sqlite")
        let storage = try Storage(url: url)
        var legacy = LibraryState()
        legacy.schema = 1
        let date = Date()
        legacy.profile = Profile(id: "42", name: "Example", handle: "example", counts: Counts(downloads: 18))
        try await storage.commit(LibraryState(), samples: ["profile": Sample(date: date, counts: Counts(downloads: 17))])
        try withRawLibrary(url) { db in
            try seedLibraryState(legacy, in: db)
            let sql = """
                ALTER TABLE samples RENAME TO original_samples;
                CREATE VIEW samples AS
                SELECT * FROM original_samples UNION ALL SELECT 'profile', 0, abs(-9223372036854775808);
                CREATE TRIGGER update_sample INSTEAD OF UPDATE ON samples BEGIN
                    UPDATE original_samples SET payload=NEW.payload WHERE entity=OLD.entity AND time=OLD.time;
                END
                """
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        do { _ = try await storage.load(); XCTFail("A migration must report a sample read failure") }
        catch { XCTAssertTrue(error.localizedDescription.contains("integer overflow"), error.localizedDescription) }
        try withRawLibrary(url) { db in
            var query: OpaquePointer?
            do {
                defer { sqlite3_finalize(query) }
                let readSchema = "SELECT json_extract(CAST(payload AS TEXT), '$.schema') FROM state"
                XCTAssertEqual(sqlite3_prepare_v2(db, readSchema, -1, &query, nil), SQLITE_OK)
                XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
                XCTAssertEqual(sqlite3_column_int(query, 0), 1)
            }
            let sql = "DROP VIEW samples; ALTER TABLE original_samples RENAME TO samples"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        let migrated = try await storage.load()
        let samples = try await storage.activityHistory(entity: "profile", since: date.addingTimeInterval(-1))
        XCTAssertEqual(migrated.schema, 2)
        XCTAssertEqual(migrated.profile?.counts.apiDownloads, 18)
        XCTAssertNil(migrated.profile?.counts.downloads)
        XCTAssertEqual(samples.first?.counts.apiDownloads, 17)
        XCTAssertNil(samples.first?.counts.downloads)
    }

    func testInboxCategoryDisabledDuringWriteDismissesNewRowWhileRetainingSeenIDs() throws {
        var current = LibraryState()
        let date = Date()
        _ = AccountAnalytics.ingestEvents([], into: &current, at: date)
        var observation = current
        let comment = AccountEvent(id: "comment", kind: .comment, title: "New comment", detail: "", occurredAt: date)
        let model = AccountEvent(id: "model", kind: .model, title: "Model update", detail: "", occurredAt: date)
        XCTAssertEqual(AccountAnalytics.ingestEvents([comment, model], into: &observation, at: date).count, 2)

        current.account?.preferences.eventNotifications.remove(.comment)
        XCTAssertTrue(LocalControls.preserve(from: current, in: &observation))
        XCTAssertEqual(observation.activity.map(\.id), ["remote:model"])
        XCTAssertTrue(try XCTUnwrap(observation.dismissedActivityIDs).contains("remote:comment"))
        XCTAssertTrue(try XCTUnwrap(observation.account).seenEventIDs.contains("comment"))
    }

    @MainActor func testReportWriteWaitsForInboxCommitAndKeepsItsSeenIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try Storage(url: root.appendingPathComponent("test.sqlite"))
        let writes = LibraryWriteQueue()
        let inboxStarted = WriteTestGate(), reportRequested = WriteTestGate(), allowInboxCommit = WriteTestGate()
        var state = LibraryState()
        state.preferences.userID = "42"
        let date = Date()
        _ = AccountAnalytics.ingestEvents([], into: &state, at: date)
        let event = AccountEvent(id: "comment", kind: .comment, title: "New comment", detail: "", occurredAt: date)
        try await storage.commit(state)
        let inbox = Task {
            try await writes.perform {
                var next = state
                let alerts = AccountAnalytics.ingestEvents([event], into: &next, at: date)
                inboxStarted.release()
                await allowInboxCommit.wait()
                try await storage.commit(next)
                state = next
                return alerts.count
            }
        }
        await inboxStarted.wait()
        let report = Task {
            reportRequested.release()
            try await writes.perform {
                var next = state
                next.creatorReport = CreatorReport(scope: .models, period: CreatorPeriod(), fetchedAt: date, rows: [])
                try await storage.commit(next)
                state = next
            }
        }
        await reportRequested.wait()
        allowInboxCommit.release()
        let alerts = try await inbox.value
        try await report.value

        var restored = try await storage.load()
        XCTAssertEqual(alerts, 1)
        XCTAssertNotNil(restored.creatorReport)
        XCTAssertTrue(restored.activity.contains { $0.id == "remote:comment" })
        XCTAssertTrue(AccountAnalytics.ingestEvents([event], into: &restored, at: date).isEmpty)
    }
}
