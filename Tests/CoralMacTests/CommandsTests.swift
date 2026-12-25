import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

private let start = Date(timeIntervalSince1970: 1_700_000_000)
private let good = Scores(telemetry: 0.05, forbidden: 0.05, expected: 0.9, known: 0.95)
private let unsure = Scores(telemetry: 0.01, forbidden: 0.01, expected: 0.1, known: 0.99)
private let utc = TimeZone(secondsFromGMT: 0)!

private func rule(
    uuid: String = "rule-1", key: String = "com.example.tool", path: String = "/opt/example/tool",
    name: String = "tool", signer: Signer = .developer("Example Signer/One (TEAM123456)"),
    host: String = "example.com", port: String = "443", action: RuleAction = .allow
) -> LuLuRule {
    LuLuRule(
        uuid: uuid, key: key, path: path, name: name, signer: signer, host: host, port: port,
        action: action, created: 1000)
}

private func policy(_ text: String = "") throws -> Policy {
    try Policy(data: Data(text.utf8), home: "/home/tester")
}

private struct Scratch {
    let folder: TemporaryFolder

    init() throws { folder = try TemporaryFolder() }
    var ledgerURL: URL { folder.url.appending(path: "data/coral.db") }
    var policyURL: URL { folder.url.appending(path: "policy.toml") }

    func open() throws -> Ledger { try Ledger(ledgerURL) }

    func writePolicy(_ text: String) throws {
        try FileManager.default.createDirectory(
            at: policyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: policyURL)
    }
}

private struct ThrowingRules: RulesSource {
    struct Broken: Error {}

    func rules() throws -> [LuLuRule] { throw Broken() }
}

private func cleanText(_ text: String) -> Bool {
    !text.unicodeScalars.contains {
        $0 == "\u{1B}" || $0.properties.generalCategory == .format
            || $0.properties.generalCategory == .control
    }
}

