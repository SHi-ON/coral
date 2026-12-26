import CoralCore
import CoralMac
import CoralTestSupport
import Foundation
import Testing

@Suite struct CoralStatusTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Failure: Error {}

    private struct StubLuLu: LuLuChecking {
        var value: LuLuState
        func state() -> LuLuState { value }
    }

    private struct StubRulesError: Error, CustomStringConvertible {
        var description = "rules file is torn"
    }

    private struct StubRules: RulesSource {
        var result: Result<[LuLuRule], StubRulesError>
        func rules() throws -> [LuLuRule] { try result.get() }
    }

    /// A temporary home and data folder, kept apart so the policy and the data files stay separate.
    private struct Scratch {
        let folder: TemporaryFolder
        let clock = FakeClock(date: CoralStatusTests.now)
        var home: URL { folder.url.appending(path: "home") }
        var paths: CoralPaths {
            CoralPaths(home: home, dataDirectory: folder.url.appending(path: "data"))
        }

        init() throws { folder = try TemporaryFolder() }

        func writePolicy(_ text: String) throws {
            let url = paths.policy
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
    }

    private func sources(
        scratch: Scratch, job: ListenerServiceStatus = .enabled,
        lulu: LuLuState = LuLuState(
            installed: true, runningPID: 777, verified: true, passive: .off),
        rules: StubRules = StubRules(result: .success([])),
        notifications: NotificationStatus = .authorized,
        alive: @escaping @Sendable (Int32) -> Bool = { $0 == 4242 }
    ) -> StatusSources {
        let notifier = FakeNotifier(clock: scratch.clock)
        notifier.state.update { $0.status = notifications }
        return StatusSources(
            jobStatus: { job }, lulu: StubLuLu(value: lulu), rules: rules,
            notificationStatus: { await notifier.status() }, isProcessAlive: alive)
    }

    @Test("C14.50: status says in one line that the installed app is another version")
    func versionMismatch() async throws {
        let scratch = try Scratch()
        var sources = sources(scratch: scratch)
        sources.installedVersion = { "0.0.1" }
        let report = await gather(scratch: scratch, sources: sources)

        let line =
            "version: the installed app is 0.0.1 and this command is \(CoralVersion.current); "
            + "run coral install"
        #expect(CoralStatus.text(report, now: Self.now).split(separator: "\n").contains { $0 == line })
        #expect(try json(report)["installed_version"] as? String == "0.0.1")

        for same in [CoralVersion.current, nil] {
            sources.installedVersion = { same }
            let report = await gather(scratch: scratch, sources: sources)
            #expect(!CoralStatus.text(report, now: Self.now).contains("version:"))
        }
    }

    private func freshStatus(scratch: Scratch, age: Int = 10, permission: ListenStatus.Permission = .granted)
        throws
    {
        var status = ListenStatus(
            pid: 4242, ts: Int(Self.now.timeIntervalSince1970) - age, permission: permission)
        status.answered(afterMilliseconds: 120)
        try status.save(to: scratch.paths.status)
    }

    private func gather(scratch: Scratch, sources: StatusSources) async -> CoralStatusReport {
        await CoralStatus.gather(
            paths: scratch.paths, home: scratch.home.path, now: Self.now, sources: sources)
    }

    private func json(_ report: CoralStatusReport) throws -> [String: Any] {
        guard
            let value = try? JSONSerialization.jsonObject(with: Data(CoralStatus.json(report).utf8)),
            let object = value as? [String: Any]
        else { throw Failure() }
        return object
    }

    private func text(_ report: CoralStatusReport) -> String {
        CoralStatus.text(report, now: Self.now)
    }

    @Test("C14.14: healthy and off has no health notes")
    func healthyOff() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("on_undecided = \"leave\"\n")
        try freshStatus(scratch: scratch)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.switchOn == false)
        #expect(report.permissionWord == "granted")
        let text = text(report)
        #expect(text.contains("switch: off"))
        #expect(text.contains("permission: granted for LuLu only"))
        #expect(!text.contains("warning:"))
        #expect(!text.contains("stopped"))
        #expect(!text.contains("passive"))
        let object = try json(report)
        #expect(object["permission"] as? String == "granted")
        #expect((object["counts"] as? [String: Any])?["allow"] as? Int == 0)
        #expect(object["last_decision"] is NSNull)
    }

    @Test(
        "C14.15: a report 120 seconds old is current, at 121 it is stale and never fine",
        arguments: [(120, true), (121, false)])
    func staleness(age: Int, fine: Bool) async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        try freshStatus(scratch: scratch, age: age)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.listenerStale == !fine)
        #expect(report.permissionWord == (fine ? "granted" : "unknown"))
        if fine {
            #expect(text(report).contains("permission: granted"))
        } else {
            #expect(text(report).contains("permission: unknown (listener report is stale"))
            #expect(!text(report).contains("permission: granted"))
        }
        let object = try json(report)
        #expect(object["permission"] as? String == (fine ? "granted" : "unknown"))
        #expect((object["listener"] as? [String: Any])?["stale"] as? Bool == !fine)
    }

    @Test(
        "C14.22: status --json parses in every state",
        arguments: ["running", "not running", "stale", "stopped", "no policy", "no ledger"])
    func jsonInEveryState(state: String) async throws {
        let scratch = try Scratch()
        if state != "no policy" { try scratch.writePolicy("") }
        try freshStatus(scratch: scratch, age: state == "stale" ? 121 : 10)
        if state != "no ledger" { _ = try Ledger(scratch.paths.database) }
        if state == "stopped" {
            try JournalFile(paths: scratch.paths).saveStop(
                StopRecord(reason: "invented", at: Self.now, pid: 4242))
        }
        let report = await gather(
            scratch: scratch, sources: sources(scratch: scratch, alive: { _ in state != "not running" }))
        let object = try json(report)
        #expect(object["open_alerts"] as? [Any] != nil)
        #expect((object["policy"] as? [String: Any])?["loads"] as? Bool == (state != "no policy"))
    }

    @Test("P23: a damaged journal is named with what to do")
    func damagedJournal() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        try FileManager.default.createDirectory(
            at: scratch.paths.data, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: scratch.paths.journal)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.journalDamagedPath == scratch.paths.journal.path)
        let text = text(report)
        #expect(text.contains(scratch.paths.journal.path))
        #expect(text.contains("remove the file"))
        #expect(try json(report)["journal_damaged"] as? String == scratch.paths.journal.path)
    }

    @Test("an intact journal reports its intent, watches and pressed marks")
    func intactJournal() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let state = JournalState(
            watches: [Watch(operation: "op-1", path: "/opt/tool", ruleIDsBefore: [], until: Self.now)],
            pressed: [
                PressedMark(
                    lulu: ProcessIdentity(pid: 1, startSeconds: 2, startMicroseconds: 3), fingerprint: "abc")
            ])
        try JournalFile(paths: scratch.paths).save(state)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.journalDamagedPath == nil)
        #expect(report.journalWatches == 1)
        #expect(report.journalPressedMarks == 1)
    }

    @Test("stop, lock, judge outage and watchdog history are reported")
    func healthNotes() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        var status = ListenStatus(
            pid: 4242, ts: Int(Self.now.timeIntervalSince1970) - 5, permission: .missing)
        status.permissionLostSince = Int(Self.now.timeIntervalSince1970) - 900
        status.screenLockedSince = Int(Self.now.timeIntervalSince1970) - 300
        status.judgeDownSince = Int(Self.now.timeIntervalSince1970) - 1200
        status.judgeError = "judge exited (15) without answering"
        status.watchdogLastReason = "no progress for 90 seconds"
        status.watchdogLastTime = Int(Self.now.timeIntervalSince1970) - 7200
        try status.save(to: scratch.paths.status)
        try JournalFile(paths: scratch.paths).saveStop(
            StopRecord(reason: "a press was not confirmed", at: Self.now.addingTimeInterval(-600), pid: 4242))
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        let text = text(report)
        #expect(
            text.contains(
                "stopped since \(DisplayText.time(Self.now.addingTimeInterval(-600))): a press was not confirmed"
            ))
        #expect(text.contains("permission: missing since"))
        #expect(text.contains("screen locked since"))
        #expect(text.contains("judge: unreachable since"))
        #expect(text.contains("judge exited (15) without answering"))
        #expect(text.contains("watchdog: last ended"))
        #expect(text.contains("no progress for 90 seconds"))
        let object = try json(report)
        #expect(
            object["screen_locked_since"] as? String == DisplayText.time(Self.now.addingTimeInterval(-300)))
        #expect(
            (object["judge"] as? [String: Any])?["error"] as? String == "judge exited (15) without answering")
        #expect((object["stopped"] as? [String: Any])?["reason"] as? String == "a press was not confirmed")
        #expect(
            (object["watchdog_last"] as? [String: Any])?["reason"] as? String == "no progress for 90 seconds")
    }

    @Test("open alerts are listed with reason and age; unclear twins are held for the owner")
    func openAlerts() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let status = ListenStatus(
            pid: 4242, ts: Int(Self.now.timeIntervalSince1970) - 5, permission: .granted,
            openAlerts: [
                ListenStatus.OpenAlert(
                    host: "api.example.com:443", program: "tool (/opt/tool)",
                    since: Int(Self.now.timeIntervalSince1970) - 300,
                    reason: "details closed"),
                ListenStatus.OpenAlert(
                    host: "files.example.com:8443", program: "twin (/opt/twin)",
                    since: Int(Self.now.timeIntervalSince1970) - 7200,
                    reason: LeftReason.unclearTwin.text),
            ])
        try status.save(to: scratch.paths.status)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.openAlerts.count == 2)
        #expect(report.openAlerts[0].ageSeconds == 300)
        #expect(report.unclearTwins == 1)
        let text = text(report)
        #expect(text.contains("api.example.com:443"))
        #expect(text.contains("details closed"))
        #expect(text.contains("open 5m"))
        #expect(text.contains("open 2h"))
        #expect(text.contains("identical alerts cannot be told apart"))
        let object = try json(report)
        let alerts = try #require(object["open_alerts"] as? [[String: Any]])
        #expect(alerts.count == 2)
        #expect(alerts[0]["age_seconds"] as? Int == 300)
        #expect(object["unclear_twins"] as? Int == 1)
    }

    @Test("open alert text from a crafted status file is cleaned before it is shown")
    func craftedStatusAlertTextIsCleaned() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let escape = "\u{1B}[31m"
        let object: [String: Any] = [
            "pid": 4242,
            "ts": Int(Self.now.timeIntervalSince1970) - 5,
            "permission": "granted",
            "open_alerts": [
                [
                    "host": "a\(escape).example", "program": "p\(escape)RED",
                    "since": Int(Self.now.timeIntervalSince1970) - 300,
                    "reason": "r\(escape)ED",
                ]
            ],
        ]
        try FileManager.default.createDirectory(
            at: scratch.paths.data, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: scratch.paths.status)
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.openAlerts.first?.host == "a.example")
        #expect(report.openAlerts.first?.program == "pRED")
        #expect(report.openAlerts.first?.reason == "rED")
        let text = text(report)
        #expect(!text.contains("\u{1B}"))
        #expect(text.contains("pRED"))
    }

    @Test("allow_all gets the status words and a warning")
    func allowAllWarns() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("on_undecided = \"allow_all\"\n")
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.onUndecided == .allowAll)
        let text = text(report)
        #expect(text.contains("allow for 23 hours, even when unsure"))
        #expect(text.contains("warning: on_undecided = allow_all"))
        #expect(try json(report)["policy"] as? [String: Any] != nil)
        #expect(((try json(report)["policy"] as? [String: Any])?["on_undecided"] as? String) == "allow_all")
    }

    @Test("C14.22 and C14.6: no policy file still gives valid JSON naming coral install")
    func noPolicy() async throws {
        let scratch = try Scratch()
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(!report.policyLoads)
        #expect(report.policyProblem?.contains("coral install") == true)
        #expect(report.policyProblem?.contains(scratch.paths.policy.path) == true)
        #expect(report.onUndecided == nil)
        let object = try json(report)
        #expect(((object["policy"] as? [String: Any])?["loads"] as? Bool) == false)
        #expect(text(report).contains("coral install"))
    }

    @Test("counts and last decision come from the ledger; the switch reads from it too")
    func ledgerCounts() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let ledger = try Ledger(scratch.paths.database)
        try ledger.setOn(true)
        func rule(_ host: String) -> LuLuRule {
            LuLuRule(
                uuid: "u-\(host)", key: "com.example.tool", path: "/opt/example/tool", name: "tool",
                signer: .unsigned, host: host, port: "443", action: .allow)
        }
        _ = try ledger.record(
            rule("a.example"), Decision(verdict: .allow, source: .policy, reason: "ok"),
            at: Self.now.addingTimeInterval(-3600))
        _ = try ledger.record(
            rule("b.example"), Decision(verdict: .block, source: .judge, reason: "telemetry"),
            at: Self.now.addingTimeInterval(-60))
        _ = try ledger.record(
            rule("c.example"), Decision(verdict: .leave, source: .policy, reason: "unsure"),
            at: Self.now.addingTimeInterval(-120))
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.switchOn == true)
        #expect(report.allowCount == 1)
        #expect(report.blockCount == 1)
        #expect(report.askCount == 1)
        #expect(report.lastDecision == Self.now.addingTimeInterval(-60))
        #expect(text(report).contains("decisions: allow=1 block=1 ask=1"))
        #expect(text(report).contains("last decision: \(DisplayText.time(Self.now.addingTimeInterval(-60)))"))
    }

    @Test("status writes nothing: a missing ledger stays missing")
    func writesNothing() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        func files() throws -> [String] {
            var found: [String] = []
            if let enumerator = FileManager.default.enumerator(atPath: scratch.folder.url.path) {
                for case let file as String in enumerator { found.append(file) }
            }
            return found.sorted()
        }
        let before = try files()
        _ = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(try files() == before)
        #expect(!FileManager.default.fileExists(atPath: scratch.paths.database.path))
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.ledgerMissing)
        #expect(report.switchOn == false)
    }

    @Test("a dead listener and a damaged report are not fine, but the JSON stays valid")
    func deadListener() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        try freshStatus(scratch: scratch)
        let dead = await gather(
            scratch: scratch, sources: sources(scratch: scratch, alive: { _ in false }))
        #expect(!dead.listenerRunning)
        #expect(text(dead).contains("listener: not running"))
        #expect(((try json(dead)["listener"] as? [String: Any])?["running"] as? Bool) == false)

        try FileManager.default.createDirectory(
            at: scratch.paths.data, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: scratch.paths.status)
        let damaged = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(damaged.listenerProblem != nil)
        #expect(damaged.permissionWord == "unknown")
        _ = try json(damaged)
    }

    @Test("C14.42: without a listener report the permission is unknown, whatever this process could do")
    func permissionOnlyFromReport() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let report = await gather(scratch: scratch, sources: sources(scratch: scratch))
        #expect(report.permission == nil)
        #expect(report.permissionWord == "unknown")
        #expect(text(report).contains("permission: unknown (no listener report)"))
    }

    @Test("passive LuLu, denied notifications, unreadable rules and the background job are noted")
    func notedStates() async throws {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        let report = await gather(
            scratch: scratch,
            sources: sources(
                scratch: scratch, job: .requiresApproval,
                lulu: LuLuState(installed: true, runningPID: 777, verified: true, passive: .on),
                rules: StubRules(result: .failure(StubRulesError())),
                notifications: .denied))
        let text = text(report)
        #expect(text.contains("passive mode is on"))
        #expect(text.contains("background job: waiting for approval"))
        #expect(text.contains("notifications: denied"))
        #expect(text.contains("rules: unreadable: rules file is torn"))
        let object = try json(report)
        #expect(((object["lulu"] as? [String: Any])?["passive"] as? String) == "on")
        #expect(object["background_job"] as? String == "waiting for approval")
    }

    @Test("job words cover every registration state")
    func jobWords() {
        #expect(CoralStatus.jobWord(.enabled) == "registered")
        #expect(CoralStatus.jobWord(.requiresApproval) == "waiting for approval")
        #expect(CoralStatus.jobWord(.notRegistered) == "not registered")
        #expect(CoralStatus.jobWord(.notFound) == "not found (not registered)")
    }
}
