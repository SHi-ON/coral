import CoralCore
import CoralMac
import CoralTestSupport
import Foundation
import Testing

@Suite struct RecordsTests {
    private static let date = Date(timeIntervalSince1970: 1_800_000_000)
    private static let alert = AlertID.collapsed(
        WindowToken(lulu: ProcessIdentity(pid: 1, startSeconds: 2, startMicroseconds: 3), number: 1))
    private static let decision = Decision(
        verdict: .allow, source: .judge, reason: "expected", duration: .hours(23))

    private static func record(_ outcome: RecordOutcome, decision: Decision? = decision) -> LogRecord {
        LogRecord(
            AlertRecord(
                alert: alert, name: "to\u{202E}ol\u{1B}[31m\n", endpoint: "exa\u{200B}mple.com",
                outcome: outcome, decision: decision),
            at: date)
    }

    @Test(
        arguments: [
            (RecordOutcome.pressed(.allow), LogRecord.Verdict.allow, LogRecord.Source.judge),
            (.pressed(.block), .block, .judge),
            (.wouldPress(.allow), .left, .judge),
            (.left(.decided("unsure")), .left, .judge),
            (.unconfirmed("no rule"), .unconfirmed, .judge),
            (.conflict("other rule"), .confirmationMismatch, .judge),
            (.closedEnded, .closed, .programEnded),
            (.closedBeforeAnswered, .closedBeforeAnswered, .listener),
        ])
    func verdicts(outcome: RecordOutcome, verdict: LogRecord.Verdict, source: LogRecord.Source) {
        let record = Self.record(outcome)
        #expect(record.verdict == verdict)
        #expect(record.source == source)
        var decided = verdict == .allow || verdict == .block
        if case .wouldPress = outcome { decided = true }
        #expect((record.duration != nil) == decided)
    }

    @Test("a rule the press caused is logged beside the rule that confirmed it")
    func causedRule() {
        let line = LogRecord(
            AlertRecord(
                alert: Self.alert, name: "tool", endpoint: "example.com", outcome: .pressed(.allow),
                decision: Self.decision, savedRuleID: "rule-2", causedRuleID: "rule-2"),
            at: Self.date)
        #expect(line.ruleUUID == "rule-2" && line.savedRuleUUID == "rule-2")
        #expect(Self.record(.pressed(.allow)).ruleUUID == nil)
    }

    @Test func unprovenCloseOfAnEndedProgramNamesItsSource() {
        #expect(Self.record(.unconfirmed("window stayed"), decision: nil).source == .programEnded)
    }

    @Test("C14.5: alert text is cleaned, and fields have their documented names")
    func typedLine() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "listen-log.jsonl")
        var record = Self.record(.pressed(.allow))
        record.savedRuleUUID = "rule-2"
        record.ledgerID = 4
        try DecisionLog(url: url).append(record)
        let line = try Data(contentsOf: url)
        #expect(line.last == UInt8(ascii: "\n"))
        let fields = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(fields["name"] as? String == "tool")
        #expect(fields["host"] as? String == "example.com")
        #expect(fields["ts"] as? Int == 1_800_000_000)
        #expect(fields["verdict"] as? String == "allow")
        #expect(fields["saved_rule_uuid"] as? String == "rule-2")
        #expect(fields["ledger_id"] as? Int == 4)
        #expect(fields["duration"] as? String == "expires in 23 hours")
        #expect(fields["pid"] == nil)
    }

    @Test func rotationKeepsOneOldFileAndEndsACutLine() throws {
        let folder = try TemporaryFolder()
        let file = RotatingFile(url: folder.url.appending(path: "a.log"), limit: 12)
        try Data("cut".utf8).write(to: file.url)
        try file.append(Data("one".utf8))
        #expect(try String(contentsOf: file.url, encoding: .utf8) == "cut\none\n")
        try file.append(Data("two-two".utf8))
        try file.append(Data("three".utf8))
        #expect(try String(contentsOf: file.url, encoding: .utf8) == "three\n")
        #expect(try String(contentsOf: file.oldURL, encoding: .utf8) == "two-two\n")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.url.path).sorted()
                == ["a.log", "a.log.1"])
    }

    @Test("C14.15: stale after 120 seconds", arguments: [(120, false), (121, true)])
    func staleness(age: Int, stale: Bool) {
        let status = ListenStatus(pid: 1, ts: 1_800_000_000 - age)
        #expect(status.isStale(at: Self.date) == stale)
    }

    @Test("C14.16: one answer is both the last and the slowest")
    func timing() {
        var status = ListenStatus(pid: 1, ts: 0)
        status.answered(afterMilliseconds: 40)
        #expect(status.lastAnswerMilliseconds == 40)
        #expect(status.slowestAnswerMilliseconds == 40)
        status.answered(afterMilliseconds: 10)
        #expect(status.lastAnswerMilliseconds == 10)
        #expect(status.slowestAnswerMilliseconds == 40)
    }

    @Test func statusSurvivesItsFile() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "listen-status.json")
        #expect(try ListenStatus.load(from: url) == nil)
        var status = ListenStatus(
            pid: 9, ts: 5, permission: .granted,
            openAlerts: [.init(host: "a\nb", program: "/opt/tool", since: 1, reason: "details closed")])
        status.answered(afterMilliseconds: 3)
        try status.save(to: url)
        #expect(try ListenStatus.load(from: url) == status)
        #expect(status.openAlerts.first?.host == "a b")
    }
}
