import CoralCore
import Foundation
import SQLite3

public struct LedgerError: Error, Equatable, CustomStringConvertible {
    public let description: String
}

/// `coral.db`: decisions, their history and the switch. One connection; the listener and each command open
/// their own.
public final class Ledger: LedgerStore {
    static let schemaVersion: Int64 = 1
    /// Milliseconds a command waits for another writer.
    private static let busyTimeout: Int32 = 5000
    /// Milliseconds a switch or owner write waits behind a press transaction. A press can
    /// legitimately hold the transaction for a LuLu verification cache miss inside it
    /// (steps 5–6 warm the cache, but a changed LuLu file stamp can still miss there);
    /// the terminal command must wait out the press (P29), not fail at 5 s. Reads and the
    /// press lock itself keep their own timeouts (the lock takes none).
    private static let writeBusyTimeout: Int32 = 30_000
    /// Milliseconds a write waits before it says so; ordinary writes are done by then.
    private static let quietWait: Int32 = 200

    static let schema = """
        CREATE TABLE IF NOT EXISTS entries (id INTEGER PRIMARY KEY AUTOINCREMENT,
          identity_key TEXT NOT NULL, identity_path TEXT NOT NULL, identity_signer TEXT NOT NULL,
          identity_host TEXT NOT NULL, identity_port TEXT NOT NULL,
          rule_json TEXT NOT NULL, decision_json TEXT NOT NULL,
          decided INTEGER NOT NULL, last_tried INTEGER NOT NULL,
          verdict TEXT NOT NULL, source TEXT NOT NULL, applied INTEGER NOT NULL DEFAULT 0,
          UNIQUE (identity_key, identity_path, identity_signer, identity_host, identity_port));
        CREATE TABLE IF NOT EXISTS history (id INTEGER PRIMARY KEY AUTOINCREMENT,
          entry_id INTEGER NOT NULL REFERENCES entries(id), decided INTEGER NOT NULL,
          verdict TEXT NOT NULL, source TEXT NOT NULL, reason TEXT NOT NULL,
          scores_json TEXT NOT NULL, applied INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS history_entry_idx ON history (entry_id, id);
        CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS entries_lookup_idx ON entries (identity_key, identity_host, identity_port);
        CREATE TABLE IF NOT EXISTS coral_rules (rule_id TEXT PRIMARY KEY, added INTEGER NOT NULL,
          entry_id INTEGER);
        """

    private static let entryColumns = "id, rule_json, decision_json, decided, last_tried, applied"
    static let lookup = """
        SELECT \(entryColumns) FROM entries INDEXED BY entries_lookup_idx
        WHERE identity_key = ? AND identity_host = ? AND identity_port = ?
          AND identity_path = ? AND identity_signer = ?
        """

    private let database: Database
    private let path: String
    /// Called once, when a switch or owner write has to wait behind a press.
    public var onWait: (() -> Void)?
    /// `coralRuleIDs` as last read: good until this or another connection writes.
    private var ruleIDs: (revision: Int64, ids: Set<String>)?

    /// Creates the folder and the database if they are missing. Throws for a damaged or newer database.
    public init(_ file: URL) throws {
        path = file.path(percentEncoded: false)
        try Self.makePrivate(folder: file.deletingLastPathComponent(), database: path)
        database = try Database(path)
        sqlite3_busy_timeout(database.handle, Self.busyTimeout)

        // Before anything is changed: a newer database is left as it is.
        let version = try userVersion()
        try Self.check(version: version, allowingNew: true)
        try database.run("PRAGMA journal_mode = WAL")
        try database.run("PRAGMA foreign_keys = ON")
        // A switch that was turned off must survive a power cut.
        try database.run("PRAGMA synchronous = FULL")
        let report = try database.rows("PRAGMA quick_check") { $0.text(0) }
        guard report == ["ok"] else { throw LedgerError(description: "the ledger is damaged") }

        // A ledger of the older version lacks what was added since; the schema is the same version.
        let added = try database.rows(
            "SELECT name FROM sqlite_master WHERE name IN ('entries_lookup_idx', 'coral_rules')"
        ) { _ in true }
        if version == 0 || added.count < 2 {
            try transaction {
                try Self.check(version: try userVersion(), allowingNew: true)
                try database.script(Self.schema)
                try database.run("PRAGMA user_version = \(Self.schemaVersion)")
            }
        }
    }

    // MARK: Switch

