import CoralCore
import Darwin
import Foundation
import Synchronization

/// Why the watchdog ended the process, with the counters at the decision. The text is what
/// `status` shows, so the numbers travel inside it.
public struct WatchdogExit: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case noProgress
        case allCheckThreadsAbandoned
        case memoryFootprint
    }

    public var kind: Kind
    public var progress: UInt64
    public var stalledSeconds: Int
    public var busyThreads: Int
    public var abandonedThreads: Int
    public var footprintBytes: UInt64?

    public init(
        kind: Kind, progress: UInt64, stalledSeconds: Int = 0, busyThreads: Int = 0,
        abandonedThreads: Int = 0, footprintBytes: UInt64? = nil
    ) {
        self.kind = kind
        self.progress = progress
        self.stalledSeconds = stalledSeconds
        self.busyThreads = busyThreads
        self.abandonedThreads = abandonedThreads
        self.footprintBytes = footprintBytes
    }

    public var text: String {
        switch kind {
        case .noProgress:
            return "no listener progress for 90 seconds awake and unlocked "
                + "(progress \(progress), stalled \(stalledSeconds)s)"
        case .allCheckThreadsAbandoned:
            return "all 4 program-check threads abandoned "
                + "(busy \(busyThreads), abandoned \(abandonedThreads), progress \(progress))"
        case .memoryFootprint:
            return "memory footprint \(footprintBytes ?? 0) bytes above the 1 GiB limit "
                + "(progress \(progress))"
        }
    }
}

/// One reading the watchdog decides on. `now` is the monotonic clock, which stands still
/// while the Mac sleeps; `locked` is the session, where a missing answer means locked.
public struct WatchdogSample: Equatable, Sendable {
    public var now: Instant
    public var progress: UInt64
    public var locked: Bool
    public var busyThreads: Int
    public var abandonedThreads: Int
    public var footprintBytes: UInt64?

    public init(
        now: Instant, progress: UInt64, locked: Bool, busyThreads: Int = 0,
        abandonedThreads: Int = 0, footprintBytes: UInt64? = nil
    ) {
        self.now = now
        self.progress = progress
        self.locked = locked
        self.busyThreads = busyThreads
        self.abandonedThreads = abandonedThreads
        self.footprintBytes = footprintBytes
    }
}

/// What a tick decided. `.exit` comes only from `finishPreparation`, after the short
/// re-check that gives resumed progress its chance to cancel the exit.
public enum WatchdogAction: Equatable, Sendable {
    case none
    case prepareExit(WatchdogExit)
    case exit(WatchdogExit)
    case cancelled
}

/// The watchdog's pure decisions (spec-live §11, L05/L06). Elapsed time is credited per
/// tick, capped at the tick length plus 2 seconds, and never while locked: an hour of
/// sleep (the monotonic clock stands still, and a delayed tick is capped all the same)
/// or of lock adds nothing. The counters reset after 10 consecutive healthy minutes.
public struct WatchdogCore {
    public static let tickInterval: Duration = .seconds(5)
    /// A tick may credit at most this much beyond its own length.
    public static let wakeCredit: Duration = .seconds(2)
    public static let stallLimit: Duration = .seconds(90)
    public static let footprintLimit: UInt64 = 1024 * 1024 * 1024
    public static let checkThreadLimit = 4
    public static let healthyResetAfter: Duration = .seconds(600)
    /// All check threads abandoned must hold this long before an exit is prepared:
    /// four slow-but-finishing checks crossing their 10 s limit together under load
    /// must not restart-loop the listener.
    public static let abandonedSustain: Duration = .seconds(5)

    public private(set) var stallAccumulated: Duration = .zero
    public private(set) var healthyAccumulated: Duration = .zero

    private var lastTickAt: Instant?
    private var lastProgress: UInt64?
    private var preparing: WatchdogExit?
    private var abandonedSince: Instant?

    public init() {}

