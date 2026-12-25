import CoralCore
import CoralTestSupport
import Dispatch
import Foundation
import SQLite3
import Testing

@testable import CoralMac

private let start = Date(timeIntervalSince1970: 1_000_000)

private func rule(
    uuid: String = "rule-1", key: String = "com.example.tool", path: String = "/opt/example/tool",
    name: String = "tool", signer: Signer = .developer("Example Signer/One"), host: String = "example.com",
    port: String = "443"
) -> LuLuRule {
    LuLuRule(
        uuid: uuid, key: key, path: path, name: name, signer: signer, host: host, port: port, action: .allow,
        created: 1000)
}

private func decision(
    _ verdict: Verdict = .allow, _ source: Source = .judge, reason: String = "because",
    scores: Scores? = nil
) -> Decision {
    Decision(verdict: verdict, source: source, reason: reason, scores: scores)
}

/// A database in a new temporary folder, kept as long as the value.
private struct Scratch {
    let folder: TemporaryFolder
    let file: URL

    init() throws {
        folder = try TemporaryFolder()
        file = folder.url.appending(path: "data/coral.db")
    }

    var path: String { file.path(percentEncoded: false) }

    func open() throws -> Ledger { try Ledger(file) }

    /// Runs SQL on a connection of its own and returns all rows as text.
    @discardableResult
    func raw(_ sql: String) throws -> [[String]] {
        var handle: OpaquePointer?
        try #require(sqlite3_open(path, &handle) == SQLITE_OK)
        defer { sqlite3_close_v2(handle) }
        let rows = Rows()
        let code = sqlite3_exec(
            handle, sql,
            { context, count, values, _ in
                let row = (0..<Int(count)).map { index in values?[index].map { String(cString: $0) } ?? "NULL"
                }
                Unmanaged<Rows>.fromOpaque(context!).takeUnretainedValue().all.append(row)
                return 0
            }, Unmanaged.passUnretained(rows).toOpaque(), nil)
        try #require(code == SQLITE_OK)
        return rows.all
    }

    private final class Rows { var all: [[String]] = [] }
}

private func mode(_ path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return try #require(attributes[.posixPermissions] as? Int)
}

@Suite struct LedgerTests {
    /// A row as the older version wrote it: none of the keys from `pattern` to `cs_details`, and a
    /// decision without scores and basis.
    private static let oldRule = [
        #""uuid":"OLD-RULE-1""#, #""key":"com.example.tool:Example Signer""#,
        #""path":"/opt/example/tool""#, #""name":"tool""#, #""signer":{"developer":"Example Signer"}"#,
        #""host":"old.example.com""#, #""port":"443""#, #""kind":"user""#, #""action":"allow""#,
        #""disabled":false"#, #""temporary":false"#, #""created":1000"#,
    ]

    private func insertOldRow(_ scratch: Scratch, rule: [String], applied: Int) throws {
        _ = try scratch.open()
        try scratch.raw(
            """
            INSERT INTO entries (identity_key, identity_path, identity_signer, identity_host,
              identity_port, rule_json, decision_json, decided, last_tried, verdict, source, applied)
            VALUES ('com.example.tool:Example Signer', '/opt/example/tool',
              '{"developer":"Example Signer"}', 'old.example.com', '443',
              '{\(rule.joined(separator: ","))}', '{"verdict":"allow","source":"judge","reason":"r"}',
              1000, 1000, 'allow', 'judge', \(applied))
            """)
    }

    @Test("A row of the older version reads: absent optional keys, exact match")
    func oldRow() throws {
        let scratch = try Scratch()
        try insertOldRow(scratch, rule: Self.oldRule, applied: 0)

        let entry = try #require(try scratch.open().entries(verdict: nil, limit: 10).first)

        #expect(entry.rule.matchType == .exact)
        #expect(entry.rule.scope == nil && entry.rule.pid == nil && entry.rule.expiration == nil)
        #expect(entry.rule.endpointHost == nil)
        #expect(entry.decision.scores == nil && entry.decision.basis == nil)
    }