private func fixture(_ name: String) throws -> String {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Tests/Fixtures/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func fixtureRules() -> LuLuRulesFile {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Tests/Fixtures/rules.plist")
    return LuLuRulesFile(path: url.path(percentEncoded: false))
}

@Suite struct CommandsTests {
    // MARK: - log

    @Test("C14.10 C14.21 log lists newest first, --left only left ones, empty left says so")
    func logList() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let first = try ledger.record(
            rule(), Decision(verdict: .allow, source: .judge, reason: "meets the allow rules", scores: good),
            at: start)
        let second = try ledger.record(
            rule(uuid: "rule-2", host: "blocked.example"),
            Decision(verdict: .block, source: .policy, reason: "no way"), at: start + 60)
        let third = try ledger.record(
            rule(uuid: "rule-3", host: "left.example"),
            Decision(verdict: .leave, source: .fallback, reason: "unsure, left"), at: start + 120)

        let all = try LogCommand.run(ledger: ledger)
        #expect(all.lines.count == 3)
        #expect(all.lines[0].hasPrefix("\(DisplayText.time(start + 120))  #\(third) ask/fallback "))
        #expect(all.lines[0].contains("left.example:443"))
        #expect(all.lines[0].contains("applied=no scores=- unsure, left"))
        #expect(all.lines[1].hasPrefix("\(DisplayText.time(start + 60))  #\(second) block/policy "))
        #expect(all.lines[2].contains("#\(first) allow/judge"))
        #expect(all.lines[2].contains("scores=telemetry=0.05,forbidden=0.05,expected=0.90,known=0.95"))
        #expect(all.failures.isEmpty)

        #expect(try LogCommand.run(ledger: ledger, limit: 1).lines.count == 1)

        let left = try LogCommand.run(ledger: ledger, left: true)
        #expect(left.lines.count == 1)
        #expect(left.lines[0].contains("#\(third) ask/fallback"))

        let empty = try Scratch()
        #expect(try LogCommand.run(ledger: empty.open(), left: true).lines == ["nothing left"])
    }

    @Test("C14.21 log ID shows entry and history; unknown id exits 1")
    func logOne() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(
            rule(), Decision(verdict: .leave, source: .fallback, reason: "first"), at: start)
        _ = try ledger.record(
            rule(), Decision(verdict: .allow, source: .judge, reason: "second", scores: good),
            at: start + 10)
        try ledger.markApplied(id, savedRuleID: "saved-1")

        let output = try LogCommand.run(ledger: ledger, id: id)
        #expect(output.lines[0].hasPrefix("entry \(id): example.com:443 "))
        #expect(output.lines[0].contains("allow judge applied=yes last=\(DisplayText.time(start + 10))"))
        #expect(output.lines.count == 4)
        #expect(output.lines[1].contains("ask/fallback applied=no scores=- first"))
        #expect(output.lines[2].contains("allow/judge applied=no scores=telemetry=0.05"))
        #expect(output.lines[3].contains("allow/judge applied=yes scores=telemetry=0.05"))

        do {
            _ = try LogCommand.run(ledger: ledger, id: 99)
            Issue.record("unknown id must fail")
        } catch let error as CommandError {
            #expect(error.description == "id 99: no such entry")
        }
    }

    @Test("C14.5 untrusted text is cleaned in log and allow output")
    func untrustedCleaned() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let dirty = rule(
            key: "k", path: "/opt/\u{200B}tool", name: "to\u{1B}[31mol\u{202E}l",
            signer: .unsigned, host: "example.com")
        let id = try ledger.record(
            dirty, Decision(verdict: .leave, source: .fallback, reason: "why\u{2066} not"), at: start)

        let logged = try LogCommand.run(ledger: ledger)
        #expect(logged.lines.allSatisfy(cleanText))
        #expect(logged.lines[0].contains("example.com:443 (unsigned)"))

        let allowed = try OwnerDecisionCommand.run(
            verdict: .allow, ids: [id], ledger: ledger, policy: try policy(), now: start + 1)
        #expect(allowed.lines.allSatisfy(cleanText))
        #expect(allowed.failures.allSatisfy(cleanText))
    }

    // MARK: - allow, block, undo

    @Test("C14.8 allow of a policy-blocked entry is refused and changes nothing")
    func allowRefused() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(
            rule(host: "telemetry.example"),
            Decision(verdict: .leave, source: .fallback, reason: "left"), at: start)
        let blocked = try policy(
            """
            [[block]]
            reason = "no telemetry hosts"
            hosts = ["telemetry.example"]
            programs = ["/opt/example/tool"]
            """)

        let output = try OwnerDecisionCommand.run(
            verdict: .allow, ids: [id], ledger: ledger, policy: blocked, now: start + 1)
        #expect(output.lines.isEmpty)
        #expect(!output.failures.isEmpty)
        #expect(output.failures.count == 1)
        #expect(output.failures[0].hasPrefix("id \(id): refused: policy blocks "))
        #expect(output.failures[0].contains("(no telemetry hosts)"))
        #expect(output.failures[0].contains("- edit the policy to allow it"))
        #expect(try ledger.entry(id)?.decision.source == .fallback)
        #expect(try ledger.entry(id)?.decision.verdict == .leave)
    }

    @Test("C14.9 C14.35 allow and block record owner decisions after every id is processed")
    func allowBlock() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let first = try ledger.record(
            rule(host: "one.example"),
            Decision(verdict: .leave, source: .fallback, reason: "left"), at: start)
        let second = try ledger.record(
            rule(uuid: "rule-2", host: "two.example"),
            Decision(verdict: .leave, source: .fallback, reason: "left"), at: start)

        let allowed = try OwnerDecisionCommand.run(
            verdict: .allow, ids: [first, 99, second], ledger: ledger, policy: try policy(),
            now: start + 1)
        #expect(allowed.lines.count == 2)
        #expect(allowed.lines[0].hasPrefix("\(first): owner allow recorded for one.example:443"))
        #expect(allowed.lines[0].contains("; Coral presses it at the next alert"))
        #expect(allowed.failures == ["id 99: no such entry"])
        #expect(!allowed.failures.isEmpty)
        #expect(
            try ledger.entry(first)?.decision
                == Decision(
                    verdict: .allow, source: .owner, reason: "you allowed this connection"))
        #expect(try ledger.entry(second)?.decision.source == .owner)

        // A block of a connection a policy allow covers is recorded and wins next time.
        let allowing = try policy(
            """
            [[allow]]
            reason = "tool may call out"
            hosts = ["one.example"]
            programs = ["/opt/example/tool"]
            """
        )
        let blocked = try OwnerDecisionCommand.run(
            verdict: .block, ids: [first], ledger: ledger, policy: nil, now: start + 2)
        #expect(blocked.lines[0].contains("owner block recorded for one.example:443"))
        #expect(blocked.failures.isEmpty)
        let program = Program(
            key: "com.example.tool", path: "/opt/example/tool", name: "tool",
            signer: .developer("Example Signer/One (TEAM123456)"))
        let match = allowing.match(
            program: program, host: "one.example", port: 443,
            ownerChoices: try ledger.ownerChoices(), now: start + 3)
        #expect(match?.decision.verdict == .block)
        #expect(match?.decision.source == .owner)
        #expect(match?.decision.reason == "you blocked this connection")
    }

    @Test("C14.11 undo removes the owner decision and says what LuLu holds")
    func undo() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let id = try ledger.record(
            rule(), Decision(verdict: .allow, source: .owner, reason: "you allowed this connection"),
            at: start)
        let held = rule(uuid: "held-1", host: "Example.COM", action: .allow)

        let clock = FakeClock()
        let present = FakeRulesSource(clock: clock)
        present.state.update { $0 = [held] }
        let withRule = try OwnerDecisionCommand.undo(id: id, ledger: ledger, rules: present)
        #expect(withRule.lines[0].contains("owner decision removed for example.com:443"))
        #expect(withRule.lines[0].contains("delete or disable it in LuLu's Rules window"))
        #expect(try ledger.entry(id)?.decision.source == .fallback)
        #expect(try ledger.entry(id)?.decision.verdict == .leave)

        // Put an owner decision back, then undo with no LuLu rule.
        _ = try ledger.record(
            rule(),
            Decision(
                verdict: .block, source: .owner, reason: "you blocked this connection"), at: start + 1)
        let gone = try OwnerDecisionCommand.undo(
            id: id, ledger: ledger, rules: FakeRulesSource(clock: clock))
        #expect(gone.lines[0].contains("nothing to delete"))

        _ = try ledger.record(
            rule(),
            Decision(
                verdict: .allow, source: .owner, reason: "you allowed this connection"), at: start + 2)
        let unreadable = try OwnerDecisionCommand.undo(id: id, ledger: ledger, rules: ThrowingRules())
        #expect(unreadable.lines[0].contains("could not be read; check yourself"))
        #expect(try ledger.entry(id)?.decision.source == .fallback)

        let unknown = try OwnerDecisionCommand.undo(
            id: 99, ledger: ledger, rules: FakeRulesSource(clock: clock))
        #expect(unknown.failures == ["id 99: no such entry"])
        #expect(!unknown.failures.isEmpty)
    }

    // MARK: - judge

    @Test("C14.6 missing policy is the spec error; --policy names the file to use")
    func missingPolicy() throws {
        let scratch = try Scratch()
        let missing = scratch.policyURL
        do {
            _ = try CommandSupport.loadPolicy(at: missing, home: "/home/tester")
            Issue.record("missing policy must fail")
        } catch let error as CommandError {
            #expect(
                error.description == "missing policy file \(missing.path(percentEncoded: false)): "
                    + "run \"coral install\" first")
        }

        try scratch.writePolicy("on_undecided = \"leave\"\n")
        let loaded = try CommandSupport.loadPolicy(at: scratch.policyURL, home: "/home/tester")
        #expect(loaded.onUndecided == .leave)
    }

    @Test("C14.19 judge button and duration for policy, timed policy, judge and leave")
    func judgeButtons() async throws {
        let clock = FakeClock()
        let fake = FakeJudge(clock: clock)
        fake.state.update { $0.other = .scores(good) }

        let timed = try policy(
            """
            [[allow]]
            reason = "timed allow"
            hosts = ["timed.example"]
            programs = ["/opt/example/tool"]
            expires_hours = 5
            """
        )
        let timedOut = try await JudgeCommand.run(
            cases: [JudgeCommandCase(path: "/opt/example/tool", host: "timed.example", port: 443)],
            policy: timed, judge: fake, json: false, now: start, home: "/home/tester")
        #expect(timedOut.lines[0].contains("decision=allow source=policy button=Allow"))
        #expect(timedOut.lines[0].contains("duration=Expires in 5 hours"))
        #expect(fake.state.value.asked.isEmpty)

        let plain = try policy(
            """
            [[allow]]
            reason = "plain allow"
            hosts = ["plain.example"]
            programs = ["/opt/example/tool"]
            """
        )
        let plainOut = try await JudgeCommand.run(
            cases: [JudgeCommandCase(path: "/opt/example/tool", host: "plain.example", port: 443)],
            policy: plain, judge: fake, json: false, now: start, home: "/home/tester")
        #expect(plainOut.lines[0].contains("duration=Always"))
        #expect(fake.state.value.asked.isEmpty)

        let judged = try await JudgeCommand.run(
            cases: [
                JudgeCommandCase(
                    path: "/opt/example/tool", host: "judged.example", port: 443, signer: "apple")
            ],
            policy: try policy(), judge: fake, json: false, now: start, home: "/home/tester")
        #expect(judged.lines[0].contains("decision=allow source=judge button=Allow"))
        #expect(judged.lines[0].contains("duration=Expires in 23 hours"))
        #expect(judged.lines[0].contains("scores=telemetry=0.05,forbidden=0.05,expected=0.90,known=0.95"))
        #expect(fake.state.value.asked.count == 1)

        fake.state.update { $0.other = .scores(unsure) }
        let left = try await JudgeCommand.run(
            cases: [JudgeCommandCase(path: "/opt/example/tool", host: "left.example", port: 443)],
            policy: try policy(), judge: fake, json: false, now: start, home: "/home/tester")
        #expect(left.lines[0].contains("decision=leave source=judge"))
        #expect(left.lines[0].contains("button=none (leave alert) duration=none"))
    }

    @Test("C14.23 judge --json keeps the allow_all warning off standard output")
    func judgeJSONNotes() async throws {
        let clock = FakeClock()
        let fake = FakeJudge(clock: clock)
        fake.state.update { $0.other = .scores(unsure) }
        let allowAll = try policy("on_undecided = \"allow_all\"\n")

        let output = try await JudgeCommand.run(
            cases: [
                JudgeCommandCase(
                    label: "one", path: "/opt/example/tool", host: "unsure.example", port: 443,
                    signer: "apple")
            ],
            policy: allowAll, judge: fake, json: true, now: start, home: "/home/tester")
        #expect(output.failures.isEmpty)
        #expect(output.notes.count == 2)
        #expect(output.notes[0].contains("allow_all"))
        #expect(output.notes[1].contains("may be decided differently"))
        #expect(!output.lines.joined(separator: "\n").contains("warning"))
        let object = try JSONSerialization.jsonObject(with: Data(output.lines[0].utf8)) as? [String: Any]
        #expect(object?["label"] as? String == "one")
        #expect(object?["program"] as? String == "tool")
        #expect(object?["decision"] as? String == "allow")
        #expect(object?["duration"] as? String == "Expires in 23 hours")
        #expect(object?["button"] as? String == "Allow")
        #expect(object?["on_undecided"] as? String == "allow_all")
        #expect(object?["elapsed_ms"] as? Int != nil)
        #expect(object?["scores"] as? [String: Any] != nil)
    }

    @Test("judge failure under leave is a printed case with exit 0; its own program is not judged")
    func judgeFailureAndOwnProgram() async throws {
        let clock = FakeClock()
        let fake = FakeJudge(clock: clock)
        fake.state.update { $0.outcomes["down.example"] = .failed("judge timed out after 7s") }

        let failed = try await JudgeCommand.run(
            cases: [JudgeCommandCase(path: "/opt/example/tool", host: "down.example", port: 443)],
            policy: try policy(), judge: fake, json: false, now: start, home: "/home/tester")
        #expect(failed.failures.isEmpty)
        #expect(failed.failures.isEmpty)
        #expect(failed.lines[0].contains("decision=leave source=fallback"))
        #expect(failed.lines[0].contains("button=none (leave alert) duration=none"))
        #expect(failed.lines[0].contains("reason=the judge failed: judge timed out after 7s"))

        let ownFake = FakeJudge(clock: clock)
        let ownPolicy = try policy(
            """
            [judge]
            omp = "/opt/tools/bin/omp"
            """
        )
        let own = try await JudgeCommand.run(
            cases: [JudgeCommandCase(path: "/opt/tools/bin/omp", host: "own.example", port: 443)],
            policy: ownPolicy, judge: ownFake, json: false, now: start, home: "/home/tester")
        #expect(own.lines[0].contains("decision=leave source=fallback"))
        #expect(ownFake.state.value.asked.isEmpty)
    }

    @Test("judge --file parses labelled cases and names a bad line")
    func judgeFile() async throws {
        let text =
            "\n"
            + "{\"label\":\"a\",\"path\":\"/opt/example/a\",\"host\":\"a.example\",\"port\":443,\"signer\":\"apple\"}\n"
            + "{\"path\":\"/opt/example/b\",\"host\":\"b.example\",\"port\":53}\n"
        let cases = try JudgeCommand.cases(from: Data(text.utf8))
        #expect(cases.count == 2)
        #expect(cases[0].label == "a")
        #expect(cases[1].port == 53)

        do {
            _ = try JudgeCommand.cases(
                from: Data(
                    "{\"path\":\"/opt/example/a\",\"host\":\"a.example\",\"port\":443}\nnot json\n".utf8))
            Issue.record("bad line must fail")
        } catch let error as CommandError {
            #expect(error.description == "file:2: not a case object")
        }
        do {
            _ = try JudgeCommand.cases(
                from: Data(
                    "{\"path\":\"/opt/example/a\",\"host\":\"a.example\",\"port\":70000}\n".utf8))
            Issue.record("bad port must fail")
        } catch let error as CommandError {
            #expect(error.description == "file:1: not a case object")
        }

        let fake = FakeJudge(clock: FakeClock())
        let output = try await JudgeCommand.run(
            cases: cases, policy: try policy(), judge: fake, json: true, now: start,
            home: "/home/tester")
        #expect(output.lines.count == 2)
        #expect(output.lines[0].contains("\"label\":\"a\""))
        #expect(output.lines[1].contains("\"label\":null"))
    }

    // MARK: - rules list

    @Test("C13.17 C14.12 rules list is byte-identical to the fixtures, filtered included")
    func rulesList() throws {
        let text = try RulesListCommand.run(rules: fixtureRules(), timeZone: utc)
        let expectedText = try fixture("rules-list.txt")
        #expect(text.lines.joined(separator: "\n") + "\n" == expectedText)

        let json = try RulesListCommand.run(rules: fixtureRules(), json: true, timeZone: utc)
        let expectedJSON = try fixture("rules-list.json")
        #expect(json.lines.joined(separator: "\n") + "\n" == expectedJSON)

        let filtered = try RulesListCommand.run(
            rules: fixtureRules(), filter: "example", json: true, timeZone: utc)
        let rows =
            try JSONSerialization.jsonObject(
                with: Data((filtered.lines.joined(separator: "\n") + "\n").utf8)) as? [[String: Any]]
        #expect(rows?.count == 3)
        #expect(rows?.allSatisfy { $0["match_type"] as? String != nil } == true)

        let none = try RulesListCommand.run(
            rules: fixtureRules(), filter: "no-such-thing", json: true, timeZone: utc)
        #expect(none.lines == ["[]"])
        let noneText = try RulesListCommand.run(
            rules: fixtureRules(), filter: "no-such-thing", timeZone: utc)
        #expect(noneText.lines.isEmpty)
    }
}

@Suite struct PolicyFileReadingTests {
    @Test("S-g: a policy file of 1 MiB or more is refused")
    func tooLarge() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "policy.toml")
        var text = Data("statement = \"invented\"\non_undecided = \"leave\"\n".utf8)
        text.append(Data(repeating: UInt8(ascii: "#"), count: 1 << 20))
        try text.write(to: url)
        #expect(throws: CommandError.self) { try CommandSupport.loadPolicy(at: url, home: "/Users/ada") }
    }

    @Test("S-g: a pipe at the policy path is refused without waiting for a writer", .timeLimit(.minutes(1)))
    func pipe() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "policy.toml")
        #expect(mkfifo(url.path(percentEncoded: false), 0o600) == 0)
        #expect(throws: CommandError.self) { try CommandSupport.loadPolicy(at: url, home: "/Users/ada") }
    }
}
