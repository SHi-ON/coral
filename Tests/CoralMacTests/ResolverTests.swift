import CoralCore
import CoralTestSupport
import Darwin
import Foundation
import Synchronization
import Testing

@testable import CoralMac

private let target = IPAddress("192.0.2.1")!

/// A lookup that hangs until released. Names it started are recorded in order.
private final class GatedLookup: Sendable {
    private struct State {
        var startedNames: [String] = []
        var open = false
        var semaphores: [DispatchSemaphore] = []
        var observers: [(Int, CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex<State>(State())

    var startedNames: [String] { state.withLock { $0.startedNames } }

    func lookup(_ name: String) -> LookupOutcome {
        let semaphore = DispatchSemaphore(value: 0)
        let (ready, open) = state.withLock { state -> ([CheckedContinuation<Void, Never>], Bool) in
            state.startedNames.append(name)
            if !state.open { state.semaphores.append(semaphore) }
            let ready = state.observers.filter { $0.0 <= state.startedNames.count }.map(\.1)
            state.observers.removeAll { $0.0 <= state.startedNames.count }
            return (ready, state.open)
        }
        for continuation in ready { continuation.resume() }
        if !open { semaphore.wait() }
        return .addresses([target])
    }

    func release() {
        let semaphores = state.withLock { state -> [DispatchSemaphore] in
            state.open = true
            let semaphores = state.semaphores
            state.semaphores = []
            return semaphores
        }
        for semaphore in semaphores { semaphore.signal() }
    }

    func waitUntilStarted(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.startedNames.count >= count { return true }
                state.observers.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

@Suite struct ResolverTests {
    @Test("Answers and failures come from the lookup")
    func answers() async {
        let clock = FakeClock()
        let answers: [String: LookupOutcome] = [
            "good.example": .addresses([target]),
            "bad.example": .failed("no such name"),
        ]
        let resolver = SystemNameResolver(lookup: { answers[$0] ?? .failed("missing") }, clock: clock)
        #expect(await resolver.addresses(of: "good.example", within: .seconds(2)) == .addresses([target]))
        #expect(await resolver.addresses(of: "bad.example", within: .seconds(2)) == .failed("no such name"))
        #expect(await resolver.addresses(of: "other.example", within: .seconds(2)) == .failed("missing"))
    }

    @Test("An empty name fails and a zero limit times out, without a lookup")
    func noLookup() async {
        let clock = FakeClock()
        let calls = Locked(0)
        let resolver = SystemNameResolver(
            lookup: { _ in
                calls.update { $0 += 1 }
                return .addresses([target])
            }, clock: clock)
        #expect(await resolver.addresses(of: "", within: .seconds(2)) == .failed("empty name"))
        #expect(await resolver.addresses(of: "good.example", within: .zero) == .timedOut)
        #expect(calls.value == 0)
    }

    @Test("A hanging lookup times out at the limit and its late answer is dropped", .timeLimit(.minutes(1)))
    func hangingTimesOut() async {
        let clock = FakeClock()
        let gate = GatedLookup()
        let resolver = SystemNameResolver(lookup: gate.lookup, clock: clock)
        let call = Task { await resolver.addresses(of: "slow.example", within: .seconds(2)) }
        await gate.waitUntilStarted(1)
        await clock.waitForSleepers(1)
        clock.advance(by: .seconds(2))
        #expect(await call.value == .timedOut)

        gate.release()
        #expect(await resolver.addresses(of: "next.example", within: .seconds(2)) == .addresses([target]))
        #expect(gate.startedNames == ["slow.example", "next.example"])
    }

    @Test("At most eight lookups run; queued ones expire without starting", .timeLimit(.minutes(1)))
    func eightThreads() async {
        let clock = FakeClock()
        let gate = GatedLookup()
        let resolver = SystemNameResolver(lookup: gate.lookup, clock: clock)
        let running = (0..<8).map { index in
            Task { await resolver.addresses(of: "hang\(index).example", within: .seconds(2)) }
        }
        await gate.waitUntilStarted(8)
        let queued = Task { await resolver.addresses(of: "queued.example", within: .seconds(2)) }
        await clock.waitForSleepers(9)
        clock.advance(by: .seconds(2))
        for call in running { #expect(await call.value == .timedOut) }
        #expect(await queued.value == .timedOut)
        #expect(gate.startedNames.count == 8)

        gate.release()
        #expect(await resolver.addresses(of: "final.example", within: .seconds(2)) == .addresses([target]))
        #expect(!gate.startedNames.contains("queued.example"))
        #expect(gate.startedNames.last == "final.example")
    }

    @Test("Calls beyond the pending places time out at once instead of piling up", .timeLimit(.minutes(1)))
    func pendingLimit() async {
        let clock = FakeClock()
        let gate = GatedLookup()
        let resolver = SystemNameResolver(lookup: gate.lookup, clock: clock)
        let running = (0..<8).map { index in
            Task { await resolver.addresses(of: "hang\(index).example", within: .seconds(2)) }
        }
        await gate.waitUntilStarted(8)
        let queued = (0..<16).map { index in
            Task { await resolver.addresses(of: "wait\(index).example", within: .seconds(2)) }
        }
        await clock.waitForSleepers(24)
        #expect(await resolver.addresses(of: "extra.example", within: .seconds(2)) == .timedOut)
        #expect(gate.startedNames.count == 8)

        clock.advance(by: .seconds(2))
        for call in running + queued { #expect(await call.value == .timedOut) }

        gate.release()
        // The expired queued jobs still hold their pending places until a
        // worker takes each one, so this first submission can still be
        // refused at once. A refused attempt never starts a lookup, so
        // submit again until one is accepted; the workers drain the
        // expired jobs without any clock advance.
        var final = LookupOutcome.timedOut
        while final == .timedOut {
            final = await resolver.addresses(of: "final.example", within: .seconds(2))
            if final == .timedOut { await Task.yield() }
        }
        #expect(final == .addresses([target]))
        #expect(gate.startedNames.count == 9)
        #expect(!gate.startedNames.contains("extra.example"))
        #expect(!gate.startedNames.contains { $0.hasPrefix("wait") })
    }

    @Test("Names drops the late answer of a hanging lookup", .timeLimit(.minutes(1)))
    func namesRound() async {
        let clock = FakeClock()
        let gate = GatedLookup()
        let resolver = SystemNameResolver(
            lookup: { name in
                name == "good.example" ? .addresses([target]) : gate.lookup(name)
            }, clock: clock)
        let query = NameQuery(
            address: target,
            candidates: [
                NameCandidate(name: "good.example", sources: [.policy]),
                NameCandidate(name: "slow.example", sources: [.policy]),
            ])
        let round = Task { await Names.resolve(query, with: resolver, clock: clock) }
        await gate.waitUntilStarted(1)
        await clock.waitForSleepers(2)
        clock.advance(by: .seconds(2))
        #expect(await round.value == .bare)
        gate.release()
    }

    @Test("A result list becomes addresses, duplicates dropped")
    func outcomeFromList() {
        let chain = FakeAddrInfo(entries: [
            (AF_INET, "192.0.2.1"), (AF_INET6, "2001:db8::1"), (AF_INET, "192.0.2.1"),
        ])
        #expect(
            SystemNameResolver.outcome(from: chain.head)
                == .addresses([IPAddress("192.0.2.1")!, IPAddress("2001:db8::1")!]))
        #expect(SystemNameResolver.outcome(from: nil) == .failed("no addresses"))
    }
}

/// A fabricated `addrinfo` chain, freed when the test value goes away.
private final class FakeAddrInfo {
    let head: UnsafeMutablePointer<addrinfo>

    init(entries: [(Int32, String)]) {
        var nodes: [UnsafeMutablePointer<addrinfo>] = []
        for (family, text) in entries {
            let info = UnsafeMutablePointer<addrinfo>.allocate(capacity: 1)
            info.initialize(repeating: addrinfo(), count: 1)
            if family == AF_INET {
                var sin = sockaddr_in()
                sin.sin_family = UInt8(AF_INET)
                _ = inet_pton(AF_INET, text, &sin.sin_addr)
                let pointer = UnsafeMutablePointer<sockaddr_in>.allocate(capacity: 1)
                pointer.initialize(repeating: sin, count: 1)
                info.pointee.ai_addr = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: sockaddr.self)
            } else {
                var sin = sockaddr_in6()
                sin.sin6_family = UInt8(AF_INET6)
                _ = inet_pton(AF_INET6, text, &sin.sin6_addr)
                let pointer = UnsafeMutablePointer<sockaddr_in6>.allocate(capacity: 1)
                pointer.initialize(repeating: sin, count: 1)
                info.pointee.ai_addr = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: sockaddr.self)
            }
            info.pointee.ai_family = family
            nodes.append(info)
        }
        for index in nodes.indices {
            nodes[index].pointee.ai_next = index + 1 < nodes.count ? nodes[index + 1] : nil
        }
        head = nodes[0]
    }

    deinit {
        var current: UnsafeMutablePointer<addrinfo>? = head
        while let pointer = current {
            current = pointer.pointee.ai_next
            if let address = pointer.pointee.ai_addr {
                UnsafeMutableRawPointer(address).deallocate()
            }
            pointer.deallocate()
        }
    }
}
