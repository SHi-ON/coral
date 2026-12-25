import CoralCore
import Foundation

/// One press completed at restart recovery: its operation is finished in the ledger exactly once.
public struct RecoveredPress: Hashable, Sendable {
    public var operation: String
    public var action: RuleAction
    public var savedRuleID: String
    public var ledgerID: Int64?
    public var program: Program?
    public var endpoint: Endpoint
    public var duration: RuleDuration
    /// The rule to keep as Coral's own: set only if the journal says no owner decided the press.
    public var causedRuleID: String?

    public init(
        operation: String, action: RuleAction, savedRuleID: String, ledgerID: Int64?,
        program: Program?, endpoint: Endpoint, duration: RuleDuration, causedRuleID: String? = nil
    ) {
        self.operation = operation
        self.action = action
        self.savedRuleID = savedRuleID
        self.ledgerID = ledgerID
        self.program = program
        self.endpoint = endpoint
        self.duration = duration
        self.causedRuleID = causedRuleID
    }
}

/// What restart recovery did with the journal, before any window is read.
public struct PressRecovery: Sendable {
    /// The state to hand to `AlertBook` as `journalLoaded`. On `failure` this is the state as loaded:
    /// nothing was retired that was not stored.
    public var state: JournalState
    /// The journal itself could not be read. Coral stays stopped until the owner removes the file.
    public var damaged: String?
    /// An unproven press stopped Coral and the stop file is stored.
    public var stopReason: String?
    /// Something needed for recovery could not be stored. The intent stays where it was.
    public var failure: String?
    /// Presses proven from LuLu's rules at recovery, each completed once.
    public var completed: [RecoveredPress]

    public init(
        state: JournalState, damaged: String? = nil, stopReason: String? = nil,
        failure: String? = nil, completed: [RecoveredPress] = []
    ) {
        self.state = state
        self.damaged = damaged
        self.stopReason = stopReason
        self.failure = failure
        self.completed = completed
    }
}

/// The result of the last part of a press, inside the ledger transaction.
private enum FinalOutcome {
    case abort(PressAbort)
    case attempt(PressAttempt)
}

/// Carries out one `PressOrder` through the nine steps of `spec-live.md` §6, and works the journal off
/// at startup (§7.4). A helper of the one listener and on its queue, never shared: the listener goes on
/// while a press waits, and only there. One press runs at a time, here as well as in `AlertBook`.
///
/// Step 2 (closed details) stays with the listener: it answers the book's `openDetails` effect through
/// the window driver. Press never opens details; a collapsed reading anywhere below aborts the press.
/// An `Allow` (only an Allow) is recorded in the ledger before the press, not applied, and the book's
/// record effect marks it applied after confirmation. The intent is left in the journal after a press
/// that happened; the book retires it only after its record or stop is stored (see `retireIntent`).
public final class Press {
    let windows: any WindowDriver
    private let verifier: any ProgramVerifier
    private let rulesSource: any RulesSource
    let ledger: any LedgerStore
    let journal: any Journal
    private let session: any SessionState
    private let clock: any MonotonicClock
    private let wall: any WallClock
    private let policyData: @Sendable () throws -> Data?
    private let policyHome: String
    /// See `ListenLock.userPressLock`.
    private let lockFile: URL
    private let makeOperation: @Sendable () -> String
    private let pid: Int32

    /// What the journal held when it was last read or written.
    private var journalState = JournalState()
    /// The journal could not be read since the last write: what is held here goes back with it.
    private var journalLost = false
    private var pressing = false
    /// What this run already pressed through the button, whatever the press then proved.
    private var pressedAlerts: Set<PressedKey> = []
    /// Operations of this run whose button was never pressed but whose intent may still be in the
    /// journal. Their pressed mark goes with them.
    private var unsent: Set<String> = []

    public init(
        windows: any WindowDriver,
        verifier: any ProgramVerifier,
        rules: any RulesSource,
        ledger: any LedgerStore,
        journal: any Journal,
        session: any SessionState,
        clock: any MonotonicClock,
        wall: any WallClock,
        policyData: @escaping @Sendable () throws -> Data?,
        policyHome: String,
        lockFile: URL,
        makeOperation: @escaping @Sendable () -> String = { UUID().uuidString },
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        self.windows = windows
        self.verifier = verifier
        self.rulesSource = rules
        self.ledger = ledger
        self.journal = journal
        self.session = session
        self.clock = clock
        self.wall = wall
        self.policyData = policyData
        self.policyHome = policyHome
        self.lockFile = lockFile
        self.makeOperation = makeOperation
        self.pid = pid
    }

    // MARK: - One press

    private struct Context {
        var order: PressOrder
        var token: WindowToken { order.snapshot.id.window }
        var action: RuleAction = .block
        var wanted: RuleDuration = .once
        var verified: VerifiedProgram?
        var program: Program? { verified?.program }
        var expectedScope: RuleScope
        var expectedDuration: ShownDuration
        var enteredDuration = false
        var intent: PressIntent?
        var ledgerID: Int64?
        var byOwner: Bool {
            if case .answer(let decision, _) = order.purpose { return decision.source == .owner }
            return false
        }
        var beforeRules: [LuLuRule] = []

        var isClose: Bool {
            if case .closeEnded = order.purpose { return true }
            return false
        }
    }

