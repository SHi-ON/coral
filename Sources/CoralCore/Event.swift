/// Whether the screen can be used. A missing answer means `locked`.
public enum SessionStatus: Hashable, Sendable {
    case usable, locked
}

/// The policy as the listener holds it.
public struct PolicyStatus: Hashable, Sendable {
    /// Of the last policy that loaded; empty if none ever did.
    public var fingerprint: String
    /// Why the file does not load now. Coral does not press while it is set.
    public var problem: String?

    public init(fingerprint: String, problem: String? = nil) {
        self.fingerprint = fingerprint
        self.problem = problem
    }
}

public enum WatchResult: Hashable, Sendable {
    case clear
    /// The watch's time is over.
    case expired
    case ruleAppeared(String)
    case unreadable
}

/// Everything `AlertBook` can learn. The sender is named at each case; `Listener` delivers all of them.
///
/// Before the first one the book assumes: locked, switched off, not stopped, no policy, no journal.
public enum Event: Hashable, Sendable {
    /// Listener's timer, at the start and every 500 ms.
    case tick
    /// Listener, from `SessionState`, at the start, on every change and no later than the next tick.
    case session(SessionStatus)
    /// Listener, from `LedgerStore.isOn`, at the start and on every change. Unreadable is off.
    case switchChanged(on: Bool)
    /// Listener, from `Journal.stopRecord`: nil once `listen on` has removed the stop.
    case stopChanged(reason: String?)
    /// Listener, when the policy file is read anew.
    case policyChanged(PolicyStatus)
    /// Listener, when `LedgerStore.revision` moved: a command recorded a decision.
    case ownerDecisionsChanged(revision: Int64)
    /// Listener, once, after the restart recovery and before the first window is read.
    case journalLoaded(JournalState)
    /// Listener: the journal is damaged. Stopped until the owner has removed the file.
    case journalDamaged(String)
    /// Listener: the journal was worked off again because a stop was cleared; before that `stopChanged`.
    case journalRecovered(JournalState)
    /// Listener: a `record`, `stop` or journal effect could not be stored.
    case storageFailed(String)
    /// `WindowDriver.list`, answering `listWindows`.
    case windowsListed(Result<WindowList, WindowsUnavailable>)
    /// `WindowDriver.read`, answering `readWindow`.
    case windowRead(WindowToken, WindowRead)
    /// `WindowDriver.openDetails` and the reading after it, answering `openDetails`.
    case detailsOpened(Ticket, ControlResult)
    /// `ProgramVerifier.hasExited`, answering `checkProcess`. `exited` only for `ESRCH`.
    case processChecked(Ticket, exited: Bool)
    /// `ProgramVerifier.verify`, answering `verify`.
    case verified(Ticket, VerificationOutcome)
    /// The listener's decision step, answering `decide`.
    case decided(Ticket, DecisionAnswer)
    /// `NameResolver` and the name rules, answering `lookUp`.
    case namesResolved(Ticket, NameResult)
    /// `Judge.judge`, answering `judge`; one outcome per query, in order.
    case judged(Ticket, [JudgeOutcome])
    /// `Press`, answering `press`. Exactly one per order.
    case pressFinished(PressReport)
    /// Listener, from LuLu's rules, answering `checkWatch`.
    case watchChecked(operation: String, WatchResult)
}
