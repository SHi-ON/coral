import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

private enum PutBackCase: Sendable {
    case switchedOff, locked, otherAlert
}

/// Stands in for the listener's queue: presses started beside a test all run here.
@globalActor private actor PressSide {
    static let shared = PressSide()
}

/// Test-only: the press is only ever entered on `PressSide`.
private struct PressBox: @unchecked Sendable {
    let press: Press
}

@Suite struct PressTests {
    private static let lulu = ProcessIdentity(pid: 500, startSeconds: 10, startMicroseconds: 20)
    private static let programPath = "/opt/invented/tool"
    private static let program = Program(
        key: "/opt/invented/tool", path: "/opt/invented/tool", name: "tool", signer: .unsigned)
    /// Two invented policy files. Press reads the file itself at every guard, so the harness
    /// hands it bytes and the ticket carries the fingerprint of the first one.
    private static let policyV1 = Data("statement = \"invented one\"\non_undecided = \"leave\"\n".utf8)
    private static let policyV2 = Data("statement = \"invented two\"\non_undecided = \"leave\"\n".utf8)
    private static var policyFingerprint: String { Fingerprint.of(bytes: policyV1) }

    /// The window driver as the real one behaves: a successful scope or duration change is read back
    /// in the next reading. Hooks run before the fake answers, so a test can move the world between
    /// two steps of the press.
    private final class HookWindows: WindowDriver, @unchecked Sendable {
        let fake: FakeWindowDriver
        var beforeSelectScope: (() -> Void)?
        var beforeSetDuration: (() -> Void)?
        var afterSetDuration: (() -> Void)?
        var beforePress: (() -> Void)?
        var afterPress: (() -> Void)?

        init(fake: FakeWindowDriver) { self.fake = fake }

        func isPermitted() -> Bool { fake.isPermitted() }
        func requestPermission() { fake.requestPermission() }
        func list() -> Result<WindowList, WindowsUnavailable> { fake.list() }
        func read(_ window: WindowToken) -> WindowRead { fake.read(window) }
        func isUnchanged(lulu: ProcessIdentity) -> Bool { fake.isUnchanged(lulu: lulu) }
        func ownerActivity(_ window: WindowToken) -> OwnerActivity? { fake.ownerActivity(window) }
        func openDetails(_ window: WindowToken) -> ControlResult { fake.openDetails(window) }

        func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
            beforeSelectScope?()
            let result = fake.selectRemoteEndpoint(window)
            if result == .done { update(window) { $0.scope = .remoteEndpoint } }
            return result
        }

