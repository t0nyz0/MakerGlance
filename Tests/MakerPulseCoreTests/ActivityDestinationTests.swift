import XCTest
@testable import MakerPulseCore

final class ActivityDestinationTests: XCTestCase {
    private func row(_ id: String, model: String? = nil, media: ActivityPresentation? = nil) -> Activity {
        Activity(id: id, date: .distantPast, title: "Update", detail: "https://example.invalid/", symbol: "bell",
                 modelID: model, presentation: media)
    }

    private func check(_ activity: Activity, _ expected: String, events: [AccountEvent] = [],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let url = try XCTUnwrap(URL(string: "https://makerworld.com/en/" + expected))
        let link = try XCTUnwrap(ActivityLinks.destination(for: activity, followers: [], events: events,
                                                          profileHandle: "@sample"), file: file, line: line)
        XCTAssertEqual(link.url, url, file: file, line: line)
        XCTAssertFalse(link.label.isEmpty, file: file, line: line)
        XCTAssertEqual(ActivityLinks.notificationDestination(for: activity.id, activities: [activity], followers: [],
                                                            events: events, profileHandle: "@sample"),
                       .website(url), file: file, line: line)
    }

    private func checkEvent(_ raw: String, _ path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let input = Data("{\"hits\":[\(raw)]}".utf8)
        let event = try XCTUnwrap(AccountParser.events(input).items.first)
        try check(row("remote:" + event.id, model: event.modelID, media: event.presentation),
                  path, events: [event], file: file, line: line)
    }

    func testBoostReceiptsAndTokensOpenBoostScreenIncludingSavedObservations() throws {
        let boost = row("model:99:boosts:11", model: "99", media: .init(metric: .boosts, delta: 1))
        XCTAssertEqual(boost.notificationTitle, "+1 boost")
        try check(boost, "boost")
        try check(row("model:99:boosts:11", model: "99"), "boost")
        try checkEvent(#"{"id":1,"type":501}"#, "boost")
        try checkEvent(#"{"id":2,"type":502}"#, "boost")
        try checkEvent(#"{"id":3,"type":503,"pointDesignBoosted":{"designInfo":{"id":99}}}"#, "boost")
        try check(row("remote:4", media: .init(eventFields: ["boostTokenType":"501"], kind: .system)), "boost")
    }

    func testBalancesAndMessagesGoToTheirOwnPages() throws {
        try check(row("direct:123"), "my/message")
        for metric in RewardMetric.allCases {
            let expected = [.totalPoints, .regularPoints, .exclusivePoints, .cashEstimate].contains(metric)
                ? "points?type=Transactions" : "my/creator-center/payment/income"
            try check(row("balance:\(metric.rawValue):10"), expected)
            try check(row("balance:legacy", media: .init(rewardMetric: metric)), expected)
        }
    }

    func testDiscussionUsesThreadIdentityAndCorrectReplyType() throws {
        try checkEvent(#"{"id":1,"type":201,"designCommented":{"designInfo":{"id":21},"commentInfo":{"id":42}}}"#,
                       "models/21?replyId=42&replyType=1")
        try checkEvent(#"{"id":2,"type":251,"instRating":{"designId":21,"id":43}}"#,
                       "models/21?replyId=43&replyType=2")
        try checkEvent(#"{"id":3,"type":202,"commentReplied":{"designInfo":{"id":21},"commentReply":{"id":44}}}"#,
                       "models/21?replyId=44&replyType=4")
        try checkEvent(#"{"id":4,"type":254,"instanceRatingRemind":{"designInfo":{"id":21},"instanceInfo":{"id":45}}}"#,
                       "models/21#profileId-45")
    }

    func testMissingConflictingOrUnsafeDataCannotOpenWrongDiscussion() throws {
        try checkEvent(#"{"id":91,"type":201,"designCommented":{"designInfo":{"id":21}}}"#, "my/notification/comments")
        try checkEvent(#"{"id":92,"type":201,"designCommented":{"designId":21,"commentInfo":{"id":"42&unsafe=1"}}}"#,
                       "my/notification/comments")
        let old = row("remote:1", model: "21", media: .init(eventFields: ["replyID":"44"], kind: .reply))
        var fresh = AccountEvent(id: "1", kind: .reply, rawType: "202", title: "", detail: "", modelID: "21")
        try check(old, "models/21?replyId=44&replyType=4", events: [fresh])
        fresh.modelID = "22"
        try check(old, "my/notification/comments", events: [fresh])
        for invalid in ["0", "000", "12\n", "../redirect", "5?replyId=9", "９", String(repeating: "7", count: 33)] {
            try check(row("remote:7", model: invalid, media: .init(kind: .model)), "my/notification/3DModel")
        }
    }

    func testSupportTicketOrListWhenOnlyInternalIDExists() throws {
        try checkEvent(#"{"id":1,"type":414,"ticketCustomerServiceReplyMW":{"troubleId":"MU88"}}"#, "my/support/tickets/MU88")
        try checkEvent(#"{"id":2,"type":416,"ticketCloseOverdueMW":{"id":"MU89"}}"#, "my/support/tickets/MU89")
        try checkEvent(#"{"id":3,"type":416,"ticketCloseOverdueMW":{"troubleId":45}}"#, "my/support/tickets")
        try checkEvent(#"{"id":4,"type":414,"ticketCustomerServiceReplyMW":{"id":"MU12/../path"}}"#, "my/support/tickets")
    }

    func testModelProfileAndCategoryFallbacks() throws {
        try check(row("model:44:likes:5", model: "44"), "models/44")
        try check(row("profile:2:followers:milestone:100"), "@sample")
        try checkEvent(#"{"id":1,"type":815}"#, "@sample")
        let sections: [EventKind:String] = [.model:"3DModel", .comment:"comments", .reply:"comments",
            .mention:"comments", .device:"family-hub", .community:"community", .crowdfunding:"paid-content", .system:"system"]
        for (kind, section) in sections {
            try check(row("remote:1", media: .init(kind: kind)), "my/notification/" + section)
        }
        let unknown = row("remote:2", media: .init(content: "https://example.invalid/", kind: .other))
        XCTAssertNil(ActivityLinks.destination(for: unknown, followers: [], events: [], profileHandle: nil))
        XCTAssertEqual(ActivityLinks.notificationDestination(for: unknown.id, activities: [unknown], followers: []), .activity)
    }

    func testSummaryOnlyOpensWebWhenEveryItemHasOneCommonDestination() throws {
        let rows = [row("direct:1"), row("direct:2"), row("remote:3", media: .init(kind: .boost)), row("followers:4,5")]
        let messages = try XCTUnwrap(URL(string: "https://makerworld.com/en/my/message"))
        func destination(_ id: String) -> ActivityLinks.NotificationDestination {
            ActivityLinks.notificationDestination(for: id, activities: rows, followers: [])
        }
        XCTAssertEqual(destination("direct:1|direct:2"), .website(messages))
        XCTAssertEqual(destination("direct:1|remote:3"), .activity)
        XCTAssertEqual(destination("direct:1|direct:missing"), .activity)
        XCTAssertEqual(destination("direct:1|"), .activity)
        XCTAssertEqual(destination("followers:4,5"), .followers)
    }
}
