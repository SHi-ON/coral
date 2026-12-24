import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

/// Item 4.8 (docs/test-cases-live.md E): 200 fixed seeds of fault injection over the finished
/// AlertBook, Press, Decide, journal and ledger seams. The book is driven event by event exactly
/// as the listener drives it (same pollExternal, same effect execution), but synchronously: a
/// verify, judge or lookup answer is computed when the book asks and delivered a seeded number
/// of ticks later, and a press order is executed by the real Press actor after a seeded delay.
/// Book time only moves in half-second ticks; the fake clock Press confirms against is advanced
/// separately while a press runs, so a seed gives the same run on any machine. The journal and
/// the ledger are the real files in a temporary folder, and a listener restart is a new book and
/// a new Press recovering from those files, as Listener.start does.
///
/// The listener actor itself is not driven here: its loop cannot be stepped deterministically
/// (spawned verify and judge tasks race the tick loop), which is why the deterministic L01 to
/// L04 schedules stay in ListenerTests. The watchdog likewise has no seam into an event-driven
/// run; it is covered with the listener loop it watches.
private struct SimRng: Sendable {
    var state: UInt64

    init(seed: UInt64) { state = seed &* 2_654_435_761 &+ 97 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
}

private struct SimFault: Error { var message: String }

private final class SimSession: SessionState, @unchecked Sendable {
    private let value: Locked<SessionStatus>

    init(_ initial: SessionStatus) { value = Locked(initial) }

    func status() -> SessionStatus { value.value }

    func set(_ status: SessionStatus) { value.update { $0 = status } }
}

private final class SimRules: RulesSource, @unchecked Sendable {
    struct State: Sendable {
        var rules: [LuLuRule] = []
        var throwNext = 0
    }

    let state = Locked(State())

    func rules() throws -> [LuLuRule] {
        let fail = state.update { state -> Bool in
            if state.throwNext > 0 {
                state.throwNext -= 1
                return true
            }
            return false
        }
        if fail { throw SimFault(message: "sim rules unreadable") }
        return state.value.rules
    }

    func append(_ rule: LuLuRule) { state.update { $0.rules.append(rule) } }

    func remove(uuids: Set<String>) { state.update { $0.rules.removeAll { uuids.contains($0.uuid) } } }

    func snapshot() -> [LuLuRule] { state.value.rules }
}

private final class SimJudge: Judge, @unchecked Sendable {
    struct State: Sendable {
        var scoresByHost: [String: Scores] = [:]
        var failNext = 0
        var droppedNext = 0
        var asked: [[JudgeQuery]] = []
    }

    let state = Locked(State())

    func judge(_ queries: [JudgeQuery]) async -> [JudgeOutcome] {
        state.update { $0.asked.append(queries) }
        if state.update({ state -> Bool in
            if state.failNext > 0 {
                state.failNext -= 1
                return true
            }
            return false
        }) {
            return queries.map { _ in .failed("sim judge failure") }
        }
        if state.update({ state -> Bool in
            if state.droppedNext > 0 {
                state.droppedNext -= 1
                return true
            }
            return false
        }) {
            return queries.map { _ in .dropped("sim judge dropped") }
        }
        let byHost = state.value.scoresByHost
        let allowed = Scores(telemetry: 0.05, forbidden: 0.05, expected: 0.9, known: 0.95)
        return queries.map { .scores(byHost[$0.host] ?? allowed) }
    }
}

private final class SimResolver: NameResolver, @unchecked Sendable {
    let state = Locked<[String: [IPAddress]]>([:])

    func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        state.value[name].map(LookupOutcome.addresses) ?? .failed("no such name")
    }
}

private final class SimVerifier: ProgramVerifier, @unchecked Sendable {
    struct Proc: Sendable {
        var program: Program
        var identity: ProcessIdentity
        var stamp: FileStamp
        var exited = false
        /// The process belongs to another user: its start time cannot be compared with the
        /// moment the window was first seen (F11's first rule).
        var startUnreadable = false
        var failNext = 0
    }

    struct State: Sendable {
        var procs: [Int32: Proc] = [:]
        var flipSessionAfterVerify = false
        var flipFiredCount = 0
    }

    let state = Locked(State())
    private let session: SimSession

    init(session: SimSession) { self.session = session }

    private static func abstime(_ identity: ProcessIdentity) -> UInt64 {
        identity.startSeconds &* 1_000_000_000 &+ identity.startMicroseconds &* 1000
    }