    public func isOn() throws -> Bool {
        // One statement, so that a concurrent `listen on` is seen whole or not at all.
        let sql = """
            SELECT EXISTS (SELECT 1 FROM settings WHERE key = 'acting' AND value = '1')
              AND NOT EXISTS (SELECT 1 FROM settings WHERE key = 'paused' AND value <> '0')
            """
        return try database.rows(sql) { $0.integer(0) == 1 }.first == true
    }

    public func setOn(_ on: Bool) throws {
        try write {
            try setSetting("acting", to: on ? "1" : "0")
            if on {
                try database.run("DELETE FROM settings WHERE key = 'paused'")
                try setSetting("switched_on", to: String(try timesSwitchedOn() + 1))
            }
        }
    }

    public func timesSwitchedOn() throws -> Int {
        try setting("switched_on").flatMap(Int.init) ?? 0
    }

    func setting(_ key: String) throws -> String? {
        try database.rows("SELECT value FROM settings WHERE key = ?", [.text(key)]) { $0.text(0) }.first
    }

    func setSetting(_ key: String, to value: String) throws {
        try database.run(
            """
            INSERT INTO settings (key, value) VALUES (?, ?)
            ON CONFLICT (key) DO UPDATE SET value = excluded.value
            """, [.text(key), .text(value)])
    }

    // MARK: Entries

