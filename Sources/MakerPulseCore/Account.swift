import Foundation

public enum EventKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case comment, reply, mention, boost, model, community, crowdfunding, system, device, other
    public var id: String { rawValue }
    public var title: String { switch self { case .comment: "Comments & ratings"; case .reply: "Replies"; case .mention: "Mentions"; case .boost: "Boost events"; case .model: "Model updates"; case .community: "Community"; case .crowdfunding: "Crowdfunding"; case .system: "System & account"; case .device: "Printer/device"; case .other: "Other events" } }
    public var symbol: String { switch self { case .comment: "text.bubble"; case .reply: "arrowshape.turn.up.left"; case .mention: "at"; case .boost: "bolt"; case .model: "cube"; case .community: "person.3"; case .crowdfunding: "person.3.sequence"; case .system: "info.circle"; case .device: "printer"; case .other: "bell" } }
}
public struct AccountEvent: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var kind: EventKind
    public var rawType: String
    public var title: String
    public var detail: String
    public var occurredAt: Date?
    public var modelID: String?
    public var metricCorrelationID: String?
    public var presentation: ActivityPresentation?
    public init(id: String, kind: EventKind, rawType: String = "", title: String, detail: String, occurredAt: Date? = nil, modelID: String? = nil, metricCorrelationID: String? = nil, presentation: ActivityPresentation? = nil) {
        self.id = id; self.kind = kind; self.rawType = rawType; self.title = title; self.detail = detail; self.occurredAt = occurredAt; self.modelID = modelID; self.metricCorrelationID = metricCorrelationID
        self.presentation = presentation
    }
}
public enum RewardMetric: String, Codable, CaseIterable, Identifiable, Sendable {
    case totalPoints, regularPoints, exclusivePoints, cashEstimate, cashAvailable, cashPending, cashIncome, cashTransferred, cashWithdrawing
    public var id: String { rawValue }
    public var title: String { switch self { case .totalPoints: "Total points"; case .regularPoints: "Regular points"; case .exclusivePoints: "Exclusive points"; case .cashEstimate: "Cash redemption estimate"; case .cashAvailable: "Wallet remaining to transfer"; case .cashPending: "Wallet pending income"; case .cashIncome: "Wallet total income"; case .cashTransferred: "Wallet transferred"; case .cashWithdrawing: "Wallet withdrawing" } }
    public var isCash: Bool { ![.totalPoints, .regularPoints, .exclusivePoints].contains(self) }
}
public struct RewardBalance: Codable, Sendable, Equatable {
    public var totalPoints: Decimal?
    public var regularPoints: Decimal?
    public var exclusivePoints: Decimal?
    public var cashEstimate: Decimal?
    public var cashAvailable: Decimal?
    public var cashPending: Decimal?
    public var cashIncome: Decimal?
    public var cashTransferred: Decimal?
    public var cashWithdrawing: Decimal?
    public var currency: String?
    public var estimateCurrency: String?
    public var walletCurrency: String?
    public init(totalPoints: Decimal? = nil, regularPoints: Decimal? = nil, exclusivePoints: Decimal? = nil, cashEstimate: Decimal? = nil, cashAvailable: Decimal? = nil, cashPending: Decimal? = nil, currency: String? = nil) {
        self.totalPoints = totalPoints; self.regularPoints = regularPoints; self.exclusivePoints = exclusivePoints; self.cashEstimate = cashEstimate; self.cashAvailable = cashAvailable; self.cashPending = cashPending; self.currency = currency
    }
    public subscript(_ metric: RewardMetric) -> Decimal? { switch metric { case .totalPoints: totalPoints; case .regularPoints: regularPoints; case .exclusivePoints: exclusivePoints; case .cashEstimate: cashEstimate; case .cashAvailable: cashAvailable; case .cashPending: cashPending; case .cashIncome: cashIncome; case .cashTransferred: cashTransferred; case .cashWithdrawing: cashWithdrawing } }
    public func currency(for metric: RewardMetric) -> String? { metric == .cashEstimate ? estimateCurrency ?? currency : walletCurrency ?? currency }
    public mutating func preserveMissing(from old: RewardBalance) {
        totalPoints = totalPoints ?? old.totalPoints; regularPoints = regularPoints ?? old.regularPoints; exclusivePoints = exclusivePoints ?? old.exclusivePoints
        let priorEstimateCurrency = old.currency(for: .cashEstimate)
        let priorWalletCurrency = old.currency(for: .cashAvailable)
        let hasWalletAmounts = [cashAvailable, cashPending, cashIncome, cashTransferred, cashWithdrawing].contains { $0 != nil }
        // The legacy shared currency applies to a feed only when it supplied
        // an amount. Collapse to per-feed currencies before carrying values over.
        estimateCurrency = estimateCurrency ?? (cashEstimate != nil ? currency : nil) ?? priorEstimateCurrency
        walletCurrency = walletCurrency ?? (hasWalletAmounts ? currency : nil) ?? priorWalletCurrency
        currency = nil
        if estimateCurrency == priorEstimateCurrency { cashEstimate = cashEstimate ?? old.cashEstimate }
        if walletCurrency == priorWalletCurrency {
            cashAvailable = cashAvailable ?? old.cashAvailable
            cashPending = cashPending ?? old.cashPending
            cashIncome = cashIncome ?? old.cashIncome
            cashTransferred = cashTransferred ?? old.cashTransferred
            cashWithdrawing = cashWithdrawing ?? old.cashWithdrawing
        }
    }
}
public struct BalanceSample: Codable, Identifiable, Sendable, Equatable {
    public var date: Date
    public var balance: RewardBalance
    public var id: Date { date }
    public init(date: Date, balance: RewardBalance) { self.date = date; self.balance = balance }
}
public struct RewardTransaction: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var localIdentity: Bool?
    public var identityContent: String?
    public var earnedAt: Date?
    public var createdAt: Date?
    public var firstObservedAt: Date?
    public var parserVersion: Int?
    public var identitySignature: String?
    public var totalChange: Decimal?
    public var modelID: String?
    public var printProfileID: String?
    public var syncSource: String?
    public var presentation: ActivityPresentation?
    public func change(for metric: RewardMetric) -> Decimal? {
        switch metric {
        case .regularPoints: return regularChange
        case .exclusivePoints: return exclusiveChange
        case .totalPoints:
            if let regularChange, let exclusiveChange {
                let sum = regularChange + exclusiveChange
                return totalChange == nil || totalChange == sum ? sum : nil
            }
            return totalChange
        default: return nil
        }
    }
    public var earningDayUTC: String? {
        guard let earnedAt else { return nil }
        let formatter = ISO8601DateFormatter(); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withFullDate]; return formatter.string(from: earnedAt)
    }
    public var serverID: String? { localIdentity == true ? nil : id }
    public var type: String
    public var date: Date?
    public var regularChange: Decimal?
    public var exclusiveChange: Decimal?
    public var reason: String?
    public init(id: String, type: String, date: Date?, regularChange: Decimal?, exclusiveChange: Decimal?, reason: String?, localIdentity: Bool = false) {
        self.id = id; self.type = type; self.date = date; self.regularChange = regularChange; self.exclusiveChange = exclusiveChange; self.reason = reason
        self.localIdentity = localIdentity
    }
}
public struct AccountPreferences: Codable, Sendable, Equatable {
    public var eventNotifications: Set<EventKind> = [.comment, .reply, .mention, .model, .system]
    public var balanceNotifications: Set<RewardMetric> = [.exclusivePoints, .cashEstimate, .cashAvailable, .cashPending]
    public var directMessageNotifications: Bool?
    public var allowsDirectMessageAlerts: Bool { directMessageNotifications ?? true }
    public init() {}
}
public struct AccountState: Codable, Sendable, Equatable {
    public var preferences = AccountPreferences()
    public var events: [AccountEvent] = []
    public var seenEventIDs: Set<String> = []
    public var eventsImported = false
    public var lastEventSync: Date?
    public var inboxCheckpoints: InboxCheckpoints?
    var pendingInboxBoosts: InboxBoosts?
    var ledgerBoostOrigins: [String: LedgerBoostOrigin]?
    public var balance: BalanceSample?
    public var balanceRevision = 0
    public var balanceDates: [RewardMetric: Date] = [:]
    public var transactions: [RewardTransaction] = []
    public var seenTransactionIDs: Set<String> = []
    public var transactionsImported = false
    public var lastTransactionSync: Date?
    public var walletTransactions: [WalletTransaction]?
    public var lastWalletSync: Date?
    public var rewardChanges: [RewardChange]?
    public var ledgerReasonVersion: Int?
    public var directMessages: DirectMessageState?
    public init() {}
}

