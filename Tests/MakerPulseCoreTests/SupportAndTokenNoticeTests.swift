import XCTest
@testable import MakerPulseCore

final class SupportAndTokenNoticeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func parse(_ records: String) throws -> [AccountEvent] {
        try AccountParser.events(Data("{\"hits\":[\(records)]}".utf8), group: .system).items
    }

    func testTicketTypesNeedNoPrivateTicketInformation() throws {
        let events = try parse("""
        {"id":1,"type":414,"ticketCustomerServiceReplyMW":{"id":77,"troubleId":88,"content":"PRIVATE_REPLY"}},
        {"id":2,"type":"416","unknownPayload":{"title":"UNRELATED"}},
        {"id":3,"type":415}
        """)
        XCTAssertEqual(events[0].title, "New reply to your support ticket")
        XCTAssertEqual(events[1].title, "Support ticket temporarily closed")
        XCTAssertTrue(events[1].detail.contains("inactivity"))
        XCTAssertEqual(events[2].title, "MakerWorld update (415)")
        for event in events {
            XCTAssertEqual(event.kind, .system)
            XCTAssertNil(event.modelID)
            XCTAssertNil(event.presentation?.eventFields)
            XCTAssertNil(event.presentation?.boostExpiryText)
            XCTAssertFalse(event.detail.contains("PRIVATE_REPLY"))
            XCTAssertFalse(event.detail.contains("UNRELATED"))
        }
    }

    func testExistingTicketRepairPreservesRichDetailsAndDismissals() throws {
        var events = try parse(#"{"id":"a","type":414},{"id":"b","type":416}"#)
        events[0].title = "MakerWorld update (414)"
        events[0].detail = "Previously verified reply summary"
        events[1].title = "MakerWorld update (416)"
        events[1].detail = "MakerWorld event type 416. Details are unavailable for this event type."
        var state = LibraryState()
        _ = AccountAnalytics.ingestEvents(events, into: &state, at: now)
        state.activity.removeAll { $0.id == "remote:b" }
        state.dismissedActivityIDs = ["remote:b"]
        let before = state.activity.map(\.isRead)
        XCTAssertEqual(AccountAnalytics.repairEventDescriptions(in: &state), 2)
        XCTAssertEqual(state.account?.events.first { $0.id == "b" }?.title, "Support ticket temporarily closed")
        let sparse = try parse(#"{"id":"a","type":414},{"id":"b","type":416}"#)
        XCTAssertTrue(AccountAnalytics.ingestEvents(sparse, into: &state, at: now).isEmpty)
        XCTAssertEqual(state.activity.map(\.id), ["remote:a"])
        XCTAssertEqual(state.activity.map(\.isRead), before)
        XCTAssertEqual(state.activity.first?.title, "New reply to your support ticket")
        XCTAssertTrue(state.activity.first?.detail.hasPrefix("Previously verified reply summary") == true)
        XCTAssertEqual(state.dismissedActivityIDs, ["remote:b"])
        XCTAssertEqual(AccountAnalytics.repairEventDescriptions(in: &state), 0)
    }

    func testOnlyUnambiguousTicketNumbersAndNumericProfileIDsAreRetained() throws {
        let events = try parse("""
        {"id":1,"type":414,"ticketCustomerServiceReplyMW":{"id":99,"troubleId":"MU123"}},
        {"id":2,"type":416,"ticketCloseOverdueMW":{"id":"MU456","troubleId":"MU456"}},
        {"id":3,"type":414,"ticketCustomerServiceReplyMW":{"id":"MU123","troubleId":"MU456"}},
        {"id":4,"type":416,"ticketCloseOverdueMW":{"id":"MU1/unsafe","troubleId":"MU111111111111111111111111111111111"}},
        {"id":5,"type":254,"instanceRatingRemind":{"instanceInfo":{"id":7},"designInfo":{"id":8}}},
        {"id":6,"type":254,"instanceRatingRemind":{"instanceInfo":{"id":"42?other=1"}}},
        {"id":7,"type":416,"ticketCloseOverdueMW":{"id":"MU789"}}
        """)
        XCTAssertEqual(events.map { $0.presentation?.eventFields?["supportTicketID"] },
                       ["MU123", "MU456", nil, nil, nil, nil, "MU789"])
        XCTAssertEqual(events[4].presentation?.eventFields?["instanceID"], "7")
        XCTAssertEqual(events[4].modelID, "8")
        XCTAssertNil(events[5].presentation?.eventFields?["instanceID"])
        let conflict = InboxEventParser.enriching(events[2], from: events[0])
        XCTAssertNil(conflict.presentation?.eventFields?["supportTicketID"])
        XCTAssertNil(events[0].presentation?.merging(conflict.presentation).eventFields?["supportTicketID"])
        let recovered = InboxEventParser.enriching(events[0], from: conflict)
        XCTAssertEqual(recovered.presentation?.eventFields?["supportTicketID"], "MU123")
        XCTAssertNil(recovered.presentation?.eventFields?["ticketConflict"])
        let partial = try parse(#"{"id":1,"type":414}"#)[0]
        XCTAssertEqual(InboxEventParser.enriching(partial, from: events[0]).presentation?.eventFields?["supportTicketID"], "MU123")
    }

    func testTokenExpiryUsesAnExplicitInstantAndSurvivesSparseRefresh() throws {
        let rows = try parse("""
        {"id":1,"type":501,"pointBoostingRightGet":{"expireAt":"2027-03-09T15:30:00Z"}},
        {"id":2,"type":502,"pointBoostingRightExpireRemind":{"expireAt":"2027-03-09T10:30:00.000-05:00"}}
        """)
        let instant = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-09T15:30:00Z"))
        let expected = "Expires \(instant.formatted(date: .abbreviated, time: .shortened))"
        let sparse = try parse(#"{"id":1,"type":501,"pointBoostingRightGet":{"expireAt":"not a date"}},{"id":2,"type":502}"#)
        for (row, refresh) in zip(rows, sparse) {
            XCTAssertEqual(row.detail, expected)
            XCTAssertEqual(row.presentation?.boostExpiryText, expected)
            let enriched = InboxEventParser.enriching(refresh, from: row)
            XCTAssertEqual(enriched.detail, expected)
            XCTAssertEqual(enriched.presentation?.boostExpiryText, expected)
            XCTAssertNil(InboxEventParser.upgrade(enriched))
        }
    }

    func testNoInventedTokenDeadlineOrQuantity() throws {
        let rows = try parse("""
        {"id":1,"type":501,"pointBoostingRightGet":{"expireAt":"2027-03-09T15:30:00"}},
        {"id":2,"type":502,"pointBoostingRightExpireRemind":{"expireAt":"2027-03-09"}},
        {"id":3,"type":501,"other":{"expireAt":"2027-03-09T15:30:00Z"}}
        """)
        for event in rows {
            XCTAssertNil(event.presentation?.boostExpiryText)
            XCTAssertNil(event.presentation?.eventFields?["expiry"])
            XCTAssertTrue(event.detail.contains("unavailable"))
        }
        let other = ActivityPresentation(eventFields: ["expiry": "2027-03-09T15:30:00Z"], kind: .system)
        XCTAssertNil(other.boostExpiryText)
    }

    func testOldTokenTemplatesRepairedOnceAcrossRestart() throws {
        let raw = "2027-03-09T15:30:00Z"
        let events = [("501", "Boost tokens received"), ("502", "Boost token expiry reminder")].map { type, title in
            let detail = "\(title). · Expires: \(raw)"
            return AccountEvent(id: type, kind: .system, rawType: type, title: title, detail: detail, occurredAt: now,
                presentation: ActivityPresentation(content: detail, eventFields: type == "501" ? ["expiry": raw] : nil, kind: .system))
        }
        var state = LibraryState()
        _ = AccountAnalytics.ingestEvents(events, into: &state, at: now)
        XCTAssertEqual(AccountAnalytics.repairEventDescriptions(in: &state), 2)
        state = try JSONDecoder().decode(LibraryState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(AccountAnalytics.repairEventDescriptions(in: &state), 0)
        XCTAssertEqual(state.activity.count, 2)
        for activity in state.activity {
            XCTAssertTrue(activity.isRead)
            XCTAssertEqual(activity.presentation?.eventFields?["expiry"], raw)
            XCTAssertEqual(activity.detail, activity.presentation?.boostExpiryText)
            XCTAssertFalse(activity.detail.contains(raw))
        }
    }
}
