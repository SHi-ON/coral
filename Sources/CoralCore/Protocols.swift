import Foundation

/// LuLu's alert windows. Used by one listener only; no element leaves it. Calls block.
public protocol WindowDriver {
    func isPermitted() -> Bool
    /// Asks macOS for access to LuLu only. Only for the `permission` command.
    func requestPermission()
    /// Verifies LuLu before listing. A window keeps its token while it exists.
    func list() -> Result<WindowList, WindowsUnavailable>
    func read(_ window: WindowToken) -> WindowRead
    /// The same LuLu process with the same start time and program file.
    func isUnchanged(lulu: ProcessIdentity) -> Bool
    func ownerActivity(_ window: WindowToken) -> OwnerActivity?
    func openDetails(_ window: WindowToken) -> ControlResult
    func selectRemoteEndpoint(_ window: WindowToken) -> ControlResult
    func setDuration(_ duration: RuleDuration, in window: WindowToken) -> ControlResult
    /// Restores `original` only while the window still shows exactly `ours`.
    func putBack(
        _ original: ShownDuration, ifStill ours: RuleDuration, in window: WindowToken
    ) -> ControlResult
    /// `refusal` is asked after the driver's last reading, immediately before `AXPress`; a reason
    /// prevents the press and comes back as `changed`.
    func press(
        _ action: RuleAction, in window: WindowToken, unless refusal: () -> String?
    ) -> PressAttempt
}

/// Who is asking.
public protocol ProgramVerifier: Sendable {
    /// Runs on the check threads and gives up after 10 seconds.
    func verify(_ request: VerificationRequest) async -> VerificationOutcome
    /// The last look, without waiting: same start time, path and file stamp.
    func isUnchanged(_ program: VerifiedProgram) -> Bool
    /// True only if `kill(pid, 0)` says `ESRCH`.
    func hasExited(pid: Int32) -> Bool
}

/// LuLu's saved rules, read only. All rules or an error, never a part.
public protocol RulesSource: Sendable {
    func rules() throws -> [LuLuRule]
}

public protocol Judge: Sendable {
    /// One outcome per query, in order. Returns within the gateway's limit.
    func judge(_ queries: [JudgeQuery]) async -> [JudgeOutcome]
    /// Gets ready for a request that is likely to come. It asks nothing.
    func prepare() async
}

/// Forward lookup with the system resolver.
public protocol NameResolver: Sendable {
    /// Returns after `limit` at the latest; a later answer is dropped.
    func addresses(of name: String, within limit: Duration) async -> LookupOutcome
}

/// The database: decisions and the switch.
public protocol LedgerStore {
    /// Missing means off.
    func isOn() throws -> Bool
    func setOn(_ on: Bool) throws
    /// How often the owner has switched on. It says whether a `listen on` came after something.
    func timesSwitchedOn() throws -> Int
    /// Finds the entry by `ConnectionKey(rule)` or adds it. An owner decision is never replaced by another.
    func record(_ rule: LuLuRule, _ decision: Decision, at date: Date) throws -> Int64
    func markApplied(_ id: Int64, savedRuleID: String?) throws
    func entry(_ id: Int64) throws -> LedgerEntry?
    func entry(for connection: ConnectionKey) throws -> LedgerEntry?
    /// Newest decision first.
    func entries(verdict: Verdict?, limit: Int) throws -> [LedgerEntry]
    /// Oldest first.
    func history(_ id: Int64) throws -> [LedgerHistory]
    func ownerChoices() throws -> [OwnerChoice]
    /// Keeps `ruleID` as Coral's own for good: a rule a press of Coral caused without an owner
    /// decision. `entry` is the ledger entry of that press, if it has one.
    func addCoralRule(_ ruleID: String, entry: Int64?, at date: Date) throws
    /// The ids kept by `addCoralRule`, and the saved rule ids of the entries the owner did not decide
    /// that were applied at any time, by the entry or its history. A LuLu rule with such an id is
    /// Coral's own, never an owner decision.
    func coralRuleIDs() throws -> Set<String>
    func removeOwnerDecision(_ id: Int64) throws
    /// Changes whenever another process has written.
    func revision() throws -> Int64
    /// Runs `body` inside an immediate transaction taken without waiting; nil if the database is busy.
    /// Until `body` returns, no command can change the switch or an owner decision.
    func withPressLock<Value>(_ body: (LockedLedger) throws -> Value) throws -> Value?
}

/// The press journal and the stop file. Writes are atomic and private.
public protocol Journal {
    /// An absent file is an empty state; a damaged one is an error.
    func load() throws -> JournalState
    func save(_ state: JournalState) throws
    func stopRecord() throws -> StopRecord?
    func saveStop(_ record: StopRecord) throws
    func removeStop() throws
}

public enum NotificationStatus: Hashable, Sendable {
    case notDetermined, denied, authorized
    /// Not running from the app.
    case unavailable
}

public protocol Notifier: Sendable {
    func status() async -> NotificationStatus
    /// Only for `notify on`.
    func requestAuthorization() async throws -> Bool
    /// Never asks for authorization.
    func post(_ notice: Notice) async throws
}

public protocol SessionState: Sendable {
    func status() -> SessionStatus
}
