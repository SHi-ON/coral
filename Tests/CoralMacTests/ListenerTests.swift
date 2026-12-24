import CoralCore
import CoralTestSupport
import Dispatch
import Foundation
import Testing

@testable import CoralMac

/// Listener-level cases (docs/test-cases-live.md D, plus the stale-result, status and
/// SIGTERM obligations of 4.2). Real accessibility and presses stay unrun: every driver
/// here is a fake and the clock only moves when the test moves it.
@Suite(.serialized) struct ListenerTests {
    private static let lulu1 = ProcessIdentity(pid: 501, startSeconds: 10, startMicroseconds: 0)
    private static let lulu2 = ProcessIdentity(pid: 502, startSeconds: 20, startMicroseconds: 0)
    private static let lulu3 = ProcessIdentity(pid: 503, startSeconds: 30, startMicroseconds: 0)
    private static let toolPath = "/opt/invented/tool"
    private static let program = Program(
        key: toolPath, path: toolPath, name: "tool", signer: .unsigned)
    private static let developerProgram = Program(
        key: "com.example.tool:Developer ID Application: Example (TEAM123456)",
        path: toolPath, name: "tool",
        signer: .developer("Developer ID Application: Example (TEAM123456)"))

    /// The window driver as the real one behaves: a successful scope or duration change is
    /// read back in the next reading, and the press hook runs after the fake answers.
    private final class LiveWindows: WindowDriver, @unchecked Sendable {
        let fake: FakeWindowDriver
        var afterPress: ((AlertSnapshot, RuleAction, RuleDuration) -> Void)?
        let durations = Locked<[UInt64: RuleDuration]>([:])

        init(fake: FakeWindowDriver) { self.fake = fake }

        func isPermitted() -> Bool { fake.isPermitted() }
        func requestPermission() { fake.requestPermission() }
        func list() -> Result<WindowList, WindowsUnavailable> { fake.list() }
        func read(_ window: WindowToken) -> WindowRead { fake.read(window) }
        func isUnchanged(lulu: ProcessIdentity) -> Bool { fake.isUnchanged(lulu: lulu) }
        func ownerActivity(_ window: WindowToken) -> OwnerActivity? { fake.ownerActivity(window) }
        func openDetails(_ window: WindowToken) -> ControlResult { fake.openDetails(window) }

        func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
            let result = fake.selectRemoteEndpoint(window)
            if result == .done { update(window) { $0.scope = .remoteEndpoint } }
            return result
        }