    func verify(_ request: VerificationRequest) async -> VerificationOutcome {
        var flipped = false
        let outcome: VerificationOutcome = state.update { state in
            defer {
                if state.flipSessionAfterVerify {
                    state.flipSessionAfterVerify = false
                    state.flipFiredCount += 1
                    flipped = true
                }
            }
            guard var proc = state.procs[request.pid] else {
                return .unverified("unknown process", process: nil)
            }
            if proc.exited {
                return .unverified("the program has ended", process: nil)
            }
            if proc.failNext > 0 {
                proc.failNext -= 1
                state.procs[request.pid] = proc
                return .unverified("sim check failed", process: proc.identity)
            }
            if !proc.startUnreadable, Self.abstime(proc.identity) > request.windowFirstSeen {
                return .startedAfterAlert(proc.identity)
            }
            if proc.program.path != request.path {
                return .unverified("path mismatch", process: proc.identity)
            }
            return .verified(
                VerifiedProgram(program: proc.program, process: proc.identity, file: proc.stamp))
        }
        if flipped { session.set(.locked) }
        return outcome
    }

    func isUnchanged(_ program: VerifiedProgram) -> Bool {
        guard let proc = state.value.procs[program.process.pid], !proc.exited else { return false }
        return proc.identity == program.process && proc.stamp == program.file
            && proc.program.path == program.program.path
    }

    func hasExited(pid: Int32) -> Bool { state.value.procs[pid]?.exited ?? false }
}

/// The window driver as the real one behaves: a successful scope or duration change is read back
/// in the next reading, and a landed press saves its rule and closes the window. Every change a
/// press or the book asks for is checked against the live gate (session, switch, stop file,
/// permission, journal intent) at the moment it is asked; a violation is recorded here and the
/// harness asserts none happened (section A, I1 and I7).
private final class SimDriver: WindowDriver, @unchecked Sendable {
    enum Mode: Sendable { case landed, errorSaved, errorNoRule, landedNoRule, conflictSave, closeStay }
    enum SelectMode: Sendable { case normal, menuStuck, refused }
    enum DurationMode: Sendable { case normal, refused, menuStuck }

    struct Win: Sendable {
        var snapshot: AlertSnapshot
        var collapsed: Bool
        var visible: Bool
        var removed = false
    }

    struct Performed: Sendable {
        var alert: AlertID
        var action: RuleAction
        var scope: RuleScope
        var duration: RuleDuration
        var exitedAtPress: Bool
        var operation: String?
        var savedRuleUUID: String?
        /// Rules already saved before this press that LuLu may answer with instead of a new
        /// one: identical to the intended rule and created within the window of spec-live
        /// §7.1 (2 minutes before to 10 minutes after the press).
        var identicalEligible: Set<String>
        var scopeChangedDuringPress: Bool
    }

    enum Change: Hashable, Sendable {
        case openDetails(WindowToken)
        case selectRemoteEndpoint(WindowToken)
        case setDuration(RuleDuration, WindowToken)
        case putBack(ShownDuration, WindowToken)
        case press(RuleAction, WindowToken)
    }

    struct State: Sendable {
        var lulu = ProcessIdentity(pid: 501, startSeconds: 10, startMicroseconds: 0)
        var windows: [UInt64: Win] = [:]
        var order: [UInt64] = []
        var programsByPID: [Int32: Program] = [:]
        var changes: [Change] = []
        var performed: [Performed] = []
        var violations: [String] = []
        var durations: [UInt64: RuleDuration] = [:]
        var activity: [UInt64: OwnerActivity] = [:]
        var unreadableUntilTick: [UInt64: Int] = [:]
        var controlsDisabled: Set<UInt64> = []
        var emptyUntilTick = -1
        var partialUntilTick = -1
        var permittedUntilTick = -1
        var pressActive = false
        var scopeChangedDuringPress = false
        var nextMode: Mode = .landed
        var modeForWindow: [UInt64: Mode] = [:]
        var nextSelectMode: SelectMode = .normal
        var nextDurationMode: DurationMode = .normal
        var nextOpenRefused = 0
        var savedCounter = 0
    }

    let state = Locked(State())
    let tickNow = Locked(0)
    private let clock: FakeClock
    private let ledger: any LedgerStore
    private let journal: any Journal
    private let session: SimSession
    private let rules: SimRules
    private let verifier: SimVerifier

    init(
        clock: FakeClock, ledger: any LedgerStore, journal: any Journal, session: SimSession,
        rules: SimRules, verifier: SimVerifier
    ) {
        self.clock = clock
        self.ledger = ledger
        self.journal = journal
        self.session = session
        self.rules = rules
        self.verifier = verifier
    }

