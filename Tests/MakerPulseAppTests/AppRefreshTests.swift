import Foundation
import XCTest
import MakerPulseCore
@testable import MakerPulse

private actor RefreshFixture: HTTPTransport {
    enum Status { case available, unavailable, expired, wrongOwner, offline }
    var outcome: Status = .available
    var checks = 0
    var inboxRequests = 0
    var ledgerRequests = 0
    var likes = 1
    func set(_ status: Status) { outcome = status }
    func moreLikes() { likes += 1 }
    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = try XCTUnwrap(request.url?.path)
        let profile = #"{"uid":"42","handle":"example","fanCount":0}"#
        var payload = #"{"total":0,"hits":[]}"#
        if path.hasSuffix("/my/profile") {
            checks += 1
            switch outcome {
            case .offline: throw URLError(.notConnectedToInternet)
            case .unavailable: return HTTPResult(data: Data(), status: 503, headers: ["retry-after": "0"])
            case .expired: return HTTPResult(data: Data(), status: 401)
            case .wrongOwner: payload = #"{"uid":"43","handle":"other","fanCount":0}"#
            case .available: payload = profile
            }
        } else if path.contains("/user/profile/") { payload = profile }
        else if path.contains("/publisheddesigns/") {
            payload = #"{"total":2,"hits":[{"id":"1","title":"Test","likeCount":\#(likes)},{"id":"2","title":"Second","likeCount":42}]}"#
        } else if path.hasSuffix("/my/messages") { inboxRequests += 1 }
        else if path.hasSuffix("/point-bill/progress") { payload = #"{"totalExclusivePoint":101,"totalRegularPoint":1}"# }
        else if path.hasSuffix("/cash-redeem/progress") { payload = #"{"canRedeemAmount":"1.00","currency":"USD"}"# }
        else if path.hasSuffix("/wallet-service/summary") { payload = #"{"remainingToTransfer":"0.01","currency":"USD"}"# }
        else if path.hasSuffix("/point-bill/my") { ledgerRequests += 1 }
        return HTTPResult(data: Data(payload.utf8), status: 200)
    }
}

@MainActor final class AppRefreshTests: XCTestCase {
    private func fixture(_ dir: URL, _ client: RefreshFixture, state initial: LibraryState = LibraryState()) async throws -> AppModel {
        let url = dir.appendingPathComponent("fixture.sqlite")
        let storage = try Storage(url: url)
        var state = initial
        state.preferences.userID = "42"
        try await storage.commit(state)
        return AppModel(isolatedStorage: storage, url: url, state: state, api: MakerWorldAPI(transport: client, minimumInterval: 0))
    }
    private var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    func testPrivateMonitoringRecoversOnManualAndBackgroundRefresh() async throws {
        for manual in [true, false] {
            let dir = directory, client = RefreshFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let app = try await fixture(dir, client)
            await client.set(manual ? .unavailable : .offline)
            await app.verifySavedSession("fixture")
            XCTAssertFalse(app.accountSessionAvailable)
            XCTAssertFalse(app.connection.contains("Keychain unavailable"))
            await client.set(.available)
            await app.refresh(forceFollowers: manual)
            XCTAssertTrue(app.accountSessionAvailable)
            XCTAssertTrue(app.privateIssues.isEmpty, "\(app.privateIssues)")
            let inbox = await client.inboxRequests, checks = await client.checks
            XCTAssertEqual(inbox, 6)
            XCTAssertEqual(checks, manual ? 5 : 2)
            XCTAssertNotNil(app.state.account?.lastEventSync)
            XCTAssertNotNil(app.myPrints)
            XCTAssertFalse(app.creatorStatus.contains("Keychain"))
        }
    }

    func testNoPrivateRefreshUntilSessionRestoreCompletes() async throws {
        let dir = directory, client = RefreshFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try await fixture(dir, client)
        app.restoringSession = true
        await app.verifySavedSession("fixture")
        _ = await app.refreshPrivate()
        let skipped = await client.inboxRequests
        XCTAssertEqual(skipped, 0)
        app.restoringSession = false
        _ = await app.refreshPrivate()
        let attempts = await client.inboxRequests
        XCTAssertEqual(attempts, 6)
    }

    func testRejectedOrWrongAccountDoesNotRetry() async throws {
        for status in [RefreshFixture.Status.expired, .wrongOwner] {
            let dir = directory, client = RefreshFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            let app = try await fixture(dir, client)
            await client.set(status)
            await app.verifySavedSession("fixture")
            await client.set(.available)
            await app.refresh()
            XCTAssertFalse(app.accountSessionAvailable)
            let inbox = await client.inboxRequests, checks = await client.checks
            XCTAssertEqual(inbox, 0)
            XCTAssertEqual(checks, 1)
            XCTAssertFalse(app.status.contains("Up to date"))
            XCTAssertEqual(app.state.profile?.id, "42")
        }
    }

    func testModelHistoryLoadsOnDemandAndFollowsUpdatedSamples() async throws {
        let dir = directory, client = RefreshFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try await fixture(dir, client)
        await app.refresh()
        let one = try await app.modelHistory(for: "1")
        let two = try await app.modelHistory(for: "2")
        let prior = try await app.modelHistory(for: "1")
        XCTAssertEqual(one.first?.counts.likes, 1)
        XCTAssertEqual(two.first?.counts.likes, 42)
        XCTAssertEqual(prior, one)
        await client.moreLikes()
        await app.refresh()
        let current = try await app.modelHistory(for: "1")
        XCTAssertEqual(current.compactMap(\.counts.likes), [1, 2])
        XCTAssertNil(app.histories["model:1"])
        XCTAssertEqual(app.dailyBaselines["model:1"]?[.likes]?.counts.likes, 1)
    }

    func testClearedActivityLeavesDashboardAndDiskWithoutRefresh() async throws {
        for clearCategory in [true, false] {
            let dir = directory, client = RefreshFixture()
            defer { try? FileManager.default.removeItem(at: dir) }
            var state = LibraryState()
            state.activity = [Activity(id: "remote:55", date: Date(), title: "Comment", detail: "Example", symbol: "bell",
                                       modelID: "1", presentation: ActivityPresentation(kind: .comment))]
            let app = try await fixture(dir, client, state: state)
            await app.refresh()
            await app.waitForModelActivity()
            XCTAssertEqual(app.modelActivityReports[.week]?.first?.latestEvent?.id, "remote:55")
            if clearCategory { app.setEventNotification(.comment, enabled: false) }
            else { app.clearActivity("remote:55") }
            let disk = try await app.auditStoredActivity()
            await app.waitForModelActivity()
            XCTAssertTrue(disk.isEmpty)
            XCTAssertTrue(app.modelActivityReports[.week]?.allSatisfy { $0.latestEvent == nil } == true)
        }
    }

    func testImmediateQuitWaitsForCredentialRemovalAndDetectsFailure() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try await fixture(dir, RefreshFixture())
        for success in [false, true] {
            var calls = 0
            app.beginCredentialRemoval {
                await Task.yield()
                calls += 1
                return success
            }
            app.beginCredentialRemoval { XCTFail("Duplicate removal"); return false }
            XCTAssertTrue(app.removingCredentials)
            let result = await app.finishCredentialRemoval()
            XCTAssertEqual(result, success)
            XCTAssertEqual(calls, 1)
            XCTAssertFalse(app.removingCredentials)
        }
    }

    func testRapidControlsFlushLatestValuesBeforeQuit() async throws {
        let dir = directory
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = try await fixture(dir, RefreshFixture())
        for value in stride(from: 85, through: 150, by: 5) { app.setTextSize(value) }
        app.setDashboardSort(.boosts)
        XCTAssertTrue(app.hasPendingEdits)
        let flushed = await app.flushEdits()
        XCTAssertTrue(flushed)
        XCTAssertFalse(app.hasPendingEdits)
        let saved = try await Storage(url: app.databaseURL).load()
        XCTAssertEqual(saved.preferences.textSizePercent, 150)
        XCTAssertEqual(saved.preferences.dashboardSort, .boosts)
    }

    func testPendingRewardFiresOnceWithoutNetworkOrReplay() async throws {
        let dir = directory, client = RefreshFixture(), now = Date()
        defer { try? FileManager.default.removeItem(at: dir) }
        var state = LibraryState()
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 100), transactions: [], into: &state, at: now.addingTimeInterval(-600))
        _ = AccountAnalytics.ingestRewards(RewardBalance(exclusivePoints: 101), transactions: [], into: &state, at: now)
        let app = try await fixture(dir, client, state: state)
        await app.verifySavedSession("fixture")
        let due = now.addingTimeInterval(1800)
        let alerts = try await app.issueRewardNotifications(at: due)
        let repeated = try await app.issueRewardNotifications(at: due)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertTrue(repeated.isEmpty)
        let count = await client.ledgerRequests
        XCTAssertEqual(count, 0)
        let saved = try await Storage(url: app.databaseURL).load()
        XCTAssertNil(RewardLedger.nextNotificationDate(in: saved, at: due))
    }
}
