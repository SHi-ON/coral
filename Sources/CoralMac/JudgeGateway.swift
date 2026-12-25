import CoralCore
import Darwin
import Foundation
import Subprocess
import System

/// One query waiting for its answer. Touched only on the gateway actor.
private final class GatewayEntry {
    let token: Int
    let query: JudgeQuery
    var id = ""
    var generation = -1
    var order = 0
    var deadline = Instant(.zero)
    /// The limit that `deadline` stands for, named when it passes.
    var limit = Duration.zero
    /// When the caller handed it over, and whether it had to wait for a start since.
    var asked = Instant(.zero)
    var waitedForStart = false
    var resends = 0
    var callerGone = false
    var continuation: CheckedContinuation<JudgeOutcome, Never>?
    var stored: JudgeOutcome?
    var timeoutTask: Task<Void, Never>?

    init(token: Int, query: JudgeQuery) {
        self.token = token
        self.query = query
    }
}

private final class GatewaySession {
    let generation: Int
    let pid: pid_t
    let writer: StandardInputWriter
    /// Its banner came: requests handed over now count their wait.
    var ready = false
    var ending = false

    init(generation: Int, pid: pid_t, writer: StandardInputWriter) {
        self.generation = generation
        self.pid = pid
        self.writer = writer
    }
}

private enum EndCause {
    case idle, shutdown, stampChange, overdue, writeFailure, exited
}

