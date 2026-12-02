import Foundation
import XCTest
@testable import MakerPulseCore

final class ModelBadgeCopyTests: XCTestCase {
    private func fresh(_ delta: Int) -> LatestMetricIncrease {
        LatestMetricIncrease(delta: delta, checkedAt: Date(timeIntervalSince1970: 900), previousCheckAt: Date(timeIntervalSince1970: 0))
    }

    func testTodayAndLatestDeltaAreSeparate() {
        let copy = ModelBadgeCopy(metric: .likes, delta: 17, period: ModelActivityWindow.today.title, fresh: fresh(4))
        XCTAssertEqual(copy.scopedTotal, "+17 likes today")
        XCTAssertEqual(copy.latest, "+4 since last check")
        XCTAssertEqual(copy.compactLatest, "+4 last check")
        XCTAssertEqual(copy.accessibility, "Today: +17 likes. +4 since last comparable check.")
    }

    func testEveryReportingPeriodIsLabeledAccurately() {
        for period in [ModelActivityWindow.day, .week] {
            let copy = ModelBadgeCopy(metric: .collections, delta: 48, period: period.title, fresh: fresh(8))
            XCTAssertEqual(copy.scopedTotal, "+48 saves · \(period.title)")
            XCTAssertEqual(copy.latest, "+8 since last check")
            XCTAssertFalse(copy.accessibility.contains("Today"))
        }
    }

    func testUnchangedOrInvalidLatestResultUsesOnlyTheTotal() {
        for latest in [nil, fresh(0), fresh(-1)] {
            let copy = ModelBadgeCopy(metric: .boosts, delta: -1, period: "Today", fresh: latest)
            XCTAssertEqual(copy.total, "\((-1).formatted()) boost")
            XCTAssertNil(copy.latest)
            XCTAssertNil(copy.compactLatest)
            XCTAssertEqual(copy.accessibility, "Today: \((-1).formatted()) boost.")
        }
    }

    func testLatestPositiveCheckDoesNotAlterNegativeWindowTotal() {
        let copy = ModelBadgeCopy(metric: .prints, delta: -3, period: "24 hours", fresh: fresh(1))
        XCTAssertEqual(copy.scopedTotal, "\((-3).formatted()) prints · 24 hours")
        XCTAssertEqual(copy.latest, "+1 since last check")
    }

    func testTwoToneTextContrast() {
        let white = ThemeRGB(0xFFFFFF)
        for fill in [ThemeColors.freshPillBase, ThemeColors.freshPill, ThemeColors.printPill] {
            XCTAssertGreaterThanOrEqual(white.contrast(with: fill), 4.5)
        }
        XCTAssertGreaterThan(ThemeColors.freshPill.luminance, ThemeColors.freshPillBase.luminance)
    }
}
