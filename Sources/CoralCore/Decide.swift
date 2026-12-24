import Foundation

/// One decision, in the order of `spec-core.md` §2.1: exact endpoint, unsafe input, name recovery,
/// steps 1 to 7 through `Policy.match`, then the judge path (§2.2). The caller has already verified
/// the program; an unverified one never reaches here. Nothing from a stranger is sent to the judge
/// except as data in a `JudgeQuery`, and the questions stay fixed.
public enum Decide {
    /// A judge answer saved in the ledger for this program, host and port. Only an applied one counts.
    public struct SavedScores: Sendable {
        public var scores: Scores
        public var basis: String
        /// When the saved answer was decided.
        public var decided: Date
        public var applied: Bool

        public init(scores: Scores, basis: String, decided: Date, applied: Bool) {
            self.scores = scores
            self.basis = basis
            self.decided = decided
            self.applied = applied
        }
    }

    /// The judge program, resolved by the caller: searched on `PATH` if configured as a bare name and
    /// symlinks followed there, because that needs the file system. `key` is its LuLu key when known.
    public struct JudgeProgram: Sendable {
        public var path: String
        public var key: String?

        public init(path: String, key: String? = nil) {
            self.path = path
            self.key = key
        }
    }

    /// Everything outside the alert that one decision needs.
    public struct Context: Sendable {
        public var policy: Policy
        public var ownerChoices: [OwnerChoice]
        /// The ledger's saved answer for this connection, if any.
        public var saved: SavedScores?
        /// What a lookup for a bare address would ask, already excluded or empty when nil. Built by
        /// the caller, who holds LuLu's rules; nil means the address stays bare.
        public var nameQuery: NameQuery?
        /// The judge's own program, if it could be resolved.
        public var judgeProgram: JudgeProgram?
        public var home: String
        public var now: Date

        public init(
            policy: Policy, ownerChoices: [OwnerChoice] = [], saved: SavedScores? = nil,
            nameQuery: NameQuery? = nil, judgeProgram: JudgeProgram? = nil, home: String, now: Date
        ) {
            self.policy = policy
            self.ownerChoices = ownerChoices
            self.saved = saved
            self.nameQuery = nameQuery
            self.judgeProgram = judgeProgram
            self.home = home
            self.now = now
        }
    }

    /// Ports the judge is asked on. Under `allow_all` a name on any other port is judged too.
    static let judgedPorts: [UInt16] = [53, 80, 443]
    /// Names judged together for one bare address, at most (§2.5).
    static let judgedNameLimit = 12

    public static func decide(_ input: DecisionInput, in context: Context) -> DecisionAnswer {
        let policy = context.policy
        let program = input.program
        let endpoint = input.snapshot.endpoint

        // Unsafe input is refused before anything else, including what the endpoint shows.
        let about = policy.about(for: program)
        let shownTexts = [endpoint.shown] + (endpoint.address.map { [$0] } ?? [])
        if let reason = unsafeReason(program: program, hosts: shownTexts, policy: policy, about: about) {
            return .decided(Decision(verdict: .leave, source: .fallback, reason: reason))
        }

        // One exact host or address. The shown text is the host; the address field stands in when
        // the shown text is none of those (for example `unknown`).
        let host: String
        if isExactHost(endpoint.shown) {
            host = endpoint.shown
        } else if let address = endpoint.address, isExactHost(address) {
            host = address
        } else {
            return .decided(
                Decision(
                    verdict: .leave, source: .fallback,
                    reason: "the alert shows no host or address"))
        }

        let address = IPAddress(normalizedHost(host))
        if address != nil, input.names == nil, let query = context.nameQuery {
            return .needsNames(query)
        }
        if case .several(let candidates) = input.names, !candidates.isEmpty {
            return several(candidates, input: input, context: context, about: about)
        }

        var recovered: NameCandidate?
        if case .recovered(let candidate) = input.names {
            recovered = candidate
        }
        if let match = policy.match(
            program: program, host: host, recoveredName: recovered?.name, port: endpoint.port,
            ownerChoices: context.ownerChoices, now: context.now)
        {
            var decision = match.decision
            if match.byName, let recovered, let address {
                decision.reason +=
                    "; name recovered by forward lookup: \(recovered.name) (\(sourceText(recovered))); "
                    + "LuLu's rule covers only this address (\(address.description))"
            }
            return .decided(decision)
        }

        return judged(
            host: recovered?.name ?? host, input: input, context: context, about: about)
    }

