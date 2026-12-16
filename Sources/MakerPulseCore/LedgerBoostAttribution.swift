import Foundation

// Attached only to already-visible model alerts. Preserve the observation
// metadata so a late inbox event or competing receipt can replace a fallback
// without changing the alert's identity, read state or dismissal.
struct LedgerBoostOrigin: Codable, Equatable, Sendable {
    let previousAt: Date
    let observedAt: Date
    let detail: String
    let presentation: ActivityPresentation

    func restore(_ row: inout Activity) {
        row.date = observedAt
        row.detail = detail
        row.presentation = presentation
    }
}

struct BoostPoll: Sendable {
    let index: Int
    let activityID: String
    let modelID: String
    let count: Int
    let observedAt: Date

    init?(_ row: Activity, index: Int, origin: LedgerBoostOrigin?) {
        guard let model = row.modelID, !model.isEmpty, let media = origin?.presentation ?? row.presentation,
              media.metric == .boosts, media.delta == 1, media.originalTimestamp == false, media.kind == nil,
              media.actorID == nil, media.actorName == nil, media.actorHandle == nil, media.actorAvatar == nil,
              let suffix = row.id.split(separator: ":").last, let count = Int(suffix), count > 0,
              row.id == "model:\(model):boosts:\(count)" else { return nil }
        self.index = index
        activityID = row.id
        modelID = model
        self.count = count
        observedAt = origin?.observedAt ?? row.date
    }
}

// Index the evidence once per import. A receipt with a missing actor or
// amount still competes with other receipts. Never guess which one won.
private struct BoostEvidence {
    struct Entry {
        let date: Date
        let receipt: RewardTransaction?
    }

    var entries: [String: [Entry]] = [:]
    var undated = Set<String>()
    var direct = Set<String>()

    init(account: AccountState, models: Set<String>) {
        for receipt in account.transactions where receipt.type == "boost_exchange_point" {
            let model = receipt.modelID ?? ""
            guard model.isEmpty || models.contains(model) else { continue }
            guard let date = receipt.createdAt ?? receipt.date else { undated.insert(model); continue }
            entries[model, default: []].append(Entry(date: date, receipt: receipt))
        }
        for event in account.events where event.kind == .boost {
            let model = event.modelID ?? ""
            guard model.isEmpty || models.contains(model) else { continue }
            if let key = event.metricCorrelationID { direct.insert(key) }
            if let time = event.occurredAt {
                entries[model, default: []].append(Entry(date: time, receipt: nil))
            } else if event.metricCorrelationID == nil {
                undated.insert(model)
            }
        }
        for model in entries.keys { entries[model]?.sort { $0.date < $1.date } }
    }

    private func within(_ model: String, after start: Date, through end: Date) -> ArraySlice<Entry> {
        guard let rows = entries[model] else { return [] }
        var low = 0, high = rows.count
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].date <= start { low = mid + 1 } else { high = mid }
        }
        // Two competing records are enough to rule out a unique match.
        return rows[low...].prefix(2).prefix { $0.date <= end }
    }

    func receipt(for poll: BoostPoll, after start: Date) -> RewardTransaction? {
        guard !direct.contains(poll.activityID), !undated.contains(poll.modelID), !undated.contains(""),
              within("", after: start, through: poll.observedAt).isEmpty else { return nil }
        let rows = within(poll.modelID, after: start, through: poll.observedAt)
        guard rows.count == 1, let receipt = rows.first?.receipt, receipt.createdAt != nil,
              let media = receipt.presentation, !(media.actorName ?? media.actorHandle ?? "").isEmpty else { return nil }
        let changes = [receipt.regularChange, receipt.exclusiveChange, receipt.totalChange].compactMap { $0 }
        guard changes.allSatisfy({ $0 >= 0 }), changes.contains(where: { $0 > 0 }) else { return nil }
        return receipt
    }
}

extension AccountAnalytics {
    // Inbox evidence takes precedence even if the ledger is unavailable on
    // this refresh. Never carry a fallback actor's handle into an inbox row.
    @discardableResult static func preferInboxBoosts(in rows: inout [Activity], events: [AccountEvent],
                                                      account: inout AccountState) -> Int {
        guard var origins = account.ledgerBoostOrigins, !origins.isEmpty else { return 0 }
        var count = 0
        for i in rows.indices {
            let id = rows[i].id
            guard let origin = origins[id], let model = rows[i].modelID else { continue }
            let competing = events.first { event in
                guard event.kind == .boost, event.modelID == model else { return false }
                return event.metricCorrelationID == id || event.occurredAt.map { $0 > origin.previousAt && $0 <= origin.observedAt } == true
            }
            guard let competing else { continue }
            origin.restore(&rows[i])
            if competing.metricCorrelationID == id {
                rows[i].detail = competing.detail
                rows[i].presentation = origin.presentation.merging(competing.presentation)
            }
            origins[id] = nil
            count += 1
        }
        if count > 0 { account.ledgerBoostOrigins = origins.isEmpty ? nil : origins }
        return count
    }

    /// Annotate a single observed +1 only when a unique positive reward for
    /// the same model was posted between the exact pair of public readings.
    /// No new activity, delivery or changes to samples or rewards.
    @discardableResult public static func repairLedgerBoosts(in state: inout LibraryState, storage: Storage) async -> Int {
        guard let account = state.account else { return 0 }
        let prior = account.ledgerBoostOrigins ?? [:]
        let polls = state.activity.indices.compactMap { index -> BoostPoll? in
            let row = state.activity[index]
            guard row.id.hasPrefix("model:"), state.dismissedActivityIDs?.contains(row.id) != true else { return nil }
            return BoostPoll(row, index: index, origin: prior[row.id])
        }
        guard !polls.isEmpty else {
            if !prior.isEmpty { state.account?.ledgerBoostOrigins = nil }
            return 0
        }
        let models = Set(polls.map(\.modelID))
        let evidence = BoostEvidence(account: account, models: models)
        let candidates = polls.filter { evidence.entries[$0.modelID] != nil && !evidence.direct.contains($0.activityID) }
        guard !candidates.isEmpty || !prior.isEmpty,
              let starts = try? await storage.confirmedBoostStarts(for: candidates), !Task.isCancelled else { return 0 }

        var origins: [String: LedgerBoostOrigin] = [:]
        var corrected = 0
        for poll in polls {
            let index = poll.index
            var row = state.activity[index]
            prior[poll.activityID]?.restore(&row)
            if let start = starts[poll.activityID], let receipt = evidence.receipt(for: poll, after: start),
               let time = receipt.createdAt, let actor = receipt.presentation, let original = row.presentation {
                origins[poll.activityID] = LedgerBoostOrigin(previousAt: start, observedAt: poll.observedAt,
                                                             detail: row.detail, presentation: original)
                let source = "Time from MakerWorld’s points ledger" + (receipt.syncSource == "CN" ? " · CN site" : "")
                let name = actor.actorName ?? actor.actorHandle
                row.date = time
                row.detail = [name, original.modelTitle ?? row.detail, source].compactMap { $0 }.joined(separator: " · ")
                row.presentation = original.merging(ActivityPresentation(actorID: actor.actorID, actorName: name,
                    actorHandle: actor.actorHandle, actorAvatar: actor.actorAvatar, content: source, kind: .boost, originalTimestamp: true))
            }
            if row != state.activity[index] { state.activity[index] = row; corrected += 1 }
        }
        if origins != prior { state.account?.ledgerBoostOrigins = origins.isEmpty ? nil : origins }
        if corrected > 0 { state.activity.sort { $0.date > $1.date } }
        return corrected
    }
}
