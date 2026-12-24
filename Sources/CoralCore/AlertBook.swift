/// Where an alert stands. A gone alert is no longer in the book.
public enum AlertStanding: Hashable, Sendable {
    case open
    case left(LeftReason)
    /// A button was pressed, confirmed or not. Never touched again.
    case pressed
}

/// One alert as `status` lists it.
public struct AlertSummary: Hashable, Sendable {
    public var id: AlertID
    /// Empty until the window was read.
    public var name, endpoint: String
    /// When Coral first saw it.
    public var since: Instant
    public var standing: AlertStanding
    public var reason: String
}

/// The one owner of every alert. The table "AlertBook" in `docs/architecture.md` says what each event does.
/// It has no input or output, so the same events always give the same effects.
public struct AlertBook: Sendable {
    enum Timing {
        static let gone = Duration.seconds(5)
        static let ended = Duration.seconds(75)
        static let decisionLife = Duration.seconds(60)
        static let shownName = Duration.seconds(600)
        static let judgeOutage = Duration.seconds(600)
        static let watch = Duration.seconds(5)
    }

    enum Stage: Sendable {
        case verify
        case decide
        case lookUp(NameQuery)
        case judge([JudgeQuery])
        case awaitingJudge
        case ready(Decision, at: Instant)
    }

    struct Alert: Sendable {
        /// Lower is older.
        let number: UInt64
        var id: AlertID
        /// Results carry it; one asked before the last change no longer fits.
        var generation: UInt64 = 0
        var standing = AlertStanding.open
        var reason = ""
        let since: Instant
        let firstSeenTicks: UInt64
        var name = ""
        var endpoint = ""
        var snapshot: AlertSnapshot?
        /// The last reading showed closed details.
        var closed = false
        var openedDetails = false
        var stage = Stage.verify
        var program: VerifiedProgram?
        var seen: ProcessIdentity?
        var names: NameResult?
        var judged: [JudgeOutcome]?
        var judgeWaitSince: Instant?
        var judgeFailures = 0
        /// nil means due now; only a tick ends the wait.
        var retryAt: Instant?
        var recorded = false
        /// Not in the latest window list.
        var absent = false
        var invalid = false
        var missingSince: Instant?
        var exitedSince: Instant?
        var noClose = false
        /// Proven gone while its press is out; finished with the report.
        var vanished = false

        var window: WindowToken { id.window }
    }

    enum Work: Hashable, Sendable {
        case openDetails, checkProcess, verify, decide, lookUp, judge
    }

    struct Asked: Sendable {
        var work: Work
        var number: UInt64
        var ticket: Ticket
    }

    struct JudgeCall: Sendable {
        var ticket: Ticket
        var queries: [JudgeQuery]
        var waiters: [(number: UInt64, generation: UInt64)]
    }

    struct Slot: Sendable {
        var number: UInt64
        var order: PressOrder
    }

    struct Watching: Sendable {
        var watch: Watch
        var due: Instant
        var asked = false
    }

    struct Shown: Sendable {
        var process: ProcessIdentity
        var name: String
        var at: Instant
    }

    var session = SessionStatus.locked
    var switchOn = false
    var stopReason: String?
    var journalDamage: String?
    var journalRead = false
    var policy = PolicyStatus(fingerprint: "")
    var ownerRevision: Int64?
    var permitted = false
    var lulu: ProcessIdentity?
    var listing = false
    var lastListComplete = false
    var listedAt: UInt64 = 0
    var round = 0
    var readQueue: [WindowToken] = []
    var reading = false

    var entries: [Alert] = []
    var asked: [Asked] = []
    var judgeCalls: [JudgeCall] = []
    var slot: Slot?
    var watching: [Watching] = []
    var shown: [Shown] = []
    /// Marks of the journal at start. An alert that matches one is never pressed.
    var oldMarks: [PressedMark] = []
    var pressedIDs: Set<AlertID> = []
    var counter: UInt64 = 0
    var effects: [Effect] = []

    /// For the status file.
    public private(set) var lockedSince: Instant?
    public internal(set) var permissionLostSince: Instant?
    public internal(set) var judgeDownSince: Instant?
    public internal(set) var judgeError: String?
    var judgeOutageReported = false

