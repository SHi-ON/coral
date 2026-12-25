/// Why an alert is left for the owner.
public enum LeftReason: Hashable, Sendable {
    /// Policy or judge is unsure, or the policy says leave.
    case decided(String)
    case switchedOff
    /// The endpoint has neither a name nor an address.
    case noEndpoint
    case ownerRule(String)
    /// Another process than the one first seen. Never reopened.
    case processChanged
    /// After a restart an identical pressed alert cannot be told from this one.
    case unclearTwin
}

public enum RecordOutcome: Hashable, Sendable {
    /// Only after a confirmed press.
    case pressed(RuleAction)
    /// Switched off: what Coral would have pressed.
    case wouldPress(RuleAction)
    case left(LeftReason)
    case closedEnded
    /// Sent and not provable, for a running or an ended program.
    case unconfirmed(String)
    case conflict(String)
    case closedBeforeAnswered
}

/// One line of the decision log. `Listener` adds the wall time.
public struct AlertRecord: Hashable, Sendable {
    public var alert: AlertID
    /// As the alert showed them.
    public var name, endpoint: String
    public var outcome: RecordOutcome
    public var snapshot: AlertSnapshot?
    public var program: Program?
    public var decision: Decision?
    public var operation: String?
    public var ledgerID: Int64?
    public var savedRuleID: String?
    /// The rule to keep as Coral's own for good.
    public var causedRuleID: String?

    public init(
        alert: AlertID, name: String, endpoint: String, outcome: RecordOutcome,
        snapshot: AlertSnapshot? = nil, program: Program? = nil, decision: Decision? = nil,
        operation: String? = nil, ledgerID: Int64? = nil, savedRuleID: String? = nil,
        causedRuleID: String? = nil
    ) {
        self.alert = alert
        self.name = name
        self.endpoint = endpoint
        self.outcome = outcome
        self.snapshot = snapshot
        self.program = program
        self.decision = decision
        self.operation = operation
        self.ledgerID = ledgerID
        self.savedRuleID = savedRuleID
        self.causedRuleID = causedRuleID
    }
}

public enum Notice: Hashable, Sendable {
    case permissionLost
    case stopped(String)
    case judgeUnreachable(String)
    case luluRestarted(newAllowRules: [LuLuRule])
    case policyRefused(String)
}

/// Everything `AlertBook` can ask for. `Listener` carries the effects out in the order returned. If
/// `record` or `stop` fails, it skips the following `retireIntent` and sends `storageFailed`.
///
/// Each alert has at most one unanswered effect of each kind.
public enum Effect: Hashable, Sendable {
    /// `WindowDriver.list`, answered by `windowsListed`.
    case listWindows
    /// `WindowDriver.read`, answered by `windowRead`. One window at a time.
    case readWindow(WindowToken)
    /// Open closed details once, only if the owner is not using the alert. Answered by `detailsOpened`.
    case openDetails(Ticket, DetailsBinding)
    /// Answered by `processChecked`.
    case checkProcess(Ticket, pid: Int32)
    /// Answered by `verified`.
    case verify(Ticket, VerificationRequest)
    /// Apply policy, owner decisions, saved scores and `on_undecided`. Answered by `decided`.
    case decide(Ticket, DecisionInput)
    /// Answered by `namesResolved`.
    case lookUp(Ticket, NameQuery)
    /// Answered by `judged`.
    case judge(Ticket, [JudgeQuery])
    /// Takes the one press slot. Answered by `pressFinished`.
    case press(PressOrder)
    /// Write the decision log; for a confirmed press also mark the ledger entry applied.
    case record(AlertRecord)
    /// Store the stop and keep it in memory even if storing fails.
    case stop(reason: String)
    /// Remove the journal intent, now that its result is stored.
    case retireIntent(operation: String)
    /// The window is proven gone; drop one such mark from the journal.
    case forgetPressed(PressedMark)
    case addWatch(Watch)
    /// Read LuLu's rules. Answered by `watchChecked`.
    case checkWatch(Watch)
    case endWatch(operation: String)
    /// `Notifier.post`, without waiting.
    case notify(Notice)
    /// A new LuLu process: report its new Allow rules for any host with `Notice.luluRestarted`.
    case reportLuLuRestart
    /// The alert's reason changed: one line in the diagnostic log.
    case note(AlertID, String)
}
