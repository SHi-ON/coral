import Foundation

/// The one press that is written down before `AXPress` and not yet settled.
public struct PressIntent: Hashable, Sendable, Codable {
    public var operation: String
    public var lulu: ProcessIdentity
    public var fingerprint: String
    /// nil when closing an ended program's alert.
    public var program: Program?
    public var path: String
    public var endpoint: Endpoint
    public var action: RuleAction
    public var duration: RuleDuration
    public var time: Date
    /// LuLu's rule ids before the press.
    public var ruleIDsBefore: [String]
    public var ledgerID: Int64?

    public init(
        operation: String, lulu: ProcessIdentity, fingerprint: String, program: Program?, path: String,
        endpoint: Endpoint, action: RuleAction, duration: RuleDuration, time: Date, ruleIDsBefore: [String],
        ledgerID: Int64? = nil
    ) {
        self.operation = operation
        self.lulu = lulu
        self.fingerprint = fingerprint
        self.program = program
        self.path = path
        self.endpoint = endpoint
        self.action = action
        self.duration = duration
        self.time = time
        self.ruleIDsBefore = ruleIDsBefore
        self.ledgerID = ledgerID
    }
}

/// After an unproven close: a new Block rule for `path` until `until` stops Coral, also across a restart.
public struct Watch: Hashable, Sendable, Codable {
    public var operation: String
    public var path: String
    public var ruleIDsBefore: [String]
    public var until: Date

    public init(operation: String, path: String, ruleIDsBefore: [String], until: Date) {
        self.operation = operation
        self.path = path
        self.ruleIDsBefore = ruleIDsBefore
        self.until = until
    }
}

/// An alert that was pressed and is not proven gone. It is never pressed again.
public struct PressedMark: Hashable, Sendable, Codable {
    public var lulu: ProcessIdentity
    public var fingerprint: String

    public init(lulu: ProcessIdentity, fingerprint: String) {
        self.lulu = lulu
        self.fingerprint = fingerprint
    }
}

/// The content of `press-journal.json`.
public struct JournalState: Hashable, Sendable, Codable {
    public var intent: PressIntent?
    public var watches: [Watch]
    /// Identical twins give identical marks. If it is unclear which of them was pressed, none is pressed.
    public var pressed: [PressedMark]

    public init(intent: PressIntent? = nil, watches: [Watch] = [], pressed: [PressedMark] = []) {
        self.intent = intent
        self.watches = watches
        self.pressed = pressed
    }
}

/// The content of `listen-stopped.json`.
public struct StopRecord: Hashable, Sendable, Codable {
    public var reason: String
    public var at: Date
    public var pid: Int32

    public init(reason: String, at: Date, pid: Int32) {
        self.reason = reason
        self.at = at
        self.pid = pid
    }
}
