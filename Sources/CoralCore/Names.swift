import Foundation
import Synchronization

/// Names for an alert that shows a bare address. Program arguments are never a source, because the program
/// chooses them.
public enum Names {
    /// What has to be looked up; nil if the address is never looked up or there is no valid candidate.
    /// `policyNames` are the hosts of the policy's entries, `rules` LuLu's rules of any program.
    public static func query(
        address: IPAddress, shownNames: [String], policyNames: [String], rules: [LuLuRule], key: String
    ) -> NameQuery? {
        guard !isExcluded(address) else { return nil }
        var candidates: [NameCandidate] = []
        var positions: [String: Int] = [:]
        func add(_ text: String, from source: NameSource) {
            guard let name = validName(text) else { return }
            if let position = positions[name] {
                if !candidates[position].sources.contains(source) {
                    candidates[position].sources.append(source)
                }
            } else {
                positions[name] = candidates.count
                candidates.append(NameCandidate(name: name, sources: [source]))
            }
        }
        for name in shownNames { add(name, from: .shownByLuLu) }
        for name in policyNames { add(name, from: .policy) }
        for rule in rules where rule.key == key { add(rule.host, from: .luluRule) }
        return candidates.isEmpty ? nil : NameQuery(address: address, candidates: candidates)
    }

    /// One round: every candidate is asked once, with the same limit. Answers after the round are
    /// dropped as timed out, even from a resolver that answers late. A single match counts only if
    /// every candidate was looked up.
    public static func resolve(
        _ query: NameQuery, with resolver: some NameResolver, clock: some MonotonicClock,
        round: Duration = .seconds(2)
    ) async -> NameResult {
        let outcomes = await collect(query, resolver: resolver, clock: clock, round: round)
        var matches: [NameCandidate] = []
        var unfinished = false
        for (candidate, outcome) in zip(query.candidates, outcomes) {
            switch outcome {
            case .addresses(let addresses):
                if addresses.contains(query.address) { matches.append(candidate) }
            case .failed, .timedOut: unfinished = true
            }
        }
        if matches.count > 1 { return .several(matches) }
        guard let match = matches.first, !unfinished else { return .bare }
        return .recovered(match)
    }

    /// Asks every candidate once, in parallel, and finishes when all have answered or the round is
    /// over. A candidate without an answer by then counts as timed out.
    private static func collect(
        _ query: NameQuery, resolver: some NameResolver, clock: some MonotonicClock, round: Duration
    ) async -> [LookupOutcome] {
        guard !query.candidates.isEmpty else { return [] }
        let deadline = clock.now.advanced(by: round)
        return await withCheckedContinuation { continuation in
            let box = RoundBox(count: query.candidates.count, continuation: continuation)
            for (index, candidate) in query.candidates.enumerated() {
                Task { box.finish(index, await resolver.addresses(of: candidate.name, within: round)) }
            }
            box.setTimer(
                Task {
                    try? await clock.sleep(until: deadline)
                    box.finishAll()
                })
        }
    }

    /// Collects one round's answers and resumes its caller exactly once: when the last answer
    /// arrives, or at the deadline with the missing ones timed out.
    private final class RoundBox: Sendable {
        private struct State {
            var outcomes: [LookupOutcome?]
            var remaining: Int
            var resumed = false
            var timer: Task<Void, Never>?
        }

        private let state: Mutex<State>
        private let continuation: CheckedContinuation<[LookupOutcome], Never>

        init(count: Int, continuation: CheckedContinuation<[LookupOutcome], Never>) {
            state = Mutex(State(outcomes: Array(repeating: nil, count: count), remaining: count))
            self.continuation = continuation
        }

        func setTimer(_ timer: Task<Void, Never>) {
            let resumed = state.withLock { state in
                state.timer = timer
                return state.resumed
            }
            if resumed { timer.cancel() }
        }