    /// The one press lock of this user, without waiting; nil while another holds it.
    func takeLock() -> ListenLock? { ListenLock.tryAcquire(lockFile) }

    /// Exactly one report per order. Nothing is changed in a window before the bind, the program check
    /// and guard G have passed; a menu that stays open reports `menuStuck` and changes nothing else.
    public nonisolated(nonsending) func press(_ order: PressOrder) async -> PressReport {
        guard !pressing else {
            return PressReport(ticket: order.ticket, result: .notPressed(.busy))
        }
        pressing = true
        defer { pressing = false }
        // Held from before the first change until the result, against another installation. Whoever
        // does not get it tries again on the next tick, and then makes every check as always.
        guard let lock = takeLock() else {
            return PressReport(ticket: order.ticket, result: .notPressed(.busy))
        }
        defer { lock.release() }

        let snapshot = order.snapshot
        var context = Context(
            order: order, expectedScope: snapshot.scope, expectedDuration: snapshot.duration)
        switch order.purpose {
        case .answer(let decision, let verified):
            context.verified = verified
            switch decision.verdict {
            case .allow: context.action = .allow
            case .block: context.action = .block
            case .leave:
                return abortReport(&context, .refused("a leave decision is never pressed"))
            }
            context.wanted = decision.duration
        case .closeEnded:
            context.action = .block
            context.wanted = .once
        }

        // 1. Bind: this window of this LuLu process, details open (a fingerprint), never pressed here.
        guard !snapshot.id.fingerprint.isEmpty else {
            return abortReport(&context, .refused("the details are closed"))
        }
        guard !pressedAlerts.contains(PressedKey(snapshot)) else {
            return abortReport(&context, .refused("this alert was already pressed"))
        }
        guard windows.isUnchanged(lulu: context.token.lulu) else {
            return abortReport(&context, .changed("LuLu changed"))
        }
        guard windows.isPermitted() else {
            return abortReport(&context, .changed("no permission for LuLu"))
        }
        guard loadJournal() != nil else {
            return abortReport(&context, .unavailable("the press journal is unreadable"))
        }
        if let leaked = journalState.intent?.operation {
            guard unsent.contains(leaked), (try? retireIntent(operation: leaked)) != nil else {
                return abortReport(&context, .busy)
            }
        }

        // 3. Program. For an ended program the ESRCH proof replaces every check of the program.
        if let abort = programAbort(&context, beforeChanges: true) {
            return abortReport(&context, abort)
        }

        // 4. Guard G.
        if let abort = guardG(&context) {
            return abortReport(&context, abort)
        }

        // 5. Scope: Remote Endpoint, unless Once saves no rule anyway. Then G again.
        if context.wanted != .once, snapshot.scope != .remoteEndpoint {
            let result = windows.selectRemoteEndpoint(context.token)
            if result == .menuStuck {
                return PressReport(ticket: order.ticket, result: .menuStuck)
            }
            if let abort = controlAbort(result) {
                return abortReport(&context, abort)
            }
            context.expectedScope = .remoteEndpoint
            if let abort = guardG(&context) {
                return abortReport(&context, abort)
            }
        }

        // 6. Duration, then G again with exact read-back. From here an abort puts our value back.
        context.enteredDuration = true
        let durationResult = windows.setDuration(context.wanted, in: context.token)
        if durationResult == .menuStuck {
            putDurationBack(context)
            return PressReport(ticket: order.ticket, result: .menuStuck)
        }
        if let abort = controlAbort(durationResult) {
            return abortReport(&context, abort)
        }
        context.expectedDuration = Self.shownDuration(context.wanted)
        if let abort = guardG(&context) {
            return abortReport(&context, abort)
        }

        // 7. Program and LuLu once more, because time has passed; then the rules from before.
        if context.isClose {
            guard verifier.hasExited(pid: snapshot.pid) else {
                return abortReport(&context, .changed("the program is running again"))
            }
        } else if let verified = context.verified {
            // The verified program already passed the first-seen check when the book verified it;
            // equality with it here binds this re-check to that same process.
            let request = VerificationRequest(pid: snapshot.pid, path: snapshot.path, windowFirstSeen: 0)
            switch await verifier.verify(request) {
            case .verified(let again) where again == verified:
                break
            case .verified:
                return abortReport(&context, .changed("the program changed on the second check"))
            case .unverified(let why, _):
                return abortReport(&context, .changed("the program did not verify again: \(why)"))
            case .startedAfterAlert:
                return abortReport(&context, .changed("another process now has this process id"))
            }
        }
        guard windows.isUnchanged(lulu: context.token.lulu) else {
            return abortReport(&context, .changed("LuLu changed"))
        }
        do {
            context.beforeRules = try rulesSource.rules()
        } catch {
            return abortReport(&context, .unavailable("LuLu's rules are unreadable: \(error)"))
        }

        // 8. Journal, then press. An Allow is recorded first, not applied: no press is claimed by it.
        if context.action == .allow, case .answer(let decision, _) = order.purpose {
            do {
                context.ledgerID = try ledger.record(
                    Self.ledgerRule(
                        program: context.program, endpoint: snapshot.endpoint, action: context.action,
                        duration: context.wanted, now: wall.now),
                    decision, at: wall.now)
            } catch {
                return abortReport(&context, .unavailable("the ledger is unreadable: \(error)"))
            }
        }
        let intent = PressIntent(
            operation: makeOperation(), lulu: context.token.lulu,
            fingerprint: snapshot.id.fingerprint, program: context.program,
            path: context.program?.path ?? snapshot.path,
            endpoint: snapshot.endpoint, action: context.action, duration: context.wanted,
            time: wall.now, ruleIDsBefore: context.beforeRules.map(\.uuid),
            ledgerID: context.ledgerID, byOwner: context.byOwner)
        context.intent = intent
        var intentState = journalState
        intentState.intent = intent
        intentState.pressed.append(
            PressedMark(lulu: context.token.lulu, fingerprint: snapshot.id.fingerprint))
        guard saveJournal(intentState) else {
            unsent.insert(intent.operation)
            // The write may have landed before its flush failed. Keep the intent when the
            // journal actually holds it, so the abort path removes it instead of leaking it.
            context.intent =
                loadJournal()?.intent?.operation == intent.operation ? intent : nil
            return abortReport(&context, .unavailable("the journal intent could not be written"))
        }

        // The last part has no await: inside the immediate transaction, the final guard, then AXPress.
        // A busy database defers the press; the unused intent goes again.
        let policyData = self.policyData
        let policyHome = self.policyHome
        let coralSavedIDs: Set<String>
        do {
            coralSavedIDs = try ledger.coralRuleIDs()
        } catch {
            return abortReport(&context, .unavailable("the owner decisions are unreadable: \(error)"))
        }
        let outcome: FinalOutcome
        do {
            let locked = try ledger.withPressLock { locked in
                Self.finalSection(
                    locked: locked, context: context, windows: self.windows,
                    verifier: self.verifier, rulesSource: self.rulesSource, journal: self.journal,
                    session: self.session,
                    policyLoader: { Self.freshPolicyStatus(policyData: policyData, home: policyHome) },
                    savedIDs: coralSavedIDs,
                    now: self.wall.now)
            }
            guard let locked else {
                return abortReport(&context, .busy)
            }
            outcome = locked
        } catch {
            return abortReport(&context, .unavailable("the ledger is unreadable: \(error)"))
        }
        switch outcome {
        case .abort(let abort):
            return abortReport(&context, abort)
        case .attempt(let attempt):
            switch attempt {
            case .performed:
                pressedAlerts.insert(PressedKey(snapshot))
            case .notPerformed(let why):
                return abortReport(&context, .refused(why))
            case .held(let activity):
                return abortReport(&context, .held(activity))
            case .changed(let why):
                return abortReport(&context, .changed(why))
            }
        }

        // 9. Confirm.
        if context.isClose {
            return await confirmClose(&context)
        }
        if context.wanted == .once {
            return await confirmOnceAnswer(&context)
        }
        return await confirmByRule(&context)
    }

