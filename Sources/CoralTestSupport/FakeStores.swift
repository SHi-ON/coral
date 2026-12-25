import CoralCore
import Foundation

/// An in-memory ledger with the rules of the real one that callers can see.
public final class FakeLedgerStore: LedgerStore, Sendable {
    public enum Call: Hashable, Sendable { case read, write, revision, pressLock }

    public struct State: Sendable {
        public var on = false
        public var switchedOn = 0
        public var entries: [LedgerEntry] = []
        public var history: [Int64: [LedgerHistory]] = [:]
        public var coralRules: Set<String> = []
        public var revision: Int64 = 0
        /// Another writer holds the database.
        public var busy = false
    }

    public let faults: Faults<Call>
    public let state = Locked(State())

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func isOn() throws -> Bool {
        try faults.check(.read)
        return state.value.on
    }

    public func setOn(_ on: Bool) throws {
        try faults.check(.write)
        state.update {
            $0.on = on
            if on { $0.switchedOn += 1 }
        }
    }

    public func timesSwitchedOn() throws -> Int {
        try faults.check(.read)
        return state.value.switchedOn
    }

    public func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64 {
        try faults.check(.write)
        let connection = ConnectionKey(rule)
        return state.update { state in
            guard let index = state.entries.firstIndex(where: { ConnectionKey($0.rule) == connection }) else {
                let id = Int64(state.entries.count + 1)
                state.entries.append(
                    LedgerEntry(
                        id: id, rule: rule, decision: decision, decided: date, lastTried: date,
                        applied: false))
                state.history[id] = [LedgerHistory(decided: date, decision: decision, applied: false)]
                return id
            }
            var entry = state.entries[index]
            let old = entry
            if !old.rule.uuid.isEmpty, old.rule.uuid != rule.uuid, old.decision.source != .owner,
                old.applied || state.history[old.id, default: []].contains(where: \.applied)
            {
                state.coralRules.insert(old.rule.uuid)
            }
            if entry.decision.source != .owner || decision.source == .owner { entry.decision = decision }
            if entry.rule.uuid != rule.uuid { entry.applied = false }
            if entry.decision != old.decision { entry.decided = date }
            entry.rule = rule
            entry.lastTried = date
            state.entries[index] = entry
            if entry.decision != old.decision || entry.applied != old.applied {
                state.history[entry.id, default: []].append(
                    LedgerHistory(decided: date, decision: entry.decision, applied: entry.applied))
            }
            return entry.id
        }
    }

    public func markApplied(_ id: Int64, savedRuleID: String?) throws {
        try update(id) {
            $0.applied = true
            if let savedRuleID { $0.rule.uuid = savedRuleID }
        }
    }

    public func entry(_ id: Int64) throws -> LedgerEntry? {
        try faults.check(.read)
        return state.value.entries.first { $0.id == id }
    }

    public func entry(for connection: ConnectionKey) throws -> LedgerEntry? {
        try faults.check(.read)
        return state.value.entries.first { ConnectionKey($0.rule) == connection }
    }

    public func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry] {
        try faults.check(.read)
        let matching = state.value.entries.filter { verdict == nil || $0.decision.verdict == verdict }
        return Array(matching.sorted { ($0.decided, $0.id) > ($1.decided, $1.id) }.prefix(limit))
    }

    public func history(_ id: Int64) throws -> [LedgerHistory] {
        try faults.check(.read)
        return state.value.history[id] ?? []
    }

    public func ownerChoices() throws -> [OwnerChoice] {
        try faults.check(.read)
        return Self.choices(state.value)
    }

    public func coralRuleIDs() throws -> Set<String> {
        try faults.check(.read)
        let state = state.value
        return state.coralRules.union(
            state.entries.filter { entry in
                entry.decision.source != .owner
                    && (entry.applied || state.history[entry.id, default: []].contains(where: \.applied))
            }.map(\.rule.uuid))
    }

    public func addCoralRule(_ ruleID: String, entry: Int64?, at date: Date) throws {
        try faults.check(.write)
        state.update { _ = $0.coralRules.insert(ruleID) }
    }

    public func removeOwnerDecision(_ id: Int64) throws {
        try update(id) {
            if $0.decision.source == .owner {
                $0.decision = Decision(verdict: .leave, source: .fallback, reason: "owner decision removed")
            }
        }
    }

    public func revision() throws -> Int64 {
        try faults.check(.revision)
        return state.value.revision
    }

    public func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value? {
        try faults.check(.pressLock)
        let state = state.value
        if state.busy { return nil }
        return try body(LockedLedger(isOn: state.on, ownerChoices: Self.choices(state)))
    }

    private func update(_ id: Int64, _ change: (inout LedgerEntry) -> Void) throws {
        try faults.check(.write)
        try state.update { state in
            guard let index = state.entries.firstIndex(where: { $0.id == id }) else {
                throw InjectedFault(message: "no ledger entry with id \(id)")
            }
            change(&state.entries[index])
        }
    }

    private static func choices(_ state: State) -> [OwnerChoice] {
        state.entries.compactMap { entry in
            guard entry.decision.source == .owner,
                let action = RuleAction(rawValue: entry.decision.verdict.rawValue)
            else { return nil }
            return OwnerChoice(
                key: entry.rule.key, path: entry.rule.path, host: entry.rule.host, port: entry.rule.port,
                action: action, expiration: entry.rule.expiration)
        }
    }
}

public final class FakeJournal: Journal, Sendable {
    public enum Call: Hashable, Sendable { case load, save, readStop, writeStop }

    public struct State: Sendable {
        public var journal = JournalState()
        public var stop: StopRecord?
    }

    public let faults: Faults<Call>
    public let state = Locked(State())

    public init(clock: FakeClock) { faults = Faults(clock: clock) }

    public func load() throws -> JournalState {
        try faults.check(.load)
        return state.value.journal
    }

    public func save(_ journal: JournalState) throws {
        try faults.check(.save)
        state.update { $0.journal = journal }
    }

    public func stopRecord() throws -> StopRecord? {
        try faults.check(.readStop)
        return state.value.stop
    }

    public func saveStop(_ record: StopRecord) throws {
        try faults.check(.writeStop)
        state.update { $0.stop = record }
    }

    public func removeStop() throws {
        try faults.check(.writeStop)
        state.update { $0.stop = nil }
    }
}
