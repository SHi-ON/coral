import CoralCore
import CoralMac
import CoralTestSupport
import Foundation
import Testing

@Suite struct CoralDoctorTests {
    @Test("LuLu is found wherever it is installed")
    func luluFoundByBundleID() throws {
        let folder = try TemporaryFolder()
        let elsewhere = folder.url.appending(path: "Applications/LuLu.app")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let preferences = folder.url.appending(path: "preferences")

        #expect(SystemLuLuChecker(folder: preferences, locate: { elsewhere }).state().installed)
        #expect(!SystemLuLuChecker(folder: preferences, locate: { nil }).state().installed)
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let judgePath = "/opt/example/bin/omp"
    private static let modelHost = "generativelanguage.googleapis.com"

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

    /// Answers signature checks from a stored result; a requirement check gets the second one.
    private final class StubSigning: SigningChecking, @unchecked Sendable {
        var plain: SigningResult
        var required: SigningResult?

        init(_ plain: SigningResult, required: SigningResult? = nil) {
            self.plain = plain
            self.required = required
        }

        func staticInfo(at url: URL, strict: Bool, requirement: String?, enumerateSlices: Bool)
            -> SigningResult
        {
            requirement == nil ? plain : (required ?? plain)
        }

        func guestInfo(pid: Int32, requirement: String?) -> SigningResult { plain }
    }

    private static var goodSignature: SigningResult {
        .signed(
            SigningInfo(
                identifier: CoralBundle.identifier, teamIdentifier: "TEAM12345", flags: 0,
                certificates: ["Developer ID Application: Example (TEAM12345)"]))
    }

    /// A temporary home, data folder and app, plus a policy and a listener report.
    private struct Scratch {
        let folder: TemporaryFolder
        var home: URL { folder.url.appending(path: "home") }
        var paths: CoralPaths {
            CoralPaths(home: home, dataDirectory: folder.url.appending(path: "data"))
        }
        var layout: InstallLayout { InstallLayout(app: folder.url.appending(path: "Coral.app")) }

        init() throws {
            folder = try TemporaryFolder()
            try FileManager.default.createDirectory(
                at: layout.app, withIntermediateDirectories: true)
        }

        func writePolicy(_ text: String) throws {
            let url = paths.policy
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func writeReport(age: Int = 5, permission: ListenStatus.Permission = .granted) throws {
            let status = ListenStatus(
                pid: 4242, ts: Int(CoralDoctorTests.now.timeIntervalSince1970) - age,
                permission: permission)
            try status.save(to: paths.status)
        }

        /// An executable file named `omp` in a new folder, for PATH resolution tests.
        func judgeBinary() throws -> URL {
            let bin = folder.url.appending(path: "bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let file = bin.appending(path: "omp")
            try Data("#!/bin/sh\n".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: file.path)
            return file
        }
    }

    private func sources(
        scratch: Scratch, job: ListenerServiceStatus = .enabled,
        lulu: LuLuState = LuLuState(
            installed: true, runningPID: 777, verified: true, passive: .off),
        rules: StubRules = StubRules(result: .success([])),
        signing: StubSigning = StubSigning(goodSignature),
        notifications: NotificationStatus = .authorized,
        judge: FakeJudge,
        ompName: String? = nil
    ) -> DoctorSources {
        let notifier = FakeNotifier(clock: FakeClock(date: Self.now))
        notifier.state.update { $0.status = notifications }
        return DoctorSources(
            lulu: StubLuLu(value: lulu), rules: rules, jobStatus: { job }, signing: signing,
            notificationStatus: { await notifier.status() },
            makeJudge: { _, _ in judge },
            judgePath: { name in
                if let ompName, name == ompName { return CoralDoctorTests.judgePath }
                return CoralDoctor.resolveProgram(
                    name, pathEnvironment: ProcessInfo.processInfo.environment["PATH"])
            })
    }

    private func run(scratch: Scratch, sources: DoctorSources) async -> DoctorResult {
        await CoralDoctor.run(
            paths: scratch.paths, home: scratch.home.path, layout: scratch.layout,
            now: Self.now, sources: sources)
    }

    private func problems(_ result: DoctorResult, named name: String) -> [DoctorCheck] {
        result.checks.filter { $0.name == name && $0.problem }
    }

    @Test("C14.50: an installed app of another version is a problem with the command to run")
    func versionMismatch() async throws {
        let (scratch, judge) = try await allOkScratch()
        var sources = sources(scratch: scratch, judge: judge)
        sources.installedVersion = { "0.0.1" }

        let found = problems(await run(scratch: scratch, sources: sources), named: "version")

        #expect(
            found.map(\.line) == [
                "problem: the installed app is 0.0.1 and this command is \(CoralVersion.current)"
                    + " - fix: run coral install"
            ])
        sources.installedVersion = { CoralVersion.current }
        #expect(problems(await run(scratch: scratch, sources: sources), named: "version").isEmpty)
    }

    private func allOkScratch() async throws -> (Scratch, FakeJudge) {
        let scratch = try Scratch()
        try scratch.writePolicy("")
        try scratch.writeReport()
        return (scratch, FakeJudge(clock: FakeClock(date: Self.now)))
    }

    @Test("a healthy installation is all ok, and the judge was asked about example.com:443")
    func allOk() async throws {
        let (scratch, judge) = try await allOkScratch()
        let result = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(result.problemCount == 0)
        #expect(result.warnings.isEmpty)
        #expect(result.checks.allSatisfy { !$0.problem })
        let text = CoralDoctor.text(result)
        #expect(!text.contains("problem:"))
        #expect(!text.contains("doctor found"))
        #expect(text.contains("ok: LuLu passive mode is off"))
        let asked = judge.state.value.asked
        #expect(asked.count == 1)
        #expect(asked.first?.first?.program == "coral doctor")
        #expect(asked.first?.first?.host == "example.com")
        #expect(asked.first?.first?.port == 443)
    }

    @Test("F28: passive mode on is a problem with a fix; off is ok")
    func passiveMode() async throws {
        let (scratch, judge) = try await allOkScratch()
        let on = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch,
                lulu: LuLuState(installed: true, runningPID: 777, verified: true, passive: .on),
                judge: judge, ompName: "omp"))
        let problems = problems(on, named: "LuLu passive mode")
        #expect(problems.count == 1)
        #expect(problems.first?.fix?.contains("Modes settings") == true)
        #expect(on.problemCount == 1)
        #expect(CoralDoctor.text(on).contains("doctor found 1 problem(s)"))
    }

