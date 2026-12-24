import CoralCore
import Foundation
import Testing

@Suite struct DecideTests {
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let good = Scores(telemetry: 0.05, forbidden: 0.05, expected: 0.91, known: 0.95)
    static let high = Scores(telemetry: 0.97, forbidden: 0.90, expected: 0.90, known: 0.90)
    static let unsure = Scores(telemetry: 0.01, forbidden: 0.01, expected: 0.10, known: 0.99)

    static func policy(
        onUndecided: String = "leave", statement: String = "Allow what a program needs.",
        cutoffs: String = """
        block_telemetry = 0.80
        block_forbidden = 0.70
        allow_telemetry_max = 0.10
        allow_forbidden_max = 0.25
        allow_expected_min = 0.75
        allow_known_min = 0.90
        """,
        extra: String = "", entries: String = ""
    ) throws -> Policy {
        let text = """
            statement = "\(statement)"
            on_undecided = "\(onUndecided)"
            \(extra)
            [judge]
            omp = "/opt/tools/bin/omp"
            model = "@judge"
            [cutoffs]
            \(cutoffs)
            \(entries)
            """
        return try Policy(data: Data(text.utf8), home: "/Users/ada")
    }

    static func unsigned(name: String = "tool", path: String = "/opt/unknown/tool") -> Program {
        Program(key: path, path: path, name: name, signer: .unsigned)
    }

    static func apple(name: String = "tool", path: String = "/opt/unknown/tool") -> Program {
        Program(key: "com.apple.tool", path: path, name: name, signer: .apple)
    }

    static func developer(
        name: String = "tool", path: String = "/opt/unknown/tool",
        authority: String = "Developer ID Application: Example (TEAM123456)"
    ) -> Program {
        Program(
            key: "com.example.tool:\(authority)", path: path, name: name,
            signer: .developer(authority))
    }

    static func input(
        program: Program, host: String = "www.site.example", port: UInt16 = 443,
        names: NameResult? = nil, judged: [JudgeOutcome]? = nil
    ) -> DecisionInput {
        let endpoint = Endpoint(
            shown: host, address: IPAddress(host)?.description, port: port, transport: "TCP")
        let snapshot = AlertSnapshot(
            id: AlertID(
                window: WindowToken(
                    lulu: ProcessIdentity(pid: 7, startSeconds: 1, startMicroseconds: 2), number: 3),
                fingerprint: "fp"),
            pid: 42, name: program.name, path: program.path, args: "", timeStamp: "t",
            endpoint: endpoint, scope: .remoteEndpoint, duration: .always)
        return DecisionInput(snapshot: snapshot, program: program, names: names, judged: judged)
    }

    static func context(
        _ policy: Policy, ownerChoices: [OwnerChoice] = [], saved: Decide.SavedScores? = nil,
        nameQuery: NameQuery? = nil, judgeProgram: Decide.JudgeProgram? = nil
    ) -> Decide.Context {
        Decide.Context(
            policy: policy, ownerChoices: ownerChoices, saved: saved, nameQuery: nameQuery,
            judgeProgram: judgeProgram, home: "/Users/ada", now: now)
    }

    /// The first answer, answering a judge request with `outcome` when there is one.
    static func run(
        _ input: DecisionInput, in context: Decide.Context, judgeAnswers: [JudgeOutcome]? = nil
    ) throws -> (answer: DecisionAnswer, queries: [JudgeQuery]) {
        let first = Decide.decide(input, in: context)
        guard case .needsJudge(let queries) = first else { return (first, []) }
        var second = input
        second.judged = judgeAnswers
        return (Decide.decide(second, in: context), queries)
    }

    static func decided(
        _ input: DecisionInput, in context: Decide.Context, judgeAnswers: [JudgeOutcome]? = nil
    ) throws -> Decision {
        let (answer, queries) = try run(input, in: context, judgeAnswers: judgeAnswers)
        if case .decided(let decision) = answer { return decision }
        Issue.record("not decided: \(answer) after \(queries.count) judge queries")
        return Decision(verdict: .leave, source: .fallback, reason: "test failure")
    }

    static func scored(
        _ scores: Scores, program: Program, host: String = "www.site.example", policy: Policy
    ) throws -> Decision {
        try decided(
            input(program: program, host: host), in: context(policy), judgeAnswers: [.scores(scores)])
    }

    // MARK: - C7: decision from scores

    @Test(
        "C7.1 C7.2 C7.7 blocking scores block, telemetry first",
        arguments: [
            (
                Scores(telemetry: 0.80, forbidden: 0, expected: 1, known: 1),
                "looks like telemetry or tracking (0.80)"
            ),
            (
                Scores(telemetry: 0, forbidden: 0.70, expected: 1, known: 1),
                "the owner's policy forbids this (0.70)"
            ),
            (
                Scores(telemetry: 0.854, forbidden: 0, expected: 1, known: 1),
                "looks like telemetry or tracking (0.85)"
            ),
            (
                Scores(telemetry: 0.90, forbidden: 0.90, expected: 1, known: 1),
                "looks like telemetry or tracking (0.90)"
            ),
        ])
    func blocking(scores: Scores, reason: String) throws {
        let decision = try Self.scored(scores, program: Self.apple(), policy: try Self.policy())
        #expect(decision.verdict == .block)
        #expect(decision.source == .judge)
        #expect(decision.reason == reason)
        #expect(decision.duration == .hours(23))
        #expect(decision.scores == scores)
        #expect(decision.basis != nil)
    }

