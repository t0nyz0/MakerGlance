import XCTest
@testable import MakerPulseCore

final class RewardReliabilityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func pending() -> LibraryState {
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 100), transactions: [], into: &state, at: start)
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 101), transactions: [], into: &state, at: start.addingTimeInterval(10))
        return state
    }

    private func reward(_ id: String, at seconds: Double) -> RewardTransaction {
        RewardTransaction(id: id, type: "award", date: start.addingTimeInterval(seconds),
                          regularChange: 0, exclusiveChange: 1, reason: "Sample reward \(id)")
    }

    func testDismissedEvictedReadAndDisabledRewardsStopRetriesAndAlerts() throws {
        let waiting = pending()
        let soon = start.addingTimeInterval(310)
        XCTAssertFalse(RewardLedger.shouldRetry(in: waiting, at: soon.addingTimeInterval(-1)))
        XCTAssertTrue(RewardLedger.shouldRetry(in: waiting, at: soon))
        for action in ["dismissed", "evicted", "read", "disabled"] {
            var state = waiting
            switch action {
            case "dismissed":
                state.dismissedActivityIDs = [state.activity[0].id]
                state.activity.removeAll()
            case "evicted": state.activity.removeAll()
            case "read": ActivityAlerts.markRead(in: &state)
            default: state.account?.preferences.balanceNotifications.remove(.exclusivePoints)
            }
            XCTAssertFalse(RewardLedger.shouldRetry(in: state, at: soon), action)
            XCTAssertNil(RewardLedger.nextNotificationDate(in: state, at: soon), action)
            state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
            let alerts = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 101), transactions: [],
                                                       into: &state, at: start.addingTimeInterval(2000))
            XCTAssertTrue(alerts.isEmpty, action)
            XCTAssertEqual(state.account?.rewardChanges?.first?.notificationIssued, true, action)
            XCTAssertFalse(RewardLedger.shouldRetry(in: state, at: start.addingTimeInterval(2600)), action)
            XCTAssertTrue(RewardLedger.issueDueNotifications(in: &state, at: start.addingTimeInterval(8000)).isEmpty)
        }
    }

    func testLocalDeadlineFiresOnceBetweenDailyPollsAndLateBackfillStaysQuiet() throws {
        var state = pending()
        let deadline = start.addingTimeInterval(1810)
        XCTAssertEqual(RewardLedger.nextNotificationDate(in: state, at: start.addingTimeInterval(10)), deadline)
        XCTAssertTrue(RewardLedger.issueDueNotifications(in: &state, at: deadline.addingTimeInterval(-1)).isEmpty)
        XCTAssertFalse(RewardLedger.shouldRetry(in: state, at: deadline))
        let alerts = RewardLedger.issueDueNotifications(in: &state, at: deadline)
        XCTAssertEqual(alerts.map(\.id), state.activity.map(\.id))
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(state.account?.lastTransactionSync, start.addingTimeInterval(10))
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertNil(RewardLedger.nextNotificationDate(in: state, at: deadline))
        XCTAssertTrue(RewardLedger.issueDueNotifications(in: &state, at: deadline).isEmpty)
        let daily = start.addingTimeInterval(86425)
        let backfill = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 101),
            transactions: [reward("backfill", at: 8)], into: &state, at: daily)
        XCTAssertTrue(backfill.isEmpty)
        XCTAssertEqual(state.account?.rewardChanges?.first?.matchedIDs, ["backfill"])
        XCTAssertTrue(state.activity[0].detail.contains("Sample reward backfill"))
    }

    func testSleepBeyondOneDayNeverReplaysAnOldAlert() {
        var state = pending()
        let wake = start.addingTimeInterval(86411)
        XCTAssertNil(RewardLedger.nextNotificationDate(in: state, at: wake))
        XCTAssertFalse(RewardLedger.shouldRetry(in: state, at: wake))
        XCTAssertTrue(RewardLedger.issueDueNotifications(in: &state, at: wake).isEmpty)
        XCTAssertEqual(state.account?.rewardChanges?.first?.notificationIssued, true)
    }

    func testQuietRepairRetainsAJustMatchedNoticeForImmediateDelivery() throws {
        var state = pending()
        let now = start.addingTimeInterval(30)
        var row = reward("posted", at: 5)
        row.firstObservedAt = now
        state.account?.transactions = [row]
        RewardLedger.repair(&state)
        let next = try XCTUnwrap(RewardLedger.nextNotificationDate(in: state, at: now))
        XCTAssertLessThanOrEqual(next, now)
        XCTAssertFalse(RewardLedger.shouldRetry(in: state, at: now))
        let alerts = RewardLedger.issueDueNotifications(in: &state, at: now)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertTrue(alerts.first?.detail.contains("Sample reward posted") == true)
        XCTAssertNil(RewardLedger.nextNotificationDate(in: state, at: now))
    }

    func testStaggeredDeadlinesDoNotConsumeNewerChanges() {
        var state = pending()
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 102), transactions: [],
                                           into: &state, at: start.addingTimeInterval(300))
        let first = start.addingTimeInterval(1810), second = start.addingTimeInterval(2100)
        XCTAssertEqual(RewardLedger.issueDueNotifications(in: &state, at: first).map(\.date), [start.addingTimeInterval(10)])
        XCTAssertEqual(RewardLedger.nextNotificationDate(in: state, at: first), second)
        XCTAssertEqual(RewardLedger.issueDueNotifications(in: &state, at: second).map(\.date), [start.addingTimeInterval(300)])
        XCTAssertNil(RewardLedger.nextNotificationDate(in: state, at: second))
    }

    func testIndexedMatchesHonorCreationTimeAndRetainLedgerOrder() {
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 100), transactions: [], into: &state, at: start)
        var last = reward("last", at: 3)
        last.createdAt = start.addingTimeInterval(10)
        var late = reward("late", at: 5)
        late.createdAt = start.addingTimeInterval(11)
        var earlier = reward("earlier", at: 20)
        earlier.createdAt = start.addingTimeInterval(1)
        let alerts = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 102),
            transactions: [reward("outside", at: 0), last, earlier, late], into: &state, at: start.addingTimeInterval(10))
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(state.account?.rewardChanges?.first?.matchedIDs, ["earlier", "last"])
    }

    func testEnrichmentPreservesOriginalThenFirstEventThenFollowerPrecedence() throws {
        var state = pending()
        state.models = [Design(id: "m", title: "Saved design", counts: Counts())]
        state.followers = [Follower(id: "user", name: "Follower", handle: "known", avatar: "fallback")]
        state.account?.events = ["First", "Second"].map {
            AccountEvent(id: $0, kind: .comment, title: "", detail: "",
                         presentation: ActivityPresentation(actorID: "user", actorName: $0))
        }
        var row = reward("incoming", at: 5)
        row.modelID = "m"
        row.presentation = ActivityPresentation(actorID: "user", actorAvatar: "original")
        let alerts = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 101), transactions: [row],
                                                    into: &state, at: start.addingTimeInterval(20))
        let media = try XCTUnwrap(alerts.first?.presentation)
        XCTAssertEqual(media.modelTitle, "Saved design")
        XCTAssertEqual(media.actorName, "First")
        XCTAssertEqual(media.actorHandle, "known")
        XCTAssertEqual(media.actorAvatar, "original")
    }

    func testOnlyCarriedForwardBalancesAreOlderObservations() throws {
        var state = LibraryState()
        let wallet = start.addingTimeInterval(2)
        let initial = RewardBalance(regularPoints: 2, cashAvailable: 5, currency: "USD")
        _ = AccountAnalytics.ingestRewards(initial, transactions: [], into: &state, at: start, metricObservedAt: [.cashAvailable: wallet])
        let fresh = try XCTUnwrap(state.account)
        XCTAssertFalse(fresh.isOlderObservation(.regularPoints))
        XCTAssertFalse(fresh.isOlderObservation(.cashAvailable))
        _ = AccountAnalytics.ingestRewards(RewardBalance(regularPoints: 2), transactions: [],
                                           into: &state, at: start.addingTimeInterval(30))
        let partial = try XCTUnwrap(state.account)
        XCTAssertEqual(partial.balanceDates[.cashAvailable], wallet)
        XCTAssertTrue(partial.isOlderObservation(.cashAvailable))
        XCTAssertFalse(partial.isOlderObservation(.regularPoints))
        XCTAssertFalse(partial.isOlderObservation(.cashPending))
    }

    func testMonetaryValuesRequireAnEntireDecimalString() throws {
        for invalid in ["1,234.56", "17.03USD", "12.34.56", "1e+", "1e", "1 2", "NaN", ""] {
            let data = Data("{\"canRedeemAmount\":\"\(invalid)\",\"currency\":\"USD\"}".utf8)
            XCTAssertThrowsError(try AccountParser.cashProgress(data, into: RewardBalance()), invalid)
        }
        let good = Data(#"{"totalRegularPoint":" -0.001 ","totalExclusivePoint":"1.25e2"}"#.utf8)
        let points = try AccountParser.points(good)
        XCTAssertEqual(points.regularPoints, Decimal(string: "-0.001"))
        XCTAssertEqual(points.exclusivePoints, 125)
        XCTAssertThrowsError(try AccountParser.points(Data(#"{"totalRegularPoint":"2USD","totalExclusivePoint":1}"#.utf8)))
        XCTAssertThrowsError(try AccountParser.wallet(Data(#"{"currency":"USD","remainingToTransfer":"1,234.56","pendingIncome":5}"#.utf8), into: RewardBalance()))
        XCTAssertThrowsError(try AccountParser.transactions(Data(#"{"hits":[{"type":"award","pointChangeRegular":"5.0pt","pointChange":5}]}"#.utf8)))
        XCTAssertThrowsError(try WalletParser.transactions(Data(#"{"hits":[{"id":"entry","source":1,"status":2,"amount":"5.0USD","currency":"USD"}]}"#.utf8)))
    }

    func testMalformedPageTotalsAndBlankEventIdentitiesCannotAdvanceCheckpoints() throws {
        for invalid in ["-1", "1.5", "true", "\"1message\"", "9223372036854775808"] {
            let data = Data("{\"hits\":[],\"total\":\(invalid)}".utf8)
            XCTAssertThrowsError(try AccountParser.events(data), invalid)
            XCTAssertThrowsError(try AccountParser.transactions(data), invalid)
        }
        XCTAssertThrowsError(try AccountParser.events(Data(#"{"hits":[{"id":"   "}]}"#.utf8)))
        XCTAssertNil(try AccountParser.events(Data(#"{"hits":[]}"#.utf8)).total)
        XCTAssertEqual(try AccountParser.events(Data(#"{"hits":[],"total":"42"}"#.utf8)).total, 42)
    }
}
