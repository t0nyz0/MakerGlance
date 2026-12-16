import Foundation

extension ActivityPresentation {
    /// Reformat the original instant at display time if the Mac changes zones.
    public var boostExpiryText: String? {
        guard kind == .system, let fields = eventFields,
              fields["boostTokenType"] == "501" || fields["boostTokenType"] == "502" else { return nil }
        return InboxEventParser.expiryText(fields["expiry"])
    }
}

// Independently implemented from verified MakerWorld web field names. See
// docs/INBOX_EVENT_SCHEMAS.md; unsupported types deliberately stay explicit.
enum InboxEventParser {
    struct Definition {
        let type: String
        let key: String
        let kind: EventKind
        let title: String
        let summary: String
        var isTicket: Bool { type == "414" || type == "416" }
        var isToken: Bool { type == "501" || type == "502" }
    }
    static let definitions: [Definition] = [
        .init(type: "101", key: "draftSliceFailed", kind: .model, title: "Print-profile slicing failed", summary: "MakerWorld could not slice a draft print profile."),
        .init(type: "104", key: "instancePublished", kind: .model, title: "Print profile published", summary: "A print profile was published on MakerWorld."),
        .init(type: "106", key: "instanceAddToDesign", kind: .model, title: "Print profile added to a model", summary: "A print profile was added to a model on MakerWorld."),
        .init(type: "107", key: "draftImportFinished", kind: .model, title: "Draft import finished", summary: "MakerWorld finished importing drafts. Individual import results are unavailable."),
        .init(type: "254", key: "instanceRatingRemind", kind: .model, title: "Print-profile rating reminder", summary: "MakerWorld is asking you to rate a print profile."),
        .init(type: "368", key: "auditSystem", kind: .system, title: "Copyright review update", summary: "MakerWorld updated a copyright review. Review details are unavailable."),
        .init(type: "401", key: "system", kind: .system, title: "MakerWorld system update", summary: "MakerWorld posted a system message. Message details are unavailable."),
        .init(type: "412", key: "systemForWeb", kind: .system, title: "MakerWorld system update", summary: "MakerWorld posted a system message. Message details are unavailable."),
        .init(type: "414", key: "ticketCustomerServiceReplyMW", kind: .system, title: "New reply to your support ticket", summary: "Open Support Tickets on MakerWorld to read the reply."),
        .init(type: "416", key: "ticketCloseOverdueMW", kind: .system, title: "Support ticket temporarily closed", summary: "MakerWorld closed your ticket due to inactivity. Reply to reopen it."),
        .init(type: "501", key: "pointBoostingRightGet", kind: .system, title: "New Boost Token", summary: "Use this token to boost a model. The expiry date is unavailable."),
        .init(type: "502", key: "pointBoostingRightExpireRemind", kind: .system, title: "Boost token expiry reminder", summary: "MakerWorld sent a boost token expiry reminder. The expiry date is unavailable."),
        .init(type: "604", key: "communityPostFollowingLatest", kind: .community, title: "New community post", summary: "A creator you follow posted to the community."),
        .init(type: "811", key: "newSubscriberForCreator", kind: .system, title: "New subscriber", summary: "Someone subscribed to your membership. Subscriber and tier details are unavailable."),
        .init(type: "815", key: "newBadgeReceived", kind: .system, title: "New badge received", summary: "MakerWorld awarded you a badge. Badge details are unavailable.")
    ]

    static func definition(for type: String) -> Definition? { definitions.first { $0.type == type } }

