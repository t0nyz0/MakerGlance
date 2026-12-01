import Foundation

public enum LocalControls {
    // A SQLite commit can suspend the UI actor. Preserve controls edited while
    // that observation was saving, without replacing newly ingested API data.
    @discardableResult public static func preserve(from current: LibraryState, in observation: inout LibraryState) -> Bool {
        var changed = false
        do { changed = try DirectMessageObservation.preserve(from: current, in: &observation) }
        catch {
            // SQLite rejects this incompatible observation before acceptance.
            // Keep the existing DM portion if a caller merges it directly.
            if observation.account == nil { observation.account = current.account }
            observation.account?.directMessages = current.account?.directMessages
            observation.activity.removeAll { $0.id.hasPrefix("direct:") }
            observation.activity += current.activity.filter { $0.id.hasPrefix("direct:") }
            observation.activity = Array(observation.activity.sorted { $0.date > $1.date }.prefix(1000))
            changed = true
        }
        if observation.preferences != current.preferences { observation.preferences = current.preferences; changed = true }
        for (id, rule) in current.watches where observation.watches[id] != rule { observation.watches[id] = rule; changed = true }
        if let preferences = current.account?.preferences, observation.account != nil, observation.account?.preferences != preferences {
            let disabled = (observation.account?.preferences.eventNotifications ?? []).subtracting(preferences.eventNotifications)
            removeRemoteActivities(for: disabled, in: &observation)
            observation.account?.preferences = preferences; changed = true
        }
        let dismissed = (observation.dismissedActivityIDs ?? []).union(current.dismissedActivityIDs ?? [])
        if observation.dismissedActivityIDs != dismissed { observation.dismissedActivityIDs = dismissed; changed = true }
        let count = observation.activity.count
        observation.activity.removeAll { dismissed.contains($0.id) }
        if observation.activity.count != count { changed = true }
        let read = Set(current.activity.filter(\.isRead).map(\.id))
        for i in observation.activity.indices where !observation.activity[i].isRead && read.contains(observation.activity[i].id) {
            observation.activity[i].isRead = true; changed = true
        }
        if let history = current.printHistory, history.accountID == observation.preferences.userID,
            (history.lastSync ?? .distantPast) > (observation.printHistory?.lastSync ?? .distantPast) {
            observation.printHistory = history; changed = true
        }
        return changed
    }

    @discardableResult public static func removeRemoteActivities(for kinds: Set<EventKind>, in state: inout LibraryState) -> Set<String> {
        guard !kinds.isEmpty else { return [] }
        let knownKinds = Dictionary((state.account?.events ?? []).map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let ids = Set(state.activity.compactMap { activity -> String? in
            guard activity.id.hasPrefix("remote:"),
                  let kind = activity.presentation?.kind ?? knownKinds[String(activity.id.dropFirst("remote:".count))],
                  kinds.contains(kind) else { return nil }
            return activity.id
        })
        guard !ids.isEmpty else { return [] }
        state.dismissedActivityIDs = (state.dismissedActivityIDs ?? []).union(ids)
        state.activity.removeAll { ids.contains($0.id) }
        return ids
    }
}
