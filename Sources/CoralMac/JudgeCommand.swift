import CoralCore
import Foundation

/// One case of `coral judge` (§8.9): a program path, a host and a port. The key is the path.
public struct JudgeCommandCase: Sendable {
    public var label, program, path, host: String?
    public var port: Int
    public var protocolName, signer: String?

    public init(
        label: String? = nil, program: String? = nil, path: String?, host: String?, port: Int,
        protocolName: String? = nil, signer: String? = nil
    ) {
        self.label = label
        self.program = program
        self.path = path
        self.host = host
        self.port = port
        self.protocolName = protocolName
        self.signer = signer
    }
}

/// `coral judge … [--json]` (§8.9): reads only the policy and the program file, presses nothing,
/// records nothing. Notes go to standard error; a failed judge is a printed case, never a failure here.
public enum JudgeCommand {
    /// The notes of a run under `allow_all`, once, for standard error.
    public static func notes(for policy: Policy) -> [String] {
        guard policy.onUndecided == .allowAll else { return [] }
        return [
            "warning: on_undecided = \"allow_all\" allows for 23 hours, even when unsure "
                + "(unknown and unsigned programs get through)"
        ]
    }

    public static func run(
        cases: [JudgeCommandCase], policy: Policy, judge: any Judge, json: Bool, now: Date,
        home: String, environment: [String: String] = ProcessInfo.processInfo.environment,
        verifier: SystemProgramVerifier = SystemProgramVerifier()
    ) async throws -> CommandOutput {
        var output = CommandOutput(notes: notes(for: policy))
        let context = Decide.Context(
            policy: policy, ownerChoices: [], saved: nil, nameQuery: nil,
            judgeProgram: Decide.JudgeProgram(
                path: judgeProgramPath(policy.judge.omp, environment: environment)),
            home: home, now: now)
        for commandCase in cases {
            let subject = await subject(for: commandCase, verifier: verifier)
            if let note = subject.note, !output.notes.contains(note) { output.notes.append(note) }
            let result = try await one(commandCase, subject: subject, context: context, judge: judge)
            output.lines.append(
                json ? jsonLine(commandCase, subject, result) : textLine(commandCase, subject, result))
        }
        return output
    }

    /// Who the case is about, and how that is known.
    private struct Subject {
        enum Identity: String {
            /// Read from the program file, as the listener reads it.
            case file
            /// Taken from the path and `--signer`.
            case assumed
            /// The listener would not verify the program.
            case refused
        }

        var identity: Identity
        var program: Program
        var refusal: String?
        var note: String?
    }

    private static func subject(
        for commandCase: JudgeCommandCase, verifier: SystemProgramVerifier
    ) async -> Subject {
        let assumed = program(for: commandCase)
        let path = DisplayText.clean(assumed.path)
        func matchedByPath(_ why: String) -> Subject {
            Subject(
                identity: .assumed, program: assumed,
                note: "\(path): \(why), so it is matched by its path and as "
                    + "\(DisplayText.signer(assumed.signer)); a real alert may be decided differently")
        }
        if commandCase.signer != nil { return matchedByPath("--signer was given") }
        switch await verifier.inspect(path: assumed.path) {
        case .notAProgram:
            return matchedByPath("there is no program file there")
        case .refused(let why):
            return Subject(identity: .refused, program: assumed, refusal: why)
        case .program(var program):
            if let name = commandCase.program { program.name = name }
            return Subject(identity: .file, program: program)
        }
    }

    private struct Result {
        var decision: Decision
        var elapsedMilliseconds: Int
        var onUndecided: String
    }