    public func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64 {
        guard decision.source != .programEnded else {
            throw LedgerError(description: "an ended program's close is never a ledger entry")
        }
        // The ledger does not keep the duration, so it must not count as a change.
        var decision = decision
        decision.duration = .always
        let seconds = Int64(date.timeIntervalSince1970)
        let connection = ConnectionKey(rule)
        let ruleJSON = try Self.json(StoredRule(rule))

        return try write {
            guard let old = try entry(for: connection) else {
                try database.run(
                    """
                    INSERT INTO entries (identity_key, identity_path, identity_signer, identity_host,
                      identity_port, rule_json, decision_json, decided, last_tried, verdict, source)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(connection.key), .text(connection.path),
                        .text(try Self.json(connection.signer)), .text(connection.host),
                        .text(connection.port), .text(ruleJSON),
                        .text(try Self.json(StoredDecision(decision))), .integer(seconds),
                        .integer(seconds), .text(Self.word(decision.verdict)),
                        .text(decision.source.rawValue),
                    ])
                let id = sqlite3_last_insert_rowid(database.handle)
                try addHistory(id, decision, decided: seconds, applied: false)
                return id
            }
            let keepsOld = old.decision.source == .owner && decision.source != .owner
            let effective = keepsOld ? old.decision : decision
            let changed = effective != old.decision
            let applied = old.applied && old.rule.uuid == rule.uuid
            let decided = changed ? seconds : Int64(old.decided.timeIntervalSince1970)
            // The entry is about to lose the id of a rule it saved earlier.
            if !old.rule.uuid.isEmpty, old.rule.uuid != rule.uuid {
                try database.run(
                    """
                    INSERT OR IGNORE INTO coral_rules (rule_id, added, entry_id)
                    SELECT ?, ?, id FROM entries WHERE id = ? AND source <> 'owner'
                      AND (applied = 1 OR id IN (SELECT entry_id FROM history WHERE applied = 1))
                    """, [.text(old.rule.uuid), .integer(seconds), .integer(old.id)])
            }
            try database.run(
                """
                UPDATE entries SET rule_json = ?, decision_json = ?, decided = ?, last_tried = ?,
                  verdict = ?, source = ?, applied = ? WHERE id = ?
                """,
                [
                    .text(ruleJSON), .text(try Self.json(StoredDecision(effective))), .integer(decided),
                    .integer(seconds), .text(Self.word(effective.verdict)), .text(effective.source.rawValue),
                    .integer(applied ? 1 : 0), .integer(old.id),
                ])
            if changed || applied != old.applied {
                try addHistory(old.id, effective, decided: seconds, applied: applied)
            }
            return old.id
        }
    }

    public func markApplied(_ id: Int64, savedRuleID: String?) throws {
        try write {
            var entry = try existingEntry(id)
            if let savedRuleID { entry.rule.uuid = savedRuleID }
            try database.run(
                "UPDATE entries SET applied = 1, rule_json = ? WHERE id = ?",
                [.text(try Self.json(StoredRule(entry.rule))), .integer(id)])
            if !entry.applied {
                let decided = Int64(entry.decided.timeIntervalSince1970)
                try addHistory(id, entry.decision, decided: decided, applied: true)
            }
        }
    }

    public func removeOwnerDecision(_ id: Int64) throws {
        try write {
            let entry = try existingEntry(id)
            guard entry.decision.source == .owner else { return }
            let removed = Decision(verdict: .leave, source: .fallback, reason: "owner decision removed")
            try database.run(
                "UPDATE entries SET decision_json = ?, verdict = ?, source = ? WHERE id = ?",
                [
                    .text(try Self.json(StoredDecision(removed))), .text(Self.word(removed.verdict)),
                    .text(removed.source.rawValue), .integer(id),
                ])
            let decided = Int64(entry.decided.timeIntervalSince1970)
            try addHistory(id, removed, decided: decided, applied: entry.applied)
        }
    }

    public func entry(_ id: Int64) throws -> LedgerEntry? {
        let sql = "SELECT \(Self.entryColumns) FROM entries WHERE id = ?"
        return try database.rows(sql, [.integer(id)], Self.entry).first
    }

    public func entry(for connection: ConnectionKey) throws -> LedgerEntry? {
        let values: [Database.Value] = [
            .text(connection.key), .text(connection.host), .text(connection.port),
            .text(connection.path), .text(try Self.json(connection.signer)),
        ]
        return try database.rows(Self.lookup, values, Self.entry).first
    }

    public func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry] {
        var values: [Database.Value] = []
        var filter = ""
        if let verdict {
            filter = "WHERE verdict = ?"
            values.append(.text(Self.word(verdict)))
        }
        values.append(.integer(Int64(max(limit, 0))))
        return try database.rows(
            "SELECT \(Self.entryColumns) FROM entries \(filter) ORDER BY decided DESC, id DESC LIMIT ?",
            values, Self.entry)
    }

    public func history(_ id: Int64) throws -> [LedgerHistory] {
        let sql = """
            SELECT decided, verdict, source, reason, scores_json, applied
            FROM history WHERE entry_id = ? ORDER BY id
            """
        return try database.rows(sql, [.integer(id)]) { row in
            let stored = StoredDecision(
                verdict: row.text(1), source: row.text(2), reason: row.text(3),
                scores: try Self.value(StoredScores.self, row.text(4)), basis: nil)
            return LedgerHistory(
                decided: row.date(0), decision: try stored.decision(), applied: row.integer(5) != 0)
        }
    }

    public func ownerChoices() throws -> [OwnerChoice] {
        let sql = """
            SELECT identity_key, identity_path, identity_host, identity_port, verdict, rule_json FROM entries
            WHERE source = 'owner' AND verdict IN ('allow', 'block') ORDER BY id
            """
        return try database.rows(sql) { row in
            OwnerChoice(
                key: row.text(0), path: row.text(1), host: row.text(2), port: row.text(3),
                action: row.text(4) == "allow" ? .allow : .block,
                expiration: try Self.value(StoredRule.self, row.text(5)).rule.expiration)
        }
    }

    public func addCoralRule(_ ruleID: String, entry: Int64?, at date: Date) throws {
        try write {
            try database.run(
                "INSERT OR IGNORE INTO coral_rules (rule_id, added, entry_id) VALUES (?, ?, ?)",
                [
                    .text(ruleID), .integer(Int64(date.timeIntervalSince1970)),
                    entry.map(Database.Value.integer) ?? .null,
                ])
        }
    }

    /// The history is large, so the ids are read once per change of the database. A ledger carried
    /// over from the older version has no `coral_rules` rows and says only in its entries and
    /// history that a rule was saved.
    public func coralRuleIDs() throws -> Set<String> {
        let now = try revision()
        if let ruleIDs, ruleIDs.revision == now { return ruleIDs.ids }
        let sql = """
            SELECT json_extract(rule_json, '$.uuid') FROM entries
            WHERE source <> 'owner'
              AND (applied = 1 OR id IN (SELECT entry_id FROM history WHERE applied = 1))
            UNION SELECT rule_id FROM coral_rules
            """
        let ids = Set(try database.rows(sql) { $0.text(0) })
        ruleIDs = (now, ids)
        return ids
    }

    // MARK: Transactions

    public func revision() throws -> Int64 {
        try database.rows("PRAGMA data_version") { $0.integer(0) }.first ?? 0
    }

    public func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value? {
        sqlite3_busy_timeout(database.handle, 0)
        defer { sqlite3_busy_timeout(database.handle, Self.busyTimeout) }
        let code = sqlite3_exec(database.handle, "BEGIN IMMEDIATE", nil, nil, nil)
        if code & 0xff == SQLITE_BUSY { return nil }
        guard code == SQLITE_OK else { throw database.error() }
        // Nothing is written here; ending the transaction only lets the commands in again.
        defer { sqlite3_exec(database.handle, "ROLLBACK", nil, nil, nil) }

        // An open connection keeps writing to a file that was made read only or removed, but no command
        // could still switch it off.
        guard access(path, W_OK) == 0 else {
            throw LedgerError(description: "the ledger cannot be written")
        }
        try Self.check(version: try userVersion(), allowingNew: false)
        return try body(LockedLedger(isOn: try isOn(), ownerChoices: try ownerChoices()))
    }

    /// Waits for other writers and refuses a database that a newer Coral has taken over.
    /// Switch and owner writes wait out a held press transaction (see `writeBusyTimeout`).
    private func write<Result>(_ body: () throws -> Result) throws -> Result {
        // `data_version` does not move for this connection's own writes.
        ruleIDs = nil
        if let notice = onWait {
            sqlite3_busy_timeout(database.handle, Self.quietWait)
            if sqlite3_exec(database.handle, "BEGIN IMMEDIATE", nil, nil, nil) & 0xff == SQLITE_BUSY {
                onWait = nil
                notice()
            } else {
                sqlite3_exec(database.handle, "ROLLBACK", nil, nil, nil)
            }
        }
        sqlite3_busy_timeout(database.handle, Self.writeBusyTimeout)
        defer { sqlite3_busy_timeout(database.handle, Self.busyTimeout) }
        return try transaction {
            try Self.check(version: try userVersion(), allowingNew: false)
            return try body()
        }
    }

    private func transaction<Result>(_ body: () throws -> Result) throws -> Result {
        try database.run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try database.run("COMMIT")
            return result
        } catch {
            sqlite3_exec(database.handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    // MARK: Helpers

    private func userVersion() throws -> Int64 {
        try database.rows("PRAGMA user_version") { $0.integer(0) }.first ?? 0
    }

    private static func check(version: Int64, allowingNew: Bool) throws {
        if version > schemaVersion {
            throw LedgerError(
                description: "ledger schema version \(version) is newer than supported "
                    + "\(schemaVersion); refusing to open")
        }
        guard version == schemaVersion || (allowingNew && version == 0) else {
            throw LedgerError(description: "invalid ledger schema version \(version)")
        }
    }

    /// The folder is 0700 and the database with its side files 0600, before SQLite opens them.
    private static func makePrivate(folder: URL, database: String) throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try restrict(folder.path(percentEncoded: false), to: 0o700)
        for path in [database, database + "-wal", database + "-shm"] {
            // Only a new file is opened: closing a descriptor of an existing one would drop the locks
            // that other connections of this process hold on it.
            let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            if descriptor >= 0 {
                close(descriptor)
            } else if errno == EEXIST {
                try restrict(path, to: 0o600)
            } else {
                throw LedgerError(
                    description: "cannot create the ledger: \(String(cString: strerror(errno)))")
            }
        }
    }

    /// Takes away permissions beyond `allowed` and never adds one.
    private static func restrict(_ path: String, to allowed: mode_t) throws {
        var info = stat()
        // A side file may vanish when another connection closes.
        guard stat(path, &info) == 0 else {
            if errno == ENOENT { return }
            throw LedgerError(description: "cannot read the permissions of the ledger")
        }
        let mode = info.st_mode & 0o7777
        if mode & ~allowed != 0, chmod(path, mode & allowed) != 0 {
            throw LedgerError(description: "cannot make the ledger private")
        }
    }

    private func existingEntry(_ id: Int64) throws -> LedgerEntry {
        guard let entry = try entry(id) else {
            throw LedgerError(description: "no ledger entry with id \(id)")
        }
        return entry
    }

    private func addHistory(_ id: Int64, _ decision: Decision, decided: Int64, applied: Bool) throws {
        try database.run(
            """
            INSERT INTO history (entry_id, decided, verdict, source, reason, scores_json, applied)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .integer(id), .integer(decided), .text(Self.word(decision.verdict)),
                .text(decision.source.rawValue), .text(decision.reason),
                .text(try Self.json(StoredScores(decision.scores))), .integer(applied ? 1 : 0),
            ])
    }

    private static func entry(_ row: Database.Row) throws -> LedgerEntry {
        LedgerEntry(
            id: row.integer(0),
            rule: try value(StoredRule.self, row.text(1)).rule,
            decision: try value(StoredDecision.self, row.text(2)).decision(),
            decided: row.date(3), lastTried: row.date(4), applied: row.integer(5) != 0)
    }

    private static func word(_ verdict: Verdict) -> String {
        verdict == .leave ? "ask" : verdict.rawValue
    }

    /// Compact and with plain slashes, because the signer's text is part of an entry's identity.
    private static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private static func value<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}

// MARK: - Stored forms

/// `scores_json` and the `scores` of `decision_json`: all four numbers, or an empty object for none.
private struct StoredScores: Codable {
    var scores: Scores?

