import Foundation

/// Identity of one asked operation. Its result carries it back; a result whose alert, generation or
/// policy no longer fits is dropped without changing anything.
public struct Ticket: Hashable, Sendable {
    public var alert: AlertID
    public var generation: UInt64
    public var policy: String

    public init(alert: AlertID, generation: UInt64, policy: String) {
        self.alert = alert
        self.generation = generation
        self.policy = policy
    }
}

/// What a window with closed details must still show before and after it is opened.
public struct DetailsBinding: Hashable, Sendable {
    public var window: WindowToken
    public var name, endpoint: String

    public init(window: WindowToken, name: String, endpoint: String) {
        self.window = window
        self.name = name
        self.endpoint = endpoint
    }
}

public struct VerificationRequest: Hashable, Sendable {
    public var pid: Int32
    /// As the alert shows it.
    public var path: String
    /// `uptimeTicks` when Coral first saw the window.
    public var windowFirstSeen: UInt64

    public init(pid: Int32, path: String, windowFirstSeen: UInt64) {
        self.pid = pid
        self.path = path
        self.windowFirstSeen = windowFirstSeen
    }
}

/// A file as it was when checked. Times are nanoseconds since 1970.
public struct FileStamp: Hashable, Sendable {
    public var device, inode: UInt64
    public var size, modified, changed: Int64

    public init(device: UInt64, inode: UInt64, size: Int64, modified: Int64, changed: Int64) {
        self.device = device
        self.inode = inode
        self.size = size
        self.modified = modified
        self.changed = changed
    }
}

public struct VerifiedProgram: Hashable, Sendable {
    public var program: Program
    public var process: ProcessIdentity
    public var file: FileStamp

    public init(program: Program, process: ProcessIdentity, file: FileStamp) {
        self.program = program
        self.process = process
        self.file = file
    }
}

public enum VerificationOutcome: Hashable, Sendable {
    case verified(VerifiedProgram)
    /// Not verified now; tried again. `process` is set once the start time could be read.
    case unverified(String, process: ProcessIdentity?)
    /// The process started after the window was first seen, so it did not ask. Final.
    case startedAfterAlert(ProcessIdentity)
}

public struct JudgeQuery: Hashable, Sendable {
    /// Exactly what leaves the Mac: the builder has already cut `path` to its last 200 characters and
    /// replaced the home folder with `~`.
    public var program, path: String
    public var signer: Signer
    public var host: String
    public var port: UInt16
    public var statement, about: String

    public init(
        program: String, path: String, signer: Signer, host: String, port: UInt16, statement: String,
        about: String
    ) {
        self.program = program
        self.path = path
        self.signer = signer
        self.host = host
        self.port = port
        self.statement = statement
        self.about = about
    }
}

public enum JudgeOutcome: Hashable, Sendable {
    case scores(Scores)
    /// A real judge failure, also a timeout.
    case failed(String)
    /// Given up for technical reasons without an answer. Never treated as a failure.
    case dropped(String)
}

public enum NameSource: Hashable, Sendable {
    case shownByLuLu, policy, luluRule
}

public struct NameCandidate: Hashable, Sendable {
    public var name: String
    public var sources: [NameSource]

    public init(name: String, sources: [NameSource]) {
        self.name = name
        self.sources = sources
    }
}

public struct NameQuery: Hashable, Sendable {
    public var address: IPAddress
    public var candidates: [NameCandidate]

    public init(address: IPAddress, candidates: [NameCandidate]) {
        self.address = address
        self.candidates = candidates
    }
}

public enum NameResult: Hashable, Sendable {
    /// No name, or not certain because a candidate was not looked up.
    case bare
    case recovered(NameCandidate)
    case several([NameCandidate])
}

public enum LookupOutcome: Hashable, Sendable {
    case addresses([IPAddress])
    case failed(String)
    case timedOut
}

/// Everything collected for one alert so far. The same input, policy, rules and ledger give the same answer.
public struct DecisionInput: Hashable, Sendable {
    public var snapshot: AlertSnapshot
    public var program: Program
    /// Names LuLu showed for this process and program in the last 10 minutes.
    public var shownNames: [String]
    /// nil until a `lookUp` was answered.
    public var names: NameResult?
    /// nil until a `judge` was answered; one per query, in query order.
    public var judged: [JudgeOutcome]?

    public init(
        snapshot: AlertSnapshot, program: Program, shownNames: [String] = [], names: NameResult? = nil,
        judged: [JudgeOutcome]? = nil
    ) {
        self.snapshot = snapshot
        self.program = program
        self.shownNames = shownNames
        self.names = names
        self.judged = judged
    }
}

public enum DecisionRetry: Hashable, Sendable {
    /// Retried after 1, 3 and 30 seconds, then every 5 minutes.
    case judgeFailed(String)
    case dropped(String)
    /// Policy, rules or ledger could not be read.
    case unavailable(String)
}

public enum DecisionAnswer: Hashable, Sendable {
    case decided(Decision)
    case needsNames(NameQuery)
    case needsJudge([JudgeQuery])
    case retry(DecisionRetry)
}

/// One press to carry out through the nine steps.
public struct PressOrder: Hashable, Sendable {
    public enum Purpose: Hashable, Sendable {
        /// The verdict is `allow` or `block`.
        case answer(Decision, VerifiedProgram)
        /// Block and Once for a program that has ended. The proof that the pid does not exist replaces every
        /// check of the program.
        case closeEnded
    }

    public var ticket: Ticket
    public var snapshot: AlertSnapshot
    public var purpose: Purpose

    public init(ticket: Ticket, snapshot: AlertSnapshot, purpose: Purpose) {
        self.ticket = ticket
        self.snapshot = snapshot
        self.purpose = purpose
    }
}

/// Why nothing was pressed. The slot is free and no intent is left.
public enum PressAbort: Hashable, Sendable {
    case held(OwnerActivity)
    /// The database was locked by another writer, or another press holds the press lock.
    case busy
    case windowGone
    /// The window, program, policy, switch, rules or owner decisions differ from what was decided on.
    case changed(String)
    /// Something could not be read or written.
    case unavailable(String)
    /// An owner rule says the opposite. The alert is left.
    case ownerRule(String)
    /// A needed control is disabled or does not take the value.
    case refused(String)
}

public enum PressResult: Hashable, Sendable {
    case notPressed(PressAbort)
    /// LuLu's rules show what was meant.
    case confirmed(savedRuleID: String)
    /// An ended program's window is gone.
    case closed
    /// Pressed for a running program and not confirmed within 10 seconds. Coral stops.
    case unconfirmed(String)
    /// Pressed for an ended program and the window stayed. No stop; the path is watched.
    case closeUnproven(Watch)
    /// A rule other than the intended one appeared. Coral stops.
    case conflict(String)
    case menuStuck
}

public struct PressReport: Hashable, Sendable {
    public var ticket: Ticket
    public var result: PressResult
    /// The journal intent's id; nil if none was written or it was already removed.
    public var operation: String?
    /// The ledger entry recorded before the press.
    public var ledgerID: Int64?
    /// The LuLu rule this confirmed press caused without an owner decision.
    public var causedRuleID: String?

    public init(
        ticket: Ticket, result: PressResult, operation: String? = nil, ledgerID: Int64? = nil,
        causedRuleID: String? = nil
    ) {
        self.ticket = ticket
        self.result = result
        self.operation = operation
        self.ledgerID = ledgerID
        self.causedRuleID = causedRuleID
    }
}
