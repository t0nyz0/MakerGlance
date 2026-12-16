import Foundation

public enum ActivityLinks {
    public enum NotificationDestination: Equatable, Sendable {
        case profile(URL)
        case website(URL)
        case followers
        case activity
    }

    public static func followerProfile(for activity: Activity, followers: [Follower]) -> URL? {
        guard activity.id.hasPrefix("followers:") else { return nil }
        let ids = activity.id.dropFirst("followers:".count).split(separator: ",", omittingEmptySubsequences: false)
        // A grouped update must not silently choose one person's profile.
        guard ids.count == 1, let id = ids.first, !id.isEmpty else { return nil }
        let follower = followers.first { $0.id == id }
        let media = activity.presentation
        guard follower != nil || media?.actorID == nil || media?.actorID == String(id) else { return nil }
        if let follower { return follower.profileHandle.flatMap(makerProfile(handle:)) }
        // Older rows could copy a display name into the handle field.
        guard let handle = media?.actorHandle, handle != media?.actorName else { return nil }
        return makerProfile(handle: handle)
    }

    public struct Destination: Equatable, Sendable {
        public let url: URL
        public let label: String

        fileprivate init(_ url: URL, _ label: String) {
            self.url = url
            self.label = label
        }
    }

    public static let pointsTransactions = URL(string: "https://makerworld.com/en/points?type=Transactions")!

    // Build only known MakerWorld paths. Never open a URL supplied in a
    // notification, a post, a comment or a message.
    public static func destination(for activity: Activity, followers: [Follower], events: [AccountEvent],
                                   profileHandle: String?) -> Destination? {
        func page(_ path: String, _ label: String) -> Destination? {
            URL(string: "https://makerworld.com/en/" + path).map { Destination($0, label) }
        }
        func numeric(_ id: String?) -> String? {
            guard let id, (1...32).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }),
                  id.contains(where: { $0 != "0" }) else { return nil }
            return id
        }
        let key = activity.id
        let media = activity.presentation
        if key.hasPrefix("followers:") {
            return followerProfile(for: activity, followers: followers).map { Destination($0, "Open follower's profile on MakerWorld") }
        }
        if key.hasPrefix("direct:") { return page("my/message", "Open direct messages on MakerWorld") }
        if key.hasPrefix("balance:") {
            let parts = key.split(separator: ":")
            guard let metric = media?.rewardMetric ?? (parts.count == 3 ? RewardMetric(rawValue: String(parts[1])) : nil) else { return nil }
            if metric.isCash && metric != .cashEstimate {
                return page("my/creator-center/payment/income", "Open Incentive & Payout on MakerWorld")
            }
            return Destination(pointsTransactions, "Open points transactions on MakerWorld")
        }
        func ownProfile() -> Destination? {
            profileHandle.flatMap(makerProfile(handle:)).map { Destination($0, "Open your MakerWorld profile") }
        }
        if key.hasPrefix("profile:") { return ownProfile() }
        let remote = key.hasPrefix("remote:")
        guard remote || key.hasPrefix("model:") else { return nil }
        let sourceID = String(key.dropFirst("remote:".count))
        let event = remote ? events.first { $0.id == sourceID } : nil
        let kind = event?.kind ?? media?.kind
        let type = event?.rawType
        let sameModel = event?.modelID == nil || activity.modelID == nil || event?.modelID == activity.modelID
        let fields = event?.presentation?.eventFields ?? (sameModel ? media?.eventFields : nil)
        let legacyBoost = !remote && media?.metric == nil && numeric(activity.modelID).map {
            key.hasPrefix("model:\($0):boosts:")
        } == true
        if legacyBoost || media?.metric == .boosts || kind == .boost || type == "501" || type == "502" || type == "503" ||
            ["501", "502"].contains(fields?["boostTokenType"] ?? "") {
            return page("boost", "Open Boost Tokens on MakerWorld")
        }
        if type == "414" || type == "416" {
            var path = "my/support/tickets"
            if let ticket = fields?["supportTicketID"], ticket.hasPrefix("MU"), numeric(String(ticket.dropFirst(2))) != nil {
                path += "/" + ticket
            }
            return page(path, "Open support tickets on MakerWorld")
        }
        if type == "815", let profile = ownProfile() { return profile }
        let model = numeric(event?.modelID ?? activity.modelID)
        if let model, let reply = numeric(fields?["replyID"]),
           let replyType = ["201": "1", "251": "2", "202": "4"][type ?? ""] {
            return page("models/\(model)?replyId=\(reply)&replyType=\(replyType)", "Open this discussion on MakerWorld")
        }
        if let model, type == "254", let instance = numeric(fields?["instanceID"]) {
            return page("models/\(model)#profileId-\(instance)", "Open this print profile on MakerWorld")
        }
        if let model, kind == .model || !remote {
            return page("models/" + model, "Open this model on MakerWorld")
        }
        let section: (String, String)
        switch kind {
        case .comment, .reply, .mention: section = ("comments", "comments and ratings")
        case .model: section = ("3DModel", "model notifications")
        case .system: section = ("system", "system notifications")
        case .community: section = ("community", "community notifications")
        case .crowdfunding: section = ("paid-content", "crowdfunding notifications")
        case .device: section = ("family-hub", "Family Hub")
        case .boost, .other, nil: return nil
        }
        return page("my/notification/" + section.0, "Open " + section.1 + " on MakerWorld")
    }

    public static func notificationDestination(for identifier: String, activities: [Activity], followers: [Follower],
                                               events: [AccountEvent] = [], profileHandle: String? = nil) -> NotificationDestination {
        let ids = identifier.split(separator: "|", omittingEmptySubsequences: false)
        // A summary can open the web only if every member resolves to the same place.
        if ids.count > 1 {
            let rows = Dictionary(activities.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var common: URL?
            for id in ids {
                guard !id.isEmpty, let row = rows[String(id)],
                      let target = destination(for: row, followers: followers, events: events, profileHandle: profileHandle),
                      common == nil || common == target.url else { return .activity }
                common = target.url
            }
            return common.map(NotificationDestination.website) ?? .activity
        }
        if let row = activities.first(where: { $0.id == identifier }) {
            if let target = destination(for: row, followers: followers, events: events, profileHandle: profileHandle) {
                return identifier.hasPrefix("followers:") ? .profile(target.url) : .website(target.url)
            }
            return identifier.hasPrefix("followers:") ? .followers : .activity
        }
        // Older delivered follower alerts may outlive the local row.
        guard identifier.hasPrefix("followers:") else { return .activity }
        let idsFromFollower = identifier.dropFirst("followers:".count).split(separator: ",", omittingEmptySubsequences: false)
        if idsFromFollower.count == 1, let id = idsFromFollower.first, !id.isEmpty,
           let follower = followers.first(where: { $0.id == id }),
           let handle = follower.profileHandle, let url = makerProfile(handle: handle) { return .profile(url) }
        return .followers
    }

    public static func makerProfile(handle: String) -> URL? {
        var normalized = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("@") { normalized.removeFirst() }
        guard !normalized.isEmpty, normalized.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        // Encode one path segment, keeping handles from becoming URL queries,
        // fragments or a different origin. Never use a display name as a handle.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "https://makerworld.com/en/@" + encoded)
    }
}