    /// Puts back the duration this press set: only with a usable session, only in the very same window
    /// and alert, and only while it still shows exactly our value; the driver also refuses while the
    /// owner is in the window. The scope is never widened again. The switch, stop file and journal are
    /// deliberately not asked: this is allowed right after `listen off`, because leaving the owner with
    /// a changed duration would be worse.
    private func putDurationBack(_ context: Context) {
        let snapshot = context.order.snapshot
        guard session.status() == .usable,
            case .reading(.full(let shown)) = windows.read(context.token), shown.id == snapshot.id,
            shown.duration == Self.shownDuration(context.wanted)
        else { return }
        _ = windows.putBack(snapshot.duration, ifStill: context.wanted, in: context.token)
    }

    /// An aborted attempt: our duration goes back (see `putDurationBack`), and an intent that was never
    /// pressed is removed with its pressed mark.
    private func abortReport(_ context: inout Context, _ abort: PressAbort) -> PressReport {
        if context.enteredDuration { putDurationBack(context) }
        var operation: String?
        if let intent = context.intent {
            unsent.insert(intent.operation)
            if (try? retireIntent(operation: intent.operation)) == nil { operation = intent.operation }
        }
        return PressReport(
            ticket: context.order.ticket, result: .notPressed(abort), operation: operation,
            ledgerID: context.ledgerID)
    }

    private func report(_ context: Context, _ result: PressResult) -> PressReport {
        PressReport(
            ticket: context.order.ticket, result: result, operation: context.intent?.operation,
            ledgerID: context.ledgerID)
    }

    private func controlAbort(_ result: ControlResult) -> PressAbort? {
        switch result {
        case .done: return nil
        case .held(let activity): return .held(activity)
        case .refused(let why): return .refused(why)
        case .changed(let why): return .changed(why)
        case .menuStuck: return .changed("the scope menu is stuck")
        }
    }

    // MARK: - Confirm