    private func permitted() -> Bool { tickNow.value > state.value.permittedUntilTick }

    func isPermitted() -> Bool { permitted() }

    func requestPermission() {}

    func list() -> Result<WindowList, WindowsUnavailable> {
        let state = state.value
        let tick = tickNow.value
        guard permitted() else { return .failure(.noPermission) }
        let present = state.order.compactMap { state.windows[$0] }.filter { !$0.removed }
        let onScreen = !present.isEmpty
        if tick <= state.emptyUntilTick {
            return .success(
                WindowList(
                    lulu: state.lulu, windows: [], complete: true, alertOnScreen: onScreen,
                    listedAt: clock.uptimeTicks))
        }
        var tokens = present.filter(\.visible).map(\.snapshot.id.window)
        var complete = true
        if tick <= state.partialUntilTick {
            complete = false
            tokens = tokens.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        }
        return .success(
            WindowList(
                lulu: state.lulu, windows: tokens, complete: complete, alertOnScreen: onScreen,
                listedAt: clock.uptimeTicks))
    }

    func read(_ window: WindowToken) -> WindowRead {
        let state = state.value
        guard let win = state.windows[window.number], !win.removed, win.snapshot.id.window == window
        else { return .invalid }
        if tickNow.value <= (state.unreadableUntilTick[window.number] ?? -1) {
            return .reading(.unreadable(window, "sim unreadable"))
        }
        if win.collapsed {
            return .reading(
                .collapsed(window, name: win.snapshot.name, endpoint: win.snapshot.endpoint.shown))
        }
        return .reading(.full(win.snapshot))
    }

    func isUnchanged(lulu: ProcessIdentity) -> Bool { state.value.lulu == lulu }

    func ownerActivity(_ window: WindowToken) -> OwnerActivity? { state.value.activity[window.number] }

    private func gateProblems(_ what: String) -> [String] {
        var problems: [String] = []
        if session.status() != .usable { problems.append("\(what) while locked") }
        if (try? ledger.isOn()) != true { problems.append("\(what) while switched off") }
        do {
            if try journal.stopRecord() != nil { problems.append("\(what) while stopped") }
        } catch {
            problems.append("\(what) while the stop file is unreadable")
        }
        if !permitted() { problems.append("\(what) without permission") }
        return problems
    }

    private func recordViolations(_ problems: [String], _ what: String, _ window: WindowToken) {
        guard !problems.isEmpty else { return }
        state.update {
            $0.violations.append(
                contentsOf: problems.map { "\($0) (\(what) window \(window.number) tick \(tickNow.value))" })
        }
    }

    func openDetails(_ window: WindowToken) -> ControlResult {
        // The book asks on its last polled session and permission; the driver itself refuses
        // while locked or unpermitted, changing nothing. A press, by contrast, is rechecked
        // live by Press before AXPress, so its gate problems are recorded as violations.
        if let problem = gateProblems("openDetails").first {
            state.update { $0.changes.append(.openDetails(window)) }
            return .refused(problem)
        }
        let prepared: ControlResult = state.update { state in
            state.changes.append(.openDetails(window))
            guard var win = state.windows[window.number], !win.removed else {
                return .refused("no such window")
            }
            if state.nextOpenRefused > 0 {
                state.nextOpenRefused -= 1
                return .refused("sim triangle refused")
            }
            if let activity = state.activity[window.number] { return .held(activity) }
            win.collapsed = false
            state.windows[window.number] = win
            return .done
        }
        return prepared
    }

