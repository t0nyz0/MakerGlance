import XCTest
@testable import MakerPulseCore

final class ActivityAlertsTests: XCTestCase {
    func testClearingOneRowSelectsItsNotificationGroupWithoutMatchingOtherGroups() {
        let selected: Set<String> = ["remote:1"]
        XCTAssertTrue(ActivityAlerts.requestIncludesActivity(identifier: "remote:1|remote:2", recordedIDs: nil, matching: selected))
        XCTAssertTrue(ActivityAlerts.requestIncludesActivity(identifier: "remote:1", recordedIDs: nil, matching: selected))
        XCTAssertFalse(ActivityAlerts.requestIncludesActivity(identifier: "remote:10|remote:20", recordedIDs: nil, matching: selected))
        XCTAssertFalse(ActivityAlerts.requestIncludesActivity(identifier: "remote:1|remote:2", recordedIDs: ["remote:1|remote:2"], matching: selected))
    }

    func testReadOnFollowerLinkPreservesUnrelatedUnreadRows() {
        var state = LibraryState()
        state.activity = [
            Activity(id: "followers:42", date: Date(), title: "New follower", detail: "", symbol: "person"),
            Activity(id: "remote:75", date: Date(), title: "Comment", detail: "", symbol: "bubble")
        ]
        let original = state.activity
        XCTAssertTrue(ActivityAlerts.markRead(["followers:42"], in: &state))
        XCTAssertEqual(state.activity.map(\.id), original.map(\.id))
        XCTAssertEqual(state.activity.map(\.isRead), [true, false])
        XCTAssertEqual(ActivityAlerts.pending(original, in: state).map(\.id), ["remote:75"])
        XCTAssertFalse(ActivityAlerts.markRead(["followers:42", "missing"], in: &state))
    }

    func testCorrelatedBoostRetainsWatchAlertWhenInboxBoostCategoryIsOff() {
        var state = LibraryState()
        state.account = AccountState()
        state.account?.eventsImported = true
        state.watches["7"] = WatchRule()
        let id = "model:7:boosts:43"
        let metricAlert = Activity(id: id, date: Date(), title: "+1 boost", detail: "Model",
                                   symbol: "bolt", modelID: "7", presentation: ActivityPresentation(metric: .boosts))
        state.activity = [metricAlert]
        let boost = AccountEvent(id: "boost", kind: .boost, title: "Boost", detail: "A boost was received",
                                 modelID: "7", metricCorrelationID: id, presentation: ActivityPresentation(kind: .boost))
        XCTAssertTrue(AccountAnalytics.ingestEvents([boost], into: &state, at: Date()).isEmpty)
        XCTAssertEqual(state.activity[0].presentation?.kind, .boost)
        XCTAssertEqual(ActivityAlerts.pending([metricAlert], in: state).map(\.id), [id])

        state.watches["7"]?.boosts = false
        XCTAssertTrue(ActivityAlerts.pending([metricAlert], in: state).isEmpty)
    }

    func testPendingInboxAndRewardDeliveryRespectsSettingsChangedDuringRefresh() {
        var state = LibraryState()
        state.account = AccountState()
        let comment = Activity(id: "remote:1", date: Date(), title: "Comment", detail: "",
                               symbol: "bubble", presentation: ActivityPresentation(kind: .comment))
        let reward = Activity(id: "balance:cashEstimate:1", date: Date(), title: "Estimate", detail: "",
                              symbol: "banknote", presentation: ActivityPresentation(rewardMetric: .cashEstimate))
        state.activity = [comment, reward]
        XCTAssertEqual(ActivityAlerts.pending(state.activity, in: state), [comment, reward])

        state.account?.preferences.eventNotifications.remove(.comment)
        state.account?.preferences.balanceNotifications.remove(.cashEstimate)
        XCTAssertTrue(ActivityAlerts.pending(state.activity, in: state).isEmpty)
        XCTAssertEqual(state.activity.map(\.isRead), [false, false])
    }

    func testPendingFollowerAndMilestoneDeliveryRespectsSettingsChangedDuringRefresh() {
        var state = LibraryState()
        let started = Date()
        let observedAt = started.addingTimeInterval(60)
        var profile = Profile(id: "1", name: "Studio", handle: "studio", counts: Counts(likes: 999))
        _ = Analytics.ingestProfile(profile, into: &state, at: started)
        _ = Analytics.ingestFollowers([], into: &state, at: started)
        profile.counts.likes = 1000
        let milestones = Analytics.ingestProfile(profile, into: &state, at: observedAt)
        let followers = Analytics.ingestFollowers([Follower(id: "42", name: "Maker", handle: "maker")], into: &state, at: observedAt)
        let queued = milestones + followers
        XCTAssertEqual(milestones.count, 1)
        XCTAssertEqual(followers.count, 1)
        XCTAssertEqual(ActivityAlerts.pending(queued, in: state), queued)

        state.preferences.notifyFollowers = false
        XCTAssertEqual(ActivityAlerts.pending(queued, in: state), milestones)
        state.preferences.notifyFollowers = true
        state.preferences.notifyMilestones = false
        XCTAssertEqual(ActivityAlerts.pending(queued, in: state), followers)
        XCTAssertEqual(state.activity.count, 2)
        XCTAssertEqual(state.activity.map(\.isRead), [false, false])
    }
}