    /// Up to 10 seconds, every 250 ms, complete readings of LuLu's rules against the "before" ids.
    /// Conflicts are checked first, inside `RuleComparison`. A vanished window alone confirms nothing.
    private nonisolated(nonsending) func confirmByRule(_ context: inout Context) async -> PressReport {
        guard let intent = context.intent else {
            return abortReport(&context, .unavailable("the press intent is missing"))
        }
        let deadline = clock.now.advanced(by: .seconds(10))
        var lastProblem = "no matching rule within 10 seconds"
        while true {
            do {
                let rules = try rulesSource.rules()
                switch RuleComparison.of(
                    rules, intent: intent, windowGone: windowIsGone(context.token))
                {
                case .confirmed(let ruleID):
                    var confirmed = report(context, .confirmed(savedRuleID: ruleID))
                    // LuLu adds no rule when an identical one exists: that one this press did not cause.
                    if intent.byOwner != true, !intent.ruleIDsBefore.contains(ruleID) {
                        confirmed.causedRuleID = ruleID
                    }
                    return confirmed
                case .conflict(let why):
                    return report(context, .conflict(why))
                case .notYet:
                    break
                }
            } catch {
                lastProblem = "LuLu's rules are unreadable: \(error)"
            }
            if clock.now >= deadline {
                return report(context, .unconfirmed(lastProblem))
            }
            do {
                try await clock.sleep(until: clock.now.advanced(by: .milliseconds(250)))
            } catch {
                return report(context, .unconfirmed("confirmation was interrupted"))
            }
        }
    }

    /// A running program pressed Once saves no rule and no LuLu check can prove it. The window going
    /// away is the proof; a new rule for this program is a conflict, as with any other duration.
    private nonisolated(nonsending) func confirmOnceAnswer(_ context: inout Context) async -> PressReport {
        guard let intent = context.intent else {
            return abortReport(&context, .unavailable("the press intent is missing"))
        }
        let deadline = clock.now.advanced(by: .seconds(10))
        while true {
            if windowIsGone(context.token) {
                return report(context, .confirmed(savedRuleID: ""))
            }
            if let rules = try? rulesSource.rules(),
                case .conflict(let why) = RuleComparison.of(rules, intent: intent, windowGone: false)
            {
                return report(context, .conflict(why))
            }
            if clock.now >= deadline {
                return report(context, .unconfirmed("the window stayed after a Once press"))
            }
            do {
                try await clock.sleep(until: clock.now.advanced(by: .milliseconds(250)))
            } catch {
                return report(context, .unconfirmed("confirmation was interrupted"))
            }
        }
    }

    /// An ended program's close: the slot is free, and the press proven, as soon as the window is
    /// gone, and after 6 seconds either way. An unproven close is watched for 120 seconds.
    private nonisolated(nonsending) func confirmClose(_ context: inout Context) async -> PressReport {
        guard let intent = context.intent else {
            return abortReport(&context, .unavailable("the press intent is missing"))
        }
        let deadline = clock.now.advanced(by: .seconds(6))
        while true {
            if windowIsGone(context.token) {
                return report(context, .closed)
            }
            if clock.now >= deadline { break }
            do {
                try await clock.sleep(until: clock.now.advanced(by: .milliseconds(250)))
            } catch {
                break
            }
        }
        let watch = Watch(
            operation: intent.operation, path: intent.path, ruleIDsBefore: intent.ruleIDsBefore,
            until: intent.time.addingTimeInterval(120))
        // The book asks for the same watch with its `addWatch` effect; saving it here too keeps it
        // across a crash between this report and that effect. If saving fails, that effect retries it.
        var state = journalState
        if !state.watches.contains(where: { $0.operation == watch.operation }) {
            state.watches.append(watch)
            _ = saveJournal(state)
        }
        return report(context, .closeUnproven(watch))
    }

    /// This very window is gone: its element reports invalid, or a complete list of the same LuLu
    /// process no longer has it.
    private func windowIsGone(_ token: WindowToken) -> Bool {
        if case .invalid = windows.read(token) { return true }
        if case .success(let list) = windows.list(), list.complete, list.lulu == token.lulu {
            return !list.windows.contains(token)
        }
        return false
    }

    // MARK: - Program check and guard G

    private func programAbort(_ context: inout Context, beforeChanges: Bool) -> PressAbort? {
        let snapshot = context.order.snapshot
        if context.isClose {
            guard !snapshot.path.isEmpty, !snapshot.path.contains("…") else {
                return .refused("the path is truncated")
            }
            guard verifier.hasExited(pid: snapshot.pid) else {
                return .changed("the program is running again")
            }
            return nil
        }
        guard let verified = context.verified else {
            return .changed("the program is not verified")
        }
        guard snapshot.pid == verified.process.pid else {
            return .changed("the process id changed")
        }
        guard !beforeChanges || verifier.isUnchanged(verified) else {
            return .changed("the program changed")
        }
        return nil
    }

