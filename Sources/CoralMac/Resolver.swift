import CoralCore
import Darwin
import Foundation
import Synchronization

/// Forward lookups with the system resolver, on a fixed set of threads. A lookup that hangs keeps
/// its thread; the caller times out on its own clock and the late answer is dropped. Callers who
/// arrive when every thread and every pending place is taken time out at once instead of piling up.
public final class SystemNameResolver: NameResolver {
    static let threadCount = 8
    static let pendingLimit = 16

    private let pool: LookupPool
    private let clock: any MonotonicClock

    public convenience init() {
        self.init(lookup: Self.systemLookup, clock: SystemMonotonicClock())
    }

    init(lookup: @escaping @Sendable (String) -> LookupOutcome, clock: any MonotonicClock) {
        self.clock = clock
        let pool = LookupPool(pendingLimit: Self.pendingLimit, threads: Self.threadCount)
        self.pool = pool
        // Started threads keep running without a reference; the pool's shutdown ends them.
        for _ in 0..<Self.threadCount {
            let thread = Thread { [weak pool] in
                guard let pool else { return }
                while let job = pool.take() {
                    if clock.now >= job.deadline {
                        job.box.deliver(.timedOut)
                        continue
                    }
                    job.box.deliver(lookup(job.name))
                }
            }
            thread.start()
        }
    }

    deinit {
        pool.shutdown()
    }

    public func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        guard !name.isEmpty else { return .failed("empty name") }
        guard limit > .zero else { return .timedOut }
        let deadline = clock.now.advanced(by: limit)
        return await withCheckedContinuation { continuation in
            let box = AnswerBox(continuation)
            guard pool.submit(LookupPool.Job(name: name, deadline: deadline, box: box)) else {
                box.deliver(.timedOut)
                return
            }
            box.setTimer(
                Task {
                    try? await clock.sleep(until: deadline)
                    box.deliver(.timedOut)
                })
        }
    }

    static func systemLookup(_ name: String) -> LookupOutcome {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var head: UnsafeMutablePointer<addrinfo>?
        let code = name.withCString { getaddrinfo($0, nil, &hints, &head) }
        guard code == 0 else { return .failed(String(cString: gai_strerror(code))) }
        defer { freeaddrinfo(head) }
        return outcome(from: head)
    }

    static func outcome(from head: UnsafeMutablePointer<addrinfo>?) -> LookupOutcome {
        var addresses: [IPAddress] = []
        var current = head
        while let pointer = current {
            current = pointer.pointee.ai_next
            guard let address = pointer.pointee.ai_addr else { continue }
            let text = addressText(family: pointer.pointee.ai_family, address: address)
            if let text, let ip = IPAddress(text), !addresses.contains(ip) {
                addresses.append(ip)
            }
        }
        return addresses.isEmpty ? .failed("no addresses") : .addresses(addresses)
    }

    private static func addressText(family: Int32, address: UnsafeMutablePointer<sockaddr>) -> String? {
        switch family {
        case AF_INET:
            let sin = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee
            return yieldAddress(family: AF_INET, bytes: withUnsafeBytes(of: sin.sin_addr) { $0.baseAddress })
        case AF_INET6:
            let sin = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee
            return yieldAddress(
                family: AF_INET6, bytes: withUnsafeBytes(of: sin.sin6_addr) { $0.baseAddress })
        default:
            return nil
        }
    }

    private static func yieldAddress(family: Int32, bytes: UnsafeRawPointer?) -> String? {
        guard let bytes else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, bytes, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}

/// The fixed thread set's work list. Threads are started by `SystemNameResolver`; a pool with no
/// takers left drains and lets its threads end.
private final class LookupPool: Sendable {
    struct Job {
        var name: String
        var deadline: Instant
        var box: AnswerBox
    }

    private struct State {
        var queue: [Job] = []
        var shutdown = false
    }

    private let state = Mutex<State>(State())
    private let available = DispatchSemaphore(value: 0)
    private let pendingLimit: Int
    private let threads: Int

    init(pendingLimit: Int, threads: Int) {
        self.pendingLimit = pendingLimit
        self.threads = threads
    }

    func submit(_ job: Job) -> Bool {
        let accepted = state.withLock { state -> Bool in
            guard !state.shutdown, state.queue.count < pendingLimit else { return false }
            state.queue.append(job)
            return true
        }
        if accepted { available.signal() }
        return accepted
    }

    func take() -> Job? {
        while true {
            available.wait()
            let taken = state.withLock { state -> (Job?, Bool) in
                if !state.queue.isEmpty { return (state.queue.removeFirst(), false) }
                return (nil, state.shutdown)
            }
            if let job = taken.0 { return job }
            if taken.1 { return nil }
        }
    }

    func shutdown() {
        state.withLock { $0.shutdown = true }
        for _ in 0..<threads { available.signal() }
    }
}

/// Resumes its caller exactly once: with the lookup's answer, or timed out on the caller's clock.
private final class AnswerBox: Sendable {
    private struct State {
        var continuation: CheckedContinuation<LookupOutcome, Never>?
        var timer: Task<Void, Never>?
    }

    private let state: Mutex<State>

    init(_ continuation: CheckedContinuation<LookupOutcome, Never>) {
        state = Mutex(State(continuation: continuation))
    }

    func deliver(_ outcome: LookupOutcome) {
        let taken = state.withLock {
            state -> (CheckedContinuation<LookupOutcome, Never>?, Task<Void, Never>?) in
            let taken = (state.continuation, state.timer)
            state.continuation = nil
            state.timer = nil
            return taken
        }
        taken.0?.resume(returning: outcome)
        taken.1?.cancel()
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let done = state.withLock { state -> Bool in
            if state.continuation == nil { return true }
            state.timer = timer
            return false
        }
        if done { timer.cancel() }
    }
}
