import CoralCore
import CoralTestSupport
import Testing

@Suite struct NamesTests {
    private static let address = IPAddress("198.51.100.44")!
    private static let other = IPAddress("198.51.100.45")!

    private static func query(
        _ address: IPAddress = address, shown: [String] = [], policy: [String] = [], rules: [String] = []
    ) -> NameQuery? {
        Names.query(
            address: address, shownNames: shown, policyNames: policy,
            rules: rules.enumerated().map { index, host in
                LuLuRule(
                    uuid: "r\(index)", key: "tool", path: "/opt/tool", name: "tool", host: host, port: "443",
                    action: .allow)
            }, key: "tool")
    }

    private static func result(
        _ names: [String], _ answers: [String: [IPAddress]], failing: Int = 0
    ) async -> NameResult {
        let clock = FakeClock()
        let resolver = FakeNameResolver(clock: clock)
        resolver.state.update { $0 = answers }
        if failing > 0 { resolver.faults.set(.fail("broken"), on: .lookUp, times: failing) }
        return await Names.resolve(query(policy: names)!, with: resolver, clock: clock)
    }

    /// Starts a round whose gated candidates do not answer, runs the clock to the round's end and
    /// returns the result. The gated answers are released by the caller afterwards.
    private func gatedResult(
        _ resolver: GatedResolver, names: [String], clock: FakeClock
    ) async -> NameResult {
        let task = Task { await Names.resolve(Self.query(policy: names)!, with: resolver, clock: clock) }
        while resolver.started.value < names.count { await Task.yield() }
        clock.advance(by: .seconds(2))
        return await task.value
    }

    @Test("C12.1: the only name with the address is recovered")
    func recovered() async {
        let result = await Self.result(
            ["a.example.com", "b.example.com"],
            ["a.example.com": [Self.address], "b.example.com": [Self.other]])
        #expect(result == .recovered(NameCandidate(name: "a.example.com", sources: [.policy])))
    }

    @Test("C12.2: a match is not certain while another lookup failed")
    func unfinished() async {
        let answers = ["a.example.com": [Self.address], "b.example.com": [Self.other]]
        #expect(await Self.result(["a.example.com", "b.example.com"], answers, failing: 1) == .bare)
        #expect(await Self.result(["a.example.com", "gone.example.com"], answers) == .bare)
    }

    @Test("C12.3: no answer with the address")
    func nothing() async {
        #expect(await Self.result(["gone.example.com"], [:]) == .bare)
        #expect(await Self.result(["b.example.com"], ["b.example.com": [Self.other]]) == .bare)
    }