    /// Guard G, read anew: window and controls, policy, switch, stop file, journal, permission, lock,
    /// owner decisions, LuLu's rules, program and LuLu, and the owner's pointer and focus last.
    /// Something unreadable counts as "no".
    private func guardG(_ context: inout Context) -> PressAbort? {
        let snapshot = context.order.snapshot
        if let abort = Self.windowAbort(
            windows.read(context.token), context: context,
            scope: context.expectedScope, duration: context.expectedDuration)
        {
            return abort
        }
        if let abort = policyAbort(context.order.ticket) { return abort }
        do {
            guard try ledger.isOn() else { return .changed("switched off") }
        } catch {
            return .unavailable("the ledger is unreadable: \(error)")
        }
        if let abort = stopAbort() { return abort }
        guard loadJournal() != nil else {
            return .unavailable("the press journal is unreadable")
        }
        if let other = journalState.intent, other.operation != context.intent?.operation {
            return .busy
        }
        guard windows.isPermitted() else { return .changed("no permission for LuLu") }
        guard session.status() == .usable else { return .changed("the screen is locked") }
        do {
            let choices = try ledger.ownerChoices()
            let rules = try rulesSource.rules()
            let all = choices + RulesArchive.ownerChoices(rules, savedByCoral: try ledger.coralRuleIDs())
            if let why = Self.oppositeOwnerRule(
                among: all, action: context.action, program: context.program,
                path: snapshot.path, endpoint: snapshot.endpoint, now: wall.now)
            {
                return .ownerRule(why)
            }
        } catch {
            return .unavailable("the owner decisions are unreadable: \(error)")
        }
        if let abort = programAbort(&context, beforeChanges: false) { return abort }
        if context.verified != nil, !verifier.isUnchanged(context.verified!) {
            return .changed("the program changed")
        }
        guard windows.isUnchanged(lulu: context.token.lulu) else {
            return .changed("LuLu changed")
        }
        if let activity = windows.ownerActivity(context.token) {
            return .held(activity)
        }
        return nil
    }

    /// The guards read the policy file itself, synchronously: a press outlives every poll,
    /// so a status cached at press start could still carry a superseded policy to the button.
    /// A file that is missing, unreadable or broken loads as a problem and aborts the press.
    static func freshPolicyStatus(policyData: () throws -> Data?, home: String) -> PolicyStatus {
        var store = PolicyStore(home: home)
        do {
            if let data = try policyData() {
                store.load(data)
            } else {
                store.fail("the policy file is missing")
            }
        } catch {
            store.fail("\(error)")
        }
        return store.status
    }

    private func policyAbort(_ ticket: Ticket) -> PressAbort? {
        let status = Self.freshPolicyStatus(policyData: policyData, home: policyHome)
        if let problem = status.problem {
            return .changed("the policy does not load: \(problem)")
        }
        guard status.fingerprint == ticket.policy else {
            return .changed("the policy changed")
        }
        return nil
    }

    private func stopAbort() -> PressAbort? {
        do {
            guard try journal.stopRecord() == nil else { return .changed("Coral is stopped") }
        } catch {
            return .unavailable("the stop file is unreadable: \(error)")
        }
        return nil
    }

    private static func windowAbort(
        _ read: WindowRead, context: Context, scope: RuleScope, duration: ShownDuration
    ) -> PressAbort? {
        let expected = context.order.snapshot
        switch read {
        case .invalid:
            return .windowGone
        case .reading(.unreadable(_, let reason)):
            return .unavailable("the window could not be read: \(reason)")
        case .reading(.collapsed):
            return .changed("the details were closed")
        case .reading(.full(let snapshot)):
            guard snapshot.id == expected.id else { return .changed("the alert changed") }
            guard snapshot.pid == expected.pid, snapshot.path == expected.path,
                snapshot.timeStamp == expected.timeStamp, snapshot.endpoint == expected.endpoint
            else {
                return .changed("the alert changed")
            }
            guard snapshot.scope == scope else { return .changed("the scope changed") }
            guard snapshot.duration == duration else { return .changed("the duration changed") }
            return nil
        }
    }

    // MARK: - The last part, inside the transaction (no await anywhere in this section)

    private static func finalSection(
        locked: LockedLedger, context: Context, windows: any WindowDriver,
        verifier: any ProgramVerifier, rulesSource: any RulesSource, journal: any Journal,
        session: any SessionState, policyLoader: @Sendable () -> PolicyStatus,
        savedIDs: Set<String>, now: Date
    ) -> FinalOutcome {
        guard locked.isOn else { return .abort(.changed("switched off")) }
        if let abort = finalGuard(
            locked: locked, context: context, windows: windows, verifier: verifier,
            rulesSource: rulesSource, journal: journal, session: session,
            policyLoader: policyLoader, savedIDs: savedIDs, now: now)
        {
            return .abort(abort)
        }
        return .attempt(
            windows.press(context.action, in: context.token) {
                lastRefusal(
                    context: context, verifier: verifier, rulesSource: rulesSource, journal: journal,
                    session: session, policyLoader: policyLoader)
            })
    }

