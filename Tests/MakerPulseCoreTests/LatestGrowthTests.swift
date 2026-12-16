import XCTest
@testable import MakerPulseCore

final class LatestGrowthTests: XCTestCase {
    private let midnight = Date(timeIntervalSince1970: 1_800_057_600)
    private let calendar = CreatorPeriod.calendar
    private func design(_ likes: Int) -> Design {
        Design(id: "7", title: "Conveyor", counts: Counts(likes: likes))
    }

    func testMidnightGainSurvivesBothCardSelectorsWithoutInventingPeriodGrowth() throws {
        let boundary = calendar.startOfDay(for: midnight)
        let before = boundary.addingTimeInterval(-300), after = boundary.addingTimeInterval(300)
        var recency = ModelCheckRecency()
        recency.recordSuccessful([design(100)], at: before)
        recency.recordSuccessful([design(101)], at: after)
        let fresh = try XCTUnwrap(recency.increases["7"])
        let history = [Sample(date: before, counts: design(100).counts), Sample(date: after, counts: design(101).counts)]
        let item = try XCTUnwrap(ModelActivity.ranked(designs: [design(101)], samples: ["7": history],
                                                       events: [], window: .today, now: after, calendar: calendar).first)
        XCTAssertNil(item.deltas[.likes])
        XCTAssertEqual(ModelActivity.badgeMetrics(for: item.deltas, fresh: fresh), [.likes])
        let dashboard = ModelBadgeCopy(metric: .likes, delta: item.deltas[.likes], period: "Today", fresh: fresh[.likes])
        XCTAssertEqual(dashboard.latestOnly, "+1 like since last check")
        XCTAssertTrue(dashboard.accessibility.contains("comparison unavailable"))
        XCTAssertTrue(dashboard.accessibility.contains("+1 like since last comparable check"))
        let today = DayGrowth.evaluate(metric: .likes, baseline: history.last, current: design(101).counts, now: after, calendar: calendar)
        let delta = try XCTUnwrap(today.value)
        XCTAssertEqual(delta, 0)
        XCTAssertEqual(ModelActivity.badgeMetrics(for: [.likes: delta], increasesOnly: true, fresh: fresh), [.likes])
        let models = ModelBadgeCopy(metric: .likes, delta: delta, period: "Today", fresh: fresh[.likes])
        XCTAssertEqual(models.latestOnly, dashboard.latestOnly)
        XCTAssertTrue(models.accessibility.contains("0 likes"))
    }

    func testRecoveryToBaselineShowsLatestOnlyUntilUnchangedCheck() throws {
        var recency = ModelCheckRecency()
        for (index, count) in [10, 8, 10].enumerated() {
            recency.recordSuccessful([design(count)], at: midnight.addingTimeInterval(Double(index * 600)))
        }
        let fresh = try XCTUnwrap(recency.increases["7"])
        for increasesOnly in [true, false] {
            XCTAssertEqual(ModelActivity.badgeMetrics(for: [.likes: 0], increasesOnly: increasesOnly, fresh: fresh), [.likes])
        }
        let copy = ModelBadgeCopy(metric: .likes, delta: 0, period: "24 hours", fresh: fresh[.likes])
        XCTAssertEqual(copy.latestOnly, "+2 likes since last check")
        XCTAssertTrue(copy.accessibility.contains("24 hours: 0 likes"))
        recency.recordSuccessful([design(10)], at: midnight.addingTimeInterval(1800))
        XCTAssertTrue(ModelActivity.badgeMetrics(for: [.likes: 0], fresh: recency.increases["7"] ?? [:]).isEmpty)
    }

    func testLatestOnlyMetricsMixWithPeriodGainsAndDoNotDuplicateExistingBadges() {
        let gain = LatestMetricIncrease(delta: 1, checkedAt: midnight, previousCheckAt: midnight.addingTimeInterval(-600))
        let zero = LatestMetricIncrease(delta: 0, checkedAt: midnight, previousCheckAt: midnight.addingTimeInterval(-600))
        let badges = ModelActivity.badgeMetrics(for: [.prints: 8, .likes: 0, .downloads: 3],
                                                fresh: [.prints: gain, .likes: gain, .collections: gain, .boosts: zero])
        XCTAssertEqual(badges, [.prints, .likes, .downloads, .collections])
        XCTAssertNil(ModelBadgeCopy(metric: .prints, delta: 8, period: "Today", fresh: gain).latestOnly)
        XCTAssertNil(ModelBadgeCopy(metric: .likes, delta: nil, period: "Today", fresh: zero).latestOnly)
        XCTAssertEqual(ModelBadgeCopy(metric: .collections, delta: nil, period: "7 days", fresh: gain).latestOnly, "+1 save since last check")
    }
}
