import Foundation
import XCTest
@testable import MakerPulseCore

final class LedgerBoostAttributionTests: XCTestCase {
    private let model = "sample-design"
    private let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 900)
    private var poll: Date { start.addingTimeInterval(300.75) }
    private var posted: Date { start.addingTimeInterval(100) }
    private var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    private func receipt(_ id: String = "a", offset: TimeInterval = 100) -> RewardTransaction {
        var result = RewardTransaction(id: id, type: "boost_exchange_point", date: start.addingTimeInterval(780),
                                       regularChange: 0, exclusiveChange: 2, reason: nil)
        result.createdAt = start.addingTimeInterval(offset)
        result.modelID = model
        result.syncSource = "CN"
        result.presentation = ActivityPresentation(actorID: "fictional", actorName: "Sample maker", actorHandle: "sample",
                                                   actorAvatar: "https://example.invalid/avatar")
        return result
    }

    private func library(_ storage: Storage, before: Int? = 4, after: Int? = 5) async throws -> LibraryState {
        let prior = Sample(date: start, counts: Counts(boosts: before))
        let latest = Sample(date: poll, counts: Counts(boosts: after))
        var state = LibraryState()
        try await storage.commit(state, samples: ["model:\(model)": prior])
        try await storage.commit(state, samples: ["model:\(model)": latest])
        state.account = AccountState()
        state.account?.transactions = [receipt()]
        state.account?.transactionsImported = true
        state.account?.eventsImported = true
        state.highWater["model:\(model):boosts"] = 5
        state.activity = [
            Activity(id: "model:\(model):boosts:5", date: poll, title: "+1 boost", detail: "Sample design",
                     symbol: "bolt", isRead: true, modelID: model,
                     presentation: ActivityPresentation(modelTitle: "Sample design", metric: .boosts, delta: 1, originalTimestamp: false)),
            Activity(id: "other", date: start.addingTimeInterval(150), title: "Comment", detail: "", symbol: "bell")
        ]
        return state
    }

    func testSingleReceiptUsesPostingTimeAndPreservesAlertAndSamplesAcrossRestart() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        var state = try await library(storage)
        let saved = state
        let changed = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
        XCTAssertEqual(changed, 1)
        let row = try XCTUnwrap(state.activity.last)
        XCTAssertEqual(row.id, saved.activity[0].id)
        XCTAssertTrue(row.isRead)
        XCTAssertEqual(row.title, saved.activity[0].title)
        XCTAssertEqual(row.date, posted)
        XCTAssertEqual(row.presentation?.actorName, "Sample maker")
        XCTAssertEqual(row.presentation?.actorHandle, "sample")
        XCTAssertEqual(row.presentation?.delta, 1)
        XCTAssertTrue(row.presentation?.content?.contains("ledger") == true)
        XCTAssertTrue(row.presentation?.content?.contains("CN site") == true)
        XCTAssertEqual(state.account?.transactions, saved.account?.transactions)
        XCTAssertEqual(state.account?.events, saved.account?.events)
        XCTAssertEqual(state.highWater, saved.highWater)
        XCTAssertEqual(state.activity.count, saved.activity.count)
        try await storage.commit(state)
        var restored = try await storage.load()
        let repeatCount = await AccountAnalytics.repairLedgerBoosts(in: &restored, storage: storage)
        XCTAssertEqual(repeatCount, 0)
        XCTAssertEqual(restored.activity, state.activity)
        let samples = try await storage.activityHistory(entity: "model:\(model)", since: start)
        XCTAssertEqual(samples.map(\.counts.boosts), [4, 5])
    }

    func testMissingOrNonAdjacentPublicEvidenceCannotSupportAttribution() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        for (before, after) in [(nil, 5), (3, 5), (5, 5), (4, 6), (4, nil)] as [(Int?, Int?)] {
            var state = try await library(storage, before: before, after: after)
            let changed = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
            XCTAssertEqual(changed, 0)
        }
        var state = try await library(storage)
        state.activity[0].date.addTimeInterval(1)
        let missingPoll = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
        XCTAssertEqual(missingPoll, 0)
        state.activity[0].date = poll
        try await storage.commit(state, samples: ["model:\(model)": Sample(date: posted, counts: Counts(likes: 3))])
        let missingMetric = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
        XCTAssertEqual(missingMetric, 0)
    }

    func testWeakOrCompetingReceiptsCannotAssignAnActor() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        let original = try await library(storage)
        var other = receipt()
        other.modelID = "unrelated"
        var missing = receipt()
        missing.createdAt = nil
        missing.date = posted
        var anonymous = receipt("unknown")
        anonymous.presentation = nil
        var reversal = receipt()
        reversal.exclusiveChange = -2
        var unrelated = receipt()
        unrelated.type = "design_reward"
        for rows in [[other], [missing], [anonymous], [reversal], [unrelated], [receipt(offset: 0)], [receipt(offset: 301)],
                     [receipt(), receipt("b", offset: 200)], [receipt(), anonymous]] {
            var state = original
            state.account?.transactions = rows
            let changed = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
            XCTAssertEqual(changed, 0)
            XCTAssertEqual(state.activity, original.activity)
        }
    }

    func testDismissalsAggregatesAndExistingInboxEvidenceRemainUntouched() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        let original = try await library(storage)
        for index in 0...5 {
            var state = original
            switch index {
            case 0: state.dismissedActivityIDs = [original.activity[0].id]
            case 1: state.activity[0].presentation?.delta = 2
            case 2: state.activity[0].presentation?.actorName = "Inbox maker"
            case 3: state.activity[0].id = "remote:message"
            case 4:
                state.account?.events = [AccountEvent(id: "inbox", kind: .boost, title: "Boost", detail: "",
                    occurredAt: nil, modelID: model, metricCorrelationID: original.activity[0].id)]
            default:
                state.account?.events = [AccountEvent(id: "inbox", kind: .boost, title: "Boost", detail: "",
                    occurredAt: posted, modelID: model)]
            }
            let before = state.activity
            let changed = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
            XCTAssertEqual(changed, 0)
            XCTAssertEqual(state.activity, before)
        }
    }

    func testLateCompetingReceiptRestoresTheOriginalObservationWithoutReplaying() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        var state = try await library(storage)
        state.activity[0].isRead = false
        let original = state.activity
        await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
        XCTAssertEqual(state.activity.last?.date, posted)
        state.account?.transactions.append(receipt("b", offset: 200))
        let corrected = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
        XCTAssertEqual(corrected, 1)
        XCTAssertEqual(state.activity, original)
        XCTAssertNil(state.account?.ledgerBoostOrigins)
    }

    func testLateInboxReplacesFallbackAndDoesNotInheritStaleIdentity() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = try Storage(url: dir.appendingPathComponent("test.sqlite"))
        for time in [posted.addingTimeInterval(5), nil] {
            var state = try await library(storage)
            let id = state.activity[0].id
            await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
            XCTAssertEqual(state.activity.last?.date, posted)
            let event = AccountEvent(id: "inbox", kind: .boost, title: "Boost", detail: "Inbox maker",
                                     occurredAt: time, modelID: model, metricCorrelationID: id,
                                     presentation: ActivityPresentation(actorName: "Inbox maker", kind: .boost))
            XCTAssertTrue(AccountAnalytics.ingestEvents([event], into: &state, at: poll).isEmpty)
            let row = try XCTUnwrap(state.activity.first { $0.id == id })
            XCTAssertEqual(row.date, time ?? poll)
            XCTAssertEqual(row.presentation?.actorName, "Inbox maker")
            XCTAssertNil(row.presentation?.actorAvatar)
            XCTAssertNil(row.presentation?.actorHandle)
            XCTAssertNil(row.presentation?.content)
            XCTAssertTrue(row.isRead)
            XCTAssertNil(state.account?.ledgerBoostOrigins)
            let changed = await AccountAnalytics.repairLedgerBoosts(in: &state, storage: storage)
            XCTAssertEqual(changed, 0)
        }
    }
}
