import CoralCore
import Darwin
import Foundation
import Synchronization

/// An exclusive flock on a file. The one listener holds `listen.lock` for life: a second listener
/// waits for it, and if the file cannot be opened there is no lock and the caller exits. The press
/// lock is held only while one press changes windows.
public final class ListenLock: @unchecked Sendable {
    /// One per user and not per data folder, in the user's temporary folder: two installations that
    /// are both switched on must never press at the same time.
    public static var userPressLock: URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        var folder = FileManager.default.temporaryDirectory
        if length > 1 {
            let bytes = buffer[..<(length - 1)].map { UInt8(bitPattern: $0) }
            folder = URL(filePath: String(decoding: bytes, as: UTF8.self), directoryHint: .isDirectory)
        }
        return folder.appending(path: "com.shi-on.coral.press.lock")
    }

    private let fdBox = Mutex<Int32>(-1)
    public let url: URL

    private init(url: URL, fd: Int32) {
        self.url = url
        self.fdBox.withLock { $0 = fd }
    }

    /// Opens the lock file and blocks until the flock is held.
    public static func acquire(_ url: URL) -> ListenLock? { open(url, blocking: true) }

    /// Opens the lock file without waiting; nil when it cannot be opened or is already held.
    public static func tryAcquire(_ url: URL) -> ListenLock? { open(url, blocking: false) }

    private static func open(_ url: URL, blocking: Bool) -> ListenLock? {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        var operation = Int32(LOCK_EX)
        if !blocking { operation |= LOCK_NB }
        while flock(fd, operation) != 0 {
            if blocking, errno == EINTR { continue }
            Darwin.close(fd)
            return nil
        }
        return ListenLock(url: url, fd: fd)
    }

    public func release() {
        let fd = fdBox.withLock { state -> Int32 in
            let held = state
            state = -1
            return held
        }
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        Darwin.close(fd)
    }

    deinit { release() }
}

/// Whether Coral may act at all: its own signature is a Developer ID signature for its
/// identifier with a team. An ad hoc or unsigned build is refused (C14.30).
public enum OwnSignature {
    /// The app bundle when running from one, else the executable.
    public static var targetURL: URL {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" { return bundle }
        return Bundle.main.executableURL ?? bundle
    }

    public static func actingAllowed(
        signing: any SigningChecking = SecuritySigningChecker()
    ) -> Bool {
        guard
            case .signed(let info) = signing.staticInfo(
                at: targetURL, strict: true, requirement: nil, enumerateSlices: false),
            info.identifier == CoralBundle.identifier, !info.isAdHoc,
            !(info.teamIdentifier ?? "").isEmpty
        else { return false }
        return true
    }
}