    func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
        recordViolations(gateProblems("selectScope"), "selectScope", window)
        return state.update { state in
            state.changes.append(.selectRemoteEndpoint(window))
            switch state.nextSelectMode {
            case .normal: break
            case .menuStuck:
                state.nextSelectMode = .normal
                return .menuStuck
            case .refused:
                state.nextSelectMode = .normal
                return .refused("sim scope refused")
            }
            guard var win = state.windows[window.number], !win.removed else {
                return .refused("no such window")
            }
            win.snapshot.scope = .remoteEndpoint
            state.windows[window.number] = win
            if state.pressActive { state.scopeChangedDuringPress = true }
            return .done
        }
    }

    func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
        recordViolations(gateProblems("setDuration"), "setDuration", window)
        return state.update { state in
            state.changes.append(.setDuration(duration, window))
            switch state.nextDurationMode {
            case .normal: break
            case .menuStuck:
                state.nextDurationMode = .normal
                return .menuStuck
            case .refused:
                state.nextDurationMode = .normal
                return .refused("sim duration refused")
            }
            guard var win = state.windows[window.number], !win.removed else {
                return .refused("no such window")
            }
            if state.controlsDisabled.contains(window.number), duration != .once {
                return .refused("the control is disabled")
            }
            state.durations[window.number] = duration
            win.snapshot.duration = Self.shown(duration)
            state.windows[window.number] = win
            return .done
        }
    }

    func putBack(
        _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
    ) -> ControlResult {
        state.update { $0.changes.append(.putBack(original, window)) }
        return state.update { state in
            guard var win = state.windows[window.number], !win.removed,
                win.snapshot.duration == Self.shown(ours)
            else { return .changed("the value is no longer Coral's") }
            win.snapshot.duration = original
            state.windows[window.number] = win
            state.durations[window.number] = nil
            return .done
        }
    }

    func press(_ action: RuleAction, in window: WindowToken) -> PressAttempt {
        var problems = gateProblems("press")
        if !state.value.pressActive { problems.append("press while no press is executing") }
        let intent: PressIntent?
        do { intent = try journal.load().intent } catch { intent = nil }
        if intent == nil { problems.append("press without a journal intent") }
        recordViolations(problems, "press", window)

        let snapshot = state.value.windows[window.number]?.snapshot
        guard let snapshot else { return .performed(error: "no such window") }
        let duration = state.value.durations[window.number] ?? Self.duration(of: snapshot.duration)
        let exited = verifier.hasExited(pid: snapshot.pid)
        let mode: Mode = state.update { state in
            state.changes.append(.press(action, window))
            if let own = state.modeForWindow[window.number] {
                state.modeForWindow[window.number] = nil
                return own
            }
            let armed = state.nextMode
            state.nextMode = .landed
            return armed
        }

        let program =
            state.value.programsByPID[snapshot.pid]
            ?? Program(key: snapshot.path, path: snapshot.path, name: snapshot.name, signer: .unsigned)
        let pressWall = Int(clock.date.timeIntervalSince1970)
        let identicalEligible = Set(
            rules.snapshot().filter { rule in
                rule.path == snapshot.path && rule.key == program.key
                    && rule.host == snapshot.endpoint.shown
                    && rule.port == String(snapshot.endpoint.port) && rule.action == action
                    && rule.scope == 1 && !rule.disabled && rule.matchType == .exact && rule.pid == nil
                    && (pressWall - 120...pressWall + 600).contains(rule.created)
            }.map(\.uuid))

        var savedUUID: String?
        let removesWindow: Bool
        switch mode {
        case .landed, .errorSaved:
            removesWindow = true
            if duration != .once {
                savedUUID = saveRule(snapshot, action: action, duration: duration, host: nil)
            }
        case .landedNoRule:
            removesWindow = true
        case .conflictSave:
            removesWindow = true
            savedUUID = saveRule(snapshot, action: action, duration: duration, host: "*")
        case .errorNoRule, .closeStay:
            removesWindow = false
        }
        state.update { state in
            if removesWindow, var win = state.windows[window.number] {
                win.removed = true
                state.windows[window.number] = win
            }
            state.performed.append(
                Performed(
                    alert: snapshot.id, action: action, scope: snapshot.scope, duration: duration,
                    exitedAtPress: exited, operation: intent?.operation, savedRuleUUID: savedUUID,
                    identicalEligible: identicalEligible,
                    scopeChangedDuringPress: state.scopeChangedDuringPress))
        }
        switch mode {
        case .errorSaved, .errorNoRule:
            return .performed(error: "sim press error")
        default:
            return .performed(error: nil)
        }
    }

    private func saveRule(
        _ snapshot: AlertSnapshot, action: RuleAction, duration: RuleDuration, host: String?
    ) -> String {
        let program =
            state.value.programsByPID[snapshot.pid]
            ?? Program(key: snapshot.path, path: snapshot.path, name: snapshot.name, signer: .unsigned)
        let next = state.update { count in
            count.savedCounter += 1
            return count.savedCounter
        }
        let created = Int(clock.date.timeIntervalSince1970)
        let expiration: Int? =
            switch duration {
            case .always, .once: nil
            case .hours(let hours): created + hours * 3600
            }
        let rule = LuLuRule(
            uuid: "sim-saved-\(next)", key: program.key, path: program.path, name: program.name,
            signer: program.signer, host: host ?? snapshot.endpoint.shown,
            port: String(snapshot.endpoint.port), action: action, kind: 3, matchType: .exact,
            disabled: false, created: created, scope: 1, expiration: expiration, pid: nil,
            temporary: duration != .always)
        rules.append(rule)
        return rule.uuid
    }

    private static func shown(_ duration: RuleDuration) -> ShownDuration {
        switch duration {
        case .always: return .always
        case .once: return .once
        case .hours(let hours): return .expires(hours: hours, minutes: 0)
        }
    }

    private static func duration(of shown: ShownDuration) -> RuleDuration {
        switch shown {
        case .always: return .always
        case .once, .processLifetime: return .once
        case .expires(let hours, _): return .hours(hours ?? 0)
        }
    }
}