    private static func one(
        _ commandCase: JudgeCommandCase, subject: Subject, context: Decide.Context, judge: any Judge
    ) async throws -> Result {
        let program = subject.program
        let host = try checkedHost(commandCase)
        let port = try checkedPort(commandCase)
        let transport = try checkedProtocol(commandCase).uppercased()
        if let why = subject.refusal {
            let decision = Decision(
                verdict: .leave, source: .fallback,
                reason: "the listener would not verify this program and would leave the alert open: \(why)")
            return Result(
                decision: decision, elapsedMilliseconds: 0,
                onUndecided: context.policy.onUndecided.rawValue)
        }
        var input = DecisionInput(
            snapshot: AlertSnapshot(
                id: AlertID(
                    window: WindowToken(
                        lulu: ProcessIdentity(pid: 0, startSeconds: 0, startMicroseconds: 0), number: 0),
                    fingerprint: ""),
                pid: 0, name: program.name, path: program.path, args: "", timeStamp: "",
                endpoint: Endpoint(
                    shown: host, address: IPAddress(host)?.description, port: port, transport: transport),
                scope: .remoteEndpoint, duration: .always),
            program: program, names: .bare)
        let started = ContinuousClock.now
        var answer = Decide.decide(input, in: context)
        // A dropped request is sent again, as in the listener; a real failure is decided at once.
        for _ in 0..<3 {
            guard case .needsJudge(let queries) = answer else { break }
            input.judged = await judge.judge(queries)
            answer = Decide.decide(input, in: context)
        }
        let elapsed = started.duration(to: ContinuousClock.now)
        let milliseconds = Int(
            elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let decision: Decision
        switch answer {
        case .decided(let value):
            decision = value
        case .needsJudge:
            decision = Decision(
                verdict: .leave, source: .fallback, reason: "the judge did not answer")
        case .retry(.judgeFailed(let why)):
            decision = Decision(
                verdict: .leave, source: .fallback, reason: "the judge failed: \(why)")
        case .retry(.dropped(let why)), .retry(.unavailable(let why)):
            decision = Decision(verdict: .leave, source: .fallback, reason: why)
        case .needsNames(let query):
            decision = Decision(
                verdict: .leave, source: .fallback,
                reason: "no name lookup is possible offline for \(query.address.description)")
        }
        return Result(
            decision: decision, elapsedMilliseconds: max(milliseconds, 0),
            onUndecided: context.policy.onUndecided.rawValue)
    }

    // MARK: Cases

    /// The `--file` cases: one JSON object per line, blank lines skipped, a bad line thrown.
    public static func cases(from data: Data) throws -> [JudgeCommandCase] {
        guard let text = String(validating: data, as: UTF8.self) else {
            throw CommandError("the judge file is not UTF-8 text")
        }
        var cases: [JudgeCommandCase] = []
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            guard let parsed = caseObject(line) else {
                throw CommandError("file:\(index + 1): not a case object")
            }
            cases.append(parsed)
        }
        return cases
    }

    private static func caseObject(_ line: String) -> JudgeCommandCase? {
        guard
            let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
            let path = object["path"] as? String, !path.trimmingCharacters(in: .whitespaces).isEmpty,
            let host = object["host"] as? String, !host.trimmingCharacters(in: .whitespaces).isEmpty,
            let port = integer(object["port"]), (1...65535).contains(port),
            optionalText(object["label"]) != nil || object["label"] == nil,
            optionalText(object["program"]) != nil || object["program"] == nil,
            optionalText(object["protocol"]) != nil || object["protocol"] == nil,
            optionalText(object["signer"]) != nil || object["signer"] == nil,
            validProtocol(object["protocol"] as? String)
        else { return nil }
        return JudgeCommandCase(
            label: object["label"] as? String, program: object["program"] as? String,
            path: path, host: host, port: port, protocolName: object["protocol"] as? String,
            signer: object["signer"] as? String)
    }

    private static func optionalText(_ value: Any?) -> String? {
        value == nil || value is String ? (value as? String) ?? "" : nil
    }

    private static func validProtocol(_ text: String?) -> Bool {
        guard let text else { return true }
        return ["tcp", "udp"].contains(text.lowercased())
    }

    /// A JSON number written as an integer, or a string of digits. Not a bool or `443.0`.
    private static func integer(_ value: Any?) -> Int? {
        if let text = value as? String { return Int(text) }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            !CFNumberIsFloatType(number)
        else { return nil }
        return number.intValue
    }

    // MARK: One case

    static func program(for commandCase: JudgeCommandCase) -> Program {
        let path = commandCase.path ?? ""
        let name = commandCase.program ?? fileName(path)
        return Program(key: path, path: path, name: name, signer: signer(commandCase.signer))
    }

    /// `apple`, `ad-hoc` or `unsigned`; anything else is a developer authority. Default unsigned.
    static func signer(_ text: String?) -> Signer {
        switch text?.trimmingCharacters(in: .whitespaces) {
        case nil, "", "unsigned": return .unsigned
        case "apple": return .apple
        case "ad-hoc", "ad_hoc": return .adHoc
        case let authority?: return .developer(authority)
        }
    }

