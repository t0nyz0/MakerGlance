import XCTest
@testable import MakerPulseCore

final class BoostCorrelationTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_800_000_000)

    private func model(_ count: Int, id: String = "7", likes: Int = 10) -> Design {
        Design(id: id, title: "Conveyor", counts: Counts(likes: likes, boosts: count))
    }

    private func inbox(_ count: Int, id: String = "a", modelID: String = "7") throws -> AccountEvent {
        let payload = """
        {"hits":[{"id":"\(id)","type":503,"from":{"name":"Example maker"},
          "pointDesignBoosted":{"designId":"\(modelID)","designTitle":"Conveyor","designBoostCnt":\(count)}}],"total":1}
        """
        return try XCTUnwrap(AccountParser.events(Data(payload.utf8)).items.first)
    }

    private func baseline(inboxEnabled: Bool = true) -> LibraryState {
        var state = LibraryState()
        _ = Analytics.ingestModels([model(42)], into: &state, at: date)
        _ = AccountAnalytics.ingestEvents([], into: &state, at: date)
        if inboxEnabled { state.account?.preferences.eventNotifications.insert(.boost) }
        return state
    }

    func testInboxFirstMergesLaterMetricAcrossRestartAndRetainsReadState() throws {
        for read in [false, true] {
            var state = baseline()
            let event = try inbox(43)
            let first = AccountAnalytics.ingestEvents([event], into: &state, at: date)
            XCTAssertEqual(first.map(\.id), ["remote:a"])
            if read { ActivityAlerts.markRead(in: &state) }
            state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))

            let second = Analytics.ingestModels([model(43)], into: &state, at: date.addingTimeInterval(600))
            XCTAssertTrue(second.isEmpty)
            XCTAssertTrue(AccountAnalytics.ingestEvents([event], into: &state, at: date.addingTimeInterval(601)).isEmpty)
            XCTAssertEqual(state.activity.map(\.id), ["remote:a"])
            XCTAssertEqual(state.activity.first?.isRead, read)
            XCTAssertEqual(state.activity.first?.presentation?.actorName, "Example maker")
            XCTAssertEqual(state.activity.first?.presentation?.metric, .boosts)
            XCTAssertEqual(state.activity.first?.presentation?.delta, 1)
            XCTAssertEqual(state.highWater["model:7:boosts"], 43)
            XCTAssertEqual(ActivityAlerts.pending(first + second, in: state).count, read ? 0 : 1)
            XCTAssertEqual(Analytics.ingestModels([model(44)], into: &state, at: date.addingTimeInterval(1200)).map(\.id), ["model:7:boosts:44"])
        }
    }

    func testDismissalInEitherOrderSurvivesCatchUp() throws {
        for inboxFirst in [true, false] {
            var state = baseline()
            let event = try inbox(43)
            let first = inboxFirst
                ? AccountAnalytics.ingestEvents([event], into: &state, at: date)
                : Analytics.ingestModels([model(43)], into: &state, at: date)
            XCTAssertEqual(first.count, 1)
            state.dismissedActivityIDs = Set(first.map(\.id))
            state.activity.removeAll()
            state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
            XCTAssertTrue(Analytics.ingestModels([model(43)], into: &state, at: date.addingTimeInterval(600)).isEmpty)
            XCTAssertTrue(AccountAnalytics.ingestEvents([event], into: &state, at: date.addingTimeInterval(601)).isEmpty)
            XCTAssertTrue(state.activity.isEmpty)
            XCTAssertTrue(ActivityAlerts.pending(first, in: state).isEmpty)
        }
    }

    func testMetricFirstKeepsOneAlertWithInboxDetails() throws {
        var state = baseline()
        let first = Analytics.ingestModels([model(43)], into: &state, at: date)
        XCTAssertTrue(AccountAnalytics.ingestEvents([try inbox(43)], into: &state, at: date).isEmpty)
        XCTAssertEqual(state.activity.map(\.id), ["model:7:boosts:43"])
        let pending = ActivityAlerts.pending(first, in: state)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.presentation?.actorName, "Example maker")
    }

    func testDisabledInboxAndDifferentModelsDoNotConsumeMetricAlerts() throws {
        var state = baseline(inboxEnabled: false)
        XCTAssertTrue(AccountAnalytics.ingestEvents([try inbox(43)], into: &state, at: date).isEmpty)
        state.account?.preferences.eventNotifications.insert(.boost)
        let unrelated = try inbox(43, id: "b", modelID: "8")
        XCTAssertEqual(AccountAnalytics.ingestEvents([unrelated], into: &state, at: date).count, 1)
        let metric = Analytics.ingestModels([model(43)], into: &state, at: date)
        XCTAssertEqual(metric.map(\.id), ["model:7:boosts:43"])
        XCTAssertEqual(ActivityAlerts.pending(metric, in: state), metric)
    }

    func testOmittedCorrelationOnLaterInboxRefreshDoesNotReplayBoost() throws {
        var state = baseline()
        var event = try inbox(43)
        _ = AccountAnalytics.ingestEvents([event], into: &state, at: date)
        event.metricCorrelationID = nil
        XCTAssertTrue(AccountAnalytics.ingestEvents([event], into: &state, at: date).isEmpty)
        XCTAssertTrue(Analytics.ingestModels([model(43)], into: &state, at: date).isEmpty)
        XCTAssertEqual(state.activity.map(\.id), ["remote:a"])
    }

    func testOnlyPreviouslyRepresentedBoostsAreRemovedFromLargerJump() throws {
        var state = baseline()
        state.watches["7"]?.likes = true
        _ = AccountAnalytics.ingestEvents([try inbox(43), try inbox(45, id: "b")], into: &state, at: date)
        let metric = Analytics.ingestModels([model(45, likes: 11)], into: &state, at: date)
        XCTAssertEqual(metric.map(\.id), ["model:7:likes:11", "model:7:boosts:44"])
        XCTAssertEqual(metric.last?.presentation?.delta, 1)
        XCTAssertTrue(AccountAnalytics.ingestEvents([try inbox(44, id: "c")], into: &state, at: date).isEmpty)
        XCTAssertEqual(state.highWater["model:7:boosts"], 45)
        XCTAssertTrue(Analytics.ingestModels([model(45, likes: 11)], into: &state, at: date).isEmpty)
    }

    func testOutstandingBoostSurvivesPrunedInboxAndClearsWhenModelCatchesUp() throws {
        var state = baseline()
        _ = AccountAnalytics.ingestEvents([try inbox(43)], into: &state, at: date)
        state.account?.events = []
        state.activity = []
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertTrue(Analytics.ingestModels([model(43)], into: &state, at: date).isEmpty)
        XCTAssertEqual(state.account?.pendingInboxBoosts, InboxBoosts(in: LibraryState()))
        XCTAssertEqual(Analytics.ingestModels([model(44)], into: &state, at: date).count, 1)
    }

    func testLegacyActivityAndDismissalsRecoverWithoutConsumingDisabledEvents() throws {
        var state = baseline()
        _ = AccountAnalytics.ingestEvents([try inbox(43), try inbox(44, id: "b")], into: &state, at: date)
        state.account?.preferences.eventNotifications.remove(.boost)
        _ = AccountAnalytics.ingestEvents([try inbox(45, id: "c")], into: &state, at: date)
        state.dismissedActivityIDs = ["remote:b"]
        state.activity.removeAll { $0.id == "remote:b" }
        state.account?.pendingInboxBoosts = nil
        let result = Analytics.ingestModels([model(45)], into: &state, at: date)
        XCTAssertEqual(result.map(\.id), ["model:7:boosts:45"])
        XCTAssertEqual(result.first?.presentation?.delta, 1)
    }

    func testChangingTotalOnSameInboxIDCannotConsumeAnotherBoost() throws {
        var state = baseline()
        _ = AccountAnalytics.ingestEvents([try inbox(43)], into: &state, at: date)
        XCTAssertTrue(AccountAnalytics.ingestEvents([try inbox(44)], into: &state, at: date).isEmpty)
        XCTAssertTrue(Analytics.ingestModels([model(43)], into: &state, at: date).isEmpty)
        XCTAssertEqual(Analytics.ingestModels([model(44)], into: &state, at: date).map(\.id), ["model:7:boosts:44"])
    }

    func testAggregateModelAlertCoversEachInboxCountEvenAfterDismissal() throws {
        for dismissed in [false, true] {
            var state = baseline()
            let metric = Analytics.ingestModels([model(44)], into: &state, at: date)
            XCTAssertEqual(metric.count, 1)
            XCTAssertEqual(metric.first?.presentation?.delta, 2)
            if dismissed {
                state.dismissedActivityIDs = Set(metric.map(\.id))
                state.activity.removeAll()
            }
            state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
            let batch = [try inbox(44), try inbox(43, id: "b"), try inbox(45, id: "c"), try inbox(43, id: "d", modelID: "8")]
            let next = AccountAnalytics.ingestEvents(batch, into: &state, at: date)
            XCTAssertEqual(next.map(\.id), ["remote:c", "remote:d"])
            XCTAssertEqual(state.activity.count, dismissed ? 2 : 3)
            XCTAssertEqual(ActivityAlerts.pending(metric + next, in: state).count, dismissed ? 2 : 3)
        }
    }

    func testVisibleLegacyAggregateEnrichesExactMatchAndKeepsDeltaAndReadState() throws {
        var state = baseline()
        let legacy = Activity(id: "model:7:boosts:44", date: date, title: "+2 boosts", detail: "Conveyor",
                              symbol: "bolt", isRead: true, modelID: "7",
                              presentation: ActivityPresentation(modelTitle: "Conveyor", metric: .boosts, delta: 2))
        state.activity = [legacy]
        state.highWater["model:7:boosts"] = 44
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        let events = [try inbox(44), try inbox(43, id: "b"), try inbox(45, id: "c")]

        XCTAssertEqual(AccountAnalytics.ingestEvents(events, into: &state, at: date).map(\.id), ["remote:c"])
        let merged = try XCTUnwrap(state.activity.first(where: { $0.id == legacy.id }))
        XCTAssertEqual(merged.title, legacy.title)
        XCTAssertEqual(merged.presentation?.delta, 2)
        XCTAssertEqual(merged.presentation?.actorName, "Example maker")
        XCTAssertTrue(merged.isRead)
        XCTAssertFalse(state.activity.contains { $0.id == "remote:a" || $0.id == "remote:b" })
        XCTAssertEqual(state.account?.seenEventIDs, ["a", "b", "c"])
        XCTAssertEqual(Set(state.account?.events.map(\.id) ?? []), ["a", "b", "c"])
    }

    func testLegacySingleMergesOnlyItsExactInboxCount() throws {
        var state = baseline()
        let single = Activity(id: "model:7:boosts:44", date: date, title: "+1 boost", detail: "Conveyor",
                              symbol: "bolt", isRead: true, modelID: "7",
                              presentation: ActivityPresentation(modelTitle: "Conveyor", metric: .boosts, delta: 1))
        state.activity = [single]
        state.highWater["model:7:boosts"] = 44
        let events = [try inbox(44), try inbox(43, id: "b")]

        XCTAssertEqual(AccountAnalytics.ingestEvents(events, into: &state, at: date).map(\.id), ["remote:b"])
        let merged = try XCTUnwrap(state.activity.first(where: { $0.id == single.id }))
        XCTAssertTrue(merged.isRead)
        XCTAssertEqual(merged.presentation?.delta, 1)
        XCTAssertEqual(merged.presentation?.actorName, "Example maker")
    }

    func testLargeJumpUsesOneCompactID() throws {
        var state = baseline()
        let metric = Analytics.ingestModels([model(Int.max)], into: &state, at: date)
        XCTAssertEqual(metric.count, 1)
        XCTAssertTrue(try XCTUnwrap(metric.first?.id).count < 64)
        XCTAssertTrue(AccountAnalytics.ingestEvents([try inbox(43)], into: &state, at: date).isEmpty)
    }
}