        func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
            durations.update { $0[window.number] = duration }
            let result = fake.setDuration(duration, in: window)
            if result == .done { update(window) { $0.duration = Self.shown(duration) } }
            return result
        }

        func putBack(
            _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
        ) -> ControlResult {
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

        func press(_ action: RuleAction, in window: WindowToken) -> PressAttempt {
            var snapshot: AlertSnapshot?
            fake.state.update { state in
                for reading in state.windows {
                    if case .full(let found) = reading, found.id.window == window {
                        snapshot = found
                    }
                }
            }
            let attempt = fake.press(action, in: window)
            if let snapshot {
                afterPress?(snapshot, action, durations.value[snapshot.id.window.number] ?? .always)
            }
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

    /// A driver that records the largest number of simultaneous entries and can hold a
    /// press inside the driver until the test lets it through.
    private final class GateWindows: WindowDriver, @unchecked Sendable {
        let inner: LiveWindows
        let inside = Locked(0)
        let maxInside = Locked(0)
        let enteredPress = Locked(false)
        let gate = DispatchSemaphore(value: 0)

        init(inner: LiveWindows) { self.inner = inner }

        private func enter() {
            let count = inside.update {
                $0 += 1
                return $0
            }
            maxInside.update { $0 = max($0, count) }
        }

        private func exit() { inside.update { $0 -= 1 } }

        func isPermitted() -> Bool { inner.isPermitted() }
        func requestPermission() { inner.requestPermission() }

        func list() -> Result<WindowList, WindowsUnavailable> {
            enter()
            defer { exit() }
            return inner.list()
        }

        func read(_ window: WindowToken) -> WindowRead {
            enter()
            defer { exit() }
            return inner.read(window)
        }

        func isUnchanged(lulu: ProcessIdentity) -> Bool { inner.isUnchanged(lulu: lulu) }

        func ownerActivity(_ window: WindowToken) -> OwnerActivity? {
            enter()
            defer { exit() }
            return inner.ownerActivity(window)
        }

        func openDetails(_ window: WindowToken) -> ControlResult {
            enter()
            defer { exit() }
            return inner.openDetails(window)
        }

        func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
            enter()
            defer { exit() }
            return inner.selectRemoteEndpoint(window)
        }

        func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult {
            enter()
            defer { exit() }
            return inner.setDuration(duration, in: window)
        }

        func putBack(
            _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
        ) -> ControlResult {
            enter()
            defer { exit() }
            return inner.putBack(original, ifStill: ours, in: window)
        }

        func press(_ action: RuleAction, in window: WindowToken) -> PressAttempt {
            enter()
            defer { exit() }
            enteredPress.update { $0 = true }
            gate.wait()
            return inner.press(action, in: window)
        }
    }

    /// A ledger that counts every entry, so a test can prove the listener stays out of the
    /// ledger while a press is in flight.
    private final class CountingLedger: LedgerStore, @unchecked Sendable {
        let inner: FakeLedgerStore
        let calls = Locked<[String: Int]>([:])

        init(inner: FakeLedgerStore) { self.inner = inner }

        private func bump(_ name: String) { calls.update { $0[name, default: 0] += 1 } }

        func isOn() throws -> Bool {
            bump("isOn")
            return try inner.isOn()
        }
        func setOn(_ on: Bool) throws {
            bump("setOn")
            try inner.setOn(on)
        }
        func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64 {
            bump("record")
            return try inner.record(rule, decision, at: date)
        }
        func markApplied(_ id: Int64, savedRuleID: String?) throws {
            bump("markApplied")
            try inner.markApplied(id, savedRuleID: savedRuleID)
        }
        func entry(_ id: Int64) throws -> LedgerEntry? {
            bump("entry")
            return try inner.entry(id)
        }
        func entry(for connection: ConnectionKey) throws -> LedgerEntry? {
            bump("entryFor")
            return try inner.entry(for: connection)
        }
        func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry] {
            bump("entries")
            return try inner.entries(verdict: verdict, limit: limit)
        }
        func history(_ id: Int64) throws -> [LedgerHistory] {
            bump("history")
            return try inner.history(id)
        }
        func ownerChoices() throws -> [OwnerChoice] {
            bump("ownerChoices")
            return try inner.ownerChoices()
        }
        func removeOwnerDecision(_ id: Int64) throws {
            bump("removeOwnerDecision")
            try inner.removeOwnerDecision(id)
        }
        func revision() throws -> Int64 {
            bump("revision")
            return try inner.revision()
        }
        func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value? {
            bump("withPressLock")
            return try inner.withPressLock(body)
        }
    }

    /// A journal that can park a press inside its step-1 load, so a test can look at
    /// what else touches the journal while that press is in flight. While armed, every
    /// stop-record read is counted: the test arms it just before the switch flip whose
    /// delivery spawns the press, so any counted read came from that flip's poll —
    /// after the delivery, while the press belongs to the journal alone.
    private final class GatedJournal: Journal, @unchecked Sendable {
        let fake: FakeJournal
        let armed = Locked(false)
        let loadEntered = Locked(false)
        let releaseGate = DispatchSemaphore(value: 0)
        let stopCallsWhileArmed = Locked(0)

        init(fake: FakeJournal) { self.fake = fake }

        func load() throws -> JournalState {
            if armed.value {
                loadEntered.update { $0 = true }
                _ = releaseGate.wait(timeout: .now() + 30)
            }
            return try fake.load()
        }

        func save(_ state: JournalState) throws { try fake.save(state) }

        func stopRecord() throws -> StopRecord? {
            if armed.value { stopCallsWhileArmed.update { $0 += 1 } }
            return try fake.stopRecord()
        }

        func saveStop(_ record: StopRecord) throws { try fake.saveStop(record) }
        func removeStop() throws { try fake.removeStop() }
    }

    /// Test-only: every member is a thread-safe fake or an immutable value.
    private final class Harness: @unchecked Sendable {
        let clock = FakeClock()
        let folder = try! TemporaryFolder()
        let paths: CoralPaths
        let windowsFake: FakeWindowDriver
        let windows: LiveWindows
        var windowsOverride: (any WindowDriver)?
        var ledgerOverride: (any LedgerStore)?
        var journalOverride: GatedJournal?
        let verifier: FakeProgramVerifier
        let rules: FakeRulesSource
        let judge: FakeJudge
        let resolver = FakeNameResolver(clock: FakeClock())
        let ledger: FakeLedgerStore
        let journal: FakeJournal
        let session: FakeSessionState
        let notifier: FakeNotifier
        let policyBox: Locked<Data?>
        let shutdowns = Locked(0)
        let savedCounter = Locked(0)
        let programsByPID = Locked<[Int32: Program]>([:])
        let addRuleOnPress = Locked(true)

        init(switchOn: Bool = true) {
            paths = CoralPaths(home: folder.url)
            let clock = self.clock
            windowsFake = FakeWindowDriver(clock: clock)
            windowsFake.state.update { $0.lulu = ListenerTests.lulu1 }
            windows = LiveWindows(fake: windowsFake)
            verifier = FakeProgramVerifier(clock: clock)
            rules = FakeRulesSource(clock: clock)
            judge = FakeJudge(clock: clock)
            ledger = FakeLedgerStore(clock: clock)
            ledger.state.update { $0.on = switchOn }
            journal = FakeJournal(clock: clock)
            session = FakeSessionState(clock: clock)
            notifier = FakeNotifier(clock: clock)
            policyBox = Locked<Data?>(Data(Self.policyText().utf8))
            let windows = self.windows
            windows.afterPress = { [weak self] snapshot, action, duration in
                guard let self, addRuleOnPress.value else { return }
                rules.state.update {
                    $0.append(savedRule(for: snapshot, action: action, duration: duration))
                }
            }
        }

        static func policyText(blockSite: Bool = false) -> String {
            let entry =
                blockSite
                ? """
                [[block]]
                reason = "the owner refuses this site"
                programs = ["/opt/invented/*"]
                hosts = ["www.site.example"]
                """
                : """
                [[allow]]
                reason = "the invented tool may use the example host"
                programs = ["/opt/invented/*"]
                hosts = ["example.com"]
                """
            return """
                statement = "Allow what the invented tools need."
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

                \(entry)
                """
        }

        func makeListener(actingAllowed: Bool = true) -> Listener {
            let judge = self.judge
            let shutdowns = self.shutdowns
            let policyBox = self.policyBox
            return Listener(
                home: "/Users/ada", statusURL: paths.status, windows: windowsOverride ?? windows,
                verifier: verifier, rules: rules, judge: judge,
                judgeShutdown: { shutdowns.update { $0 += 1 } },
                judgeSettingsKey: ("/opt/tools/bin/omp", "@judge", 20),
                makeJudge: { _ in (judge, { shutdowns.update { $0 += 1 } }) },
                resolver: resolver, ledger: ledgerOverride ?? ledger,
                journal: journalOverride ?? journal,
                notifier: notifier,
                session: session, clock: clock, wall: clock.wall,
                decisionLog: DecisionLog(url: paths.decisionLog),
                diagnostics: RotatingFile(url: paths.log),
                policyData: { policyBox.value },
                policyStore: PolicyStore(home: "/Users/ada"),
                actingAllowed: actingAllowed)
        }

        func snapshot(
            number: UInt64, pid: Int32, host: String = "example.com", port: UInt16 = 443,
            lulu: ProcessIdentity = ListenerTests.lulu1
        ) -> AlertSnapshot {
            let endpoint = Endpoint(
                shown: host,
                address: IPAddress(host)?.description ?? "192.0.2.10",
                port: port, transport: "TCP")
            let window = WindowToken(lulu: lulu, number: number)
            let fingerprint = AlertID.fingerprint(
                pid: pid, path: ListenerTests.toolPath, endpoint: endpoint, timeStamp: "10:00:01")
            return AlertSnapshot(
                id: AlertID(window: window, fingerprint: fingerprint), pid: pid, name: "tool",
                path: ListenerTests.toolPath, args: "", timeStamp: "10:00:01",
                endpoint: endpoint, scope: .process, duration: .always)
        }

        func addWindow(_ snapshot: AlertSnapshot) {
            windowsFake.state.update { $0.windows.append(.full(snapshot)) }
        }

        func verifyOK(pid: Int32, program: Program = ListenerTests.program) {
            programsByPID.update { $0[pid] = program }
            verifier.state.update {
                $0.outcomes[pid] = .verified(
                    VerifiedProgram(
                        program: program,
                        process: ProcessIdentity(
                            pid: pid, startSeconds: 100, startMicroseconds: 0),
                        file: FileStamp(device: 1, inode: 2, size: 3, modified: 4, changed: 5)))
            }
        }

        func savedRule(
            _ uuid: String? = nil, for snapshot: AlertSnapshot, action: RuleAction,
            duration: RuleDuration = .always
        ) -> LuLuRule {
            let next = savedCounter.update { count in
                count += 1
                return count
            }
            let program = programsByPID.value[snapshot.pid] ?? ListenerTests.program
            let created = Int(clock.date.timeIntervalSince1970)
            let expiration: Int? =
                switch duration {
                case .always, .once: nil
                case .hours(let hours): created + hours * 3600
                }
            return LuLuRule(
                uuid: uuid ?? "saved-\(next)", key: program.key,
                path: program.path, name: "tool", signer: program.signer,
                host: snapshot.endpoint.shown, port: String(snapshot.endpoint.port),
                action: action, kind: 3, matchType: .exact, disabled: false,
                created: created, scope: 1,
                expiration: expiration, pid: nil, temporary: duration != .always)
        }

        var presses: [FakeWindowDriver.Change] {
            windowsFake.state.value.changes.filter { if case .press = $0 { true } else { false } }
        }

        func logLines() -> [LogRecord] {
            guard let data = try? Data(contentsOf: paths.decisionLog),
                let text = String(data: data, encoding: .utf8)
            else { return [] }
            return text.split(separator: "\n").compactMap {
                try? JSONDecoder().decode(LogRecord.self, from: Data($0.utf8))
            }
        }

        func status() -> ListenStatus? { try? ListenStatus.load(from: paths.status) }

        func start(_ listener: Listener) -> Task<Void, Never> {
            Task { await listener.run() }
        }

        func park() async { await clock.waitForSleepers(1) }

        func step(seconds: Int = 1) async {
            for _ in 0..<(seconds * 2) {
                clock.advance(by: .milliseconds(500))
                await clock.waitForSleepers(1)
            }
        }

        func spin(until condition: @Sendable () -> Bool, budget: Int = 200_000) async {
            for _ in 0..<budget {
                if condition() { return }
                await Task.yield()
            }
        }

        /// One tick at a time, yielding between ticks so spawned work can land, until the condition
        /// holds or the fake-time budget runs out. Spawned verify and press work needs scheduling,
        /// not fake time, but a retry only becomes due on a tick, so neither advancing in bulk nor
        /// yielding at a frozen clock can be relied on. The budget is several times the book's
        /// longest retry pause (30 s); reachable conditions are met long before it runs out.
        func stepUntil(_ condition: @Sendable () -> Bool, seconds: Int) async {
            for _ in 0..<(seconds * 2) {
                if condition() { return }
                clock.advance(by: .milliseconds(500))
                await clock.waitForSleepers(1)
                await spin(until: condition, budget: 1_000)
            }
        }

        func stop(_ listener: Listener, _ runTask: Task<Void, Never>) async {
            await listener.terminate()
            await runTask.value
        }
    }

    // MARK: - L01: unlock burst

    @Test(
        "L01 unlock reads nothing while locked, presses live alerts first, closes ended ones after the proof")
    func unlockBurst() async {
        let h = Harness()
        h.session.state.update { $0 = .locked }
        var live: [AlertSnapshot] = []
        for number in 1...3 {
            let pid = Int32(1000 + number)
            let snap = h.snapshot(number: UInt64(number), pid: pid)
            h.addWindow(snap)
            h.verifyOK(pid: pid)
            live.append(snap)
        }
        var ended: [AlertSnapshot] = []
        for number in 4...5 {
            let pid = Int32(2000 + number)
            let snap = h.snapshot(number: UInt64(number), pid: pid)
            h.addWindow(snap)
            h.verifyOK(pid: pid)
            h.verifier.state.update { $0.exited.insert(pid) }
            ended.append(snap)
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.windowsFake.faults.count(of: .list) == 0, "locked: nothing is read")
        #expect(h.status()?.screenLockedSince != nil, "status says since when locked")
        h.session.state.update { $0 = .usable }
        await h.step(seconds: 2)
        await h.stepUntil({ h.presses.count == 3 }, seconds: 300)
        #expect(h.presses.count == 3)
        #expect(
            h.presses.allSatisfy { change in
                if case .press(let action, let token) = change {
                    return action == .allow && live.contains { $0.id.window == token }
                }
                return false
            })
        await h.step(seconds: 76)
        await h.stepUntil({ h.presses.count == 5 }, seconds: 300)
        #expect(h.presses.count == 5)
        #expect(
            h.presses.suffix(2).allSatisfy { change in
                if case .press(let action, let token) = change {
                    return action == .block && ended.contains { $0.id.window == token }
                }
                return false
            }, "live alerts press first; ended programs are closed last")
        await h.stop(listener, run)
    }

    // MARK: - L02/L03: judge scheduling does not block policy alerts

    @Test("L02 20 hanging judge calls do not delay a policy alert, and every call gets its turn")
    func hangingJudgeDoesNotBlockPolicy() async {
        let h = Harness()
        let fixed = h.snapshot(number: 1, pid: 1101)
        h.addWindow(fixed)
        h.verifyOK(pid: 1101)
        var judged: [AlertSnapshot] = []
        for number in 2...21 {
            let pid = Int32(1100 + number)
            let snapshot = h.snapshot(
                number: UInt64(number), pid: pid, host: "www\(number).site.example")
            h.addWindow(snapshot)
            h.verifyOK(pid: pid, program: ListenerTests.developerProgram)
            judged.append(snapshot)
        }
        h.judge.faults.set(.hang, on: .judge)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.judge.faults.waitUntilHung(.judge, count: 20)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        #expect(
            h.presses == [.press(.allow, fixed.id.window)],
            "the policy alert presses while the judge hangs")
        #expect(h.judge.faults.count(of: .judge) == 20, "all 20 judge calls are hanging")
        h.judge.faults.release(.judge)
        await h.stepUntil({ h.presses.count == 21 }, seconds: 300)
        #expect(h.presses.count == 21, "every hanging call answered and pressed afterwards")
        let tokens = Set(
            h.presses.compactMap { change -> WindowToken? in
                if case .press(_, let token) = change { return token }
                return nil
            })
        #expect(tokens == Set(([fixed] + judged).map(\.id.window)))
        await h.stop(listener, run)
    }

    @Test("L03 a slow judge answer (6.9 s) lets the fixed-allow alert press first")
    func slowJudgePressesSecond() async {
        let h = Harness()
        let judged = h.snapshot(number: 1, pid: 1201, host: "www.site.example")
        let fixed = h.snapshot(number: 2, pid: 1202)
        h.addWindow(judged)
        h.addWindow(fixed)
        h.verifyOK(pid: 1201, program: ListenerTests.developerProgram)
        h.verifyOK(pid: 1202)
        h.judge.faults.set(.late(.seconds(6.9)), on: .judge, times: 1)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 1)
        // The budget stays inside the judge's 6.9 s late window, so the judged alert cannot
        // answer and press first while the fixed one is still landing.
        await h.stepUntil({ h.presses.count == 1 }, seconds: 5)
        #expect(h.presses == [.press(.allow, fixed.id.window)])
        await h.step(seconds: 7)
        await h.stepUntil({ h.presses.count == 2 }, seconds: 300)
        #expect(
            h.presses == [
                .press(.allow, fixed.id.window), .press(.allow, judged.id.window),
            ])
        await h.stop(listener, run)
    }

    // MARK: - L04: many failing verifications, then success

    @Test("L04 35 alerts failing verification for 10 s are all pressed afterwards, with bounded checks")
    func failingVerificationsThenSuccess() async {
        let h = Harness()
        for number in 1...35 {
            let pid = Int32(3000 + number)
            h.addWindow(h.snapshot(number: UInt64(number), pid: pid))
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 10)
        await h.stepUntil({ h.verifier.faults.count(of: .verify) >= 35 }, seconds: 30)
        #expect(h.presses.isEmpty)
        for number in 1...35 { h.verifyOK(pid: Int32(3000 + number)) }
        await h.stepUntil({ h.presses.count == 35 }, seconds: 300)
        #expect(h.presses.count == 35)
        let tokens = Set(
            h.presses.compactMap { change -> WindowToken? in
                if case .press(_, let token) = change { return token }
                return nil
            })
        #expect(tokens.count == 35, "each alert pressed exactly once")
        #expect(
            h.verifier.faults.count(of: .verify) <= 35 * 30,
            "checks per alert stay on the book's pace")
        await h.stop(listener, run)
    }

    // MARK: - L07/L11: one listener through the flock

    @Test("L07 a second listener waits on listen.lock and takes over when the first exits")
    func listenerLockContention() async {
        let a = Harness()
        let b = Harness()
        let lockURL = a.paths.lock
        let first = ListenLock.acquire(lockURL)
        #expect(first != nil)
        #expect(ListenLock.tryAcquire(lockURL) == nil, "held lock refuses a second listener")
        let listenerA = a.makeListener()
        let runA = a.start(listenerA)
        await a.park()
        let bListener = Locked<Listener?>(nil)
        let bRun = Task.detached {
            guard let lock = ListenLock.acquire(lockURL) else { return }
            defer { lock.release() }
            let listener = b.makeListener()
            bListener.update { $0 = listener }
            await listener.run()
        }
        await a.step(seconds: 1)
        for _ in 0..<1000 { await Task.yield() }
        #expect(b.windowsFake.faults.count(of: .list) == 0, "second listener has not started")
        first?.release()
        await b.stepUntil({ b.windowsFake.faults.count(of: .list) >= 1 }, seconds: 30)
        #expect(b.windowsFake.faults.count(of: .list) >= 1, "second listener takes over")
        if let listenerB = bListener.value {
            await b.stop(listenerB, Task { await bRun.value })
        }
        await bRun.value
        await a.stop(listenerA, runA)
    }

    @Test("L11 a lock file that cannot be opened refuses the listener")
    func lockCannotBeOpened() throws {
        let folder = try TemporaryFolder()
        let blocker = folder.url.appending(path: "blocker")
        try Data().write(to: blocker)
        #expect(ListenLock.acquire(blocker.appending(path: "listen.lock")) == nil)
    }

    // MARK: - L09: permission loss and return

    @Test("L09 permission revoked notifies once per loss; alerts are answered after it returns")
    func permissionLossAndReturn() async {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 1401)
        h.addWindow(snap)
        h.verifyOK(pid: 1401)
        h.windowsFake.state.update { $0.unavailable = .noPermission }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 3)
        await h.stepUntil(
            { h.notifier.state.value.posted.contains(.permissionLost) }, seconds: 300)
        #expect(h.status()?.permission == .missing)
        #expect(h.notifier.state.value.posted.filter { $0 == .permissionLost }.count == 1)
        #expect(h.presses.isEmpty)
        h.windowsFake.state.update { $0.unavailable = nil }
        await h.step(seconds: 1)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 300)
        #expect(h.presses == [.press(.allow, snap.id.window)])
        #expect(h.status()?.permission == .granted)
        #expect(h.notifier.state.value.posted.filter { $0 == .permissionLost }.count == 1)
        await h.stop(listener, run)
    }

    // MARK: - L12: LuLu restart reporting

    @Test("L12 after a LuLu restart, new any-host passive allow rules are reported once")
    func luluRestartReporting() async {
        let h = Harness()
        func passiveAllow(_ uuid: String) -> LuLuRule {
            LuLuRule(
                uuid: uuid, key: ListenerTests.toolPath, path: ListenerTests.toolPath,
                name: "tool", signer: .unsigned, host: "*", port: "443", action: .allow,
                kind: 4, matchType: .exact, created: 1_800_000_000, scope: 1)
        }
        h.rules.state.update {
            $0 = [
                passiveAllow("old-passive"),
                LuLuRule(
                    uuid: "old-user", key: ListenerTests.toolPath, path: ListenerTests.toolPath,
                    name: "tool", signer: .unsigned, host: "*", port: "443", action: .allow,
                    kind: 3, matchType: .exact, created: 1_800_000_000, scope: 1),
            ]
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 1)
        h.rules.state.update {
            $0.append(passiveAllow("new-passive"))
            $0.append(
                LuLuRule(
                    uuid: "new-block", key: ListenerTests.toolPath, path: ListenerTests.toolPath,
                    name: "tool", signer: .unsigned, host: "*", port: "443", action: .block,
                    kind: 4, matchType: .exact, created: 1_800_000_000, scope: 1))
            $0.append(
                LuLuRule(
                    uuid: "new-user", key: ListenerTests.toolPath, path: ListenerTests.toolPath,
                    name: "tool", signer: .unsigned, host: "*", port: "443", action: .allow,
                    kind: 3, matchType: .exact, created: 1_800_000_000, scope: 1))
        }
        h.windowsFake.state.update { $0.lulu = ListenerTests.lulu2 }
        await h.step(seconds: 1)
        await h.stepUntil(
            {
                if case .luluRestarted = h.notifier.state.value.posted.last { return true }
                return false
            }, seconds: 300)
        #expect(h.notifier.state.value.posted.count == 1)
        if case .luluRestarted(let rules) = h.notifier.state.value.posted.last {
            #expect(rules.map(\.uuid) == ["new-passive"])
        }
        h.windowsFake.state.update { $0.lulu = ListenerTests.lulu3 }
        await h.step(seconds: 1)
        await h.stepUntil({ h.notifier.state.value.posted.count == 2 }, seconds: 300)
        if case .luluRestarted(let rules) = h.notifier.state.value.posted.last {
            #expect(rules.isEmpty, "the same rule is reported once, not again")
        }
        await h.stop(listener, run)
    }

    // MARK: - Stale results

    @Test("a judge answer for a superseded generation is dropped; the new policy decides")
    func staleJudgeResultDropped() async {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 1501, host: "www.site.example")
        h.addWindow(snap)
        h.verifyOK(pid: 1501)
        h.judge.faults.set(.hang, on: .judge)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.judge.faults.waitUntilHung(.judge, count: 1)
        h.policyBox.update { $0 = Data(Harness.policyText(blockSite: true).utf8) }
        await h.step(seconds: 1)
        h.judge.faults.release(.judge)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 300)
        #expect(h.presses == [.press(.block, snap.id.window)], "the late allow answer changes nothing")
        await h.stepUntil({ h.logLines().contains { $0.verdict == .block } }, seconds: 300)
        #expect(h.logLines().contains { $0.verdict == .block })
        #expect(!h.logLines().contains { $0.verdict == .allow })
        await h.stop(listener, run)
    }

    // MARK: - Status

    @Test("status is fresh, lists open alerts, and is rewritten at least every 30 s")
    func statusFreshness() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 1601))
        // No verification outcome: the alert stays open.
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.status() != nil }, seconds: 30)
        await h.step(seconds: 1)
        let first = h.status()
        #expect(first?.permission == .granted)
        #expect(first?.openAlerts.count == 1)
        #expect(first?.openAlerts.first?.host == "example.com")
        #expect(first?.openAlerts.first?.program == "tool")
        #expect(first?.openAlerts.first?.reason.contains("not verified") == true)
        #expect(first?.isStale(at: h.clock.date) == false)
        let firstTS = first?.ts ?? 0
        await h.step(seconds: 31)
        let later = h.status()
        #expect((later?.ts ?? 0) > firstTS, "heartbeat rewrites the status file")
        #expect(later?.isStale(at: h.clock.date) == false)
        await h.stop(listener, run)
    }

    // MARK: - SIGTERM (L10)

    @Test("L10 SIGTERM finishes the press confirmation, writes nothing else, and ends the gateway")
    func sigtermDuringPress() async {
        let h = Harness()
        h.addRuleOnPress.update { $0 = false }
        let snap = h.snapshot(number: 1, pid: 1701)
        h.addWindow(snap)
        h.verifyOK(pid: 1701)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        #expect(h.journal.state.value.journal.intent != nil, "intent written before the press")
        let statusBefore = try? Data(contentsOf: h.paths.status)
        let logBefore = try? Data(contentsOf: h.paths.decisionLog)
        let shutdownsBefore = h.shutdowns.value
        // Both sleepers are registered: the listener loop's and the press confirmation's.
        await h.clock.waitForSleepers(2)
        let term = Task { await listener.terminate() }
        // terminate() ends the listener and only then cancels the loop; the loop's sleeper
        // leaving is the deterministic sign it has begun. Until then the press cannot be
        // confirmed, because the rule has not appeared and the clock is frozen.
        await h.clock.waitForSleepersAtMost(1)
        // The press is unconfirmed; let LuLu's rule appear, then let time pass.
        h.rules.state.update { $0.append(h.savedRule(for: snap, action: .allow)) }
        h.clock.advance(by: .seconds(1))
        await term.value
        await run.value
        #expect(h.shutdowns.value == shutdownsBefore + 1, "gateway ended exactly once")
        #expect(h.journal.state.value.journal.intent != nil, "intent left for restart recovery")
        #expect((try? Data(contentsOf: h.paths.status)) == statusBefore, "nothing else written")
        #expect((try? Data(contentsOf: h.paths.decisionLog)) == logBefore, "no record written")
        #expect(h.presses.count == 1)
    }

    @Test("S7: a press spawned by the switch delivery owns the journal until it finishes")
    func switchDeliveryPressOwnsJournal() async {
        let h = Harness(switchOn: false)
        let gated = GatedJournal(fake: h.journal)
        h.journalOverride = gated
        let snap = h.snapshot(number: 1, pid: 2001)
        h.addWindow(snap)
        h.verifyOK(pid: 2001)
        h.verifier.state.update { $0.exited.insert(2001) }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        // Let the ended proof accumulate while switched off; the close waits for the switch.
        await h.step(seconds: 76)
        gated.armed.update { $0 = true }
        h.ledger.state.update { $0.on = true }
        // The switch delivery spawns the ended close inside its own drain; the press
        // parks at its step-1 journal load, in flight.
        await h.stepUntil({ gated.loadEntered.value }, seconds: 30)
        await h.step(seconds: 2)
        #expect(
            gated.stopCallsWhileArmed.value == 0,
            "pollExternal must not touch the journal after a delivery that spawned a press")
        gated.armed.update { $0 = false }
        gated.releaseGate.signal()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 300)
        #expect(h.presses == [.press(.block, snap.id.window)])
        await h.stop(listener, run)
    }

    // MARK: - Watchdog progress (S5)

    @Test("S5: listener progress does not advance while a press is in flight")
    func progressFrozenDuringPress() async {
        let h = Harness()
        h.addRuleOnPress.update { $0 = false }
        let snap = h.snapshot(number: 1, pid: 1702)
        h.addWindow(snap)
        h.verifyOK(pid: 1702)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        // The press is in flight confirming: both the loop and the confirmation are parked.
        await h.clock.waitForSleepers(2)
        let frozen = listener.progress
        await h.step(seconds: 3)
        #expect(
            listener.progress == frozen,
            "a press stuck in flight must starve progress so the watchdog can fire")
        // Once the press finishes, ticks (and progress) resume.
        h.rules.state.update { $0.append(h.savedRule(for: snap, action: .allow)) }
        await h.stepUntil({ listener.progress > frozen }, seconds: 30)
        #expect(listener.progress > frozen)
        await h.stop(listener, run)
    }

    // MARK: - Switched off

    @Test("switched off records what Coral would have done, presses and opens nothing")
    func switchedOffRecords() async {
        let h = Harness(switchOn: false)
        let snap = h.snapshot(number: 1, pid: 1801)
        h.addWindow(snap)
        h.verifyOK(pid: 1801)
        let collapsedToken = WindowToken(lulu: ListenerTests.lulu1, number: 2)
        h.windowsFake.state.update {
            $0.windows.append(.collapsed(collapsedToken, name: "tool", endpoint: "example.com"))
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        await h.stepUntil(
            { h.logLines().contains { $0.reason.contains("would allow") } }, seconds: 300)
        #expect(h.presses.isEmpty)
        #expect(
            !h.windowsFake.state.value.changes.contains { if case .openDetails = $0 { true } else { false } })
        h.ledger.state.update { $0.on = true }
        await h.step(seconds: 1)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 300)
        #expect(h.presses == [.press(.allow, snap.id.window)])
        await h.stop(listener, run)
    }

    // MARK: - C14.30: own signature gate

    @Test("C14.30 an ad hoc own signature refuses acting and is reported in the stop file and status")
    func adHocSignatureRefused() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 1901))
        h.verifyOK(pid: 1901)
        let listener = h.makeListener(actingAllowed: false)
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.presses.isEmpty)
        #expect(
            !h.windowsFake.state.value.changes.contains { if case .openDetails = $0 { true } else { false } })
        #expect(h.windowsFake.faults.count(of: .list) > 0, "Coral still reads and reports")
        #expect(h.journal.state.value.stop?.reason.contains("signature") == true)
        #expect(h.status() != nil)
        await h.stepUntil(
            {
                h.notifier.state.value.posted.contains {
                    if case .stopped(let reason) = $0 { return reason.contains("signature") }
                    return false
                }
            }, seconds: 300)
        #expect(!h.logLines().contains { $0.verdict == .allow || $0.verdict == .block })
        await h.stop(listener, run)
    }

    // MARK: - Journal recovery at startup

    @Test("a damaged journal stops acting until the owner removes it; windows are still listed")
    func damagedJournalStopsActing() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 2001))
        h.verifyOK(pid: 2001)
        h.journal.faults.set(.fail("damaged"), on: .load)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.windowsFake.faults.count(of: .list) > 0)
        #expect(h.presses.isEmpty)
        await h.stop(listener, run)
    }

    @Test("a press proven at restart recovery is applied once in the ledger and logged once")
    func recoveredPressCompleted() async throws {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 2101)
        h.addWindow(snap)
        h.verifyOK(pid: 2101)
        let decision = Decision(verdict: .allow, source: .policy, reason: "policy allows")
        let rule = h.savedRule("saved-old", for: snap, action: .allow)
        let ledgerID = try h.ledger.record(rule, decision, at: h.clock.date)
        h.rules.state.update { $0 = [rule] }
        h.journal.state.update {
            $0.journal = JournalState(
                intent: PressIntent(
                    operation: "op-old", lulu: ListenerTests.lulu1,
                    fingerprint: snap.id.fingerprint, program: ListenerTests.program,
                    path: ListenerTests.toolPath, endpoint: snap.endpoint, action: .allow,
                    duration: .always, time: h.clock.date, ruleIDsBefore: [],
                    ledgerID: ledgerID))
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        let entry = try h.ledger.entry(ledgerID)
        #expect(entry?.applied == true)
        #expect(h.logLines().filter { $0.verdict == .allow }.count == 1)
        #expect(h.logLines().first { $0.verdict == .allow }?.savedRuleUUID == "saved-old")
        #expect(h.presses.isEmpty, "the recovered alert is never pressed twice")
        await h.stop(listener, run)
    }

    // MARK: - One press at a time against the shared driver and ledger

    @Test("while a press is in flight the listener does not enter the driver or the ledger")
    func pressInFlightExcludesConcurrentAccess() async {
        let h = Harness()
        let gate = GateWindows(inner: h.windows)
        h.windowsOverride = gate
        let counting = CountingLedger(inner: h.ledger)
        h.ledgerOverride = counting
        let snap = h.snapshot(number: 1, pid: 2201)
        h.addWindow(snap)
        h.verifyOK(pid: 2201)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ gate.enteredPress.value }, seconds: 30)
        let listsAtGate = h.windowsFake.faults.count(of: .list)
        let readsAtGate = h.windowsFake.faults.count(of: .read)
        let ledgerAtGate = counting.calls.value
        await h.step(seconds: 3)
        for _ in 0..<1000 { await Task.yield() }
        #expect(
            h.windowsFake.faults.count(of: .list) == listsAtGate,
            "no window list while the press holds the driver")
        #expect(h.windowsFake.faults.count(of: .read) == readsAtGate)
        #expect(counting.calls.value == ledgerAtGate, "no ledger entry while the press is in flight")
        #expect(gate.maxInside.value == 1, "driver entries never overlap")
        gate.gate.signal()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 300)
        await h.stepUntil({ h.logLines().contains { $0.verdict == .allow } }, seconds: 300)
        #expect(gate.maxInside.value == 1)
        await h.stop(listener, run)
    }

    // MARK: - L01/L02 at the sizes of docs/test-cases-live.md D

    @Test("L01 with 35 alerts: 10 live pressed first after unlock, 25 ended closed after the proof")
    func unlockBurst35() async {
        let h = Harness()
        h.session.state.update { $0 = .locked }
        var live: [AlertSnapshot] = []
        var ended: [AlertSnapshot] = []
        for number in 1...10 {
            let pid = Int32(4000 + number)
            let snap = h.snapshot(number: UInt64(number), pid: pid)
            h.addWindow(snap)
            h.verifyOK(pid: pid)
            live.append(snap)
        }
        for number in 11...35 {
            let pid = Int32(4000 + number)
            let snap = h.snapshot(number: UInt64(number), pid: pid)
            h.addWindow(snap)
            // No verification outcome: a dead program cannot be verified.
            h.verifier.state.update { $0.exited.insert(pid) }
            ended.append(snap)
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.windowsFake.faults.count(of: .list) == 0, "locked: nothing is read")
        h.session.state.update { $0 = .usable }
        for _ in 0..<60 where h.presses.count < 10 {
            let before = h.presses.count
            await h.step(seconds: 1)
            await h.spin { h.presses.count > before }
        }
        await h.spin { h.presses.count == 10 }
        let allowNumbers = h.presses.compactMap { change -> UInt64? in
            if case .press(.allow, let token) = change { return token.number }
            return nil
        }
        #expect(
            Set(allowNumbers) == Set(1...10) && allowNumbers.count == 10,
            "the 10 live alerts are pressed first, got \(allowNumbers) of \(h.presses.count) presses")
        await h.step(seconds: 76)
        for _ in 0..<40 where h.presses.count < 35 {
            let before = h.presses.count
            await h.step(seconds: 2)
            await h.spin { h.presses.count > before }
        }
        await h.spin { h.presses.count == 35 }
        #expect(
            Set(
                h.presses.suffix(25).compactMap { change -> WindowToken? in
                    if case .press(.block, let token) = change { return token }
                    return nil
                }) == Set(ended.map(\.id.window)),
            "the 25 ended alerts are closed with Block after the proof")
        await h.stop(listener, run)
    }

    @Test("L02 with 20 hanging judge calls: the policy alert presses meanwhile, then all get a turn")
    func twentyHangingJudges() async {
        let h = Harness()
        let fixed = h.snapshot(number: 1, pid: 5101)
        h.addWindow(fixed)
        h.verifyOK(pid: 5101)
        for number in 2...21 {
            let pid = Int32(5100 + number)
            h.addWindow(h.snapshot(number: UInt64(number), pid: pid, host: "www\(number).site.example"))
            h.verifyOK(pid: pid, program: ListenerTests.developerProgram)
        }
        h.judge.faults.set(.hang, on: .judge)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.judge.faults.waitUntilHung(.judge, count: 20)
        for _ in 0..<10 where h.presses.count < 1 {
            await h.step(seconds: 1)
        }
        await h.spin { h.presses.count == 1 }
        #expect(
            h.presses == [.press(.allow, fixed.id.window)],
            "the policy alert is pressed while every judge call hangs, without waiting for them")
        h.judge.faults.release(.judge)
        for _ in 0..<60 where h.presses.count < 21 {
            await h.step(seconds: 1)
        }
        await h.spin { h.presses.count == 21 }
        #expect(h.presses.count == 21, "every judged alert gets its answer and is pressed")
        await h.stop(listener, run)
    }
}