    private enum Key: CodingKey { case telemetry, forbidden, expected, known }

    init(_ scores: Scores?) { self.scores = scores }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if let telemetry = try container.decodeIfPresent(Double.self, forKey: .telemetry),
            let forbidden = try container.decodeIfPresent(Double.self, forKey: .forbidden),
            let expected = try container.decodeIfPresent(Double.self, forKey: .expected),
            let known = try container.decodeIfPresent(Double.self, forKey: .known)
        {
            scores = Scores(telemetry: telemetry, forbidden: forbidden, expected: expected, known: known)
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        guard let scores else { return }
        try container.encode(scores.telemetry, forKey: .telemetry)
        try container.encode(scores.forbidden, forKey: .forbidden)
        try container.encode(scores.expected, forKey: .expected)
        try container.encode(scores.known, forKey: .known)
    }
}

private struct StoredDecision: Codable {
    var verdict, source, reason: String
    var scores: StoredScores?
    var basis: String?

    init(verdict: String, source: String, reason: String, scores: StoredScores?, basis: String?) {
        self.verdict = verdict
        self.source = source
        self.reason = reason
        self.scores = scores
        self.basis = basis
    }

    init(_ decision: Decision) {
        self.init(
            verdict: decision.verdict == .leave ? "ask" : decision.verdict.rawValue,
            source: decision.source.rawValue, reason: decision.reason,
            scores: StoredScores(decision.scores), basis: decision.basis)
    }