    private static func fileName(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    private static func checkedHost(_ commandCase: JudgeCommandCase) throws -> String {
        guard let host = commandCase.host, !host.trimmingCharacters(in: .whitespaces).isEmpty
        else { throw CommandError("--host is required") }
        return host
    }

    private static func checkedPort(_ commandCase: JudgeCommandCase) throws -> UInt16 {
        guard (1...65535).contains(commandCase.port) else {
            throw CommandError("port must be from 1 to 65535, got \(commandCase.port)")
        }
        return UInt16(commandCase.port)
    }

    private static func checkedProtocol(_ commandCase: JudgeCommandCase) throws -> String {
        let text = (commandCase.protocolName ?? "tcp").lowercased()
        guard ["tcp", "udp"].contains(text) else {
            throw CommandError("--protocol must be tcp or udp, got \(DisplayText.clean(text))")
        }
        return text
    }

    // MARK: Output

    static func button(_ decision: Decision) -> String {
        switch decision.verdict {
        case .allow: "Allow"
        case .block: "Block"
        case .leave: "none (leave alert)"
        }
    }

    static func duration(_ decision: Decision) -> String {
        guard decision.verdict != .leave else { return "none" }
        return switch decision.duration {
        case .always: "Always"
        case .hours(let hours): "Expires in \(hours) hours"
        case .once: "Once"
        }
    }

    /// `path -> host:port decision=D source=S button=B duration=U on_undecided=X elapsed_ms=N scores=…
    /// identity=file|assumed|refused [signer="…" bundle_id=B] reason=…`
    private static func textLine(
        _ commandCase: JudgeCommandCase, _ subject: Subject, _ result: Result
    ) -> String {
        let decision = result.decision
        let path = DisplayText.clean(commandCase.path ?? "")
        let host = DisplayText.clean(commandCase.host ?? "")
        var identity = "identity=\(subject.identity.rawValue)"
        if subject.identity == .file {
            let bundleID = subject.program.bundleID.map { DisplayText.clean($0) } ?? "-"
            identity += " signer=\"\(DisplayText.signer(subject.program.signer))\" bundle_id=\(bundleID)"
        }
        return "\(path) -> \(host):\(commandCase.port) decision=\(decision.verdict.rawValue) "
            + "source=\(decision.source.rawValue) button=\(button(decision)) "
            + "duration=\(duration(decision)) on_undecided=\(result.onUndecided) "
            + "elapsed_ms=\(result.elapsedMilliseconds) scores=\(CommandSupport.scoresText(decision.scores)) "
            + "\(identity) reason=\(DisplayText.clean(decision.reason))"
    }

    private static func jsonLine(
        _ commandCase: JudgeCommandCase, _ subject: Subject, _ result: Result
    ) -> String {
        let found = subject.identity == .file
        let decision = result.decision
        let scores =
            decision.scores.map { scores in
                "{\"telemetry\":\(CommandSupport.twoDecimals(scores.telemetry))"
                    + ",\"forbidden\":\(CommandSupport.twoDecimals(scores.forbidden))"
                    + ",\"expected\":\(CommandSupport.twoDecimals(scores.expected))"
                    + ",\"known\":\(CommandSupport.twoDecimals(scores.known))}"
            } ?? "null"
        let fields: [(String, String)] = [
            ("label", commandCase.label.map(quoted) ?? "null"),
            ("program", quoted(DisplayText.clean(subject.program.name))),
            ("path", quoted(DisplayText.clean(commandCase.path ?? ""))),
            ("host", quoted(DisplayText.clean(commandCase.host ?? ""))),
            ("port", String(commandCase.port)),
            ("protocol", quoted((try? checkedProtocol(commandCase)) ?? "tcp")),
            ("identity", quoted(subject.identity.rawValue)),
            ("signer", found ? quoted(DisplayText.signer(subject.program.signer)) : "null"),
            (
                "bundle_id",
                subject.program.bundleID.map { quoted(DisplayText.clean($0)) } ?? "null"
            ),
            ("decision", quoted(decision.verdict.rawValue)),
            ("source", quoted(decision.source.rawValue)),
            ("reason", quoted(DisplayText.clean(decision.reason))),
            ("scores", scores),
            ("button", quoted(button(decision))),
            ("duration", quoted(duration(decision))),
            ("on_undecided", quoted(result.onUndecided)),
            ("elapsed_ms", String(result.elapsedMilliseconds)),
        ]
        return "{" + fields.map { "\"\($0.0)\":\($0.1)" }.joined(separator: ",") + "}"
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case let scalar where scalar.properties.generalCategory == .control:
                out += String(format: "\\u%04x", scalar.value)
            default: out.append(Character(scalar))
            }
        }
        return out + "\""
    }

    // MARK: The judge's own program

    /// The judge program as configured, searched on `PATH` for a bare name, symlinks resolved
    /// when the file is there to resolve. Enough for `Decide` to refuse its own program.
    public static func judgeProgramPath(
        _ omp: String, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let candidate: String
        if omp.contains("/") {
            candidate = omp
        } else {
            let path = environment["PATH"] ?? ""
            candidate =
                path.split(separator: ":").map {
                    URL(filePath: String($0)).appending(path: omp).path(percentEncoded: false)
                }.first { FileManager.default.isExecutableFile(atPath: $0) } ?? omp
        }
        return URL(filePath: candidate).resolvingSymlinksInPath().path(percentEncoded: false)
    }
}