private enum SimKind {
    case policyAllow, policyBlock, judgeAllow, judgeBlock, judgeLeave, bareIP, noEndpoint, ended
    case identity, oldRule
}

private struct SimSpec {
    var number: UInt64
    var pid: Int32
    var kind: SimKind
    var host: String
    var port: UInt16
    var devProgram: Bool
    var deathTick: Int?
}

private enum SimPending {
    case verify(Ticket, VerificationOutcome)
    case judge(Ticket, [JudgeOutcome])
    case lookUp(Ticket, NameResult)
}

/// One seeded run. Mirrors the listener's event and effect handling (pollExternal, the effect
/// execution of Listener.execute, the record and recovery logging) over the real book, press,
/// decide step, journal file and ledger file.
private final class SimRun: @unchecked Sendable {
    let seed: UInt64
    var rng: SimRng
    let clock = FakeClock()
    let folder: TemporaryFolder
    let paths: CoralPaths
    let ledger: Ledger
    let ownerLedger: Ledger
    let journalFile: JournalFile
    let decisionLog: DecisionLog
    let session = SimSession(.usable)
    let rules = SimRules()
    let judge = SimJudge()
    let resolver = SimResolver()
    let verifier: SimVerifier
    let driver: SimDriver
    let policyBox: Locked<(Int, Data?)>
    var policyStore = PolicyStore(home: "/Users/ada")
    var policyLoadedVersion = -1
    var press: Press!
    var book = AlertBook()
    var now = Instant(.seconds(0))
    var tickIndex = 0
    var seq = 0
    let opCounter = Locked(0)
    let home = "/Users/ada"
    let environment: [String: String] = [:]

    // Mirrors of what the book has been told, for the section A gate assertions.
    var sessionMirror: SessionStatus = .locked
    var switchMirror = false
    var permittedMirror = false
    var journalLoadedMirror = false
    var journalDamagedMirror = false
    var lastDeliveredStop: String?
    var cachedStopReason: String?
    var lastDeliveredPolicy: PolicyStatus?
    var lastDeliveredRevision: Int64?
    var ledgerOnLive = true

    var effectsQueue: [Effect] = []
    var pending: [(due: Int, seq: Int, kind: SimPending)] = []
    var pendingPress: (order: PressOrder, due: Int)?
    var outstandingPress: PressOrder?
    var firstPressDelayUsed = false
    var recordsHistory: [AlertRecord] = []
    var cbaCounts: [AlertID: Int] = [:]
    var activeWatches: Set<String> = []
    var savedIDsCache: Set<String>?
    var violationsChecked = 0
    var recoveredCompleted: [RecoveredPress] = []
    var killedOps: Set<String> = []
    /// The first identity each alert verified under in this book incarnation, and the alerts
    /// whose verified identity later changed (F12). Reset with the book on a restart.
    var verifiedIdentityByAlert: [AlertID: ProcessIdentity] = [:]
    var changedAlertIDs: Set<AlertID> = []

    var specs: [SimSpec] = []
    var kindByNumber: [UInt64: SimKind] = [:]
    var identityPID: Int32 = 0
    var oldRuleNumber: UInt64 = 0
    var identityJudgeDelayed = false
    var judgeDelayNext: Int?
    var verifyDelayForPID: [Int32: Int] = [:]

    // Fault episode state.
    var structuralLockFrom = 0
    var structuralLockUntil = 0
    var randomLockUntil = 0
    var lockFlipUntilTick = 0
    var switchOffUntil = 0
    var policyBrokenUntil = 0
    var flipFrom = -1
    var flipUntil = -1
    var pressModeArmUntil = -1
    var activityUntil: [UInt64: Int] = [:]
    var detailsClosedUntil: [UInt64: Int] = [:]
    var watchRulePending: [(tick: Int, path: String)] = []
    var faultRuleUUIDs: Set<String> = []
    var restartTicks: [Int] = []
    var luluRestartTick = 0
    var luluRestartDone = false
    var lockFlipDone = false
    var fingerprintFaultDone = false
    var fingerprintFaultTick = -1
    var fingerprintFaultWindow: UInt64 = 0
    var killsDone = 0
    var ownerFaultDone = false
    var quietSetupDone = false

