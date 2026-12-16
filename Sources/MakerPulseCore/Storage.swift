import Foundation
import CSQLite

private final class Connection: @unchecked Sendable {
    let db: OpaquePointer
    init(url: URL) throws {
        var pointer: OpaquePointer?
        guard sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw PulseError.database("Could not open the database")
        }
        db = pointer
        sqlite3_busy_timeout(db, 5000)
    }
    deinit { sqlite3_close(db) }
}

public actor Storage {
    private let connection: Connection
    private var db: OpaquePointer { connection.db }
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var legacyBaselinePruneDay: Int?
    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        connection = try Connection(url: url)
        var message: UnsafeMutablePointer<CChar>?
        let schema = "PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; CREATE TABLE IF NOT EXISTS state (id INTEGER PRIMARY KEY CHECK(id=1), payload BLOB NOT NULL); CREATE TABLE IF NOT EXISTS samples (entity TEXT NOT NULL, time REAL NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(entity,time)); CREATE INDEX IF NOT EXISTS samples_time ON samples(time); CREATE TABLE IF NOT EXISTS balance_samples (time REAL PRIMARY KEY, payload BLOB NOT NULL);"
        guard sqlite3_exec(connection.db, schema, nil, nil, &message) == SQLITE_OK else {
            let error = message.map { String(cString: $0) } ?? "schema"; sqlite3_free(message); throw PulseError.database(error)
        }
        guard sqlite3_exec(connection.db, "CREATE TABLE IF NOT EXISTS daily_baselines (entity TEXT NOT NULL, metric TEXT NOT NULL, day_start REAL NOT NULL, zone TEXT NOT NULL, sample_time REAL NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(entity,metric,day_start,zone))", nil, nil, nil) == SQLITE_OK else { throw PulseError.database("Could not create daily baselines") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path + suffix)
        }
    }
    public func load() throws -> LibraryState {
        guard let state = try readSavedState() else { return LibraryState() }
        if state.schema == 1 { return try migrateDesignCounts() }
        guard state.schema == 2 else { throw PulseError.database("This library was created by a newer MakerGlance version") }
        return state
    }

    private func readSavedState() throws -> LibraryState? {
        let statement = try prepare("SELECT payload FROM state WHERE id=1")
        defer { sqlite3_finalize(statement) }
        let result = sqlite3_step(statement)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw error() }
        return try decoder.decode(LibraryState.self, from: blob(statement, column: 0))
    }

    private func migrateDesignCounts() throws -> LibraryState {
        try execute("BEGIN IMMEDIATE")
        do {
            guard var state = try readSavedState(), [1, 2].contains(state.schema) else {
                throw PulseError.database("The library changed while preparing its migration")
            }
            if state.schema == 2 {
                try execute("COMMIT")
                return state
            }
            // v1 used the separate top-level API downloadCount. Keep the
            // observation without charting it as a design-download total.
            if let count = state.profile?.counts.downloads {
                state.profile?.counts.apiDownloads = count
                state.profile?.counts.downloads = nil
            }
            state.highWater = state.highWater.filter { !($0.key.hasPrefix("profile:") && $0.key.hasSuffix(":downloads")) }
            state.schema = 2
            var rows: [(Double, Counts)] = []
            do {
                let select = try prepare("SELECT time,payload FROM samples WHERE entity='profile'")
                defer { sqlite3_finalize(select) }
                while true {
                    let result = sqlite3_step(select)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW else { throw error() }
                    var counts = try decoder.decode(Counts.self, from: blob(select, column: 1))
                    counts.apiDownloads = counts.downloads
                    counts.downloads = nil
                    rows.append((sqlite3_column_double(select, 0), counts))
                }
            }
            try execute("DELETE FROM daily_baselines WHERE entity='profile' AND metric='downloads'")
            for (time, counts) in rows {
                let update = try prepare("UPDATE samples SET payload=? WHERE entity='profile' AND time=?")
                defer { sqlite3_finalize(update) }
                try bind(try encoder.encode(counts), to: update, index: 1); sqlite3_bind_double(update, 2, time)
                guard sqlite3_step(update) == SQLITE_DONE else { throw error() }
            }
            let update = try prepare("UPDATE state SET payload=? WHERE id=1")
            defer { sqlite3_finalize(update) }
            try bind(try encoder.encode(state), to: update, index: 1)
            guard sqlite3_step(update) == SQLITE_DONE else { throw error() }
            try execute("COMMIT")
            return state
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func commit(_ state: LibraryState, samples: [String: Sample] = [:], balance: BalanceSample? = nil) throws {
        guard state.schema == 2 else { throw PulseError.database("Cannot save an unsupported library format") }
        try execute("BEGIN IMMEDIATE")
        do {
            var retained = state
            if let saved = try readSavedState() {
                guard saved.schema == 2 else {
                    throw PulseError.database("Cannot overwrite a library with a different format")
                }
                let owner = saved.preferences.userID.isEmpty ? saved.profile?.id ?? "" : saved.preferences.userID
                let incomingOwner = state.preferences.userID.isEmpty ? state.profile?.id ?? "" : state.preferences.userID
                guard owner.isEmpty || owner == incomingOwner else { throw PulseError.accountMismatch }
                try DirectMessageObservation.preserve(from: saved, in: &retained)
            }
            let statement = try prepare("INSERT OR REPLACE INTO state(id,payload) VALUES(1,?)")
            defer { sqlite3_finalize(statement) }
            try bind(try encoder.encode(retained), to: statement, index: 1)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw error() }
            if !samples.isEmpty {
                let s = try prepare("INSERT OR REPLACE INTO samples(entity,time,payload) VALUES(?,?,?)")
                defer { sqlite3_finalize(s) }
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (entity, sample) in samples {
                    guard sqlite3_bind_text(s, 1, entity, -1, transient) == SQLITE_OK,
                          sqlite3_bind_double(s, 2, sample.date.timeIntervalSince1970) == SQLITE_OK else { throw error() }
                    try bind(try encoder.encode(sample.counts), to: s, index: 3)
                    guard sqlite3_step(s) == SQLITE_DONE, sqlite3_reset(s) == SQLITE_OK else { throw error() }
                }
            }
            if let balance {
                let s = try prepare("INSERT OR REPLACE INTO balance_samples(time,payload) VALUES(?,?)")
                defer { sqlite3_finalize(s) }
                sqlite3_bind_double(s, 1, balance.date.timeIntervalSince1970)
                try bind(try encoder.encode(balance.balance), to: s, index: 2)
                guard sqlite3_step(s) == SQLITE_DONE else { throw error() }
            }
            // Keep one year at full sampling fidelity.
            let cutoff = Date().addingTimeInterval(-366 * 86400).timeIntervalSince1970
            try execute("DELETE FROM samples WHERE time < \(cutoff)")
            try execute("DELETE FROM balance_samples WHERE time < \(cutoff)")
            // Older releases duplicated observations in this unindexed cache.
            // Age out existing rows once per day without maintaining new copies.
            let pruneDay = Int(cutoff / 86400)
            if legacyBaselinePruneDay != pruneDay {
                try execute("DELETE FROM daily_baselines WHERE day_start < \(cutoff)")
            }
            try execute("COMMIT")
            legacyBaselinePruneDay = pruneDay
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func dailyBaseline(entity: String, metric: Metric, now: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws -> Sample? {
        let day = calendar.dateInterval(of: .day, for: now)!
        // Query the first actual observation containing this metric. This also
        // reconstructs a baseline after timezone changes or metric migrations.
        let s = try prepare("SELECT time,payload FROM samples WHERE entity=? AND time>=? AND time<? AND json_type(CAST(payload AS TEXT),?) IN ('integer','real') ORDER BY time ASC LIMIT 1")
        defer { sqlite3_finalize(s) }; let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(s, 1, entity, -1, transient); sqlite3_bind_double(s, 2, day.start.timeIntervalSince1970); sqlite3_bind_double(s, 3, day.end.timeIntervalSince1970)
        sqlite3_bind_text(s, 4, "$.\(metric.rawValue)", -1, transient)
        let result = sqlite3_step(s)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW else { throw error() }
        return Sample(date: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)), counts: try decoder.decode(Counts.self, from: blob(s, column: 1)))
    }

    public func balanceHistory(limit: Int = 1000) throws -> [BalanceSample] {
        let s = try prepare("SELECT time,payload FROM balance_samples ORDER BY time DESC LIMIT ?")
        defer { sqlite3_finalize(s) }; sqlite3_bind_int(s, 1, Int32(clamping: limit))
        var output: [BalanceSample] = []
        while true {
            let result = sqlite3_step(s)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw error() }
            output.append(BalanceSample(date: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)), balance: try decoder.decode(RewardBalance.self, from: blob(s, column: 1))))
        }
        return output.reversed()
    }

    public func balanceChartHistory(since: Date = .distantPast, limit: Int = 2000) throws -> [BalanceSample] {
        let rows = try chartSamples(table: "balance_samples", entity: nil, since: since, limit: limit,
                                    fields: RewardMetric.allCases.map(\.rawValue), retainRecent: 1000, splitCurrencies: true)
        return try rows.map { date, payload in
            BalanceSample(date: date, balance: try decoder.decode(RewardBalance.self, from: payload))
        }
    }

    public func latestMetricObservations(entity: String, before: Date = Date()) throws -> [Metric: MetricObservation] {
        var output: [Metric: MetricObservation] = [:]
        for metric in ModelActivity.metrics {
            let s = try prepare("SELECT time,payload FROM samples WHERE entity=? AND time<=? AND json_type(CAST(payload AS TEXT),?) IN ('integer','real') ORDER BY time DESC LIMIT 1")
            defer { sqlite3_finalize(s) }; let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(s, 1, entity, -1, transient); sqlite3_bind_double(s, 2, before.timeIntervalSince1970)
            sqlite3_bind_text(s, 3, "$.\(metric.rawValue)", -1, transient)
            let result = sqlite3_step(s)
            if result == SQLITE_DONE { continue }
            guard result == SQLITE_ROW else { throw error() }
            let counts = try decoder.decode(Counts.self, from: blob(s, column: 1))
            if let value = counts[metric] { output[metric] = MetricObservation(value: value, date: Date(timeIntervalSince1970: sqlite3_column_double(s, 0))) }
        }
        return output
    }

    // Confirm the two consecutive samples around an existing alert. The
    // exact poll must exist; an older chart point is not a substitute.
    func confirmedBoostStarts(for polls: [BoostPoll]) throws -> [String: Date] {
        guard !polls.isEmpty else { return [:] }
        let statement = try prepare("""
            SELECT time,payload FROM samples
            WHERE entity=? AND time<=? ORDER BY time DESC LIMIT 2
            """)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func sample() throws -> (time: Double, boosts: Int?)? {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW else { throw error() }
            let counts = try decoder.decode(Counts.self, from: blob(statement, column: 1))
            return (sqlite3_column_double(statement, 0), counts.boosts)
        }
        var starts: [String: Date] = [:]
        for poll in polls {
            try Task.checkCancellation()
            defer { sqlite3_reset(statement) }
            let time = poll.observedAt.timeIntervalSince1970
            guard sqlite3_bind_text(statement, 1, "model:\(poll.modelID)", -1, transient) == SQLITE_OK,
                  sqlite3_bind_double(statement, 2, time) == SQLITE_OK else { throw error() }
            guard let current = try sample(), current.time == time, current.boosts == poll.count,
                  let previous = try sample(), previous.boosts == poll.count - 1 else { continue }
            starts[poll.activityID] = Date(timeIntervalSince1970: previous.time)
        }
        return starts
    }

    // Activity ordering needs actual transition times, never chart buckets.
    // One preceding snapshot permits observing a change at the range boundary;
    // range deltas still start with the first observation inside the window.
    public func activityHistory(entity: String, since: Date) throws -> [Sample] {
        // Use a single lower bound so SQLite can seek into (entity,time)
        // instead of walking every historical sample for this model.
        let s = try prepare("""
            SELECT time,payload FROM samples
            WHERE entity=?1 AND time >= COALESCE(
                (SELECT MAX(time) FROM samples WHERE entity=?1 AND time<?2), ?2
            )
            ORDER BY time ASC
            """)
        defer { sqlite3_finalize(s) }; let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(s, 1, entity, -1, transient); sqlite3_bind_double(s, 2, since.timeIntervalSince1970)
        var output: [Sample] = []
        while true {
            let result = sqlite3_step(s)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw error() }
            output.append(Sample(date: Date(timeIntervalSince1970: sqlite3_column_double(s, 0)), counts: try decoder.decode(Counts.self, from: blob(s, column: 1))))
        }
        return output
    }

    public func history(entity: String, since: Date = .distantPast, limit: Int = 500) throws -> [Sample] {
        let rows = try chartSamples(table: "samples", entity: entity, since: since, limit: limit,
                                    fields: Metric.allCases.map(\.rawValue) + ["apiDownloads"])
        return try rows.map { date, payload in
            Sample(date: date, counts: try decoder.decode(Counts.self, from: payload))
        }
    }

    // Choose real timestamps for each field within a time bucket. A newer
    // partial response must not replace the only sample of another metric.
    private func chartSamples(table: String, entity: String?, since: Date, limit: Int, fields: [String],
                              retainRecent: Int = 0, splitCurrencies: Bool = false) throws -> [(Date, Data)] {
        let filter = "time >= ?1" + (entity == nil ? "" : " AND entity = ?2")
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        func bindFilter(_ statement: OpaquePointer) {
            sqlite3_bind_double(statement, 1, since.timeIntervalSince1970)
            if let entity { sqlite3_bind_text(statement, 2, entity, -1, transient) }
        }
        let bounds = try prepare("SELECT MIN(time), MAX(time), COUNT(*) FROM \(table) WHERE \(filter)")
        defer { sqlite3_finalize(bounds) }
        bindFilter(bounds)
        guard sqlite3_step(bounds) == SQLITE_ROW else { throw error() }
        let count = sqlite3_column_int64(bounds, 2)
        let limit = max(1, limit)
        let sql: String
        let interval = sqlite3_column_double(bounds, 1) - sqlite3_column_double(bounds, 0)
        let bucket = max(1, interval / Double(limit))
        if count <= Int64(limit) {
            sql = "SELECT time, payload FROM \(table) WHERE \(filter) ORDER BY time"
        } else if entity?.hasPrefix("model:") == true {
            sql = modelChartQuery(bucket: bucket)
        } else {
            let json = "CAST(payload AS TEXT)"
            let boundaries = fields.enumerated().flatMap { i, field -> [(String, String)] in
                let present = "CASE WHEN json_type(\(json), '$.\(field)') IN ('integer', 'real') THEN time END"
                return [("first_\(i)", "MIN(\(present))"), ("last_\(i)", "MAX(\(present))")]
            } + [("last_observation", "MAX(time)")]
            let boundaryColumns = boundaries.map { name, expression in "\(expression) AS \(name)" }.joined(separator: ", ")
            let currencyGroups = splitCurrencies
                ? ", COALESCE(json_extract(\(json), '$.estimateCurrency'), json_extract(\(json), '$.currency')), COALESCE(json_extract(\(json), '$.walletCurrency'), json_extract(\(json), '$.currency'))"
                : ""
            var chosen = boundaries.map { name, _ in "SELECT \(name) FROM buckets" }
            if retainRecent > 0 { chosen.append("SELECT time FROM (SELECT time FROM \(table) WHERE \(filter) ORDER BY time DESC LIMIT \(retainRecent))") }
            sql = """
                WITH buckets AS (
                    SELECT \(boundaryColumns) FROM \(table) WHERE \(filter)
                    GROUP BY CAST(time / \(bucket) AS INTEGER)\(currencyGroups)
                ), chosen(time) AS (\(chosen.joined(separator: " UNION ")))
                SELECT time, payload FROM \(table)
                WHERE \(filter) AND time IN (SELECT time FROM chosen) ORDER BY time
                """
        }
        let s = try prepare(sql)
        defer { sqlite3_finalize(s) }
        bindFilter(s)
        var samples: [(Date, Data)] = []
        while true {
            let status = sqlite3_step(s)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw error() }
            samples.append((Date(timeIntervalSince1970: sqlite3_column_double(s, 0)), blob(s, column: 1)))
        }
        return samples
    }

    private func modelChartQuery(bucket: Double) -> String {
        // Model feeds only record these five metrics. Check both edge rows
        // first, and use the entity/time index for any missing observations.
        func hasValue(_ field: Metric, in payload: String) -> String {
            "json_type(CAST(\(payload) AS TEXT), '$.\(field.rawValue)') IN ('integer', 'real')"
        }
        let fields = ModelActivity.metrics
        let firstHasValue = fields.map { hasValue($0, in: "first_payload") }.joined(separator: " OR ")
        var chosen = ["SELECT last_time FROM edges", "SELECT first_time FROM edges WHERE \(firstHasValue)"]
        for field in fields {
            for (payload, order) in [("first_payload", "ASC"), ("last_payload", "DESC")] {
                chosen.append("""
                    SELECT (
                        SELECT time FROM samples WHERE entity = ?2 AND time BETWEEN first_time AND last_time
                        AND \(hasValue(field, in: "payload")) ORDER BY time \(order) LIMIT 1
                    ) FROM edges WHERE first_time < last_time AND COALESCE(\(hasValue(field, in: payload)), 0) = 0
                    """)
            }
        }
        return """
            WITH buckets AS (
                SELECT MIN(time) AS first_time, MAX(time) AS last_time
                FROM samples WHERE time >= ?1 AND entity = ?2
                GROUP BY CAST(time / \(bucket) AS INTEGER)
            ), edges AS MATERIALIZED (
                SELECT first_time, last_time, first_sample.payload AS first_payload, last_sample.payload AS last_payload
                FROM buckets
                JOIN samples AS first_sample ON first_sample.entity = ?2 AND first_sample.time = first_time
                JOIN samples AS last_sample ON last_sample.entity = ?2 AND last_sample.time = last_time
            ), chosen(time) AS (\(chosen.joined(separator: " UNION ")))
            SELECT time, payload FROM samples
            WHERE time >= ?1 AND entity = ?2 AND time IN (SELECT time FROM chosen) ORDER BY time
            """
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { throw error() }
        return s
    }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }
    private func bind(_ data: Data, to statement: OpaquePointer, index: Int32) throws {
        let result = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard result == SQLITE_OK else { throw error() }
    }
    private func blob(_ s: OpaquePointer, column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(s, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(s, column)))
    }
    private func error() -> PulseError { .database(String(cString: sqlite3_errmsg(db))) }
}