    @Test(
        "A damaged rule still fails",
        arguments: [
            #""match_type":"Bogus""#, #""match_type":7"#, #""match_type":{}"#, #""scope":"wide""#,
        ])
    func damagedRow(extra: String) throws {
        let scratch = try Scratch()
        try insertOldRow(scratch, rule: Self.oldRule + [extra], applied: 0)

        #expect(throws: (any Error).self) { try scratch.open().entries(verdict: nil, limit: 10) }
    }

    @Test("A rule the older version saved and applied is Coral's own, not the owner's decision")
    func oldSavedRuleIsNotAnOwnerChoice() throws {
        let scratch = try Scratch()
        try insertOldRow(scratch, rule: Self.oldRule, applied: 1)
        let saved = LuLuRule(
            uuid: "OLD-RULE-1", key: "com.example.tool:Example Signer", path: "/opt/example/tool",
            name: "tool", signer: .developer("Example Signer"), host: "old.example.com", port: "443",
            action: .allow, kind: 3, created: 1000)
        #expect(RulesArchive.ownerChoices([saved], savedByCoral: []).count == 1)

        let ours = Set(
            try scratch.open().entries(verdict: nil, limit: Int.max).filter(\.applied).map(\.rule.uuid))

        #expect(RulesArchive.ownerChoices([saved], savedByCoral: ours).isEmpty)
    }