    static func policyText(statement: String) -> Data {
        Data(
            """
            statement = "\(statement)"
            on_undecided = "leave"

            [judge]
            omp = "/opt/tools/bin/omp"
            model = "@judge"
            timeout_seconds = 20

            [cutoffs]
            block_telemetry = 0.80
            block_forbidden = 0.70
            allow_telemetry_max = 0.10
            allow_forbidden_max = 0.25
            allow_expected_min = 0.75
            allow_known_min = 0.90

            [[allow]]
            reason = "the invented tools may reach the example hosts"
            programs = ["/opt/invented/*"]
            hosts = ["example.com", "198.51.100.0/24"]

            [[block]]
            reason = "the owner refuses the blocked site"
            programs = ["/opt/invented/*"]
            hosts = ["blocked.example"]
            """.utf8)
    }

    static var policyA: Data { policyText(statement: "Allow the invented tools to reach the example hosts.") }
    static var policyB: Data { policyText(statement: "Let the invented tools reach the example hosts.") }
    static var policyBroken: Data { Data("this is not [ valid toml".utf8) }

    static let toolProgram = Program(
        key: "/opt/invented/tool", path: "/opt/invented/tool", name: "tool", signer: .unsigned)
    static let devProgram = Program(
        key: "com.example.tool:Developer ID Application: Example (TEAM123456)",
        path: "/opt/invented/devtool", name: "devtool",
        signer: .developer("Developer ID Application: Example (TEAM123456)"))

    init(seed: UInt64) throws {
        self.seed = seed
        rng = SimRng(seed: seed)
        folder = try TemporaryFolder()
        paths = CoralPaths(home: folder.url)
        ledger = try Ledger(paths.database)
        try ledger.setOn(true)
        ownerLedger = try Ledger(paths.database)
        journalFile = JournalFile(paths: paths)
        decisionLog = DecisionLog(url: paths.decisionLog)
        verifier = SimVerifier(session: session)
        driver = SimDriver(
            clock: clock, ledger: ledger, journal: journalFile, session: session, rules: rules,
            verifier: verifier)
        policyBox = Locked((0, Self.policyA))
        buildWorld()
        press = makePress()
    }

    private func program(for spec: SimSpec) -> Program {
        spec.devProgram ? Self.devProgram : Self.toolProgram
    }

