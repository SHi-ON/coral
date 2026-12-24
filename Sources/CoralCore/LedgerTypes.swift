import Foundation

/// The five fields that make one ledger entry.
public struct ConnectionKey: Hashable, Sendable {
    public var key, path: String
    public var signer: Signer
    public var host, port: String

    /// `host` is stored in `normalizedHost` form.
    public init(key: String, path: String, signer: Signer, host: String, port: String) {
        self.key = key
        self.path = path
        self.signer = signer
        self.host = normalizedHost(host)
        self.port = port
    }

    public init(_ rule: LuLuRule) {
        self.init(key: rule.key, path: rule.path, signer: rule.signer, host: rule.host, port: rule.port)
    }
}

public struct LedgerEntry: Hashable, Sendable {
    public var id: Int64
    public var rule: LuLuRule
    public var decision: Decision
    public var decided, lastTried: Date
    public var applied: Bool

    public init(
        id: Int64, rule: LuLuRule, decision: Decision, decided: Date, lastTried: Date, applied: Bool
    ) {
        self.id = id
        self.rule = rule
        self.decision = decision
        self.decided = decided
        self.lastTried = lastTried
        self.applied = applied
    }
}

public struct LedgerHistory: Hashable, Sendable {
    public var decided: Date
    public var decision: Decision
    public var applied: Bool

    public init(decided: Date, decision: Decision, applied: Bool) {
        self.decided = decided
        self.decision = decision
        self.applied = applied
    }
}

/// What is read inside the transaction that holds off the commands during the last part of a press.
public struct LockedLedger: Hashable, Sendable {
    public var isOn: Bool
    public var ownerChoices: [OwnerChoice]

    public init(isOn: Bool, ownerChoices: [OwnerChoice]) {
        self.isOn = isOn
        self.ownerChoices = ownerChoices
    }
}