    func decision() throws -> Decision {
        guard let verdict = verdict == "ask" ? .leave : Verdict(rawValue: verdict),
            // Older versions stored `failure`.
            let source = source == "failure" ? .fallback : Source(rawValue: source)
        else { throw LedgerError(description: "the ledger holds an unknown verdict or source") }
        return Decision(
            verdict: verdict, source: source, reason: reason, scores: scores?.scores, basis: basis)
    }
}

/// `rule_json`. Keys of older versions that Coral does not use are ignored.
private struct StoredRule: Codable {
    var rule: LuLuRule

    private enum Key: String, CodingKey {
        case uuid, key, name, path, signer, host, port, kind, action, disabled, temporary, created, scope, pid
        case expiration
        case matchType = "match_type"
        case endpointHost = "endpoint_host"
    }

    private enum Other: String, CodingKey {
        case lower = "other"
        case upper = "Other"
    }

    private static let kinds = ["default", "apple", "baseline", "user", "passive"]
    private static let matchTypes: [(String, MatchType)] = [
        ("Exact", .exact), ("Regex", .regex), ("Cidr", .cidr), ("Glob", .glob),
    ]

    init(_ rule: LuLuRule) { self.rule = rule }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        let kind: Int
        if let word = try? values.decode(String.self, forKey: .kind) {
            guard let index = Self.kinds.firstIndex(of: word) else {
                throw LedgerError(description: "the ledger holds an unknown rule kind")
            }
            kind = index
        } else {
            kind = try values.nestedContainer(keyedBy: Other.self, forKey: .kind)
                .decode(Int.self, forKey: .lower)
        }
        let matchType: MatchType
        // Rows of older versions may lack it; their rules were all exact.
        if try !values.contains(.matchType) || values.decodeNil(forKey: .matchType) {
            matchType = .exact
        } else if let word = try? values.decode(String.self, forKey: .matchType) {
            guard let known = Self.matchTypes.first(where: { $0.0 == word }) else {
                throw LedgerError(description: "the ledger holds an unknown match type")
            }
            matchType = known.1
        } else {
            matchType = .other(
                try values.nestedContainer(keyedBy: Other.self, forKey: .matchType)
                    .decode(Int.self, forKey: .upper))
        }
        rule = LuLuRule(
            uuid: try values.decode(String.self, forKey: .uuid),
            key: try values.decode(String.self, forKey: .key),
            path: try values.decode(String.self, forKey: .path),
            name: try values.decode(String.self, forKey: .name),
            signer: try values.decode(Signer.self, forKey: .signer),
            host: try values.decode(String.self, forKey: .host),
            port: try values.decode(String.self, forKey: .port),
            action: try values.decode(RuleAction.self, forKey: .action),
            kind: kind, matchType: matchType,
            disabled: try values.decode(Bool.self, forKey: .disabled),
            created: try values.decode(Int.self, forKey: .created),
            scope: try values.decodeIfPresent(Int.self, forKey: .scope),
            expiration: try values.decodeIfPresent(Int.self, forKey: .expiration),
            pid: try values.decodeIfPresent(Int.self, forKey: .pid),
            temporary: try values.decode(Bool.self, forKey: .temporary),
            endpointHost: try values.decodeIfPresent(String.self, forKey: .endpointHost))
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(rule.uuid, forKey: .uuid)
        try values.encode(rule.key, forKey: .key)
        try values.encode(rule.name, forKey: .name)
        try values.encode(rule.path, forKey: .path)
        try values.encode(rule.signer, forKey: .signer)
        try values.encode(rule.host, forKey: .host)
        try values.encode(rule.port, forKey: .port)
        if Self.kinds.indices.contains(rule.kind) {
            try values.encode(Self.kinds[rule.kind], forKey: .kind)
        } else {
            var other = values.nestedContainer(keyedBy: Other.self, forKey: .kind)
            try other.encode(rule.kind, forKey: .lower)
        }
        try values.encode(rule.action, forKey: .action)
        try values.encode(rule.disabled, forKey: .disabled)
        try values.encode(rule.temporary, forKey: .temporary)
        try values.encode(rule.created, forKey: .created)
        if case .other(let number) = rule.matchType {
            var other = values.nestedContainer(keyedBy: Other.self, forKey: .matchType)
            try other.encode(number, forKey: .upper)
        } else if let known = Self.matchTypes.first(where: { $0.1 == rule.matchType }) {
            try values.encode(known.0, forKey: .matchType)
        }
        try values.encode(rule.scope, forKey: .scope)
        try values.encode(rule.pid, forKey: .pid)
        try values.encode(rule.expiration, forKey: .expiration)
        try values.encode(rule.endpointHost, forKey: .endpointHost)
    }
}