    public init() {}

    public var alerts: [AlertSummary] {
        entries.map {
            AlertSummary(
                id: $0.id, name: $0.name, endpoint: $0.endpoint, since: $0.since, standing: $0.standing,
                reason: $0.reason)
        }
    }

    public mutating func handle(_ event: Event, now: Instant) -> [Effect] {
        apply(event, now: now)
        advance(now: now)
        defer { effects = [] }
        return effects
    }

    private mutating func apply(_ event: Event, now: Instant) {
        switch event {
        case .tick: tick(now: now)
        case .session(let status): sessionChanged(status, now: now)
        case .switchChanged(let on): switchChanged(on: on)
        case .stopChanged(let reason): stopReason = reason
        case .policyChanged(let status): policyChanged(status)
        case .ownerDecisionsChanged(let revision): ownerChanged(revision)
        case .journalLoaded(let journal): journalLoaded(journal, now: now)
        case .journalDamaged(let reason): journalDamage = reason
        case .storageFailed(let reason): storageFailed(reason)
        case .windowsListed(let result): windowsListed(result, now: now)
        case .windowRead(let window, let read): windowRead(window, read, now: now)
        case .detailsOpened(let ticket, let result): detailsOpened(ticket, result, now: now)
        case .processChecked(let ticket, let exited): processChecked(ticket, exited: exited, now: now)
        case .verified(let ticket, let outcome): verified(ticket, outcome, now: now)
        case .decided(let ticket, let answer): decided(ticket, answer, now: now)
        case .namesResolved(let ticket, let result): namesResolved(ticket, result)
        case .judged(let ticket, let outcomes): judged(ticket, outcomes)
        case .pressFinished(let report): pressFinished(report, now: now)
        case .watchChecked(let operation, let result): watchChecked(operation, result, now: now)
        }
    }

    private mutating func tick(now: Instant) {
        for index in entries.indices where entries[index].retryAt.map({ $0 <= now }) == true {
            entries[index].retryAt = nil
        }
        shown.removeAll { $0.at.duration(to: now) > Timing.shownName }
        askForList()
        checkProcesses()
        checkWatches(now: now)
        if let since = judgeDownSince, !judgeOutageReported, since.duration(to: now) >= Timing.judgeOutage {
            judgeOutageReported = true
            effects.append(.notify(.judgeUnreachable(judgeError ?? "")))
        }
    }

    private mutating func sessionChanged(_ status: SessionStatus, now: Instant) {
        guard status != session else { return }
        session = status
        if status == .locked {
            lockedSince = now
            readQueue = []
            for index in entries.indices { entries[index].missingSince = nil }
        } else {
            lockedSince = nil
            for index in entries.indices { entries[index].retryAt = nil }
            askForList()
        }
    }

    private mutating func switchChanged(on: Bool) {
        guard on != switchOn else { return }
        switchOn = on
        redecide(reopen: on)
    }

    private mutating func policyChanged(_ status: PolicyStatus) {
        if let problem = status.problem, policy.problem == nil {
            effects.append(.notify(.policyRefused(problem)))
        }
        let changed = status.fingerprint != policy.fingerprint
        policy = status
        if changed { redecide(reopen: true) }
    }

    private mutating func ownerChanged(_ revision: Int64) {
        guard revision != ownerRevision else { return }
        ownerRevision = revision
        redecide(reopen: true)
    }

    /// Drops what was worked out for every open alert and, if asked, takes up left ones again.
    private mutating func redecide(reopen: Bool) {
        for index in entries.indices {
            switch entries[index].standing {
            case .open: restart(index)
            case .left(let reason) where reopen && reason != .processChanged && reason != .unclearTwin:
                entries[index].standing = .open
                entries[index].noClose = false
                entries[index].judgeFailures = 0
                entries[index].retryAt = nil
                restart(index)
            case .left, .pressed: break
            }
        }
    }

