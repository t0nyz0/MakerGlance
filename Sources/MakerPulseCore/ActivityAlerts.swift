import Foundation

public enum ActivityAlerts {
    public static let requestActivityIDsKey = "MakerGlanceActivityIDs"

    public static func requestIncludesActivity(
        identifier: String, recordedIDs: [String]?, matching ids: Set<String>
    ) -> Bool {
        if let recordedIDs { return !ids.isDisjoint(with: recordedIDs) }
        // Older versions joined event IDs into the system notification ID.
        if ids.contains(identifier) { return true }
        return identifier.split(separator: "|").contains { ids.contains(String($0)) }
    }

    @discardableResult
    public static func markRead(_ ids: Set<String>? = nil, in state: inout LibraryState) -> Bool {
        var changed = false
        for index in state.activity.indices where !state.activity[index].isRead {
            if let ids, !ids.contains(state.activity[index].id) { continue }
            state.activity[index].isRead = true
            changed = true
        }
        return changed
    }

    private static func allowedByPreferences(_ event: Activity, in state: LibraryState) -> Bool {
        if event.id.hasPrefix("followers:") { return state.preferences.notifyFollowers }
        if event.id.hasPrefix("profile:"), event.id.contains(":milestone:") { return state.preferences.notifyMilestones }
        if event.id.hasPrefix("direct:") {
            return state.account?.preferences.allowsDirectMessageAlerts ?? true
        }
        if event.id.hasPrefix("remote:"), let kind = event.presentation?.kind,
           !(state.account?.preferences ?? AccountPreferences()).eventNotifications.contains(kind) {
            return false
        }
        if event.id.hasPrefix("balance:") {
            guard let metric = event.presentation?.rewardMetric else { return true }
            return (state.account?.preferences ?? AccountPreferences()).balanceNotifications.contains(metric)
        }
        guard let id = event.modelID, let rule = state.watches[id] else { return true }
        if let metric = event.presentation?.metric { return rule.enabled && rule.allows(metric) }
        if event.presentation?.kind == .boost { return rule.enabled && rule.boosts }
        return true
    }

    // Fetch current rows after any suspended refresh work. Local read/dismiss
    // actions win over queued alerts, and delivery uses the latest enrichment.
    public static func pending(_ queued: [Activity], in state: LibraryState) -> [Activity] {
        let current = Dictionary(state.activity.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        return queued.compactMap { candidate in
            guard seen.insert(candidate.id).inserted,
                !(state.dismissedActivityIDs ?? []).contains(candidate.id),
                let item = current[candidate.id], !item.isRead, allowedByPreferences(item, in: state) else { return nil }
            return item
        }
    }
}