        func finish(_ index: Int, _ outcome: LookupOutcome) {
            let done = state.withLock { state -> [LookupOutcome]? in
                guard !state.resumed else { return nil }
                state.outcomes[index] = outcome
                state.remaining -= 1
                guard state.remaining == 0 else { return nil }
                state.resumed = true
                return state.outcomes.map { $0 ?? .timedOut }
            }
            guard let done else { return }
            state.withLock { $0.timer }?.cancel()
            continuation.resume(returning: done)
        }

        func finishAll() {
            let done = state.withLock { state -> [LookupOutcome]? in
                guard !state.resumed else { return nil }
                state.resumed = true
                return state.outcomes.map { $0 ?? .timedOut }
            }
            if let done { continuation.resume(returning: done) }
        }
    }

    /// Local, multicast and shared ranges, and public resolvers, which many names point to on purpose.
    public static func isExcluded(_ address: IPAddress) -> Bool {
        let bytes = address.bytes
        if publicResolvers.contains(address) { return true }
        if address.isIPv4 {
            return switch (bytes[0], bytes[1]) {
            case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31), (100, 64...127), (224...239, _):
                true
            default: bytes.allSatisfy { $0 == 0 }
            }
        }
        // `::` and `::1`, then fe80::/10, fec0::/10, fc00::/7 and ff00::/8.
        if bytes[..<15].allSatisfy({ $0 == 0 }), bytes[15] <= 1 { return true }
        return bytes[0] == 0xff || bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] >= 0x80)
    }

    private static let publicResolvers: Set<IPAddress> = Set(
        [
            "1.0.0.1", "1.1.1.1", "8.8.4.4", "8.8.8.8", "8.20.247.20", "8.26.56.26", "9.9.9.9", "9.9.9.10",
            "64.6.64.6", "64.6.65.6", "77.88.8.1", "77.88.8.8", "94.140.14.14", "94.140.14.15",
            "94.140.15.15", "94.140.15.16", "114.114.114.114", "114.114.115.115", "149.112.112.112",
            "180.76.76.76", "199.58.157.240", "208.67.220.220", "208.67.222.222", "223.5.5.5", "223.6.6.6",
            "2001:4860:4860::8888", "2001:4860:4860::8844", "2606:4700:4700::1111", "2606:4700:4700::1001",
            "2620:fe::fe", "2620:fe::9", "2620:119:35::35", "2620:119:35::36", "2a10:50c0::fffc",
            "2a10:50c0::fffd",
        ].compactMap { IPAddress($0) })

    /// The form in which a candidate is looked up, or nil for text that is not a public host name.
    private static func validName(_ text: String) -> String? {
        // Checked before lowercasing, which turns some other letters into ASCII ones.
        guard text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if name.hasSuffix(".") { name.removeLast() }
        guard name != "localhost", !name.hasSuffix(".local"), IPAddress(name) == nil,
            name.utf8.allSatisfy({ byte in
                (97...122).contains(byte) || (48...57).contains(byte) || byte == UInt8(ascii: "-")
                    || byte == UInt8(ascii: "_") || byte == UInt8(ascii: ".")
            }),
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                !label.isEmpty && !label.hasPrefix("-") && !label.hasSuffix("-")
            })
        else { return nil }
        return name
    }
}

/// Keeps answers and failures for 60 seconds, so that repeated alerts do not repeat lookups. Timeouts are
/// not kept.
public actor CachedResolver: NameResolver {
    private let resolver: any NameResolver
    private let clock: any MonotonicClock
    private var answers: [String: (outcome: LookupOutcome, expires: Instant)] = [:]

    public init(_ resolver: any NameResolver, clock: any MonotonicClock) {
        self.resolver = resolver
        self.clock = clock
    }

    public func addresses(of name: String, within limit: Duration) async -> LookupOutcome {
        if let answer = answers[name], clock.now < answer.expires { return answer.outcome }
        let outcome = await resolver.addresses(of: name, within: limit)
        if outcome != .timedOut {
            let now = clock.now
            answers = answers.filter { now < $0.value.expires }
            answers[name] = (outcome, now.advanced(by: .seconds(60)))
        }
        return outcome
    }
}