    @Test("the passive preference is read from LuLu's file, per current profile")
    func passivePreference() throws {
        let folder = try TemporaryFolder()
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .off)
        func write(_ directory: URL, _ values: [String: Any]) throws {
            let data = try PropertyListSerialization.data(
                fromPropertyList: values, format: .xml, options: 0)
            try data.write(to: directory.appending(path: "preferences.plist"))
        }
        try write(folder.url, ["passiveMode": true])
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .on)
        try write(folder.url, ["passiveMode": false])
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .off)
        try write(folder.url, [:])
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .off)
        try Data("junk".utf8).write(to: folder.url.appending(path: "preferences.plist"))
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .unknown)

        let profile = folder.url.appending(path: "profile")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try write(profile, ["passiveMode": true])
        try write(folder.url, ["passiveMode": false, "currentProfile": profile.path])
        #expect(SystemLuLuChecker.passiveMode(in: folder.url) == .on)
    }

    @Test("LuLu not installed, not running and not verified are problems")
    func luluProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        let missing = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch,
                lulu: LuLuState(installed: false, runningPID: nil, verified: false, passive: .off),
                judge: judge, ompName: "omp"))
        #expect(problems(missing, named: "LuLu installed").count == 1)
        #expect(problems(missing, named: "LuLu running").count == 1)
        #expect(problems(missing, named: "LuLu verified").count == 1)

        let unverified = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch,
                lulu: LuLuState(installed: true, runningPID: 777, verified: false, passive: .off),
                judge: judge, ompName: "omp"))
        #expect(unverified.problemCount == 1)
        #expect(problems(unverified, named: "LuLu verified").count == 1)
    }

    @Test("rules that cannot be read are a problem, and the judge block check cannot pass either")
    func rulesUnreadable() async throws {
        let (scratch, judge) = try await allOkScratch()
        let result = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch, rules: StubRules(result: .failure(StubRulesError())), judge: judge,
                ompName: "omp"))
        #expect(problems(result, named: "LuLu rules").count == 1)
        #expect(problems(result, named: "no LuLu block on the judge").count == 1)
    }

    @Test("a missing policy is a problem naming coral install; an unreadable one names the error")
    func policyProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        let bare = try Scratch()
        try bare.writeReport()
        let missing = await run(
            scratch: bare, sources: sources(scratch: bare, judge: judge, ompName: "omp"))
        let missingProblems = problems(missing, named: "policy")
        #expect(missingProblems.count == 1)
        #expect(missingProblems.first?.message.contains("coral install") == true)

        try scratch.writePolicy("on_undecided = \"block\"\n")
        let refused = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(problems(refused, named: "policy").count == 1)
        #expect(problems(refused, named: "policy").first?.message.contains("allow_all") == true)
        _ = judge
    }

    @Test("old policy keys are mentioned, not problems")
    func oldKeysMentioned() async throws {
        let (scratch, judge) = try await allOkScratch()
        try scratch.writePolicy("mode = \"auto\"\nlisten_act = true\n")
        let result = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(result.problemCount == 0)
        #expect(result.warnings.contains { $0.contains("mode") && $0.contains("listen_act") })
    }

    @Test("the background job must be registered and approved")
    func jobProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        for (job, word) in [
            (ListenerServiceStatus.requiresApproval, "waiting for approval"),
            (.notRegistered, "not registered"), (.notFound, "not registered"),
        ] {
            let result = await run(
                scratch: scratch, sources: sources(scratch: scratch, job: job, judge: judge, ompName: "omp"))
            #expect(problems(result, named: "background job").count == 1)
            #expect(problems(result, named: "background job").first?.message.contains(word) == true)
        }
    }

    @Test("ad hoc, unsigned, incomplete and wrong-identifier signatures are problems")
    func signatureProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        let cases: [SigningResult] = [
            .signed(
                SigningInfo(identifier: CoralBundle.identifier, teamIdentifier: "TEAM12345", flags: 0x2)),
            .unsigned,
            .incomplete,
            .failed(-1),
            .signed(
                SigningInfo(identifier: "com.example.other", teamIdentifier: "TEAM12345", flags: 0)),
            .signed(SigningInfo(identifier: CoralBundle.identifier, teamIdentifier: "", flags: 0)),
        ]
        for signature in cases {
            let result = await run(
                scratch: scratch,
                sources: sources(
                    scratch: scratch, signing: StubSigning(signature), judge: judge, ompName: "omp"))
            #expect(problems(result, named: "app signature").count == 1, "\(signature)")
        }
        let requirementFails = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch,
                signing: StubSigning(Self.goodSignature, required: .failed(-2)), judge: judge,
                ompName: "omp"))
        #expect(problems(requirementFails, named: "app signature").count == 1)
    }

    @Test("permission comes from a fresh listener report only")
    func permissionProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        try scratch.writeReport(age: 121)
        var result = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(problems(result, named: "permission").first?.message.contains("stale") == true)

        try scratch.writeReport(permission: .missing)
        result = await run(scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(problems(result, named: "permission").first?.fix?.contains("coral permission") == true)

        let bare = try Scratch()
        result = await run(scratch: bare, sources: sources(scratch: bare, judge: judge, ompName: "omp"))
        #expect(problems(result, named: "permission").count == 1)
    }

    @Test("notifications must be authorized")
    func notificationProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        for status in [NotificationStatus.denied, .notDetermined, .unavailable] {
            let result = await run(
                scratch: scratch,
                sources: sources(scratch: scratch, notifications: status, judge: judge, ompName: "omp"))
            #expect(problems(result, named: "notifications").count == 1, "\(status)")
        }
    }

    @Test("a judge that fails or is dropped fails the live call check")
    func judgeCallProblems() async throws {
        let (scratch, judge) = try await allOkScratch()
        judge.state.update { $0.outcomes["example.com"] = .failed("judge exited (15) without answering") }
        var result = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(problems(result, named: "judge call").first?.message.contains("judge exited") == true)

        judge.state.update { $0.outcomes["example.com"] = .dropped("judge gateway stopped") }
        result = await run(scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(problems(result, named: "judge call").count == 1)
    }

    @Test("a missing judge binary is a problem for finding it and for the call")
    func judgeBinaryMissing() async throws {
        let (scratch, judge) = try await allOkScratch()
        try scratch.writePolicy("[judge]\nomp = \"/no/such/omp\"\n")
        let result = await run(scratch: scratch, sources: sources(scratch: scratch, judge: judge))
        #expect(problems(result, named: "judge program").count == 1)
        #expect(problems(result, named: "judge call").first?.message.contains("not tried") == true)
    }

    @Test("a bare judge name is found on PATH")
    func judgeBinaryOnPath() async throws {
        let (scratch, _) = try await allOkScratch()
        let binary = try scratch.judgeBinary()
        let found = CoralDoctor.resolveProgram(
            "omp", pathEnvironment: binary.deletingLastPathComponent().path)
        #expect(found == binary.path)
        #expect(CoralDoctor.resolveProgram("omp", pathEnvironment: "/no/such/dir") == nil)
        #expect(CoralDoctor.resolveProgram("/no/such/omp", pathEnvironment: nil) == nil)
        #expect(CoralDoctor.resolveProgram(binary.path, pathEnvironment: nil) == binary.path)
    }

    @Test("the model host comes from @judge, a URL, or a dotted name; anything else is skipped")
    func modelHosts() {
        #expect(CoralDoctor.modelHost(of: "@judge")?.host == "generativelanguage.googleapis.com")
        #expect(CoralDoctor.modelHost(of: "@judge")?.port == 443)
        #expect(CoralDoctor.modelHost(of: "https://api.example.com:8443/v1")?.host == "api.example.com")
        #expect(CoralDoctor.modelHost(of: "https://api.example.com:8443/v1")?.port == 8443)
        #expect(CoralDoctor.modelHost(of: "https://api.example.com/v1")?.port == 443)
        #expect(CoralDoctor.modelHost(of: "models.example.com")?.host == "models.example.com")
        #expect(CoralDoctor.modelHost(of: "some-model") == nil)
    }

    private func rule(
        path: String = Self.judgePath, key: String = Self.judgePath, name: String = "omp",
        host: String = "*", port: String = "*", action: RuleAction = .block, disabled: Bool = false,
        temporary: Bool = false, expiration: Int? = nil, pid: Int? = nil
    ) -> LuLuRule {
        LuLuRule(
            uuid: UUID().uuidString, key: key, path: path, name: name, signer: .unsigned, host: host,
            port: port, action: action, disabled: disabled, expiration: expiration, pid: pid,
            temporary: temporary)
    }

    @Test("C14.18: which LuLu block rules stop the judge program from its model host")
    func judgeBlockRules() {
        func blocked(_ candidate: LuLuRule) -> Bool {
            CoralDoctor.blockingRule(
                rules: [candidate], judgePath: Self.judgePath, judgeKey: Self.judgePath,
                modelHost: Self.modelHost, modelPort: 443) != nil
        }
        #expect(blocked(rule()))  // exact path, host *
        #expect(blocked(rule(path: "/opt/example/bin")))  // its folder
        #expect(blocked(rule(path: "/opt/example/bin/*")))  // folder/*
        #expect(blocked(rule(path: "/elsewhere/bin/omp")))  // same key
        #expect(blocked(rule(host: "*.googleapis.com")))
        #expect(blocked(rule(host: "generativelanguage.googleapis.com")))
        #expect(blocked(rule(host: "^generativelanguage\\.googleapis\\.com$")))
        #expect(blocked(rule(path: "/unrelated/omp", key: "other", name: "omp")))  // file name
        #expect(
            CoralDoctor.blockingRule(
                rules: [rule(path: "/opt/example/Omp.app")],
                judgePath: "/opt/example/Omp.app/Contents/MacOS/omp",
                judgeKey: "/opt/example/Omp.app/Contents/MacOS/omp", modelHost: Self.modelHost, modelPort: 443
            )
                != nil)  // bundle

        #expect(!blocked(rule(host: "example.com")))  // other host
        #expect(!blocked(rule(action: .allow)))  // allow rule
        #expect(!blocked(rule(path: "/opt/example/bin2", key: "other", name: "other")))  // sibling folder
        // Other identity: another path, key and name.
        #expect(!blocked(rule(path: "/opt/other/omp", key: "com.example.other", name: "other")))
        #expect(!blocked(rule(disabled: true)))
        #expect(!blocked(rule(temporary: true, expiration: 1_900_000_000)))
        #expect(!blocked(rule(pid: 4242)))
        #expect(!blocked(rule(port: "80")))
        #expect(blocked(rule(port: "443")))
    }

    @Test("a blocking rule for the judge is a doctor problem naming it")
    func judgeBlockProblem() async throws {
        let (scratch, judge) = try await allOkScratch()
        let blocking = rule(host: "*")
        let result = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch, rules: StubRules(result: .success([blocking])), judge: judge,
                ompName: "omp"))
        let problems = problems(result, named: "no LuLu block on the judge")
        #expect(problems.count == 1)
        #expect(problems.first?.message.contains(Self.modelHost) == true)
        #expect(problems.first?.fix?.contains("Rules window") == true)
        #expect(CoralDoctor.text(result).contains("doctor found 1 problem(s)"))
    }

    @Test("a model naming no host skips the judge block check with ok")
    func judgeBlockSkipped() async throws {
        let (scratch, judge) = try await allOkScratch()
        try scratch.writePolicy("[judge]\nmodel = \"some-model\"\n")
        let result = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch, rules: StubRules(result: .success([rule(host: "*")])), judge: judge,
                ompName: "omp"))
        #expect(problems(result, named: "no LuLu block on the judge").isEmpty)
        #expect(
            result.checks.first { $0.name == "no LuLu block on the judge" }?.message.contains("skipped")
                == true)
    }

    @Test("policy entries that need care are warnings, not problems")
    func entryWarnings() async throws {
        let (scratch, judge) = try await allOkScratch()
        try scratch.writePolicy(
            """
            [[allow]]
            reason = "tool everywhere"
            programs = ["/opt/example/tool"]
            any_host = true

            [[allow]]
            reason = "tool at home"
            programs = ["/opt/example/tool"]
            """)
        let result = await run(
            scratch: scratch, sources: sources(scratch: scratch, judge: judge, ompName: "omp"))
        #expect(result.problemCount == 0)
        #expect(result.warnings.contains { $0.contains("any_host") })
        #expect(result.warnings.contains { $0.contains("without a signer") })
        #expect(CoralDoctor.text(result).contains("warning:"))
    }

    @Test("problem lines carry their fix and the summary counts them")
    func textFormat() async throws {
        let (scratch, judge) = try await allOkScratch()
        let result = await run(
            scratch: scratch,
            sources: sources(
                scratch: scratch,
                lulu: LuLuState(installed: true, runningPID: nil, verified: false, passive: .on),
                judge: judge, ompName: "omp"))
        let text = CoralDoctor.text(result)
        #expect(text.contains("problem: LuLu passive mode is on (no alerts are shown) - fix:"))
        #expect(text.contains("doctor found \(result.problemCount) problem(s)"))
        #expect(result.problemCount == 3)
    }
}