    private mutating func journalLoaded(_ journal: JournalState, now: Instant) {
        journalRead = true
        journalDamage = nil
        oldMarks = journal.pressed
        if let intent = journal.intent {
            let mark = PressedMark(lulu: intent.lulu, fingerprint: intent.fingerprint)
            if !oldMarks.contains(mark) { oldMarks.append(mark) }
        }
        watching = journal.watches.map { Watching(watch: $0, due: now) }
    }

    /// A result that cannot be stored leaves nothing to rely on.
    private mutating func storageFailed(_ reason: String) {
        if stopReason == nil { stop("could not store: \(reason)") }
    }

    mutating func stop(_ reason: String) {
        stopReason = reason
        effects.append(.stop(reason: reason))
        effects.append(.notify(.stopped(reason)))
    }

    mutating func checkWatches(now: Instant) {
        for index in watching.indices where !watching[index].asked && watching[index].due <= now {
            watching[index].asked = true
            effects.append(.checkWatch(watching[index].watch))
        }
    }

    private mutating func watchChecked(_ operation: String, _ result: WatchResult, now: Instant) {
        guard let index = watching.firstIndex(where: { $0.watch.operation == operation }) else { return }
        watching[index].asked = false
        watching[index].due = now.advanced(by: Timing.watch)
        switch result {
        case .clear, .unreadable: return
        case .expired: break
        case .ruleAppeared(let rule): stop("a block rule appeared after an unproven close: \(rule)")
        }
        watching.remove(at: index)
        effects.append(.endWatch(operation: operation))
    }

    // MARK: Shared by the parts

    mutating func next() -> UInt64 {
        counter += 1
        return counter
    }

    func index(of number: UInt64) -> Int? { entries.firstIndex { $0.number == number } }

    /// Forgets everything worked out for the alert; what was asked before no longer fits.
    mutating func restart(_ index: Int) {
        entries[index].generation = next()
        entries[index].stage = .verify
        entries[index].program = nil
        entries[index].names = nil
        entries[index].judged = nil
        entries[index].judgeWaitSince = nil
        entries[index].retryAt = nil
    }

    mutating func explain(_ index: Int, _ reason: String) {
        guard entries[index].reason != reason else { return }
        entries[index].reason = reason
        effects.append(.note(entries[index].id, reason))
    }

    /// Keeps the alert open until the next try: every tick for 20 s, then every 5 s, after 10 min every 30 s.
    mutating func retry(_ index: Int, _ reason: String, now: Instant) {
        let age = entries[index].since.duration(to: now)
        let pause: Duration = age < .seconds(20) ? .zero : age < .seconds(600) ? .seconds(5) : .seconds(30)
        wait(index, pause, reason, now: now)
    }

    mutating func wait(_ index: Int, _ pause: Duration, _ reason: String, now: Instant) {
        entries[index].retryAt = now.advanced(by: pause)
        explain(index, reason)
    }

    mutating func record(
        _ index: Int, _ outcome: RecordOutcome, decision: Decision? = nil, report: PressReport? = nil,
        savedRuleID: String? = nil
    ) {
        let alert = entries[index]
        entries[index].recorded = true
        effects.append(
            .record(
                AlertRecord(
                    alert: alert.id, name: alert.name, endpoint: alert.endpoint, outcome: outcome,
                    snapshot: alert.snapshot, program: alert.program?.program, decision: decision,
                    operation: report?.operation, ledgerID: report?.ledgerID, savedRuleID: savedRuleID)))
    }

    mutating func leave(_ index: Int, _ reason: LeftReason, decision: Decision? = nil) {
        record(index, .left(reason), decision: decision)
        entries[index].standing = .left(reason)
        entries[index].generation = next()
        entries[index].judgeWaitSince = nil
        explain(index, Self.describe(reason))
    }

    static func describe(_ reason: LeftReason) -> String {
        switch reason {
        case .decided(let why): "left: \(why)"
        case .switchedOff: "switched off"
        case .noEndpoint: "the alert names no host or address"
        case .ownerRule(let rule): "your rule says otherwise: \(rule)"
        case .controlRefused(let why): "a control refused: \(why)"
        case .processChanged: "another process than the one that asked"
        case .unclearTwin: "may have been pressed before the restart"
        }
    }
}
