import XCTest
@testable import MakerPulseCore

final class ConnectionRefreshTests: XCTestCase {
    func testReconnectWaitsForOldRefreshAndStartsOnce() {
        var refresh = ConnectionRefresh()
        refresh.request(.privateFeeds, generation: 2)
        refresh.started(.privateFeeds, generation: 1)
        XCTAssertNil(refresh.readyScope(generation: 2, ready: false))
        XCTAssertTrue(refresh.isPending)
        XCTAssertEqual(refresh.readyScope(generation: 2, ready: true), .privateFeeds)
        refresh.started(.privateFeeds, generation: 2)
        XCTAssertNil(refresh.readyScope(generation: 2, ready: true))
    }

    func testFullRefreshThatHasReachedPrivateFeedsSatisfiesReconnect() {
        var refresh = ConnectionRefresh()
        refresh.request(.privateFeeds, generation: 2)
        refresh.started(.full, generation: 2)
        XCTAssertNil(refresh.readyScope(generation: 2, ready: true))
    }

    func testFirstConnectionWaitsForFullRefreshAndDisconnectDropsIt() {
        var refresh = ConnectionRefresh()
        refresh.request(.full, generation: 2)
        refresh.started(.privateFeeds, generation: 2)
        XCTAssertTrue(refresh.isPending)
        refresh.cancel()
        XCTAssertNil(refresh.readyScope(generation: 3, ready: true))

        refresh.request(.full, generation: 4)
        XCTAssertEqual(refresh.readyScope(generation: 4, ready: true), .full)
    }
}