    /// G once more: both processes' start times, paths and file stamps, LuLu's rules unchanged since
    /// step 7, and session, permission and pointer last.
    private static func finalGuard(
        locked: LockedLedger, context: Context, windows: any WindowDriver,
        verifier: any ProgramVerifier, rulesSource: any RulesSource, journal: any Journal,
        session: any SessionState, policyLoader: @Sendable () -> PolicyStatus,
        savedIDs: Set<String>, now: Date
    ) -> PressAbort? {
        let snapshot = context.order.snapshot
        if let abort = windowAbort(
            windows.read(context.token), context: context, scope: context.expectedScope,
            duration: context.expectedDuration)
        {
            return abort
        }
        let status = policyLoader()
        if let problem = status.problem {
            return .changed("the policy does not load: \(problem)")
        }
        guard status.fingerprint == context.order.ticket.policy else {
            return .changed("the policy changed")
        }
        do {
            guard try journal.stopRecord() == nil else { return .changed("Coral is stopped") }
        } catch {
            return .unavailable("the stop file is unreadable: \(error)")
        }
        do {
            let loaded = try journal.load()
            guard loaded.intent?.operation == context.intent?.operation else {
                return .busy
            }
        } catch {
            return .unavailable("the press journal is unreadable: \(error)")
        }
        if context.isClose {
            guard verifier.hasExited(pid: snapshot.pid) else {
                return .changed("the program is running again")
            }
        } else if let verified = context.verified {
            guard verifier.isUnchanged(verified) else {
                return .changed("the program changed")
            }
        }
        guard windows.isUnchanged(lulu: context.token.lulu) else {
            return .changed("LuLu changed")
        }
        let rules: [LuLuRule]
        do {
            rules = try rulesSource.rules()
        } catch {
            return .unavailable("LuLu's rules are unreadable: \(error)")
        }
        guard Set(rules) == Set(context.beforeRules) else {
            return .changed("LuLu's rules changed")
        }
        if let why = oppositeOwnerRule(
            among: locked.ownerChoices
                + RulesArchive.ownerChoices(rules, savedByCoral: savedIDs),
            action: context.action, program: context.program, path: snapshot.path,
            endpoint: snapshot.endpoint, now: now)
        {
            return .ownerRule(why)
        }
        guard session.status() == .usable else { return .changed("the screen is locked") }
        guard windows.isPermitted() else { return .changed("no permission for LuLu") }
        if let activity = windows.ownerActivity(context.token) {
            return .held(activity)
        }
        return nil
    }

    /// What can still change while the driver walks the window after the final guard, and is cheap
    /// to ask again: the session, the stop file, the policy file, and for a close that the program is
    /// still gone and no Allow rule for its path has appeared.
    private static func lastRefusal(
        context: Context, verifier: any ProgramVerifier, rulesSource: any RulesSource,
        journal: any Journal, session: any SessionState, policyLoader: @Sendable () -> PolicyStatus
    ) -> String? {
        guard session.status() == .usable else { return "the screen is locked" }
        do {
            guard try journal.stopRecord() == nil else { return "Coral is stopped" }
        } catch {
            return "the stop file is unreadable: \(error)"
        }
        let policy = policyLoader()
        guard policy.problem == nil, policy.fingerprint == context.order.ticket.policy else {
            return "the policy changed"
        }
        guard context.isClose else { return nil }
        guard verifier.hasExited(pid: context.order.snapshot.pid) else {
            return "the program is running again"
        }
        do {
            // LuLu's own Rules window is not held off by the transaction.
            let path = LuLuPathForm.normalized(context.order.snapshot.path)
            let before = Set(context.beforeRules)
            if try rulesSource.rules().contains(where: {
                !$0.disabled && $0.action == .allow && !before.contains($0)
                    && (LuLuPathForm.normalized($0.path) == path
                        || LuLuPathForm.normalized($0.key) == path)
            }) {
                return "an Allow rule for this program appeared"
            }
        } catch {
            return "LuLu's rules are unreadable: \(error)"
        }
        return nil
    }

    // MARK: - Owner rules

    /// An enabled permanent rule of the owner with the opposite action, for this program, covering
    /// the shown host or address and the port, wildcards included. It always wins.
    static func oppositeOwnerRule(
        among choices: [OwnerChoice], action: RuleAction, program: Program?, path: String,
        endpoint: Endpoint, now: Date
    ) -> String? {
        let opposite: RuleAction = action == .allow ? .block : .allow
        for choice in choices where choice.action == opposite && choice.expiration == nil {
            guard isFor(choice, program: program, path: path) else { continue }
            guard covers(choice, endpoint) else { continue }
            return "you saved a permanent \(opposite.rawValue) rule for this connection"
        }
        return nil
    }

    private static func isFor(_ choice: OwnerChoice, program: Program?, path: String) -> Bool {
        if let program {
            if !choice.key.isEmpty {
                if choice.key == program.key { return true }
                if choice.key.hasPrefix("/"), program.key.hasPrefix("/"),
                    LuLuPathForm.normalized(choice.key)
                        == LuLuPathForm.normalized(program.key)
                {
                    return true
                }
            }
            guard choice.action == .block || choice.key.isEmpty else { return false }
            if !program.name.isEmpty, choice.action == .block, choice.path == program.name {
                return true
            }
        } else if !choice.key.isEmpty,
            LuLuPathForm.normalized(choice.key) == LuLuPathForm.normalized(path)
        {
            return true
        }
        return !choice.path.isEmpty
            && LuLuPathForm.normalized(choice.path) == LuLuPathForm.normalized(path)
    }

    private static func covers(_ choice: OwnerChoice, _ endpoint: Endpoint) -> Bool {
        guard choice.port == "*" || choice.port == String(endpoint.port) else { return false }
        let host = normalizedHost(choice.host)
        if host == "*" { return true }
        if host.contains("/") { return cidrCovers(host, endpoint) }
        let shown = normalizedHost(endpoint.shown)
        if host == shown { return true }
        if let address = endpoint.address, host == normalizedHost(address) { return true }
        if host.hasPrefix("*.") {
            let suffix = String(host.dropFirst(2))
            return shown == suffix || shown.hasSuffix("." + suffix)
        }
        if host.contains("*") { return glob(host, shown) }
        if host.contains(where: { "^$[]()+?|\\".contains($0) }) {
            // A pattern that cannot be evaluated here counts as covering: refusing a press is the
            // safe side, and the owner's pattern rules are shown exactly as he saved them.
            return true
        }
        return false
    }