// MARK: - SQLite

/// The few calls of the system library that the ledger needs.
private final class Database {
    enum Value {
        case integer(Int64)
        case text(String)
        case null
    }

    struct Row {
        let statement: OpaquePointer

        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func text(_ column: Int32) -> String {
            guard let bytes = sqlite3_column_text(statement, column) else { return "" }
            let count = Int(sqlite3_column_bytes(statement, column))
            return String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
        }

        func date(_ column: Int32) -> Date { Date(timeIntervalSince1970: TimeInterval(integer(column))) }
    }

    let handle: OpaquePointer

    /// The file must exist.
    init(_ path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw LedgerError(description: "cannot open the ledger: \(String(cString: sqlite3_errstr(code)))")
        }
        self.handle = handle
    }

    deinit { sqlite3_close_v2(handle) }

    func error() -> LedgerError {
        LedgerError(description: "ledger: \(String(cString: sqlite3_errmsg(handle)))")
    }

    /// Several statements without values.
    func script(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in () }
    }

    /// All rows or an error, never a part.
    func rows<Element>(
        _ sql: String, _ values: [Value] = [], _ read: (Row) throws -> Element
    ) throws -> [Element] {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared
        else { throw error() }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in zip(Int32(1)..., values) {
            let code =
                switch value {
                case .integer(let number): sqlite3_bind_int64(statement, index, number)
                case .text(let text):
                    sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), transient)
                case .null: sqlite3_bind_null(statement, index)
                }
            guard code == SQLITE_OK else { throw error() }
        }
        var result: [Element] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(try read(Row(statement: statement)))
            case SQLITE_DONE: return result
            default: throw error()
            }
        }
    }
}
