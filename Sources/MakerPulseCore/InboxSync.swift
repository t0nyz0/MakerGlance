import Foundation

/// Kept in the same account snapshot as seenEventIDs. A failed save cannot
/// advance the scanner or turn an unimported category into a live alert feed.
public struct InboxCheckpoints: Codable, Equatable, Sendable {
    var imported: Set<Int> = []
    var heads: [Int: InboxHead] = [:]
}

struct InboxHead: Codable, Equatable, Sendable {
    static let overlap = 25
    static let reconciliationInterval: TimeInterval = 3600
    let lastFullSync: Date
    let count: Int
    let ids: [String]

    static func newestFirst(_ rows: [AccountEvent]) -> Bool {
        var previous = Date.distantFuture
        for row in rows {
            guard let time = row.occurredAt, time <= previous else { return false }
            previous = time
        }
        return true
    }

    // A matching ID somewhere in the stream is too weak. Require exactly
    // the growth implied by the reported total followed by the known prefix.
    func overlaps(_ rows: [AccountEvent], total: Int) -> Bool {
        guard !ids.isEmpty, count >= ids.count, total >= count else { return false }
        let start = total - count
        guard rows.count >= start, rows.count - start >= ids.count,
              rows[start..<(start + ids.count)].map(\.id) == ids else { return false }
        return Self.newestFirst(rows)
    }
}

struct InboxCategory: Sendable {
    let events: [AccountEvent]
    let head: InboxHead

    static func scan(known: InboxHead?, at date: Date,
                     fetch: @Sendable (Int, Int) async throws -> Page<AccountEvent>) async throws -> InboxCategory {
        let recent = known.flatMap { head in
            (0..<InboxHead.reconciliationInterval).contains(date.timeIntervalSince(head.lastFullSync)) ? head : nil
        }
        let scan = try await Pagination.scan(confirmEndWithoutTotal: true, stopEarly: { rows, total in
            recent?.overlaps(rows, total: total) == true
        }, fetch: fetch)
        // An undated or out-of-order category must complete a clean ordered
        // crawl before it can use the short path. No total also requires EOF.
        let ids = InboxHead.newestFirst(scan.items) ? scan.items.prefix(InboxHead.overlap).map(\.id) : []
        let head = InboxHead(lastFullSync: scan.complete ? date : (recent?.lastFullSync ?? date),
                             count: scan.total ?? scan.items.count, ids: ids)
        return InboxCategory(events: scan.items, head: head)
    }
}

public struct InboxBatch: Sendable {
    // MakerWorld's six inbox categories. The source category is distinct
    // from the parsed event kind (e.g. a reply can arrive under comments).
    static let sources: [(Int, EventKind)] = [
        (1, .comment), (2, .model), (3, .system), (4, .device), (5, .community), (6, .crowdfunding)
    ]
    var categories: [Int: InboxCategory] = [:]
    public internal(set) var failures: [String] = []

    var events: [AccountEvent] { mergedEvents(imported: Set(categories.keys)).events }

    // The service can return one ID in multiple categories. Select live
    // observations first so a recovering category cannot mute or reclassify
    // an event that was also received through an established feed.
    func mergedEvents(imported: Set<Int>) -> (events: [AccountEvent], quietIDs: Set<String>) {
        var events: [AccountEvent] = []
        var seen = Set<String>(), quietIDs = Set<String>()
        for live in [true, false] {
            for (type, _) in Self.sources where imported.contains(type) == live {
                guard let category = categories[type] else { continue }
                for event in category.events where seen.insert(event.id).inserted {
                    events.append(event)
                    if !live { quietIDs.insert(event.id) }
                }
            }
        }
        return (events, quietIDs)
    }
}

extension AccountAnalytics {
    @discardableResult public static func ingestInbox(_ batch: InboxBatch, into state: inout LibraryState,
                                                      at date: Date) -> [Activity] {
        guard !batch.categories.isEmpty else { return [] }
        let account = state.account
        var checkpoints = account?.inboxCheckpoints ?? InboxCheckpoints()
        // Older versions only marked eventsImported after all six succeeded.
        if account?.inboxCheckpoints == nil, account?.eventsImported == true {
            checkpoints.imported = Set(InboxBatch.sources.map { $0.0 })
        }
        let merged = batch.mergedEvents(imported: checkpoints.imported)
        for (type, category) in batch.categories {
            checkpoints.imported.insert(type)
            checkpoints.heads[type] = category.head
        }
        let alerts = ingestEvents(merged.events, into: &state, at: date, quietIDs: merged.quietIDs)
        state.account?.inboxCheckpoints = checkpoints
        // The dashboard's verification time represents all categories.
        if !batch.failures.isEmpty { state.account?.lastEventSync = account?.lastEventSync }
        return alerts
    }
}