    private static func cidrCovers(_ host: String, _ endpoint: Endpoint) -> Bool {
        let parts = host.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let base = IPAddress(String(parts[0])), let prefix = Int(parts[1]),
            let addressText = endpoint.address, let address = IPAddress(addressText),
            base.bytes.count == address.bytes.count, prefix >= 0,
            prefix <= base.bytes.count * 8
        else { return false }
        let whole = prefix / 8
        guard base.bytes[..<whole] == address.bytes[..<whole] else { return false }
        let rest = prefix % 8
        return rest == 0 || (base.bytes[whole] ^ address.bytes[whole]) >> (8 - rest) == 0
    }

    private static func glob(_ pattern: String, _ text: String) -> Bool {
        let pattern = Array(pattern.utf8)
        let text = Array(text.utf8)
        var p = 0
        var t = 0
        var retry: (p: Int, t: Int)?
        while t < text.count {
            if p < pattern.count && pattern[p] == UInt8(ascii: "*") {
                p += 1
                retry = (p, t)
            } else if p < pattern.count && pattern[p] == text[t] {
                p += 1
                t += 1
            } else if let last = retry {
                p = last.p
                t = last.t + 1
                retry = (p, t)
            } else {
                return false
            }
        }
        return pattern[p...].allSatisfy { $0 == UInt8(ascii: "*") }
    }

    // MARK: - Small helpers

    static func shownDuration(_ duration: RuleDuration) -> ShownDuration {
        switch duration {
        case .always: return .always
        case .once: return .once
        case .hours(let hours): return .expires(hours: hours, minutes: 0)
        }
    }

    private static func ledgerRule(
        program: Program?, endpoint: Endpoint, action: RuleAction, duration: RuleDuration, now: Date
    ) -> LuLuRule {
        guard let program else {
            return LuLuRule(
                uuid: "", key: "", path: "", name: "", signer: .unsigned, host: endpoint.shown,
                port: String(endpoint.port), action: action)
        }
        let host = endpoint.shown == "unknown" ? (endpoint.address ?? endpoint.shown) : endpoint.shown
        let expiration: Int?
        switch duration {
        case .always: expiration = nil
        case .once: expiration = nil
        case .hours(let hours): expiration = Int(now.timeIntervalSince1970) + hours * 3600
        }
        return LuLuRule(
            uuid: "", key: program.key, path: program.path, name: program.name,
            signer: program.signer, host: host, port: String(endpoint.port), action: action,
            kind: 3, matchType: .exact, disabled: false,
            created: Int(now.timeIntervalSince1970), scope: 1, expiration: expiration,
            temporary: duration != .always)
    }

    /// The journal file, with what is held in memory put back after it could not be read.
    private func readJournal() throws -> JournalState {
        do {
            let loaded = try journal.load()
            return journalLost ? loaded.restoring(journalState) : loaded
        } catch {
            journalLost = true
            throw error
        }
    }

    /// Why the journal cannot be read, asked on every poll.
    public func journalProblem() -> String? {
        do {
            _ = try readJournal()
            return nil
        } catch {
            return "\(error)"
        }
    }

    private func loadJournal() -> JournalState? {
        guard let loaded = try? readJournal() else { return nil }
        journalState = loaded
        return loaded
    }

    private func saveJournal(_ state: JournalState) -> Bool {
        do {
            try journal.save(state)
            journalState = state
            journalLost = false
            return true
        } catch {
            return false
        }
    }

    private func mutateJournal(_ change: (inout JournalState) -> Void) throws {
        var state: JournalState
        do {
            state = try readJournal()
        } catch {
            // It is still true, and goes back with the rest.
            change(&journalState)
            throw error
        }
        let before = state
        change(&state)
        if state != before || journalLost {
            try journal.save(state)
            journalLost = false
        }
        journalState = state
    }

    // MARK: - Journal effects the listener carries out

    /// Removes the intent once its result or the stop file is safely stored. The intent of a press
    /// that was never sent takes its one pressed mark with it; a sent press keeps its mark.
    public func retireIntent(operation: String) throws {
        let neverSent = unsent.contains(operation)
        try mutateJournal { state in
            guard let intent = state.intent, intent.operation == operation else { return }
            state.intent = nil
            let mark = PressedMark(lulu: intent.lulu, fingerprint: intent.fingerprint)
            if neverSent, let index = state.pressed.firstIndex(of: mark) {
                state.pressed.remove(at: index)
            }
        }
    }

    /// The window is proven gone: one pressed mark goes, never more than one per call.
    public func forgetPressed(_ mark: PressedMark) throws {
        try mutateJournal { state in
            if let index = state.pressed.firstIndex(of: mark) {
                state.pressed.remove(at: index)
            }
        }
    }

    public func addWatch(_ watch: Watch) throws {
        try mutateJournal { state in
            if !state.watches.contains(where: { $0.operation == watch.operation }) {
                state.watches.append(watch)
            }
        }
    }

    public func endWatch(operation: String) throws {
        try mutateJournal { state in
            state.watches.removeAll { $0.operation == operation }
        }
    }

