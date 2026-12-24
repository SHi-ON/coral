import CoralCore
import Dispatch

public enum Fault: Hashable, Sendable {
    /// The call reports failure in its own way: it throws, or returns its failure value.
    case fail(String)
    /// The call does not return before `release`.
    case hang
    /// The call takes this long on the fake clock and then answers normally.
    case late(Duration)
}

public struct InjectedFault: Error, Hashable, Sendable {
    public var message: String
}

/// The faults of one fake, per method, and a count of its calls.
public final class Faults<Call: Hashable & Sendable>: Sendable {
    private struct State {
        var faults: [Call: (fault: Fault, times: Int?)] = [:]
        var counts: [Call: Int] = [:]
        var hung: [Call: [@Sendable () -> Void]] = [:]
        var observers: [(call: Call, count: Int, resume: @Sendable () -> Void)] = []
    }

    private let clock: FakeClock
    private let state = Locked(State())

    public init(clock: FakeClock) { self.clock = clock }

    /// `times` limits the fault to that many calls; nil keeps it until cleared with `set(nil, on:)`.
    public func set(_ fault: Fault?, on call: Call, times: Int? = nil) {
        state.update { $0.faults[call] = fault.map { ($0, times) } }
    }

    public func count(of call: Call) -> Int { state.value.counts[call, default: 0] }

    /// Clears the fault and lets every hanging call answer.
    public func release(_ call: Call) {
        let hung = state.update {
            $0.faults[call] = nil
            return $0.hung.removeValue(forKey: call) ?? []
        }
        for resume in hung { resume() }
    }

    /// Returns once that many calls hang.
    public func waitUntilHung(_ call: Call, count: Int = 1) async {
        await withCheckedContinuation { continuation in
            let ready = state.update {
                if $0.hung[call, default: []].count >= count { return true }
                $0.observers.append((call, count, { continuation.resume() }))
                return false
            }
            if ready { continuation.resume() }
        }
    }

    private func take(_ call: Call) -> Fault? {
        state.update {
            $0.counts[call, default: 0] += 1
            guard let (fault, times) = $0.faults[call] else { return nil }
            if let times { $0.faults[call] = times > 1 ? (fault, times - 1) : nil }
            return fault
        }
    }

    private func hang(_ call: Call, resume: @escaping @Sendable () -> Void) {
        let ready = state.update { state in
            state.hung[call, default: []].append(resume)
            let count = state.hung[call, default: []].count
            let ready = state.observers.filter { $0.call == call && $0.count <= count }
            state.observers.removeAll { $0.call == call && $0.count <= count }
            return ready
        }
        for observer in ready { observer.resume() }
    }

    /// For a blocking method: the failure message, or nil to answer normally.
    public func enterBlocking(_ call: Call) -> String? {
        switch take(call) {
        case nil: return nil
        case .fail(let message): return message
        case .late(let duration): clock.advance(by: duration)
        case .hang:
            let semaphore = DispatchSemaphore(value: 0)
            hang(call) { semaphore.signal() }
            semaphore.wait()
        }
        return nil
    }

    /// For an async method. A late answer arrives when the test advances the clock far enough.
    public func enter(_ call: Call) async -> String? {
        switch take(call) {
        case nil: return nil
        case .fail(let message): return message
        case .late(let duration): try? await clock.sleep(until: clock.now.advanced(by: duration))
        case .hang: await withCheckedContinuation { c in hang(call) { c.resume() } }
        }
        return nil
    }

    public func check(_ call: Call) throws {
        if let message = enterBlocking(call) { throw InjectedFault(message: message) }
    }
}