    /// The fingerprint a saved answer must match today (§1.8): statement, the four questions, the
    /// about text, the model, the six cutoffs and the `on_undecided` word.
    public static func basis(policy: Policy, about: String) -> String {
        var fields = [policy.statement]
        for question in JudgeProtocol.questions {
            fields.append(question.id)
            fields.append(question.instructions)
        }
        let cutoffs = [
            policy.cutoffs.blockTelemetry, policy.cutoffs.blockForbidden,
            policy.cutoffs.allowTelemetryMax, policy.cutoffs.allowForbiddenMax,
            policy.cutoffs.allowExpectedMin, policy.cutoffs.allowKnownMin,
        ]
        fields.append(about)
        fields.append(policy.judge.model)
        fields.append("cutoffs:" + cutoffs.map(twoDecimals).joined(separator: ":"))
        fields.append(policy.onUndecided.rawValue)
        return Fingerprint.of(fields: fields)
    }

    // MARK: - Several names for one address (§2.5)

    private static func several(
        _ candidates: [NameCandidate], input: DecisionInput, context: Context, about: String
    ) -> DecisionAnswer {
        let policy = context.policy
        let port = input.snapshot.endpoint.port
        let matches = candidates.map {
            policy.match(
                program: input.program, host: $0.name, port: port,
                ownerChoices: context.ownerChoices, now: context.now)
        }
        let blocked = matches.compactMap { $0?.decision }.filter { $0.verdict == .block }
        if blocked.count == candidates.count, let first = blocked.first {
            return .decided(Decision(verdict: .block, source: .policy, reason: first.reason))
        }
        if !blocked.isEmpty {
            return .decided(
                Decision(
                    verdict: .leave, source: .fallback,
                    reason: "some names for this address are blocked by the policy"))
        }
        guard context.policy.onUndecided == .allowAll else {
            return .decided(
                Decision(
                    verdict: .leave, source: .fallback,
                    reason: "the address has several names and none is blocked by the policy"))
        }
        if isOwnProgram(input.program, context.judgeProgram) {
            return ownProgramDecision(allowAll: true)
        }
        let toJudge = candidates.enumerated().filter { matches[$0.offset]?.decision.verdict != .allow }
        if toJudge.count > judgedNameLimit {
            return .decided(
                Decision(
                    verdict: .leave, source: .fallback,
                    reason: "more than \(judgedNameLimit) names for this address would have to be judged"))
        }
        if toJudge.isEmpty {
            return .decided(
                Decision(
                    verdict: .allow, source: .policy,
                    reason: "every name for this address is allowed by the policy", duration: .hours(23)))
        }
        let queries = toJudge.map {
            JudgeProtocol.query(
                program: input.program, host: $0.element.name, port: port,
                statement: policy.statement, about: about, home: context.home)
        }
        guard let outcomes = input.judged, outcomes.count == queries.count else {
            return .needsJudge(queries)
        }
        for outcome in outcomes {
            if case .dropped(let why) = outcome {
                return .retry(.dropped(why))
            }
        }
        let basis = basis(policy: policy, about: about)
        var unsure: String?
        var allowed = false
        var failure: String?
        for (candidate, outcome) in zip(toJudge.map(\.element), outcomes) {
            switch outcome {
            case .scores(let scores) where valid(scores):
                switch evaluate(
                    scores, host: candidate.name, program: input.program, policy: policy)
                {
                case .blocked(let reason):
                    return .decided(
                        Decision(
                            verdict: .block, source: .judge, reason: reason, duration: .hours(23),
                            scores: scores, basis: basis))
                case .allowed:
                    allowed = true
                case .unsure(let reason):
                    if unsure == nil { unsure = reason }
                }
            case .scores:
                if failure == nil { failure = "invalid scores" }
            case .failed(let why):
                if failure == nil { failure = why }
            case .dropped:
                break
            }
        }
        // A name without a valid answer may be a blocked one sharing this address, so it allows for
        // 1 hour only, as with one name; a real allow outranks an unsure answer.
        if let failure {
            return .decided(
                Decision(
                    verdict: .allow, source: .fallback,
                    reason: "the judge failed: \(failure); "
                        + "on_undecided = \"allow_all\" presses Allow for 1 hour",
                    duration: .hours(1)))
        }
        if allowed {
            return .decided(
                Decision(
                    verdict: .allow, source: .judge, reason: "meets the allow rules",
                    duration: .hours(23)))
        }
        if let unsure {
            return .decided(
                Decision(
                    verdict: .allow, source: .judge,
                    reason:
                        "judge unsure (\(unsure)); on_undecided = \"allow_all\" presses Allow for 23 hours",
                    duration: .hours(23)))
        }
        return .decided(
            Decision(
                verdict: .allow, source: .fallback,
                reason: "the judge failed: no answer; "
                    + "on_undecided = \"allow_all\" presses Allow for 1 hour",
                duration: .hours(1)))
    }

    // MARK: - The judge path (§2.2)

