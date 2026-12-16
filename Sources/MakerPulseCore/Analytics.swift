import Foundation

public enum Analytics {
    public static func delta(_ metric: Metric, samples: [Sample], current: Counts, since: Date) -> Int? {
        let available = samples.filter { $0.counts[metric] != nil }
        guard let baseline = available.last(where: { $0.date <= since }) ?? available.first, let before = baseline.counts[metric], let now = current[metric] else { return nil }
        return now - before
    }

    // A high-water mark, rather than the previous snapshot, prevents duplicates after
    // temporary count corrections, API retries, restarts, and notification toggles.
    public static func ingestProfile(_ profile: Profile, into state: inout LibraryState, at date: Date) -> [Activity] {
        var events: [Activity] = []
        for metric in Metric.allCases {
            guard let value = profile.counts[metric] else { continue }
            let key = "profile:\(profile.id):\(metric.rawValue)"
            let old = state.highWater[key] ?? value
            let step = max(1, state.preferences.milestoneStep)
            if state.profileImported && state.preferences.notifyMilestones && value / step > old / step {
                let mark = (value / step) * step
                events.append(Activity(id: "\(key):milestone:\(mark)", date: date, title: "\(mark.formatted()) \(metric.title.lowercased())", detail: "@\(profile.handle) reached a new milestone.", symbol: metric.symbol,
                    presentation: ActivityPresentation(actorName: profile.name, actorHandle: profile.handle, actorAvatar: profile.avatar, metric: metric, delta: value - old, originalTimestamp: false)))
            }
            state.highWater[key] = max(old, value)
        }
        state.profile = profile; state.profileImported = true; state.lastProfileSync = date
        return append(events, into: &state)
    }

    public static func ingestModels(_ models: [Design], into state: inout LibraryState, at date: Date) -> [Activity] {
        var events: [Activity] = []
        let previousIDs = Set(state.models.map(\.id))
        var inboxBoosts = InboxBoosts(in: state)
        for model in models {
            if state.watches[model.id] == nil { state.watches[model.id] = WatchRule() }
            let rule = state.watches[model.id] ?? WatchRule()
            for metric in [Metric.likes, .downloads, .boosts, .collections] {
                guard let value = model.counts[metric] else { continue }
                let key = "model:\(model.id):\(metric.rawValue)"
                let old = state.highWater[key] ?? value
                state.highWater[key] = max(old, value)
                let observed = metric == .boosts ? inboxBoosts.consume(modelID: model.id, through: value) : [:]
                if previousIDs.contains(model.id) && value > old && rule.enabled && rule.allows(metric) {
                    var change = value - old
                    var resultingCount = value
                    if !observed.isEmpty {
                        // Keep the inbox row's identity, read and dismissal state.
                        for (count, id) in observed where old < count {
                            change -= 1
                            if let index = state.activity.firstIndex(where: { $0.id == id }) {
                                let details = ActivityPresentation(modelTitle: model.title, modelCover: model.cover, metric: .boosts, delta: 1)
                                state.activity[index].presentation = details.merging(state.activity[index].presentation)
                            }
                        }
                        guard change > 0 else { continue }
                        // A jump can include other boosts. Correlate the
                        // remaining alert with the last unrepresented one.
                        while observed[resultingCount] != nil { resultingCount -= 1 }
                    }
                    // Encode a multi-boost span once. This survives dismissal
                    // without allocating one activity or ID per counter step.
                    let result = metric == .boosts && change > 1 ? "\(old + 1)-\(resultingCount)" : String(resultingCount)
                    events.append(Activity(id: "\(key):\(result)", date: date,
                        title: ModelBadgeCopy.amount(change, metric: metric), detail: model.title,
                        symbol: metric.symbol, modelID: model.id, presentation: ActivityPresentation(modelTitle: model.title, modelCover: model.cover, metric: metric, delta: change, originalTimestamp: false)))
                }
            }
        }
        if state.account?.eventsImported == true { state.account?.pendingInboxBoosts = inboxBoosts }
        state.models = models; state.lastModelSync = date
        let changed = events.contains { $0.presentation?.metric == .boosts } &&
            AccountAnalytics.reconcileBoosts(in: &events, using: state.account?.events ?? []) > 0
        let fresh = append(events, into: &state)
        if changed { state.activity.sort { $0.date > $1.date } }
        return fresh
    }