    fileprivate static func expiryText(_ raw: String?) -> String? {
        // A bare date or a clock time without an offset is not a verified instant.
        guard let raw,
              raw.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})/) != nil,
              let date = JSONNode.text(raw).date else { return nil }
        return "Expires \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    static func parse(_ event: JSONNode, id: String, type: String) -> AccountEvent? {
        guard let definition = definition(for: type) else { return nil }
        let payload = event[definition.key]
        if definition.isTicket || definition.isToken {
            // Route only by an unambiguous MakerWorld ticket number.
            // Never store correspondence or synthesize a prefix for numeric IDs.
            var fields: [String: String] = [:]
            var content: String?
            if definition.isTicket {
                let candidates = Set([payload["troubleId"].string, payload["id"].string].compactMap { $0 }
                    .filter { $0.wholeMatch(of: /MU[0-9]{1,32}/) != nil })
                if candidates.count == 1 { fields["supportTicketID"] = candidates.first }
                if candidates.count > 1 { fields["ticketConflict"] = "true" }
            } else {
                fields["boostTokenType"] = type
                if let raw = text(payload["expireAt"]), let expiry = expiryText(raw) {
                    fields["expiry"] = raw
                    content = expiry
                }
            }
            let time = event["createTime"].date
            let media = ActivityPresentation(content: content, eventFields: fields.isEmpty ? nil : fields,
                                             kind: definition.kind, originalTimestamp: time != nil)
            return AccountEvent(id: id, kind: definition.kind, rawType: type, title: definition.title,
                                detail: content ?? definition.summary, occurredAt: time, presentation: media)
        }
        var actor = event["from"]
        if type == "811" { actor = payload["userInfo"] }
        if type == "604" { actor = payload["user"] }
        let design = payload["designInfo"], profile = payload["instanceInfo"]
        let draft = payload["draftInfo"], system = payload["systemInfo"]
        let name = text(actor["name"])
        let modelTitle = text(design["title"]) ?? text(draft["designTitle"])
        let profileTitle = text(profile["title"]) ?? text(draft["instanceTitle"])
        let values: [String: String?] = ["name": name, "model": modelTitle, "profile": profileTitle,
            "tier": text(payload["membershipLevelInfo"]["title"]),
            "title": text(system["title"]), "body": text(system["newContent"]),
            "review": text(payload["content"]), "reviewDetail": text(payload["contentDetail"]), "reviewAction": text(payload["opDesc"]),
            "badge": text(payload["badgeTitle"]), "milestone": text(payload["sparkAward"]["milestone"]),
            "imported": text(payload["draftImportInfo"]["successNum"]), "failed": text(payload["draftImportInfo"]["failedNum"])]
        var fields = values.compactMapValues { $0 }
        if type == "254", let id = profile["id"].string, id.wholeMatch(of: /[1-9][0-9]{0,31}/) != nil {
            fields["instanceID"] = id
        }
        let display = render(fields, definition: definition)
        let media = ActivityPresentation(actorID: actor["uid"].string ?? actor["id"].string,
            actorName: name, actorHandle: text(actor["handle"]), actorAvatar: actor["avatar"].string,
            modelTitle: modelTitle, modelCover: design["cover"].string ?? design["coverUrl"].string,
            content: display.content, eventFields: fields.isEmpty ? nil : fields,
            kind: definition.kind, originalTimestamp: event["createTime"].date != nil)
        return AccountEvent(id: id, kind: definition.kind, rawType: type, title: display.title, detail: display.detail,
            occurredAt: event["createTime"].date, modelID: design["id"].string, presentation: media)
    }

    private static func render(_ fields: [String: String], definition: Definition) -> (title: String, detail: String, content: String?) {
        let name = fields["name"], tier = fields["tier"]
        var title = definition.title
        var pieces: [String] = []
        switch definition.type {
        case "811":
            if let name, let tier { pieces = ["\(name) subscribed to your \(tier) tier."] }
            else if let name { pieces = ["\(name) subscribed to your membership. Tier details are unavailable."] }
            else if let tier { pieces = ["Someone subscribed to your \(tier) tier. Subscriber details are unavailable."] }
        case "501", "502":
            if let expiry = expiryText(fields["expiry"]) { pieces = [expiry] }
        case "401", "412":
            title = fields["title"] ?? title
            pieces = [fields["body"]].compactMap { $0 }
        case "368":
            pieces = [fields["review"], fields["reviewDetail"], fields["reviewAction"]].compactMap { $0 }
        case "815":
            if let badge = fields["badge"] { pieces = ["Badge received: \(badge)"] }
            if let milestone = fields["milestone"] { pieces.append("Print milestone: \(milestone)") }
        case "107":
            let imported = fields["imported"], failed = fields["failed"]
            pieces = [imported.map { "Imported: \($0)" }, failed.map { "Failed: \($0)" }].compactMap { $0 }
        case "604":
            if let name { pieces = ["\(name) posted to the community."] }
        default:
            pieces = [name, fields["model"], fields["profile"]].compactMap { $0 }
        }
        let detail = String((pieces.isEmpty ? definition.summary : pieces.joined(separator: " · ")).prefix(2000))
        return (String(title.prefix(300)), detail, pieces.isEmpty ? nil : detail)
    }

    static func enriching(_ incoming: AccountEvent, from old: AccountEvent) -> AccountEvent {
        guard old.rawType == incoming.rawType, let definition = definition(for: incoming.rawType) else { return incoming }
        var result = incoming
        result.modelID = incoming.modelID ?? old.modelID
        result.occurredAt = incoming.occurredAt ?? old.occurredAt
        result.presentation = (old.presentation ?? ActivityPresentation()).merging(incoming.presentation)
        if old.occurredAt != nil { result.presentation?.originalTimestamp = true }
        if let fields = result.presentation?.eventFields, !definition.isTicket,
           !definition.isToken || fields["expiry"] != nil {
            let display = render(fields, definition: definition)
            result.title = display.title; result.detail = display.detail
            result.presentation?.content = display.content
        } else {
            if incoming.detail == definition.summary, !old.detail.hasPrefix("MakerWorld event type ") { result.detail = old.detail }
            if incoming.title == definition.title, !old.title.hasPrefix("MakerWorld update (") { result.title = old.title }
        }
        return result
    }

    // Only upgrade templates produced by older versions. A previously verified
    // richer description must survive either a migration or a sparse refresh.
    static func upgrade(_ event: AccountEvent) -> AccountEvent? {
        guard let definition = definition(for: event.rawType) else { return nil }
        let generic = event.title == "MakerWorld update (\(event.rawType))"
        let unavailable = event.detail == "MakerWorld event type \(event.rawType). Details are unavailable for this event type."
        var result = event
        if definition.isToken, event.presentation?.eventFields?["boostTokenType"] == nil {
            let receipt = definition.type == "501"
            let oldTitle = receipt ? "Boost tokens received" : definition.title
            let oldSummary = receipt ? "MakerWorld reports new boost tokens. Token and expiry details are unavailable." : definition.summary
            guard generic || event.title == oldTitle || event.title == definition.title else { return nil }
            var fields = event.presentation?.eventFields ?? [:]
            let oldPrefix = oldTitle + ". · Expires: "
            guard unavailable || event.detail == oldSummary || event.detail == definition.summary ||
                  event.detail.hasPrefix(oldPrefix) else { return nil }
            if fields["expiry"] == nil, event.detail.hasPrefix(oldPrefix) {
                let raw = String(event.detail.dropFirst(oldPrefix.count))
                if expiryText(raw) != nil { fields["expiry"] = raw }
            }
            fields["boostTokenType"] = event.rawType
            let display = render(fields, definition: definition)
            result.title = display.title; result.detail = display.detail; result.kind = definition.kind
            result.presentation = (event.presentation ?? ActivityPresentation()).merging(
                ActivityPresentation(content: display.detail, eventFields: fields, kind: definition.kind))
            return result
        }
        guard generic else { return nil }
        result.title = definition.title; result.kind = definition.kind
        if unavailable { result.detail = definition.summary }
        result.presentation = (event.presentation ?? ActivityPresentation()).merging(ActivityPresentation(kind: definition.kind))
        return result
    }

    static func text(_ value: JSONNode) -> String? {
        guard let string = value.string else { return nil }
        let clean = string.replacingOccurrences(of: "<(script|style)\\b[^>]*>[\\s\\S]*?</\\1\\s*>", with: " ", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return clean.isEmpty ? nil : String(clean.prefix(2000))
    }
}