/// One actor on its own serial queue owns the book, the window driver, every press and the journal, so
/// that calls which block (accessibility, SQLite, files) never sit on Swift's shared threads. It ticks
/// every 500 ms while awake, right after unlocking and after each confirmation, polls the
/// switch, stop file, policy and owner revision, and carries out the book's effects in
/// order. Program checks, name lookups and judge calls run off this actor; every result
/// returns with its ticket and stale results are dropped by the book (or here, once ended).
public actor Listener {
    public static let queueLabel = "com.shi-on.coral.listener"
    private let queue = DispatchSerialQueue(label: Listener.queueLabel)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    public static let tickInterval: Duration = .milliseconds(500)
    public static let statusHeartbeat: Duration = .seconds(30)
    /// No healthy press is out this long: the program check and the confirmation take 10 s each at most.
    public static let pressLimit: Duration = .seconds(60)
    public static let signatureRefusedReason =
        "Coral's own signature is ad hoc or unsigned; acting is refused"

    private let home: String
    private let statusURL: URL
    private let verifier: any ProgramVerifier
    private let rulesSource: any RulesSource
    private let resolver: any NameResolver
    private let notifier: any Notifier
    private let session: any SessionState
    private let clock: any MonotonicClock
    private let wall: any WallClock
    private let decisionLog: DecisionLog
    private let diagnostics: RotatingFile
    private let policyData: @Sendable () throws -> Data?
    private let environment: [String: String]
    private let makeJudge: @Sendable (JudgeSettings) -> (any Judge, @Sendable () async -> Void)
    private let actingAllowed: Bool

    /// Holds the window driver, ledger and journal too.
    private let press: Press
    private var policyStore: PolicyStore
    private var judge: any Judge
    private var judgeShutdown: @Sendable () async -> Void
    private var judgeSettingsKey: (String, String, Int)

    private var book = AlertBook()
    private var loopTask: Task<Void, Never>?
    /// Set while a press is out. The listener goes on while the press waits (for the program check or
    /// for LuLu's rules), but the journal is not worked off again before the press has its result.
    private var pressTask: Task<Void, Never>?
    private var pressStarted: Instant?
    /// Window reads asked for and not yet made. Tests wait for none before they move their clock.
    private(set) var readsOut = 0
    private var ended = false
    private var terminating = false

    private var lastSession: SessionStatus?
    private var lockedSinceWall: Date?
    private var lastSwitch: Bool?
    private var lastStop: String?
    /// The journal could not be read. Looked at again until the owner has removed it.
    private var journalDamaged = false
    /// It never could be read in this run, so the book has nothing from it.
    private var journalNeverRead = false
    /// A stop whose file could not be written: tried again until it is, so `listen on` can clear it.
    private var unstoredStop: (reason: String, switchedOn: Int)?
    private var lastPolicyStatus: PolicyStatus?
    private var lastRevision: Int64?
    private var signatureRefused = false

    private var everListed = false
    private var knownRuleIDs: Set<String>?

    /// Per-alert starts and measured stages, for the decision log timings.
    private var timingStarts: [AlertID: Instant] = [:]
    private var stageStarts: [AlertID: [String: Instant]] = [:]
    private var stageMilliseconds: [AlertID: LogRecord.Timings] = [:]

    private var statusState: ListenStatus
    private var lastWrittenStatus: ListenStatus?
    private var lastStatusWriteAt: Instant?
    private var watcher: SessionWatcher?

    private nonisolated let progressBox = Mutex<UInt64>(0)

    /// Tick count for the watchdog (4.3). Readable from any thread.
    public nonisolated var progress: UInt64 { progressBox.withLock { $0 } }

    private let checkCounts: @Sendable () -> (busy: Int, abandoned: Int)

    /// Check-thread counts for the watchdog (4.3), read without waiting for this actor:
    /// the counts live on the check threads. Zero for a verifier that exposes none.
    public nonisolated var checkThreadCounts: (busy: Int, abandoned: Int) { checkCounts() }

    public init(
        home: String,
        statusURL: URL,
        windows: sending any WindowDriver,
        verifier: any ProgramVerifier,
        rules: any RulesSource,
        judge: any Judge,
        judgeShutdown: @escaping @Sendable () async -> Void,
        judgeSettingsKey: (String, String, Int),
        makeJudge: @escaping @Sendable (JudgeSettings) -> (any Judge, @Sendable () async -> Void),
        resolver: any NameResolver,
        ledger: sending any LedgerStore,
        journal: sending any Journal,
        notifier: any Notifier,
        session: any SessionState,
        clock: any MonotonicClock,
        wall: any WallClock,
        decisionLog: DecisionLog,
        diagnostics: RotatingFile,
        policyData: @escaping @Sendable () throws -> Data?,
        policyStore: PolicyStore,
        actingAllowed: Bool,
        pressLock: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        self.press = Press(
            windows: windows, verifier: verifier, rules: rules, ledger: ledger,
            journal: journal, session: session, clock: clock, wall: wall,
            policyData: policyData, policyHome: home, lockFile: pressLock, pid: pid)
        self.home = home
        self.statusURL = statusURL
        self.verifier = verifier
        self.rulesSource = rules
        self.resolver = resolver
        self.notifier = notifier
        self.session = session
        self.clock = clock
        self.wall = wall
        self.decisionLog = decisionLog
        self.diagnostics = diagnostics
        self.policyData = policyData
        self.environment = environment
        self.makeJudge = makeJudge
        self.judge = judge
        self.judgeShutdown = judgeShutdown
        self.judgeSettingsKey = judgeSettingsKey
        self.policyStore = policyStore
        self.actingAllowed = actingAllowed
        self.checkCounts = {
            guard let system = verifier as? SystemProgramVerifier else { return (0, 0) }
            return (system.busyThreads, system.abandonedThreads)
        }
        self.statusState = ListenStatus(
            pid: pid, ts: Int(wall.now.timeIntervalSince1970))
    }

    /// The live listener for an installation: real windows, checks, gateway, files.
    public static func live(paths: CoralPaths, home: String) async throws -> Listener {
        let clock = SystemMonotonicClock()
        let wall = SystemWallClock()
        var store = PolicyStore(home: home)
        do {
            if let data = try PrivateFile.readPolicy(paths.policy) {
                store.load(data)
            } else {
                store.fail("the policy file is missing")
            }
        } catch {
            store.fail("the policy file is missing")
        }
        let notifier = await MainActor.run { SystemNotifier() }
        let settings = store.policy?.judge
        let gateway =
            settings.map { JudgeGateway(settings: $0, clock: clock) }
            ?? JudgeGateway(omp: "omp", clock: clock)
        return Listener(
            home: home, statusURL: paths.status, windows: LuLuWindows(clock: clock),
            verifier: SystemProgramVerifier(), rules: LuLuRulesFile(), judge: gateway,
            judgeShutdown: { await gateway.shutdown() },
            judgeSettingsKey: settings.map(Self.judgeKey(of:)) ?? ("omp", "@judge", 20),
            makeJudge: { newSettings in
                let next = JudgeGateway(settings: newSettings, clock: clock)
                return (next, { await next.shutdown() })
            },
            resolver: CachedResolver(SystemNameResolver(), clock: clock),
            ledger: try Ledger(paths.database), journal: JournalFile(paths: paths),
            notifier: notifier, session: SystemSessionState(), clock: clock, wall: wall,
            decisionLog: DecisionLog(url: paths.decisionLog),
            diagnostics: RotatingFile(url: paths.log),
            policyData: { try PrivateFile.readPolicy(paths.policy) }, policyStore: store,
            actingAllowed: OwnSignature.actingAllowed(), pressLock: ListenLock.userPressLock)
    }

    /// The session watcher reports usable/locked changes here at once.
    public func attachWatcher(_ watcher: SessionWatcher) { self.watcher = watcher }

    /// Lock changes reported by the watcher (and by polling) land here.
    public func sessionChanged(_ status: SessionStatus) {
        if status == .locked, lockedSinceWall == nil { lockedSinceWall = wall.now }
        if status == .usable { lockedSinceWall = nil }
        guard status != lastSession else { return }
        lastSession = status
        deliver(.session(status))
    }

    // MARK: - Run

    /// Runs until `terminate` (SIGTERM): recovery first, then the tick loop.
    public func run() async {
        guard loopTask == nil else { return }
        let task = Task { await self.loop() }
        loopTask = task
        await task.value
        loopTask = nil
    }

    /// SIGTERM: finish an outstanding press confirmation attempt, write nothing else,
    /// then end the judge gateway (its input closes, so its process ends).
    public func terminate() async {
        guard !terminating else { return }
        terminating = true
        ended = true
        loopTask?.cancel()
        await loopTask?.value
        if let running = pressTask {
            await running.value
            pressTask = nil
        }
        await judgeShutdown()
    }

    private func loop() async {
        await start()
        var next = clock.now
        while !ended {
            do {
                try await clock.sleep(until: next)
            } catch {
                break
            }
            await pollExternal()
            deliver(.tick)
            // Once a tick, not after every event: each change is a flushed write.
            writeStatus()
            // Progress counts delivered ticks: a call that blocks the listener's queue starves the
            // counter, and so does a press that never ends while ticks go on. Either way the watchdog's
            // 90 s exit fires.
            if pressStarted.map({ $0.duration(to: clock.now) < Self.pressLimit }) ?? true {
                progressBox.withLock { $0 += 1 }
            }
            let now = clock.now
            next = next.advanced(by: Self.tickInterval)
            if next <= now { next = now.advanced(by: Self.tickInterval) }
        }
    }

    private func start() async {
        watcher?.start()
        let recovery = press.recover()
        if !recovery.completed.isEmpty { logRecovered(recovery.completed) }
        if let damaged = recovery.damaged {
            journalDamaged = true
            journalNeverRead = true
            deliver(.journalDamaged(damaged))
        } else {
            if let stopReason = recovery.stopReason {
                lastStop = stopReason
                deliver(.stopChanged(reason: stopReason))
            }
            deliver(.journalLoaded(recovery.state))
            if let failure = recovery.failure {
                deliver(.storageFailed(failure))
            }
        }
        if !actingAllowed {
            signatureRefused = true
            try? press.recordStop(reason: Self.signatureRefusedReason)
            writeDiag("acting refused: \(Self.signatureRefusedReason)")
            lastStop = Self.signatureRefusedReason
            deliver(.stopChanged(reason: Self.signatureRefusedReason))
            spawnNotify(.stopped(Self.signatureRefusedReason))
        }
        if let rules = try? rulesSource.rules() {
            knownRuleIDs = Set(rules.map(\.uuid))
        }
        await pollExternal(initial: true)
        writeStatus(force: true)
    }

    /// Session, switch, stop file, policy and owner revision, delivered when they change.
    private func pollExternal(initial: Bool = false) async {
        sessionChanged(session.status())
        let on = (try? press.ledger.isOn()) ?? false
        if initial || on != lastSwitch {
            lastSwitch = on
            deliver(.switchChanged(on: on))
        }
        if let problem = press.journalProblem() {
            if !journalDamaged {
                journalDamaged = true
                deliver(.journalDamaged(problem))
            }
        } else if journalDamaged, pressTask == nil {
            reworkJournal(stopCleared: false)
        }
        if let unstored = unstoredStop { storeStop(unstored) }
        if signatureRefused {
            if lastStop != Self.signatureRefusedReason {
                lastStop = Self.signatureRefusedReason
                deliver(.stopChanged(reason: Self.signatureRefusedReason))
            }
        } else {
            var fileReason: String?
            var readable = true
            do {
                fileReason = try press.journal.stopRecord()?.reason
            } catch {
                readable = false
            }
            if readable, unstoredStop == nil {
                if fileReason == nil, lastStop != nil, !initial {
                    // A press that is out gets its result first.
                    if pressTask == nil { reworkJournal(stopCleared: true) }
                } else if initial || fileReason != lastStop {
                    lastStop = fileReason
                    deliver(.stopChanged(reason: fileReason))
                }
            } else if initial, lastStop == nil {
                lastStop = "the stop file is unreadable"
                deliver(.stopChanged(reason: lastStop))
            }
        }
        await reloadPolicy(initial: initial)
        if let revision = try? press.ledger.revision(), initial || revision != lastRevision {
            lastRevision = revision
            deliver(.ownerDecisionsChanged(revision: revision))
        }
    }

    private func timesSwitchedOn() -> Int { (try? press.ledger.timesSwitchedOn()) ?? 0 }

    /// A stop that is in force but not on file. `switchedOn` is from before the first try to store it.
    private func keepUnstored(_ reason: String, switchedOn: Int) {
        unstoredStop = (reason, switchedOn)
        lastStop = reason
    }

    /// Tries again to store a stop, unless the owner has said `listen on` since it arose: then it is
    /// cleared like a stored one, which the missing file shows.
    private func storeStop(_ unstored: (reason: String, switchedOn: Int)) {
        if timesSwitchedOn() <= unstored.switchedOn {
            do {
                try press.recordStop(reason: unstored.reason)
            } catch {
                return
            }
            // A `listen on` while it was written has removed nothing yet.
            if timesSwitchedOn() > unstored.switchedOn { try? press.journal.removeStop() }
        }
        unstoredStop = nil
        lastStop = unstored.reason
    }

    /// The owner cleared a stop, or removed a damaged journal. The journal is worked off again before
    /// anything can be pressed, so no intent outlives the failure that caused the stop, and an unproven
    /// press stops Coral again.
    private func reworkJournal(stopCleared: Bool) {
        let recovery = press.recover()
        if !recovery.completed.isEmpty { logRecovered(recovery.completed) }
        if let damaged = recovery.damaged {
            journalDamaged = true
            deliver(.journalDamaged(damaged))
            if stopCleared {
                lastStop = nil
                deliver(.stopChanged(reason: nil))
            }
        } else {
            // A book that never had a readable journal takes it as at start. A stop that recovery brings
            // goes first.
            let taken: Event =
                journalNeverRead ? .journalLoaded(recovery.state) : .journalRecovered(recovery.state)
            journalDamaged = false
            journalNeverRead = false
            let reason = recovery.stopReason ?? recovery.failure.map { "could not store: \($0)" }
            if let reason, recovery.stopReason == nil {
                let switchedOn = timesSwitchedOn()
                do {
                    try press.recordStop(reason: reason)
                } catch {
                    keepUnstored(reason, switchedOn: switchedOn)
                }
            }
            if reason == nil { deliver(taken) }
            // A stop that is still on file stays unless recovery brings its own.
            if stopCleared || reason != nil {
                lastStop = reason
                deliver(.stopChanged(reason: reason))
                if let reason { spawnNotify(.stopped(reason)) }
            }
            if reason != nil { deliver(taken) }
        }
    }

    private func reloadPolicy(initial: Bool = false) async {
        do {
            if let data = try policyData() {
                policyStore.load(data)
            } else {
                policyStore.fail("the policy file is missing")
            }
        } catch {
            policyStore.fail("\(error)")
        }
        if let acting = policyStore.actingPolicy, Self.judgeKey(of: acting.judge) != judgeSettingsKey {
            let previous = judgeShutdown
            let (next, shutdown) = makeJudge(acting.judge)
            judge = next
            judgeShutdown = shutdown
            judgeSettingsKey = Self.judgeKey(of: acting.judge)
            await previous()
        }
        let status = policyStore.status
        if initial || status != lastPolicyStatus {
            lastPolicyStatus = status
            deliver(.policyChanged(status))
        }
    }

    // MARK: - Events and effects

    /// Hands the event to the book and carries out what it asks for, in order, without a suspension.
    private func deliver(_ event: Event) {
        guard !ended else { return }
        var effects = book.handle(event, now: clock.now)
        var failure: String?
        var next = 0
        while next < effects.count {
            let effect = effects[next]
            next += 1
            if failure != nil, case .retireIntent = effect { continue }
            do {
                for answer in try execute(effect) {
                    effects += book.handle(answer, now: clock.now)
                }
            } catch {
                switch effect {
                case .record, .stop, .retireIntent, .forgetPressed, .addWatch, .endWatch:
                    if failure == nil { failure = "\(error)" }
                default:
                    writeDiag("effect failed: \(DisplayText.clean("\(error)"))")
                }
            }
        }
        if let failure {
            deliver(.storageFailed(failure))
        }
    }

    /// The events that answer the effect at once; the others arrive later.
    private func execute(_ effect: Effect) throws -> [Event] {
        switch effect {
        case .listWindows:
            let result = press.windows.list()
            switch result {
            case .success:
                everListed = true
            case .failure(.noPermission):
                everListed = false
            case .failure:
                break
            }
            return [.windowsListed(result)]
        case .readWindow(let token):
            spawnRead(token)
        case .openDetails(let ticket, let binding):
            // Opening changes a window, so it takes the same lock as a press.
            guard let lock = press.takeLock() else {
                return [.detailsOpened(ticket, .changed("another Coral is pressing"))]
            }
            defer { lock.release() }
            if let why = detailsHindrance() { return [.detailsOpened(ticket, .changed(why))] }
            let result = press.windows.openDetails(binding.window)
            if result == .done {
                let reading = press.windows.read(binding.window)
                return [.detailsOpened(ticket, result), .windowRead(binding.window, reading)]
            }
            return [.detailsOpened(ticket, result)]
        case .checkProcess(let ticket, let pid):
            return [.processChecked(ticket, exited: verifier.hasExited(pid: pid))]
        case .verify(let ticket, let request):
            spawnVerify(ticket, request)
        case .decide(let ticket, let input):
            beginStage(ticket.alert, "decide")
            let answer = decideAnswer(input)
            finishStage(ticket.alert, "decide", into: \.decide)
            // The policy does not decide it: start the judge while names are still looked up.
            switch answer {
            case .needsNames, .needsJudge:
                let judge = self.judge
                Task { await judge.prepare() }
            case .decided, .retry: break
            }
            return [.decided(ticket, answer)]
        case .lookUp(let ticket, let query):
            spawnLookup(ticket, query)
        case .judge(let ticket, let queries):
            spawnJudge(ticket, queries)
        case .press(let order):
            spawnPress(order)
        case .record(let record):
            try writeRecord(record)
        case .stop(let reason):
            let switchedOn = timesSwitchedOn()
            do {
                try press.recordStop(reason: reason)
                // Seen at once: a `listen on` before the next poll still counts as clearing it.
                lastStop = reason
                unstoredStop = nil
            } catch {
                keepUnstored(reason, switchedOn: switchedOn)
                throw error
            }
        case .retireIntent(let operation):
            try press.retireIntent(operation: operation)
        case .forgetPressed(let mark):
            try press.forgetPressed(mark)
        case .addWatch(let watch):
            try press.addWatch(watch)
        case .checkWatch(let watch):
            let result = press.checkWatch(watch)
            return [.watchChecked(operation: watch.operation, result)]
        case .endWatch(let operation):
            try press.endWatch(operation: operation)
        case .notify(let notice):
            spawnNotify(notice)
        case .reportLuLuRestart:
            reportLuLuRestart()
        case .note(let alert, let reason):
            writeDiag("note window \(alert.window.number): \(DisplayText.clean(reason))")
        }
        return []
    }

    /// Why closed details may not be opened now, looked up anew: what the book knows is up to a tick old.
    private func detailsHindrance() -> String? {
        do {
            guard try press.ledger.isOn() else { return "switched off" }
        } catch {
            return "the ledger is unreadable"
        }
        guard !signatureRefused, unstoredStop == nil else { return "Coral is stopped" }
        do {
            guard try press.journal.stopRecord() == nil else { return "Coral is stopped" }
        } catch {
            return "the stop file is unreadable"
        }
        guard press.journalProblem() == nil else { return "the press journal is unreadable" }
        guard session.status() == .usable else { return "the screen is locked" }
        return nil
    }

    // MARK: - Work that answers later

    /// Each window is read in a turn of its own on the queue, so that a press, an answer or a tick
    /// that waits comes in between.
    private func spawnRead(_ token: WindowToken) {
        readsOut += 1
        Task {
            self.readsOut -= 1
            guard !self.ended else { return }
            self.deliver(.windowRead(token, self.press.windows.read(token)))
        }
    }

    private func spawnVerify(_ ticket: Ticket, _ request: VerificationRequest) {
        beginStage(ticket.alert, "verify")
        let started = stageStarts[ticket.alert]?["verify"]
        let verifier = self.verifier
        Task {
            let outcome = await verifier.verify(request)
            self.finishVerify(ticket, outcome, started: started)
        }
    }

    private func finishVerify(_ ticket: Ticket, _ outcome: VerificationOutcome, started: Instant?) {
        if let started { setStage(ticket.alert, \.verify, milliseconds: milliseconds(since: started)) }
        deliver(.verified(ticket, outcome))
    }

    private func spawnLookup(_ ticket: Ticket, _ query: NameQuery) {
        let resolver = self.resolver
        let clock = self.clock
        Task {
            let result = await Names.resolve(query, with: resolver, clock: clock)
            self.deliver(.namesResolved(ticket, result))
        }
    }

    private func spawnJudge(_ ticket: Ticket, _ queries: [JudgeQuery]) {
        beginStage(ticket.alert, "judge")
        let started = stageStarts[ticket.alert]?["judge"]
        let judge = self.judge
        Task {
            let outcomes = await judge.judge(queries)
            self.finishJudge(ticket, outcomes, started: started)
        }
    }

    private func finishJudge(_ ticket: Ticket, _ outcomes: [JudgeOutcome], started: Instant?) {
        if let started {
            let milliseconds = milliseconds(since: started)
            statusState.answered(afterMilliseconds: milliseconds)
            setStage(ticket.alert, \.judge, milliseconds: milliseconds)
        }
        deliver(.judged(ticket, outcomes))
    }

    private func spawnPress(_ order: PressOrder) {
        beginStage(order.ticket.alert, "press")
        let started = stageStarts[order.ticket.alert]?["press"]
        pressStarted = clock.now
        pressTask = Task {
            let report = await self.press.press(order)
            self.finishPress(report, started: started)
        }
    }

    private func finishPress(_ report: PressReport, started: Instant?) {
        if let started {
            setStage(report.ticket.alert, \.press, milliseconds: milliseconds(since: started))
        }
        pressTask = nil
        pressStarted = nil
        deliver(.pressFinished(report))
    }

    private func spawnNotify(_ notice: Notice) {
        let notifier = self.notifier
        Task {
            do {
                try await notifier.post(notice)
            } catch {
                self.writeDiag("notification failed: \(DisplayText.clean("\(error)"))")
            }
        }
    }

    // MARK: - Decision step

    private func decideAnswer(_ input: DecisionInput) -> DecisionAnswer {
        guard let policy = policyStore.actingPolicy else {
            return .retry(.unavailable("no policy is loaded"))
        }
        do {
            let rules = try rulesSource.rules()
            let choices =
                try press.ledger.ownerChoices()
                + RulesArchive.ownerChoices(
                    rules, savedByCoral: try press.ledger.coralRuleIDs())
            let context = Decide.Context(
                policy: policy, ownerChoices: choices, saved: savedScores(for: input),
                nameQuery: nameQuery(for: input, policy: policy, rules: rules),
                judgeProgram: Decide.JudgeProgram(
                    path: JudgeCommand.judgeProgramPath(
                        policy.judge.omp, environment: environment)),
                home: home, now: wall.now)
            return Decide.decide(input, in: context)
        } catch {
            return .retry(.unavailable("\(error)"))
        }
    }

    private func savedScores(for input: DecisionInput) -> Decide.SavedScores? {
        let entry = try? press.ledger.entry(for: connectionKey(for: input))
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
        for input: DecisionInput, policy: Policy, rules: [LuLuRule]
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
            rules: rules, key: input.program.key)
    }

    // MARK: - Records, status, diagnostics

    private func writeRecord(_ record: AlertRecord) throws {
        if case .pressed = record.outcome, let ledgerID = record.ledgerID {
            try press.ledger.markApplied(ledgerID, savedRuleID: record.savedRuleID)
        }
        if let caused = record.causedRuleID {
            try press.ledger.addCoralRule(caused, entry: record.ledgerID, at: wall.now)
        }
        try decisionLog.append(
            LogRecord(record, at: wall.now, timings: takeTimings(alert: record.alert)))
    }

    /// Presses proven at recovery are already ledger-applied once by `recover`; the
    /// decision log line is written here, once per operation id.
    private func logRecovered(_ completed: [RecoveredPress]) {
        for recovered in completed {
            var line = LogRecord(
                notice: "a press interrupted by a restart was proven from LuLu's rules",
                at: wall.now)
            line.verdict = recovered.action == .allow ? .allow : .block
            line.source = .listener
            line.program = recovered.program.map { DisplayText.clean($0.path) }
            line.host = DisplayText.clean(recovered.endpoint.shown)
            line.ip = recovered.endpoint.address.map { DisplayText.clean($0) }
            line.port = recovered.endpoint.port
            line.ruleUUID = recovered.causedRuleID
            line.savedRuleUUID = recovered.savedRuleID
            line.ledgerID = recovered.ledgerID
            switch recovered.duration {
            case .always: line.duration = "always"
            case .once: line.duration = "once"
            case .hours(let hours): line.duration = "expires in \(hours) hours"
            }
            do {
                try decisionLog.append(line)
            } catch {
                writeDiag("recovered record failed: \(DisplayText.clean("\(error)"))")
            }
        }
    }

    private func reportLuLuRestart() {
        guard let rules = try? rulesSource.rules() else {
            writeDiag("LuLu restart report: LuLu's rules are unreadable")
            return
        }
        let known = knownRuleIDs ?? []
        let fresh = rules.filter {
            $0.action == .allow && $0.host == "*" && $0.kind == 4 && !known.contains($0.uuid)
        }
        knownRuleIDs = Set(rules.map(\.uuid))
        spawnNotify(.luluRestarted(newAllowRules: fresh))
    }

    private func writeStatus(force: Bool = false) {
        guard !ended else { return }
        refreshStatus()
        let stamp = statusState.withoutTimestamp()
        let changed = stamp != lastWrittenStatus?.withoutTimestamp()
        let due =
            lastStatusWriteAt.map {
                $0.duration(to: clock.now) >= Self.statusHeartbeat
            } ?? true
        guard force || changed || due else { return }
        preserveWatchdogFields()
        do {
            try statusState.save(to: statusURL)
            lastWrittenStatus = statusState
            lastStatusWriteAt = clock.now
        } catch {
            writeDiag("status write failed: \(DisplayText.clean("\(error)"))")
        }
    }

    private func refreshStatus() {
        statusState.ts = Int(wall.now.timeIntervalSince1970)
        statusState.permission =
            book.permissionLostSince != nil ? .missing : everListed ? .granted : .unknown
        statusState.permissionLostSince = book.permissionLostSince.map(wallSeconds(since:))
        statusState.screenLockedSince =
            lockedSinceWall.map { Int($0.timeIntervalSince1970) }
            ?? book.lockedSince.map(wallSeconds(since:))
        statusState.judgeDownSince = book.judgeDownSince.map(wallSeconds(since:))
        statusState.judgeError = book.judgeError.map { DisplayText.clean($0) }
        statusState.openAlerts = book.alerts.map {
            ListenStatus.OpenAlert(
                host: $0.endpoint, program: $0.name, since: wallSeconds(since: $0.since),
                reason: $0.reason)
        }
    }

    /// The watchdog (4.3) owns its two fields; carry them over from the file on disk.
    private func preserveWatchdogFields() {
        guard let existing = try? ListenStatus.load(from: statusURL) else { return }
        if let reason = existing.watchdogLastReason { statusState.watchdogLastReason = reason }
        if let time = existing.watchdogLastTime { statusState.watchdogLastTime = time }
    }

    private func writeDiag(_ line: String) {
        try? diagnostics.append(Data(DisplayText.clean(line, limit: 500).utf8))
    }

    private static func judgeKey(of settings: JudgeSettings) -> (String, String, Int) {
        (settings.omp, settings.model, settings.timeoutSeconds)
    }

    private func wallSeconds(since instant: Instant) -> Int {
        let elapsed = instant.duration(to: clock.now) / .seconds(1)
        return Int(wall.now.timeIntervalSince1970 - elapsed)
    }

    // MARK: - Timings

    private func beginStage(_ alert: AlertID, _ stage: String) {
        if timingStarts[alert] == nil { timingStarts[alert] = clock.now }
        stageStarts[alert, default: [:]][stage] = clock.now
    }

    private func finishStage(
        _ alert: AlertID, _ stage: String, into keyPath: WritableKeyPath<LogRecord.Timings, Int?>
    ) {
        guard let started = stageStarts[alert]?[stage] else { return }
        setStage(alert, keyPath, milliseconds: milliseconds(since: started))
    }

    private func setStage(
        _ alert: AlertID, _ keyPath: WritableKeyPath<LogRecord.Timings, Int?>, milliseconds: Int
    ) {
        var timings = stageMilliseconds[alert] ?? LogRecord.Timings()
        timings[keyPath: keyPath] = milliseconds
        stageMilliseconds[alert] = timings
    }

    private func takeTimings(alert: AlertID) -> LogRecord.Timings? {
        let stages = stageMilliseconds.removeValue(forKey: alert)
        let started = timingStarts.removeValue(forKey: alert)
        stageStarts[alert] = nil
        guard stages != nil || started != nil else { return nil }
        var timings = stages ?? LogRecord.Timings()
        if let started { timings.total = milliseconds(since: started) }
        return timings
    }

    private func milliseconds(since started: Instant) -> Int {
        max(0, Int((started.duration(to: clock.now) / .milliseconds(1)).rounded()))
    }
}

extension ListenStatus {
    /// This status with its timestamp zeroed, so change detection ignores the heartbeat.
    fileprivate func withoutTimestamp() -> ListenStatus {
        var copy = self
        copy.ts = 0
        return copy
    }
}