    // Only call this after a complete, deduplicated crawl. Existing followers have
    // no known follow date. First observed is our observation time, never a claim
    // about the original follow date; a returning follower keeps their first date.
    public static func ingestFollowers(_ followers: [Follower], into state: inout LibraryState, at date: Date) -> [Activity] {
        var saved = Dictionary(state.followers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>(); var newlyObserved: [Follower] = []
        for var follower in followers where seen.insert(follower.id).inserted {
            if let old = saved[follower.id] {
                follower.retainHandle(from: old)
                follower.firstObservedAt = old.firstObservedAt
                follower.baseline = old.baseline
            } else {
                follower.baseline = !state.followersImported
                follower.firstObservedAt = state.followersImported ? date : nil
                if state.followersImported { newlyObserved.append(follower) }
            }
            follower.isFollowing = true; saved[follower.id] = follower
        }
        for id in saved.keys where !seen.contains(id) { saved[id]?.isFollowing = false }
        state.followers = saved.values.sorted { $0.id < $1.id }
        state.followersImported = true; state.lastFollowerSync = date
        guard state.preferences.notifyFollowers, !newlyObserved.isEmpty else { return [] }
        let ids = newlyObserved.map(\.id).sorted().joined(separator: ",")
        let names = newlyObserved.prefix(3).map { follower in
            follower.profileHandle.map { $0.hasPrefix("@") ? $0 : "@\($0)" } ?? follower.name
        }.joined(separator: ", ")
        let first = newlyObserved.count == 1 ? newlyObserved.first : nil
        return append([Activity(id: "followers:\(ids)", date: date,
            title: newlyObserved.count == 1 ? "New follower" : "\(newlyObserved.count) new followers",
            detail: names + (newlyObserved.count > 3 ? " and more" : ""), symbol: "person.badge.plus",
            presentation: ActivityPresentation(actorID: first?.id, actorName: first?.name, actorHandle: first?.profileHandle, actorAvatar: first?.avatar, metric: .followers, delta: newlyObserved.count, originalTimestamp: false))], into: &state)
    }

    private static func append(_ events: [Activity], into state: inout LibraryState) -> [Activity] {
        let existing = Set(state.activity.map(\.id))
        let fresh = events.filter { !existing.contains($0.id) }
        state.activity = Array((fresh.reversed() + state.activity).prefix(1000))
        return fresh
    }
}

public enum Pagination {
    public static func collect<T: Sendable & Identifiable>(limit: Int = 50, maxPages: Int = 500, confirmEndWithoutTotal: Bool = false,
        fetch: @Sendable (Int, Int) async throws -> Page<T>) async throws -> [T] where T.ID: Sendable {
        try await scan(limit: limit, maxPages: maxPages, confirmEndWithoutTotal: confirmEndWithoutTotal, fetch: fetch).items
    }

    static func scan<T: Sendable & Identifiable>(limit: Int = 50, maxPages: Int = 500, confirmEndWithoutTotal: Bool,
        stopEarly: @Sendable ([T], Int) -> Bool = { _, _ in false },
        fetch: @Sendable (Int, Int) async throws -> Page<T>) async throws -> (items: [T], total: Int?, complete: Bool) where T.ID: Sendable {
        var output: [T] = []; var seen = Set<T.ID>(); var offset = 0; var expected: Int?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page = try await fetch(offset, limit)
            try Task.checkCancellation()
            if let total = page.total {
                guard total >= 0, expected == nil || expected == total else { throw PulseError.incomplete("changing API total") }
                expected = total
            }
            let fresh = page.items.filter { seen.insert($0.id).inserted }
            output.append(contentsOf: fresh)
            if let expected, output.count > expected { throw PulseError.incomplete("API entry count") }
            if page.items.isEmpty {
                if let expected, output.count < expected { throw PulseError.incomplete("API") }
                return (output, expected, true)
            }
            if fresh.isEmpty { throw PulseError.incomplete("repeating API page") }
            offset += page.items.count
            if let expected {
                if output.count == expected { return (output, expected, true) }
                if offset == output.count, page.total != nil, stopEarly(output, expected) {
                    return (output, expected, false)
                }
            }
            // Short pages can reflect a lower server cap. For authoritative
            // snapshots require an empty terminal page if no total was supplied.
            if !confirmEndWithoutTotal && expected == nil && page.items.count < limit { return (output, nil, true) }
        }
        throw PulseError.incomplete("API page limit")
    }
}