    @Test("C11.1 C11.2: host spelling is one entry, another port a new one")
    func identity() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let first = try ledger.record(rule(host: "Example.COM."), decision(), at: start)
        #expect(try ledger.record(rule(), decision(.block), at: start + 1) == first)
        #expect(try ledger.entry(first)?.decision.verdict == .block)
        #expect(try ledger.record(rule(port: "80"), decision(), at: start) != first)
    }

    @Test("C11.3 C11.4: only the owner replaces an owner decision")
    func ownerWins() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(rule(), decision(.allow, .owner), at: start)
        _ = try ledger.record(rule(name: "renamed"), decision(.block), at: start + 1)
        var entry = try #require(try ledger.entry(id))
        #expect(entry.decision.verdict == .allow && entry.decision.source == .owner)
        #expect(entry.rule.name == "renamed")
        #expect(try ledger.history(id).count == 1)
        _ = try ledger.record(rule(), decision(.block, .owner), at: start + 2)
        entry = try #require(try ledger.entry(id))
        #expect(entry.decision.verdict == .block)
        #expect(try ledger.history(id).map(\.decision.verdict) == [.allow, .block])
    }

    @Test("C11.5 C11.6 C11.7 C11.17 C11.22: applied, saved uuid and history")
    func applied() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(rule(), decision(), at: start)
        for _ in 0..<2 { _ = try ledger.record(rule(), decision(), at: start) }
        #expect(try ledger.entry(id)?.applied == false)
        #expect(try ledger.history(id).count == 1)

        try ledger.markApplied(id, savedRuleID: "saved")
        try ledger.markApplied(id, savedRuleID: nil)
        #expect(try ledger.entry(id)?.applied == true)
        #expect(try ledger.entry(id)?.rule.uuid == "saved")
        #expect(try ledger.history(id).map(\.applied) == [false, true])

        _ = try ledger.record(rule(uuid: "saved"), decision(.block), at: start)
        #expect(try ledger.entry(id)?.applied == true)
        _ = try ledger.record(rule(uuid: "other"), decision(.block), at: start)
        #expect(try ledger.entry(id)?.applied == false)
        #expect(try ledger.history(id).map(\.applied) == [false, true, true, false])

        #expect(throws: LedgerError(description: "no ledger entry with id 99")) {
            try ledger.markApplied(99, savedRuleID: "saved")
        }
        #expect(throws: LedgerError.self) { try ledger.markApplied(99, savedRuleID: nil) }
    }

    @Test("C11.8: newest decision first, filtered and limited")
    func list() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let older = try ledger.record(rule(port: "1"), decision(.allow), at: start)
        let newer = try ledger.record(rule(port: "2"), decision(.block), at: start + 10)
        let left = try ledger.record(rule(port: "3"), decision(.leave), at: start + 5)
        #expect(try ledger.entries(verdict: nil, limit: 10).map(\.id) == [newer, left, older])
        #expect(try ledger.entries(verdict: .leave, limit: 10).map(\.id) == [left])
        #expect(try ledger.entries(verdict: nil, limit: 1).map(\.id) == [newer])
        #expect(try ledger.entries(verdict: nil, limit: 0).isEmpty)
    }

    @Test("C11.10: text from strangers is stored as it is")
    func hostileText() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let text = "a\"b'\nc'); DROP TABLE entries; --\u{0}d"
        let stored = rule(
            uuid: text, key: text, path: text, name: text, signer: .developer(text), host: text, port: text)
        let id = try ledger.record(stored, decision(reason: text), at: start)
        let entry = try #require(try ledger.entry(id))
        #expect(entry.rule == stored)
        #expect(entry.decision.reason == text)
        #expect(try ledger.entry(for: ConnectionKey(stored))?.id == id)
        #expect(try ledger.history(id).map(\.decision.reason) == [text])
    }

    @Test("C11.11: two connections write side by side")
    func concurrentWriters() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let file = scratch.file
        DispatchQueue.concurrentPerform(iterations: 2) { writer in
            do {
                let own = try Ledger(file)
                for index in 0..<40 {
                    _ = try own.record(rule(port: "\(writer * 100 + index)"), decision(), at: start)
                }
                _ = try own.record(rule(port: "shared"), decision(), at: start)
            } catch {
                Issue.record(error)
            }
        }
        #expect(try ledger.entries(verdict: nil, limit: 1000).count == 81)
    }

    @Test("C11.12: folder and database files are private, also the side files")
    func privateFiles() throws {
        let scratch = try Scratch()
        let nested = scratch.folder.url.appending(path: "a/b/coral.db")
        let path = nested.path(percentEncoded: false)
        let ledger = try Ledger(nested)
        try ledger.setOn(true)
        #expect(try mode(nested.deletingLastPathComponent().path(percentEncoded: false)) == 0o700)
        for file in [path, path + "-wal", path + "-shm"] {
            #expect(try mode(file) == 0o600)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        _ = try Ledger(nested)
        #expect(try mode(path) == 0o600)
    }

    @Test("C11.13: a newer or negative version is refused and left alone", arguments: [999, -1])
    func foreignVersion(version: Int) throws {
        let scratch = try Scratch()
        _ = try scratch.open()
        try scratch.raw("PRAGMA journal_mode = DELETE; PRAGMA user_version = \(version)")
        #expect(throws: LedgerError.self) { try scratch.open() }
        #expect(try scratch.raw("PRAGMA journal_mode") == [["delete"]])
    }

    @Test("C11.14: other path or signer is another entry without the owner's allow")
    func otherProgram() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(rule(), decision(.allow, .owner), at: start)
        for other in [rule(path: "/opt/example/other"), rule(signer: .adHoc)] {
            #expect(try ledger.entry(for: ConnectionKey(other)) == nil)
            #expect(try ledger.record(other, decision(.block), at: start) != id)
        }
    }

    @Test("C11.15: a retry moves only the last try", arguments: [Source.judge, .owner])
    func retry(source: Source) throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(rule(), decision(.allow, source), at: start)
        _ = try ledger.record(rule(), decision(.allow, .judge), at: start + 60)
        let entry = try #require(try ledger.entry(id))
        #expect(entry.decided == start)
        #expect(entry.lastTried == start + 60)
    }

    @Test("C11.16: settings round trip", arguments: ["one", "two", ""])
    func settings(value: String) throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setSetting("example", to: "before")
        try ledger.setSetting("example", to: value)
        #expect(try ledger.setting("example") == value)
    }

    @Test("C11.18: an old version 1 database opens unchanged")
    func oldDatabase() throws {
        let scratch = try Scratch()
        try FileManager.default.createDirectory(
            at: scratch.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let oldSchema = Ledger.schema.split(separator: "CREATE INDEX IF NOT EXISTS entries_lookup_idx")[0]
        let oldRule =
            #"{"uuid":"u","key":"k","name":"n","path":"/p","signer":{"developer":"A/B"},"host":"example.com","#
            + #""port":"443","kind":"user","action":"allow","disabled":false,"temporary":false,"created":5}"#
        let pattern = oldRule.dropLast() + #","match_type":"Exact"}"#
        let oldDecision = #"{"verdict":"ask","source":"failure","reason":"r"}"#
        try scratch.raw(
            """
            \(oldSchema);
            PRAGMA user_version = 1;
            INSERT INTO entries VALUES (7, 'k', '/p', '{"developer":"A/B"}', 'example.com', '443',
              '\(pattern)', '\(oldDecision)', 10, 20, 'ask', 'failure', 0);
            INSERT INTO history VALUES (1, 7, 10, 'ask', 'failure', 'r', '{}', 0);
            """)
        let rows = "SELECT * FROM entries; SELECT * FROM history"
        let before = try scratch.raw(rows)

        let ledger = try scratch.open()
        let connection = ConnectionKey(
            key: "k", path: "/p", signer: .developer("A/B"), host: "example.com", port: "443")
        let entry = try #require(try ledger.entry(for: connection))
        #expect(entry.id == 7)
        #expect(entry.decision == decision(.leave, .fallback, reason: "r"))
        #expect(entry.rule.kind == 3 && entry.rule.matchType == .exact)
        #expect(try ledger.history(7).map(\.decision.source) == [.fallback])
        #expect(try scratch.raw(rows) == before)
    }

    @Test(
        "C11.19: off unless acting is set and nothing is paused",
        arguments: [
            ([:], false), (["acting": "0"], false), (["acting": "1"], true),
            (["acting": "1", "paused": "1"], false), (["paused": "1"], false),
        ] as [([String: String], Bool)])
    func switchState(settings: [String: String], on: Bool) throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        for (key, value) in settings { try ledger.setSetting(key, to: value) }
        #expect(try ledger.isOn() == on)
    }

    @Test("C11.20: listen on ends an old pause, listen off switches off")
    func switching() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setSetting("paused", to: "1")
        try ledger.setOn(true)
        #expect(try ledger.isOn())
        #expect(try ledger.setting("paused") == nil)
        try ledger.setOn(false)
        #expect(try !ledger.isOn())
    }

    enum Broken: CaseIterable { case readOnly, readOnlyAfterOpen, damaged, newer, newerAfterOpen, removed }

    @Test("C11.21: a broken ledger never reaches the press", arguments: Broken.allCases)
    func neverPresses(state: Broken) throws {
        let scratch = try Scratch()
        var open: Ledger? = try scratch.open()
        try open?.setOn(true)
        let manager = FileManager.default
        switch state {
        case .readOnly, .readOnlyAfterOpen:
            if state == .readOnly { open = nil }
            try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: scratch.path)
        case .damaged:
            open = nil
            try Data(repeating: 0x5a, count: 8192).write(to: scratch.file)
        case .newer, .newerAfterOpen:
            if state == .newer { open = nil }
            try scratch.raw("PRAGMA user_version = 2")
        case .removed:
            try manager.removeItem(at: scratch.file)
        }
        var pressed = false
        #expect(throws: (any Error).self) {
            let ledger = try open ?? scratch.open()
            _ = try ledger.withPressLock { _ in pressed = true }
        }
        #expect(!pressed)
        if state != .removed, state != .readOnlyAfterOpen {
            #expect(throws: (any Error).self) {
                _ = try (open ?? scratch.open()).record(rule(), decision(), at: start)
            }
        }
    }

    @Test("C11.23: a removed owner decision is no longer an owner choice")
    func removeOwner() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(rule(), decision(.block, .owner), at: start)
        let judged = try ledger.record(rule(port: "80"), decision(.block), at: start)
        #expect(try ledger.ownerChoices().map(\.action) == [.block])
        try ledger.removeOwnerDecision(id)
        try ledger.removeOwnerDecision(judged)
        #expect(try ledger.ownerChoices().isEmpty)
        #expect(try ledger.entry(judged)?.decision.verdict == .block)
        _ = try ledger.record(rule(), decision(.allow), at: start + 1)
        #expect(try ledger.entry(id)?.decision.verdict == .allow)
        #expect(throws: LedgerError.self) { try ledger.removeOwnerDecision(99) }
    }

    @Test("An owner choice carries the expiry of its rule", arguments: [nil, 2_000_000])
    func ownerExpiry(expiration: Int?) throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        var expiring = rule()
        expiring.expiration = expiration
        _ = try ledger.record(expiring, decision(.allow, .owner), at: start)
        #expect(try ledger.ownerChoices().map(\.expiration) == [expiration])
        #expect(try ledger.withPressLock { $0.ownerChoices.map(\.expiration) } == [expiration])
    }

    @Test("A partial rule_json throws for owner choices instead of dropping the expiry")
    func partialRuleJSONThrowsForOwnerChoices() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        var expiring = rule()
        expiring.expiration = 2_000_000
        _ = try ledger.record(expiring, decision(.allow, .owner), at: start)
        #expect(try ledger.ownerChoices().map(\.expiration) == [2_000_000])
        try scratch.raw(#"UPDATE entries SET rule_json = '{"uuid":"x"}'"#)
        #expect(throws: (any Error).self) { try ledger.ownerChoices() }
    }

    @Test("C11.24: the lookup by key, host and port uses the extra index")
    func lookupIndex() throws {
        let scratch = try Scratch()
        _ = try scratch.open()
        let plan = try scratch.raw("EXPLAIN QUERY PLAN " + Ledger.lookup.replacing("?", with: "''"))
        #expect(plan.contains { $0.contains { $0.contains("USING INDEX entries_lookup_idx") } })
    }

    @Test("Scores and basis are kept")
    func scores() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        var judged = decision(scores: Scores(telemetry: 0.1, forbidden: 0.2, expected: 0.3, known: 0.4))
        judged.basis = "basis"
        let id = try ledger.record(rule(), judged, at: start)
        #expect(try ledger.entry(id)?.decision == judged)
        #expect(try ledger.history(id).first?.decision.scores == judged.scores)
    }

    @Test("C12.12: a saved judge answer is reused for its exact host and port, not for another port")
    func savedAnswerOnlyForItsHostAndPort() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let policy = try Policy(
            data: Data(
                """
                statement = "Allow what a program needs."
                on_undecided = "allow_all"
                [judge]
                omp = "/opt/tools/bin/omp"
                model = "@judge"
                """.utf8), home: "/Users/ada")
        let now = start.addingTimeInterval(3600)
        let high = Scores(telemetry: 0.97, forbidden: 0.90, expected: 0.90, known: 0.90)
        var judged = decision(.block, .judge, scores: high)
        judged.basis = Decide.basis(policy: policy, about: "")
        let id = try ledger.record(rule(), judged, at: start)
        try ledger.markApplied(id, savedRuleID: nil)

        let program = Program(
            key: "com.example.tool", path: "/opt/example/tool", name: "tool",
            signer: .developer("Example Signer/One"))
        // The caller contract in Decide.Context.saved: the ledger's saved answer for this
        // exact connection, looked up by key, host and port. Reuse within 23 h, with the
        // same basis, applied, is Decide's (C8.16); only the host and port boundary is
        // sharpened here.
        func decide(host: String, port: UInt16) throws -> DecisionAnswer {
            let endpoint = Endpoint(shown: host, address: nil, port: port, transport: "TCP")
            let snapshot = AlertSnapshot(
                id: AlertID(
                    window: WindowToken(
                        lulu: ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 2), number: 3),
                    fingerprint: "fp"),
                pid: 42, name: program.name, path: program.path, args: "", timeStamp: "t",
                endpoint: endpoint, scope: .remoteEndpoint, duration: .always)
            let input = DecisionInput(snapshot: snapshot, program: program)
            let entry = try ledger.entry(
                for: ConnectionKey(
                    key: program.key, path: program.path, signer: program.signer, host: host,
                    port: String(port)))
            let saved = entry.flatMap { found in
                found.decision.scores.map {
                    Decide.SavedScores(
                        scores: $0, basis: found.decision.basis ?? "", decided: found.decided,
                        applied: found.applied)
                }
            }
            return Decide.decide(
                input,
                in: Decide.Context(policy: policy, saved: saved, home: "/Users/ada", now: now))
        }

        let reused = try decide(host: "example.com", port: 443)
        guard case .decided(let reusedDecision) = reused else {
            Issue.record("saved answer was not reused on its own port: \(reused)")
            return
        }
        #expect(reusedDecision.verdict == .block)
        #expect(reusedDecision.source == .judge)
        #expect(reusedDecision.scores == high)

        let otherPort = try decide(host: "example.com", port: 8443)
        guard case .needsJudge(let queries) = otherPort else {
            Issue.record("saved answer was reused on another port: \(otherPort)")
            return
        }
        #expect(queries.first?.port == 8443)

        guard case .needsJudge = try decide(host: "other.example", port: 443) else {
            Issue.record("saved answer was reused for another host")
            return
        }
    }

    enum Command: CaseIterable { case off, block, allow }

    @Test("A command waits while the press lock is held", arguments: Command.allCases)
    func commandWaits(command: Command) throws {
        let scratch = try Scratch()
        let listener = try scratch.open()
        try listener.setOn(true)
        nonisolated(unsafe) let terminal = try scratch.open()
        let finished = DispatchSemaphore(value: 0)
        let revision = try listener.revision()

        let held = try listener.withPressLock { locked in
            Thread.detachNewThread {
                do {
                    switch command {
                    case .off: try terminal.setOn(false)
                    case .block: _ = try terminal.record(rule(), decision(.block, .owner), at: start)
                    case .allow: _ = try terminal.record(rule(), decision(.allow, .owner), at: start)
                    }
                } catch {
                    Issue.record(error)
                }
                finished.signal()
            }
            // The only real wait: without the lock the command is done within milliseconds.
            #expect(finished.wait(timeout: .now() + 0.3) == .timedOut)
            let stillOn = try listener.isOn()
            let choices = try listener.ownerChoices()
            #expect(stillOn && choices.isEmpty)
            return locked
        }

        #expect(held == LockedLedger(isOn: true, ownerChoices: []))
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(try listener.revision() != revision)
        let after = try listener.withPressLock { $0 }
        #expect(after?.isOn == (command != .off))
        #expect(after?.ownerChoices.count == (command == .off ? 0 : 1))
    }

    @Test("S4: listen off waits out a press held past the old 5 s timeout, then completes")
    func listenOffWaitsOutLongPress() throws {
        let scratch = try Scratch()
        let listener = try scratch.open()
        try listener.setOn(true)
        nonisolated(unsafe) let terminal = try scratch.open()
        let finished = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)

        let held = try listener.withPressLock { locked in
            Thread.detachNewThread {
                started.signal()
                do {
                    try terminal.setOn(false)
                } catch {
                    Issue.record(error)
                }
                finished.signal()
            }
            #expect(started.wait(timeout: .now() + 2) == .success)
            // Past the old 5 s busy timeout the command must still be waiting, not
            // failed: a press can hold the transaction this long when LuLu's check
            // misses its cache inside it, and P29 says the command waits it out.
            #expect(finished.wait(timeout: .now() + 5.5) == .timedOut)
            let stillOn = try listener.isOn()
            #expect(stillOn)
            return locked
        }

        #expect(held?.isOn == true)
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(try listener.isOn() == false)
    }

    @Test("A writing command makes the press try later, without waiting")
    func busy() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        var other: OpaquePointer?
        try #require(sqlite3_open(scratch.path, &other) == SQLITE_OK)
        defer { sqlite3_close_v2(other) }
        try #require(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)

        var pressed = false
        let clock = ContinuousClock()
        let waited = try clock.measure {
            let result: Void? = try ledger.withPressLock { _ in pressed = true }
            #expect(result == nil)
        }
        #expect(!pressed)
        #expect(waited < .seconds(4))

        try #require(sqlite3_exec(other, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        #expect(try ledger.withPressLock { _ in true } == true)
    }

    @Test("The press lock is released when the press throws")
    func released() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        struct Failed: Error {}
        #expect(throws: Failed.self) { try ledger.withPressLock { _ in throw Failed() } }
        try scratch.open().setOn(true)
        #expect(try ledger.isOn())
    }
}

