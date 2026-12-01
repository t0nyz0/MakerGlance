import XCTest
@testable import MakerPulseCore

final class WalletTests: XCTestCase {
    let before = Date(timeIntervalSince1970: 1_700_000_000)
    func row(id: String = "entry-1", status: Int = 2, currency: String = "USD", amount: Decimal = 5) -> WalletTransaction {
        WalletTransaction(id: id, date: before.addingTimeInterval(1), amount: amount, currency: currency, status: status, source: 1, detailTransactionID: nil, exclusivePoints: 100)
    }
    func testActualWalletSchemaAndSeparateSummaryAmounts() throws {
        let data = Data(#"{"hits":[{"id":"entry-1","source":1,"status":2,"date":"2026-10-21T00:00:00Z","amount":"5.012345","currency":"USD","incomeDetail":{"exclusivePoint":100}}],"total":1}"#.utf8)
        let entry = try WalletParser.transactions(data).items[0]
        XCTAssertEqual(entry.amount, Decimal(string: "5.012345")); XCTAssertTrue(entry.reason.contains("100 points"))
        let summary = try AccountParser.wallet(Data(#"{"currency":"USD","remainingToTransfer":5,"pendingIncome":2,"totalIncome":12,"transferred":4,"withdrawing":1}"#.utf8), into: RewardBalance())
        XCTAssertEqual(summary.cashIncome, 12); XCTAssertEqual(summary.cashTransferred, 4); XCTAssertEqual(summary.cashWithdrawing, 1)
        XCTAssertEqual(summary.cashAvailable, 5); XCTAssertEqual(summary.cashPending, 2)
        XCTAssertThrowsError(try WalletParser.transactions(Data(#"{"hits":[{"source":1,"amount":5}]}"#.utf8)))
    }
    func testWalletBaselineQuietAndRestartDoesNotRepeatChanges() throws {
        var state = LibraryState()
        let balance = RewardBalance(cashAvailable: 0, cashPending: 0, currency: "USD")
        XCTAssertTrue(AccountAnalytics.ingestRewards(balance, transactions: [], walletTransactions: [], into: &state, at: before).isEmpty)
        let pending = RewardBalance(cashAvailable: 0, cashPending: 5, currency: "USD")
        let alerts = AccountAnalytics.ingestRewards(pending, transactions: [], walletTransactions: [row()], into: &state, at: before.addingTimeInterval(2))
        XCTAssertEqual(alerts.count, 1); XCTAssertTrue(alerts[0].detail.contains("wallet entry entry-1"))
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertTrue(AccountAnalytics.ingestRewards(pending, transactions: [], walletTransactions: [row()], into: &state, at: before.addingTimeInterval(3)).isEmpty)
    }
    func testWalletReasonUsesBothWalletObservationBoundaries() throws {
        let previousWalletDate = before.addingTimeInterval(2)
        let currentPointsDate = before.addingTimeInterval(10)
        let currentWalletDate = before.addingTimeInterval(12)
        let ledgerDate = before.addingTimeInterval(14)
        let initial = RewardBalance(regularPoints: 5, cashPending: 0, currency: "USD")
        let changed = RewardBalance(regularPoints: 10, cashPending: 5, currency: "USD")
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(initial, transactions: nil, walletTransactions: [], into: &state,
                                           at: before, metricObservedAt: [.cashPending: previousWalletDate])
        var alreadyPosted = row(id: "before-wallet-summary")
        alreadyPosted.date = before.addingTimeInterval(1)
        var postedWhileFetching = row(id: "during-wallet-fetch")
        postedWhileFetching.date = before.addingTimeInterval(11)
        var postedAfterSummary = row(id: "after-wallet-summary")
        postedAfterSummary.date = before.addingTimeInterval(13)
        let alerts = AccountAnalytics.ingestRewards(changed, transactions: nil,
            walletTransactions: [alreadyPosted, postedWhileFetching, postedAfterSummary], into: &state,
            at: currentPointsDate, ledgerObservedAt: ledgerDate, metricObservedAt: [.cashPending: currentWalletDate])
        let alert = try XCTUnwrap(alerts.first)
        XCTAssertTrue(alert.detail.contains("wallet entry during-wallet-fetch"), alert.detail)
        XCTAssertFalse(alert.detail.contains("before-wallet-summary"))
        XCTAssertFalse(alert.detail.contains("after-wallet-summary"))
        XCTAssertEqual(alert.date, currentWalletDate)
        XCTAssertEqual(state.account?.balanceDates[.cashPending], currentWalletDate)
        XCTAssertEqual(state.account?.balanceDates[.regularPoints], currentPointsDate)
        XCTAssertEqual(state.account?.balance?.date, currentPointsDate)
    }
    func testPendingCompletionExplainsBothBalanceDirectionsByStableEntry() {
        let pending = row(), completed = row(status: 1)
        for (metric, delta) in [(RewardMetric.cashPending, Decimal(-5)), (.cashAvailable, Decimal(5))] {
            let reason = WalletAnalytics.reconciledReason(metric: metric, delta: delta, currency: "USD", previous: [pending], current: [completed], observedBefore: before.addingTimeInterval(2), now: before.addingTimeInterval(3))
            XCTAssertTrue(reason.contains("entry-1")); XCTAssertTrue(reason.contains("Pending → Completed"))
        }
    }
    func testNoGuessForWrongCurrencyUnknownTimingOrUnmatchedCashEstimate() {
        for (metric, delta, entry) in [(RewardMetric.cashAvailable, Decimal(5), row(status: 1, currency: "EUR")), (.cashAvailable, Decimal(6), row(status: 1)), (.cashEstimate, Decimal(5), row(status: 1))] {
            let reason = WalletAnalytics.reconciledReason(metric: metric, delta: delta, currency: "USD", previous: [], current: [entry], observedBefore: before, now: before.addingTimeInterval(3))
            XCTAssertTrue(reason.contains("Reason unavailable"))
        }
        let reason = WalletAnalytics.reconciledReason(metric: .cashAvailable, delta: 5, currency: "USD", previous: [], current: [row(status: 1)], observedBefore: before.addingTimeInterval(2), now: before.addingTimeInterval(3))
        XCTAssertTrue(reason.contains("Reason unavailable"))
    }
    func testCancellationAndPartialFeedFailurePreserveHistoryWithoutFalseReasons() {
        let canceled = row(status: 3)
        XCTAssertTrue(WalletAnalytics.reconciledReason(metric: .cashPending, delta: -5, currency: "USD", previous: [row()], current: [canceled], observedBefore: before, now: before.addingTimeInterval(3)).contains("Canceled / refunded"))
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(RewardBalance(cashPending: 5, currency: "USD"), transactions: [], walletTransactions: [row()], into: &state, at: before)
        let alerts = AccountAnalytics.ingestRewards(RewardBalance(cashPending: 4, currency: "USD"), transactions: nil, into: &state, at: before.addingTimeInterval(2))
        XCTAssertEqual(state.account?.walletTransactions?.count, 1); XCTAssertTrue(alerts[0].detail.contains("Reason unavailable"))
    }
    func testPartialWalletCurrencyChangeDoesNotRelabelSavedAmounts() throws {
        let initial = RewardBalance(cashEstimate: 4, cashAvailable: 10, cashPending: 20, currency: "USD")
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(initial, transactions: nil, into: &state, at: before)

        let sameCurrency = try AccountParser.wallet(Data(#"{"currency":"USD","remainingToTransfer":10}"#.utf8), into: RewardBalance())
        _ = AccountAnalytics.ingestRewards(sameCurrency, transactions: nil, into: &state, at: before.addingTimeInterval(1))
        XCTAssertEqual(state.account?.balance?.balance.cashPending, 20)
        XCTAssertEqual(state.account?.balanceDates[.cashPending], before)

        let newCurrency = try AccountParser.wallet(Data(#"{"currency":"EUR","remainingToTransfer":12}"#.utf8), into: RewardBalance())
        let alerts = AccountAnalytics.ingestRewards(newCurrency, transactions: nil, into: &state, at: before.addingTimeInterval(2))
        let merged = try XCTUnwrap(state.account?.balance?.balance)
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertEqual(merged.cashAvailable, 12)
        XCTAssertEqual(merged.currency(for: .cashAvailable), "EUR")
        XCTAssertNil(merged.cashPending)
        XCTAssertNil(state.account?.balanceDates[.cashPending])
        XCTAssertEqual(merged.cashEstimate, 4)
        XCTAssertEqual(merged.currency(for: .cashEstimate), "USD")
    }
}
