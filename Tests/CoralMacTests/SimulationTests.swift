import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

/// The simulation of docs/test-cases-live.md E: 200 fixed seeds of fault injection over the finished
/// AlertBook, Press, Decide, journal and ledger seams. The book is driven event by event exactly
/// as the listener drives it (same pollExternal, same effect execution), but synchronously: a
/// verify, judge or lookup answer is computed when the book asks and delivered a seeded number
/// of ticks later, and a press order is executed by the real Press after a seeded delay.
/// Book time only moves in half-second ticks. The fake clock also moves by exactly what Press
/// sleeps while it confirms, and by nothing that depends on how tasks are scheduled, so a seed
/// gives the same run on any machine. The journal and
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

    func prepare() async {}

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
            // Zero asks for no first-seen check, as the real verifier reads it.
            if request.windowFirstSeen > 0, !proc.startUnreadable,
                Self.abstime(proc.identity) > request.windowFirstSeen
            {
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
        /// Windows whose duration control refuses every press while the faults last.
        var controlsStuck: Set<UInt64> = []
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
        var snapshot = win.snapshot
        if state.controlsDisabled.contains(window.number) { snapshot.disabled = [.always, .expires] }
        return .reading(.full(snapshot))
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
            if state.controlsStuck.contains(window.number) {
                return .refused("sim duration stays refused")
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

    func press(
        _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
    ) -> PressAttempt {
        var problems = gateProblems("press")
        if !state.value.pressActive { problems.append("press while no press is executing") }
        let intent: PressIntent?
        do { intent = try journal.load().intent } catch { intent = nil }
        if intent == nil { problems.append("press without a journal intent") }
        recordViolations(problems, "press", window)
        if let why = refusal() { return .changed(why) }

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

/// The deliberate mistakes, each put between the product and the simulated world by wrapping a
/// driver or a fake, or by handing Press another lock file. The product has no switch for any of them.
enum SimMistake: String, CaseIterable, Sendable {
    case lastGuardSkipped, oldIdentityReused, emptyListTakenAsGone, unconfirmedSlotFreed
    case oldRuleAccepted, pressedTwice, userLockIgnored

    /// What the run must say when the mistake is in place.
    var caughtBy: String {
        switch self {
        case .lastGuardSkipped: "press while locked"
        case .oldIdentityReused: "pressed for another process"
        case .emptyListTakenAsGone: "finished while its window is still there"
        case .unconfirmedSlotFreed: "unproven press did not stop Coral"
        case .oldRuleAccepted: "no press saved or legitimately answered with"
        case .pressedTwice: "two presses on one alert"
        case .userLockIgnored: "another installation pressed at the same time"
        }
    }
}

/// Press's last guard reads a good world: from the second program check until the report, the lock,
/// the stop file, the pointer and the driver's own last refusal say nothing.
private final class BlindGuard: Sendable {
    let active = Locked(false)
}

private struct SimPressWindows: WindowDriver {
    let inner: SimDriver
    let mistake: SimMistake?
    let blind: BlindGuard

    func isPermitted() -> Bool { inner.isPermitted() }
    func requestPermission() {}
    func list() -> Result<WindowList, WindowsUnavailable> { inner.list() }
    func read(_ window: WindowToken) -> WindowRead { inner.read(window) }
    func isUnchanged(lulu: ProcessIdentity) -> Bool { inner.isUnchanged(lulu: lulu) }
    func ownerActivity(_ window: WindowToken) -> OwnerActivity? {
        blind.active.value ? nil : inner.ownerActivity(window)
    }
    func openDetails(_ window: WindowToken) -> ControlResult { inner.openDetails(window) }
    func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
        inner.selectRemoteEndpoint(window)
    }
    func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
        inner.setDuration(duration, in: window)
    }
    func putBack(
        _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
    ) -> ControlResult {
        inner.putBack(original, ifStill: ours, in: window)
    }
    func press(
        _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
    ) -> PressAttempt {
        let attempt = inner.press(
            action, in: window, unless: mistake == .lastGuardSkipped ? { nil } : refusal)
        if mistake == .pressedTwice, case .performed = attempt {
            _ = inner.press(action, in: window, unless: refusal)
        }
        return attempt
    }
}

private struct SimPressSession: SessionState {
    let inner: SimSession
    let blind: BlindGuard

    func status() -> SessionStatus { blind.active.value ? .usable : inner.status() }
}

private struct SimPressJournal: Journal {
    let inner: JournalFile
    let blind: BlindGuard

    func load() throws -> JournalState { try inner.load() }
    func save(_ journal: JournalState) throws { try inner.save(journal) }
    func stopRecord() throws -> StopRecord? { blind.active.value ? nil : try inner.stopRecord() }
    func saveStop(_ record: StopRecord) throws { try inner.saveStop(record) }
    func removeStop() throws { try inner.removeStop() }
}

/// The rules as Press sees them: a rule saved days ago passes for one saved just now.
private struct SimPressRules: RulesSource {
    let inner: SimRules
    let clock: FakeClock
    let mistake: SimMistake?

    func rules() throws -> [LuLuRule] {
        var rules = try inner.rules()
        if mistake == .oldRuleAccepted {
            for index in rules.indices where rules[index].uuid == "sim-old-identical" {
                rules[index].created = Int(clock.date.timeIntervalSince1970)
            }
        }
        return rules
    }
}

/// The program check, with the first answer for a process id kept for good when the mistake is in.
private final class SimIdentityCache: ProgramVerifier, Sendable {
    let inner: SimVerifier
    let mistake: SimMistake?
    let blind: BlindGuard
    private let kept = Locked<[Int32: VerifiedProgram]>([:])

    init(inner: SimVerifier, mistake: SimMistake?, blind: BlindGuard) {
        self.inner = inner
        self.mistake = mistake
        self.blind = blind
    }

    func verify(_ request: VerificationRequest) async -> VerificationOutcome {
        if mistake == .oldIdentityReused, let old = kept.value[request.pid] { return .verified(old) }
        let outcome = await inner.verify(request)
        if case .verified(let program) = outcome {
            kept.update { $0[request.pid] = program }
        }
        return outcome
    }

    func isUnchanged(_ program: VerifiedProgram) -> Bool {
        if mistake == .oldIdentityReused || blind.active.value { return true }
        return inner.isUnchanged(program)
    }

    func hasExited(pid: Int32) -> Bool { inner.hasExited(pid: pid) }
}

/// Press's own program check, after which its last guard goes blind when the mistake is in.
private struct SimPressVerifier: ProgramVerifier {
    let inner: SimIdentityCache
    let blind: BlindGuard
    /// Runs while this press holds the user's press lock, before its last guard.
    var duringCheck: (@Sendable () async -> Void)?

    func verify(_ request: VerificationRequest) async -> VerificationOutcome {
        await duringCheck?()
        let outcome = await inner.verify(request)
        if inner.mistake == .lastGuardSkipped { blind.active.update { $0 = true } }
        return outcome
    }
    func isUnchanged(_ program: VerifiedProgram) -> Bool { inner.isUnchanged(program) }
    func hasExited(pid: Int32) -> Bool { inner.hasExited(pid: pid) }
}

/// A listener killed while its press confirms: the next confirmation wait after the button landed
/// ends the press, and its report never reaches the book.
private final class SimKill: Sendable {
    /// Presses performed before the one that is to be killed; nil while none is.
    let armedAfter = Locked<Int?>(nil)
    let fired = Locked(false)
}

/// The clock as Press waits on it: a sleep moves the fake clock to its deadline and returns. No
/// other task has to run for a confirmation to go on, so scheduling cannot change what time it is.
private struct SimPressClock: MonotonicClock {
    let inner: FakeClock
    let driver: SimDriver
    let kill: SimKill

    var now: Instant { inner.now }
    var uptimeTicks: UInt64 { inner.uptimeTicks }

    func sleep(until deadline: Instant) async throws {
        if let before = kill.armedAfter.value, driver.state.value.performed.count > before {
            kill.fired.update { $0 = true }
            throw CancellationError()
        }
        inner.advance(by: inner.now.duration(to: deadline))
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
    let checks: SimIdentityCache
    let mistake: SimMistake?
    /// A second installation, with its own data folder, is offered every alert while the first
    /// one's press of it is out.
    let twoInstallations: Bool
    var orderOut: PressOrder?
    var turnedAway = 0
    let blind = BlindGuard()
    private let kill = SimKill()
    /// Who really held the process id when this book first verified the alert.
    var identityAtVerify: [AlertID: ProcessIdentity] = [:]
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
    /// What the world did, so that each deliberate left can be earned from it.
    var relaunchedPIDs: Set<Int32> = []
    var listenerStarts = 0
    /// Alerts a press refused for an owner rule that was in the world at that moment.
    var ownerRefusals: Set<AlertID> = []
    /// The first identity each alert verified under in this book incarnation, and the alerts
    /// whose verified identity later changed (F12). Reset with the book on a restart.
    var verifiedIdentityByAlert: [AlertID: ProcessIdentity] = [:]
    var changedAlertIDs: Set<AlertID> = []

    var specs: [SimSpec] = []
    var kindByNumber: [UInt64: SimKind] = [:]
    /// Windows the world spec designs to be left without a press: the judge unsure
    /// under leave, no endpoint, and the identity-change alert. Settlement asserts
    /// every other live verified alert was performed exactly once.
    var deliberatelyLeftNumbers: Set<UInt64> = []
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

    init(seed: UInt64, mistake: SimMistake? = nil, twoInstallations: Bool = false) throws {
        self.seed = seed
        self.mistake = mistake
        self.twoInstallations = twoInstallations || mistake == .userLockIgnored
        rng = SimRng(seed: seed)
        folder = try TemporaryFolder()
        paths = CoralPaths(home: folder.url)
        ledger = try Ledger(paths.database)
        try ledger.setOn(true)
        ownerLedger = try Ledger(paths.database)
        journalFile = JournalFile(paths: paths)
        decisionLog = DecisionLog(url: paths.decisionLog)
        verifier = SimVerifier(session: session)
        checks = SimIdentityCache(inner: verifier, mistake: mistake, blind: blind)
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
        deliberatelyLeftNumbers = Set(
            specs.filter { spec in
                switch spec.kind {
                case .judgeLeave, .noEndpoint, .identity: return true
                default: return false
                }
            }.map(\.number))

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
        var verifier = SimPressVerifier(inner: checks, blind: blind)
        if twoInstallations {
            verifier.duringCheck = { [weak self] in await self?.pressFromOtherInstallation() }
        }
        return Press(
            windows: SimPressWindows(inner: driver, mistake: mistake, blind: blind),
            verifier: verifier,
            rules: SimPressRules(inner: rules, clock: clock, mistake: mistake), ledger: ledger,
            journal: SimPressJournal(inner: journalFile, blind: blind),
            session: SimPressSession(inner: session, blind: blind),
            clock: SimPressClock(inner: clock, driver: driver, kill: kill), wall: clock.wall,
            policyData: { [weak self] in self?.policyBox.value.1 },
            policyHome: "/Users/ada",
            lockFile: folder.url.appending(path: "press.lock"),
            makeOperation: { [opCounter] in
                opCounter.update {
                    $0 += 1
                    return "sim-op-\($0)"
                }
            },
            pid: 4242)
    }

    private func pressFromOtherInstallation() async {
        guard let order = orderOut else { return }
        orderOut = nil
        let paths = CoralPaths(home: folder.url.appending(path: "other"))
        let lock = mistake == .userLockIgnored ? "other.lock" : "press.lock"
        do {
            let ledger = try Ledger(paths.database)
            try ledger.setOn(true)
            let other = Press(
                windows: driver, verifier: checks, rules: rules, ledger: ledger,
                journal: JournalFile(paths: paths), session: session,
                clock: SimPressClock(inner: clock, driver: driver, kill: kill), wall: clock.wall,
                policyData: { [weak self] in self?.policyBox.value.1 }, policyHome: "/Users/ada",
                lockFile: folder.url.appending(path: lock), pid: 4343)
            if await other.press(order).result == .notPressed(.busy) {
                turnedAway += 1
            } else {
                Issue.record("seed \(seed) tick \(tickIndex): another installation pressed at the same time")
            }
        } catch {
            Issue.record("seed \(seed): the other installation could not start: \(error)")
        }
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

    /// A left that excuses an alert from being pressed must have its cause in the world.
    private func assertLeftIsEarned(_ record: AlertRecord, _ reason: LeftReason) {
        let earned: Bool
        switch reason {
        case .processChanged:
            earned = record.snapshot.map { relaunchedPIDs.contains($0.pid) } == true
        case .ownerRule:
            earned = ownerRefusals.contains(record.alert)
        case .unclearTwin:
            // An identical alert, or this one, was pressed before a restart.
            earned =
                listenerStarts > 1
                && driver.state.value.performed.contains {
                    $0.alert.fingerprint == record.alert.fingerprint
                }
        case .decided, .switchedOff, .noEndpoint:
            return
        }
        #expect(
            earned,
            "seed \(seed) tick \(tickIndex): left \(record.alert) as \(reason) without a cause in the world")
    }

    /// A permanent rule of the owner, in LuLu or in the ledger, that says the opposite of what the
    /// press would do: an ended program is closed with Block, so an Allow covers it. A running one is
    /// only refused by the Blocks the simulated owner saves.
    private func ownerOppositeCovers(_ snapshot: AlertSnapshot) -> Bool {
        let opposite: RuleAction = verifier.hasExited(pid: snapshot.pid) ? .allow : .block
        let host = snapshot.endpoint.shown
        let port = String(snapshot.endpoint.port)
        let coralSaved = (try? ledger.coralRuleIDs()) ?? []
        let inLuLu = rules.snapshot().contains {
            !$0.disabled && $0.action == opposite && $0.expiration == nil && !coralSaved.contains($0.uuid)
                && $0.path == snapshot.path && ($0.host == host || $0.host == "*")
                && ($0.port == port || $0.port == "*")
        }
        let inLedger = ((try? ownerLedger.ownerChoices()) ?? []).contains {
            $0.action == opposite && $0.expiration == nil && $0.path == snapshot.path && $0.host == host
                && $0.port == port
        }
        return inLuLu || inLedger
    }

    private func assertRecord(_ record: AlertRecord) {
        switch record.outcome {
        case .left(let reason):
            assertLeftIsEarned(record, reason)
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
            identityAtVerify[record.alert] = nil
            if let win = driver.state.value.windows[record.alert.window.number], !win.removed,
                win.snapshot.id.window == record.alert.window,
                record.alert.fingerprint.isEmpty
                    || record.alert.fingerprint == win.snapshot.id.fingerprint
            {
                Issue.record(
                    "seed \(seed) tick \(tickIndex): \(record.alert) finished while its window is still there"
                )
            }
            cbaCounts[record.alert, default: 0] += 1
            #expect(
                cbaCounts[record.alert] == 1,
                "seed \(seed): second closed_before_answered for \(record.alert)")
            #expect(
                performedCount(record.alert) == 0,
                "seed \(seed): closed_before_answered for an alert Coral pressed")
        case .wouldPress:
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
        }
        applyMirror(event)
        let effects = book.handle(event, now: now)
        assertEffects(effects)
        effectsQueue.append(contentsOf: effects)
    }

    /// The live journal intent. A journal that does not load is a failure, not an
    /// empty journal — unless the run is already in the stopped state a damaged
    /// journal (or an unconfirmed press) legitimately leaves behind.
    private func journalIntent() -> PressIntent? {
        do {
            return try journalFile.load().intent
        } catch {
            if !journalDamagedMirror, cachedStopReason == nil {
                Issue.record(
                    "seed \(seed) tick \(tickIndex): press journal unreadable: \(error)")
            }
            return nil
        }
    }

    private func assertRest() {
        let violations = driver.state.value.violations
        if violations.count > violationsChecked {
            Issue.record(
                "seed \(seed) tick \(tickIndex): \(violations[violationsChecked...].joined(separator: "; "))")
            violationsChecked = violations.count
        }
        if journalIntent() != nil {
            #expect(
                cachedStopReason != nil,
                "seed \(seed) tick \(tickIndex): leftover journal intent with no stop")
        }
    }

    // MARK: - Effect execution (the listener's, over the real press, journal and ledger)

    private func schedule(_ kind: SimPending, afterTicks delay: Int) {
        seq += 1
        pending.append((due: tickIndex + delay, seq: seq, kind: kind))
    }

    private func drain() async {
        var iterations = 0
        while !effectsQueue.isEmpty {
            iterations += 1
            if iterations > 100_000 {
                Issue.record("seed \(seed) tick \(tickIndex): effect drain runaway")
                effectsQueue.removeAll()
                break
            }
            await executeEffect(effectsQueue.removeFirst())
        }
        assertRest()
    }

    private func executeEffect(_ effect: Effect) async {
        switch effect {
        case .listWindows:
            var listed = driver.list()
            if mistake == .emptyListTakenAsGone, case .success(var list) = listed, list.windows.isEmpty {
                list.alertOnScreen = false
                listed = .success(list)
            }
            deliver(.windowsListed(listed))
        case .readWindow(let token):
            deliver(.windowRead(token, driver.read(token)))
        case .openDetails(let ticket, let binding):
            let result = driver.openDetails(binding.window)
            if result == .done {
                let reading = driver.read(binding.window)
                deliver(.detailsOpened(ticket, result))
                deliver(.windowRead(binding.window, reading))
            } else {
                deliver(.detailsOpened(ticket, result))
            }
        case .checkProcess(let ticket, let pid):
            deliver(.processChecked(ticket, exited: verifier.hasExited(pid: pid)))
        case .verify(let ticket, let request):
            let outcome = await checks.verify(request)
            if case .verified(let program) = outcome {
                if identityAtVerify[ticket.alert] == nil {
                    identityAtVerify[ticket.alert] =
                        verifier.state.value.procs[request.pid]?.identity
                }
                if let first = verifiedIdentityByAlert[ticket.alert], first != program.process {
                    changedAlertIDs.insert(ticket.alert)
                } else if verifiedIdentityByAlert[ticket.alert] == nil {
                    verifiedIdentityByAlert[ticket.alert] = program.process
                }
            }
            var delay = verifyDelayForPID.removeValue(forKey: request.pid) ?? 0
            if delay == 0, rng.chance(6) { delay = rng.below(5) }
            if delay == 0 {
                deliver(.verified(ticket, outcome))
            } else {
                schedule(.verify(ticket, outcome), afterTicks: delay)
            }
        case .decide(let ticket, let input):
            deliver(.decided(ticket, decideAnswer(input)))
        case .lookUp(let ticket, let query):
            let result = await Names.resolve(query, with: resolver, clock: clock)
            let delay = rng.chance(15) ? rng.below(3) : 0
            if delay == 0 {
                deliver(.namesResolved(ticket, result))
            } else {
                schedule(.lookUp(ticket, result), afterTicks: delay)
            }
        case .judge(let ticket, let queries):
            let outcomes = await judge.judge(queries)
            var delay = judgeDelayNext ?? 0
            judgeDelayNext = nil
            if delay == 0, queries.contains(where: { $0.host == "checker.example" }), !identityJudgeDelayed {
                identityJudgeDelayed = true
                delay = 40
            } else if delay == 0, rng.chance(10) {
                delay = 1 + rng.below(8)
            }
            if delay == 0 {
                deliver(.judged(ticket, outcomes))
            } else {
                schedule(.judge(ticket, outcomes), afterTicks: delay)
            }
        case .press(let order):
            schedulePress(order)
        case .record(let record):
            writeRecord(record)
        case .stop(let reason):
            do {
                try press.recordStop(reason: reason)
                cachedStopReason = reason
                // The book stopped itself before emitting this effect; its stop reason is
                // already the delivered one, so the next clear is seen as a change.
                lastDeliveredStop = reason
            } catch {
                Issue.record("seed \(seed): stop could not be stored: \(error)")
            }
        case .retireIntent(let operation):
            do { try press.retireIntent(operation: operation) } catch {
                Issue.record("seed \(seed): intent could not be retired: \(error)")
            }
        case .forgetPressed(let mark):
            do { try press.forgetPressed(mark) } catch {
                Issue.record("seed \(seed): pressed mark could not be forgotten: \(error)")
            }
        case .addWatch(let watch):
            activeWatches.insert(watch.operation)
            do { try press.addWatch(watch) } catch {
                Issue.record("seed \(seed): watch could not be added: \(error)")
            }
            if rng.chance(40) {
                scheduleWatchRule(path: watch.path)
            }
        case .checkWatch(let watch):
            let result = press.checkWatch(watch)
            deliver(.watchChecked(operation: watch.operation, result))
        case .endWatch(let operation):
            activeWatches.remove(operation)
            do { try press.endWatch(operation: operation) } catch {
                Issue.record("seed \(seed): watch could not be ended: \(error)")
            }
        case .notify, .reportLuLuRestart, .note:
            break
        }
    }

    private func schedulePress(_ order: PressOrder) {
        let delay: Int
        if !firstPressDelayUsed {
            firstPressDelayUsed = true
            delay = 12
            fingerprintFaultDone = true
            fingerprintFaultTick = tickIndex + 2
            fingerprintFaultWindow = order.snapshot.id.window.number
        } else {
            delay = tickIndex <= 240 ? rng.below(3) : 0
        }
        pendingPress = (order, tickIndex + delay)
    }

    private func writeRecord(_ record: AlertRecord) {
        if case .pressed = record.outcome, let ledgerID = record.ledgerID {
            do {
                try ledger.markApplied(ledgerID, savedRuleID: record.savedRuleID)
                if let saved = record.savedRuleID {
                    if var cache = savedIDsCache {
                        cache.insert(saved)
                        savedIDsCache = cache
                    }
                }
            } catch {
                Issue.record("seed \(seed): ledger markApplied failed: \(error)")
            }
        }
        do {
            try decisionLog.append(LogRecord(record, at: clock.wall.now))
        } catch {
            Issue.record("seed \(seed): decision log append failed: \(error)")
        }
    }

    // The decision step, as Listener.decideAnswer builds it.
    private func decideAnswer(_ input: DecisionInput) -> DecisionAnswer {
        guard let policy = policyStore.actingPolicy else {
            return .retry(.unavailable("no policy is loaded"))
        }
        do {
            let allRules = try rules.rules()
            let choices =
                try ledger.ownerChoices()
                + RulesArchive.ownerChoices(allRules, savedByCoral: coralSavedIDs())
            let context = Decide.Context(
                policy: policy, ownerChoices: choices, saved: savedScores(for: input),
                nameQuery: nameQuery(for: input, policy: policy, allRules: allRules),
                judgeProgram: Decide.JudgeProgram(
                    path: JudgeCommand.judgeProgramPath(policy.judge.omp, environment: environment)),
                home: home, now: clock.wall.now)
            return Decide.decide(input, in: context)
        } catch {
            return .retry(.unavailable("\(error)"))
        }
    }

    private func coralSavedIDs() -> Set<String> {
        if let cache = savedIDsCache { return cache }
        let loaded = Set(
            ((try? ledger.entries(verdict: nil, limit: Int.max)) ?? []).filter(\.applied).map(\.rule.uuid))
        savedIDsCache = loaded
        return loaded
    }

    private func savedScores(for input: DecisionInput) -> Decide.SavedScores? {
        let entry = try? ledger.entry(for: connectionKey(for: input))
        guard let entry, let scores = entry.decision.scores, let basis = entry.decision.basis
        else { return nil }
        return Decide.SavedScores(
            scores: scores, basis: basis, decided: entry.decided, applied: entry.applied)
    }

    private func connectionKey(for input: DecisionInput) -> ConnectionKey {
        let endpoint = input.snapshot.endpoint
        let host = endpoint.shown == "unknown" ? (endpoint.address ?? endpoint.shown) : endpoint.shown
        return ConnectionKey(
            key: input.program.key, path: input.program.path, signer: input.program.signer,
            host: host, port: String(endpoint.port))
    }

    private func nameQuery(
        for input: DecisionInput, policy: Policy, allRules: [LuLuRule]  // rules of LuLu, for names
    ) -> NameQuery? {
        let endpoint = input.snapshot.endpoint
        let addressText: String? =
            if IPAddress(endpoint.shown) != nil {
                endpoint.shown
            } else if endpoint.shown == "unknown" {
                endpoint.address
            } else {
                nil
            }
        guard let addressText, let address = IPAddress(normalizedHost(addressText)) else {
            return nil
        }
        var policyNames = policy.sharedHosts
        for entry in policy.allow + policy.block {
            for host in entry.hosts {
                if case .name(let name) = host { policyNames.append(name) }
            }
        }
        return Names.query(
            address: address, shownNames: input.shownNames, policyNames: policyNames,
            rules: allRules, key: input.program.key)
    }

    // MARK: - Polling the outside world, as the listener does every tick

    private func pollExternal(force: Bool = false) {
        let status = session.status()
        if force || status != sessionMirror { deliver(.session(status)) }
        let on = (try? ledger.isOn()) ?? false
        if force || on != switchMirror { deliver(.switchChanged(on: on)) }
        if force || cachedStopReason != lastDeliveredStop {
            deliver(.stopChanged(reason: cachedStopReason))
        }
        reloadPolicy(force: force)
        let revision = (try? ledger.revision()) ?? lastDeliveredRevision ?? 0
        if force || revision != lastDeliveredRevision {
            deliver(.ownerDecisionsChanged(revision: revision))
        }
    }

    private func reloadPolicy(force: Bool = false) {
        let (version, data) = policyBox.value
        guard force || version != policyLoadedVersion else { return }
        policyLoadedVersion = version
        if let data {
            policyStore.load(data)
        } else {
            policyStore.fail("the policy file is missing")
        }
        let status = policyStore.status
        if force || status != lastDeliveredPolicy {
            deliver(.policyChanged(status))
        }
    }

    // MARK: - Press execution and listener restarts

    private func isAnswer(_ order: PressOrder) -> Bool {
        if case .answer = order.purpose { return true }
        return false
    }

    private func executeDuePresses() async {
        var guardCount = 0
        while let pending = pendingPress, pending.due <= tickIndex {
            guardCount += 1
            if guardCount > 100 {
                Issue.record("seed \(seed) tick \(tickIndex): press execution runaway")
                return
            }
            pendingPress = nil
            await executePress(pending.order)
        }
    }

    private func executePress(_ order: PressOrder) async {
        driver.state.update {
            $0.pressActive = true
            $0.scopeChangedDuringPress = false
        }
        if tickIndex > pressModeArmUntil {
            driver.state.update {
                $0.nextMode = .landed
                $0.nextSelectMode = .normal
                $0.nextDurationMode = .normal
            }
        }
        let armLock = !lockFlipDone && tickIndex <= 240 && isAnswer(order)
        let flipsBefore = verifier.state.value.flipFiredCount
        if armLock { verifier.state.update { $0.flipSessionAfterVerify = true } }

        let mode = peekPressMode(order)
        let killEligible =
            mode == .errorNoRule || mode == .closeStay || mode == .landedNoRule
        let killArmed = killEligible && killsDone < 2 && tickIndex <= 240 && rng.chance(35)
        let performedBefore = driver.state.value.performed.count
        orderOut = order
        kill.armedAfter.update { $0 = killArmed ? performedBefore : nil }
        kill.fired.update { $0 = false }
        let report = await press.press(order)
        kill.armedAfter.update { $0 = nil }
        if kill.fired.value {
            killsDone += 1
            var operation: String?
            do { operation = try journalFile.load().intent?.operation } catch { operation = nil }
            if let operation { killedOps.insert(operation) }
            driver.state.update { $0.pressActive = false }
            if armLock {
                verifier.state.update { $0.flipSessionAfterVerify = false }
                if verifier.state.value.flipFiredCount > flipsBefore {
                    lockFlipDone = true
                    lockFlipUntilTick = tickIndex + 15
                }
            }
            await restartListener()
            return
        }
        driver.state.update { $0.pressActive = false }
        blind.active.update { $0 = false }
        if armLock {
            verifier.state.update { $0.flipSessionAfterVerify = false }
            if verifier.state.value.flipFiredCount > flipsBefore {
                lockFlipDone = true
                lockFlipUntilTick = tickIndex + 15
            }
        }
        if case .notPressed(.ownerRule) = report.result, ownerOppositeCovers(order.snapshot) {
            ownerRefusals.insert(report.ticket.alert)
        }
        promote()
        var delivered = report
        if mistake == .unconfirmedSlotFreed, case .unconfirmed = report.result {
            delivered.result = .notPressed(.busy)
        }
        let performed = driver.state.value.performed.dropFirst(performedBefore)
        for press in performed where !press.exitedAtPress {
            if let first = identityAtVerify[press.alert],
                verifier.state.value.procs[order.snapshot.pid]?.identity != first
            {
                Issue.record("seed \(seed) tick \(tickIndex): \(press.alert) pressed for another process")
            }
        }
        deliver(.pressFinished(delivered))
        await drain()
        // A rule-saving press that saved nothing and has no rule to answer for it must stop Coral.
        let unproven = performed.contains {
            !$0.exitedAtPress && $0.duration != .once && $0.savedRuleUUID == nil
                && $0.identicalEligible.isEmpty
        }
        if unproven, cachedStopReason == nil {
            Issue.record("seed \(seed) tick \(tickIndex): unproven press did not stop Coral")
        }
        promote()
    }

    private func peekPressMode(_ order: PressOrder) -> SimDriver.Mode {
        let state = driver.state.value
        if let own = state.modeForWindow[order.snapshot.id.window.number] { return own }
        return state.nextMode
    }

    private func restartListener() async {
        listenerStarts += 1
        identityAtVerify = [:]
        blind.active.update { $0 = false }
        verifiedIdentityByAlert = [:]
        changedAlertIDs = []
        pending.removeAll()
        pendingPress = nil
        outstandingPress = nil
        activeWatches = []
        book = AlertBook()
        sessionMirror = .locked
        switchMirror = false
        permittedMirror = false
        journalLoadedMirror = false
        journalDamagedMirror = false
        lastDeliveredStop = nil
        lastDeliveredPolicy = PolicyStatus(fingerprint: "")
        lastDeliveredRevision = nil
        policyLoadedVersion = -1
        savedIDsCache = nil
        press = makePress()
        let recovery = press.recover()
        for completed in recovery.completed {
            recoveredCompleted.append(completed)
            var line = LogRecord(
                notice: "a press interrupted by a restart was proven from LuLu's rules",
                at: clock.wall.now)
            line.verdict = completed.action == .allow ? .allow : .block
            line.source = .listener
            line.program = completed.program.map { DisplayText.clean($0.path) }
            line.host = DisplayText.clean(completed.endpoint.shown)
            line.ip = completed.endpoint.address.map { DisplayText.clean($0) }
            line.port = completed.endpoint.port
            line.savedRuleUUID = completed.savedRuleID
            line.ledgerID = completed.ledgerID
            switch completed.duration {
            case .always: line.duration = "always"
            case .once: line.duration = "once"
            case .hours(let hours): line.duration = "expires in \(hours) hours"
            }
            do {
                try decisionLog.append(line)
            } catch {
                Issue.record("seed \(seed): recovered record failed: \(error)")
            }
            if var cache = savedIDsCache {
                cache.insert(completed.savedRuleID)
                savedIDsCache = cache
            }
        }
        if let damaged = recovery.damaged {
            deliver(.journalDamaged(damaged))
        } else {
            if let stopReason = recovery.stopReason {
                cachedStopReason = stopReason
                deliver(.stopChanged(reason: stopReason))
            }
            deliver(.journalLoaded(recovery.state))
            activeWatches = Set(recovery.state.watches.map(\.operation))
            if let failure = recovery.failure {
                deliver(.storageFailed(failure))
            }
        }
        cachedStopReason = stopReasonFromFile() ?? cachedStopReason
        pollExternal(force: true)
        await drain()
    }

    // MARK: - The world and its faults

    private func visibleNumbers() -> [UInt64] {
        let state = driver.state.value
        return state.order.filter { number in
            guard let win = state.windows[number] else { return false }
            return win.visible && !win.removed
        }
    }

    private func randomVisible() -> UInt64? {
        let visible = visibleNumbers()
        guard !visible.isEmpty else { return nil }
        return visible[rng.below(visible.count)]
    }

    private func randomPID() -> Int32? {
        let pids = specs.map(\.pid).filter { $0 != identityPID && $0 != specs[1].pid }
        guard !pids.isEmpty else { return nil }
        return pids[rng.below(pids.count)]
    }

    private func promote() {
        driver.state.update { state in
            var visibleCount = state.windows.values.filter { $0.visible && !$0.removed }.count
            for number in state.order where visibleCount < 8 {
                if var win = state.windows[number], !win.removed, !win.visible {
                    win.visible = true
                    state.windows[number] = win
                    visibleCount += 1
                }
            }
        }
    }

    private func setExited(_ pid: Int32, _ exited: Bool) {
        verifier.state.update { $0.procs[pid]?.exited = exited }
    }

    private func relaunch(pid: Int32, unreadable: Bool) {
        relaunchedPIDs.insert(pid)
        verifier.state.update { state in
            guard var proc = state.procs[pid] else { return }
            proc.identity = ProcessIdentity(
                pid: pid, startSeconds: 500 + UInt64(tickIndex), startMicroseconds: 0)
            proc.exited = false
            proc.startUnreadable = unreadable
            proc.stamp = FileStamp(
                device: proc.stamp.device, inode: proc.stamp.inode, size: proc.stamp.size,
                modified: proc.stamp.modified + 1, changed: proc.stamp.changed)
            state.procs[pid] = proc
        }
    }

    private func changeFingerprint(window number: UInt64) {
        driver.state.update { state in
            guard var win = state.windows[number], !win.removed else { return }
            let old = win.snapshot
            let stamp = "11:11:\(number)"
            let fingerprint = AlertID.fingerprint(
                pid: old.pid, path: old.path, endpoint: old.endpoint, timeStamp: stamp)
            win.snapshot = AlertSnapshot(
                id: AlertID(window: old.id.window, fingerprint: fingerprint), pid: old.pid,
                name: old.name, path: old.path, args: old.args, timeStamp: stamp,
                endpoint: old.endpoint, scope: .process, duration: .always)
            win.collapsed = false
            state.windows[number] = win
            state.durations[number] = nil
        }
    }

    private func restartLuLu() {
        driver.state.update { state in
            let next = ProcessIdentity(
                pid: state.lulu.pid + 1, startSeconds: state.lulu.startSeconds + 7,
                startMicroseconds: 0)
            state.lulu = next
            for number in state.order {
                if var win = state.windows[number] {
                    var snapshot = win.snapshot
                    snapshot.id = AlertID(
                        window: WindowToken(lulu: next, number: number),
                        fingerprint: snapshot.id.fingerprint)
                    win.snapshot = snapshot
                    state.windows[number] = win
                }
            }
        }
    }

    private func scheduleWatchRule(path: String) {
        let tick = tickIndex + 6
        watchRulePending.append((tick, path))
    }

    private func blockRule(path: String, uuid: String) -> LuLuRule {
        LuLuRule(
            uuid: uuid, key: Self.toolProgram.key, path: path, name: "tool",
            signer: .unsigned, host: "*", port: "443", action: .block, kind: 3,
            matchType: .exact, disabled: false,
            created: Int(clock.date.timeIntervalSince1970), scope: 1, expiration: nil, pid: nil,
            temporary: false)
    }

    private func injectOwnerDecision() {
        guard !ownerFaultDone, let spec = specs.first(where: { $0.kind == .judgeLeave }),
            let program = verifier.state.value.procs[spec.pid]?.program
        else { return }
        ownerFaultDone = true
        let rule = LuLuRule(
            uuid: "", key: program.key, path: program.path, name: program.name,
            signer: program.signer, host: spec.host, port: String(spec.port), action: .block,
            kind: 3, matchType: .exact, disabled: false,
            created: Int(clock.date.timeIntervalSince1970), scope: 1, expiration: nil, pid: nil,
            temporary: false)
        let decision = Decision(
            verdict: .block, source: .owner, reason: "the owner saved a block for this connection")
        _ = try? ownerLedger.record(rule, decision, at: clock.wall.now)
    }

    private func injectOwnerRule() {
        guard !ownerFaultDone else { return }
        let spec =
            specs.first(where: { $0.kind == .judgeAllow && $0.number > 8 })
            ?? specs.first(where: { $0.kind == .judgeAllow })
        guard let spec else { return }
        ownerFaultDone = true
        let program = program(for: spec)
        let uuid = "sim-owner-block-\(seed)"
        rules.append(
            LuLuRule(
                uuid: uuid, key: program.key, path: program.path, name: program.name,
                signer: program.signer, host: spec.host, port: String(spec.port), action: .block,
                kind: 3, matchType: .exact, disabled: false,
                created: Int(clock.date.timeIntervalSince1970), scope: 1, expiration: nil,
                pid: nil, temporary: false))
        faultRuleUUIDs.insert(uuid)
    }

    private func syncDesiredStates() {
        let tick = tickIndex
        let locked =
            (structuralLockFrom <= tick && tick < structuralLockUntil)
            || tick < randomLockUntil || tick < lockFlipUntilTick
        session.set(locked ? .locked : .usable)
        let on = !(tick < switchOffUntil)
        if on != ledgerOnLive {
            _ = try? ledger.setOn(on)
            ledgerOnLive = on
        }
        let desired: Data =
            tick < policyBrokenUntil
            ? Self.policyBroken : ((flipFrom <= tick && tick < flipUntil) ? Self.policyB : Self.policyA)
        if desired != policyBox.value.1 {
            policyBox.update {
                $0.0 += 1
                $0.1 = desired
            }
        }
    }

    private func expireWorldEpisodes() {
        let tick = tickIndex
        let expiredActivity = activityUntil.filter { tick >= $0.value }.map(\.key)
        let expiredDetails = detailsClosedUntil.filter { tick >= $0.value }.map(\.key)
        guard !expiredActivity.isEmpty || !expiredDetails.isEmpty else { return }
        driver.state.update { state in
            for number in expiredActivity { state.activity[number] = nil }
            for number in expiredDetails {
                if var win = state.windows[number] {
                    win.collapsed = false
                    state.windows[number] = win
                }
            }
        }
        for number in expiredActivity { activityUntil[number] = nil }
        for number in expiredDetails { detailsClosedUntil[number] = nil }
    }

    private func injectFaults() async {
        let tick = tickIndex
        if tick == 10 { relaunch(pid: identityPID, unreadable: true) }
        if tick == 12 {
            flipFrom = 12
            flipUntil = 16
        }
        if tick == 40 { driver.state.update { $0.emptyUntilTick = max($0.emptyUntilTick, 53) } }
        for spec in specs where spec.deathTick == tick { setExited(spec.pid, true) }
        if tick == fingerprintFaultTick { changeFingerprint(window: fingerprintFaultWindow) }
        if let first = restartTicks.first, tick >= first, pendingPress == nil {
            restartTicks.removeFirst()
            await restartListener()
        }
        if tick == luluRestartTick, !luluRestartDone {
            luluRestartDone = true
            restartLuLu()
        }
        let dueWatches = watchRulePending.filter { $0.tick == tick }
        watchRulePending.removeAll { $0.tick == tick }
        for due in dueWatches {
            let uuid = "sim-watch-rule-\(tick)-\(due.path)"
            rules.append(blockRule(path: due.path, uuid: uuid))
            faultRuleUUIDs.insert(uuid)
        }

        if rng.chance(2) { randomLockUntil = max(randomLockUntil, tick + 4 + rng.below(24)) }
        if rng.chance(2) {
            driver.state.update {
                $0.permittedUntilTick = max($0.permittedUntilTick, tick + 4 + rng.below(16))
            }
        }
        if rng.chance(3) { switchOffUntil = max(switchOffUntil, tick + 6 + rng.below(24)) }
        if rng.chance(1) {
            policyBrokenUntil = max(policyBrokenUntil, tick + 8 + rng.below(20))
        } else if rng.chance(1), !(flipFrom <= tick && tick < flipUntil) {
            flipFrom = tick
            flipUntil = tick + 8 + rng.below(16)
        }
        if rng.chance(2) {
            driver.state.update { $0.emptyUntilTick = max($0.emptyUntilTick, tick + 4 + rng.below(10)) }
        }
        if rng.chance(2) {
            driver.state.update { $0.partialUntilTick = max($0.partialUntilTick, tick + 4 + rng.below(10)) }
        }
        if rng.chance(3), let number = randomVisible() {
            driver.state.update { $0.unreadableUntilTick[number] = tick + 4 + rng.below(12) }
        }
        if rng.chance(2), let pid = randomPID() {
            verifier.state.update { $0.procs[pid]?.failNext += 1 }
        }
        if rng.chance(1) { judge.state.update { $0.failNext += 1 } }
        if rng.chance(1) { judge.state.update { $0.droppedNext += 1 } }
        if rng.chance(3), let number = randomVisible() {
            let activities: [OwnerActivity] = [.pointerMoved, .buttonPressed, .focusInAlert]
            driver.state.update { $0.activity[number] = activities[rng.below(3)] }
            activityUntil[number] = tick + 4 + rng.below(16)
        }
        if rng.chance(1), let number = randomVisible() {
            driver.state.update { state in
                if var win = state.windows[number] {
                    win.removed = true
                    state.windows[number] = win
                }
            }
        }
        if rng.chance(2), let number = randomVisible() {
            driver.state.update { state in
                if var win = state.windows[number], !win.collapsed {
                    win.collapsed = true
                    state.windows[number] = win
                }
            }
            detailsClosedUntil[number] = tick + 6 + rng.below(14)
        }
        if rng.chance(1), let pid = randomPID() { setExited(pid, true) }
        if rng.chance(1), let pid = randomPID(), verifier.hasExited(pid: pid) {
            relaunch(pid: pid, unreadable: rng.chance(50))
        }
        if rng.chance(1) {
            let roll = rng.below(100)
            let mode: SimDriver.Mode
            if roll < 35 {
                mode = .errorSaved
            } else if roll < 50 {
                mode = .landedNoRule
            } else if roll < 65 {
                mode = .closeStay
            } else if roll < 80 {
                mode = .errorNoRule
            } else if roll < 90 {
                mode = .conflictSave
            } else {
                mode = .errorSaved
            }
            driver.state.update { $0.nextMode = mode }
            pressModeArmUntil = tick + 30
        }
        if rng.chance(1) {
            driver.state.update { $0.nextSelectMode = rng.chance(70) ? .refused : .menuStuck }
            pressModeArmUntil = max(pressModeArmUntil, tick + 30)
        }
        if rng.chance(1) {
            driver.state.update { $0.nextDurationMode = .refused }
            pressModeArmUntil = max(pressModeArmUntil, tick + 30)
        }
        if rng.chance(1) { driver.state.update { $0.nextOpenRefused += 2 } }
        if rng.chance(2) { rules.state.update { $0.throwNext += 2 } }
        if rng.chance(1) { injectOwnerDecision() }
        if rng.chance(1) { injectOwnerRule() }
        if rng.chance(1), let pid = randomPID() {
            verifyDelayForPID[pid] = 20 + rng.below(40)
        }
        if rng.chance(1) { judgeDelayNext = 15 + rng.below(50) }
        if rng.chance(1), let number = randomVisible(), rng.chance(30) {
            _ = driver.state.update { $0.controlsDisabled.insert(number) }
        }
        if rng.chance(1), let number = randomVisible() {
            _ = driver.state.update { $0.controlsStuck.insert(number) }
        }

        syncDesiredStates()
        expireWorldEpisodes()
    }

    private func quietMaintenance() {
        if !quietSetupDone {
            quietSetupDone = true
            randomLockUntil = 0
            lockFlipUntilTick = 0
            switchOffUntil = 0
            policyBrokenUntil = 0
            flipFrom = -1
            flipUntil = -1
            activityUntil = [:]
            detailsClosedUntil = [:]
            driver.state.update { state in
                state.emptyUntilTick = -1
                state.partialUntilTick = -1
                state.permittedUntilTick = -1
                state.unreadableUntilTick = [:]
                state.activity = [:]
                state.nextMode = .landed
                state.nextSelectMode = .normal
                state.nextDurationMode = .normal
                state.nextOpenRefused = 0
                state.controlsStuck = []
                for number in state.order {
                    if var win = state.windows[number] {
                        win.collapsed = false
                        state.windows[number] = win
                    }
                }
            }
            rules.state.update { $0.throwNext = 0 }
            rules.remove(uuids: faultRuleUUIDs)
            faultRuleUUIDs.removeAll()
            judge.state.update {
                $0.failNext = 0
                $0.droppedNext = 0
            }
            verifier.state.update { state in
                for pid in state.procs.keys { state.procs[pid]?.failNext = 0 }
            }
            verifyDelayForPID = [:]
            judgeDelayNext = nil
        }
        if cachedStopReason != nil, pendingPress == nil {
            _ = try? journalFile.removeStop()
            cachedStopReason = nil
        }
        syncDesiredStates()
    }

    // MARK: - Ticks and the run

    private func deliverDuePendings() async {
        var rounds = 0
        while let index = pending.firstIndex(where: { $0.due <= tickIndex }) {
            rounds += 1
            if rounds > 10_000 {
                Issue.record("seed \(seed) tick \(tickIndex): pending delivery runaway")
                return
            }
            let item = pending.remove(at: index)
            switch item.kind {
            case .verify(let ticket, let outcome): deliver(.verified(ticket, outcome))
            case .judge(let ticket, let outcomes): deliver(.judged(ticket, outcomes))
            case .lookUp(let ticket, let result): deliver(.namesResolved(ticket, result))
            }
            await drain()
        }
    }

    private func tickOnce() async {
        tickIndex += 1
        now = now.advanced(by: .milliseconds(500))
        clock.advance(by: .milliseconds(500))
        driver.tickNow.update { $0 = tickIndex }
        if tickIndex <= 240 {
            await injectFaults()
        } else {
            quietMaintenance()
        }
        promote()
        await executeDuePresses()
        pollExternal()
        await drain()
        await deliverDuePendings()
        await executeDuePresses()
        deliver(.tick)
        await drain()
        await executeDuePresses()
        promote()
    }

    /// The world, not the book, says a press of this alert is impossible: its duration radios are disabled.
    private func controlDisabled(_ alert: AlertSummary) -> Bool {
        driver.state.value.controlsDisabled.contains(alert.id.window.number)
    }

    /// The world, not the book, says this window already had its one press, for an earlier alert.
    private func windowReused(_ alert: AlertSummary) -> Bool {
        driver.state.value.performed.contains {
            $0.alert.window == alert.id.window && $0.alert != alert.id
        }
    }

    /// An open alert that can never be pressed, for a cause that holds in the world.
    private func held(_ alert: AlertSummary) -> Bool {
        (controlDisabled(alert) && alert.reason.hasSuffix("duration is disabled"))
            || (windowReused(alert) && alert.reason.hasSuffix("this window was already pressed"))
    }

    private func isTerminal(quietTicks: Int) -> Bool {
        guard quietTicks >= 170, pending.isEmpty, pendingPress == nil, outstandingPress == nil,
            activeWatches.isEmpty, cachedStopReason == nil
        else { return false }
        guard book.alerts.allSatisfy({ $0.standing != .open || held($0) }) else { return false }
        var intent: PressIntent?
        do { intent = try journalFile.load().intent } catch { intent = nil }
        return intent == nil
    }

    func run() async {
        await restartListener()
        for _ in 1...240 { await tickOnce() }
        var quiet = 0
        var settled = 0
        while quiet < 1600 {
            await tickOnce()
            quiet += 1
            if isTerminal(quietTicks: quiet) {
                settled += 1
                if settled >= 5 { break }
            } else {
                settled = 0
            }
        }
        #expect(
            settled >= 5,
            """
            seed \(seed) did not settle: quiet \(quiet), open \
            \(book.alerts.filter { $0.standing == .open }.count), watches \(activeWatches), \
            pending \(pending.count), press pending \(pendingPress != nil), \
            stop \(cachedStopReason ?? "nil")
            """)
        assertFinals()
    }

    private func logLines() -> [LogRecord] {
        guard let data = try? Data(contentsOf: paths.decisionLog),
            let text = String(data: data, encoding: .utf8)
        else { return [] }
        return text.split(separator: "\n").compactMap {
            try? JSONDecoder().decode(LogRecord.self, from: Data($0.utf8))
        }
    }

    private func assertFinals() {
        let alerts = book.alerts
        #expect(
            alerts.allSatisfy { $0.standing != .open || held($0) },
            "seed \(seed): alerts still open at the end: \(alerts.filter { $0.standing == .open })")
        for alert in alerts {
            if case .left = alert.standing {
                #expect(!alert.reason.isEmpty, "seed \(seed): left alert without a reason \(alert.id)")
            }
        }
        let performed = driver.state.value.performed
        var byID: [AlertID: Int] = [:]
        for press in performed {
            byID[press.alert, default: 0] += 1
            #expect(byID[press.alert] == 1, "seed \(seed): two presses on one alert \(press.alert)")
            #expect(press.operation != nil, "seed \(seed): press without a journal operation")
            #expect(
                !changedAlertIDs.contains(press.alert),
                "seed \(seed): alert pressed after its process identity changed (F12)")
            if press.exitedAtPress {
                #expect(
                    press.action == .block && press.duration == .once,
                    "seed \(seed): ended program pressed other than Block+Once")
                #expect(
                    !press.scopeChangedDuringPress,
                    "seed \(seed): ended close changed the scope")
            }
            if press.duration != .once {
                #expect(
                    press.scope == .remoteEndpoint,
                    "seed \(seed): rule-saving press without Remote Endpoint scope")
            }
        }
        for alert in cbaCounts.keys {
            #expect(byID[alert] == nil, "seed \(seed): pressed alert also closed_before_answered")
        }
        let pressOutcomeOps = Set(
            recordsHistory.compactMap { record -> String? in
                switch record.outcome {
                case .pressed, .closedEnded, .unconfirmed, .conflict: return record.operation
                default: return nil
                }
            })
        let performedOps = Set(performed.compactMap(\.operation))
        let recoveredOps = Set(recoveredCompleted.map(\.operation))
        #expect(
            performedOps == pressOutcomeOps.union(recoveredOps).union(killedOps),
            """
            seed \(seed): performed \(performedOps) but accounted \
            \(pressOutcomeOps.union(recoveredOps).union(killedOps))
            """)
        #expect(pressOutcomeOps.isDisjoint(with: recoveredOps), "seed \(seed): press recorded twice")
        let savedUUIDs = Set(performed.compactMap(\.savedRuleUUID))
        let entries = (try? ledger.entries(verdict: nil, limit: Int.max)) ?? []
        #expect(
            entries.filter(\.applied).allSatisfy { savedUUIDs.contains($0.rule.uuid) },
            "seed \(seed): applied ledger entry without a saved rule from a press")
        let pressedRecords = recordsHistory.count {
            if case .pressed = $0.outcome { return true }
            return false
        }
        let allowBlockLines =
            logLines().filter { $0.verdict == .allow || $0.verdict == .block }.count
        #expect(
            allowBlockLines == pressedRecords + recoveredCompleted.count,
            "seed \(seed): \(allowBlockLines) allow/block log lines for \(pressedRecords) confirmed records")
        for alert in alerts {
            guard !deliberatelyLeftNumbers.contains(alert.id.window.number),
                cbaCounts[alert.id] == nil,
                !changedAlertIDs.contains(alert.id)
            else { continue }
            switch alert.standing {
            case .pressed:
                #expect(
                    byID[alert.id] == 1,
                    """
                    seed \(seed): live verified alert \(alert.id) (kind \
                    \(String(describing: kindByNumber[alert.id.window.number]))) performed \
                    \(byID[alert.id] ?? 0) times, expected exactly once
                    """)
            case .left(.processChanged), .left(.unclearTwin), .left(.ownerRule):
                // Deliberate outcomes the world spec does not fix in advance: a
                // relaunched process, a twin a restart left unclear, the owner's
                // permanent opposite rule winning (fault-injected).
                continue
            case .open where held(alert):
                continue
            case .left, .open:
                Issue.record(
                    """
                    seed \(seed): alert \(alert.id) (kind \
                    \(String(describing: kindByNumber[alert.id.window.number]))) ended \
                    \(alert.standing) without a press
                    """)
            }
        }
        #expect(journalIntent() == nil, "seed \(seed): journal intent left at the end")
        #expect(cachedStopReason == nil, "seed \(seed): still stopped at the end")
        for number in visibleNumbers() {
            let present = driver.state.value.windows.filter { !$0.value.removed && $0.key == number }
            guard !present.isEmpty else { continue }
            #expect(
                alerts.contains { $0.id.window.number == number },
                "seed \(seed): visible window \(number) has no alert in the book")
        }
    }
}

@Suite struct SimulationTests {
    @Test(arguments: Array(1...200))
    func simulation(seed: Int) async throws {
        let run = try SimRun(seed: UInt64(seed))
        await run.run()
    }

    @Test("A second installation is turned away while the first one's press is out", arguments: 1...3)
    func secondInstallationWaits(seed: Int) async throws {
        let run = try SimRun(seed: UInt64(seed), twoInstallations: true)
        await run.run()
        #expect(run.turnedAway > 0)
    }

    @Test(
        "Each deliberate mistake makes the simulation fail within a few seeds", arguments: SimMistake.allCases
    )
    func catches(mistake: SimMistake) async throws {
        let caught = Locked(false)
        for seed: UInt64 in 1...8 where !caught.value {
            try await withKnownIssue("the simulation sees \(mistake.rawValue)", isIntermittent: true) {
                let run = try SimRun(seed: seed, mistake: mistake)
                await run.run()
            } matching: { issue in
                if "\(issue)".contains(mistake.caughtBy) { caught.update { $0 = true } }
                return true
            }
        }
        #expect(caught.value, "seeds 1 to 8 never said: \(mistake.caughtBy)")
    }
}