        func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
            beforeSetDuration?()
            let result = fake.setDuration(duration, in: window)
            if result == .done { update(window) { $0.duration = Self.shown(duration) } }
            afterSetDuration?()
            return result
        }

        func putBack(
            _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
        ) -> ControlResult {
            // As the real driver: restore only while the window still shows exactly our value.
            var stillOurs = false
            fake.state.update { state in
                for reading in state.windows {
                    if case .full(let snapshot) = reading, snapshot.id.window == window {
                        stillOurs = snapshot.duration == Self.shown(ours)
                    }
                }
            }
            guard stillOurs else { return .changed("the value is no longer Coral's") }
            let result = fake.putBack(original, ifStill: ours, in: window)
            if result == .done { update(window) { $0.duration = original } }
            return result
        }

        func press(
            _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
        ) -> PressAttempt {
            beforePress?()
            let attempt = fake.press(action, in: window, unless: refusal)
            afterPress?()
            return attempt
        }

        private func update(_ window: WindowToken, _ change: (inout AlertSnapshot) -> Void) {
            fake.state.update { state in
                for index in state.windows.indices {
                    if case .full(var snapshot) = state.windows[index],
                        snapshot.id.window == window
                    {
                        change(&snapshot)
                        state.windows[index] = .full(snapshot)
                    }
                }
            }
        }

        private static func shown(_ duration: RuleDuration) -> ShownDuration {
            switch duration {
            case .always: return .always
            case .once: return .once
            case .hours(let hours): return .expires(hours: hours, minutes: 0)
            }
        }
    }

    /// Wraps the fake verifier so a test can move the world during the step-7 re-check.
    private final class HookVerifier: ProgramVerifier, @unchecked Sendable {
        let fake: FakeProgramVerifier
        var onVerify: (() -> Void)?

        init(fake: FakeProgramVerifier) { self.fake = fake }

        func verify(_ request: VerificationRequest) async -> VerificationOutcome {
            onVerify?()
            return await fake.verify(request)
        }

        func isUnchanged(_ program: VerifiedProgram) -> Bool { fake.isUnchanged(program) }
        func hasExited(pid: Int32) -> Bool { fake.hasExited(pid: pid) }
    }

    private struct HookSaveError: Error {}

    /// Wraps the fake journal so a test can fail one save the way a real write can fail:
    /// before anything lands, or after the rename landed but the flush threw.
    private final class HookJournal: Journal, @unchecked Sendable {
        enum Fault { case failRemovalOnce, failAfterApplyOnce }

        let fake: FakeJournal
        var fault: Fault?

        init(fake: FakeJournal) { self.fake = fake }

        func load() throws -> JournalState { try fake.load() }

        func save(_ state: JournalState) throws {
            if fault == .failRemovalOnce, state.intent == nil {
                fault = nil
                throw HookSaveError()
            }
            if fault == .failAfterApplyOnce {
                fault = nil
                try fake.save(state)
                throw HookSaveError()
            }
            try fake.save(state)
        }

        func stopRecord() throws -> StopRecord? { try fake.stopRecord() }
        func saveStop(_ record: StopRecord) throws { try fake.saveStop(record) }
        func removeStop() throws { try fake.removeStop() }
    }

    private final class HookLedger: LedgerStore, @unchecked Sendable {
        let fake: FakeLedgerStore
        var beforePressLock: (() -> Void)?

        init(fake: FakeLedgerStore) { self.fake = fake }

        func isOn() throws -> Bool { try fake.isOn() }
        func setOn(_ on: Bool) throws { try fake.setOn(on) }
        func timesSwitchedOn() throws -> Int { try fake.timesSwitchedOn() }
        func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64 {
            try fake.record(rule, decision, at: date)
        }
        func markApplied(_ id: Int64, savedRuleID: String?) throws {
            try fake.markApplied(id, savedRuleID: savedRuleID)
        }
        func entry(_ id: Int64) throws -> LedgerEntry? { try fake.entry(id) }
        func entry(for connection: ConnectionKey) throws -> LedgerEntry? { try fake.entry(for: connection) }
        func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry] {
            try fake.entries(verdict: verdict, limit: limit)
        }
        func history(_ id: Int64) throws -> [LedgerHistory] { try fake.history(id) }
        func ownerChoices() throws -> [OwnerChoice] { try fake.ownerChoices() }
        func coralRuleIDs() throws -> Set<String> { try fake.coralRuleIDs() }
        func addCoralRule(_ ruleID: String, entry: Int64?, at date: Date) throws {
            try fake.addCoralRule(ruleID, entry: entry, at: date)
        }
        func removeOwnerDecision(_ id: Int64) throws { try fake.removeOwnerDecision(id) }
        func revision() throws -> Int64 { try fake.revision() }
        func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value? {
            beforePressLock?()
            return try fake.withPressLock(body)
        }
    }

    private final class Harness {
        let clock = FakeClock()
        let windowsFake = FakeWindowDriver(clock: FakeClock())
        let verifier: FakeProgramVerifier
        let rules = FakeRulesSource(clock: FakeClock())
        let ledgerFake: FakeLedgerStore
        let journal = FakeJournal(clock: FakeClock())
        let session = FakeSessionState(clock: FakeClock())
        let policyFile = Locked<Data?>(PressTests.policyV1)
        let windows: HookWindows
        let verifierHook: HookVerifier
        let ledger: HookLedger
        let folder = try! TemporaryFolder()
        var lockFile: URL { folder.url.appending(path: "press.lock") }
        let operations = Locked(0)
        let press: Press

        /// With `policyAt`, the press reads that file, as the listener does.
        init(policyAt: URL? = nil) {
            // One clock for the fakes whose faults sleep on it, and the press itself the harness clock.
            let clock = self.clock
            verifier = FakeProgramVerifier(clock: clock)
            ledgerFake = FakeLedgerStore(clock: clock)
            windowsFake.state.update { $0.lulu = PressTests.lulu }
            let windowsFake = self.windowsFake
            let ledgerFake = self.ledgerFake
            windows = HookWindows(fake: windowsFake)
            verifierHook = HookVerifier(fake: verifier)
            ledger = HookLedger(fake: ledgerFake)
            let policyFile = self.policyFile
            let operations = self.operations
            let rules = self.rules
            let journal = self.journal
            let session = self.session
            let verifierHook = self.verifierHook
            let windowsAny = self.windows
            let ledgerAny = self.ledger
            let lockFile = folder.url.appending(path: "press.lock")
            press = Press(
                windows: windowsAny, verifier: verifierHook, rules: rules, ledger: ledgerAny,
                journal: journal, session: session, clock: clock, wall: clock.wall,
                policyData: {
                    if let policyAt { return try PrivateFile.readPolicy(policyAt) }
                    return policyFile.value
                }, policyHome: "/invented/home", lockFile: lockFile,
                makeOperation: {
                    let next = operations.update { count in
                        count += 1
                        return count
                    }
                    return "op-\(next)"
                },
                pid: 999)
        }

        /// A new press over the same fakes, as after a restart. The policy closure captures the
        /// file store, never the harness.
        /// The old process is gone and with it its press lock, which here another file stands for.
        func restarted() -> Press {
            let policyFile = self.policyFile
            return Press(
                windows: self.windows, verifier: self.verifierHook, rules: self.rules,
                ledger: self.ledger, journal: self.journal, session: self.session,
                clock: self.clock, wall: self.clock.wall,
                policyData: { policyFile.value }, policyHome: "/invented/home",
                lockFile: folder.url.appending(path: "restarted.lock"), pid: 999)
        }

        func snapshot(
            number: UInt64 = 1, pid: Int32 = 4242, stamp: String = "10:00:01",
            scope: RuleScope = .process, duration: ShownDuration = .always,
            shown: String = "example.com", path: String = PressTests.programPath
        ) -> AlertSnapshot {
            let endpoint = Endpoint(shown: shown, address: "192.0.2.10", port: 443, transport: "TCP")
            let window = WindowToken(lulu: PressTests.lulu, number: number)
            let fingerprint = AlertID.fingerprint(
                pid: pid, path: path, endpoint: endpoint, timeStamp: stamp)
            return AlertSnapshot(
                id: AlertID(window: window, fingerprint: fingerprint), pid: pid, name: "tool",
                path: path, args: "--fetch", timeStamp: stamp, endpoint: endpoint, scope: scope,
                duration: duration)
        }

        func verified(pid: Int32 = 4242) -> VerifiedProgram {
            VerifiedProgram(
                program: PressTests.program,
                process: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0),
                file: FileStamp(device: 1, inode: 2, size: 3, modified: 100, changed: 100))
        }

        func allow(_ snapshot: AlertSnapshot, duration: RuleDuration = .always) -> PressOrder {
            let decision = Decision(
                verdict: .allow, source: .policy, reason: "policy allows", duration: duration)
            return PressOrder(
                ticket: Ticket(alert: snapshot.id, generation: 1, policy: PressTests.policyFingerprint),
                snapshot: snapshot, purpose: .answer(decision, verified(pid: snapshot.pid)))
        }

        func block(_ snapshot: AlertSnapshot, duration: RuleDuration = .always) -> PressOrder {
            let decision = Decision(
                verdict: .block, source: .policy, reason: "policy blocks", duration: duration)
            return PressOrder(
                ticket: Ticket(alert: snapshot.id, generation: 1, policy: PressTests.policyFingerprint),
                snapshot: snapshot, purpose: .answer(decision, verified(pid: snapshot.pid)))
        }

        func close(_ snapshot: AlertSnapshot) -> PressOrder {
            PressOrder(
                ticket: Ticket(alert: snapshot.id, generation: 1, policy: PressTests.policyFingerprint),
                snapshot: snapshot, purpose: .closeEnded)
        }

        /// One live alert, ready to press: verified, on, rules empty.
        func ready(number: UInt64 = 1, scope: RuleScope = .process, closes: Bool = true) -> AlertSnapshot {
            let snapshot = snapshot(number: number, scope: scope)
            windowsFake.state.update {
                $0.windows = [.full(snapshot)]
                $0.closesOnPress = closes
            }
            verifier.state.update {
                $0.outcomes[snapshot.pid] = .verified(verified(pid: snapshot.pid))
            }
            ledgerFake.state.update { $0.on = true }
            return snapshot
        }

        func savedRule(
            _ uuid: String = "saved-1", action: RuleAction = .allow, host: String = "example.com",
            port: String = "443", scope: Int? = 1, expiration: Int? = nil, temporary: Bool = false,
            created: Int = 1_800_000_100, path: String = PressTests.programPath
        ) -> LuLuRule {
            LuLuRule(
                uuid: uuid, key: PressTests.program.key, path: path, name: "tool",
                signer: .unsigned, host: host, port: port, action: action, kind: 3,
                matchType: .exact, disabled: false, created: created, scope: scope,
                expiration: expiration, pid: nil, temporary: temporary)
        }

        /// A press that runs beside the test, on one actor like the listener's presses.
        func start(_ order: PressOrder) -> Task<PressReport, Never> {
            let box = PressBox(press: press)
            return Task { @PressSide in await box.press.press(order) }
        }

        var changes: [FakeWindowDriver.Change] { windowsFake.state.value.changes }
        var presses: [FakeWindowDriver.Change] {
            changes.filter { if case .press = $0 { true } else { false } }
        }
        var journalState: JournalState { journal.state.value.journal }
        var stopRecord: StopRecord? { journal.state.value.stop }

        func showSavedRule(_ rule: LuLuRule) {
            rules.state.update { $0.append(rule) }
        }
    }

    private func abort(_ report: PressReport) -> PressAbort? {
        if case .notPressed(let abort) = report.result { return abort }
        return nil
    }

    private func isChanged(_ abort: PressAbort?) -> Bool {
        if case .changed = abort { return true }
        return false
    }

    private func journalIsClean(_ h: Harness) -> Bool {
        h.journalState.intent == nil && h.journalState.pressed.isEmpty
    }

    // MARK: - Happy paths and confirmation

    @Test("An allowed alert is scoped, recorded not applied, pressed and confirmed by its new rule")
    func allowedConfirmed() async throws {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
        #expect(report.operation == "op-1")
        #expect(report.ledgerID != nil)
        #expect(h.presses == [.press(.allow, snapshot.id.window)])
        #expect(h.changes.contains(.selectRemoteEndpoint(snapshot.id.window)))
        let entry = try h.ledgerFake.entry(report.ledgerID!)
        #expect(entry != nil)
        if let entry {
            #expect(!entry.applied, "the ledger must not claim the press before the book records it")
        }
        #expect(h.journalState.intent?.operation == "op-1", "the intent stays until its record is stored")
        #expect(h.journalState.pressed.count == 1)
        try h.press.retireIntent(operation: "op-1")
        #expect(h.journalState.intent == nil)
        #expect(h.journalState.pressed.count == 1, "the mark goes only when the window is proven gone")
    }

    @Test("P01: scope already Remote Endpoint opens no menu")
    func scopeAlreadyRemote() async {
        let h = Harness()
        let snapshot = h.ready(scope: .remoteEndpoint)
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
        #expect(!h.changes.contains(.selectRemoteEndpoint(snapshot.id.window)))
    }

    @Test("A blocked alert records no ledger entry and is confirmed by its rule")
    func blockedConfirmed() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule(action: .block)) }
        let report = await h.press.press(h.block(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
        #expect(report.ledgerID == nil)
        #expect(h.ledgerFake.state.value.entries.isEmpty)
        #expect(h.presses == [.press(.block, snapshot.id.window)])
    }

    @Test("P12: a press that errors still confirms when the rule was saved")
    func pressErrorRuleSaved() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windowsFake.faults.set(.fail("invented accessibility error"), on: .press)
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
        #expect(h.presses.count == 1)
    }

    @Test("P13: a press that errors and saves no rule is unconfirmed, intent kept for the stop")
    func pressErrorNoRule() async {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        h.windowsFake.faults.set(.fail("invented accessibility error"), on: .press)
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: .seconds(11))
        let report = await task.value
        guard case .unconfirmed = report.result else {
            Issue.record("expected unconfirmed, got \(report.result)")
            return
        }
        #expect(report.operation == "op-1")
        #expect(h.journalState.intent?.operation == "op-1")
        #expect(h.stopRecord == nil, "the stop file is the book's effect, stored before the intent goes")
    }

    @Test("P14: LuLu saving host * for this program is a conflict, not a confirmation")
    func wrongRuleConflicts() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule(host: "*")) }
        let report = await h.press.press(h.allow(snapshot))
        guard case .conflict = report.result else {
            Issue.record("expected conflict, got \(report.result)")
            return
        }
        #expect(report.operation == "op-1")
    }

    @Test("P15: an opposite rule beside the intended one conflicts even though the right rule exists")
    func oppositeBesideRightConflicts() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in
            h?.showSavedRule(h!.savedRule())
            h?.showSavedRule(h!.savedRule("opposite", action: .block))
        }
        let report = await h.press.press(h.allow(snapshot))
        guard case .conflict = report.result else {
            Issue.record("expected conflict, got \(report.result)")
            return
        }
    }

    @Test("P21: a timed rule confirms inside the expiry tolerance and conflicts at 1 hour or past 24 hours")
    func timedExpiry() async {
        for (expiry, confirms) in [(23 * 3600, true), (3600, false), (25 * 3600, false)] {
            let h = Harness()
            let snapshot = h.ready()
            let rule = h.savedRule(
                expiration: 1_800_000_000 + expiry, temporary: true)
            h.windows.afterPress = { [weak h] in h?.showSavedRule(rule) }
            let report = await h.press.press(h.allow(snapshot, duration: .hours(23)))
            if confirms {
                #expect(report.result == .confirmed(savedRuleID: "saved-1"), "expiry \(expiry)")
            } else if case .conflict = report.result {
                // expected
            } else {
                Issue.record("expiry \(expiry): expected conflict, got \(report.result)")
            }
            #expect(h.presses.count == 1)
        }
    }

    @Test("P22: a rule saved days ago never confirms, however the window went")
    func oldRuleNeverConfirms() async {
        let h = Harness()
        let snapshot = h.ready()
        h.showSavedRule(h.savedRule("old", created: 1_800_000_000 - 3 * 86_400))
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: .seconds(11))
        let report = await task.value
        guard case .unconfirmed = report.result else {
            Issue.record("expected unconfirmed, got \(report.result)")
            return
        }
    }

    @Test("P39: the window vanishing with no rule confirms nothing")
    func vanishedWindowConfirmsNothing() async {
        let h = Harness()
        let snapshot = h.ready()
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        #expect(h.windowsFake.state.value.windows.isEmpty, "the fake window closed on press")
        h.clock.advance(by: .seconds(11))
        let report = await task.value
        guard case .unconfirmed = report.result else {
            Issue.record("expected unconfirmed, got \(report.result)")
            return
        }
    }

    @Test("P16: identical twins press separately; the second confirms by the identical rule once gone")
    func identicalTwins() async throws {
        let h = Harness()
        let first = h.ready(number: 1)
        let second = h.snapshot(number: 2)
        h.windowsFake.state.update { $0.windows.append(.full(second)) }
        h.showSavedRule(h.savedRule("twin-rule", created: 1_800_000_060))
        h.windows.afterPress = { [weak h] in
            guard let h else { return }
            if h.rules.state.value.count == 1 {
                h.showSavedRule(h.savedRule("twin-rule-2", created: 1_800_000_100))
            }
        }
        // The first press saves a new rule. The second press adds none: it confirms only by the
        // identical rule already in its "before" ids, once its own window is gone.
        let firstReport = await h.press.press(h.allow(first))
        #expect(firstReport.result == .confirmed(savedRuleID: "twin-rule-2"))
        try h.press.retireIntent(operation: firstReport.operation!)
        let secondReport = await h.press.press(h.allow(second))
        #expect(secondReport.result == .confirmed(savedRuleID: "twin-rule"))
        var pressedWindows: Set<WindowToken> = []
        for change in h.presses {
            if case .press(_, let window) = change { pressedWindows.insert(window) }
        }
        #expect(pressedWindows == [first.id.window, second.id.window])
    }

    // MARK: - Controls: menu, read-back, put-back

    @Test("P02: a scope menu that cannot be closed stops with no press and no intent")
    func menuStuck() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windowsFake.state.update { $0.control = .menuStuck }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .menuStuck)
        #expect(report.operation == nil)
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("P03: a refused duration aborts, puts Coral's value back and never presses")
    func durationRefusedPutsBack() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windowsFake.faults.set(.fail("the duration read back wrong"), on: .setDuration)
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .refused("the duration read back wrong"))
        #expect(h.presses.isEmpty)
        #expect(
            h.changes.contains(.putBack(snapshot.duration, snapshot.id.window)),
            "the aborted attempt puts back only the value that is still exactly Coral's")
        #expect(journalIsClean(h))
    }

    @Test(
        "a duration goes back only with a usable session and in the very same alert, also after listen off",
        arguments: [(PutBackCase.switchedOff, true), (.locked, false), (.otherAlert, false)])
    fileprivate func putBackConditions(change: PutBackCase, putsBack: Bool) async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterSetDuration = { [weak h] in
            guard let h else { return }
            switch change {
            case .switchedOff: h.ledgerFake.state.update { $0.on = false }
            case .locked: h.session.state.update { $0 = .locked }
            case .otherAlert:
                // The window shows another alert that happens to have the same scope and duration.
                let other = h.snapshot(
                    stamp: "10:00:02", scope: .remoteEndpoint, duration: .expires(hours: 23, minutes: 0))
                h.windowsFake.state.update { $0.windows = [.full(other)] }
            }
        }
        let report = await h.press.press(h.allow(snapshot, duration: .hours(23)))
        #expect(abort(report) != nil)
        #expect(h.presses.isEmpty)
        #expect(h.changes.contains(.putBack(snapshot.duration, snapshot.id.window)) == putsBack)
    }

    @Test("P18: a journal that cannot be written means no press, intent and mark removed")
    func journalUnwritable() async {
        let h = Harness()
        let snapshot = h.ready()
        h.journal.faults.set(.fail("disk invented full"), on: .save)
        let report = await h.press.press(h.allow(snapshot))
        guard case .unavailable = abort(report) else {
            Issue.record("expected unavailable, got \(String(describing: abort(report)))")
            return
        }
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
        #expect(h.changes.contains(.putBack(snapshot.duration, snapshot.id.window)))
    }

    @Test("P17: a ledger that cannot record an Allow means no press")
    func ledgerUnwritable() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledgerFake.faults.set(.fail("invented read only"), on: .write)
        let report = await h.press.press(h.allow(snapshot))
        guard case .unavailable = abort(report) else {
            Issue.record("expected unavailable, got \(String(describing: abort(report)))")
            return
        }
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("P30 and P32: a busy database at the last part defers; the unused intent is removed")
    func busyAtFinalPart() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledgerFake.state.update { $0.busy = true }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .busy)
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h), "no intent or mark may survive a press that never happened")
        h.ledgerFake.state.update { $0.busy = false }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        // The book re-reads the window after an abort: the scope we set is still showing.
        let fresh = h.snapshot(number: 1, scope: .remoteEndpoint)
        let retry = await h.press.press(h.allow(fresh))
        #expect(retry.result == .confirmed(savedRuleID: "saved-1"))
        #expect(h.presses.count == 1)
    }

    @Test("A second press on the same window in one run is refused before anything changes")
    func sameWindowTwice() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        _ = await h.press.press(h.allow(snapshot))
        try? h.press.retireIntent(operation: "op-1")
        h.windowsFake.state.update { $0.windows = [.full(snapshot)] }
        let again = await h.press.press(h.allow(snapshot))
        #expect(abort(again) == .refused("this alert was already pressed"))
        #expect(h.presses.count == 1)
    }

    @Test("the pressed window showing another alert is pressed for that one")
    func anotherAlertSameWindow() async throws {
        let h = Harness()
        let first = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(first))
        try h.press.retireIntent(operation: try #require(report.operation))
        let second = h.snapshot(number: 1, stamp: "10:00:09")
        h.windowsFake.state.update { $0.windows = [.full(second)] }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule("second")) }
        let again = await h.press.press(h.allow(second))
        #expect(abort(again) == nil)
        #expect(h.presses.count == 2)
        #expect(h.journalState.pressed.map(\.fingerprint) == [first.id.fingerprint, second.id.fingerprint])
    }

    @Test("the pressed window showing only another host is the same alert, never pressed again")
    func anotherShownHostSameWindow() async throws {
        let h = Harness()
        let first = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(first))
        try h.press.retireIntent(operation: try #require(report.operation))
        let changed = h.snapshot(shown: "other.example")
        h.windowsFake.state.update { $0.windows = [.full(changed)] }
        // Should it press after all, this ends the confirmation at once.
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule("wrong", port: "8443")) }
        let again = await h.press.press(h.allow(changed))
        #expect(abort(again) == .refused("this alert was already pressed"))
        #expect(h.presses.count == 1)
    }

    @Test("A press already running makes another wait: busy, and no second slot")
    func concurrentPressIsBusy() async {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        let other = h.snapshot(number: 2)
        h.windowsFake.state.update { $0.windows.append(.full(other)) }
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        let second = await h.start(h.allow(other)).value
        #expect(abort(second) == .busy)
        h.clock.advance(by: .seconds(11))
        _ = await task.value
        #expect(h.presses.count == 1)
    }

    // MARK: - Guard G and injection before every step

    @Test("P05 and P07: pointer and button activity holds the press, then it goes through")
    func ownerActivityHolds() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        for activity in [OwnerActivity.pointerMoved, .buttonPressed, .focusInAlert] {
            h.windowsFake.state.update { $0.activity = activity }
            let report = await h.press.press(h.allow(snapshot))
            #expect(abort(report) == .held(activity))
            #expect(h.presses.isEmpty)
            #expect(journalIsClean(h))
        }
        h.windowsFake.state.update { $0.activity = nil }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
    }

    @Test("P09: focus inside holds; P06: a resting pointer does not")
    func focusHoldsRestingDoesNot() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windowsFake.state.update { $0.activity = .focusInAlert }
        #expect(abort(await h.press.press(h.allow(snapshot))) == .held(.focusInAlert))
        h.windowsFake.state.update { $0.activity = nil }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        #expect(await h.press.press(h.allow(snapshot)).result == .confirmed(savedRuleID: "saved-1"))
    }

    @Test("P11: the owner's permanent opposite rule in LuLu's rules wins over the policy")
    func ownerRuleInRulesWins() async {
        let h = Harness()
        let snapshot = h.ready()
        let rule = h.savedRule("owner-block", action: .block)
        h.rules.state.update { $0 = [rule] }
        let report = await h.press.press(h.allow(snapshot))
        guard case .ownerRule = abort(report) else {
            Issue.record("expected ownerRule, got \(String(describing: abort(report)))")
            return
        }
        #expect(h.presses.isEmpty)
        #expect(h.changes.isEmpty, "nothing in the window may change")
    }

    @Test("P11: coral block from a second connection before the press wins, also in the final look")
    func ownerBlockFromLedgerWins() async {
        let h = Harness()
        let snapshot = h.ready()
        let rule = h.savedRule("owner-ledger-block", action: .block)
        _ = try? h.ledgerFake.record(
            rule, Decision(verdict: .block, source: .owner, reason: "you blocked this"), at: h.clock.date)
        let report = await h.press.press(h.allow(snapshot))
        guard case .ownerRule = abort(report) else {
            Issue.record("expected ownerRule, got \(String(describing: abort(report)))")
            return
        }
        #expect(h.presses.isEmpty)
    }

    @Test("P31: an owner's permanent rule with host *, port * or a covering range stops the press")
    func ownerRuleWildcards() async {
        for host in ["*", "*.example.com", "192.0.2.0/24"] {
            let h = Harness()
            let snapshot = h.ready()
            h.rules.state.update {
                $0 = [h.savedRule("owner-wild", action: .block, host: host, port: "*")]
            }
            let report = await h.press.press(h.allow(snapshot))
            guard case .ownerRule = abort(report) else {
                Issue.record("\(host): expected ownerRule, got \(String(describing: abort(report)))")
                continue
            }
            #expect(h.presses.isEmpty)
        }
    }

    @Test(
        "Injected before the scope step: the window content changes, no press on the new content (P04, P28)")
    func windowChangesBeforeScope() async {
        let h = Harness()
        let snapshot = h.ready()
        let changed = h.snapshot(number: 1, stamp: "10:00:02")
        h.windows.beforeSelectScope = { [weak h] in
            h?.windowsFake.state.update { $0.windows = [.full(changed)] }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(isChanged(abort(report)), "got \(String(describing: abort(report)))")
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("Injected right after our duration set: the owner's pick is noticed and not overwritten (P10, P27)")
    func ownerPickBeforeDuration() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterSetDuration = { [weak h] in
            guard let h else { return }
            h.windowsFake.state.update { state in
                if case .full(var current) = state.windows[0] {
                    current.duration = .once
                    state.windows[0] = .full(current)
                }
            }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(isChanged(abort(report)), "got \(String(describing: abort(report)))")
        #expect(h.presses.isEmpty)
        // The put-back refused: the window no longer showed exactly Coral's value, so his pick stands.
        if case .full(let current) = h.windowsFake.state.value.windows[0] {
            #expect(current.duration == .once)
        } else {
            Issue.record("the window reading vanished")
        }
    }

    @Test(
        "Injected before the final part: switch, lock, pointer, program, rules and focus each stop the press (P27, P29)"
    )
    func injectionsBeforeFinalPart() async {
        let cases: [(String, (Harness) -> Void, (PressAbort?) -> Bool)] = [
            ("switch off", { h in h.ledgerFake.state.update { $0.on = false } }, { isChanged($0) }),
            ("locked", { h in h.session.state.update { $0 = .locked } }, { isChanged($0) }),
            (
                "pointer moved", { h in h.windowsFake.state.update { $0.activity = .pointerMoved } },
                { $0 == .held(.pointerMoved) }
            ),
            (
                "focus inside", { h in h.windowsFake.state.update { $0.activity = .focusInAlert } },
                { $0 == .held(.focusInAlert) }
            ),
            (
                "program changed",
                { h in h.verifier.state.update { _ = $0.changed.insert(4242) } }, { isChanged($0) }
            ),
            (
                "rules changed",
                { h in h.showSavedRule(h.savedRule("someone-elses", action: .block, host: "other.example")) },
                { isChanged($0) }
            ),
        ]
        for (name, inject, matches) in cases {
            let h = Harness()
            let snapshot = h.ready()
            h.ledger.beforePressLock = { inject(h) }
            let report = await h.press.press(h.allow(snapshot))
            if !matches(abort(report)) {
                Issue.record("\(name): got \(String(describing: abort(report)))")
            }
            #expect(h.presses.isEmpty)
            #expect(journalIsClean(h))
            // Behind a locked screen nothing is put back.
            let putBack = h.changes.contains(.putBack(snapshot.duration, snapshot.id.window))
            #expect(putBack == (abort(report) != .changed("the screen is locked")), "\(name)")
        }
    }

    /// A Press over the harness fakes with the given journal, as the harness builds its own.
    private func pressWithJournal(_ h: Harness, _ journal: HookJournal) -> Press {
        let policyFile = h.policyFile
        let operations = h.operations
        return Press(
            windows: h.windows, verifier: h.verifierHook, rules: h.rules, ledger: h.ledger,
            journal: journal, session: h.session, clock: h.clock, wall: h.clock.wall,
            policyData: { policyFile.value }, policyHome: "/invented/home", lockFile: h.lockFile,
            makeOperation: {
                let next = operations.update { count in
                    count += 1
                    return count
                }
                return "op-\(next)"
            },
            pid: 999)
    }

    @Test("B2: a failed intent removal keeps the operation, the retire clears it, the next press goes")
    func failedRemovalRetiresAndNextPressGoes() async throws {
        let h = Harness()
        let snapshot = h.ready()
        let hookJournal = HookJournal(fake: h.journal)
        hookJournal.fault = .failRemovalOnce
        let press = pressWithJournal(h, hookJournal)
        h.ledger.beforePressLock = { [weak h] in h?.session.state.update { $0 = .locked } }
        let report = await press.press(h.allow(snapshot))
        #expect(abort(report) == .changed("the screen is locked"))
        #expect(report.operation == "op-1", "the failed removal keeps the operation on the report")
        #expect(h.journalState.intent?.operation == "op-1", "the intent leaked into the journal")
        #expect(h.presses.isEmpty)
        // The book retires the operation from the report (covered in AlertBookTests); the
        // retry of that removal succeeds, so the next press is not wedged on the intent.
        try press.retireIntent(operation: "op-1")
        #expect(journalIsClean(h), "a press never sent leaves no pressed mark")
        h.ledger.beforePressLock = nil
        h.session.state.update { $0 = .usable }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        // The book re-reads the window after an abort: the scope we set is still showing.
        let fresh = h.snapshot(number: 1, scope: .remoteEndpoint)
        let retry = await press.press(h.allow(fresh))
        #expect(retry.result == .confirmed(savedRuleID: "saved-1"))
        #expect(h.presses.count == 1)
    }

    @Test("recovery drops a leaked intent this run never pressed, and its mark, without a stop")
    func recoveryKnowsAnUnsentIntent() async {
        let h = Harness()
        let snapshot = h.ready()
        let hookJournal = HookJournal(fake: h.journal)
        hookJournal.fault = .failRemovalOnce
        let press = pressWithJournal(h, hookJournal)
        h.ledger.beforePressLock = { [weak h] in h?.session.state.update { $0 = .locked } }
        _ = await press.press(h.allow(snapshot))
        let recovery = press.recover()
        #expect(recovery.stopReason == nil)
        #expect(journalIsClean(h))
    }

    @Test("retiring the intent of a press that was sent keeps its pressed mark")
    func retiringASentPressKeepsItsMark() async throws {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(snapshot))
        try h.press.retireIntent(operation: report.operation!)
        #expect(h.journalState.intent == nil)
        #expect(h.journalState.pressed.count == 1)
    }

    @Test("B2: an intent that persisted despite a flush error is removed on abort")
    func persistedIntentRemovedOnAbort() async {
        let h = Harness()
        let snapshot = h.ready()
        let hookJournal = HookJournal(fake: h.journal)
        hookJournal.fault = .failAfterApplyOnce
        let press = pressWithJournal(h, hookJournal)
        let report = await press.press(h.allow(snapshot))
        guard case .unavailable = abort(report) else {
            Issue.record("expected unavailable, got \(String(describing: abort(report)))")
            return
        }
        #expect(report.operation == nil, "the abort path removed the persisted intent")
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    /// The driver walks the window once more inside `press`, after the final guard.
    private func refusedDuringWalk(
        _ name: String, close: Bool, during: @escaping (Harness) -> Void,
        undo: @escaping (Harness) -> Void, refusal: PressAbort
    ) async {
        let h = Harness()
        let snapshot = h.ready()
        if close { h.verifier.state.update { _ = $0.exited.insert(4242) } }
        let order = close ? h.close(snapshot) : h.allow(snapshot)
        h.windows.beforePress = { [weak h] in h.map(during) }
        // Set before the refused attempt: a press that slips through confirms and fails, not waits.
        if !close {
            h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        }
        let report = await h.press.press(order)
        #expect(abort(report) == refusal, "\(name)")
        #expect(report.operation == nil, "\(name)")
        #expect(h.presses.isEmpty, "\(name)")
        #expect(journalIsClean(h), "\(name)")

        // Once the cause is gone the same alert is pressed: nothing marked it as done.
        undo(h)
        h.windows.beforePress = nil
        // The book re-reads the window after an abort: what we set and did not put back still shows.
        guard case .reading(.full(let fresh)) = h.windows.read(snapshot.id.window) else {
            Issue.record("\(name): the window is gone")
            return
        }
        let retry = await h.press.press(close ? h.close(fresh) : h.allow(fresh))
        #expect(retry.result == (close ? .closed : .confirmed(savedRuleID: "saved-1")), "\(name)")
        #expect(h.presses.count == 1, "\(name)")
    }

    @Test("S2: a lock, a stop file or a returned process id during the driver's walk stops the press")
    func refusedRightBeforeThePress() async {
        for close in [false, true] {
            await refusedDuringWalk(
                "lock, close \(close)", close: close,
                during: { $0.session.state.update { $0 = .locked } },
                undo: { $0.session.state.update { $0 = .usable } },
                refusal: .changed("the screen is locked"))
            await refusedDuringWalk(
                "stop file, close \(close)", close: close,
                during: {
                    $0.journal.state.update {
                        $0.stop = StopRecord(
                            reason: "invented", at: Date(timeIntervalSince1970: 0), pid: 1)
                    }
                },
                undo: { $0.journal.state.update { $0.stop = nil } },
                refusal: .changed("Coral is stopped"))
        }
        await refusedDuringWalk(
            "process id back", close: true,
            during: { $0.verifier.state.update { _ = $0.exited.remove(4242) } },
            undo: { $0.verifier.state.update { _ = $0.exited.insert(4242) } },
            refusal: .changed("the program is running again"))
    }

    @Test("S-a: a policy edited during the driver's walk, or a new Allow before a close, stops the press")
    func ownerChangeRightBeforeThePress() async {
        for close in [false, true] {
            await refusedDuringWalk(
                "policy, close \(close)", close: close,
                during: { $0.policyFile.update { $0 = PressTests.policyV2 } },
                undo: { $0.policyFile.update { $0 = PressTests.policyV1 } },
                refusal: .changed("the policy changed"))
        }
        await refusedDuringWalk(
            "owner allow", close: true,
            during: { $0.showSavedRule($0.savedRule("owner-new", port: "8443", expiration: 1_900_000_000)) },
            undo: { $0.rules.state.update { $0 = [] } },
            refusal: .changed("an Allow rule for this program appeared"))
    }

    @Test("a rule of an entry applied only in its history is Coral's own, not an owner decision")
    func historyAppliedRuleIsCoralsOwn() async throws {
        let h = Harness()
        let snapshot = h.ready()
        let decision = Decision(verdict: .allow, source: .judge, reason: "invented")
        let old = h.savedRule("old-own")
        let id = try h.ledgerFake.record(old, decision, at: h.clock.date)
        h.ledgerFake.state.update {
            $0.history[id] = [LedgerHistory(decided: h.clock.date, decision: decision, applied: true)]
        }
        h.showSavedRule(old)
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule("new", action: .block)) }
        let report = await h.press.press(h.block(snapshot))
        #expect(abort(report) == nil)
        #expect(h.presses.count == 1)
    }

    @Test func replacingThePolicyInTheMiddleOfAPressStopsIt() async throws {
        let folder = try TemporaryFolder()
        let paths = CoralPaths(home: folder.url)
        let new = folder.url.appending(path: "new.toml")
        try PrivateFile.write(PressTests.policyV2, to: new)
        try PrivateFile.write(PressTests.policyV1, to: paths.policy)
        let h = Harness(policyAt: paths.policy)
        let snapshot = h.ready()
        h.windows.beforeSelectScope = {
            _ = try? PolicyCommand.use(paths, file: new, home: folder.url.path(percentEncoded: false))
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .changed("the policy changed"))
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("B1: a policy edited at the transaction hook stops the press at the final guard")
    func policyEditAtTransactionHook() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledger.beforePressLock = { [weak h] in
            h?.policyFile.update { $0 = PressTests.policyV2 }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .changed("the policy changed"))
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("B1: a policy file that no longer loads at the final guard stops the press")
    func policyBrokenAtTransactionHook() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledger.beforePressLock = { [weak h] in
            h?.policyFile.update { $0 = Data("not [ valid".utf8) }
        }
        let report = await h.press.press(h.allow(snapshot))
        if case .changed(let why) = abort(report), why.hasPrefix("the policy does not load:") {
            // expected
        } else {
            Issue.record("expected a policy-load abort, got \(String(describing: abort(report)))")
        }
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("B1: a policy edited during the scope menu stops the press at the next guard")
    func policyEditDuringScopeMenu() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.beforeSelectScope = { [weak h] in
            h?.policyFile.update { $0 = PressTests.policyV2 }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .changed("the policy changed"))
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test("B1: a policy edited during the step-7 verification stops the press at the final guard")
    func policyEditDuringStep7() async {
        let h = Harness()
        let snapshot = h.ready()
        h.verifierHook.onVerify = { [weak h] in
            h?.policyFile.update { $0 = PressTests.policyV2 }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .changed("the policy changed"))
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }

    @Test(
        "Injected at the start: LuLu, permission, lock, switch, stop, policy and program each stop it (P27)")
    func injectionsAtStart() async {
        let setups: [(String, (Harness) -> Void, (PressAbort?) -> Bool)] = [
            (
                "LuLu changed", { h in h.windowsFake.state.update { $0.luluUnchanged = false } },
                { isChanged($0) }
            ),
            (
                "no permission", { h in h.windowsFake.state.update { $0.permitted = false } },
                { isChanged($0) }
            ),
            ("locked", { h in h.session.state.update { $0 = .locked } }, { isChanged($0) }),
            ("switched off", { h in h.ledgerFake.state.update { $0.on = false } }, { isChanged($0) }),
            (
                "stopped",
                { h in
                    h.journal.state.update {
                        $0.stop = StopRecord(reason: "earlier stop", at: h.clock.date, pid: 1)
                    }
                },
                { isChanged($0) }
            ),
            (
                "policy broken",
                { h in h.policyFile.update { $0 = Data("not [ valid".utf8) } },
                { isChanged($0) }
            ),
            (
                "policy changed", { h in h.policyFile.update { $0 = PressTests.policyV2 } },
                { isChanged($0) }
            ),
            (
                "program changed", { h in h.verifier.state.update { _ = $0.changed.insert(4242) } },
                { isChanged($0) }
            ),
        ]
        for (name, setup, matches) in setups {
            let h = Harness()
            let snapshot = h.ready()
            setup(h)
            let report = await h.press.press(h.allow(snapshot))
            if !matches(abort(report)) {
                Issue.record("\(name): got \(String(describing: abort(report)))")
            }
            #expect(h.presses.isEmpty)
            #expect(h.changes.isEmpty)
            #expect(journalIsClean(h))
        }
    }

    @Test("A closed-details reading is never opened by Press and never pressed (F36, F37)")
    func collapsedNeverOpenedOrPressed() async {
        let h = Harness()
        let snapshot = h.ready()
        h.windowsFake.state.update {
            $0.windows = [.collapsed(snapshot.id.window, name: "tool", endpoint: "example.com")]
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(isChanged(abort(report)))
        #expect(h.presses.isEmpty)
        #expect(!h.changes.contains(.openDetails(snapshot.id.window)))
    }

    @Test("P08: the window gone at the last look is a changed press, no stop and no record of allow")
    func windowGoneAtLastLook() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledger.beforePressLock = { [weak h] in
            h?.windowsFake.state.update { $0.windows = [] }
        }
        let report = await h.press.press(h.allow(snapshot))
        #expect(abort(report) == .windowGone)
        #expect(h.presses.isEmpty)
        #expect(h.stopRecord == nil)
        #expect(journalIsClean(h))
    }

    // MARK: - Ended programs

    @Test("F20 and F43: an ended program closes on ESRCH alone, a press error included, with no stop")
    func endedCloseWithPressError() async {
        let h = Harness()
        let snapshot = h.ready()
        h.verifier.state.update {
            $0.exited.insert(4242)
            $0.outcomes[4242] = .unverified("process gone", process: nil)
        }
        h.windowsFake.faults.set(.fail("invented accessibility error"), on: .press)
        let report = await h.press.press(h.close(snapshot))
        #expect(report.result == .closed)
        #expect(report.operation == "op-1")
        #expect(report.ledgerID == nil)
        #expect(h.ledgerFake.state.value.entries.isEmpty, "an ended close is never a ledger decision")
        #expect(h.presses == [.press(.block, snapshot.id.window)])
        #expect(!h.changes.contains { if case .selectRemoteEndpoint = $0 { true } else { false } })
        #expect(h.stopRecord == nil)
    }

    @Test("A running program is never closed as ended; the pid back means changed")
    func runningProgramNotClosed() async {
        let h = Harness()
        let snapshot = h.ready()
        let report = await h.press.press(h.close(snapshot))
        #expect(isChanged(abort(report)))
        #expect(h.presses.isEmpty)
        #expect(h.changes.isEmpty)
    }

    @Test("F21: an unproven close watches the path, stops nothing, and frees the press for a live alert")
    func unprovenCloseWatches() async throws {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        h.verifier.state.update { _ = $0.exited.insert(4242) }
        let task = h.start(h.close(snapshot))
        await h.clock.waitForSleepers(1)
        h.clock.advance(by: .seconds(6))
        let report = await task.value
        guard case .closeUnproven(let watch) = report.result else {
            Issue.record("expected closeUnproven, got \(report.result)")
            return
        }
        #expect(watch.path == PressTests.programPath)
        #expect(watch.until == Date(timeIntervalSince1970: 1_800_000_000 + 120))
        #expect(h.stopRecord == nil)
        #expect(h.journalState.watches == [watch])
        // F22: a new Block rule for that path inside the watch stops Coral (book's stop on ruleAppeared).
        let found = h.press.checkWatch(watch)
        #expect(found == .clear)
        h.showSavedRule(h.savedRule("relaunched-block", action: .block, host: "other.example"))
        #expect(h.press.checkWatch(watch) == .ruleAppeared("relaunched-block"))
        h.clock.advance(by: .seconds(121))
        #expect(h.press.checkWatch(watch) == .expired)
        // The slot is free once the book's record effect has retired the intent: a live alert presses now.
        try h.press.retireIntent(operation: report.operation!)
        let live = h.snapshot(number: 2, pid: 4343)
        h.windowsFake.state.update { $0.windows.append(.full(live)) }
        h.verifier.state.update { $0.outcomes[4343] = .verified(h.verified(pid: 4343)) }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let liveReport = await h.press.press(h.allow(live))
        #expect(liveReport.result == .confirmed(savedRuleID: "saved-1"))
    }

    @Test("F39: an ended program with a truncated path is never closed")
    func truncatedPathNeverClosed() async {
        let h = Harness()
        _ = h.ready()
        let truncated = h.snapshot(number: 1, path: "/opt/invent…/tool")
        h.windowsFake.state.update { $0.windows = [.full(truncated)] }
        h.verifier.state.update { _ = $0.exited.insert(4242) }
        h.verifier.state.update { $0.outcomes[4242] = .unverified("gone", process: nil) }
        let report = await h.press.press(h.close(truncated))
        guard case .refused = abort(report) else {
            Issue.record("expected refused, got \(String(describing: abort(report)))")
            return
        }
        #expect(h.presses.isEmpty)
        #expect(h.changes.isEmpty)
    }

    @Test(
        "F41 and F44: an ended close holds for the owner and for a permanent allow; switch, stop and lock stop it"
    )
    func endedCloseHeldAndStopped() async {
        // Pointer over the alert.
        do {
            let h = Harness()
            let snapshot = h.ready()
            h.verifier.state.update { _ = $0.exited.insert(4242) }
            h.windowsFake.state.update { $0.activity = .pointerMoved }
            #expect(abort(await h.press.press(h.close(snapshot))) == .held(.pointerMoved))
            #expect(h.presses.isEmpty)
        }
        // Enabled permanent allow covering it.
        do {
            let h = Harness()
            let snapshot = h.ready()
            h.verifier.state.update { _ = $0.exited.insert(4242) }
            h.rules.state.update { $0 = [h.savedRule("owner-allow", action: .allow)] }
            let report = await h.press.press(h.close(snapshot))
            guard case .ownerRule = abort(report) else {
                Issue.record("expected ownerRule, got \(String(describing: abort(report)))")
                return
            }
            #expect(h.presses.isEmpty)
        }
        for name in ["switch off", "stopped", "locked"] {
            let h = Harness()
            let snapshot = h.ready()
            h.verifier.state.update { _ = $0.exited.insert(4242) }
            switch name {
            case "switch off": h.ledgerFake.state.update { $0.on = false }
            case "stopped":
                h.journal.state.update {
                    $0.stop = StopRecord(reason: "earlier", at: h.clock.date, pid: 1)
                }
            default: h.session.state.update { $0 = .locked }
            }
            let report = await h.press.press(h.close(snapshot))
            if !isChanged(abort(report)) {
                Issue.record("\(name): \(String(describing: abort(report)))")
            }
            #expect(h.presses.isEmpty)
        }
    }

    @Test("F43: LuLu checks still apply to an ended close even though the program check is replaced")
    func endedCloseStillChecksLuLu() async {
        let h = Harness()
        let snapshot = h.ready()
        h.verifier.state.update { _ = $0.exited.insert(4242) }
        h.windowsFake.state.update { $0.luluUnchanged = false }
        let report = await h.press.press(h.close(snapshot))
        #expect(isChanged(abort(report)))
        #expect(h.presses.isEmpty)
        #expect(h.changes.isEmpty)
    }

    @Test(
        "A running program pressed Once saves no rule: the scope menu stays closed and the gone window proves it"
    )
    func answerOnce() async {
        let h = Harness()
        let snapshot = h.ready()
        let report = await h.press.press(h.allow(snapshot, duration: .once))
        #expect(report.result == .confirmed(savedRuleID: ""))
        #expect(!h.changes.contains { if case .selectRemoteEndpoint = $0 { true } else { false } })
        #expect(h.changes.contains(.setDuration(.once, snapshot.id.window)))
        #expect(h.presses == [.press(.allow, snapshot.id.window)])
    }

    @Test("P44: an ended close sets Once, never touches the scope menu, and presses Block")
    func endedCloseOnce() async {
        let h = Harness()
        let snapshot = h.ready()
        h.verifier.state.update { _ = $0.exited.insert(4242) }
        let report = await h.press.press(h.close(snapshot))
        #expect(report.result == .closed)
        #expect(h.changes.contains(.setDuration(.once, snapshot.id.window)))
        #expect(!h.changes.contains { if case .selectRemoteEndpoint = $0 { true } else { false } })
        #expect(h.presses == [.press(.block, snapshot.id.window)])
    }

    // MARK: - Restart recovery

    @Test("P19: killed between press and confirmation, the rule saved: restart completes it once")
    func restartAfterPressRuleSaved() async throws {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        #expect(h.journalState.intent?.operation == "op-1")
        h.showSavedRule(h.savedRule())
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.stopReason == nil)
        #expect(recovery.failure == nil)
        #expect(recovery.completed.map(\.operation) == ["op-1"])
        #expect(recovery.completed.first?.savedRuleID == "saved-1")
        guard let ledgerID = recovery.completed.first?.ledgerID else {
            Issue.record("no ledger id recovered")
            return
        }
        #expect(try h.ledgerFake.entry(ledgerID)?.applied == true)
        #expect(recovery.state.intent == nil)
        #expect(recovery.state.pressed.count == 1)
        let again = restarted.recover()
        #expect(again.completed.isEmpty, "each operation id completes once")
        task.cancel()
        _ = await task.value
    }

    @Test(
        "P20: killed between press and confirmation with no rule: restart stops, keeps the mark, never presses again"
    )
    func restartAfterPressNoRule() async {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.stopReason != nil)
        #expect(recovery.completed.isEmpty)
        #expect(h.stopRecord?.reason == recovery.stopReason, "the stop file is stored before the intent goes")
        #expect(h.journalState.intent == nil)
        #expect(h.journalState.pressed.count == 1, "the alert stays marked pressed")
        #expect(h.presses.count == 1)
        let retry = await restarted.press(h.allow(snapshot))
        #expect(
            isChanged(abort(retry)),
            "a stopped Coral presses nothing, got \(String(describing: abort(retry)))")
        #expect(h.presses.count == 1)
        task.cancel()
        _ = await task.value
    }

    @Test("P32 and P33: killed between intent and press: restart stops; intent retired only after the stop")
    func restartBetweenIntentAndPress() async {
        let h = Harness()
        let snapshot = h.ready()
        h.ledgerFake.faults.set(.hang, on: .pressLock)
        let task = h.start(h.allow(snapshot))
        await h.ledgerFake.faults.waitUntilHung(.pressLock)
        #expect(h.journalState.intent?.operation == "op-1")
        #expect(h.presses.isEmpty)
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.stopReason != nil)
        #expect(h.stopRecord != nil, "stop stored before intent removal")
        #expect(h.journalState.intent == nil)
        #expect(h.presses.isEmpty, "the hung press never reached the button")
        h.ledgerFake.faults.release(.pressLock)
        task.cancel()
        _ = await task.value
    }

    @Test("P33: killed during the scope and duration steps: nothing was ever intended, restart is clean")
    func restartDuringControlSteps() async {
        for call in [FakeWindowDriver.Call.selectScope, .setDuration] {
            let h = Harness()
            let snapshot = h.ready()
            h.windowsFake.faults.set(.hang, on: call)
            let task = h.start(h.allow(snapshot))
            await h.windowsFake.faults.waitUntilHung(call)
            #expect(h.journalState.intent == nil)
            let restarted = h.restarted()
            let recovery = restarted.recover()
            #expect(recovery.stopReason == nil)
            #expect(recovery.failure == nil)
            #expect(recovery.damaged == nil)
            #expect(h.presses.isEmpty)
            #expect(h.stopRecord == nil)
            h.windowsFake.faults.release(call)
            task.cancel()
            _ = await task.value
        }
    }

    @Test("P33: killed at every boundary recovers exactly as stated, with no double press")
    func killedAtEveryBoundary() async {
        // Before the intent (scope hang) -> clean. After the press, rule saved -> completed.
        // After the press, no rule -> stopped. Between intent and press -> stopped.
        // The cases above cover each boundary; here the switch is also flipped at each moment
        // before the press and must prevent it (P29).
        for moment in ["before scope", "before duration", "before final"] {
            let h = Harness()
            let snapshot = h.ready()
            switch moment {
            case "before scope":
                h.windows.beforeSelectScope = { [weak h] in h?.ledgerFake.state.update { $0.on = false } }
            case "before duration":
                h.windows.beforeSetDuration = { [weak h] in h?.ledgerFake.state.update { $0.on = false } }
            default:
                h.ledger.beforePressLock = { [weak h] in h?.ledgerFake.state.update { $0.on = false } }
            }
            let report = await h.press.press(h.allow(snapshot))
            if !isChanged(abort(report)) {
                Issue.record("\(moment): \(String(describing: abort(report)))")
            }
            #expect(h.presses.isEmpty)
            #expect(journalIsClean(h))
        }
    }

    @Test(
        "P35: crash between the presses of two identical alerts: the first stands, the second never presses")
    func crashBetweenTwinPresses() async throws {
        let h = Harness()
        let first = h.ready(number: 1)
        let second = h.snapshot(number: 2)
        h.windowsFake.state.update { $0.windows.append(.full(second)) }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let firstReport = await h.press.press(h.allow(first))
        #expect(firstReport.result == .confirmed(savedRuleID: "saved-1"))
        try h.press.retireIntent(operation: firstReport.operation!)
        // Crash during the second press, after its intent, before its button.
        h.windows.afterPress = nil
        h.ledgerFake.faults.set(.hang, on: .pressLock)
        let task = h.start(h.allow(second))
        await h.ledgerFake.faults.waitUntilHung(.pressLock)
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.stopReason != nil)
        #expect(h.presses == [.press(.allow, first.id.window)], "the first press stands, alone")
        #expect(
            h.journalState.pressed.count == 2, "both marks kept: which twin was pressed is the book's call")
        h.ledgerFake.faults.release(.pressLock)
        task.cancel()
        _ = await task.value
    }

    @Test("F23 and P37: restart during an ended close becomes a watch for the rest of 120 seconds, no stop")
    func restartDuringEndedClose() async {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        h.verifier.state.update { _ = $0.exited.insert(4242) }
        let task = h.start(h.close(snapshot))
        await h.clock.waitForSleepers(1)
        #expect(h.journalState.intent?.duration == .once)
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.stopReason == nil)
        #expect(recovery.failure == nil)
        #expect(recovery.state.intent == nil)
        #expect(recovery.state.pressed.count == 1, "stays marked pressed")
        #expect(recovery.state.watches.count == 1)
        #expect(recovery.state.watches.first?.until == Date(timeIntervalSince1970: 1_800_000_000 + 120))
        #expect(h.stopRecord == nil)
        task.cancel()
        _ = await task.value
    }

    @Test("P23: a damaged journal stops recovery and listen on cannot skip it")
    func damagedJournalRecovery() async throws {
        let folder = try TemporaryFolder()
        let paths = CoralPaths(home: folder.url, dataDirectory: folder.url.appending(path: "data"))
        let file = JournalFile(paths: paths)
        let h = Harness()
        let snapshot = h.ready()
        let intent = PressIntent(
            operation: "op-x", lulu: PressTests.lulu, fingerprint: snapshot.id.fingerprint,
            program: PressTests.program, path: PressTests.programPath, endpoint: snapshot.endpoint,
            action: .allow, duration: .always, time: h.clock.date, ruleIDsBefore: [])
        try file.save(JournalState(intent: intent))
        let bytes = try Data(contentsOf: paths.journal)
        try bytes.prefix(bytes.count / 2).write(to: paths.journal)
        let policyFile = h.policyFile
        let press = Press(
            windows: h.windows, verifier: h.verifier, rules: h.rules, ledger: h.ledger,
            journal: file, session: h.session, clock: h.clock, wall: h.clock.wall,
            policyData: { policyFile.value }, policyHome: "/invented/home", lockFile: h.lockFile,
            pid: 999)
        let recovery = press.recover()
        #expect(recovery.damaged != nil)
        #expect(recovery.stopReason == nil)
        #expect(h.stopRecord == nil, "a damaged journal is not quietly stopped over")
        let again = press.recover()
        #expect(again.damaged != nil, "still damaged until the owner removes the file")
        let report = await press.press(h.allow(snapshot))
        #expect(abort(report) != nil)
        #expect(h.presses.isEmpty)
    }

    @Test("Recovery with an empty journal is ready and watches that expired are dropped")
    func recoveryEmptyAndExpiredWatch() async throws {
        let h = Harness()
        let fresh = h.press.recover()
        #expect(fresh.state == JournalState())
        #expect(fresh.damaged == nil && fresh.stopReason == nil && fresh.failure == nil)
        let expired = Watch(
            operation: "old", path: PressTests.programPath, ruleIDsBefore: [],
            until: h.clock.date.addingTimeInterval(-1))
        h.journal.state.update { $0.journal.watches = [expired] }
        let recovered = h.press.recover()
        #expect(recovered.state.watches.isEmpty)
        #expect(h.journalState.watches.isEmpty)
    }

    @Test("P38: recovery completes an operation once even when called again after the intent went")
    func recoveryCompletesOnce() async throws {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let report = await h.press.press(h.allow(snapshot))
        #expect(report.result == .confirmed(savedRuleID: "saved-1"))
        // Simulate a crash before the book retired the intent: a fresh Press recovers it.
        let restarted = h.restarted()
        let recovery = restarted.recover()
        #expect(recovery.completed.map(\.operation) == ["op-1"])
        #expect(try h.ledgerFake.entry(report.ledgerID!)?.applied == true)
        let second = restarted.recover()
        #expect(second.completed.isEmpty)
    }

    @Test(
        "P49: the intent carries operation, alert, LuLu, program, endpoint, action, duration, time and rule ids"
    )
    func intentFields() async {
        let h = Harness()
        let snapshot = h.ready(closes: false)
        h.showSavedRule(h.savedRule("before-1", action: .block, host: "other.example"))
        let task = h.start(h.allow(snapshot))
        await h.clock.waitForSleepers(1)
        let intent = h.journalState.intent
        #expect(intent?.operation == "op-1")
        #expect(intent?.lulu == PressTests.lulu)
        #expect(intent?.fingerprint == snapshot.id.fingerprint)
        #expect(intent?.program == PressTests.program)
        #expect(intent?.path == PressTests.programPath)
        #expect(intent?.endpoint == snapshot.endpoint)
        #expect(intent?.action == .allow)
        #expect(intent?.duration == .always)
        #expect(intent?.time == h.clock.date)
        #expect(intent?.ruleIDsBefore == ["before-1"])
        #expect(intent?.ledgerID != nil)
        task.cancel()
        _ = await task.value
    }

    // MARK: - Killed at every step (4.1)

    /// Ends the "process" at the n-th thing Press does outside itself: from there on nothing it asks
    /// for has any effect. A dead process writes, changes and presses nothing.
    private final class Kill: Sendable {
        private let at: Int
        let steps = Locked<[String]>([])
        let dead = Locked(false)

        init(at: Int) { self.at = at }

        func step(_ name: String) {
            let count = steps.update {
                $0.append(name)
                return $0.count
            }
            if count == at { dead.update { $0 = true } }
        }

        func write(_ name: String) throws {
            step(name)
            if dead.value { throw HookSaveError() }
        }

        func control(_ name: String, _ change: () -> ControlResult) -> ControlResult {
            step(name)
            return dead.value ? .refused("the process is gone") : change()
        }
    }

    private struct KillWindows: WindowDriver {
        let inner: HookWindows
        let kill: Kill

        func isPermitted() -> Bool {
            kill.step("permission")
            return inner.isPermitted()
        }
        func requestPermission() {}
        func list() -> Result<WindowList, WindowsUnavailable> { inner.list() }
        func read(_ window: WindowToken) -> WindowRead {
            kill.step("window read")
            return inner.read(window)
        }
        func isUnchanged(lulu: ProcessIdentity) -> Bool {
            kill.step("LuLu check")
            return inner.isUnchanged(lulu: lulu)
        }
        func ownerActivity(_ window: WindowToken) -> OwnerActivity? {
            kill.step("owner activity")
            return inner.ownerActivity(window)
        }
        func openDetails(_ window: WindowToken) -> ControlResult { inner.openDetails(window) }
        func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
            kill.control("scope") { inner.selectRemoteEndpoint(window) }
        }
        func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
            kill.control("duration") { inner.setDuration(duration, in: window) }
        }
        func putBack(
            _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
        ) -> ControlResult {
            kill.control("put back") { inner.putBack(original, ifStill: ours, in: window) }
        }
        func press(
            _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
        ) -> PressAttempt {
            kill.step("button")
            if kill.dead.value { return .changed("the process is gone") }
            let attempt = inner.press(action, in: window, unless: refusal)
            kill.step("button pressed")
            return attempt
        }
    }

    private struct KillVerifier: ProgramVerifier {
        let inner: HookVerifier
        let kill: Kill

        func verify(_ request: VerificationRequest) async -> VerificationOutcome {
            kill.step("second program check")
            return await inner.verify(request)
        }
        func isUnchanged(_ program: VerifiedProgram) -> Bool {
            kill.step("program check")
            return inner.isUnchanged(program)
        }
        func hasExited(pid: Int32) -> Bool { inner.hasExited(pid: pid) }
    }

    private struct KillRules: RulesSource {
        let inner: FakeRulesSource
        let kill: Kill

        func rules() throws -> [LuLuRule] {
            kill.step("rules")
            return try inner.rules()
        }
    }

    private struct KillJournal: Journal {
        let inner: JournalFile
        let kill: Kill

        func load() throws -> JournalState {
            kill.step("journal read")
            return try inner.load()
        }
        func save(_ journal: JournalState) throws {
            try kill.write("journal write")
            try inner.save(journal)
            kill.step("journal written")
        }
        func stopRecord() throws -> StopRecord? { try inner.stopRecord() }
        func saveStop(_ record: StopRecord) throws {
            try kill.write("stop write")
            try inner.saveStop(record)
        }
        func removeStop() throws { try inner.removeStop() }
    }

    private struct KillLedger: LedgerStore {
        let inner: Ledger
        let kill: Kill

        func isOn() throws -> Bool {
            kill.step("switch read")
            return try inner.isOn()
        }
        func setOn(_ on: Bool) throws { try inner.setOn(on) }
        func timesSwitchedOn() throws -> Int { try inner.timesSwitchedOn() }
        func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64 {
            try kill.write("ledger record")
            let id = try inner.record(rule, decision, at: date)
            kill.step("ledger recorded")
            return id
        }
        func markApplied(_ id: Int64, savedRuleID: String?) throws {
            try kill.write("ledger applied")
            try inner.markApplied(id, savedRuleID: savedRuleID)
        }
        func entry(_ id: Int64) throws -> LedgerEntry? { try inner.entry(id) }
        func entry(for connection: ConnectionKey) throws -> LedgerEntry? { try inner.entry(for: connection) }
        func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry] {
            try inner.entries(verdict: verdict, limit: limit)
        }
        func history(_ id: Int64) throws -> [LedgerHistory] { try inner.history(id) }
        func ownerChoices() throws -> [OwnerChoice] {
            kill.step("owner decisions")
            return try inner.ownerChoices()
        }
        func coralRuleIDs() throws -> Set<String> {
            kill.step("own rules")
            return try inner.coralRuleIDs()
        }
        func addCoralRule(_ ruleID: String, entry: Int64?, at date: Date) throws {
            try kill.write("own rule")
            try inner.addCoralRule(ruleID, entry: entry, at: date)
        }
        func removeOwnerDecision(_ id: Int64) throws { try inner.removeOwnerDecision(id) }
        func revision() throws -> Int64 { try inner.revision() }
        func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value? {
            kill.step("press lock")
            return try inner.withPressLock(body)
        }
    }

    private func pressOnFiles(
        _ h: Harness, _ paths: CoralPaths, _ kill: Kill, operation: String
    ) throws -> Press {
        let policyFile = h.policyFile
        return Press(
            windows: KillWindows(inner: h.windows, kill: kill),
            verifier: KillVerifier(inner: h.verifierHook, kill: kill),
            rules: KillRules(inner: h.rules, kill: kill),
            ledger: KillLedger(inner: try Ledger(paths.database), kill: kill),
            journal: KillJournal(inner: JournalFile(paths: paths), kill: kill),
            session: h.session, clock: h.clock, wall: h.clock.wall,
            policyData: { policyFile.value }, policyHome: "/invented/home",
            lockFile: h.lockFile, makeOperation: { operation }, pid: 999)
    }

    private func killedPress(at step: Int) async throws -> [String] {
        let h = Harness()
        let folder = try TemporaryFolder()
        let paths = CoralPaths(home: folder.url)
        try Ledger(paths.database).setOn(true)
        let snapshot = h.ready()
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        let kill = Kill(at: step)
        let report = await (try pressOnFiles(h, paths, kill, operation: "op-killed")).press(h.allow(snapshot))
        if step == 0 { #expect(report.result == .confirmed(savedRuleID: "saved-1")) }
        guard step > 0 else { return kill.steps.value }
        let name = kill.steps.value[step - 1]
        let at: Comment = "killed at step \(step), \(name)"

        // A new process over the same files.
        let journal = JournalFile(paths: paths)
        let left = try journal.load()
        let pressed = h.presses.count
        #expect(pressed <= 1, at)
        let next = try pressOnFiles(h, paths, Kill(at: 0), operation: "op-next")
        let recovery = next.recover()
        let ledger = try Ledger(paths.database)
        #expect(recovery.failure == nil && recovery.damaged == nil, at)
        #expect(try journal.load().intent == nil, at)
        if pressed == 1 {
            #expect(recovery.completed.map(\.operation) == ["op-killed"], at)
            #expect(recovery.stopReason == nil, at)
            #expect(try ledger.entries(verdict: nil, limit: 9).map(\.applied) == [true], at)
            return kill.steps.value
        }
        #expect(recovery.completed.isEmpty, at)
        #expect(try ledger.entries(verdict: nil, limit: 9).allSatisfy { !$0.applied }, at)
        // The window as the dead process left it.
        guard case .reading(.full(let shown)) = h.windowsFake.read(snapshot.id.window) else {
            Issue.record("the unpressed window is gone")
            return kill.steps.value
        }
        h.windows.afterPress = { [weak h] in h?.showSavedRule(h!.savedRule()) }
        if left.intent != nil {
            // Written down and not provably sent: Coral stops and this alert stays marked.
            #expect(try journal.stopRecord()?.reason == recovery.stopReason, at)
            #expect(recovery.stopReason != nil, at)
            #expect(recovery.state.pressed.count == 1, at)
            _ = await next.press(h.allow(shown))
            #expect(h.presses.isEmpty, at)
        } else {
            #expect(recovery.stopReason == nil && recovery.state.pressed.isEmpty, at)
            let again = await next.press(h.allow(shown))
            #expect(again.result == .confirmed(savedRuleID: "saved-1"), at)
            #expect(h.presses.count == 1, at)
        }
        return kill.steps.value
    }

    @Test("P33: killed at any step, a new Press on the same files never presses twice")
    func killedAtEveryStep() async throws {
        let steps = try await killedPress(at: 0)
        for expected in [
            "LuLu check", "permission", "journal read", "program check", "window read", "scope",
            "duration", "second program check", "ledger record", "ledger recorded", "journal write",
            "journal written", "press lock", "button", "button pressed",
        ] {
            #expect(steps.contains(expected), "\(expected) is not reached")
        }
        for step in 1...steps.count { _ = try await killedPress(at: step) }
    }

    @Test(
        "P28: the program or LuLu's rule replaced while the scope menu is open is noticed, with no press",
        arguments: ["program file", "rule"])
    func replacedWhileScopeMenuOpen(what: String) async {
        let h = Harness()
        let snapshot = h.ready()
        h.windows.beforeSelectScope = { [weak h] in
            guard let h else { return }
            if what == "rule" {
                h.rules.state.update { $0 = [h.savedRule("owner-now", action: .block)] }
            } else {
                h.verifier.state.update { _ = $0.changed.insert(4242) }
            }
        }
        let report = await h.press.press(h.allow(snapshot))
        if what == "rule" {
            guard case .ownerRule = abort(report) else {
                Issue.record("expected ownerRule, got \(String(describing: abort(report)))")
                return
            }
        } else {
            #expect(abort(report) == .changed("the program changed"))
        }
        #expect(h.presses.isEmpty)
        #expect(journalIsClean(h))
    }
}
