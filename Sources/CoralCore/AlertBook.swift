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
        static let rest = Duration.seconds(300)
    }

    /// This many refusals in a row by a window's controls make them rest.
    static let refusalLimit = 3

    /// Controls that keep refusing are not touched again for a while.
    struct Rest: Sendable {
        var until: Instant
        /// The first reading since; another one ends the rest.
        var seen: AlertSnapshot?
    }

    /// Where an attempt failed; decides what clears the cause again.
    enum Step: Sendable {
        case read, details, verify, decide, judgeDropped, judgeFailed, press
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
        /// Why the last attempt failed, shown until that step succeeds or the work starts over.
        var trouble: (step: Step, why: String)?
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
        /// Pressed before, under another shown text. Stays open and is never pressed again.
        var repeated = false
        var refusals = 0
        var rest: Rest?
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
    var pressedKeys: Set<PressedKey> = []
    /// Pressed alerts whose mark the journal still holds: until their window is proven gone.
    var held: [AlertID] = []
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
        explainOpen()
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
        case .journalRecovered(let journal): journalRecovered(journal, now: now)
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
        for index in entries.indices where entries[index].rest.map({ $0.until <= now }) == true {
            unrest(index)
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
            unrest(index)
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
        takeWatches(journal, now: now)
    }

    /// Recovery can leave a watch this book does not have yet. Pressed alerts are already known.
    private mutating func journalRecovered(_ journal: JournalState, now: Instant) {
        journalDamage = nil
        takeWatches(journal, now: now)
    }

    /// The watches in memory stay: the file can lack one whose write failed, or be a new one.
    private mutating func takeWatches(_ journal: JournalState, now: Instant) {
        let known = Set(watching.map(\.watch.operation))
        for watch in journal.watches where !known.contains(watch.operation) {
            watching.append(Watching(watch: watch, due: now))
        }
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
        entries[index].trouble = nil
    }

    mutating func settle(_ index: Int, _ steps: Step...) {
        if let step = entries[index].trouble?.step, steps.contains(step) { entries[index].trouble = nil }
    }

    /// The one place that says why an open alert is still open, worked out from how things stand
    /// now. A left or pressed alert keeps the reason it got then.
    private mutating func explainOpen() {
        for index in entries.indices where entries[index].standing == .open {
            explain(index, openReason(entries[index]))
        }
    }

    private func openReason(_ alert: Alert) -> String {
        if session != .usable { return "the screen is locked" }
        if journalDamage != nil { return "the press journal is damaged" }
        if !permitted { return "no permission for LuLu" }
        if let problem = policy.problem { return "the policy does not load: \(problem)" }
        if policy.fingerprint.isEmpty { return "no policy is loaded" }
        if alert.vanished { return "the window went away during the press" }
        if alert.repeated { return "already pressed; only what it shows changed, so never again" }
        let stopped = stopReason.map { "Coral is stopped: \($0)" }
        let pressTrouble = alert.trouble?.step == .press ? alert.trouble?.why : nil
        if let slot, slot.number == alert.number {
            if let pressTrouble { return pressTrouble }
            if case .answer(let decision, _) = slot.order.purpose, decision.verdict == .allow {
                return "pressing Allow"
            }
            return "pressing Block"
        }
        let held = disabledControl(alert).map { "\(Self.describe($0)) is disabled" }
        if alert.exitedSince != nil {
            let ended = "the program has ended"
            return (stopped ?? held ?? pressTrouble).map { "\(ended); \($0)" } ?? ended
        }
        if alert.absent { return "the window is not listed" }
        if let held { return stopped ?? held }
        if let trouble = alert.trouble { return trouble.why }
        if alert.closed {
            if let stopped { return "details closed; \(stopped)" }
            return switchOn ? "details closed" : "details closed; switched off"
        }
        if alert.snapshot == nil { return "not read yet" }
        switch alert.stage {
        case .verify: return "checking the program"
        case .decide: return "deciding"
        case .lookUp: return "looking up the name"
        case .judge: return "waiting for the judge"
        case .awaitingJudge: return "the judge was asked"
        case .ready(let decision, _): return stopped ?? "decided: \(decision.reason)"
        }
    }

    /// The control the next press of this alert needs and the present reading shows disabled. While
    /// there is one, the alert waits for a reading without it: no other refusal holds a press.
    func disabledControl(_ alert: Alert) -> AlertControl? {
        guard let snapshot = alert.snapshot, !alert.closed, !snapshot.disabled.isEmpty else { return nil }
        let needed: [AlertControl]
        if alert.exitedSince != nil {
            needed = [.block, .once]
        } else if case .ready(let decision, _) = alert.stage, decision.verdict != .leave {
            let button: AlertControl = decision.verdict == .allow ? .allow : .block
            switch decision.duration {
            case .once: needed = [button, .once]
            case .always: needed = [button, .always, .scope]
            case .hours: needed = [button, .expires, .scope]
            }
        } else {
            return nil
        }
        return needed.first {
            snapshot.disabled.contains($0) && ($0 != .scope || snapshot.scope != .remoteEndpoint)
        }
    }

    private static func describe(_ control: AlertControl) -> String {
        switch control {
        case .allow: "the Allow button"
        case .block: "the Block button"
        case .scope: "the scope menu"
        case .always: "the Always duration"
        case .once: "the Once duration"
        case .expires: "the Expires in duration"
        }
    }

    mutating func explain(_ index: Int, _ reason: String) {
        guard entries[index].reason != reason else { return }
        entries[index].reason = reason
        effects.append(.note(entries[index].id, reason))
    }

    /// A control refused before the button. Nothing was pressed: it is tried again, but not for ever.
    mutating func refused(_ index: Int, _ step: Step, _ why: String, now: Instant) {
        entries[index].refusals += 1
        guard entries[index].refusals >= Self.refusalLimit else { return retry(index, step, why, now: now) }
        entries[index].rest = Rest(until: now.advanced(by: Timing.rest))
        let count = "refused \(Self.refusalLimit) times in a row"
        entries[index].trouble = (
            step, "\(why); \(count), so its controls rest until the alert changes or 5 minutes pass"
        )
    }

    mutating func unrest(_ index: Int) {
        entries[index].refusals = 0
        guard entries[index].rest != nil else { return }
        entries[index].rest = nil
        entries[index].trouble = nil
    }

    /// Keeps the alert open until the next try: every tick for 20 s, then every 5 s, after 10 min every 30 s.
    mutating func retry(_ index: Int, _ step: Step, _ reason: String, now: Instant) {
        let age = entries[index].since.duration(to: now)
        let pause: Duration = age < .seconds(20) ? .zero : age < .seconds(600) ? .seconds(5) : .seconds(30)
        wait(index, pause, step, reason, now: now)
    }

    mutating func wait(_ index: Int, _ pause: Duration, _ step: Step, _ reason: String, now: Instant) {
        entries[index].retryAt = now.advanced(by: pause)
        entries[index].trouble = (step, reason)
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
                    operation: report?.operation, ledgerID: report?.ledgerID, savedRuleID: savedRuleID,
                    causedRuleID: report?.causedRuleID)))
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
        case .processChanged: "another process than the one that asked"
        case .unclearTwin: "may have been pressed before the restart"
        }
    }
}