private extension AccountEvent {
    var boostTime: Date? {
        guard let occurredAt, occurredAt.timeIntervalSince1970 > 0, occurredAt < .distantFuture else { return nil }
        return occurredAt
    }

    var boostResult: (modelID: String, count: Int)? {
        guard kind == .boost, let modelID, let key = metricCorrelationID,
              let suffix = key.split(separator: ":").last, let count = Int(suffix), count > 0,
              key == "model:\(modelID):boosts:\(count)" else { return nil }
        return (modelID, count)
    }
}

// A displayed inbox boost can precede the public count. Keep only outstanding
// correlations, independently of the capped inbox and Activity lists.
struct InboxBoosts: Codable, Equatable, Sendable {
    private var pending: [String: [Int: String]] = [:]

    init(in state: LibraryState) {
        guard let account = state.account else { return }
        if let saved = account.pendingInboxBoosts {
            self = saved
            return
        }
        // Older libraries remember even disabled events in seenEventIDs.
        // Recover a claim only if the user actually had an Activity row.
        let visible = Set(state.activity.map(\.id))
        for event in account.events where event.kind == .boost {
            let id = "remote:\(event.id)"
            if visible.contains(id) || state.dismissedActivityIDs?.contains(id) == true {
                record(event, highWater: state.highWater)
            }
        }
    }