    @Test(
        "C7.3 C7.5 C7.6 unsure scores under leave join every failed condition",
        arguments: [
            (
                Scores(telemetry: 0.79, forbidden: 0.69, expected: 1, known: 1),
                "may be telemetry or tracking (0.79); the owner's policy may forbid this (0.69)"
            ),
            (
                Scores(telemetry: 0, forbidden: 0, expected: 0.32, known: 1),
                "not clearly needed by this program (0.32)"
            ),
            (
                Scores(telemetry: 0, forbidden: 0.26, expected: 1, known: 1),
                "the owner's policy may forbid this (0.26)"
            ),
            (
                Scores(telemetry: 0, forbidden: 0, expected: 1, known: 0.50),
                "host is not run by a widely known organization (0.50)"
            ),
        ])
    func unsure(scores: Scores, reason: String) throws {
        let decision = try Self.scored(scores, program: Self.apple(), policy: try Self.policy())
        #expect(decision.verdict == .leave)
        #expect(decision.source == .judge)
        #expect(decision.reason == reason)
        #expect(decision.scores == scores)
    }

    @Test("C7.4 scores at every allow boundary allow")
    func atBoundaries() throws {
        let scores = Scores(telemetry: 0.10, forbidden: 0.25, expected: 0.75, known: 0.90)
        for program in [Self.apple(), Self.developer()] {
            let decision = try Self.scored(scores, program: program, policy: try Self.policy())
            #expect(decision.verdict == .allow)
            #expect(decision.reason == "meets the allow rules")
            #expect(decision.duration == .hours(23))
        }
    }

    @Test("C7.16 today's cutoffs move the lines")
    func todaysCutoffs() throws {
        let policy = try Self.policy(
            cutoffs: """
                block_telemetry = 0.60
                block_forbidden = 0.70
                allow_telemetry_max = 0.10
                allow_forbidden_max = 0.25
                allow_expected_min = 0.50
                allow_known_min = 0.90
                """)
        let blocked = try Self.scored(
            Scores(telemetry: 0.60, forbidden: 0, expected: 1, known: 1),
            program: Self.apple(), policy: policy)
        #expect(blocked.verdict == .block)
        let allowed = try Self.scored(
            Scores(telemetry: 0, forbidden: 0, expected: 0.50, known: 1),
            program: Self.apple(), policy: policy)
        #expect(allowed.verdict == .allow)
    }

    @Test(
        "C7.8 C7.9 C7.10 protective questions come alone, before score reasons",
        arguments: [
            (
                Self.unsigned(),
                "the program is not signed by Apple or a known developer; who it is is not clear"
            ),
            (
                Program(key: "/opt/unknown/tool", path: "/opt/unknown/tool", name: "tool", signer: .adHoc),
                "the program is not signed by Apple or a known developer; who it is is not clear"
            ),
            (
                Self.developer(authority: "  "),
                "the developer signature names no authority"
            ),
        ])
    func protectiveProgram(program: Program, reason: String) throws {
        // Scores that also fail allow conditions: only the protective text may appear.
        let scores = Scores(telemetry: 0.11, forbidden: 0.05, expected: 0.74, known: 0.89)
        let decision = try Self.scored(scores, program: program, policy: try Self.policy())
        #expect(decision.verdict == .leave)
        #expect(decision.reason == reason)
    }

    @Test(
        "C7.11 C7.13 shared hosting and bare addresses are protective",
        arguments: [
            "bucket.s3.amazonaws.com", "cloudfront.net", "x.azurewebsites.net",
            "storage.googleapis.com", "app.workers.dev", "site.pages.dev", "app.vercel.app",
            "x.trycloudflare.com", "x.ngrok-free.app", "user.github.io", "x.webhook.site",
            "thing.on.aws", "b.r2.cloudflarestorage.com", "proj.firebaseio.com",
            "hooks.slack.com", "api.discord.com", "api.telegram.org",
        ])
    func sharedHosts(host: String) throws {
        let decision = try Self.scored(
            Self.good, program: Self.developer(), host: host, policy: try Self.policy())
        #expect(decision.verdict == .leave)
        #expect(decision.reason == "anyone can rent a name like this host; who controls it is not clear")
    }

    @Test("C7.11 a bare address is protective, IPv4 and IPv6")
    func bareAddressProtective() throws {
        for host in ["203.0.113.10", "2001:db8::1"] {
            let decision = try Self.scored(
                Self.good, program: Self.developer(), host: host, policy: try Self.policy())
            #expect(decision.verdict == .leave)
            #expect(decision.reason == "the host is a bare IP address; who controls it is not clear")
        }
    }

    @Test("C7.12 lookalike names are not shared hosting")
    func sharedLookalikesAllow() throws {
        for host in ["www.apple.com", "notamazonaws.com"] {
            let decision = try Self.scored(
                Self.good, program: Self.apple(), host: host, policy: try Self.policy())
            #expect(decision.verdict == .allow)
        }
    }

    @Test("C7.13 an extra shared host from the policy is protective")
    func extraSharedHost() throws {
        let policy = try Self.policy(extra: "shared_hosts = [\"internal.example\"]")
        let decision = try Self.scored(
            Self.good, program: Self.developer(), host: "app.internal.example", policy: policy)
        #expect(decision.verdict == .leave)
        #expect(decision.reason.hasPrefix("anyone can rent a name like this host"))
    }

    @Test(
        "C7.14 a fixed allow for a shared host allows at once, though the protective question would refuse a judge allow"
    )
    func fixedAllowForSharedHost() throws {
        let policy = try Self.policy(
            extra: "shared_hosts = [\"internal.example\"]",
            entries: """
                [[allow]]
                reason = "fixed shared allow"
                hosts = ["internal.example", "s3.amazonaws.com"]
                """)
        for host in ["app.internal.example", "bucket.s3.amazonaws.com"] {
            let answer = Decide.decide(
                Self.input(program: Self.developer(), host: host), in: Self.context(policy))
            guard case .decided(let fixed) = answer else {
                Issue.record("fixed allow for shared host \(host) was not decided at once: \(answer)")
                continue
            }
            #expect(fixed.verdict == .allow)
            #expect(fixed.source == .policy)
            #expect(fixed.reason == "fixed shared allow")
            #expect(fixed.duration == .always)
            #expect(fixed.scores == nil)
            #expect(fixed.basis == nil)
        }
    }