@Suite struct LedgerWaitTests {
    @Test("S-e: a switch write held off by a press says once that it waits, then happens")
    func saysItWaits() throws {
        let scratch = try Scratch()
        let press = try scratch.open()
        try press.setOn(true)
        let waiting = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let file = scratch.file
        let notices = Locked(0)
        let outcome = try press.withPressLock { _ in
            Thread.detachNewThread {
                defer { finished.signal() }
                guard let command = try? Ledger(file) else { return }
                command.onWait = {
                    notices.update { $0 += 1 }
                    waiting.signal()
                }
                try? command.setOn(false)
            }
            return waiting.wait(timeout: .now() + 20)
        }
        #expect(outcome == .success)
        #expect(finished.wait(timeout: .now() + 20) == .success)
        #expect(notices.value == 1)
        #expect(try press.isOn() == false)
    }
}

@Suite struct CoralRuleIDTests {
    @Test("Coral's own rules: applied by entry or history, never owner-decided or never applied")
    func oldRows() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        func row(_ name: String, source: String, applied: Int, history: [Int]) throws {
            try scratch.raw(
                """
                INSERT INTO entries (identity_key, identity_path, identity_signer, identity_host,
                  identity_port, rule_json, decision_json, decided, last_tried, verdict, source, applied)
                VALUES ('\(name)', '/opt/invented/\(name)', '{}', 'example.com', '443',
                  '{"uuid":"\(name)"}', '{}', 1, 1, 'allow', '\(source)', \(applied))
                """)
            for flag in history {
                try scratch.raw(
                    """
                    INSERT INTO history (entry_id, decided, verdict, source, reason, scores_json, applied)
                    SELECT max(id), 1, 'allow', '\(source)', 'invented', 'null', \(flag) FROM entries
                    """)
            }
        }
        try row("only-history", source: "judge", applied: 0, history: [1, 0])
        try row("only-entry", source: "policy", applied: 1, history: [])
        try row("never", source: "judge", applied: 0, history: [0])
        try row("owners", source: "owner", applied: 1, history: [1])
        #expect(try ledger.coralRuleIDs() == ["only-history", "only-entry"])
    }

    @Test("an earlier rule id of a connection stays Coral's after a newer press and a reopen")
    func earlierRuleStays() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let decision = Decision(verdict: .allow, source: .judge, reason: "invented")
        let unsaved = LuLuRule(
            uuid: "", key: "/opt/invented/tool", path: "/opt/invented/tool", name: "tool",
            signer: .unsigned, host: "example.com", port: "443", action: .allow)
        for id in ["first", "second"] {
            let entry = try ledger.record(unsaved, decision, at: Date(timeIntervalSince1970: 1))
            try ledger.markApplied(entry, savedRuleID: id)
        }
        #expect(try scratch.open().coralRuleIDs() == ["first", "second"])
    }

    @Test("the older version opens a ledger with Coral's rule table: same version, same three tables")
    func olderVersionStillOpens() throws {
        let scratch = try Scratch()
        try scratch.open().addCoralRule("kept", entry: nil, at: Date(timeIntervalSince1970: 1))
        // What the older version does on open: it refuses a higher version and runs its own schema.
        #expect(try scratch.raw("PRAGMA user_version") == [["1"]])
        let old = Ledger.schema.split(separator: "CREATE INDEX IF NOT EXISTS entries_lookup_idx")[0]
        for statement in old.split(separator: ";") where statement.contains("CREATE") {
            try scratch.raw(String(statement))
        }
        #expect(try scratch.open().coralRuleIDs() == ["kept"])
    }

    @Test("a ledger made without the rule table gets it on the next open")
    func ledgerWithoutTheTable() throws {
        let scratch = try Scratch()
        _ = try scratch.open()
        try scratch.raw("DROP TABLE coral_rules")
        #expect(try scratch.open().coralRuleIDs().isEmpty)
    }
}