    mutating func record(_ event: AccountEvent, highWater: [String: Int]) {
        guard let (modelID, count) = event.boostResult,
              let previous = highWater["model:\(modelID):boosts"], count > previous else { return }
        pending[modelID, default: [:]][count] = "remote:\(event.id)"
    }

    mutating func limitToRecentEvents(_ events: [AccountEvent]) {
        // Bound claims even if a model stops exposing its total indefinitely.
        guard pending.values.reduce(0, { $0 + $1.count }) > 5000 else { return }
        let recent = Set(events.map { "remote:\($0.id)" })
        pending = pending.compactMapValues { counts in
            let retained = counts.filter { recent.contains($0.value) }
            return retained.isEmpty ? nil : retained
        }
    }

    static func aggregateRanges(in state: LibraryState) -> [String: [ClosedRange<Int>]] {
        var ranges: [String: [ClosedRange<Int>]] = [:]
        func include(_ id: String, legacyDelta: Int? = nil) {
            guard id.hasPrefix("model:"), id.contains(":boosts:") else { return }
            let parts = id.split(separator: ":")
            guard parts.count == 4, parts[2] == "boosts" else { return }
            let span = parts[3].split(separator: "-")
            let modelID = String(parts[1])
            if span.count == 2, let low = Int(span[0]), let high = Int(span[1]), low > 0, low < high {
                ranges[modelID, default: []].append(low...high)
            } else if let delta = legacyDelta, let high = Int(parts[3]), delta > 1, delta <= high {
                // Older rows used the final count in the ID and saved the size of the boost jump separately.
                ranges[modelID, default: []].append((high - delta + 1)...high)
            }
        }
        for activity in state.activity {
            let delta = activity.presentation?.metric == .boosts ? activity.presentation?.delta : nil
            include(activity.id, legacyDelta: delta)
        }
        for id in state.dismissedActivityIDs ?? [] { include(id) }
        return ranges
    }

    mutating func consume(modelID: String, through count: Int) -> [Int: String] {
        guard let known = pending[modelID] else { return [:] }
        let remaining = known.filter { $0.key > count }
        pending[modelID] = remaining.isEmpty ? nil : remaining
        return known.filter { $0.key <= count }
    }
}