    private func buildWorld() {
        let count = 16 + rng.below(20)
        var specs: [SimSpec] = []
        func add(_ kind: SimKind, pid: Int32, host: String, port: UInt16, dev: Bool) {
            let number = UInt64(specs.count + 1)
            specs.append(
                SimSpec(
                    number: number, pid: pid, kind: kind, host: host, port: port, devProgram: dev,
                    deathTick: nil))
        }
        // Designated alerts first, so all of them are visible from the start.
        add(.identity, pid: 6101, host: "checker.example", port: 443, dev: true)
        add(.oldRule, pid: 6102, host: "example.com", port: 443, dev: false)
        add(.judgeAllow, pid: 6103, host: "news.example", port: 443, dev: true)
        add(.judgeAllow, pid: 6103, host: "news.example", port: 443, dev: true)
        add(.policyAllow, pid: 6104, host: "example.com", port: 443, dev: false)
        add(.policyAllow, pid: 6104, host: "example.com", port: 443, dev: false)
        while specs.count < count {
            let pid = Int32(6200 + specs.count * 7)
            let roll = rng.below(100)
            switch roll {
            case 0..<28: add(.policyAllow, pid: pid, host: "example.com", port: 443, dev: false)
            case 28..<40: add(.policyBlock, pid: pid, host: "blocked.example", port: 443, dev: false)
            case 40..<58: add(.judgeAllow, pid: pid, host: "news.example", port: 443, dev: true)
            case 58..<66: add(.judgeBlock, pid: pid, host: "telemetry.example", port: 443, dev: true)
            case 66..<76: add(.judgeLeave, pid: pid, host: "maybe.example", port: 443, dev: false)
            case 76..<84: add(.bareIP, pid: pid, host: "198.51.100.7", port: 443, dev: false)
            case 84..<89: add(.noEndpoint, pid: pid, host: "unknown", port: 443, dev: false)
            default:
                add(.ended, pid: pid, host: "example.com", port: 443, dev: false)
                specs[specs.count - 1].deathTick = 30 + rng.below(180)
            }
        }
        self.specs = specs
        identityPID = specs[0].pid
        oldRuleNumber = specs[1].number
        for spec in specs { kindByNumber[spec.number] = spec.kind }

        let addressByHost: [String: String?] = [
            "example.com": "192.0.2.10", "blocked.example": "192.0.2.20",
            "news.example": "192.0.2.30", "telemetry.example": "192.0.2.40",
            "maybe.example": "192.0.2.50", "checker.example": "192.0.2.60",
            "198.51.100.7": "198.51.100.7", "unknown": nil,
        ]
        driver.state.update { state in
            for spec in specs {
                let program = program(for: spec)
                state.programsByPID[spec.pid] = program
                let address = addressByHost[spec.host] ?? nil
                let endpoint = Endpoint(
                    shown: spec.host, address: address, port: spec.port, transport: "TCP")
                let stamp = "09:00:\(spec.pid % 60)"
                let fingerprint = AlertID.fingerprint(
                    pid: spec.pid, path: program.path, endpoint: endpoint, timeStamp: stamp)
                let window = WindowToken(lulu: state.lulu, number: spec.number)
                let snapshot = AlertSnapshot(
                    id: AlertID(window: window, fingerprint: fingerprint), pid: spec.pid,
                    name: program.name, path: program.path, args: "", timeStamp: stamp,
                    endpoint: endpoint, scope: .process, duration: .always)
                state.windows[spec.number] = SimDriver.Win(
                    snapshot: snapshot, collapsed: false, visible: spec.number <= 8)
                state.order.append(spec.number)
            }
        }
        for spec in specs where verifier.state.value.procs[spec.pid] == nil {
            let program = program(for: spec)
            verifier.state.update {
                $0.procs[spec.pid] = SimVerifier.Proc(
                    program: program,
                    identity: ProcessIdentity(pid: spec.pid, startSeconds: 0, startMicroseconds: 0),
                    stamp: FileStamp(device: 1, inode: 2, size: 3, modified: 4, changed: 5))
            }
        }
        // Some alerts start with closed details.
        for spec in specs where rng.chance(25) {
            driver.state.update { $0.windows[spec.number]?.collapsed = true }
        }
        // Judge answers differ by host.
        judge.state.update {
            $0.scoresByHost["telemetry.example"] = Scores(
                telemetry: 0.95, forbidden: 0.1, expected: 0.1, known: 0.1)
            $0.scoresByHost["maybe.example"] = Scores(
                telemetry: 0.5, forbidden: 0.5, expected: 0.5, known: 0.5)
        }
        resolver.state.update {
            $0["example.com"] = [IPAddress("192.0.2.10")!]
            $0["blocked.example"] = [IPAddress("192.0.2.20")!]
        }
        // An identical rule LuLu saved three days ago for the old-rule alert's connection.
        let oldRule = LuLuRule(
            uuid: "sim-old-identical", key: Self.toolProgram.key, path: Self.toolProgram.path,
            name: "tool", signer: .unsigned, host: "example.com", port: "443", action: .allow,
            kind: 3, matchType: .exact, disabled: false,
            created: Int(clock.date.timeIntervalSince1970) - 3 * 86_400, scope: 1, expiration: nil,
            pid: nil, temporary: false)
        rules.append(oldRule)
        driver.state.update { $0.modeForWindow[oldRuleNumber] = .landedNoRule }

        structuralLockFrom = 70 + rng.below(30)
        structuralLockUntil = structuralLockFrom + 16
        restartTicks = [40 + rng.below(60), 130 + rng.below(80)].sorted()
        luluRestartTick = 90 + rng.below(120)
    }

    private func makePress() -> Press {
        Press(
            windows: driver, verifier: verifier, rules: rules, ledger: ledger, journal: journalFile,
            session: session, clock: clock, wall: clock.wall,
            policyStatus: { [weak self] in
                self?.policyStore.status ?? PolicyStatus(fingerprint: "")
            },
            makeOperation: { [opCounter] in
                opCounter.update {
                    $0 += 1
                    return "sim-op-\($0)"
                }
            },
            pid: 4242)
    }

    private func stopReasonFromFile() -> String? {
        do { return try journalFile.stopRecord()?.reason } catch { return nil }
    }