    @Test("The shipped example policy loads and decides its one allow and one block")
    func shippedExamplePolicy() throws {
        let example =
            URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "policy/example.toml")
        let policy = try Policy(data: Data(contentsOf: example), home: "/Users/ada")
        #expect(policy.allow.count == 1 && policy.block.count == 1)

        let exampleProgram = Self.developer(
            path: "/Applications/ExampleApp.app",
            authority: "Developer ID Application: ExampleApp (EXMPL12345)")
        let allowed = Decide.decide(
            Self.input(program: exampleProgram, host: "files.example.com", port: 443),
            in: Self.context(policy))
        guard case .decided(let allow) = allowed else {
            Issue.record("the example allow was not decided at once: \(allowed)")
            return
        }
        #expect(allow.verdict == .allow && allow.source == .policy)
        #expect(allow.reason == "ExampleApp may reach its files host")

        for host in ["metrics.example.com", "telemetry.example.com"] {
            let blocked = Decide.decide(
                Self.input(program: Self.unsigned(), host: host), in: Self.context(policy))
            guard case .decided(let block) = blocked else {
                Issue.record("the example block for \(host) was not decided at once: \(blocked)")
                continue
            }
            #expect(block.verdict == .block && block.source == .policy)
            #expect(block.reason == "telemetry")
        }