    /// Stores the stop. The caller keeps it in memory when storing fails and keeps the intent.
    public func recordStop(reason: String) throws {
        try journal.saveStop(StopRecord(reason: reason, at: wall.now, pid: pid))
    }

    /// Whether a watched path got a new Block rule. Unreadable rules stay unreadable, never clear.
    public func checkWatch(_ watch: Watch) -> WatchResult {
        if wall.now >= watch.until { return .expired }
        let rules: [LuLuRule]
        do {
            rules = try rulesSource.rules()
        } catch {
            return .unreadable
        }
        let before = Set(watch.ruleIDsBefore)
        for rule in rules
        where !rule.disabled && rule.action == .block && rule.path == watch.path
            && !before.contains(rule.uuid)
        {
            return .ruleAppeared(rule.uuid)
        }
        return .clear
    }

    // MARK: - Restart recovery

    /// Works the journal off before the first window is read. A proven press is completed in the
    /// ledger once; an interrupted Once becomes a watch and stays marked pressed; anything else
    /// stops Coral, the stop file first, and only then is the intent removed. A damaged journal
    /// stops Coral until the owner has looked and removed the file; `listen on` cannot skip this.
    public func recover() -> PressRecovery {
        guard !pressing else {
            return PressRecovery(state: journalState, failure: "a press is running")
        }
        let loaded: JournalState
        do {
            loaded = try readJournal()
        } catch {
            return PressRecovery(state: JournalState(), damaged: "\(error)")
        }
        if journalLost, !saveJournal(loaded) {
            return PressRecovery(state: loaded, failure: "the press journal could not be written")
        }
        journalState = loaded
        let now = wall.now

        if let operation = loaded.intent?.operation, unsent.contains(operation) {
            do {
                try retireIntent(operation: operation)
            } catch {
                return PressRecovery(state: loaded, failure: "the press journal could not be written")
            }
        }
        var state = journalState
        let keptWatches = state.watches.filter { $0.until > now }
        if keptWatches.count != state.watches.count {
            state.watches = keptWatches
            guard saveJournal(state) else {
                return PressRecovery(
                    state: loaded, failure: "the press journal could not be written")
            }
        }
        guard let intent = state.intent else {
            return PressRecovery(state: state)
        }
        let mark = PressedMark(lulu: intent.lulu, fingerprint: intent.fingerprint)

        if intent.duration == .once {
            var next = state
            next.intent = nil
            if !next.pressed.contains(mark) { next.pressed.append(mark) }
            let until = intent.time.addingTimeInterval(120)
            if until > now, !next.watches.contains(where: { $0.operation == intent.operation }) {
                next.watches.append(
                    Watch(
                        operation: intent.operation, path: intent.path,
                        ruleIDsBefore: intent.ruleIDsBefore, until: until))
            }
            guard saveJournal(next) else {
                return PressRecovery(
                    state: state, failure: "the press journal could not be written")
            }
            return PressRecovery(state: next)
        }

        let comparison: RuleComparison
        let rulesProblem: String?
        do {
            let rules = try rulesSource.rules()
            comparison = RuleComparison.of(rules, intent: intent, windowGone: false)
            rulesProblem = nil
        } catch {
            comparison = .notYet
            rulesProblem = "LuLu's rules are unreadable: \(error)"
        }
        switch comparison {
        case .confirmed(let ruleID):
            if let ledgerID = intent.ledgerID {
                do {
                    try ledger.markApplied(ledgerID, savedRuleID: ruleID)
                } catch {
                    return PressRecovery(
                        state: state, failure: "the ledger could not be updated: \(error)")
                }
            }
            // Recovery proves only a rule that was not there before the press.
            // A journal that does not say (written before it could) claims nothing.
            if intent.byOwner == false {
                do {
                    try ledger.addCoralRule(ruleID, entry: intent.ledgerID, at: now)
                } catch {
                    return PressRecovery(
                        state: state, failure: "the ledger could not be updated: \(error)")
                }
            }
            var next = state
            next.intent = nil
            if !next.pressed.contains(mark) { next.pressed.append(mark) }
            guard saveJournal(next) else {
                return PressRecovery(
                    state: state, failure: "the press journal could not be written")
            }
            return PressRecovery(
                state: next,
                completed: [
                    RecoveredPress(
                        operation: intent.operation, action: intent.action, savedRuleID: ruleID,
                        ledgerID: intent.ledgerID, program: intent.program,
                        endpoint: intent.endpoint, duration: intent.duration,
                        causedRuleID: intent.byOwner == false ? ruleID : nil)
                ])
        case .notYet, .conflict:
            let detail: String
            switch comparison {
            case .conflict(let why): detail = why
            default: detail = rulesProblem ?? "no matching rule"
            }
            let reason =
                "a press was not confirmed after a restart (operation \(intent.operation)): \(detail)"
            do {
                try journal.saveStop(StopRecord(reason: reason, at: now, pid: pid))
            } catch {
                return PressRecovery(
                    state: state, failure: "the stop file could not be written: \(error)")
            }
            var next = state
            next.intent = nil
            if !next.pressed.contains(mark) { next.pressed.append(mark) }
            if saveJournal(next) {
                return PressRecovery(state: next, stopReason: reason)
            }
            return PressRecovery(
                state: state, stopReason: reason,
                failure: "the press journal could not be written")
        }
    }
}
