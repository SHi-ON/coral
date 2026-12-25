import CoralCore

public final class FakeProgramVerifier: ProgramVerifier {
    public enum Call: Hashable, Sendable { case verify, unchanged, exited }

    public struct State: Sendable {
        /// A pid without an entry is unverified.
        public var outcomes: [Int32: VerificationOutcome] = [:]
        public var changed: Set<Int32> = []
        public var exited: Set<Int32> = []
    }

    public let faults: Faults<Call>
    public let state = Locked(State())

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func verify(_ request: VerificationRequest) async -> VerificationOutcome {
        if let message = await faults.enter(.verify) { return .unverified(message, process: nil) }
        return state.value.outcomes[request.pid] ?? .unverified("unknown process", process: nil)
    }

    public func isUnchanged(_ program: VerifiedProgram) -> Bool {
        faults.enterBlocking(.unchanged) == nil && !state.value.changed.contains(program.process.pid)
    }

    public func hasExited(pid: Int32) -> Bool {
        faults.enterBlocking(.exited) == nil && state.value.exited.contains(pid)
    }
}

public final class FakeRulesSource: RulesSource {
    public enum Call: Hashable, Sendable { case rules }

    public let faults: Faults<Call>
    public let state = Locked<[LuLuRule]>([])

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func rules() throws -> [LuLuRule] {
        try faults.check(.rules)
        return state.value
    }
}

public final class FakeJudge: Judge {
    public enum Call: Hashable, Sendable { case judge }

    public struct State: Sendable {
        /// By host. Other hosts get `other`.
        public var outcomes: [String: JudgeOutcome] = [:]
        public var other = JudgeOutcome.scores(
            Scores(telemetry: 0.05, forbidden: 0.05, expected: 0.9, known: 0.95))
        public var asked: [[JudgeQuery]] = []
        public var prepared = 0
    }

    public let faults: Faults<Call>
    public let state = Locked(State())

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func prepare() async {
        state.update { $0.prepared += 1 }
    }

    public func judge(_ queries: [JudgeQuery]) async -> [JudgeOutcome] {
        state.update { $0.asked.append(queries) }
        if let message = await faults.enter(.judge) { return queries.map { _ in .failed(message) } }
        let state = state.value
        return queries.map { state.outcomes[$0.host] ?? state.other }
    }
}

public final class FakeNameResolver: NameResolver {
    public enum Call: Hashable, Sendable { case lookUp }

    public let faults: Faults<Call>
    /// A name without an entry does not resolve.
    public let state = Locked<[String: [IPAddress]]>([:])

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    /// `limit` is not enforced: a test chooses the late or hanging answer itself.
    public func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        if let message = await faults.enter(.lookUp) { return .failed(message) }
        return state.value[name].map(LookupOutcome.addresses) ?? .failed("no such name")
    }
}

public final class FakeNotifier: Notifier {
    public enum Call: Hashable, Sendable { case status, authorize, post }

    public struct State: Sendable {
        public var status = NotificationStatus.authorized
        public var posted: [Notice] = []
    }

    public let faults: Faults<Call>
    public let state = Locked(State())

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func status() async -> NotificationStatus {
        await faults.enter(.status) == nil ? state.value.status : .unavailable
    }

    public func requestAuthorization() async throws -> Bool {
        if let message = await faults.enter(.authorize) { throw InjectedFault(message: message) }
        state.update { $0.status = .authorized }
        return true
    }

    public func post(_ notice: Notice) async throws {
        if let message = await faults.enter(.post) { throw InjectedFault(message: message) }
        state.update { $0.posted.append(notice) }
    }
}

public final class FakeSessionState: SessionState {
    public enum Call: Hashable, Sendable { case status }

    public let faults: Faults<Call>
    public let state = Locked(SessionStatus.usable)

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func status() -> SessionStatus {
        faults.enterBlocking(.status) == nil ? state.value : .locked
    }
}