public enum AccountAnalytics {
    // Local metadata repair has no alert path and never touches read/dismissed
    // state, seen IDs, import baselines, preferences or activity membership.
    @discardableResult public static func repairEventDescriptions(in state: inout LibraryState) -> Int {
        guard var account = state.account else { return 0 }
        var updates: [String: AccountEvent] = [:]
        account.events = account.events.map { event in
            guard let update = InboxEventParser.upgrade(event) else { return event }
            updates[event.id] = update; return update
        }
        for i in state.activity.indices {
            let id = state.activity[i].id
            guard id.hasPrefix("remote:"), let event = updates[String(id.dropFirst(7))] else { continue }
            enrichActivity(&state.activity[i], using: event)
        }
        let restored = preferInboxBoosts(in: &state.activity, events: account.events, account: &account)
        let corrected = restored + reconcileBoosts(in: &state.activity, using: account.events)
        if corrected > 0 { state.activity.sort { $0.date > $1.date } }
        state.account = account
        return updates.count + corrected
    }

    // A model poll has only an observation time. Only one inbox event with
    // the exact model and resulting count can supply a single boost's time.
    // Older versions copied the timestamp flag but left the poll date intact.
    @discardableResult static func reconcileBoosts(in rows: inout [Activity], using events: [AccountEvent]) -> Int {
        var matched = Set<String>(), unique: [String: AccountEvent] = [:]
        for event in events where event.kind == .boost {
            guard let key = event.metricCorrelationID, event.boostResult != nil else { continue }
            unique[key] = matched.insert(key).inserted ? event : nil
        }
        var corrected = 0
        for i in rows.indices {
            let row = rows[i]
            guard matched.contains(row.id), let media = row.presentation, media.metric == .boosts else { continue }
            // Legacy multi-boost IDs contain just the final count. A single
            // constituent's date cannot describe the whole batch.
            let event = media.delta == 1 ? unique[row.id] : nil
            // A disabled inbox notification can arrive before the model poll.
            // Enrich the public alert even when that event is no longer fresh.
            if let event, event.modelID == row.modelID, let actor = event.presentation,
               actor.actorName != nil || actor.actorHandle != nil {
                rows[i].presentation = media.merging(actor)
                rows[i].detail = event.detail
            }
            if let time = event?.boostTime {
                rows[i].boostObservedAt = row.boostObservedAt ?? row.date
                rows[i].date = time
            } else if let observed = row.boostObservedAt {
                rows[i].date = observed
                rows[i].boostObservedAt = nil
            }
            if media.delta == 1, event == nil, media.kind == .boost {
                rows[i].detail = media.modelTitle ?? "Model received a boost"
                rows[i].presentation = ActivityPresentation(modelTitle: media.modelTitle, modelCover: media.modelCover,
                                                            metric: .boosts, delta: 1)
            }
            rows[i].presentation?.originalTimestamp = event?.boostTime != nil
            if rows[i] != row { corrected += 1 }
        }
        return corrected
    }

    private static func enrichActivity(_ activity: inout Activity, using event: AccountEvent) {
        activity.title = event.title
        activity.detail = event.detail + (event.occurredAt == nil ? " · original timestamp unavailable" : "")
        activity.symbol = event.kind.symbol
        activity.modelID = event.modelID ?? activity.modelID
        activity.presentation = (activity.presentation ?? ActivityPresentation()).merging(event.presentation)
        if let time = event.occurredAt { activity.date = time }
    }

