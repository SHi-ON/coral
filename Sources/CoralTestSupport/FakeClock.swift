import CoralCore
import Foundation

/// The monotonic clock and, through `wall`, the wall clock, both moved only by the test.
public final class FakeClock: MonotonicClock {
    private struct Sleeper {
        var deadline: Instant
        var continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var monotonic = Instant(.zero)
        var wall: Date
        var next = 0
        var sleepers: [Int: Sleeper] = [:]
        var cancelled: Set<Int> = []
        var observers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var observersBelow: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state: Locked<State>

    public init(date: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        state = Locked(State(wall: date))
    }

    public var now: Instant { state.value.monotonic }

    public var date: Date { state.value.wall }

    /// The same clock seen as the wall clock.
    public var wall: any WallClock { Wall(clock: self) }

    private struct Wall: WallClock {
        let clock: FakeClock
        var now: Date { clock.date }
    }

    /// Nanoseconds awake, never zero.
    public var uptimeTicks: UInt64 {
        let (seconds, attoseconds) = now.sinceStart.components
        return UInt64(seconds) * 1_000_000_000 + UInt64(attoseconds / 1_000_000_000) + 1
    }

    /// The Mac is awake for `duration`: both clocks move and due sleepers wake.
    public func advance(by duration: Duration) {
        let (due, below) = state.update {
            state -> (
                [(Int, Sleeper)], [CheckedContinuation<Void, Never>]
            ) in
            state.monotonic = state.monotonic.advanced(by: duration)
            state.wall += duration / .seconds(1)
            let due = state.sleepers.filter { $0.value.deadline <= state.monotonic }
            for id in due.keys { state.sleepers[id] = nil }
            let below = state.observersBelow.filter { $0.count >= state.sleepers.count }
            state.observersBelow.removeAll { $0.count >= state.sleepers.count }
            return (
                due.sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) },
                below.map(\.continuation)
            )
        }
        for (_, sleeper) in due { sleeper.continuation.resume() }
        for observer in below { observer.resume() }
    }

    /// Only the wall clock moves: the Mac slept, or the time was set.
    public func moveWall(by duration: Duration) {
        state.update { $0.wall += duration / .seconds(1) }
    }

    /// Returns once that many tasks sleep on this clock.
    public func waitForSleepers(_ count: Int = 1) async {
        await withCheckedContinuation { continuation in
            let ready = state.update {
                if $0.sleepers.count >= count { return true }
                $0.observers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Returns once at most that many tasks sleep on this clock: a sleeper leaving
    /// by cancellation is the sign its task was cancelled.
    public func waitForSleepersAtMost(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.update {
                if $0.sleepers.count <= count { return true }
                $0.observersBelow.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    public func sleep(until deadline: Instant) async throws {
        let id = state.update {
            $0.next += 1
            return $0.next
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (finished, ready) = state.update {
                    state -> (Result<Void, any Error>?, [CheckedContinuation<Void, Never>]) in
                    if state.cancelled.remove(id) != nil {
                        return (.failure(CancellationError()), [])
                    }
                    if deadline <= state.monotonic { return (.success(()), []) }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    let ready = state.observers.filter { $0.count <= state.sleepers.count }
                    state.observers.removeAll { $0.count <= state.sleepers.count }
                    return (nil, ready.map(\.continuation))
                }
                if let finished { continuation.resume(with: finished) }
                for observer in ready { observer.resume() }
            }
        } onCancel: {
            let (sleeper, below) = state.update {
                state -> (
                    Sleeper?, [CheckedContinuation<Void, Never>]
                ) in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                let below = state.observersBelow.filter { $0.count >= state.sleepers.count }
                state.observersBelow.removeAll { $0.count >= state.sleepers.count }
                return (sleeper, below.map(\.continuation))
            }
            sleeper?.continuation.resume(throwing: CancellationError())
            for observer in below { observer.resume() }
        }
    }
}