    /// One tick. Starts an exit preparation when a limit is passed while awake and unlocked.
    public mutating func tick(_ sample: WatchdogSample) -> WatchdogAction {
        guard preparing == nil else { return .none }
        let credit = credited(sample)
        lastTickAt = sample.now
        let hadBaseline = lastProgress != nil
        let changed = hadBaseline && sample.progress != lastProgress
        lastProgress = sample.progress
        guard !sample.locked else {
            abandonedSince = nil
            return .none
        }

        let footprintOK = sample.footprintBytes.map { $0 <= Self.footprintLimit } ?? true
        let healthy = changed && sample.abandonedThreads < Self.checkThreadLimit && footprintOK
        if healthy {
            healthyAccumulated += credit
            if healthyAccumulated >= Self.healthyResetAfter {
                healthyAccumulated = .zero
                stallAccumulated = .zero
            }
        } else {
            healthyAccumulated = .zero
        }
        if changed {
            stallAccumulated = .zero
        } else if hadBaseline {
            stallAccumulated += credit
        }

        if sample.abandonedThreads >= Self.checkThreadLimit {
            if let since = abandonedSince, since.duration(to: sample.now) >= Self.abandonedSustain {
                return prepare(.allCheckThreadsAbandoned, sample)
            }
            if abandonedSince == nil { abandonedSince = sample.now }
        } else {
            abandonedSince = nil
        }
        if let footprint = sample.footprintBytes, footprint > Self.footprintLimit {
            return prepare(.memoryFootprint, sample)
        }
        if stallAccumulated >= Self.stallLimit {
            return prepare(.noProgress, sample)
        }
        return .none
    }

    /// The re-check after a short preparation, before anything is ended or written.
    /// Progress that resumed, a lock, or a condition that cleared cancels the exit once;
    /// monitoring then continues normally.
    public mutating func finishPreparation(_ sample: WatchdogSample) -> WatchdogAction {
        guard let pending = preparing else { return .none }
        preparing = nil
        let progressChanged = lastProgress != nil && sample.progress != lastProgress
        lastProgress = sample.progress
        lastTickAt = sample.now
        let holds: Bool
        switch pending.kind {
        case .noProgress:
            holds = sample.progress == pending.progress
        case .allCheckThreadsAbandoned:
            holds = sample.abandonedThreads >= Self.checkThreadLimit
        case .memoryFootprint:
            holds = (sample.footprintBytes ?? 0) > Self.footprintLimit
        }
        guard holds, !sample.locked else {
            if progressChanged { stallAccumulated = .zero }
            healthyAccumulated = .zero
            return .cancelled
        }
        return .exit(
            WatchdogExit(
                kind: pending.kind, progress: sample.progress,
                stalledSeconds: Self.seconds(stallAccumulated),
                busyThreads: sample.busyThreads, abandonedThreads: sample.abandonedThreads,
                footprintBytes: sample.footprintBytes))
    }

    private mutating func prepare(_ kind: WatchdogExit.Kind, _ sample: WatchdogSample)
        -> WatchdogAction
    {
        let exit = WatchdogExit(
            kind: kind, progress: sample.progress,
            stalledSeconds: Self.seconds(stallAccumulated),
            busyThreads: sample.busyThreads, abandonedThreads: sample.abandonedThreads,
            footprintBytes: sample.footprintBytes)
        preparing = exit
        return .prepareExit(exit)
    }

    private func credited(_ sample: WatchdogSample) -> Duration {
        guard let last = lastTickAt else { return .zero }
        let delta = last.duration(to: sample.now)
        return min(max(delta, .zero), Self.tickInterval + Self.wakeCredit)
    }

    private static func seconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) + Int(parts.attoseconds / 1_000_000_000_000_000_000)
    }
}

/// The process memory footprint from `task_info` (TASK_VM_INFO), in bytes.
public enum MemoryFootprint {
    public static func current() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(
                to: integer_t.self, capacity: Int(count)
            ) { words in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), words, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
    }
}