    // MARK: - Book delivery, mirrors, effect assertions

    private func applyMirror(_ event: Event) {
        switch event {
        case .session(let status): sessionMirror = status
        case .switchChanged(let on): switchMirror = on
        case .stopChanged(let reason): lastDeliveredStop = reason
        case .policyChanged(let status): lastDeliveredPolicy = status
        case .ownerDecisionsChanged(let revision): lastDeliveredRevision = revision
        case .journalLoaded: journalLoadedMirror = true
        case .journalDamaged: journalDamagedMirror = true
        case .windowsListed(let result):
            switch result {
            case .success: permittedMirror = true
            case .failure(.noPermission): permittedMirror = false
            case .failure: break
            }
        default: break
        }
    }

    /// The book's mayChangeWindows, on what it has been told.
    private func mayChangeOK() -> Bool {
        sessionMirror == .usable && switchMirror && permittedMirror && lastDeliveredStop == nil
            && journalLoadedMirror && !journalDamagedMirror
    }

    private func gateOK() -> Bool {
        mayChangeOK()
            && (lastDeliveredPolicy?.problem == nil) && !(lastDeliveredPolicy?.fingerprint.isEmpty ?? true)
    }

    private func performedCount(_ alert: AlertID) -> Int {
        driver.state.value.performed.count { $0.alert == alert }
    }

    private func performedCount(operation: String) -> Int {
        driver.state.value.performed.count { $0.operation == operation }
    }

    private func assertEffects(_ effects: [Effect]) {
        for effect in effects {
            switch effect {
            case .press(let order):
                #expect(
                    gateOK(),
                    "seed \(seed) tick \(tickIndex): press behind a closed gate")
                #expect(
                    outstandingPress == nil,
                    "seed \(seed) tick \(tickIndex): second press while one is unconfirmed")
                outstandingPress = order
            case .openDetails:
                #expect(
                    mayChangeOK(),
                    "seed \(seed) tick \(tickIndex): openDetails behind a closed gate")
                #expect(
                    outstandingPress == nil,
                    "seed \(seed) tick \(tickIndex): openDetails while a press is unconfirmed")
            case .listWindows, .readWindow:
                #expect(
                    sessionMirror == .usable,
                    "seed \(seed) tick \(tickIndex): window read while locked")
                #expect(
                    journalLoadedMirror || journalDamagedMirror,
                    "seed \(seed) tick \(tickIndex): window read before the journal")
            case .record(let record):
                recordsHistory.append(record)
                assertRecord(record)
            default:
                break
            }
        }
    }

    private func assertRecord(_ record: AlertRecord) {
        switch record.outcome {
        case .pressed:
            #expect(
                performedCount(record.alert) >= 1,
                "seed \(seed): allow/block record without a press for \(record.alert)")
            #expect(
                !changedAlertIDs.contains(record.alert),
                "seed \(seed): alert pressed after its process identity changed (F12)")
            if let saved = record.savedRuleID, !saved.isEmpty {
                let performed = driver.state.value.performed
                let savedUUIDs = Set(performed.compactMap(\.savedRuleUUID))
                let eligible = performed.filter { $0.alert == record.alert }
                    .reduce(into: Set<String>()) { $0.formUnion($1.identicalEligible) }
                #expect(
                    savedUUIDs.contains(saved) || eligible.contains(saved),
                    "seed \(seed): confirmed by rule \(saved) no press saved or legitimately answered with")
            } else {
                #expect(
                    record.decision?.duration == .once,
                    "seed \(seed): empty saved rule for a non-Once press")
            }
        case .closedEnded, .unconfirmed, .conflict:
            if let operation = record.operation {
                #expect(
                    performedCount(operation: operation) >= 1,
                    "seed \(seed): press outcome record without a performed press (\(operation))")
            }
        case .closedBeforeAnswered:
            cbaCounts[record.alert, default: 0] += 1
            #expect(
                cbaCounts[record.alert] == 1,
                "seed \(seed): second closed_before_answered for \(record.alert)")
            #expect(
                performedCount(record.alert) == 0,
                "seed \(seed): closed_before_answered for an alert Coral pressed")
        case .wouldPress, .left:
            break
        }
    }

    private func deliver(_ event: Event) {
        if case .pressFinished(let report) = event {
            if let outstanding = outstandingPress {
                #expect(
                    outstanding.ticket == report.ticket,
                    "seed \(seed): press report for a press that is not out")
            }
            outstandingPress = nil