    public static func ingestEvents(_ events: [AccountEvent], into state: inout LibraryState, at date: Date,
                                    quietIDs: Set<String> = []) -> [Activity] {
        var account = state.account ?? AccountState(); let baseline = !account.eventsImported
        var boosts = InboxBoosts(in: state)
        let previous = Dictionary(account.events.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let observations = events.map { incoming -> AccountEvent in
            let old = previous[incoming.id]
            var result = old.map { InboxEventParser.enriching(incoming, from: $0) } ?? incoming
            guard result.kind == .boost else { return result }
            // A sparse refetch must not undo an earlier verified timestamp.
            result.occurredAt = result.boostTime ?? (old?.kind == .boost ? old?.boostTime : nil)
            result.presentation?.originalTimestamp = result.occurredAt != nil
            // A later response can omit the total or reflect a newer count.
            // One event can claim only its original verified boost.
            if let old, old.kind == .boost, old.metricCorrelationID != nil {
                result.modelID = old.modelID
                result.metricCorrelationID = old.metricCorrelationID
                if let saved = old.presentation, result.presentation?.actorName == nil,
                   result.presentation?.actorHandle == nil, saved.actorName != nil || saved.actorHandle != nil {
                    result.presentation = saved.merging(result.presentation)
                    result.detail = old.detail
                }
            }
            return result
        }
        preferInboxBoosts(in: &state.activity, events: observations, account: &account)
        let fresh = observations.filter { account.seenEventIDs.insert($0.id).inserted }
        let updates = Dictionary(observations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        account.events = account.events.map { updates[$0.id] ?? $0 }
        for i in state.activity.indices {
            let key = state.activity[i].id
            guard key.hasPrefix("remote:"), let update = updates[String(key.dropFirst(7))] else { continue }
            enrichActivity(&state.activity[i], using: update)
            if previous[update.id]?.metricCorrelationID == nil {
                boosts.record(update, highWater: state.highWater)
            }
        }
        account.eventsImported = true; account.lastEventSync = date
        var alerts: [Activity] = []
        var ranges: [String: [ClosedRange<Int>]]?
        for event in fresh {
            if let correlation = event.metricCorrelationID, (state.dismissedActivityIDs ?? []).contains(correlation) { continue }
            if let correlation = event.metricCorrelationID, let i = state.activity.firstIndex(where: { $0.id == correlation }) {
                // Single boosts are reconciled below after checking uniqueness.
                if state.activity[i].presentation?.delta != 1 {
                    state.activity[i].detail = event.detail
                    state.activity[i].presentation = (state.activity[i].presentation ?? ActivityPresentation()).merging(event.presentation)
                }
                continue
            }
            if let (id, count) = event.boostResult {
                // An older scalar row keeps its exact-match enrichment above.
                // Other counts within the batch must not replace that actor.
                if ranges == nil { ranges = InboxBoosts.aggregateRanges(in: state) }
                if ranges?[id]?.contains(where: { $0.contains(count) }) == true { continue }
            }
            let watch = event.modelID.flatMap { state.watches[$0] }
            let enabled = account.preferences.eventNotifications.contains(event.kind) && (event.kind != .boost || (watch?.enabled ?? true) && (watch?.boosts ?? true))
            guard enabled else { continue }
            guard !(state.dismissedActivityIDs ?? []).contains("remote:\(event.id)") else { continue }
            let quiet = baseline || quietIDs.contains(event.id)
            let activity = Activity(id: "remote:\(event.id)", date: event.occurredAt ?? date, title: event.title,
                detail: event.detail + (event.occurredAt == nil ? " · original timestamp unavailable" : ""), symbol: event.kind.symbol,
                isRead: quiet, modelID: event.modelID, presentation: event.presentation)
            state.activity.append(activity)
            boosts.record(event, highWater: state.highWater)
            if !quiet { alerts.append(activity) }
        }
        let combined = fresh + account.events
        if observations.contains(where: { $0.kind == .boost }) {
            reconcileBoosts(in: &state.activity, using: combined)
        }
        account.events = Array(combined.sorted { ($0.occurredAt ?? .distantPast) > ($1.occurredAt ?? .distantPast) }.prefix(5000))
        state.activity = Array(state.activity.sorted { $0.date > $1.date }.prefix(1000))
        boosts.limitToRecentEvents(account.events)
        account.pendingInboxBoosts = boosts
        state.account = account; return alerts
    }

    public static func ingestRewards(_ balance: RewardBalance, transactions: [RewardTransaction]?, walletTransactions: [WalletTransaction]? = nil, into state: inout LibraryState, at date: Date, ledgerObservedAt: Date? = nil, metricObservedAt: [RewardMetric: Date] = [:]) -> [Activity] {
        RewardLedger.ingest(balance, transactions: transactions, walletTransactions: walletTransactions, into: &state, at: date, ledgerObservedAt: ledgerObservedAt, metricObservedAt: metricObservedAt)
    }
    public static func reconciledReason(for metric: RewardMetric, delta: Decimal, transactions: [RewardTransaction]) -> String {
        RewardLedger.match(metric: metric, delta: delta, rows: transactions).text
    }
    public static func decimalText(_ value: Decimal) -> String { NSDecimalNumber(decimal: value).stringValue }
}