        // require_signer = true: the same path signed by someone else, and
        // the right signer on another port, are not the example allow.
        let impostor = Self.developer(
            path: "/Applications/ExampleApp.app",
            authority: "Developer ID Application: ExampleApp (OTH3R12345)")
        for (program, port) in [(impostor, UInt16(443)), (exampleProgram, UInt16(8443))] {
            let answer = Decide.decide(
                Self.input(program: program, host: "files.example.com", port: port),
                in: Self.context(policy))
            if case .decided(let decision) = answer, decision.verdict == .allow {
                Issue.record("a near miss of the example allow was allowed: \(answer)")
            }
        }
    }

    @Test("C7.17 blocking scores block under every protective question and setting")
    func highAlwaysBlocks() throws {
        let cases: [(Program, String)] = [
            (Self.unsigned(), "www.site.example"),
            (
                Program(key: "/opt/unknown/tool", path: "/opt/unknown/tool", name: "tool", signer: .adHoc),
                "www.site.example"
            ),
            (Self.developer(authority: ""), "www.site.example"),
            (Self.developer(), "bucket.s3.amazonaws.com"),
            (Self.developer(), "203.0.113.10"),
        ]
        for setting in ["leave", "allow_all"] {
            let policy = try Self.policy(onUndecided: setting)
            for (program, host) in cases {
                let decision = try Self.scored(Self.high, program: program, host: host, policy: policy)
                #expect(decision.verdict == .block)
                #expect(decision.source == .judge)
            }
        }
    }

    @Test("C7.19 the basis follows statement, model, cutoffs and on_undecided only")
    func basisChanges() throws {
        let base = try Self.policy()
        let about = base.about(for: Self.developer(path: "/Applications/Acme.app/Contents/MacOS/Acme"))
        let basis = Decide.basis(policy: base, about: about)
        #expect(Decide.basis(policy: try Self.policy(), about: about) == basis)
        #expect(Decide.basis(policy: try Self.policy(statement: "Other."), about: about) != basis)
        #expect(Decide.basis(policy: try Self.policy(onUndecided: "allow_all"), about: about) != basis)
        #expect(
            Decide.basis(
                policy: try Self.policy(
                    cutoffs: "block_telemetry = 0.90\nallow_known_min = 0.90", extra: ""),
                about: about) != basis)
        #expect(Decide.basis(policy: base, about: "different about") != basis)
        // A fixed decision carries no scores and no basis.
        let fixed = try Self.policy(
            entries: """
                [[block]]
                reason = "no"
                hosts = ["www.site.example"]
                """)
        let decision = try Self.decided(Self.input(program: Self.apple()), in: Self.context(fixed))
        #expect(decision.verdict == .block)
        #expect(decision.scores == nil)
        #expect(decision.basis == nil)
    }

    // MARK: - C8: on_undecided, ports, the judge's own program

    @Test("C8.1 under leave an unsure answer leaves, scores kept")
    func leaveKeepsScores() throws {
        let decision = try Self.scored(Self.unsure, program: Self.apple(), policy: try Self.policy())
        #expect(decision.verdict == .leave)
        #expect(decision.scores == Self.unsure)
        #expect(decision.basis != nil)
    }

    @Test("C8.17 under leave a judge failure retries, never decides")
    func leaveFailureRetries() throws {
        let (answer, queries) = try Self.run(
            Self.input(program: Self.apple()), in: Self.context(try Self.policy()),
            judgeAnswers: [.failed("gateway down")])
        #expect(queries.count == 1)
        #expect(answer == .retry(.judgeFailed("gateway down")))
    }

    @Test("C8.8 under allow_all a judge failure allows for 1 hour")
    func allowAllFailure() throws {
        let decision = try Self.decided(
            Self.input(program: Self.apple()),
            in: Self.context(try Self.policy(onUndecided: "allow_all")),
            judgeAnswers: [.failed("gateway down")])
        #expect(decision.verdict == .allow)
        #expect(decision.source == .fallback)
        #expect(decision.duration == .hours(1))
        #expect(
            decision.reason
                == "the judge failed: gateway down; on_undecided = \"allow_all\" presses Allow for 1 hour")
    }

    @Test("a technical drop is never a judge failure, under either setting")
    func droppedResends() throws {
        for setting in ["leave", "allow_all"] {
            let (answer, _) = try Self.run(
                Self.input(program: Self.apple()),
                in: Self.context(try Self.policy(onUndecided: setting)),
                judgeAnswers: [.dropped("gateway replaced")])
            #expect(answer == .retry(.dropped("gateway replaced")))
        }
    }

    @Test("scores outside 0...1 from the judge are a failure, never an answer")
    func invalidScoresFail() throws {
        let bad = Scores(telemetry: 1.5, forbidden: 0, expected: 1, known: 1)
        let (answer, _) = try Self.run(
            Self.input(program: Self.apple()), in: Self.context(try Self.policy()),
            judgeAnswers: [.scores(bad)])
        #expect(answer == .retry(.judgeFailed("invalid scores")))
        let decision = try Self.decided(
            Self.input(program: Self.apple()),
            in: Self.context(try Self.policy(onUndecided: "allow_all")),
            judgeAnswers: [.scores(Scores(telemetry: .nan, forbidden: 0, expected: 1, known: 1))])
        #expect(decision.verdict == .allow)
        #expect(decision.duration == .hours(1))
    }

    @Test("C8.4 C8.12 the judge's own program is never judged")
    func ownProgram() throws {
        let judge = Decide.JudgeProgram(path: "/opt/tools/bin/omp")
        let program = Self.unsigned(name: "omp", path: "/opt/tools/bin/omp")
        let leave = try Self.decided(
            Self.input(program: program), in: Self.context(try Self.policy(), judgeProgram: judge))
        #expect(leave.verdict == .leave)
        #expect(leave.source == .fallback)
        #expect(
            leave.reason
                == "this is the judge's own program; no fixed policy covers it, so it is left for you without asking the judge (asking would need this connection)"
        )
        let allow = try Self.decided(
            Self.input(program: program),
            in: Self.context(try Self.policy(onUndecided: "allow_all"), judgeProgram: judge))
        #expect(allow.verdict == .allow)
        #expect(allow.source == .fallback)
        #expect(allow.duration == .hours(23))
        #expect(
            allow.reason
                == "this is the judge's own program; it cannot be judged (asking would need this connection) and no fixed policy covers it; on_undecided = \"allow_all\" presses Allow for 23 hours"
        )
    }

    @Test("C8.13 a program in the judge's bundle, or with its key, is its own program")
    func ownBundleAndKey() throws {
        let bundled = Decide.JudgeProgram(path: "/opt/tools/Omp.app/Contents/MacOS/omp")
        let helper = Self.unsigned(path: "/opt/tools/Omp.app/Contents/Helpers/x")
        let first = Decide.decide(
            Self.input(program: helper), in: Self.context(try Self.policy(), judgeProgram: bundled))
        guard case .decided(let decision) = first else {
            Issue.record("bundle helper was judged: \(first)")
            return
        }
        #expect(decision.source == .fallback)

        let keyed = Decide.JudgeProgram(path: "/elsewhere/omp", key: "com.example.omp")
        let sameKey = Program(
            key: "com.example.omp", path: "/somewhere/copy", name: "copy", signer: .unsigned)
        let second = Decide.decide(
            Self.input(program: sameKey), in: Self.context(try Self.policy(), judgeProgram: keyed))
        guard case .decided = second else {
            Issue.record("same-key program was judged: \(second)")
            return
        }
    }

    @Test("C8.22 a path that merely contains the judge's path is judged")
    func containingPathJudged() throws {
        let judge = Decide.JudgeProgram(path: "/opt/tools/bin/omp")
        for path in ["/opt", "/", "/opt/tools/bin", "/opt/tools/bin/omp2"] {
            let answer = Decide.decide(
                Self.input(program: Self.unsigned(path: path)),
                in: Self.context(try Self.policy(), judgeProgram: judge))
            guard case .needsJudge = answer else {
                Issue.record("\(path) was taken for the judge: \(answer)")
                return
            }
        }
    }

    @Test("C8.14 a fixed allow for the judge's own program still applies")
    func ownProgramFixedAllow() throws {
        let policy = try Self.policy(
            entries: """
                [[allow]]
                reason = "the judge may call home"
                programs = ["/opt/tools/bin/omp"]
                hosts = ["code.example"]
                """)
        let program = Self.unsigned(name: "omp", path: "/opt/tools/bin/omp")
        let decision = try Self.decided(
            Self.input(program: program, host: "code.example"),
            in: Self.context(policy, judgeProgram: Decide.JudgeProgram(path: "/opt/tools/bin/omp")))
        #expect(decision.verdict == .allow)
        #expect(decision.source == .policy)
    }

    @Test("C8.4 an unjudged port under leave is left without asking")
    func unjudgedPortLeave() throws {
        let answer = Decide.decide(
            Self.input(program: Self.apple(), port: 8443), in: Self.context(try Self.policy()))
        #expect(
            answer
                == .decided(Decision(verdict: .leave, source: .fallback, reason: "port 8443 is not judged")))
    }

    @Test("C8.10 C8.11 unjudged ports under allow_all: names are judged, bare addresses allowed")
    func unjudgedPortAllowAll() throws {
        let policy = try Self.policy(onUndecided: "allow_all")
        let nameDecision = try Self.decided(
            Self.input(program: Self.apple(), port: 8443), in: Self.context(policy),
            judgeAnswers: [.scores(Self.high)])
        #expect(nameDecision.verdict == .block)

        let (answer, queries) = try Self.run(
            Self.input(program: Self.apple(), host: "198.51.100.7", port: 8443),
            in: Self.context(policy))
        #expect(queries.isEmpty)
        guard case .decided(let decision) = answer else {
            Issue.record("bare address on 8443 was not decided: \(answer)")
            return
        }
        #expect(decision.verdict == .allow)
        #expect(decision.source == .fallback)
        #expect(decision.duration == .hours(23))
        #expect(
            decision.reason
                == "port 8443 is not judged and the address is a bare IP with no name to judge; on_undecided = \"allow_all\" presses Allow for 23 hours"
        )
    }

    @Test("C8.7 allow_all over protective questions: unsure allows, blocking still blocks")
    func allowAllProtective() throws {
        let policy = try Self.policy(onUndecided: "allow_all")
        let unsignedGood = try Self.scored(Self.good, program: Self.unsigned(), policy: policy)
        #expect(unsignedGood.verdict == .allow)
        #expect(unsignedGood.source == .judge)
        #expect(unsignedGood.duration == .hours(23))
        #expect(
            unsignedGood.reason
                == "judge unsure (the program is not signed by Apple or a known developer; who it is is not clear); on_undecided = \"allow_all\" presses Allow for 23 hours"
        )
        let bareHigh = try Self.scored(
            Self.high, program: Self.developer(), host: "198.51.100.7", policy: policy)
        #expect(bareHigh.verdict == .block)
        let bareGood = try Self.scored(
            Self.good, program: Self.developer(), host: "198.51.100.7", policy: policy)
        #expect(bareGood.verdict == .allow)
        #expect(bareGood.duration == .hours(23))
    }

    @Test("C8.9 under allow_all a fixed block still blocks without asking")
    func allowAllFixedBlock() throws {
        let policy = try Self.policy(
            onUndecided: "allow_all",
            entries: """
                [[block]]
                reason = "telemetry"
                hosts = ["metrics.example"]
                """)
        let (answer, queries) = try Self.run(
            Self.input(program: Self.apple(), host: "metrics.example"), in: Self.context(policy))
        #expect(queries.isEmpty)
        guard case .decided(let decision) = answer else {
            Issue.record("fixed block was judged: \(answer)")
            return
        }
        #expect(decision.verdict == .block)
        #expect(decision.source == .policy)
    }

    // MARK: - C8.16 saved scores

    @Test("C8.16 saved scores are evaluated again with today's limits instead of asking")
    func savedScoresReused() throws {
        for setting in ["leave", "allow_all"] {
            let policy = try Self.policy(onUndecided: setting)
            let basis = Decide.basis(policy: policy, about: "")
            let saved = Decide.SavedScores(scores: Self.high, basis: basis, decided: Self.now, applied: true)
            let decision = try Self.decided(
                Self.input(program: Self.unsigned()), in: Self.context(policy, saved: saved))
            #expect(decision.verdict == .block)
            #expect(decision.source == .judge)
            #expect(decision.scores == Self.high)
        }
        let adhoc = Program(key: "/opt/unknown/tool", path: "/opt/unknown/tool", name: "tool", signer: .adHoc)
        let leavePolicy = try Self.policy()
        let savedGood = Decide.SavedScores(
            scores: Self.good, basis: Decide.basis(policy: leavePolicy, about: ""),
            decided: Self.now, applied: true)
        let left = try Self.decided(
            Self.input(program: adhoc), in: Self.context(leavePolicy, saved: savedGood))
        #expect(left.verdict == .leave)
        #expect(left.scores == Self.good)
        let allowPolicy = try Self.policy(onUndecided: "allow_all")
        let savedGoodAll = Decide.SavedScores(
            scores: Self.good, basis: Decide.basis(policy: allowPolicy, about: ""),
            decided: Self.now, applied: true)
        let allowed = try Self.decided(
            Self.input(program: adhoc), in: Self.context(allowPolicy, saved: savedGoodAll))
        #expect(allowed.verdict == .allow)
        #expect(allowed.duration == .hours(23))
    }

    @Test("C8.16 saved scores that are stale, foreign or unapplied are not reused")
    func savedScoresIgnored() throws {
        let policy = try Self.policy()
        let basis = Decide.basis(policy: policy, about: "")
        let cases: [Decide.SavedScores] = [
            Decide.SavedScores(
                scores: Self.high, basis: basis, decided: Self.now.addingTimeInterval(-23 * 3600),
                applied: true),
            Decide.SavedScores(scores: Self.high, basis: "other", decided: Self.now, applied: true),
            Decide.SavedScores(scores: Self.high, basis: basis, decided: Self.now, applied: false),
            Decide.SavedScores(
                scores: Self.high, basis: basis, decided: Self.now.addingTimeInterval(400 * 86_400),
                applied: true),
            Decide.SavedScores(
                scores: Scores(telemetry: 2, forbidden: 0, expected: 0, known: 0), basis: basis,
                decided: Self.now, applied: true),
        ]
        for saved in cases {
            let answer = Decide.decide(
                Self.input(program: Self.apple()), in: Self.context(policy, saved: saved))
            guard case .needsJudge = answer else {
                Issue.record("unusable saved scores were reused: \(answer)")
                return
            }
        }
        // Just inside the limit counts.
        let fresh = Decide.SavedScores(
            scores: Self.high, basis: basis, decided: Self.now.addingTimeInterval(-23 * 3600 + 1),
            applied: true)
        let decision = try Self.decided(
            Self.input(program: Self.apple()), in: Self.context(policy, saved: fresh))
        #expect(decision.verdict == .block)
    }

    // MARK: - C8.18-C8.21 several names

    static func severalInput(_ candidates: [NameCandidate], program: Program) -> DecisionInput {
        input(program: program, host: "198.51.100.44", names: .several(candidates))
    }

    static func candidates(_ names: [String]) -> [NameCandidate] {
        names.map { NameCandidate(name: $0, sources: [.policy]) }
    }

    @Test("C8.18 several names, every one blocked by the policy: block, permanent, no judge")
    func severalAllBlocked() throws {
        let policy = try Self.policy(
            entries: """
                [[block]]
                reason = "telemetry"
                hosts = ["blocked.example"]
                """)
        for setting in ["leave", "allow_all"] {
            let named = try Self.policy(
                onUndecided: setting,
                entries: """
                    [[block]]
                    reason = "telemetry"
                    hosts = ["blocked.example"]
                    """)
            _ = policy
            let (answer, queries) = try Self.run(
                Self.severalInput(
                    Self.candidates(["a.blocked.example", "b.blocked.example"]), program: Self.apple()),
                in: Self.context(named))
            #expect(queries.isEmpty)
            guard case .decided(let decision) = answer else {
                Issue.record("all blocked was not decided: \(answer)")
                return
            }
            #expect(decision.verdict == .block)
            #expect(decision.source == .policy)
            #expect(decision.duration == .always)
            #expect(decision.reason == "telemetry")
        }
    }

    @Test("C8.19 C8.20 several names: one blocked, or none under leave, leaves")
    func severalLeave() throws {
        let entries = """
            [[block]]
            reason = "telemetry"
            hosts = ["blocked.example"]
            """
        let leavePolicy = try Self.policy(entries: entries)
        let someBlocked = try Self.decided(
            Self.severalInput(
                Self.candidates(["a.blocked.example", "www.site.example"]), program: Self.apple()),
            in: Self.context(leavePolicy))
        #expect(someBlocked.verdict == .leave)
        let allowPolicy = try Self.policy(onUndecided: "allow_all", entries: entries)
        let someBlockedAll = try Self.decided(
            Self.severalInput(
                Self.candidates(["a.blocked.example", "www.site.example"]), program: Self.apple()),
            in: Self.context(allowPolicy))
        #expect(someBlockedAll.verdict == .leave)
        let noneBlocked = try Self.decided(
            Self.severalInput(Self.candidates(["a.site.example", "b.site.example"]), program: Self.apple()),
            in: Self.context(leavePolicy))
        #expect(noneBlocked.verdict == .leave)
    }

    @Test("C8.15 several names under allow_all are judged together in one call")
    func severalJudgedTogether() throws {
        let policy = try Self.policy(onUndecided: "allow_all")
        let names = [
            "a.site.example", "b.site.example", "c.site.example", "d.site.example", "e.site.example",
        ]
        let input = Self.severalInput(Self.candidates(names), program: Self.apple())

        let (unsureAnswer, queries) = try Self.run(
            input, in: Self.context(policy),
            judgeAnswers: names.map { _ in JudgeOutcome.scores(Self.unsure) })
        #expect(queries.count == names.count)
        guard case .decided(let unsureDecision) = unsureAnswer else {
            Issue.record("all unsure was not decided: \(unsureAnswer)")
            return
        }
        #expect(unsureDecision.verdict == .allow)
        #expect(unsureDecision.duration == .hours(23))

        let oneHigh: [JudgeOutcome] =
            [.scores(Self.unsure), .scores(Self.high)]
            + names.dropFirst(2).map { _ in JudgeOutcome.scores(Self.unsure) }
        let blocked = try Self.decided(input, in: Self.context(policy), judgeAnswers: oneHigh)
        #expect(blocked.verdict == .block)
        #expect(blocked.source == .judge)

        let oneFailed: [JudgeOutcome] =
            [.failed("gateway down")] + names.dropFirst().map { _ in JudgeOutcome.scores(Self.good) }
        let failed = try Self.decided(input, in: Self.context(policy), judgeAnswers: oneFailed)
        #expect(failed.verdict == .allow)
        #expect(failed.duration == .hours(1))
        #expect(failed.source == .fallback)
    }

    @Test("C8.15 one and twelve several names still go in one call")
    func severalCounts() throws {
        let policy = try Self.policy(onUndecided: "allow_all")
        for count in [1, 12] {
            let names = (0..<count).map { "n\($0).site.example" }
            let (answer, queries) = try Self.run(
                Self.severalInput(Self.candidates(names), program: Self.apple()),
                in: Self.context(policy),
                judgeAnswers: names.map { _ in JudgeOutcome.scores(Self.unsure) })
            #expect(queries.count == count)
            guard case .decided(let decision) = answer else {
                Issue.record("\(count) names not decided: \(answer)")
                return
            }
            #expect(decision.verdict == .allow)
        }
    }

    @Test("C8.21 more than twelve names to judge leaves, without asking")
    func severalTooMany() throws {
        let policy = try Self.policy(onUndecided: "allow_all")
        let names = (0..<13).map { "n\($0).site.example" }
        let (answer, queries) = try Self.run(
            Self.severalInput(Self.candidates(names), program: Self.apple()),
            in: Self.context(policy))
        #expect(queries.isEmpty)
        guard case .decided(let decision) = answer else {
            Issue.record("13 names were judged: \(answer)")
            return
        }
        #expect(decision.verdict == .leave)
    }

    @Test("several names the policy allows are remembered, the rest judged")
    func severalPolicyAllowedRemembered() throws {
        let policy = try Self.policy(
            onUndecided: "allow_all",
            entries: """
                [[allow]]
                reason = "code host"
                hosts = ["code.example"]
                """)
        let input = Self.severalInput(
            Self.candidates(["www.code.example", "other.site.example"]), program: Self.apple())
        let (answer, queries) = try Self.run(
            input, in: Self.context(policy), judgeAnswers: [.scores(Self.unsure)])
        #expect(queries.map { $0.host } == ["other.site.example"])
        guard case .decided(let decision) = answer else {
            Issue.record("mixed several names not decided: \(answer)")
            return
        }
        #expect(decision.verdict == .allow)
        #expect(decision.duration == .hours(23))
    }

    // MARK: - C9 unsafe input

    @Test("C9.1 a name or host that is too long leaves with the stated reason")
    func tooLong() throws {
        let longName = Self.unsigned(name: String(repeating: "a", count: 65))
        let nameDecision = try Self.decided(
            Self.input(program: longName), in: Self.context(try Self.policy()))
        #expect(nameDecision.verdict == .leave)
        #expect(nameDecision.reason == "the program name has more than 64 characters")

        let longHost = String(repeating: "a", count: 250) + ".com"
        let hostDecision = try Self.decided(
            Self.input(program: Self.apple(), host: longHost), in: Self.context(try Self.policy()))
        #expect(hostDecision.verdict == .leave)
        #expect(hostDecision.reason == "the host has more than 253 characters")
    }

    @Test(
        "C9.2 a control or format character in a stranger's text leaves and is never judged",
        arguments: ["name202e", "nameNewline", "pathTab", "hostCR", "pathBEL", "signer2066"])
    func controlOrFormat(field: String) throws {
        var program = Self.apple()
        var host = "www.site.example"
        switch field {
        case "name202e": program.name = "to\u{202E}ol"
        case "nameNewline": program.name = "to\nol"
        case "pathTab": program = Self.unsigned(path: "/opt/to\tol")
        case "pathBEL": program = Self.unsigned(path: "/opt/to\u{07}ol")
        case "hostCR": host = "www.si\rte.example"
        default: program = Self.developer(authority: "Dev\u{2066}eloper")
        }
        let (answer, queries) = try Self.run(
            Self.input(program: program, host: host), in: Self.context(try Self.policy()))
        #expect(queries.isEmpty)
        guard case .decided(let decision) = answer else {
            Issue.record("\(field) reached the judge: \(answer)")
            return
        }
        #expect(decision.verdict == .leave)
        #expect(decision.reason == "the program sent text the judge cannot be shown safely")
    }

    @Test("C9.3 newline and tab in the statement and about text are allowed")
    func statementWhitespaceAllowed() throws {
        let policy = try Self.policy(
            statement: "Allow needs.\\nSecond line.\\tTabbed.",
            entries: """
                [[about]]
                programs = ["/opt/unknown"]
                text = "A tool.\\nReally."
                """)
        let answer = Decide.decide(Self.input(program: Self.apple()), in: Self.context(policy))
        guard case .needsJudge(let queries) = answer else {
            Issue.record("statement whitespace was refused: \(answer)")
            return
        }
        #expect(queries.first?.statement.contains("\n") == true)
    }

    @Test("C9.4 a format character in the statement leaves")
    func statementFormatRefused() throws {
        let policy = try Self.policy(statement: "Allow\u{202E} needs.")
        let decision = try Self.decided(Self.input(program: Self.apple()), in: Self.context(policy))
        #expect(decision.verdict == .leave)
        #expect(decision.reason == "the program sent text the judge cannot be shown safely")
    }

    @Test("C9.6 unsafe input leaves even when a fixed entry would match")
    func unsafeBeatsPolicy() throws {
        let policy = try Self.policy(
            entries: """
                [[allow]]
                reason = "always"
                programs = ["/opt/unknown/tool"]
                hosts = ["www.site.example"]
                """)
        let program = Self.unsigned(name: "to\u{202E}ol")
        let decision = try Self.decided(Self.input(program: program), in: Self.context(policy))
        #expect(decision.verdict == .leave)
        #expect(decision.source == .fallback)
    }

    @Test("C9.5 C9.7 the query sends the path tail with ~ for home")
    func queryPath() throws {
        let long = Self.unsigned(path: "/Users/ada/" + String(repeating: "d/", count: 150) + "tool")
        let answer = Decide.decide(Self.input(program: long), in: Self.context(try Self.policy()))
        guard case .needsJudge(let queries) = answer else {
            Issue.record("long path was not judged: \(answer)")
            return
        }
        #expect(queries.first?.path == String(repeating: "d/", count: 98) + "tool")
        #expect(queries.first?.path.count == 200)
    }

    // MARK: - Durations, recovered names, endpoints

    @Test("an alert with no host or address is left")
    func noEndpoint() throws {
        var input = Self.input(program: Self.apple(), host: "unused.example")
        input.snapshot.endpoint = Endpoint(shown: "unknown", address: nil, port: 443, transport: "TCP")
        let decision = try Self.decided(input, in: Self.context(try Self.policy()))
        #expect(decision.verdict == .leave)
        #expect(decision.reason == "the alert shows no host or address")
    }

    @Test("name recovery is asked before the policy sees a bare address")
    func namesFirst() throws {
        let policy = try Self.policy(
            entries: """
                [[block]]
                reason = "telemetry"
                hosts = ["203.0.113.0/24"]
                """)
        let query = NameQuery(
            address: IPAddress("203.0.113.9")!,
            candidates: [NameCandidate(name: "api.site.example", sources: [.policy])])
        let answer = Decide.decide(
            Self.input(program: Self.apple(), host: "203.0.113.9"),
            in: Self.context(policy, nameQuery: query))
        #expect(answer == .needsNames(query))
    }

    @Test("a recovered name decides and the reason says the rule covers only the address")
    func recoveredNameDecides() throws {
        let policy = try Self.policy(
            entries: """
                [[allow]]
                reason = "the api host"
                hosts = ["api.site.example"]
                """)
        let candidate = NameCandidate(name: "api.site.example", sources: [.policy, .luluRule])
        let decision = try Self.decided(
            Self.input(program: Self.apple(), host: "203.0.113.9", names: .recovered(candidate)),
            in: Self.context(policy))
        #expect(decision.verdict == .allow)
        #expect(decision.duration == .always)
        #expect(
            decision.reason
                == "the api host; name recovered by forward lookup: api.site.example (policy, LuLu's rules); LuLu's rule covers only this address (203.0.113.9)"
        )
    }

    @Test("a recovered name is what the judge is asked about")
    func recoveredNameJudged() throws {
        let candidate = NameCandidate(name: "api.site.example", sources: [.shownByLuLu])
        let (answer, queries) = try Self.run(
            Self.input(program: Self.apple(), host: "203.0.113.9", names: .recovered(candidate)),
            in: Self.context(try Self.policy()), judgeAnswers: [.scores(Self.good)])
        #expect(queries.map { $0.host } == ["api.site.example"])
        guard case .decided(let decision) = answer else {
            Issue.record("recovered name not decided: \(answer)")
            return
        }
        #expect(decision.verdict == .allow)
    }

    @Test("an address under a host-less allow lasts 23 hours; an entry expiry is its own")
    func policyDurations() throws {
        let hostless = try Self.policy(
            entries: """
                [[allow]]
                reason = "my projects"
                programs = ["/opt/unknown/tool"]
                """)
        let bare = try Self.decided(
            Self.input(program: Self.unsigned(), host: "198.51.100.7"), in: Self.context(hostless))
        #expect(bare.verdict == .allow)
        #expect(bare.duration == .hours(23))

        let expiring = try Self.policy(
            entries: """
                [[allow]]
                reason = "a while"
                programs = ["/opt/unknown/tool"]
                hosts = ["www.site.example"]
                expires_hours = 5
                """)
        let timed = try Self.decided(Self.input(program: Self.unsigned()), in: Self.context(expiring))
        #expect(timed.duration == .hours(5))
    }

    // MARK: - The policy fixtures, end to end through Decide

    struct Fixture: Decodable {
        struct Signer: Decodable {
            var kind: String
            var authority: String?
        }
        struct Program: Decodable {
            var name, path, key: String
            var signer: Signer
        }
        struct OwnerChoiceRow: Decodable {
            var key, program, host, port, action: String
        }
        struct ScoresRow: Decodable {
            var telemetry, forbidden, expected, known: Double
        }
        struct Expect: Decodable {
            var verdict, source, reason, about: String?
            var expiresHours: Int?
            var judgeCalls: Int?
            var decidedWithoutJudge: Bool?
            var loadRefused: Bool?
            var dropped: String?

            enum CodingKeys: String, CodingKey {
                case verdict, source, reason, about
                case expiresHours = "expires_hours"
                case judgeCalls = "judge_calls"
                case decidedWithoutJudge = "decided_without_judge"
                case loadRefused = "load_refused"
                case dropped
            }
        }
        var id: String
        var onUndecided: String
        var program: Program
        var host: String
        var port: String
        var ownerChoices: [OwnerChoiceRow]
        var judgeScores: ScoresRow?
        var expect: Expect

        enum CodingKeys: String, CodingKey {
            case id, program, host, port, expect
            case onUndecided = "on_undecided"
            case ownerChoices = "owner_choices"
            case judgeScores = "judge_scores"
        }
    }

    static func fixtureCases() throws -> [Fixture] {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()  // CoralCoreTests
            .deletingLastPathComponent()  // Tests
        let data = try Data(contentsOf: root.appending(path: "Fixtures/policy-decisions.json"))
        return try JSONDecoder().decode([Fixture].self, from: data)
    }

    static func fixturePolicyText() throws -> String {
        let root = URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appending(path: "Fixtures/policy.toml"), encoding: .utf8)
    }

    @Test("policy fixtures through Decide")
    func policyFixtures() throws {
        let text = try Self.fixturePolicyText()
        for fixture in try Self.fixtureCases() {
            let label = fixture.id
            if fixture.expect.dropped != nil { continue }
            let body = text.replacingOccurrences(
                of: "on_undecided = \"leave\"", with: "on_undecided = \"\(fixture.onUndecided)\"")
            if fixture.expect.loadRefused == true {
                #expect(
                    throws: PolicyError.self,
                    "fixture \(label) must refuse on_undecided \(fixture.onUndecided)"
                ) {
                    _ = try Policy(data: Data(body.utf8), home: "/Users/ada")
                }
                continue
            }
            let policy = try Policy(data: Data(body.utf8), home: "/Users/ada")
            let signer: Signer
            switch fixture.program.signer.kind {
            case "apple": signer = .apple
            case "developer": signer = .developer(fixture.program.signer.authority ?? "")
            case "ad_hoc": signer = .adHoc
            default: signer = .unsigned
            }
            let program = Program(
                key: fixture.program.key, path: fixture.program.path, name: fixture.program.name,
                signer: signer)
            let choices = fixture.ownerChoices.map {
                OwnerChoice(
                    key: $0.key, path: $0.program, host: $0.host, port: $0.port,
                    action: $0.action == "block" ? .block : .allow)
            }
            let context = Self.context(
                policy, ownerChoices: choices,
                judgeProgram: Decide.JudgeProgram(path: "/opt/tools/bin/omp"))
            let input = Self.input(program: program, host: fixture.host, port: UInt16(fixture.port)!)
            var judged: [JudgeOutcome]?
            if let scores = fixture.judgeScores {
                judged = [
                    .scores(
                        Scores(
                            telemetry: scores.telemetry, forbidden: scores.forbidden,
                            expected: scores.expected, known: scores.known))
                ]
            } else {
                judged = [.failed("gateway down")]
            }
            let first = Decide.decide(input, in: context)
            var queries: [JudgeQuery] = []
            var answer = first
            if case .needsJudge(let asked) = first {
                queries = asked
                var again = input
                again.judged = judged
                answer = Decide.decide(again, in: context)
                for query in asked {
                    #expect(query.about == fixture.expect.about, "fixture \(label)")
                }
            }
            #expect(queries.count == (fixture.expect.judgeCalls ?? -1), "fixture \(label)")
            if fixture.expect.decidedWithoutJudge == true {
                #expect(queries.isEmpty, "fixture \(label)")
            }
            // A judge failure under `leave` retries instead of deciding (C8.17); the
            // fixture's leave expectation is the older spelling of the same outcome.
            if fixture.id == "judge-failure" {
                #expect(answer == .retry(.judgeFailed("gateway down")), "fixture \(label)")
                continue
            }
            guard case .decided(let decision) = answer else {
                Issue.record("fixture \(label) not decided: \(answer)")
                continue
            }
            #expect(decision.verdict.rawValue == fixture.expect.verdict, "fixture \(label)")
            #expect(decision.source.rawValue == fixture.expect.source, "fixture \(label)")
            #expect(decision.reason == fixture.expect.reason, "fixture \(label)")
            if decision.verdict != .leave {
                let expected: RuleDuration
                if let hours = fixture.expect.expiresHours {
                    expected = .hours(hours)
                } else if fixture.expect.source == "policy" || fixture.expect.source == "owner" {
                    expected = .always
                } else {
                    expected = .hours(23)
                }
                #expect(decision.duration == expected, "fixture \(label)")
            }
        }
    }
}
