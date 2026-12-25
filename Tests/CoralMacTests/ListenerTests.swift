import CoralCore
import CoralTestSupport
import Dispatch
import Foundation
import Testing

@testable import CoralMac

/// Listener-level cases (docs/test-cases-live.md D, plus stale results, status and
/// SIGTERM). Real accessibility and presses stay unrun: every driver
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
        /// The dispatch queue of every list, read and press call.
        let queues = Locked<Set<String>>([])
        /// Runs before each window read, so a test can change the world between a reading and what follows.
        var beforeRead: (() -> Void)?

        private func noteQueue() {
            let label = String(cString: __dispatch_queue_get_label(nil))
            queues.update { _ = $0.insert(label) }
        }

        init(fake: FakeWindowDriver) { self.fake = fake }

        private struct Performed {
            var count = 0
            var waiting: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        }
        private let performed = Locked(Performed())

        /// Returns once that many presses were performed. Waiting on the presses themselves keeps
        /// the fake clock still while real work is in progress.
        func waitForPresses(_ count: Int) async {
            await withCheckedContinuation { continuation in
                let ready = performed.update {
                    if $0.count >= count { return true }
                    $0.waiting.append((count, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        }

        private func performedOne() {
            let ready = performed.update { state in
                state.count += 1
                let ready = state.waiting.filter { $0.count <= state.count }
                state.waiting.removeAll { $0.count <= state.count }
                return ready.map(\.continuation)
            }
            for continuation in ready { continuation.resume() }
        }

        func isPermitted() -> Bool { fake.isPermitted() }
        func requestPermission() { fake.requestPermission() }
        func list() -> Result<WindowList, WindowsUnavailable> {
            noteQueue()
            return fake.list()
        }
        func read(_ window: WindowToken) -> WindowRead {
            noteQueue()
            beforeRead?()
            return fake.read(window)
        }
        func isUnchanged(lulu: ProcessIdentity) -> Bool { fake.isUnchanged(lulu: lulu) }
        func ownerActivity(_ window: WindowToken) -> OwnerActivity? { fake.ownerActivity(window) }
        func openDetails(_ window: WindowToken) -> ControlResult { fake.openDetails(window) }

        func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult {
            let result = fake.selectRemoteEndpoint(window)
            if result == .done { update(window) { $0.scope = .remoteEndpoint } }
            return result
        }

        var durationWasSet: Bool { !durations.value.isEmpty }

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

        func press(
            _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
        ) -> PressAttempt {
            noteQueue()
            var snapshot: AlertSnapshot?
            fake.state.update { state in
                for reading in state.windows {
                    if case .full(let found) = reading, found.id.window == window {
                        snapshot = found
                    }
                }
            }
            let attempt = fake.press(action, in: window, unless: refusal)
            if let snapshot {
                afterPress?(snapshot, action, durations.value[snapshot.id.window.number] ?? .always)
            }
            if case .performed = attempt { performedOne() }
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

    /// Test-only: every member is a thread-safe fake or an immutable value.
    private final class Harness: @unchecked Sendable {
        let clock = FakeClock()
        let folder = try! TemporaryFolder()
        let paths: CoralPaths
        let windowsFake: FakeWindowDriver
        let windows: LiveWindows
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
        /// Two harnesses that share it stand for two installations of one user.
        var pressLock: URL
        private let listener = Locked<Listener?>(nil)

        /// Waits until the listener has made every window read it asked for.
        func settle() async {
            while let listener = listener.value, await listener.readsOut > 0 {}
        }

        init(switchOn: Bool = true) {
            paths = CoralPaths(home: folder.url)
            pressLock = folder.url.appending(path: "press.lock")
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
            let made = Listener(
                home: "/Users/ada", statusURL: paths.status, windows: windows,
                verifier: verifier, rules: rules, judge: judge,
                judgeShutdown: { shutdowns.update { $0 += 1 } },
                judgeSettingsKey: ("/opt/tools/bin/omp", "@judge", 20),
                makeJudge: { _ in (judge, { shutdowns.update { $0 += 1 } }) },
                resolver: resolver, ledger: ledger, journal: journal,
                notifier: notifier,
                session: session, clock: clock, wall: clock.wall,
                decisionLog: DecisionLog(url: paths.decisionLog),
                diagnostics: RotatingFile(url: paths.log),
                policyData: { policyBox.value },
                policyStore: PolicyStore(home: "/Users/ada"),
                actingAllowed: actingAllowed, pressLock: pressLock)
            listener.update { $0 = made }
            return made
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
                await settle()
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
                await settle()
                await spin(until: condition, budget: 1_000)
            }
        }

        func stop(_ listener: Listener, _ runTask: Task<Void, Never>) async {
            await listener.terminate()
            await runTask.value
        }
    }

    // MARK: - Executor

    @Test("blocking window calls run on the listener's own queue, not on Swift's shared threads")
    func driverCallsRunOnTheListenersQueue() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 1001))
        h.verifyOK(pid: 1001)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        #expect(h.windows.queues.value == ["com.shi-on.coral.listener"])
        await h.stop(listener, run)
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
            // No verification outcome: a dead program cannot be verified.
            h.verifier.state.update { _ = $0.exited.insert(pid) }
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

    @Test(
        "L02 20 hanging judge calls do not delay a policy alert, and every call gets its turn",
        .timeLimit(.minutes(1)))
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
        await h.windows.waitForPresses(1)
        #expect(
            h.presses == [.press(.allow, fixed.id.window)],
            "the policy alert presses while the judge hangs")
        #expect(h.judge.faults.count(of: .judge) == 20, "all 20 judge calls are hanging")
        h.judge.faults.release(.judge)
        await h.windows.waitForPresses(21)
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

    @Test("two installations that are both on never press at the same time")
    func oneUserPressesOneAtATime() async {
        let a = Harness()
        let b = Harness()
        b.pressLock = a.pressLock
        a.addRuleOnPress.update { $0 = false }
        let first = a.snapshot(number: 1, pid: 1301)
        a.addWindow(first)
        a.verifyOK(pid: 1301)
        let other = b.snapshot(number: 1, pid: 1302)
        b.addWindow(other)
        b.verifyOK(pid: 1302)
        let listenerA = a.makeListener()
        let runA = a.start(listenerA)
        await a.park()
        await a.stepUntil({ a.presses.count == 1 }, seconds: 30)
        let listenerB = b.makeListener()
        let runB = b.start(listenerB)
        await b.park()
        await b.step(seconds: 3)
        #expect(b.windowsFake.state.value.changes.isEmpty, "nothing is changed while A's press is out")
        a.rules.state.update { $0.append(a.savedRule(for: first, action: .allow)) }
        await a.step(seconds: 2)
        await b.stepUntil({ b.presses.count == 1 }, seconds: 30)
        #expect(b.presses.count == 1)
        await a.stop(listenerA, runA)
        await b.stop(listenerB, runB)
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

    // MARK: - A failed write must not outlive the stop it caused

    /// The first press is confirmed and its record cannot be stored; returns once Coral is stopped.
    private static func failedRecord(_ h: Harness, stopWriteFails: Bool) async {
        let afterPress = h.windows.afterPress
        h.windows.afterPress = { snapshot, action, duration in
            afterPress?(snapshot, action, duration)
            guard h.presses.count == 1 else { return }
            h.ledger.faults.set(.fail("disk full"), on: .write, times: 1)
            if stopWriteFails { h.journal.faults.set(.fail("disk full"), on: .writeStop, times: 1) }
        }
        let first = h.snapshot(number: 1, pid: 1501)
        h.addWindow(first)
        h.verifyOK(pid: 1501)
    }

    @Test(
        "after listen on, a press whose record or stop write failed no longer blocks the next one",
        arguments: [false, true])
    func stopClearedAfterFailedWrite(stopWriteFails: Bool) async {
        let h = Harness()
        await Self.failedRecord(h, stopWriteFails: stopWriteFails)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.journal.state.value.stop != nil }, seconds: 60)
        #expect(h.journal.state.value.stop != nil)
        h.journal.state.update { $0.stop = nil }
        let second = h.snapshot(number: 2, pid: 1502)
        h.addWindow(second)
        h.verifyOK(pid: 1502)
        await h.stepUntil({ h.presses.count == 2 }, seconds: 60)
        #expect(h.presses.count == 2)
        #expect(h.journal.state.value.stop == nil)
        await h.stop(listener, run)
    }

    @Test(
        "one listen on clears a stop that could not be stored; without one it is stored when it can be",
        arguments: [true, false])
    func unstoredStopAndListenOn(listenOn: Bool) async throws {
        let h = Harness()
        // A listen on from before the stop does not clear it.
        try h.ledger.setOn(true)
        await Self.failedRecord(h, stopWriteFails: false)
        h.journal.faults.set(.fail("disk full"), on: .writeStop)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.journal.faults.count(of: .writeStop) > 0 }, seconds: 60)
        await h.step(seconds: 2)
        // The disk has room again, and in one case the owner says listen on before the next poll.
        h.journal.faults.set(nil, on: .writeStop)
        if listenOn { try h.ledger.setOn(true) }
        let second = h.snapshot(number: 2, pid: 1502)
        h.addWindow(second)
        h.verifyOK(pid: 1502)
        await h.stepUntil({ h.presses.count == 2 }, seconds: 30)
        #expect(h.presses.count == (listenOn ? 2 : 1))
        #expect((h.journal.state.value.stop == nil) == listenOn)
        await h.stop(listener, run)
    }

    @Test("a stop that clears over a press that cannot be proven stops Coral again")
    func stopClearedOverUnprovenPress() async {
        let h = Harness()
        await Self.failedRecord(h, stopWriteFails: false)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.journal.state.value.stop != nil }, seconds: 60)
        h.rules.state.update { $0 = [] }
        h.journal.state.update { $0.stop = nil }
        let second = h.snapshot(number: 2, pid: 1502)
        h.addWindow(second)
        h.verifyOK(pid: 1502)
        await h.stepUntil({ h.journal.state.value.stop != nil }, seconds: 60)
        #expect(h.journal.state.value.stop?.reason.contains("not confirmed after a restart") == true)
        await h.step(seconds: 5)
        #expect(h.presses.count == 1)
        h.journal.state.update { $0.stop = nil }
        await h.stepUntil({ h.presses.count == 2 }, seconds: 60)
        #expect(h.presses.count == 2)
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

    // MARK: - Opening details

    @Test(
        "closed details stay closed if the switch, stop, journal or session changed since the last tick",
        arguments: ["none", "switch", "stop", "journal", "session"])
    func detailsNeedAFreshCheck(change: String) async {
        let h = Harness()
        let token = WindowToken(lulu: ListenerTests.lulu1, number: 1)
        h.windowsFake.state.update {
            $0.windows = [.collapsed(token, name: "tool", endpoint: "example.com")]
        }
        h.windows.beforeRead = { [weak h] in
            guard let h else { return }
            switch change {
            case "switch": h.ledger.state.update { $0.on = false }
            case "stop":
                h.journal.state.update { $0.stop = StopRecord(reason: "invented", at: h.clock.date, pid: 1) }
            case "journal": h.journal.faults.set(.fail("damaged"), on: .load)
            case "session": h.session.state.update { $0 = .locked }
            default: break
            }
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        let opened = h.windowsFake.state.value.changes.contains(.openDetails(token))
        #expect(opened == (change == "none"))
        await h.stop(listener, run)
    }

    // MARK: - Watchdog progress (S5)

    @Test("S5: ticks and progress go on while a press waits for its confirmation")
    func progressGoesOnWhileAPressWaits() async {
        let h = Harness()
        h.addRuleOnPress.update { $0 = false }
        let snap = h.snapshot(number: 1, pid: 1702)
        h.addWindow(snap)
        h.verifyOK(pid: 1702)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        // Both the loop and the confirmation are parked.
        await h.clock.waitForSleepers(2)
        let before = listener.progress
        await h.step(seconds: 3)
        #expect(listener.progress > before)
        h.rules.state.update { $0.append(h.savedRule(for: snap, action: .allow)) }
        await h.step(seconds: 1)
        await h.stop(listener, run)
    }

    @Test("a press that never ends stops the progress count, although ticks go on", .timeLimit(.minutes(1)))
    func hungPressStarvesProgress() async {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 1703)
        h.addWindow(snap)
        h.verifyOK(pid: 1703)
        // The second program check, the one inside the press, never answers.
        h.windows.beforeRead = { [weak h] in
            guard let h, h.windows.durationWasSet else { return }
            h.verifier.faults.set(.hang, on: .verify, times: 1)
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.verifier.faults.count(of: .verify) == 2 }, seconds: 30)
        let started = listener.progress
        await h.step(seconds: 30)
        #expect(listener.progress > started, "a press that may still end")
        await h.step(seconds: 40)
        let stalled = listener.progress
        await h.step(seconds: 90)
        #expect(listener.progress == stalled)
        h.windows.beforeRead = nil
        h.verifier.faults.release(.verify)
        await h.windows.waitForPresses(1)
        await h.stop(listener, run)
    }

    @Test("a call that blocks the listener stops the progress count", .timeLimit(.minutes(1)))
    func blockedListenerStarvesProgress() async {
        let h = Harness()
        h.windowsFake.faults.set(.hang, on: .list)
        let listener = h.makeListener()
        let run = h.start(listener)
        // The first tick comes at once and lists the windows.
        await h.windowsFake.faults.waitUntilHung(.list)
        let blocked = listener.progress
        for _ in 0..<20 { h.clock.advance(by: .seconds(5)) }
        #expect(listener.progress == blocked)
        h.windowsFake.faults.release(.list)
        await h.clock.waitForSleepers(1)
        await h.stop(listener, run)
    }

    // MARK: - The listener goes on during a press

    @Test(
        "alerts that arrive during an unconfirmed press are found, judged and watched at once",
        .timeLimit(.minutes(1)))
    func listenerGoesOnDuringAPress() async {
        let h = Harness()
        h.addRuleOnPress.update { $0 = false }
        let first = h.snapshot(number: 1, pid: 1801)
        h.addWindow(first)
        h.verifyOK(pid: 1801)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        var others: [AlertSnapshot] = []
        for number in 2...20 {
            let pid = Int32(1800 + number)
            let other = h.snapshot(number: UInt64(number), pid: pid, host: "www\(number).site.example")
            h.addWindow(other)
            h.verifyOK(pid: pid, program: ListenerTests.developerProgram)
            others.append(other)
        }
        h.addRuleOnPress.update { $0 = true }
        await h.step(seconds: 1)
        await h.settle()
        await h.spin { h.judge.faults.count(of: .judge) == 19 }
        #expect(h.judge.faults.count(of: .judge) == 19, "found, verified and judged during the press")
        // A window that goes meanwhile is proven gone while the first press still waits.
        h.windowsFake.state.update { $0.windows.removeAll { $0.window == others[18].id.window } }
        await h.step(seconds: 6)
        #expect(h.logLines().contains { $0.host == "www20.site.example" })
        #expect(h.presses.count == 1, "one press at a time")
        h.rules.state.update { $0.append(h.savedRule(for: first, action: .allow)) }
        await h.clock.waitForSleepers(2)
        h.clock.advance(by: .milliseconds(250))
        // No further tick is needed for the decided ones.
        await h.windows.waitForPresses(19)
        #expect(h.presses.count == 19)
        await h.stop(listener, run)
    }

    @Test("a policy change during a press asks nothing about that alert again and records it once")
    func changeDuringAPressRecordsOnce() async {
        let h = Harness()
        h.addRuleOnPress.update { $0 = false }
        let snap = h.snapshot(number: 1, pid: 1901)
        h.addWindow(snap)
        h.verifyOK(pid: 1901)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        let checks = h.verifier.faults.count(of: .verify)
        h.policyBox.update { $0 = Data(Harness.policyText(blockSite: true).utf8) }
        await h.step(seconds: 2)
        #expect(h.verifier.faults.count(of: .verify) == checks)
        h.rules.state.update { $0.append(h.savedRule(for: snap, action: .allow)) }
        await h.step(seconds: 2)
        let lines = h.logLines().filter { $0.host == "example.com" }
        #expect(lines.count == 1)
        #expect(lines.first?.program == ListenerTests.toolPath)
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

    @Test("a damaged journal the owner removed is noticed, and acting resumes without a restart")
    func removedDamagedJournalResumes() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 2001))
        h.verifyOK(pid: 2001)
        h.journal.faults.set(.fail("damaged"), on: .load)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.presses.isEmpty)
        // The owner removed the file: it loads as an empty journal.
        h.journal.faults.set(nil, on: .load)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        #expect(h.presses.count == 1)
        await h.stop(listener, run)
    }

    @Test("damage during a run stops pressing with a reason, and nothing held in memory is lost")
    func damageDuringARun() async {
        let h = Harness()
        let watch = Watch(
            operation: "op-watch", path: "/opt/invented/closed", ruleIDsBefore: [],
            until: h.clock.date.addingTimeInterval(3600))
        let mark = PressedMark(lulu: ListenerTests.lulu1, fingerprint: "invented")
        h.journal.state.update { $0.journal = JournalState(watches: [watch], pressed: [mark]) }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        h.journal.faults.set(.fail("damaged"), on: .load)
        await h.step(seconds: 2)
        h.addWindow(h.snapshot(number: 1, pid: 2001))
        h.verifyOK(pid: 2001)
        await h.step(seconds: 5)
        #expect(h.presses.isEmpty)
        #expect(h.status()?.openAlerts.first?.reason == "the press journal is damaged")
        // The owner removed the file.
        h.journal.state.update { $0.journal = JournalState() }
        h.journal.faults.set(nil, on: .load)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        await h.step(seconds: 2)
        #expect(h.presses.count == 1)
        #expect(h.journal.state.value.journal.watches == [watch])
        #expect(h.journal.state.value.journal.pressed.contains(mark))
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

    /// One Block press for the invented site, by the policy or by the owner's own decision.
    private func pressBlock(_ h: Harness, owner: Bool) async throws {
        let snap = h.snapshot(number: 1, pid: 2401, host: "www.site.example")
        h.addWindow(snap)
        h.verifyOK(pid: 2401)
        if owner {
            _ = try h.ledger.record(
                h.savedRule("typed", for: snap, action: .block),
                Decision(verdict: .block, source: .owner, reason: "coral block"), at: h.clock.date)
        } else {
            h.policyBox.update { $0 = Data(Harness.policyText(blockSite: true).utf8) }
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        // The record is written once the press is confirmed, after what the press leaves in the ledger.
        await h.stepUntil({ h.logLines().contains { $0.verdict == .block } }, seconds: 30)
        #expect(h.presses.count == 1)
        await h.stop(listener, run)
    }

    @Test("a confirmed Block press leaves a rule known as Coral's own")
    func blockRuleIsCoralsOwn() async throws {
        let h = Harness()
        try await pressBlock(h, owner: false)
        let saved = try #require(h.rules.state.value.first)
        #expect(try h.ledger.coralRuleIDs() == [saved.uuid])
    }

    @Test("the rule of an owner decision stays the owner's although Coral pressed it")
    func ownerPressedRuleStaysTheOwners() async throws {
        let h = Harness()
        try await pressBlock(h, owner: true)
        #expect(!h.rules.state.value.isEmpty)
        #expect(try h.ledger.coralRuleIDs().isEmpty)
    }

    @Test(
        "recovery keeps a Block press's rule as Coral's own only if the intent says no owner decided it",
        arguments: [(false, Set(["recovered"])), (true, []), (nil, [])] as [(Bool?, Set<String>)])
    func recoveredBlockRuleIsCoralsOwn(byOwner: Bool?, claimed: Set<String>) async throws {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 2501)
        h.verifyOK(pid: 2501)
        h.rules.state.update { $0 = [h.savedRule("recovered", for: snap, action: .block)] }
        h.journal.state.update {
            $0.journal = JournalState(
                intent: PressIntent(
                    operation: "op-old", lulu: ListenerTests.lulu1,
                    fingerprint: snap.id.fingerprint, program: ListenerTests.program,
                    path: ListenerTests.toolPath, endpoint: snap.endpoint, action: .block,
                    duration: .always, time: h.clock.date, ruleIDsBefore: [], byOwner: byOwner))
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(try h.ledger.coralRuleIDs() == claimed)
        #expect(Set(h.logLines().compactMap(\.ruleUUID)) == claimed)
        await h.stop(listener, run)
    }

    @Test(
        "the judge is started ahead for an alert the policy does not decide, and only for such a one",
        arguments: [("example.com", 0), ("192.0.2.10", 1)])
    func gatewayStartedAhead(host: String, prepared: Int) async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 2601, host: host))
        h.verifyOK(pid: 2601)
        // The lookup of the bare address never answers, so nothing is asked of the judge.
        h.resolver.faults.set(.hang, on: .lookUp)
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil(
            { h.resolver.faults.count(of: .lookUp) > 0 || h.presses.count == 1 }, seconds: 30)
        await h.spin(until: { h.judge.state.value.prepared == 1 }, budget: 1_000)
        #expect(h.judge.state.value.prepared == prepared)
        #expect(h.judge.state.value.asked.isEmpty)
        await h.stop(listener, run)
    }

    // MARK: - L01/L02 at the sizes of docs/test-cases-live.md D

    @Test(
        "L01 with 35 alerts, 8 on screen: 10 live pressed first after unlock, 25 ended closed after the proof"
    )
    func unlockBurst35() async {
        let h = Harness()
        h.session.state.update { $0 = .locked }
        var live: [AlertSnapshot] = []
        var ended: [AlertSnapshot] = []
        for number in 1...35 {
            let pid = Int32(4000 + number)
            let snap = h.snapshot(number: UInt64(number), pid: pid)
            // Ended programs take five of the first eight places.
            if number <= 5 || number > 15 {
                // No verification outcome: a dead program cannot be verified.
                h.verifier.state.update { _ = $0.exited.insert(pid) }
                ended.append(snap)
            } else {
                h.verifyOK(pid: pid)
                live.append(snap)
            }
        }
        let all = (live + ended).sorted { $0.id.window.number < $1.id.window.number }
        for snap in all.prefix(8) { h.addWindow(snap) }
        let waiting = Locked(Array(all.dropFirst(8)))
        let listed = Locked(0)
        let answer = h.windows.afterPress
        h.windows.afterPress = { [weak h] snapshot, action, duration in
            answer?(snapshot, action, duration)
            guard let h else { return }
            // The pressed window has closed; LuLu shows the next one.
            if let next = waiting.update({ $0.isEmpty ? nil : $0.removeFirst() }) { h.addWindow(next) }
            let count = h.status()?.openAlerts.count ?? 0
            listed.update { $0 = max($0, count) }
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        #expect(h.windowsFake.faults.count(of: .list) == 0, "locked: nothing is read")
        h.session.state.update { $0 = .usable }
        await h.stepUntil({ h.presses.count == 35 }, seconds: 900)
        let actions = h.presses.compactMap { change -> (RuleAction, WindowToken)? in
            if case .press(let action, let token) = change { return (action, token) }
            return nil
        }
        #expect(
            actions.prefix(10).map(\.0) == Array(repeating: .allow, count: 10)
                && Set(actions.prefix(10).map(\.1)) == Set(live.map(\.id.window)),
            "the 10 live alerts are pressed first, got \(actions.map(\.1.number))")
        #expect(
            actions.dropFirst(10).allSatisfy { $0.0 == .block }
                && Set(actions.dropFirst(10).map(\.1)) == Set(ended.map(\.id.window)),
            "the 25 ended alerts are closed with Block after the proof")
        #expect(listed.value <= 16, "answered windows leave the book, got \(listed.value)")
        await h.step(seconds: 8)
        #expect(h.status()?.openAlerts.isEmpty == true)
        await h.stop(listener, run)
    }

    // MARK: - F10, L08, P14

    @Test(
        "F10: a wall clock set an hour either way before the alert still gives one press",
        arguments: [3600, -3600])
    func wallClockJump(seconds: Int) async {
        let h = Harness()
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.step(seconds: 2)
        h.clock.moveWall(by: .seconds(seconds))
        h.addWindow(h.snapshot(number: 1, pid: 5101))
        h.verifyOK(pid: 5101)
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        await h.step(seconds: 30)
        #expect(h.presses.count == 1)
        #expect(h.journal.state.value.stop == nil)
        await h.stop(listener, run)
    }

    @Test("L08: an alert open while the listener is replaced is pressed exactly once by the new one")
    func openAlertAcrossUpdate() async {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 5201)
        h.addWindow(snap)
        h.verifyOK(pid: 5201)
        h.windowsFake.state.update { $0.activity = .pointerMoved }
        let old = h.makeListener()
        let oldRun = h.start(old)
        await h.park()
        await h.stepUntil({ h.status()?.openAlerts.count == 1 }, seconds: 30)
        await h.step(seconds: 2)
        #expect(h.presses.isEmpty)
        await h.stop(old, oldRun)

        let new = h.makeListener()
        let newRun = h.start(new)
        await h.park()
        h.windowsFake.state.update { $0.activity = nil }
        await h.stepUntil({ h.presses.count == 1 }, seconds: 30)
        await h.step(seconds: 30)
        #expect(h.presses == [.press(.allow, snap.id.window)])
        #expect(h.journal.state.value.stop == nil)
        await h.stop(new, newRun)
    }

    @Test("L08: an alert still on screen after its press is not pressed again by the new listener")
    func pressedAlertAcrossUpdate() async {
        let h = Harness()
        let snap = h.snapshot(number: 1, pid: 5301)
        h.addWindow(snap)
        h.verifyOK(pid: 5301)
        // LuLu saved the rule but the window has not closed yet.
        h.windowsFake.state.update { $0.closesOnPress = false }
        let old = h.makeListener()
        let oldRun = h.start(old)
        await h.park()
        await h.stepUntil({ h.logLines().contains { $0.verdict == .allow } }, seconds: 30)
        await h.stop(old, oldRun)

        let new = h.makeListener()
        let newRun = h.start(new)
        await h.park()
        await h.step(seconds: 30)
        #expect(h.presses.count == 1)
        #expect(h.status()?.openAlerts.count == 1, "the alert is not lost: it is listed for the owner")
        await h.stop(new, newRun)
    }

    @Test("P14: another rule than the one meant stops Coral and notifies exactly once")
    func conflictStopsAndNotifiesOnce() async {
        let h = Harness()
        h.addWindow(h.snapshot(number: 1, pid: 5401))
        h.addWindow(h.snapshot(number: 2, pid: 5402))
        h.verifyOK(pid: 5401)
        h.verifyOK(pid: 5402)
        h.windows.afterPress = { [weak h] snapshot, action, duration in
            guard let h else { return }
            var rule = h.savedRule(for: snapshot, action: action, duration: duration)
            rule.host = "*"
            h.rules.state.update { $0.append(rule) }
        }
        let listener = h.makeListener()
        let run = h.start(listener)
        await h.park()
        await h.stepUntil({ h.journal.state.value.stop != nil }, seconds: 60)
        await h.step(seconds: 30)
        #expect(h.presses.count == 1)
        let stopped = h.notifier.state.value.posted.filter { if case .stopped = $0 { true } else { false } }
        #expect(stopped.count == 1)
        await h.stop(listener, run)
    }
}