/// The watchdog's two status fields. The listener preserves them on its own writes;
/// this is the only writer, and it keeps every other field as it stands.
public enum WatchdogStatus {
    public static func record(_ exit: WatchdogExit, at url: URL, pid: Int32, time: Int) throws {
        var status: ListenStatus
        if let existing = try ListenStatus.load(from: url) {
            status = existing
        } else {
            status = ListenStatus(pid: pid, ts: time)
        }
        status.pid = pid
        status.ts = time
        status.watchdogLastReason = exit.text
        status.watchdogLastTime = time
        try status.save(to: url)
    }
}

/// A plain thread, never a task, ticking every 5 seconds. It ends the process with exit 1
/// (launchd restarts it) when the listener stalls awake and unlocked, all check threads
/// hang, or memory passes 1 GiB. Before exiting it records the reason and counters in the
/// status file and ends owned children; the press journal is left as it is, for the
/// recovery at start. A stopped watchdog never exits the process, so a listener the owner
/// asked to end (SIGTERM) ends normally.
public final class Watchdog: @unchecked Sendable {
    public static let tickInterval: Duration = WatchdogCore.tickInterval

    private let progress: @Sendable () -> UInt64
    private let locked: @Sendable () -> Bool
    private let checkThreads: @Sendable () -> (busy: Int, abandoned: Int)
    private let footprint: @Sendable () -> UInt64?
    private let now: @Sendable () -> Instant
    private let recordExit: @Sendable (WatchdogExit) -> Void
    private let endChildren: @Sendable () -> Void
    private let exitProcess: @Sendable (Int32) -> Void

    private let core = Mutex(WatchdogCore())
    private let stoppedFlag = Mutex(false)
    private let threadBox = Mutex<Thread?>(nil)

    public init(
        progress: @escaping @Sendable () -> UInt64,
        locked: @escaping @Sendable () -> Bool,
        checkThreads: @escaping @Sendable () -> (busy: Int, abandoned: Int),
        footprint: @escaping @Sendable () -> UInt64? = { MemoryFootprint.current() },
        now: @escaping @Sendable () -> Instant,
        recordExit: @escaping @Sendable (WatchdogExit) -> Void,
        endChildren: @escaping @Sendable () -> Void,
        exitProcess: @escaping @Sendable (Int32) -> Void = { Darwin.exit($0) }
    ) {
        self.progress = progress
        self.locked = locked
        self.checkThreads = checkThreads
        self.footprint = footprint
        self.now = now
        self.recordExit = recordExit
        self.endChildren = endChildren
        self.exitProcess = exitProcess
    }

    public var isStopped: Bool { stoppedFlag.withLock { $0 } }

    public func start() {
        let thread = threadBox.withLock { current -> Thread? in
            guard current == nil else { return nil }
            let created = Thread { [self] in runLoop() }
            created.name = "coral-watchdog"
            current = created
            return created
        }
        thread?.start()
    }

    /// Asks the thread to stop. After this the watchdog ends nothing.
    public func stop() { stoppedFlag.withLock { $0 = true } }

    private func runLoop() {
        let slice: TimeInterval = 0.25
        let slices = Int((Self.tickInterval / .milliseconds(250)).rounded())
        while !isStopped {
            for _ in 0..<max(1, slices) {
                if isStopped { break }
                Thread.sleep(forTimeInterval: slice)
            }
            guard !isStopped else { break }
            step()
        }
    }

    /// One tick with its preparation, driven by hand in tests. On a confirmed exit the
    /// order is fixed: record the reason, end the children, then exit.
    func step() {
        guard !isStopped else { return }
        let first = sample()
        let action = core.withLock { $0.tick(first) }
        guard case .prepareExit = action else { return }
        let confirmed = core.withLock { $0.finishPreparation(self.sample()) }
        guard case .exit(let exit) = confirmed else { return }
        recordExit(exit)
        endChildren()
        stop()
        exitProcess(1)
    }

    private func sample() -> WatchdogSample {
        let counts = checkThreads()
        return WatchdogSample(
            now: now(), progress: progress(), locked: locked(),
            busyThreads: counts.busy, abandonedThreads: counts.abandoned,
            footprintBytes: footprint())
    }
}
