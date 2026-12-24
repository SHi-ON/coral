import CoralCore
import Darwin
import Foundation

public struct SystemMonotonicClock: MonotonicClock {
    private let clock = SuspendingClock()
    private let start: SuspendingClock.Instant

    public init() { start = clock.now }

    public var now: Instant { Instant(start.duration(to: clock.now)) }

    public var uptimeTicks: UInt64 { mach_absolute_time() }

    public func sleep(until deadline: Instant) async throws {
        try await clock.sleep(until: start.advanced(by: deadline.sinceStart))
    }
}

public struct SystemWallClock: WallClock {
    public init() {}

    public var now: Date { Date() }
}