    @Test("C12.4: two matches are both kept, also when a third fails")
    func several() async {
        let result = await Self.result(
            ["a.example.com", "b.example.com", "gone.example.com"],
            ["a.example.com": [Self.address], "b.example.com": [Self.address]])
        #expect(
            result
                == .several([
                    NameCandidate(name: "a.example.com", sources: [.policy]),
                    NameCandidate(name: "b.example.com", sources: [.policy]),
                ]))
    }

    @Test(
        "C12.2, C12.9: a candidate slower than the round makes a match uncertain, and its late answer is dropped",
        .timeLimit(.minutes(1)))
    func slowCandidate() async {
        let clock = FakeClock()
        let resolver = GatedResolver(
            answers: [
                "a.example.com": [Self.address], "b.example.com": [Self.address],
            ], gated: ["b.example.com"])
        let result = await gatedResult(
            resolver, names: ["a.example.com", "b.example.com"], clock: clock)
        resolver.release()
        #expect(result == .bare)
    }

    @Test("C12.17: hanging lookups do not delay the caller past the round", .timeLimit(.minutes(1)))
    func hanging() async {
        let clock = FakeClock()
        let resolver = GatedResolver(
            answers: ["a.example.com": [Self.address], "b.example.com": [Self.address]],
            gated: ["a.example.com", "b.example.com"])
        let result = await gatedResult(
            resolver, names: ["a.example.com", "b.example.com"], clock: clock)
        resolver.release()
        #expect(result == .bare)
    }

    @Test(
        "C12.6: excluded addresses are never looked up",
        arguments: [
            "10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "127.0.0.1", "169.254.1.1",
            "100.64.0.1", "100.127.0.1", "224.0.0.1", "0.0.0.0", "::", "::1", "fe80::1", "febf::1",
            "fec0::1", "fd00::1",
            "fc00::1", "ff02::1", "::ffff:10.0.0.1", "::ffff:8.8.8.8", "8.8.8.8", "149.112.112.112",
            "2606:4700:4700::1111",
            "2a10:50c0::fffd",
        ])
    func excluded(text: String) {
        #expect(Self.query(IPAddress(text)!, policy: ["a.example.com"]) == nil)
    }

    @Test(arguments: ["172.15.0.1", "172.32.0.1", "100.128.0.1", "198.51.100.44", "2001:db8::1", "fe7f::1"])
    func notExcluded(text: String) {
        #expect(Self.query(IPAddress(text)!, policy: ["a.example.com"]) != nil)
    }

    @Test(
        "C12.7: spellings of one address match",
        arguments: [
            ("2001:db8::1", "2001:DB8:0:0:0:0:0:1"), ("198.51.100.44", "::ffff:198.51.100.44"),
        ])
    func spellings(shown: String, answered: String) async {
        let clock = FakeClock()
        let resolver = FakeNameResolver(clock: clock)
        resolver.state.update { $0 = ["a.example.com": [IPAddress(answered)!]] }
        let query = Self.query(IPAddress(shown)!, policy: ["a.example.com"])!
        #expect(
            await Names.resolve(query, with: resolver, clock: clock)
                == .recovered(NameCandidate(name: "a.example.com", sources: [.policy])))
    }

    @Test("C12.8: answers and failures are reused for 60 seconds, timeouts never")
    func cache() async {
        let clock = FakeClock()
        let resolver = FakeNameResolver(clock: clock)
        let cached = CachedResolver(resolver, clock: clock)
        _ = await cached.addresses(of: "a.example.com", within: .seconds(2))
        clock.advance(by: .seconds(59))
        _ = await cached.addresses(of: "a.example.com", within: .seconds(2))
        #expect(resolver.faults.count(of: .lookUp) == 1)
        clock.advance(by: .seconds(1))
        _ = await cached.addresses(of: "a.example.com", within: .seconds(2))
        #expect(resolver.faults.count(of: .lookUp) == 2)

        let slow = SilentResolver()
        let uncached = CachedResolver(slow, clock: clock)
        _ = await uncached.addresses(of: "a.example.com", within: .seconds(2))
        _ = await uncached.addresses(of: "a.example.com", within: .seconds(2))
        #expect(slow.calls.value == 2)
    }

    @Test("C12.10, C12.11: one name from all three sources is one candidate")
    func sources() {
        let query = Self.query(
            shown: ["A.Example.com."], policy: [" a.example.com "], rules: ["a.example.com"])
        #expect(
            query?.candidates == [
                NameCandidate(name: "a.example.com", sources: [.shownByLuLu, .policy, .luluRule])
            ])
    }

    @Test func rulesOfOtherProgramsAreNoSource() {
        let rule = LuLuRule(
            uuid: "r", key: "other", path: "/opt/other", name: "other", host: "a.example.com", port: "443",
            action: .allow)
        #expect(
            Names.query(address: Self.address, shownNames: [], policyNames: [], rules: [rule], key: "tool")
                == nil)
    }

    @Test(
        "C12.13: invalid names are never looked up",
        arguments: [
            "localhost", "x.local", "-a.example", "a-.example", "192.0.2.1", "2001:db8::1", "*",
            "*.example.com", "a..example", "a.example.com..", "", "a b.example", "\u{212A}.example",
        ])
    func invalid(name: String) {
        #expect(Self.query(policy: [name]) == nil)
    }
}

/// Answers at once except for the gated names, which answer only when released. Their answers
/// therefore arrive after any round that the test has already let end.
private final class GatedResolver: NameResolver {
    private let answers: [String: [IPAddress]]
    private let gated: Set<String>
    private let waiters = Locked<[CheckedContinuation<Void, Never>]>([])
    let started = Locked(0)

    init(answers: [String: [IPAddress]], gated: Set<String>) {
        self.answers = answers
        self.gated = gated
    }

    func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        started.update { $0 += 1 }
        if gated.contains(name) {
            await withCheckedContinuation { continuation in
                waiters.update { $0.append(continuation) }
            }
        }
        return answers[name].map(LookupOutcome.addresses) ?? .failed("no such name")
    }

    func release() {
        let waiting = waiters.update { waiters in
            let waiting = waiters
            waiters = []
            return waiting
        }
        for waiter in waiting { waiter.resume() }
    }
}

private final class SilentResolver: NameResolver {
    let calls = Locked(0)

    func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        calls.update { $0 += 1 }
        return .timedOut
    }
}