    private static func judged(
        host: String, input: DecisionInput, context: Context, about: String
    ) -> DecisionAnswer {
        let policy = context.policy
        let allowAll = policy.onUndecided == .allowAll
        let port = input.snapshot.endpoint.port

        if isOwnProgram(input.program, context.judgeProgram) {
            return ownProgramDecision(allowAll: allowAll)
        }
        // A bare address on an unjudged port is allowed without the judge under `allow_all`; a name
        // still goes to the judge. Under `leave` every unjudged port is left.
        if !judgedPorts.contains(port),
            !allowAll || IPAddress(host) != nil
        {
            if allowAll {
                return .decided(
                    Decision(
                        verdict: .allow, source: .fallback,
                        reason: "port \(port) is not judged and the address is a bare IP with no name "
                            + "to judge; on_undecided = \"allow_all\" presses Allow for 23 hours",
                        duration: .hours(23)))
            }
            return .decided(
                Decision(
                    verdict: .leave, source: .fallback, reason: "port \(port) is not judged"))
        }

        let basis = basis(policy: policy, about: about)
        if let saved = context.saved, saved.applied, saved.basis == basis, valid(saved.scores),
            saved.decided <= context.now, context.now.timeIntervalSince(saved.decided) < 23 * 3600
        {
            return fromScores(
                saved.scores, host: host, program: input.program, policy: policy, basis: basis)
        }

        guard let outcome = input.judged?.first else {
            return .needsJudge([
                JudgeProtocol.query(
                    program: input.program, host: host, port: port, statement: policy.statement,
                    about: about, home: context.home)
            ])
        }
        switch outcome {
        case .dropped(let why):
            // Given up for technical reasons: never a failure, the request is sent again.
            return .retry(.dropped(why))
        case .failed(let why):
            return failure(why, allowAll: allowAll)
        case .scores(let scores):
            guard valid(scores) else { return failure("invalid scores", allowAll: allowAll) }
            return fromScores(scores, host: host, program: input.program, policy: policy, basis: basis)
        }
    }

    private static func ownProgramDecision(allowAll: Bool) -> DecisionAnswer {
        if allowAll {
            return .decided(
                Decision(
                    verdict: .allow, source: .fallback,
                    reason: "this is the judge's own program; it cannot be judged (asking would need "
                        + "this connection) and no fixed policy covers it; "
                        + "on_undecided = \"allow_all\" presses Allow for 23 hours",
                    duration: .hours(23)))
        }
        return .decided(
            Decision(
                verdict: .leave, source: .fallback,
                reason: "this is the judge's own program; no fixed policy covers it, so it is left "
                    + "for you without asking the judge (asking would need this connection)"))
    }

    private static func failure(_ why: String, allowAll: Bool) -> DecisionAnswer {
        if allowAll {
            return .decided(
                Decision(
                    verdict: .allow, source: .fallback,
                    reason: "the judge failed: \(why); on_undecided = \"allow_all\" presses Allow for 1 hour",
                    duration: .hours(1)))
        }
        return .retry(.judgeFailed(why))
    }

    /// One usable answer against today's limits. Blocking scores always block; a protective question
    /// or a failed allow condition leaves the verdict to `on_undecided`.
    private static func fromScores(
        _ scores: Scores, host: String, program: Program, policy: Policy, basis: String
    ) -> DecisionAnswer {
        switch evaluate(scores, host: host, program: program, policy: policy) {
        case .blocked(let reason):
            return .decided(
                Decision(
                    verdict: .block, source: .judge, reason: reason, duration: .hours(23),
                    scores: scores, basis: basis))
        case .allowed:
            return .decided(
                Decision(
                    verdict: .allow, source: .judge, reason: "meets the allow rules",
                    duration: .hours(23), scores: scores, basis: basis))
        case .unsure(let reason):
            if policy.onUndecided == .allowAll {
                return .decided(
                    Decision(
                        verdict: .allow, source: .judge,
                        reason:
                            "judge unsure (\(reason)); on_undecided = \"allow_all\" presses Allow for 23 hours",
                        duration: .hours(23), scores: scores, basis: basis))
            }
            return .decided(
                Decision(
                    verdict: .leave, source: .judge, reason: reason, scores: scores, basis: basis))
        }
    }

    private enum Scored {
        case blocked(String)
        case allowed
        case unsure(String)
    }