/// The judge process: one warm `omp auth-gateway stdio`, requests told apart by id.
public actor JudgeGateway: Judge {
    static let maxUnanswered = 4
    static let maxWait: Duration = .seconds(7)
    /// What an alert waits at most for a start and an answer together.
    static let maxTotal: Duration = .seconds(10)
    static let idleExit: Duration = .seconds(600)
    static let cleanPath = "/opt/homebrew/bin:/usr/bin:/bin"
    static let stoppedText = "judge gateway stopped"
    static let replacedText = "judge gateway replaced"

    private let omp: String
    private let model: String
    private let waitLimit: Duration
    private let totalLimit: Duration
    private let idleLimit: Duration
    private let clock: any MonotonicClock
    private let parentEnvironment: [String: String]

    private var queued: [GatewayEntry] = []
    private var sent: [String: GatewayEntry] = [:]
    private var session: GatewaySession?
    private var sessionPath = ""
    private var runningStamp: FileStamp?
    private var processTask: Task<Void, Never>?
    private var starting = false
    private var startWaiters: [CheckedContinuation<Bool, Never>] = []
    private var pendingCause: EndCause?
    private var dispatching = false
    private var shutDown = false
    private var nextToken = 0
    private var nextID = 0
    private var nextOrder = 0
    private var nextGeneration = 0
    private var startingGeneration = -1
    private var lastActivity = Instant(.zero)
    private var idleTask: Task<Void, Never>?

    public init(
        omp: String, model: String = "@judge", waitLimit: Duration = .seconds(7),
        idleLimit: Duration = .seconds(600), clock: any MonotonicClock = SystemMonotonicClock(),
        parentEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.omp = omp
        self.model = model
        self.waitLimit = waitLimit
        totalLimit = Self.maxTotal
        self.idleLimit = idleLimit
        self.clock = clock
        self.parentEnvironment = parentEnvironment
    }

    public init(
        settings: JudgeSettings, clock: any MonotonicClock = SystemMonotonicClock(),
        parentEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.init(
            omp: settings.omp, model: settings.model,
            waitLimit: min(.seconds(settings.timeoutSeconds), Self.maxWait),
            idleLimit: Self.idleExit, clock: clock, parentEnvironment: parentEnvironment)
    }

    deinit {
        processTask?.cancel()
        idleTask?.cancel()
    }

    public func judge(_ queries: [JudgeQuery]) async -> [JudgeOutcome] {
        guard !queries.isEmpty else { return [] }
        if shutDown { return queries.map { _ in .dropped(Self.stoppedText) } }
        let entries = queries.map { query -> GatewayEntry in
            nextToken += 1
            return GatewayEntry(token: nextToken, query: query)
        }
        for entry in entries { entry.asked = clock.now }
        queued.append(contentsOf: entries)
        if session?.ready != true { awaitStart() }
        await pump()
        var outcomes: [JudgeOutcome] = []
        outcomes.reserveCapacity(entries.count)
        for entry in entries {
            outcomes.append(await awaitOutcome(entry))
        }
        return outcomes
    }

    /// Starts the process ahead of the request that will need it.
    public func prepare() async {
        guard !shutDown else { return }
        if await ensureSession() { touchActivity() }
    }

    /// Ends the process and answers anything still waiting as dropped.
    public func shutdown() async {
        guard !shutDown else { return }
        shutDown = true
        let waiting = queued
        queued = []
        for entry in waiting where !entry.callerGone {
            entry.timeoutTask?.cancel()
            entry.callerGone = true
            resolve(entry, .dropped(Self.stoppedText))
        }
        if let session {
            try? await session.writer.finish()
        }
        let began = ContinuousClock.now
        while session != nil, ContinuousClock.now - began < .seconds(1) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        processTask?.cancel()
        await waitUntilSessionGone()
    }

    // MARK: - Waiting callers

    private func awaitOutcome(_ entry: GatewayEntry) async -> JudgeOutcome {
        if let stored = entry.stored { return stored }
        let token = entry.token
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<JudgeOutcome, Never>) in
                if let stored = entry.stored {
                    continuation.resume(returning: stored)
                } else if entry.callerGone {
                    continuation.resume(returning: .dropped(Self.stoppedText))
                } else {
                    entry.continuation = continuation
                }
            }
        } onCancel: {
            Task { await self.abandon(token: token) }
        }
    }

    /// First resolution wins; a caller not yet attached reads it from `stored`.
    private func resolve(_ entry: GatewayEntry, _ outcome: JudgeOutcome) {
        if entry.stored == nil { entry.stored = outcome }
        if let continuation = entry.continuation {
            entry.continuation = nil
            continuation.resume(returning: entry.stored!)
        }
    }

    private func abandon(token: Int) {
        if let entry = queued.first(where: { $0.token == token }) {
            queued.removeAll { $0.token == token }
            entry.timeoutTask?.cancel()
            entry.callerGone = true
            resolve(entry, .dropped("judge request dropped"))
            return
        }
        guard let entry = sent.values.first(where: { $0.token == token }), !entry.callerGone else { return }
        entry.callerGone = true
        resolve(entry, .dropped("judge request dropped"))
    }

    // MARK: - Dispatch

    private func pump() async {
        guard !dispatching, !shutDown else { return }
        dispatching = true
        defer { dispatching = false }
        while !queued.isEmpty, sent.count < Self.maxUnanswered {
            if let session, !session.ending, let runningStamp,
                Self.stamp(of: sessionPath) != runningStamp
            {
                await endProcess(.stampChange)
                await waitUntilSessionGone()
                continue
            }
            if session?.ready != true { awaitStart() }
            guard await ensureSession() else { return }
            guard let session, session.ready, !session.ending else {
                await waitUntilSessionGone()
                continue
            }
            guard let entry = queued.first else { break }
            nextID += 1
            let id = "\(session.generation)-\(nextID)"
            let line: [UInt8]
            do {
                line = try JudgeProtocol.request(id: id, model: model, query: entry.query)
            } catch {
                queued.removeFirst()
                entry.timeoutTask?.cancel()
                entry.callerGone = true
                resolve(entry, .failed("judge request could not be encoded: \(error)"))
                continue
            }
            queued.removeFirst()
            nextOrder += 1
            entry.id = id
            entry.generation = session.generation
            entry.order = nextOrder
            entry.timeoutTask?.cancel()
            let now = clock.now
            entry.deadline = now.advanced(by: waitLimit)
            entry.limit = waitLimit
            let total = entry.asked.advanced(by: totalLimit)
            if entry.waitedForStart, total > now, total < entry.deadline {
                entry.deadline = total
                entry.limit = totalLimit
            }
            sent[id] = entry
            armTimeout(entry)
            touchActivity()
            var failed = false
            do {
                failed = try await session.writer.write(line) != line.count
            } catch {
                failed = true
            }
            if failed {
                sent.removeValue(forKey: id)
                entry.timeoutTask?.cancel()
                entry.timeoutTask = nil
                if !entry.callerGone { queued.insert(entry, at: 0) }
                await endProcess(.writeFailure)
                break
            }
        }
    }

    /// Nothing can be handed over yet: the total wait of what is queued runs.
    private func awaitStart() {
        for entry in queued where entry.timeoutTask == nil {
            entry.waitedForStart = true
            entry.deadline = entry.asked.advanced(by: totalLimit)
            entry.limit = totalLimit
            armTimeout(entry)
        }
    }

    private func armTimeout(_ entry: GatewayEntry) {
        let token = entry.token
        let deadline = entry.deadline
        let clock = clock
        entry.timeoutTask = Task.detached(priority: .utility) { [weak self] in
            // A cancelled wait is over, not passed.
            do { try await clock.sleep(until: deadline) } catch { return }
            await self?.timedOut(token: token, deadline: deadline)
        }
    }

    private func timedOut(token: Int, deadline: Instant) {
        if let entry = sent.values.first(where: { $0.token == token }) {
            guard entry.deadline == deadline, !entry.callerGone else { return }
            expire(entry)
            checkOverdue()
        } else if let index = queued.firstIndex(where: { $0.token == token }),
            queued[index].deadline == deadline
        {
            // Behind other requests of a ready gateway nothing is being started: it waits its turn.
            guard session?.ready != true else {
                queued[index].timeoutTask = nil
                return
            }
            expire(queued.remove(at: index))
            if let session, !session.ready {
                Task { await self.endProcess(.overdue) }
            }
        }
    }

    private func expire(_ entry: GatewayEntry) {
        entry.timeoutTask = nil
        entry.callerGone = true
        let parts = entry.limit.components
        let seconds =
            parts.attoseconds == 0
            ? "\(parts.seconds)" : "\(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)"
        resolve(entry, .failed("judge timed out after \(seconds)s"))
    }

    private func checkOverdue() {
        let now = clock.now
        guard sent.count == Self.maxUnanswered,
            sent.values.allSatisfy({ $0.deadline <= now }), let session, !session.ending
        else { return }
        Task { await self.endProcess(.overdue) }
    }

    // MARK: - Process lifecycle

    private func ensureSession() async -> Bool {
        if let session, session.ready, !session.ending { return true }
        if session?.ending == true { await waitUntilSessionGone() }
        if shutDown { return false }
        if starting {
            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if let current = self.session, current.ready, !current.ending {
                    continuation.resume(returning: true)
                } else {
                    self.startWaiters.append(continuation)
                }
            }
        }
        starting = true
        nextGeneration += 1
        let generation = nextGeneration
        startingGeneration = generation
        guard let path = Self.resolveOmp(omp, pathEnv: Self.cleanPath) else {
            starting = false
            failAllPaired("failed to start judge \(omp): no such file")
            return false
        }
        let stamp = Self.stamp(of: path)
        let environment = environmentKeys()
        var options = PlatformOptions()
        options.processGroupID = 0
        options.teardownSequence = [
            .gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .milliseconds(250))
        ]
        processTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                _ = try await run(
                    .path(FilePath(path)), arguments: ["auth-gateway", "stdio"],
                    environment: .custom(environment), workingDirectory: "/",
                    platformOptions: options, input: .inputWriter, output: .sequence,
                    error: .discarded
                ) { execution in
                    let started = GatewaySession(
                        generation: generation, pid: execution.processIdentifier.value,
                        writer: execution.standardInputWriter)
                    await self.register(started, path: path, stamp: stamp)
                    var lines = JudgeProtocol.Lines()
                    do {
                        for try await buffer in execution.standardOutput {
                            let bytes = buffer.withUnsafeBytes { [UInt8]($0) }
                            for line in lines.append(bytes) {
                                await self.receive(line, generation: generation)
                            }
                        }
                    } catch {
                        // Output ended or was cancelled when the process died.
                    }
                    await self.processEnded(generation: generation)
                    return generation
                }
            } catch {
                await self.spawnFailed(generation: generation, error: error)
            }
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            if let current = self.session, current.generation == generation, current.ready, !current.ending {
                continuation.resume(returning: true)
            } else if !self.starting {
                continuation.resume(returning: false)
            } else {
                self.startWaiters.append(continuation)
            }
        }
    }

    private func register(_ started: GatewaySession, path: String, stamp: FileStamp?) {
        guard startingGeneration == started.generation else { return }
        session = started
        sessionPath = path
        runningStamp = stamp
        if shutDown { Self.killGroup(started.pid) }
        touchActivity()
    }

    private func startEnded() {
        starting = false
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume(returning: true) }
    }

    private func spawnFailed(generation: Int, error: any Error) {
        if session?.generation == generation {
            processEnded(generation: generation)
            return
        }
        guard starting, startingGeneration == generation else { return }
        starting = false
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume(returning: false) }
        failAllPaired("failed to start judge \(omp): \(error)")
    }

    private func failAllPaired(_ text: String) {
        let inSent = sent.values.sorted { $0.order < $1.order }
        sent.removeAll()
        let waiting = queued
        queued = []
        for entry in inSent + waiting {
            entry.timeoutTask?.cancel()
            entry.timeoutTask = nil
            if !entry.callerGone {
                entry.callerGone = true
                resolve(entry, .failed(text))
            }
        }
    }

    private func receive(_ line: [UInt8], generation: Int) {
        guard let session, session.generation == generation else { return }
        // The first line is the banner.
        if !session.ready {
            session.ready = true
            touchActivity()
            startEnded()
        }
        guard let (entry, outcome) = JudgeProtocol.take(line, from: &sent)
        else { return }
        entry.timeoutTask?.cancel()
        entry.timeoutTask = nil
        touchActivity()
        resolve(entry, outcome)
        Task { await self.pump() }
    }

    private func endProcess(_ cause: EndCause) async {
        guard let session, !session.ending else { return }
        session.ending = true
        pendingCause = cause
        switch cause {
        case .overdue, .stampChange, .writeFailure:
            Self.killGroup(session.pid)
        case .idle, .shutdown, .exited:
            try? await session.writer.finish()
            let generation = session.generation
            Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                await self?.killIfStill(generation: generation)
            }
        }
    }

    private func killIfStill(generation: Int) {
        guard let session, session.generation == generation else { return }
        Self.killGroup(session.pid)
    }

    private static func killGroup(_ pid: pid_t) {
        guard pid > 1 else { return }
        _ = Darwin.kill(-pid, SIGKILL)
    }

    private func processEnded(generation: Int) {
        guard let ended = session, ended.generation == generation else { return }
        session = nil
        Self.killGroup(ended.pid)
        let cause = pendingCause ?? .exited
        pendingCause = nil
        idleTask?.cancel()
        idleTask = nil
        let inSent = sent.values.sorted { $0.order < $1.order }
        sent.removeAll()
        var requeue: [GatewayEntry] = []
        for entry in inSent {
            entry.timeoutTask?.cancel()
            entry.timeoutTask = nil
            guard !entry.callerGone else { continue }
            if shutDown || cause == .idle {
                entry.callerGone = true
                resolve(entry, .dropped(Self.stoppedText))
            } else if entry.resends < 1 {
                entry.resends += 1
                requeue.append(entry)
            } else if cause == .stampChange || cause == .overdue {
                entry.callerGone = true
                resolve(entry, .dropped(Self.replacedText))
            } else {
                entry.callerGone = true
                resolve(entry, .failed("judge exited without answering"))
            }
        }
        if !requeue.isEmpty { queued = requeue + queued }
        if !ended.ready {
            // It never took a request. One that keeps exiting fails the waiting like one that exits
            // with them.
            if cause == .exited {
                for entry in queued {
                    if entry.resends < 1 {
                        entry.resends += 1
                    } else {
                        queued.removeAll { $0 === entry }
                        entry.timeoutTask?.cancel()
                        entry.callerGone = true
                        resolve(entry, .failed("judge exited without answering"))
                    }
                }
            }
            startEnded()
        }
        if !shutDown, !queued.isEmpty {
            Task { await self.pump() }
        }
    }

    private func waitUntilSessionGone() async {
        while session != nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Idle

    private func touchActivity() {
        lastActivity = clock.now
        armIdle()
    }

    private func armIdle() {
        idleTask?.cancel()
        idleTask = nil
        guard let session, !session.ending, !shutDown else { return }
        let generation = session.generation
        let deadline = lastActivity.advanced(by: idleLimit)
        let clock = clock
        idleTask = Task.detached(priority: .utility) { [weak self] in
            try? await clock.sleep(until: deadline)
            await self?.idleExpired(generation: generation)
        }
    }

    private func idleExpired(generation: Int) async {
        guard let session, session.generation == generation, !session.ending else { return }
        guard clock.now >= lastActivity.advanced(by: idleLimit), queued.isEmpty,
            sent.values.allSatisfy({ $0.callerGone })
        else {
            armIdle()
            return
        }
        await endProcess(.idle)
    }

    // MARK: - Environment, path, stamp

    static func cleanEnvironment(from parent: [String: String]) -> [String: String] {
        var environment = ["PATH": cleanPath]
        for name in ["HOME", "USER", "TMPDIR"] {
            if let value = parent[name] { environment[name] = value }
        }
        return environment
    }

    private func environmentKeys() -> [Environment.Key: String] {
        Dictionary(
            uniqueKeysWithValues: Self.cleanEnvironment(from: parentEnvironment).map {
                (Environment.Key(rawValue: $0.key)!, $0.value)
            })
    }

    static func resolveOmp(_ omp: String, pathEnv: String) -> String? {
        if omp.contains("/") { return omp }
        for directory in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
            let folder = directory.isEmpty ? "/" : String(directory)
            let candidate = folder.hasSuffix("/") ? folder + omp : folder + "/" + omp
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    static func stamp(of path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        func nanos(_ time: timespec) -> Int64 {
            Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
        }
        return FileStamp(
            device: UInt64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
            modified: nanos(info.st_mtimespec), changed: nanos(info.st_ctimespec))
    }
}
