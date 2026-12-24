import Foundation

/// A moment on the monotonic clock, which stands still while the Mac sleeps.
public struct Instant: Hashable, Comparable, Sendable {
    public var sinceStart: Duration

    public init(_ sinceStart: Duration) { self.sinceStart = sinceStart }

    public func advanced(by duration: Duration) -> Instant { Instant(sinceStart + duration) }

    public func duration(to other: Instant) -> Duration { other.sinceStart - sinceStart }

    public static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.sinceStart < rhs.sinceStart }
}

/// All waiting, pacing and time limits use this clock.
public protocol MonotonicClock: Sendable {
    var now: Instant { get }
    /// `mach_absolute_time`, comparable with a process's `ri_proc_start_abstime`.
    var uptimeTicks: UInt64 { get }
    func sleep(until deadline: Instant) async throws
}

/// Only for rule expiry, creation times and log text.
public protocol WallClock: Sendable {
    var now: Date { get }
}
