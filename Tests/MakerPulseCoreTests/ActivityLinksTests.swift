import XCTest
@testable import MakerPulseCore

final class ActivityLinksTests: XCTestCase {
    func testNewFollowerNotificationOpensThatFollowerRatherThanTheMonitoredAccount() throws {
        var state = LibraryState()
        state.profile = Profile(id: "1", name: "Sample Studio", handle: "samplecreator", counts: Counts())
        _ = Analytics.ingestFollowers([], into: &state, at: Date())
        let follower = Follower(id: "42", name: "samplemaker", handle: "samplemaker")
        let event = try XCTUnwrap(Analytics.ingestFollowers([follower], into: &state, at: Date()).first)
        XCTAssertEqual(event.presentation?.actorID, follower.id)
        XCTAssertEqual(ActivityLinks.followerProfile(for: event, followers: state.followers)?.absoluteString, "https://makerworld.com/en/@samplemaker")
    }

    func testSavedNotificationWithoutPresentationResolvesFromItsStableFollowerID() throws {
        let data = Data(#"{"id":"followers:42","date":0,"title":"New follower","detail":"@oldHandle","symbol":"person.badge.plus","isRead":true}"#.utf8)
        let saved = try JSONDecoder().decode(Activity.self, from: data)
        let follower = Follower(id: "42", name: "Display name", handle: "currentHandle")
        XCTAssertEqual(ActivityLinks.followerProfile(for: saved, followers: [follower])?.absoluteString, "https://makerworld.com/en/@currentHandle")
        XCTAssertTrue(saved.isRead)
    }

    func testStoredHandleStillWorksWhenFollowerIsNotInTheCurrentLibrary() {
        let event = Activity(id: "followers:42", date: Date(), title: "New follower", detail: "@samplemaker", symbol: "person.badge.plus", presentation: ActivityPresentation(actorHandle: "samplemaker"))
        XCTAssertEqual(ActivityLinks.followerProfile(for: event, followers: [])?.absoluteString, "https://makerworld.com/en/@samplemaker")
    }

    func testMissingAndAmbiguousLegacyHandlesDoNotBecomeProfileLinks() throws {
        let missing = try XCTUnwrap(APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"Example Name"}]}"#.utf8)).items.first)
        XCTAssertNil(missing.profileHandle)
        let legacyData = Data(#"{"id":"42","name":"Example Name","handle":"Example Name","baseline":true,"isFollowing":true}"#.utf8)
        let legacy = try JSONDecoder().decode(Follower.self, from: legacyData)
        XCTAssertNil(legacy.profileHandle)
        let event = Activity(id: "followers:42", date: Date(), title: "New follower", detail: "@Example Name", symbol: "person",
            presentation: ActivityPresentation(actorID: "42", actorName: "Example Name", actorHandle: "Example Name"))
        for followers in [[], [legacy], [missing]] {
            XCTAssertEqual(ActivityLinks.notificationDestination(for: event.id, activities: [event], followers: followers), .followers)
        }

        let explicit = try XCTUnwrap(APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"samplemaker","handle":"samplemaker"}]}"#.utf8)).items.first)
        XCTAssertEqual(explicit.profileHandle, "samplemaker")
        XCTAssertEqual(ActivityLinks.followerProfile(for: event, followers: [explicit])?.absoluteString, "https://makerworld.com/en/@samplemaker")
    }

    func testFollowerLinkSurvivesOmittedHandleAndUsesLaterExplicitRename() throws {
        var state = LibraryState()
        let started = Date()
        _ = Analytics.ingestFollowers([], into: &state, at: started)
        let explicit = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"maker","handle":"maker"}]}"#.utf8)).items
        let observedAt = started.addingTimeInterval(60)
        let activity = try XCTUnwrap(Analytics.ingestFollowers(explicit, into: &state, at: observedAt).first)
        let originalURL = try XCTUnwrap(ActivityLinks.makerProfile(handle: "maker"))
        XCTAssertEqual(ActivityLinks.followerProfile(for: activity, followers: state.followers), originalURL)

        let missing = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"Updated name"}]}"#.utf8)).items
        XCTAssertTrue(Analytics.ingestFollowers(missing, into: &state, at: started.addingTimeInterval(120)).isEmpty)
        let saved = try XCTUnwrap(state.followers.first)
        XCTAssertEqual(saved.name, "Updated name")
        XCTAssertEqual(saved.firstObservedAt, observedAt)
        XCTAssertEqual(saved.handleVerified, true)
        XCTAssertEqual(ActivityLinks.followerProfile(for: activity, followers: state.followers), originalURL)
        XCTAssertEqual(ActivityLinks.notificationDestination(for: activity.id, activities: [], followers: state.followers), .profile(originalURL))

        let renamed = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"Updated name","handle":"newmaker"}]}"#.utf8)).items
        XCTAssertTrue(Analytics.ingestFollowers(renamed, into: &state, at: started.addingTimeInterval(180)).isEmpty)
        XCTAssertEqual(ActivityLinks.followerProfile(for: activity, followers: state.followers)?.absoluteString, "https://makerworld.com/en/@newmaker")
    }

    func testMissingHandleDoesNotPromoteAmbiguousLegacyFollowerByChangingItsDisplayName() throws {
        var state = LibraryState()
        state.followersImported = true
        let legacyData = Data(#"{"id":"42","name":"original","handle":"original","baseline":true,"isFollowing":true}"#.utf8)
        state.followers = [try JSONDecoder().decode(Follower.self, from: legacyData)]

        let missing = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"Updated name"}]}"#.utf8)).items
        XCTAssertTrue(Analytics.ingestFollowers(missing, into: &state, at: Date()).isEmpty)
        let saved = try XCTUnwrap(state.followers.first)
        XCTAssertEqual(saved.name, "Updated name")
        XCTAssertNil(saved.profileHandle)
    }

    func testLegacyFollowerKeepsKnownHandleAcrossSparsePollAndLibraryReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("test.sqlite")
        let storage = try Storage(url: url)
        // A 3.9.9 follower record has no handle verification field.
        let legacy = Data(#"{"id":"42","name":"Original display name","handle":"legacy-maker","firstObservedAt":0,"baseline":false,"isFollowing":true}"#.utf8)
        let activity = Activity(id: "followers:42", date: Date(), title: "New follower", detail: "", symbol: "person")
        var fixture = LibraryState()
        fixture.followersImported = true
        fixture.followers = [try JSONDecoder().decode(Follower.self, from: legacy)]
        fixture.activity = [activity]
        try await storage.commit(fixture)

        var library = try await storage.load()
        let originalURL = try XCTUnwrap(ActivityLinks.followerProfile(for: activity, followers: library.followers))
        XCTAssertEqual(originalURL.absoluteString, "https://makerworld.com/en/@legacy-maker")
        let omitted = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"legacy-maker"}]}"#.utf8)).items
        XCTAssertTrue(Analytics.ingestFollowers(omitted, into: &library, at: Date()).isEmpty)
        try await storage.commit(library)

        let reopened = try Storage(url: url)
        var restored = try await reopened.load()
        let follower = try XCTUnwrap(restored.followers.first)
        XCTAssertEqual(follower.name, "legacy-maker")
        XCTAssertEqual(follower.firstObservedAt, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertNil(follower.handleVerified)
        XCTAssertEqual(ActivityLinks.followerProfile(for: activity, followers: restored.followers), originalURL)
        XCTAssertEqual(ActivityLinks.notificationDestination(for: activity.id, activities: [], followers: restored.followers), .profile(originalURL))

        let renamed = try APIParser.followers(Data(#"{"hits":[{"uid":42,"name":"legacy-maker","handle":"new-maker"}]}"#.utf8)).items
        XCTAssertTrue(Analytics.ingestFollowers(renamed, into: &restored, at: Date()).isEmpty)
        XCTAssertEqual(restored.followers.first?.handleVerified, true)
        XCTAssertEqual(ActivityLinks.followerProfile(for: activity, followers: restored.followers)?.absoluteString, "https://makerworld.com/en/@new-maker")
    }

    func testGroupedUpdatesMilestonesAndUnknownIdentitiesDoNotChooseAnUnrelatedProfile() {
        let follower = Follower(id: "42", name: "Maker", handle: "maker")
        for id in ["followers:42,43", "followers:", "profile:1:followers:milestone:1000"] {
            let event = Activity(id: id, date: Date(), title: "Update", detail: "", symbol: "person", presentation: ActivityPresentation(actorHandle: "someone"))
            XCTAssertNil(ActivityLinks.followerProfile(for: event, followers: [follower]))
        }
        let unknown = Activity(id: "followers:43", date: Date(), title: "New follower", detail: "@unverified", symbol: "person")
        XCTAssertNil(ActivityLinks.followerProfile(for: unknown, followers: [follower]))
        let mismatch = Activity(id: "followers:43", date: Date(), title: "New follower", detail: "", symbol: "person", presentation: ActivityPresentation(actorID: "42", actorHandle: "maker"))
        XCTAssertNil(ActivityLinks.followerProfile(for: mismatch, followers: []))
    }

    func testHandleIsEncodedAsOnePathSegmentOnMakerWorld() throws {
        let event = Activity(id: "followers:42", date: Date(), title: "New follower", detail: "", symbol: "person", presentation: ActivityPresentation(actorHandle: "@maker/one?x=1#fragment"))
        let url = try XCTUnwrap(ActivityLinks.followerProfile(for: event, followers: []))
        XCTAssertEqual(url.absoluteString, "https://makerworld.com/en/@maker%2Fone%3Fx%3D1%23fragment")
        XCTAssertEqual(url.host, "makerworld.com")
        XCTAssertNil(url.query); XCTAssertNil(url.fragment)
    }

    func testFollowerTableProfileUsesNormalizedHandleAndRejectsMissingIdentity() {
        XCTAssertEqual(ActivityLinks.makerProfile(handle: " @samplemaker ")?.absoluteString, "https://makerworld.com/en/@samplemaker")
        for handle in ["", " ", "@", "maker\nname", "maker\u{0000}name"] {
            XCTAssertNil(ActivityLinks.makerProfile(handle: handle))
        }
    }

    func testNotificationClickUsesStoredFollowerIdentity() throws {
        let event = Activity(id: "followers:42", date: Date(), title: "New follower", detail: "", symbol: "person", presentation: ActivityPresentation(actorID: "42", actorHandle: "samplemaker"))
        let url = try XCTUnwrap(ActivityLinks.makerProfile(handle: "samplemaker"))
        XCTAssertEqual(ActivityLinks.notificationDestination(for: event.id, activities: [event], followers: []), .profile(url))
    }

    func testOldDeliveredNotificationResolvesStableIDAfterActivityWasPruned() throws {
        let follower = Follower(id: "42", name: "Not a URL handle", handle: "currentHandle")
        let url = try XCTUnwrap(ActivityLinks.makerProfile(handle: follower.handle))
        XCTAssertEqual(ActivityLinks.notificationDestination(for: "followers:42", activities: [], followers: [follower]), .profile(url))
    }

    func testGroupedNotificationClickShowsFollowersWithoutChoosingOnePerson() {
        let follower = Follower(id: "42", name: "Maker", handle: "samplemaker")
        XCTAssertEqual(ActivityLinks.notificationDestination(for: "followers:42,43", activities: [], followers: [follower]), .followers)
    }

    func testCoalescedNotificationClickShowsActivityInsteadOfPickingAFollower() {
        let follower = Follower(id: "42", name: "Maker", handle: "samplemaker")
        XCTAssertEqual(ActivityLinks.notificationDestination(for: "followers:42|model:1:likes:20", activities: [], followers: [follower]), .activity)
    }

    func testUnknownNotificationIdentityDoesNotOpenUnverifiedProfile() {
        let mismatch = Activity(id: "followers:43", date: Date(), title: "New follower", detail: "@displayName", symbol: "person", presentation: ActivityPresentation(actorID: "42", actorHandle: "wrongMaker"))
        XCTAssertEqual(ActivityLinks.notificationDestination(for: mismatch.id, activities: [mismatch], followers: []), .followers)
        XCTAssertEqual(ActivityLinks.notificationDestination(for: "followers:", activities: [], followers: []), .followers)
    }

    func testOtherNotificationClicksShowActivity() {
        for id in ["profile:1:followers:milestone:1000", "model:1:likes:20", "balance:100"] {
            XCTAssertEqual(ActivityLinks.notificationDestination(for: id, activities: [], followers: []), .activity)
        }
    }
}
