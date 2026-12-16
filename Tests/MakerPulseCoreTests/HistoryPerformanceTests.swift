import CSQLite
import Foundation
import XCTest
@testable import MakerPulseCore

final class HistoryPerformanceTests: XCTestCase {
    func testActivityRangeIncludesOnlyOnePredecessorFromTheRequestedEntity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try Storage(url: root.appendingPathComponent("samples.sqlite"))
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 300)
        let samples = [0, 60, 120, 180].map { offset in
            Sample(date: start.addingTimeInterval(Double(offset)), counts: Counts(likes: offset))
        }
        for sample in samples.reversed() {
            let other = Sample(date: sample.date.addingTimeInterval(30), counts: Counts(likes: 700))
            try await storage.commit(LibraryState(), samples: ["model:a": sample, "model:b": other])
        }
        let atBoundary = try await storage.activityHistory(entity: "model:a", since: samples[2].date)
        let between = try await storage.activityHistory(entity: "model:a", since: samples[2].date.addingTimeInterval(1))
        let before = try await storage.activityHistory(entity: "model:a", since: start.addingTimeInterval(-1))
        let after = try await storage.activityHistory(entity: "model:a", since: start.addingTimeInterval(200))
        let missing = try await storage.activityHistory(entity: "model:c", since: start)
        XCTAssertEqual(atBoundary, Array(samples[1...]))
        XCTAssertEqual(between, Array(samples[2...]))
        XCTAssertEqual(before, samples)
        XCTAssertEqual(after, [samples[3]])
        XCTAssertTrue(missing.isEmpty)
    }

    func testLegacyBaselineCacheExpiresWithoutWritesDuringImportOrRead() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("samples.sqlite")
        let storage = try Storage(url: url)
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        try withRawLibrary(url) { db in
            let setup = """
                INSERT INTO daily_baselines VALUES ('model:a','likes',1,'UTC',1,x'7B7D');
                INSERT INTO daily_baselines VALUES ('model:a','likes',\(now.timeIntervalSince1970),'UTC',\(now.timeIntervalSince1970),x'7B7D');
                CREATE TRIGGER reject_cache_writes BEFORE INSERT ON daily_baselines
                BEGIN SELECT RAISE(ABORT, 'unexpected cache write'); END;
                """
            XCTAssertEqual(sqlite3_exec(db, setup, nil, nil, nil), SQLITE_OK)
        }
        let sample = Sample(date: now, counts: Counts(likes: 8))
        try await storage.commit(LibraryState(), samples: ["model:a": sample])
        let baseline = try await storage.dailyBaseline(entity: "model:a", metric: .likes, now: now)
        XCTAssertEqual(baseline, sample)
        try withRawLibrary(url) { db in
            var query: OpaquePointer?
            defer { sqlite3_finalize(query) }
            XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT day_start FROM daily_baselines", -1, &query, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(query), SQLITE_ROW)
            XCTAssertEqual(sqlite3_column_double(query, 0), now.timeIntervalSince1970)
            XCTAssertEqual(sqlite3_step(query), SQLITE_DONE)
        }
    }

    func testDailyIndexUsesLocalMidnightAndFirstRealValueForEachMetric() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-02T04:30:00Z"))
        // Local day is 25 hours long. Both observations fall on Nov 1 in New York.
        let start = calendar.startOfDay(for: now)
        let first = Sample(date: start, counts: Counts(likes: 0))
        let second = Sample(date: start.addingTimeInterval(24 * 3600), counts: Counts(likes: 1, downloads: 4))
        let earlier = Sample(date: start.addingTimeInterval(-1), counts: Counts(likes: 10))
        let future = Sample(date: now.addingTimeInterval(1), counts: Counts(prints: 2))
        let input = [second, future, earlier, first]
        let profile = Sample(date: now, counts: Counts(followers: 9))
        let local = DailyBaselineIndex.build(profile: [profile], models: ["a": input, "b": []], now: now, calendar: calendar)
        XCTAssertEqual(local["profile"], [.followers: profile])
        XCTAssertEqual(local["model:a"], [.likes: first, .downloads: second])
        XCTAssertEqual(local["model:b"], [:])
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let utc = DailyBaselineIndex.build(profile: [], models: ["a": input], now: now, calendar: calendar)
        XCTAssertEqual(utc["model:a"], [.likes: second, .downloads: second])
    }

    func testBatchNetChangePreservesSparseValuesDuplicatesAndPerMetricConflicts() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let interval = DateInterval(start: start, duration: 600)
        let mid = start.addingTimeInterval(100)
        let first = Sample(date: start, counts: Counts(likes: 8, downloads: 2, prints: 0, boosts: 3, followers: 5))
        let next = Sample(date: mid, counts: Counts(likes: 6, collections: 2, followers: 5))
        let conflict = Sample(date: mid, counts: Counts(likes: 7, downloads: 4))
        let final = Sample(date: interval.end, counts: Counts(likes: 10, prints: 0, collections: 8, followers: 4))
        let future = Sample(date: interval.end.addingTimeInterval(1), counts: Counts(boosts: 100))
        let samples = [first, next, conflict, next, final, future]
        let changes = ProfilePerformance.netChanges(samples: samples, interval: interval)
        XCTAssertEqual(changes, ProfilePerformance.netChanges(samples: samples.reversed(), interval: interval))
        XCTAssertEqual(changes.count, Metric.allCases.count)
        XCTAssertEqual(changes[.likes]?.unavailableReason, "Conflicting observations at the same time")
        XCTAssertEqual(changes[.downloads]?.value, 2)
        XCTAssertEqual(changes[.downloads]?.comparisonEnd, mid)
        XCTAssertEqual(changes[.prints]?.value, 0)
        XCTAssertEqual(changes[.boosts]?.observations, 1)
        XCTAssertNil(changes[.boosts]?.value)
        XCTAssertEqual(changes[.collections]?.value, 6)
        XCTAssertEqual(changes[.collections]?.comparisonStart, mid)
        let followers = try XCTUnwrap(changes[.followers])
        XCTAssertEqual(followers.value, -1)
        XCTAssertFalse(followers.isPartial)
        XCTAssertEqual(followers.largestGap, 500)
        XCTAssertEqual(followers.observations, 3)
    }
}