    private static func evaluate(
        _ scores: Scores, host: String, program: Program, policy: Policy
    ) -> Scored {
        let cutoffs = policy.cutoffs
        if scores.telemetry >= cutoffs.blockTelemetry {
            return .blocked("looks like telemetry or tracking (\(twoDecimals(scores.telemetry)))")
        }
        if scores.forbidden >= cutoffs.blockForbidden {
            return .blocked("the owner's policy forbids this (\(twoDecimals(scores.forbidden)))")
        }
        if let protective = protectiveReason(host: host, program: program, policy: policy) {
            return .unsure(protective)
        }
        var reasons: [String] = []
        if scores.telemetry > cutoffs.allowTelemetryMax {
            reasons.append("may be telemetry or tracking (\(twoDecimals(scores.telemetry)))")
        }
        if scores.forbidden > cutoffs.allowForbiddenMax {
            reasons.append("the owner's policy may forbid this (\(twoDecimals(scores.forbidden)))")
        }
        if scores.expected < cutoffs.allowExpectedMin {
            reasons.append("not clearly needed by this program (\(twoDecimals(scores.expected)))")
        }
        if scores.known < cutoffs.allowKnownMin {
            reasons.append(
                "host is not run by a widely known organization (\(twoDecimals(scores.known)))")
        }
        return reasons.isEmpty ? .allowed : .unsure(reasons.joined(separator: "; "))
    }

    /// The first protective question that applies, in the order of §2.2. It stops an Allow, never a Block.
    private static func protectiveReason(host: String, program: Program, policy: Policy) -> String? {
        if IPAddress(host) != nil {
            return "the host is a bare IP address; who controls it is not clear"
        }
        if case .developer(let authority) = program.signer,
            authority.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return "the developer signature names no authority"
        }
        if policy.isSharedHost(host) {
            return "anyone can rent a name like this host; who controls it is not clear"
        }
        switch program.signer {
        case .adHoc, .unsigned:
            return "the program is not signed by Apple or a known developer; who it is is not clear"
        case .apple, .developer:
            return nil
        }
    }

    // MARK: - Unsafe input (§3.6)

    private static func unsafeReason(
        program: Program, hosts: [String], policy: Policy, about: String
    ) -> String? {
        if program.name.unicodeScalars.count > 64 {
            return "the program name has more than 64 characters"
        }
        if hosts.contains(where: { $0.unicodeScalars.count > 253 }) {
            return "the host has more than 253 characters"
        }
        let signerText = signerText(program.signer).map { [$0] } ?? []
        let strangerText = [program.name, program.path] + hosts + signerText
        if strangerText.contains(where: { $0.unicodeScalars.contains(where: isControlOrFormat) }) {
            return "the program sent text the judge cannot be shown safely"
        }
        let ownText = [policy.statement, about]
        if ownText.contains(where: { text in
            text.unicodeScalars.contains { isControlOrFormat($0) && $0 != "\n" && $0 != "\r" && $0 != "\t" }
        }) {
            return "the program sent text the judge cannot be shown safely"
        }
        return nil
    }

    private static func isControlOrFormat(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category == .control || category == .format
    }

    private static func signerText(_ signer: Signer) -> String? {
        if case .developer(let authority) = signer { return authority }
        return nil
    }

    // MARK: - The judge's own program (§2.3)

    private static func isOwnProgram(_ program: Program, _ judge: JudgeProgram?) -> Bool {
        guard let judge else { return false }
        if let key = judge.key, !key.isEmpty, program.key == key { return true }
        let own = plainPath(program.path)
        let judgePath = plainPath(judge.path)
        guard !judgePath.isEmpty else { return false }
        if own == judgePath { return true }
        if let ownBundle = bundlePrefix(own), let judgeBundle = bundlePrefix(judgePath) {
            return ownBundle == judgeBundle
        }
        return false
    }

    /// The same path without the `/private` spelling LuLu drops, folded for case, as the file system
    /// usually ignores it. Symlinks were already resolved by the caller on the judge side.
    private static func plainPath(_ path: String) -> String {
        var folded = path.lowercased()
        for folder in ["/private/tmp", "/private/var", "/private/etc"] where folded.hasPrefix(folder) {
            folded.removeFirst("/private".count)
            break
        }
        while folded.hasSuffix("/"), folded.count > 1 { folded.removeLast() }
        return folded
    }

    /// The path through the first `.app` component, inclusive; nil when there is none.
    private static func bundlePrefix(_ path: String) -> String? {
        var prefix = ""
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            prefix += "/" + component
            if component.hasSuffix(".app") { return prefix }
        }
        return nil
    }

    // MARK: - Small helpers

    private static func sourceText(_ candidate: NameCandidate) -> String {
        candidate.sources.map {
            switch $0 {
            case .shownByLuLu: "shown by LuLu"
            case .policy: "policy"
            case .luluRule: "LuLu's rules"
            }
        }.joined(separator: ", ")
    }

    /// Two decimals, as `%.2f`, without a locale's decimal separator.
    static func twoDecimals(_ value: Double) -> String {
        let cents = Int((value * 100).rounded())
        let sign = cents < 0 ? "-" : ""
        let amount = abs(cents)
        let fraction = amount % 100
        return "\(sign)\(amount / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }

    private static func valid(_ scores: Scores) -> Bool {
        [scores.telemetry, scores.forbidden, scores.expected, scores.known]
            .allSatisfy { $0 >= 0 && $0 <= 1 }
    }
}
