import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

/// Answers every file check with one result.
private struct FixedSigning: SigningChecking {
    var result: SigningResult

    func staticInfo(at _: URL, strict _: Bool, requirement _: String?, enumerateSlices _: Bool)
        -> SigningResult
    {
        result
    }

    func guestInfo(pid _: Int32, requirement _: String?) -> SigningResult { result }
}

private struct NoJudge: Judge {
    func judge(_ queries: [JudgeQuery]) async -> [JudgeOutcome] {
        Issue.record("the judge was asked")
        return queries.map { _ in .failed("not expected") }
    }

    func prepare() async {}
}

private func trial(
    _ policy: Policy, path: String, signer: String? = nil,
    verifier: SystemProgramVerifier = SystemProgramVerifier()
) async throws -> CommandOutput {
    try await JudgeCommand.run(
        cases: [JudgeCommandCase(path: path, host: "files.example.com", port: 22, signer: signer)],
        policy: policy, judge: NoJudge(), json: false, now: Date(), home: "/home/tester",
        verifier: verifier)
}

private func policy(_ entry: String) throws -> Policy {
    try Policy(
        data: Data("[[allow]]\nreason = \"tool\"\nhosts = [\"files.example.com\"]\n\(entry)".utf8),
        home: "/home/tester")
}

@Suite struct JudgeTrialTests {
    /// What the listener decides for a running program: the verifier, then `Decide`.
    private func listenerVerdict(_ policy: Policy, _ program: Program) -> Verdict? {
        let input = DecisionInput(
            snapshot: AlertSnapshot(
                id: AlertID(
                    window: WindowToken(
                        lulu: ProcessIdentity(pid: 0, startSeconds: 0, startMicroseconds: 0), number: 0),
                    fingerprint: ""),
                pid: 0, name: program.name, path: program.path, args: "", timeStamp: "",
                endpoint: Endpoint(shown: "files.example.com", address: nil, port: 22, transport: "TCP"),
                scope: .remoteEndpoint, duration: .always),
            program: program, names: .bare)
        let context = Decide.Context(
            policy: policy, ownerChoices: [], saved: nil, nameQuery: nil, judgeProgram: nil,
            home: "/home/tester", now: Date())
        guard case .decided(let decision) = Decide.decide(input, in: context) else { return nil }
        return decision.verdict
    }

    @Test(arguments: [("programs = [\"/bin/sleep\"]", Verdict.leave), ("signer = \"Apple\"", .allow)])
    func signedProgramIsDecidedAsByTheListener(entry: String, expected: Verdict) async throws {
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        let verifier = SystemProgramVerifier()
        let outcome = await verifier.verify(
            VerificationRequest(pid: child.processIdentifier, path: "/bin/sleep", windowFirstSeen: 0))
        guard case .verified(let running) = outcome else {
            Issue.record("not verified: \(outcome)")
            return
        }

        #expect(await verifier.inspect(path: "/bin/sleep") == .program(running.program))
        let rules = try policy(entry)
        #expect(listenerVerdict(rules, running.program) == expected)
        let output = try await trial(rules, path: "/bin/sleep", verifier: verifier)
        #expect(output.lines[0].contains("decision=\(expected.rawValue) "))
        #expect(output.lines[0].contains("identity=file signer=\"Apple\" bundle_id=- "))
        #expect(output.notes.isEmpty)
    }

    @Test func anAppIsReadThroughItsBundle() async throws {
        let folder = try TemporaryFolder()
        let app = folder.url.appending(path: "Widget.app")
        let macOS = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: macOS.appending(path: "Widget"))
        let plist = ["CFBundleExecutable": "Widget", "CFBundleIdentifier": "com.example.widget"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appending(path: "Contents/Info.plist"))
        let authority = "Developer ID Application: Example Ltd (EXAMPLE1234)"
        let verifier = SystemProgramVerifier(
            signing: FixedSigning(
                result: .signed(SigningInfo(identifier: "com.example.widget", certificates: [authority]))))
        let rules = try policy("signer = \"EXAMPLE1234\"\nbundle_ids = [\"com.example.widget\"]")

        for path in [app, macOS.appending(path: "Widget")] {
            let output = try await trial(rules, path: path.path(percentEncoded: false), verifier: verifier)
            #expect(output.lines[0].contains("decision=allow "))
            #expect(output.lines[0].contains("signer=\"\(authority)\" bundle_id=com.example.widget "))
        }
    }

    @Test func aProgramTheListenerRefusesIsLeft() async throws {
        let verifier = SystemProgramVerifier(signing: FixedSigning(result: .failed(-67061)))
        let output = try await trial(
            try policy("programs = [\"/bin/sleep\"]"), path: "/bin/sleep", verifier: verifier)
        #expect(output.lines[0].contains("decision=leave "))
        #expect(output.lines[0].contains("identity=refused"))
        #expect(output.lines[0].contains("would not verify"))
        #expect(output.lines[0].contains("(-67061)"))
    }

    @Test func withoutAFileOrWithASignerTheTrialSaysItIsAssumed() async throws {
        let rules = try policy("programs = [\"/opt/example/tool\", \"/bin/sleep\"]")
        for (path, signer) in [("/opt/example/tool", nil), ("/bin/sleep", "unsigned")] {
            let output = try await trial(rules, path: path, signer: signer)
            #expect(output.lines[0].contains("decision=allow "))
            #expect(output.lines[0].contains("identity=assumed reason="))
            #expect(output.notes.contains { $0.contains("may be decided differently") })
        }
    }
}
