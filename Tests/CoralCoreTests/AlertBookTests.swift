import Foundation
import Testing

@testable import CoralCore

private let lulu1 = ProcessIdentity(pid: 501, startSeconds: 10, startMicroseconds: 0)
private let lulu2 = ProcessIdentity(pid: 502, startSeconds: 20, startMicroseconds: 0)

private func token(_ number: UInt64, lulu: ProcessIdentity = lulu1) -> WindowToken {
    WindowToken(lulu: lulu, number: number)
}

private func makeSnapshot(
    _ window: WindowToken, pid: Int32 = 4242, path: String = "/opt/invented/tool", name: String = "tool",
    host: String = "example.com", port: UInt16 = 443, stamp: String = "10:00:01"
) -> AlertSnapshot {
    let endpoint = Endpoint(
        shown: host, address: IPAddress(host)?.description, port: port, transport: "TCP")
    let fingerprint = AlertID.fingerprint(pid: pid, path: path, endpoint: endpoint, timeStamp: stamp)
    return AlertSnapshot(
        id: AlertID(window: window, fingerprint: fingerprint), pid: pid, name: name, path: path,
        args: "", timeStamp: stamp, endpoint: endpoint, scope: .remoteEndpoint, duration: .always)
}

private func makeProgram(path: String, pid: Int32) -> VerifiedProgram {
    VerifiedProgram(
        program: Program(key: "key-\(path)", path: path, name: "tool", signer: .unsigned),
        process: ProcessIdentity(pid: pid, startSeconds: 100, startMicroseconds: 0),
        file: FileStamp(device: 1, inode: 2, size: 3, modified: 4, changed: 5))
}

extension Array where Element == Effect {
    var pressOrders: [PressOrder] {
        compactMap { if case .press(let order) = $0 { order } else { nil } }
    }

    var recordList: [AlertRecord] {
        compactMap { if case .record(let record) = $0 { record } else { nil } }
    }

    var judgeTickets: [Ticket] {
        compactMap { if case .judge(let ticket, _) = $0 { ticket } else { nil } }
    }

    var verifyTickets: [Ticket] {
        compactMap { if case .verify(let ticket, _) = $0 { ticket } else { nil } }
    }

    var decideTickets: [Ticket] {
        compactMap { if case .decide(let ticket, _) = $0 { ticket } else { nil } }
    }

}

private struct Driver {
    var book = AlertBook()
    var now = Instant(.seconds(0))
    var queue: [Effect] = []
    var allEffects: [Effect] = []
    var windows: [WindowToken] = []
    var currentLulu = lulu1
    var snapshots: [WindowToken: AlertSnapshot] = [:]
    var collapsed: [WindowToken: (name: String, endpoint: String)] = [:]
    var readMode: [WindowToken: WindowRead] = [:]
    var readScript: [WindowToken: [WindowRead]] = [:]
    var exited: Set<Int32> = []
    var verifyScript: [VerificationOutcome] = []
    var verifyHook: ((VerificationRequest) -> VerificationOutcome?)?
    var verifyBusyUntil: Instant?
    var decideScript: [DecisionAnswer] = []
    var decideHook: ((DecisionInput) -> DecisionAnswer?)?
    var wantJudge = false
    var judgeScript: [[JudgeOutcome]] = []
    var judgeAnswers: [JudgeOutcome] = [.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))]
    var holdJudges = false
    var pendingJudges: [(Ticket, [JudgeQuery])] = []
    var holdDecides = false
    var pendingDecides: [(Ticket, DecisionInput)] = []
    var namesAnswer: NameResult = .bare
    var detailsResult: ControlResult = .done
    var listScript: [Result<WindowList, WindowsUnavailable>] = []
    var listOverride: Result<WindowList, WindowsUnavailable>?
    var pressScript: [PressResult] = []
    var autoPress: PressResult?
    var manualPresses: [PressOrder] = []
    var removeWindowOnPress = false
    var pressCounter = 0
    var judgeAnswerTimes: [Instant] = []

    var ticks: UInt64 {
        UInt64(now.sinceStart.components.seconds) * 1_000_000_000
            + UInt64(now.sinceStart.components.attoseconds) / 1_000_000_000
    }

    func currentList(complete: Bool = true, alertOnScreen: Bool? = nil) -> WindowList {
        WindowList(
            lulu: currentLulu, windows: windows, complete: complete,
            alertOnScreen: alertOnScreen ?? !windows.isEmpty, listedAt: ticks)
    }

    mutating func addWindow(_ window: WindowToken, snapshot: AlertSnapshot) {
        if !windows.contains(window) { windows.append(window) }
        snapshots[window] = snapshot
    }

    @discardableResult
    mutating func send(_ event: Event) -> [Effect] {
        let effects = book.handle(event, now: now)
        allEffects += effects
        queue += effects
        return effects
    }

    mutating func start(
        switchOn: Bool = true, policy: String = "pol1", journal: JournalState = JournalState()
    ) {
        send(.journalLoaded(journal))
        send(.session(.usable))
        send(.switchChanged(on: switchOn))
        send(.policyChanged(PolicyStatus(fingerprint: policy)))
        tick(seconds: 0)
    }

    mutating func moveClock(seconds: Int) {
        now = now.advanced(by: .seconds(seconds))
    }

    mutating func tick(seconds: Int) {
        moveClock(seconds: seconds)
        send(.tick)
        pump()
    }

    mutating func pump() {
        var rounds = 0
        while !queue.isEmpty && rounds < 2000 {
            rounds += 1
            let effect = queue.removeFirst()
            switch effect {
            case .listWindows:
                let result: Result<WindowList, WindowsUnavailable>
                if !listScript.isEmpty {
                    result = listScript.removeFirst()
                } else if let listOverride {
                    result = listOverride
                } else {
                    result = .success(currentList())
                }
                send(.windowsListed(result))
            case .readWindow(let window):
                if var script = readScript[window], !script.isEmpty {
                    let read = script.removeFirst()
                    readScript[window] = script
                    send(.windowRead(window, read))
                } else if let mode = readMode[window] {
                    send(.windowRead(window, mode))
                } else if let collapsed = collapsed[window] {
                    send(
                        .windowRead(
                            window,
                            .reading(.collapsed(window, name: collapsed.name, endpoint: collapsed.endpoint))))
                } else if let snapshot = snapshots[window] {
                    send(.windowRead(window, .reading(.full(snapshot))))
                } else {
                    send(.windowRead(window, .reading(.unreadable(window, "invented unreadable"))))
                }
            case .openDetails(let ticket, let binding):
                if detailsResult == .done { collapsed[binding.window] = nil }
                send(.detailsOpened(ticket, detailsResult))
            case .checkProcess(let ticket, let pid):
                send(.processChecked(ticket, exited: exited.contains(pid)))
            case .verify(let ticket, let request):
                send(.verified(ticket, verifyOutcome(request)))
            case .decide(let ticket, let input):
                if holdDecides {
                    pendingDecides.append((ticket, input))
                } else {
                    send(.decided(ticket, decideOutcome(input)))
                }
            case .lookUp(let ticket, _):
                send(.namesResolved(ticket, namesAnswer))
            case .judge(let ticket, let queries):
                judgeAnswerTimes.append(now)
                if holdJudges {
                    pendingJudges.append((ticket, queries))
                } else {
                    send(.judged(ticket, judgeScript.isEmpty ? judgeAnswers : judgeScript.removeFirst()))
                }
            case .press(let order):
                let result: PressResult?
                if !pressScript.isEmpty {
                    result = pressScript.removeFirst()
                } else {
                    result = autoPress
                }
                if let result {
                    reportPress(order, result)
                } else {
                    manualPresses.append(order)
                }
            case .checkWatch(let watch):
                send(.watchChecked(operation: watch.operation, resultForWatch(watch)))
            default:
                break
            }
        }
    }

    var watchResult: WatchResult = .clear

    func resultForWatch(_ watch: Watch) -> WatchResult { watchResult }

    mutating func reportPress(_ order: PressOrder, _ result: PressResult) {
        pressCounter += 1
        let performed: Bool
        switch result {
        case .notPressed, .menuStuck: performed = false
        default: performed = true
        }
        if performed && removeWindowOnPress {
            windows.removeAll { $0 == order.snapshot.id.window }
        }
        let operation = performed || (ifCaseMenuStuck(result)) ? "op-\(pressCounter)" : nil
        send(
            .pressFinished(
                PressReport(ticket: order.ticket, result: result, operation: operation, ledgerID: 7)))
    }

    func ifCaseMenuStuck(_ result: PressResult) -> Bool {
        if case .menuStuck = result { return true }
        return false
    }

    mutating func reportManualPress(_ result: PressResult) {
        let order = manualPresses.removeFirst()
        reportPress(order, result)
        pump()
    }

    mutating func releaseJudge(_ outcomes: [JudgeOutcome]) {
        let (ticket, _) = pendingJudges.removeFirst()
        send(.judged(ticket, outcomes))
        pump()
    }

    mutating func verifyOutcome(_ request: VerificationRequest) -> VerificationOutcome {
        if let hook = verifyHook, let outcome = hook(request) { return outcome }
        if let until = verifyBusyUntil, now < until { return .unverified("checker busy", process: nil) }
        if !verifyScript.isEmpty { return verifyScript.removeFirst() }
        if exited.contains(request.pid) { return .unverified("process gone", process: nil) }
        return .verified(makeProgram(path: request.path, pid: request.pid))
    }

    mutating func decideOutcome(_ input: DecisionInput) -> DecisionAnswer {
        if let hook = decideHook, let answer = hook(input) { return answer }
        if !decideScript.isEmpty { return decideScript.removeFirst() }
        if let judged = input.judged {
            if judged.contains(where: { if case .failed = $0 { true } else { false } }) {
                return .retry(.judgeFailed("gateway down"))
            }
            return .decided(defaultDecision)
        }
        if wantJudge {
            let snapshot = input.snapshot
            return .needsJudge([
                JudgeQuery(
                    program: input.program.name, path: input.program.path, signer: input.program.signer,
                    host: snapshot.endpoint.shown, port: snapshot.endpoint.port, statement: "s", about: "")
            ])
        }
        return .decided(defaultDecision)
    }

    var defaultDecision = Decision(verdict: .allow, source: .policy, reason: "policy allows")

    var records: [AlertRecord] { allEffects.recordList }
    var presses: [PressOrder] { allEffects.pressOrders }

    func records(for window: WindowToken) -> [AlertRecord] {
        records.filter { $0.alert.window == window }
    }

    func summary(_ window: WindowToken) -> AlertSummary? {
        book.alerts.first { $0.id.window == window }
    }

    func standing(_ window: WindowToken) -> AlertStanding? { summary(window)?.standing }
}

@Suite struct AlertBookTests {
    /// What `status` says about one open alert: `given` sets how things go before the alert shows,
    /// `then` changes them afterwards.
    fileprivate struct ReasonCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let expected: String
        var policy = "pol1"
        var given: @Sendable (inout Driver) -> Void = { _ in }
        var then: @Sendable (inout Driver, WindowToken) -> Void = { _, _ in }
    }

    private static let loadPolicy: @Sendable (inout Driver, WindowToken) -> Void = { d, _ in
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1")))
        d.pump()
    }

    private static func row(
        _ name: String, _ expected: String, policy: String = "pol1",
        given: @escaping @Sendable (inout Driver) -> Void = { _ in },
        then: @escaping @Sendable (inout Driver, WindowToken) -> Void = { _, _ in }
    ) -> ReasonCase {
        ReasonCase(testDescription: name, expected: expected, policy: policy, given: given, then: then)
    }

    fileprivate static let reasonCases: [ReasonCase] = [
        row("no policy yet", "no policy is loaded", policy: ""),
        row(
            "policy arrives, deciding", "deciding", policy: "", given: { $0.holdDecides = true },
            then: loadPolicy),
        row(
            "policy arrives, judge asked", "the judge was asked", policy: "",
            given: {
                $0.wantJudge = true
                $0.holdJudges = true
            }, then: loadPolicy),
        row(
            "policy stops loading", "the policy does not load: broken",
            then: { d, _ in d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "broken"))) }),
        row(
            "verification fails", "not verified: busy",
            given: { $0.verifyHook = { _ in .unverified("busy", process: nil) } }),
        row(
            "verification recovers", "deciding",
            given: {
                $0.verifyScript = [.unverified("busy", process: nil)]
                $0.holdDecides = true
            }, then: { d, _ in d.tick(seconds: 1) }),
        row(
            "judge failed", "judge failed: gateway down",
            given: {
                $0.wantJudge = true
                $0.judgeAnswers = [.failed("down")]
            }),
        row(
            "judge asked again", "the judge was asked",
            given: {
                $0.wantJudge = true
                $0.holdJudges = true
            },
            then: { d, _ in
                d.releaseJudge([.failed("down")])
                d.tick(seconds: 2)
            }),
        row("press out", "pressing Allow"),
        row(
            "owner is busy", "you are using the mouse or the alert",
            then: { d, _ in d.reportManualPress(.notPressed(.held(.pointerMoved))) }),
        row(
            "stopped with a decision", "Coral is stopped: invented",
            then: { d, _ in
                d.send(.stopChanged(reason: "invented"))
                d.reportManualPress(.notPressed(.busy))
                d.tick(seconds: 1)
                d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
                d.pump()
            }),
        row(
            "stop cleared", "pressing Allow",
            then: { d, _ in
                d.send(.stopChanged(reason: "invented"))
                d.reportManualPress(.notPressed(.changed("invented")))
                d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
                d.pump()
                d.send(.stopChanged(reason: nil))
                d.pump()
            }),
        row("locked", "the screen is locked", then: { d, _ in d.send(.session(.locked)) }),
        row(
            "unlocked again", "pressing Allow",
            then: { d, _ in
                d.send(.session(.locked))
                d.send(.session(.usable))
                d.pump()
            }),
        row(
            "permission lost", "no permission for LuLu",
            then: { d, _ in
                d.listOverride = .failure(.noPermission)
                d.tick(seconds: 1)
            }),
        row(
            "unreadable", "not readable: invented", given: { $0.holdDecides = true },
            then: { d, w in
                d.readMode[w] = .reading(.unreadable(w, "invented"))
                d.tick(seconds: 1)
            }),
        row(
            "readable again", "deciding", given: { $0.holdDecides = true },
            then: { d, w in
                d.readMode[w] = .reading(.unreadable(w, "invented"))
                d.tick(seconds: 1)
                d.readMode[w] = nil
                d.tick(seconds: 1)
            }),
        row(
            "program ended", "the program has ended", given: { $0.holdDecides = true },
            then: { d, _ in
                d.exited.insert(4242)
                d.tick(seconds: 1)
            }),
        row(
            "details closed by the owner", "details closed",
            given: { $0.holdDecides = true },
            then: { d, w in
                d.collapsed[w] = (name: "tool", endpoint: "example.com")
                d.tick(seconds: 1)
            }),
    ]

    @Test("status says why an open alert is open now", arguments: reasonCases)
    fileprivate func openReasonFollowsState(_ row: ReasonCase) {
        var d = Driver()
        row.given(&d)
        d.start(policy: row.policy)
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        row.then(&d, w)
        #expect(d.summary(w)?.standing == .open)
        #expect(d.summary(w)?.reason == row.expected)
    }

    @Test("A cause that stays is logged once, not at every tick")
    func oneNotePerChange() {
        var d = Driver()
        d.autoPress = .notPressed(.held(.pointerMoved))
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        for _ in 0..<10 { d.tick(seconds: 1) }
        #expect(d.presses.count > 5)
        let notes = d.allEffects.compactMap { if case .note(_, let why) = $0 { why } else { nil } }
        #expect(notes.filter { $0 == "you are using the mouse or the alert" }.count == 1)
        #expect(notes.count <= 5, "\(notes)")
    }

    @Test func decidedAllowIsPressedAndConfirmed() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-1")
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.presses.count == 1)
        #expect(
            d.presses[0].purpose
                == .answer(d.defaultDecision, makeProgram(path: "/opt/invented/tool", pid: 4242)))
        #expect(d.records.count == 1)
        #expect(d.records[0].outcome == .pressed(.allow))
        #expect(d.records[0].savedRuleID == "rule-1")
        #expect(d.standing(w) == .pressed)
        #expect(d.allEffects.contains(.retireIntent(operation: "op-1")))
    }

    @Test(arguments: [63, 10_800])
    func f01_decisionMadeThenLongLockStillPressesOnce(afterSeconds: Int) {
        var d = Driver()
        d.start()
        let a = token(1)
        let b = token(2)
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 4101, stamp: "10:00:01"))
        d.addWindow(b, snapshot: makeSnapshot(b, pid: 4102, stamp: "10:00:02"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == a)
        d.send(.session(.locked))
        d.tick(seconds: afterSeconds)
        #expect(d.presses.filter { $0.snapshot.id.window == b }.isEmpty)
        d.send(.session(.usable))
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == b)
        d.reportManualPress(.confirmed(savedRuleID: "rule-b"))
        #expect(d.presses.filter { $0.snapshot.id.window == b }.count == 1)
        #expect(d.records(for: b).filter { $0.outcome == .pressed(.allow) }.count == 1)
        #expect(d.standing(b) == .pressed)
    }

    @Test func f02_judgeCallsSurviveLock() {
        var d = Driver()
        d.wantJudge = true
        d.holdJudges = true
        d.autoPress = .confirmed(savedRuleID: "rule-j")
        d.start()
        for i in 0..<8 {
            let w = token(UInt64(10 + i))
            d.addWindow(
                w,
                snapshot: makeSnapshot(
                    w, pid: Int32(4200 + i), host: "host\(i).example", stamp: "10:01:0\(i)"))
        }
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 8)
        d.send(.session(.locked))
        d.tick(seconds: 5)
        d.send(.session(.usable))
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 8)
        while !d.pendingJudges.isEmpty {
            d.releaseJudge([.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))])
        }
        #expect(d.records.filter { $0.outcome == .pressed(.allow) }.count == 8)
    }

    @Test func f03_emptyReadsBetweenDecisionAndPressNeverFinish() {
        var d = Driver()
        d.start()
        let a = token(1)
        let b = token(2)
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 4301, stamp: "10:02:01"))
        d.addWindow(b, snapshot: makeSnapshot(b, pid: 4302, stamp: "10:02:02"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        d.listOverride = .success(
            WindowList(lulu: lulu1, windows: [], complete: true, alertOnScreen: true, listedAt: 9))
        for _ in 0..<20 { d.tick(seconds: 1) }
        #expect(d.standing(b) == .open)
        #expect(d.records(for: b).isEmpty)
        d.listOverride = nil
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == b)
        d.reportManualPress(.confirmed(savedRuleID: "rule-b"))
        #expect(d.records(for: b).filter { $0.outcome == .pressed(.allow) }.count == 1)
    }

    @Test(arguments: [(4, false), (12, true)])
    func f04_emptyReadsThenWindowBackContinuesSameAlert(seconds: Int, alertOnScreen: Bool) {
        var d = Driver()
        d.start()
        let a = token(1)
        let b = token(2)
        let snapshotB = makeSnapshot(b, pid: 4302, stamp: "10:02:02")
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 4301, stamp: "10:02:01"))
        d.addWindow(b, snapshot: snapshotB)
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let sinceB = d.summary(b)?.since
        d.listOverride = .success(
            WindowList(
                lulu: lulu1, windows: [], complete: true, alertOnScreen: alertOnScreen, listedAt: 9))
        for _ in 0..<seconds { d.tick(seconds: 1) }
        #expect(d.summary(b)?.id == snapshotB.id)
        #expect(d.summary(b)?.since == sinceB)
        #expect(d.records(for: b).isEmpty)
        d.listOverride = nil
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == b)
        d.reportManualPress(.confirmed(savedRuleID: "rule-b"))
        #expect(d.records(for: b).filter { $0.outcome == .pressed(.allow) }.count == 1)
    }

    @Test func f05_ownerAnswersWindowAfterDecision() {
        var d = Driver()
        d.start()
        let a = token(1)
        let b = token(2)
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 4401, stamp: "10:03:01"))
        d.addWindow(b, snapshot: makeSnapshot(b, pid: 4402, stamp: "10:03:02"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        d.windows.removeAll { $0 == b }
        d.readMode[b] = .reading(.unreadable(b, "invented unreadable"))
        for _ in 0..<4 { d.tick(seconds: 1) }
        #expect(d.summary(b) != nil)
        d.tick(seconds: 2)
        #expect(d.summary(b) == nil)
        #expect(d.records(for: b).map(\.outcome) == [.closedBeforeAnswered])
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.presses.filter { $0.snapshot.id.window == b }.isEmpty)
        #expect(d.records(for: b).count == 1)
    }

    @Test func f06_restartBeforeAndAfterJudgeDecidesAgain() {
        let w = token(1)
        let snapshot = makeSnapshot(w)
        var first = Driver()
        first.wantJudge = true
        first.holdJudges = true
        first.start()
        first.addWindow(w, snapshot: snapshot)
        first.tick(seconds: 1)
        #expect(first.pendingJudges.count == 1)
        #expect(first.presses.isEmpty)
        var second = Driver()
        second.autoPress = .confirmed(savedRuleID: "rule-f06")
        second.start()
        second.addWindow(w, snapshot: snapshot)
        second.tick(seconds: 1)
        #expect(second.presses.count == 1)
        #expect(second.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)

        var third = Driver()
        third.wantJudge = true
        third.start(journal: JournalState())
        third.addWindow(w, snapshot: snapshot)
        third.tick(seconds: 1)
        #expect(third.manualPresses.count == 1)
        #expect(third.presses.filter { $0.snapshot.id.window == w }.count == 1)
        var fourth = Driver()
        fourth.autoPress = .confirmed(savedRuleID: "rule-f06")
        fourth.start()
        fourth.addWindow(w, snapshot: snapshot)
        fourth.tick(seconds: 1)
        #expect(fourth.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)
    }

    @Test(arguments: ["program", "window", "policy", "ledger", "lulu", "ownerRules"])
    func f09_singleCheckFailsOnceThenPresses(kind: String) {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-f09")
        let w = token(1)
        let snapshot = makeSnapshot(w)
        if kind == "policy" {
            d.send(.journalLoaded(JournalState()))
            d.send(.session(.usable))
            d.send(.switchChanged(on: true))
            d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "bad file")))
            d.addWindow(w, snapshot: snapshot)
            d.tick(seconds: 1)
            #expect(d.presses.isEmpty)
            #expect(d.standing(w) == .open)
            d.send(.policyChanged(PolicyStatus(fingerprint: "pol1")))
            d.tick(seconds: 1)
            #expect(d.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)
            #expect(d.records(for: w).count == 1)
            return
        }
        d.start()
        switch kind {
        case "program":
            d.verifyScript = [.unverified("signature check failed", process: nil)]
        case "window":
            d.readScript[w] = [.reading(.unreadable(w, "invented unreadable"))]
        case "ledger":
            d.decideScript = [.retry(.unavailable("ledger unreadable"))]
        case "lulu":
            d.listScript = [.failure(.untrustedLuLu("invented check failed"))]
        case "ownerRules":
            d.pressScript = [.notPressed(.unavailable("owner rules unreadable"))]
        default:
            break
        }
        d.addWindow(w, snapshot: snapshot)
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        #expect(d.presses.filter { $0.snapshot.id.window == w }.count >= 1)
        #expect(d.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)
        #expect(d.records(for: w).count == 1)
    }

    @Test func f13f14_switchedOffRecordsWouldPressAndSwitchOnPresses() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-f14")
        d.start(switchOn: false)
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.presses.isEmpty)
        #expect(d.records(for: w).map(\.outcome) == [.wouldPress(.allow)])
        #expect(d.standing(w) == .left(.switchedOff))
        d.send(.switchChanged(on: true))
        d.pump()
        d.tick(seconds: 1)
        #expect(d.presses.count == 1)
        #expect(d.records(for: w).map(\.outcome) == [.wouldPress(.allow), .pressed(.allow)])
        #expect(d.standing(w) == .pressed)
    }

    @Test func f15_judgeFailuresRetryAfter1_3_30Seconds() {
        var d = Driver()
        d.wantJudge = true
        d.autoPress = .confirmed(savedRuleID: "rule-f15")
        let failed: [JudgeOutcome] = [.failed("gateway timeout")]
        let scores: [JudgeOutcome] = [.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))]
        d.judgeScript = [failed, failed, failed, scores]
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 0)
        #expect(d.judgeAnswerTimes.count == 1)
        #expect(d.standing(w) == .open)
        var steps = 0
        while d.judgeAnswerTimes.count < 4 && steps < 200 {
            d.now = d.now.advanced(by: .milliseconds(500))
            d.send(.tick)
            d.pump()
            steps += 1
            if d.judgeAnswerTimes.count < 4 {
                #expect(d.standing(w) == .open)
            }
        }
        #expect(d.judgeAnswerTimes.count == 4)
        let gaps = zip(d.judgeAnswerTimes, d.judgeAnswerTimes.dropFirst()).map {
            $1.sinceStart - $0.sinceStart
        }
        #expect(gaps == [.seconds(1), .seconds(3), .seconds(30)])
        #expect(d.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)
        #expect(d.standing(w) == .pressed)
    }

    @Test func f16_judgeDownTwentyMinutesRetriesAndNotifiesOnce() {
        var d = Driver()
        d.wantJudge = true
        d.judgeAnswers = [.failed("gateway down")]
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 0)
        for _ in 0..<40 { d.tick(seconds: 30) }
        let outages = d.allEffects.filter { if case .notify(.judgeUnreachable) = $0 { true } else { false } }
        #expect(outages.count == 1)
        #expect(d.book.judgeDownSince != nil)
        #expect(d.judgeAnswerTimes.count >= 6)
        #expect(d.presses.isEmpty)
        #expect(d.standing(w) == .open)
    }

    @Test func f17_leftByJudgeThenProgramEndsClosed() {
        var d = Driver()
        d.wantJudge = true
        d.defaultDecision = Decision(verdict: .leave, source: .judge, reason: "unsure")
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.standing(w) == .left(.decided("unsure")))
        #expect(d.records(for: w).map(\.outcome) == [.left(.decided("unsure"))])
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 74)
        #expect(d.presses.isEmpty)
        d.tick(seconds: 2)
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].purpose == .closeEnded)
        d.reportManualPress(.closed)
        #expect(d.records(for: w).map(\.outcome) == [.left(.decided("unsure")), .closedEnded])
        #expect(d.standing(w) == .pressed)
    }

    @Test func f18_programRelaunchesAfterEndedClose() {
        var d = Driver()
        d.wantJudge = true
        d.holdJudges = true
        d.autoPress = .closed
        d.removeWindowOnPress = true
        d.start()
        let old = token(1)
        d.addWindow(old, snapshot: makeSnapshot(old, stamp: "10:04:01"))
        d.tick(seconds: 1)
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 75)
        #expect(d.records(for: old).map(\.outcome) == [.closedEnded])
        d.tick(seconds: 5)
        d.tick(seconds: 5)
        #expect(d.summary(old) == nil)
        d.exited.remove(4242)
        d.holdJudges = false
        d.wantJudge = false
        d.autoPress = .confirmed(savedRuleID: "rule-new")
        let next = token(2)
        d.addWindow(next, snapshot: makeSnapshot(next, stamp: "10:05:01"))
        d.tick(seconds: 1)
        #expect(d.records(for: next).map(\.outcome) == [.pressed(.allow)])
        #expect(d.presses.filter { $0.purpose == .closeEnded }.count == 1)
        #expect(d.presses.filter { if case .answer = $0.purpose { true } else { false } }.count == 1)
    }

    @Test func f19_twentyFiveEndedAlertsAllClosed() {
        var d = Driver()
        d.autoPress = .closed
        d.removeWindowOnPress = true
        d.start()
        for i in 0..<25 {
            let w = token(UInt64(100 + i))
            let pid = Int32(6000 + i)
            d.addWindow(w, snapshot: makeSnapshot(w, pid: pid, stamp: "10:06:\(i)"))
            d.exited.insert(pid)
        }
        var ticks = 0
        while d.records.filter({ $0.outcome == .closedEnded }).count < 25 && ticks < 40 {
            d.tick(seconds: 5)
            ticks += 1
        }
        #expect(d.records.filter({ $0.outcome == .closedEnded }).count == 25)
        #expect(d.presses.filter { $0.purpose == .closeEnded }.count == 25)
        #expect(d.presses.allSatisfy { $0.purpose == .closeEnded })
        d.tick(seconds: 5)
        d.tick(seconds: 5)
        #expect(d.book.alerts.isEmpty)
    }

    @Test func f29_newConnectionAfterOwnerDeletedRuleIsPressed() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-old")
        d.removeWindowOnPress = true
        d.start()
        let first = token(1)
        d.addWindow(first, snapshot: makeSnapshot(first, stamp: "10:07:01"))
        d.tick(seconds: 1)
        #expect(d.records(for: first).map(\.outcome) == [.pressed(.allow)])
        d.tick(seconds: 5)
        #expect(d.summary(first) == nil)
        d.autoPress = .confirmed(savedRuleID: "rule-new")
        let second = token(2)
        d.addWindow(second, snapshot: makeSnapshot(second, stamp: "10:07:44"))
        d.tick(seconds: 1)
        #expect(d.records(for: second).map(\.outcome) == [.pressed(.allow)])
        #expect(d.presses.count == 2)
    }

    @Test func l01_unlockLivePressFirstThenEndedClosed() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-live")
        d.removeWindowOnPress = true
        d.start()
        d.send(.session(.locked))
        for i in 0..<10 {
            let w = token(UInt64(200 + i))
            d.addWindow(w, snapshot: makeSnapshot(w, pid: Int32(7000 + i), stamp: "10:08:0\(i)"))
        }
        for i in 0..<25 {
            let w = token(UInt64(300 + i))
            let pid = Int32(8000 + i)
            d.addWindow(w, snapshot: makeSnapshot(w, pid: pid, stamp: "10:09:\(i)"))
            d.exited.insert(pid)
        }
        d.send(.session(.usable))
        d.tick(seconds: 1)
        #expect(d.records.filter { $0.outcome == .pressed(.allow) }.count == 10)
        #expect(d.presses.filter { $0.purpose == .closeEnded }.isEmpty)
        d.autoPress = .closed
        d.tick(seconds: 1)
        var ticks = 0
        while d.records.filter({ $0.outcome == .closedEnded }).count < 25 && ticks < 30 {
            d.tick(seconds: 5)
            ticks += 1
        }
        #expect(d.records.filter { $0.outcome == .closedEnded }.count == 25)
        let firstClose = d.allEffects.firstIndex { effect in
            if case .press(let order) = effect { return order.purpose == .closeEnded }
            return false
        }
        let livePresses = d.allEffects.indices.filter { index in
            if case .press(let order) = d.allEffects[index] { return order.purpose != .closeEnded }
            return false
        }
        #expect(firstClose != nil)
        #expect(livePresses.allSatisfy { $0 < firstClose! })
    }

    @Test func l02_twentyHangingJudgesPolicyAlertPressesMeanwhile() {
        var d = Driver()
        d.holdJudges = true
        d.autoPress = .confirmed(savedRuleID: "rule-l02")
        d.decideHook = { input in
            if input.snapshot.endpoint.shown == "policy.example" {
                return .decided(Decision(verdict: .allow, source: .policy, reason: "fixed"))
            }
            return nil
        }
        d.wantJudge = true
        d.start()
        for i in 0..<20 {
            let w = token(UInt64(400 + i))
            d.addWindow(
                w,
                snapshot: makeSnapshot(w, pid: Int32(8100 + i), host: "slow\(i).example", stamp: "10:10:\(i)")
            )
        }
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 20)
        let policy = token(500)
        d.addWindow(
            policy, snapshot: makeSnapshot(policy, pid: 8200, host: "policy.example", stamp: "10:10:59"))
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 20)
        #expect(d.records(for: policy).map(\.outcome) == [.pressed(.allow)])
        while !d.pendingJudges.isEmpty {
            d.releaseJudge([.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))])
        }
        #expect(d.records.filter { $0.outcome == .pressed(.allow) }.count == 21)
    }

    @Test func l03_slowJudgeThenFixedAllowPressesFirst() {
        var d = Driver()
        d.holdJudges = true
        d.autoPress = .confirmed(savedRuleID: "rule-l03")
        d.decideHook = { input in
            if input.snapshot.endpoint.shown == "fixed.example" {
                return .decided(Decision(verdict: .block, source: .policy, reason: "fixed"))
            }
            return nil
        }
        d.wantJudge = true
        d.start()
        let slow = token(1)
        let fixed = token(2)
        d.addWindow(slow, snapshot: makeSnapshot(slow, pid: 8301, host: "slow.example", stamp: "10:11:01"))
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 1)
        d.addWindow(fixed, snapshot: makeSnapshot(fixed, pid: 8302, host: "fixed.example", stamp: "10:11:02"))
        d.tick(seconds: 1)
        #expect(d.records(for: fixed).map(\.outcome) == [.pressed(.block)])
        #expect(d.presses.first?.snapshot.id.window == fixed)
        d.releaseJudge([.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))])
        #expect(d.records(for: slow).map(\.outcome) == [.pressed(.allow)])
        #expect(d.presses.map(\.snapshot.id.window) == [fixed, slow])
    }

    @Test func l04_thirtyFiveVerificationsFailForTenSecondsThenSucceed() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-l04")
        d.start()
        d.verifyBusyUntil = d.now.advanced(by: .seconds(11))
        for i in 0..<35 {
            let w = token(UInt64(600 + i))
            d.addWindow(w, snapshot: makeSnapshot(w, pid: Int32(8400 + i), stamp: "10:12:\(i)"))
        }
        for _ in 0..<12 { d.tick(seconds: 1) }
        #expect(d.records.filter { $0.outcome == .pressed(.allow) }.count == 35)
        var perWindow: [WindowToken: Int] = [:]
        for ticket in d.allEffects.verifyTickets { perWindow[ticket.alert.window, default: 0] += 1 }
        #expect(perWindow.count == 35)
        #expect(perWindow.values.allSatisfy { $0 <= 14 })
    }

    @Test func staleVerifyAndDecideResultsAreDropped() {
        var d = Driver()
        d.start()
        let w = token(1)
        let snapshot = makeSnapshot(w)
        d.addWindow(w, snapshot: snapshot)
        var fx = d.send(.tick)
        fx = d.send(.windowsListed(.success(d.currentList())))
        fx = d.send(.windowRead(w, .reading(.full(snapshot))))
        let oldVerify = fx.verifyTickets.first
        #expect(oldVerify != nil)
        d.queue = []
        fx = d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
        #expect(fx.verifyTickets.isEmpty)
        fx = d.send(.verified(oldVerify!, .verified(makeProgram(path: snapshot.path, pid: snapshot.pid))))
        #expect(fx.decideTickets.isEmpty)
        #expect(d.standing(w) == .open)
        let newVerify = fx.verifyTickets.first
        #expect(newVerify != nil)
        #expect(newVerify?.policy == "pol2")
        #expect(newVerify != oldVerify)
        d.queue = []
        fx = d.send(.verified(newVerify!, .verified(makeProgram(path: snapshot.path, pid: snapshot.pid))))
        let decideTicket = fx.decideTickets.first
        #expect(decideTicket != nil)
        d.queue = []
        _ = d.send(.ownerDecisionsChanged(revision: 7))
        fx = d.send(.decided(decideTicket!, .decided(d.defaultDecision)))
        #expect(fx.pressOrders.isEmpty)
        #expect(d.standing(w) == .open)
        #expect(d.records(for: w).isEmpty)
    }

    @Test func staleJudgeAndStalePressReportChangeNothing() {
        var d = Driver()
        d.wantJudge = true
        d.holdJudges = true
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 1)
        let judgeTicket = d.pendingJudges[0].0
        _ = d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
        let fx = d.send(
            .judged(judgeTicket, [.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))]))
        #expect(fx.decideTickets.isEmpty)
        #expect(d.standing(w) == .open)
        d.holdJudges = false
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let order = d.manualPresses[0]
        var wrong = order.ticket
        wrong.generation += 99
        let before = d.allEffects.count
        _ = d.send(.pressFinished(PressReport(ticket: wrong, result: .confirmed(savedRuleID: "rule-wrong"))))
        #expect(d.book.slot != nil)
        #expect(d.standing(w) == .open)
        d.queue = []
        _ = d.send(
            .pressFinished(PressReport(ticket: order.ticket, result: .confirmed(savedRuleID: "rule-ok"))))
        #expect(d.book.slot == nil)
        #expect(d.standing(w) == .pressed)
        _ = before
    }

    @Test func duplicateDetailsOpenedMenuStuckDoesNotStop() {
        var d = Driver()
        d.start()
        let w = token(1)
        let snapshot = makeSnapshot(w)
        d.addWindow(w, snapshot: snapshot)
        d.collapsed[w] = (name: "tool", endpoint: "example.com")
        var fx = d.send(.tick)
        fx = d.send(.windowsListed(.success(d.currentList())))
        fx = d.send(.windowRead(w, .reading(.collapsed(w, name: "tool", endpoint: "example.com"))))
        let openTicket = fx.compactMap { if case .openDetails(let ticket, _) = $0 { ticket } else { nil } }
            .first
        #expect(openTicket != nil)
        d.queue = []
        _ = d.send(.detailsOpened(openTicket!, .done))
        let fx2 = d.send(.detailsOpened(openTicket!, .menuStuck))
        #expect(d.book.stopReason == nil)
        #expect(!fx2.contains { if case .stop = $0 { true } else { false } })
        _ = fx
    }

    @Test func collapsedDetailsOpenedOnceThenJudgedAndPressed() {
        var d = Driver()
        d.wantJudge = true
        d.autoPress = .confirmed(savedRuleID: "rule-collapsed")
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.collapsed[w] = (name: "tool", endpoint: "example.com")
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        let opens = d.allEffects.filter { if case .openDetails = $0 { true } else { false } }
        #expect(opens.count == 1)
        #expect(d.allEffects.judgeTickets.count == 1)
        #expect(d.records(for: w).map(\.outcome) == [.pressed(.allow)])
        #expect(d.summary(w)?.id.fingerprint.isEmpty == false)
    }

    @Test func collapsedSwitchedOffHeldAndOwnerClosesAgain() {
        var d = Driver()
        d.detailsResult = .held(.pointerMoved)
        d.start(switchOn: false)
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.collapsed[w] = (name: "tool", endpoint: "example.com")
        d.tick(seconds: 1)
        #expect(d.allEffects.filter { if case .openDetails = $0 { true } else { false } }.isEmpty)
        #expect(d.allEffects.judgeTickets.isEmpty)
        #expect(d.summary(w)?.name == "tool")
        d.send(.switchChanged(on: true))
        d.tick(seconds: 1)
        #expect(d.allEffects.filter { if case .openDetails = $0 { true } else { false } }.count == 1)
        #expect(d.allEffects.judgeTickets.isEmpty)
        #expect(d.presses.isEmpty)
        d.detailsResult = .done
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        d.collapsed[w] = (name: "tool", endpoint: "example.com")
        d.send(.windowRead(w, .reading(.collapsed(w, name: "tool", endpoint: "example.com"))))
        d.queue = []
        d.tick(seconds: 1)
        #expect(d.allEffects.filter { if case .openDetails = $0 { true } else { false } }.count == 2)
    }

    @Test func unreadableWindowIsListedAndRetried() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-unreadable")
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.readMode[w] = .reading(.unreadable(w, "invented broken tree"))
        d.tick(seconds: 1)
        #expect(d.summary(w) != nil)
        #expect(d.standing(w) == .open)
        #expect(d.summary(w)?.reason.contains("not readable") == true)
        #expect(d.presses.isEmpty)
        #expect(d.allEffects.judgeTickets.isEmpty)
        d.readMode[w] = nil
        d.tick(seconds: 1)
        #expect(d.records(for: w).map(\.outcome) == [.pressed(.allow)])
    }

    @Test func replacementByFingerprintEndsOldAlert() {
        var d = Driver()
        d.start()
        let a = token(1)
        let w = token(2)
        let oldSnapshot = makeSnapshot(w, pid: 8502, stamp: "10:13:01")
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 8501, stamp: "10:13:00"))
        d.addWindow(w, snapshot: oldSnapshot)
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let newSnapshot = makeSnapshot(w, pid: 8502, stamp: "10:13:30")
        d.snapshots[w] = newSnapshot
        d.moveClock(seconds: 3)
        d.send(.windowRead(w, .reading(.full(newSnapshot))))
        #expect(d.book.alerts.contains { $0.id == oldSnapshot.id } == false)
        #expect(d.summary(w)?.id == newSnapshot.id)
        #expect(d.summary(w)?.since == d.now)
        #expect(d.records.filter { $0.alert == oldSnapshot.id }.map(\.outcome) == [.closedBeforeAnswered])
        d.pump()
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.presses.filter { $0.snapshot.id == oldSnapshot.id }.isEmpty)
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id == newSnapshot.id)
    }

    @Test func replacementByCollapsedNameEndsOldAlert() {
        var d = Driver()
        d.detailsResult = .held(.pointerMoved)
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.collapsed[w] = (name: "tool", endpoint: "example.com")
        d.tick(seconds: 1)
        d.collapsed[w] = (name: "other", endpoint: "example.com")
        d.tick(seconds: 1)
        #expect(d.summary(w)?.name == "other")
        #expect(d.records(for: w).map(\.outcome) == [.closedBeforeAnswered])
        #expect(d.presses.isEmpty)
    }

    @Test func luluRestartEndsOldAlertsAndStartsNew() {
        var d = Driver()
        d.start()
        let old1 = token(1)
        let old2 = token(2)
        d.addWindow(old1, snapshot: makeSnapshot(old1, pid: 8601, stamp: "10:14:01"))
        d.addWindow(old2, snapshot: makeSnapshot(old2, pid: 8602, stamp: "10:14:02"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let fresh = token(3, lulu: lulu2)
        let freshSnapshot = makeSnapshot(fresh, pid: 8603, stamp: "10:14:03")
        d.currentLulu = lulu2
        d.windows = [fresh]
        d.snapshots = [fresh: freshSnapshot]
        d.collapsed = [:]
        d.readMode = [:]
        d.tick(seconds: 1)
        #expect(d.allEffects.contains(.reportLuLuRestart))
        #expect(d.summary(old2) == nil)
        #expect(d.summary(fresh)?.id == freshSnapshot.id)
        #expect(d.records.filter { $0.alert.window == old2 }.map(\.outcome) == [.closedBeforeAnswered])
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == old1)
        d.reportManualPress(.confirmed(savedRuleID: "rule-old1"))
        #expect(d.summary(old1) == nil)
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == fresh)
    }

    @Test func goneInvalidShortcutAndPartialListRestartsTimer() {
        var d = Driver()
        d.start()
        let holder = token(1)
        let w = token(2)
        d.addWindow(holder, snapshot: makeSnapshot(holder, pid: 8701, stamp: "10:15:00"))
        d.addWindow(w, snapshot: makeSnapshot(w, pid: 8702, stamp: "10:15:01"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        d.windows.removeAll { $0 == w }
        d.listOverride = .success(d.currentList())
        d.readMode[w] = .invalid
        d.tick(seconds: 1)
        #expect(d.summary(w) == nil)
        #expect(d.records(for: w).map(\.outcome) == [.closedBeforeAnswered])

        var e = Driver()
        e.start()
        e.addWindow(holder, snapshot: makeSnapshot(holder, pid: 8701, stamp: "10:15:00"))
        e.addWindow(w, snapshot: makeSnapshot(w, pid: 8702, stamp: "10:15:01"))
        e.tick(seconds: 1)
        e.windows.removeAll { $0 == w }
        e.readMode[w] = .reading(.unreadable(w, "invented unreadable"))
        for _ in 0..<3 { e.tick(seconds: 1) }
        #expect(e.summary(w) != nil)
        e.listOverride = .success(e.currentList(complete: false))
        e.tick(seconds: 1)
        e.listOverride = .success(e.currentList())
        for _ in 0..<4 { e.tick(seconds: 1) }
        #expect(e.summary(w) != nil)
        e.tick(seconds: 1)
        #expect(e.summary(w) != nil)
        e.tick(seconds: 1)
        #expect(e.summary(w) == nil)
    }

    @Test func storageFailureStopsOnceAndBlocksPress() {
        var d = Driver()
        d.start()
        let a = token(1)
        let w = token(2)
        d.addWindow(a, snapshot: makeSnapshot(a, pid: 8801, stamp: "10:16:00"))
        d.addWindow(w, snapshot: makeSnapshot(w, pid: 8802, stamp: "10:16:01"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let fx = d.send(.storageFailed("invented disk full"))
        #expect(fx.contains { if case .stop = $0 { true } else { false } })
        #expect(d.book.stopReason != nil)
        d.queue = []
        let fx2 = d.send(.storageFailed("invented disk full"))
        #expect(!fx2.contains { if case .stop = $0 { true } else { false } })
        d.reportManualPress(.confirmed(savedRuleID: "rule-a"))
        #expect(d.presses.filter { $0.snapshot.id.window == w }.isEmpty)
        #expect(d.standing(w) == .open)
    }

    @Test func notPressedWithLeakedOperationRetiresTheIntent() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let order = d.manualPresses[0]
        // The press aborted and its own intent removal failed, so the report still
        // carries the operation. The book must retire it: succeeding clears the wedge,
        // failing becomes the listener's storageFailed stop.
        let fx = d.send(
            .pressFinished(
                PressReport(
                    ticket: order.ticket, result: .notPressed(.changed("invented change")),
                    operation: "op-leaked", ledgerID: 7)))
        #expect(fx.contains(.retireIntent(operation: "op-leaked")))
        #expect(d.standing(w) == .open)
    }

    @Test func journalDamagedBlocksPressUntilLoaded() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-journal")
        d.send(.journalDamaged("invented torn file"))
        d.send(.session(.usable))
        d.send(.switchChanged(on: true))
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1")))
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.summary(w) != nil)
        #expect(d.presses.isEmpty)
        #expect(d.standing(w) == .open)
        d.send(.journalLoaded(JournalState()))
        d.tick(seconds: 1)
        #expect(d.records(for: w).map(\.outcome) == [.pressed(.allow)])
    }

    @Test func unclearTwinsNeitherPressedAndMarksForgottenWhenGone() {
        let probe = makeSnapshot(token(1), pid: 8901, stamp: "10:17:01")
        let mark = PressedMark(lulu: lulu1, fingerprint: probe.id.fingerprint)
        var d = Driver()
        d.start(journal: JournalState(intent: nil, watches: [], pressed: [mark]))
        let w1 = token(1)
        let w2 = token(2)
        d.addWindow(w1, snapshot: probe)
        d.addWindow(w2, snapshot: makeSnapshot(w2, pid: 8901, stamp: "10:17:01"))
        d.tick(seconds: 1)
        #expect(d.standing(w1) == .left(.unclearTwin))
        #expect(d.standing(w2) == .left(.unclearTwin))
        #expect(d.presses.isEmpty)
        #expect(d.book.oldMarks.count == 1)
        d.windows.removeAll { $0 == w1 }
        d.readMode[w1] = .reading(.unreadable(w1, "invented unreadable"))
        for _ in 0..<6 { d.tick(seconds: 1) }
        #expect(d.summary(w1) == nil)
        #expect(d.book.oldMarks.count == 1)
        #expect(d.standing(w2) == .left(.unclearTwin))
        d.windows.removeAll { $0 == w2 }
        d.readMode[w2] = .reading(.unreadable(w2, "invented unreadable"))
        for _ in 0..<6 { d.tick(seconds: 1) }
        #expect(d.book.oldMarks.isEmpty)
        let forgets = d.allEffects.filter {
            if case .forgetPressed(let m) = $0 { return m == mark }
            return false
        }
        #expect(forgets.count == 1)
    }

    @Test func aPressedMarkStaysUntilItsWindowIsGone() {
        var d = Driver()
        d.start()
        d.autoPress = .confirmed(savedRuleID: "rule")
        let w = token(1)
        let first = makeSnapshot(w, stamp: "10:00:01")
        let second = makeSnapshot(w, stamp: "10:00:02")
        d.addWindow(w, snapshot: first)
        for _ in 0..<2 { d.tick(seconds: 1) }
        d.snapshots[w] = second
        for _ in 0..<3 { d.tick(seconds: 1) }
        d.snapshots[w] = first
        for _ in 0..<3 { d.tick(seconds: 1) }
        #expect(d.presses.map(\.snapshot.id) == [first.id, second.id])
        #expect(d.standing(w) == .pressed)
        func forgotten() -> [String] {
            d.allEffects.compactMap {
                if case .forgetPressed(let mark) = $0 { mark.fingerprint } else { nil }
            }
        }
        #expect(forgotten().isEmpty)
        d.windows = []
        d.readMode[w] = .invalid
        for _ in 0..<7 { d.tick(seconds: 1) }
        #expect(d.summary(w) == nil)
        #expect(Set(forgotten()) == [first.id.fingerprint, second.id.fingerprint])
        #expect(forgotten().count == 2)
    }

    @Test func onlyAnotherShownTextInAPressedWindowIsNeverPressedAgain() {
        var d = Driver()
        d.start()
        d.autoPress = .confirmed(savedRuleID: "rule")
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        for _ in 0..<2 { d.tick(seconds: 1) }
        d.snapshots[w] = makeSnapshot(w, host: "other.example")
        for _ in 0..<4 { d.tick(seconds: 1) }
        #expect(d.presses.count == 1)
        #expect(d.standing(w) == .open)
        #expect(d.summary(w)?.reason == "already pressed; only what it shows changed, so never again")
        // Also after a new policy.
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
        for _ in 0..<3 { d.tick(seconds: 1) }
        #expect(d.presses.count == 1)
        // Another window is judged on its own, and so is another time stamp in this one.
        d.addWindow(token(2), snapshot: makeSnapshot(token(2), host: "other.example"))
        for _ in 0..<2 { d.tick(seconds: 1) }
        #expect(d.presses.count == 2)
        d.snapshots[w] = makeSnapshot(w, host: "other.example", stamp: "10:00:02")
        for _ in 0..<3 { d.tick(seconds: 1) }
        #expect(d.presses.count == 3)
    }

    @Test func identicalTwinsShareJudgeAndPressSeparately() {
        var d = Driver()
        d.wantJudge = true
        d.autoPress = .confirmed(savedRuleID: "rule-twin")
        d.start()
        let w1 = token(1)
        let w2 = token(2)
        d.addWindow(w1, snapshot: makeSnapshot(w1, pid: 8951, stamp: "10:18:01"))
        d.addWindow(w2, snapshot: makeSnapshot(w2, pid: 8951, stamp: "10:18:01"))
        d.tick(seconds: 1)
        #expect(d.allEffects.judgeTickets.count == 1)
        #expect(d.records.filter { $0.outcome == .pressed(.allow) }.count == 2)
        #expect(Set(d.presses.map(\.snapshot.id.window)) == [w1, w2])
    }

    @Test func processIdentityChangeIsLeftForGood() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-id")
        d.start()
        let w = token(1)
        let snapshot = makeSnapshot(w)
        d.addWindow(w, snapshot: snapshot)
        d.holdJudges = true
        d.wantJudge = true
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 1)
        let other = ProcessIdentity(pid: 4242, startSeconds: 999, startMicroseconds: 0)
        d.verifyScript = [.unverified("invented other process", process: other)]
        d.send(.ownerDecisionsChanged(revision: 3))
        d.tick(seconds: 1)
        #expect(d.standing(w) == .left(.processChanged))
        #expect(d.records(for: w).map(\.outcome) == [.left(.processChanged)])
        #expect(d.presses.isEmpty)
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol9")))
        d.send(.switchChanged(on: false))
        d.send(.switchChanged(on: true))
        d.tick(seconds: 1)
        #expect(d.standing(w) == .left(.processChanged))
        #expect(d.records(for: w).count == 1)

        var e = Driver()
        e.start()
        e.addWindow(w, snapshot: snapshot)
        e.verifyScript = [
            .startedAfterAlert(ProcessIdentity(pid: 4242, startSeconds: 500, startMicroseconds: 0))
        ]
        e.tick(seconds: 1)
        #expect(e.standing(w) == .left(.processChanged))
        #expect(e.presses.isEmpty)
    }

    @Test func changedIdentityLeftIsClosedWhenProgramEnds() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.verifyScript = [
            .startedAfterAlert(ProcessIdentity(pid: 4242, startSeconds: 500, startMicroseconds: 0))
        ]
        d.tick(seconds: 1)
        #expect(d.standing(w) == .left(.processChanged))
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 75)
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].purpose == .closeEnded)
        d.reportManualPress(.closed)
        #expect(d.records(for: w).map(\.outcome) == [.left(.processChanged), .closedEnded])
    }

    @Test("C12.5: a name shown for the same process 600 s ago is still a candidate, at 601 s it is not")
    func shownNameLastsTenMinutesForItsProcessOnly() {
        var d = Driver()
        d.holdDecides = true
        d.start()
        let named = token(1)
        d.addWindow(
            named, snapshot: makeSnapshot(named, pid: 4242, host: "shown.example", stamp: "10:00:01"))
        d.tick(seconds: 1)
        // The same process, 600 seconds after the name was shown.
        let atLimit = token(2)
        d.addWindow(
            atLimit,
            snapshot: makeSnapshot(atLimit, pid: 4242, host: "198.51.100.44", stamp: "10:00:02"))
        d.tick(seconds: 600)
        #expect(
            d.pendingDecides.first { $0.1.snapshot.id.window == atLimit }?.1.shownNames
                == ["shown.example"])
        // Another process of the same program, and another program altogether.
        let otherProcess = token(3)
        d.addWindow(
            otherProcess,
            snapshot: makeSnapshot(
                otherProcess, pid: 4243, host: "198.51.100.44", stamp: "10:00:03"))
        let otherProgram = token(4)
        d.addWindow(
            otherProgram,
            snapshot: makeSnapshot(
                otherProgram, pid: 4244, path: "/opt/invented/other", host: "198.51.100.44",
                stamp: "10:00:04"))
        d.tick(seconds: 0)
        #expect(d.pendingDecides.first { $0.1.snapshot.id.window == otherProcess }?.1.shownNames == [])
        #expect(d.pendingDecides.first { $0.1.snapshot.id.window == otherProgram }?.1.shownNames == [])
        // The same process again, 601 seconds after the name was shown.
        let pastLimit = token(5)
        d.addWindow(
            pastLimit,
            snapshot: makeSnapshot(pastLimit, pid: 4242, host: "198.51.100.44", stamp: "10:00:05"))
        d.tick(seconds: 1)
        #expect(d.pendingDecides.first { $0.1.snapshot.id.window == pastLimit }?.1.shownNames == [])
    }

    @Test func unknownEndpointIsLeftWithoutVerification() {
        var d = Driver()
        d.start(switchOn: false)
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w, host: "unknown"))
        d.tick(seconds: 1)
        #expect(d.standing(w) == .left(.noEndpoint))
        #expect(d.records(for: w).map(\.outcome) == [.left(.noEndpoint)])
        #expect(d.allEffects.verifyTickets.isEmpty)
        #expect(d.allEffects.judgeTickets.isEmpty)
        #expect(d.presses.isEmpty)
    }

    @Test func policyProblemNotifiesOncePerOutage() {
        var d = Driver()
        d.start()
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "bad one")))
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "bad two")))
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1")))
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "bad three")))
        let notices = d.allEffects.filter { if case .notify(.policyRefused) = $0 { true } else { false } }
        #expect(notices.count == 2)
        #expect(d.book.policy.problem == "bad three")
    }

    @Test func permissionLostNotifiesOnceAndRecovers() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule-perm")
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.listScript = [.failure(.noPermission), .failure(.noPermission)]
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        let lost = d.allEffects.filter { $0 == .notify(.permissionLost) }
        #expect(lost.count == 1)
        #expect(d.summary(w) == nil)
        #expect(d.presses.isEmpty)
        d.tick(seconds: 1)
        #expect(d.records(for: w).map(\.outcome) == [.pressed(.allow)])
    }

    @Test func pressHeldKeepsDecisionChangedDecidesAgain() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let decidesBefore = d.allEffects.decideTickets.count
        d.reportManualPress(.notPressed(.held(.pointerMoved)))
        #expect(d.manualPresses.isEmpty)
        #expect(d.allEffects.decideTickets.count == decidesBefore)
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        #expect(d.allEffects.decideTickets.count == decidesBefore)
        d.reportManualPress(.notPressed(.changed("invented scope change")))
        #expect(d.manualPresses.isEmpty)
        d.tick(seconds: 1)
        #expect(d.allEffects.decideTickets.count == decidesBefore + 1)
        #expect(d.manualPresses.count == 1)
        d.reportManualPress(.confirmed(savedRuleID: "rule-held"))
        #expect(d.records(for: w).filter { $0.outcome == .pressed(.allow) }.count == 1)
    }

    @Test(arguments: ["the policy", "the switch", "an owner decision"], ["held", "busy"])
    func aChangeDuringAHinderedPressIsWorkedOutAgainAtOnce(change: String, hindrance: String) {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let before = (d.allEffects.verifyTickets.count, d.allEffects.decideTickets.count)
        switch change {
        case "the policy": d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
        case "the switch":
            d.send(.switchChanged(on: false))
            d.send(.switchChanged(on: true))
        default: d.send(.ownerDecisionsChanged(revision: 9))
        }
        // No tick: the report alone takes it up again.
        d.reportManualPress(.notPressed(hindrance == "held" ? .held(.pointerMoved) : .busy))
        #expect(d.allEffects.verifyTickets.count == before.0 + 1)
        #expect(d.allEffects.decideTickets.count == before.1 + 1)
        #expect(d.manualPresses.count == 1)
    }

    @Test("a watch held in memory survives a journal taken up again without it")
    func aLoadedJournalNeverDropsAHeldWatch() {
        var d = Driver()
        let watch = Watch(
            operation: "op-held", path: "/opt/invented/tool", ruleIDsBefore: [],
            until: Date(timeIntervalSince1970: 1_900_000_000))
        d.start(journal: JournalState(watches: [watch]))
        d.send(.journalDamaged("invented damage"))
        d.send(.journalLoaded(JournalState()))
        d.watchResult = .ruleAppeared("late-rule")
        d.tick(seconds: 6)
        #expect(d.book.stopReason?.contains("late-rule") == true)
    }

    @Test func pressOwnerRuleLeavesAndEndedRefusalNeverRetries() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        d.reportManualPress(.notPressed(.ownerRule("your permanent block")))
        #expect(d.standing(w) == .left(.ownerRule("your permanent block")))
        #expect(d.records(for: w).map(\.outcome) == [.left(.ownerRule("your permanent block"))])
        d.tick(seconds: 5)
        #expect(d.presses.count == 1)

        var e = Driver()
        e.start()
        let v = token(2)
        e.addWindow(v, snapshot: makeSnapshot(v, pid: 4243, stamp: "10:19:01"))
        e.exited.insert(4243)
        e.tick(seconds: 1)
        e.tick(seconds: 1)
        e.tick(seconds: 75)
        #expect(e.manualPresses.count == 1)
        #expect(e.manualPresses[0].purpose == .closeEnded)
        e.reportManualPress(.notPressed(.ownerRule("your permanent allow")))
        e.tick(seconds: 30)
        #expect(e.presses.count == 1)
    }

    @Test func aRefusalBeforeTheButtonLeavesTheAlertOpenAndTriesAgain() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        d.reportManualPress(.notPressed(.refused("no Remote Endpoint menu item")))
        #expect(d.standing(w) == .open)
        #expect(d.summary(w)?.reason == "a control refused: no Remote Endpoint menu item")
        #expect(d.records(for: w).isEmpty)
        d.tick(seconds: 1)
        #expect(d.presses.count == 2)
    }

    @Test func aRefusedCloseOfAnEndedProgramIsTriedAgainAtThePace() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        d.tick(seconds: 75)
        d.reportManualPress(.notPressed(.refused("the Once duration did not take")))
        #expect(d.presses.count == 1)
        d.tick(seconds: 5)
        #expect(d.presses.count == 2)
        #expect(d.presses[1].purpose == .closeEnded)
    }

    @Test func aDisabledControlHoldsThePressUntilAReadingShowsItEnabled() {
        var d = Driver()
        d.start()
        let w = token(1)
        var snapshot = makeSnapshot(w)
        snapshot.disabled = [.allow]
        d.addWindow(w, snapshot: snapshot)
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        #expect(d.presses.isEmpty)
        #expect(d.standing(w) == .open)
        #expect(d.summary(w)?.reason == "the Allow button is disabled")
        #expect(d.records(for: w).isEmpty)
        snapshot.disabled = [.block]
        d.snapshots[w] = snapshot
        d.tick(seconds: 1)
        #expect(d.presses.count == 1)
    }

    @Test func aDecisionHeldByADisabledControlIsNotMadeAgain() {
        var d = Driver()
        d.start()
        let w = token(1)
        var snapshot = makeSnapshot(w)
        snapshot.disabled = [.allow]
        d.wantJudge = true
        d.addWindow(w, snapshot: snapshot)
        for _ in 0..<3 { d.tick(seconds: 1) }
        let asked = (d.allEffects.judgeTickets.count, d.allEffects.decideTickets.count)
        #expect(asked.0 == 1)
        for _ in 0..<10 { d.tick(seconds: 61) }
        #expect((d.allEffects.judgeTickets.count, d.allEffects.decideTickets.count) == asked)
        d.snapshots[w] = makeSnapshot(w)
        for _ in 0..<2 { d.tick(seconds: 1) }
        #expect(d.presses.count == 1)
        #expect((d.allEffects.judgeTickets.count, d.allEffects.decideTickets.count) == asked)
    }

    @Test(arguments: ["a new reading", "the policy", "the switch", "an owner decision", "five minutes"])
    func threeRefusalsRestTheControls(until: String) {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.autoPress = .notPressed(.refused("no such item"))
        for _ in 0..<60 { d.tick(seconds: 1) }
        #expect(d.presses.count == 3)
        #expect(d.standing(w) == .open)
        let rested = "a control refused: no such item; refused 3 times in a row"
        #expect(d.summary(w)?.reason.hasPrefix(rested) == true)
        // Another alert goes on meanwhile.
        d.autoPress = .confirmed(savedRuleID: "rule")
        d.addWindow(token(2), snapshot: makeSnapshot(token(2), pid: 5000))
        for _ in 0..<3 { d.tick(seconds: 1) }
        #expect(d.presses.count == 4)
        #expect(d.standing(token(2)) == .pressed)
        switch until {
        case "a new reading":
            var changed = makeSnapshot(w)
            changed.duration = .once
            d.snapshots[w] = changed
        case "the policy": d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
        case "the switch":
            d.send(.switchChanged(on: false))
            d.send(.switchChanged(on: true))
        case "an owner decision": d.send(.ownerDecisionsChanged(revision: 9))
        default: d.moveClock(seconds: 241)
        }
        for _ in 0..<3 { d.tick(seconds: 1) }
        #expect(d.presses.count == 5)
    }

    @Test func pressMenuStuckStopsWithoutRecord() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.tick(seconds: 1)
        d.reportManualPress(.menuStuck)
        #expect(d.book.stopReason != nil)
        #expect(d.records(for: w).isEmpty)
        #expect(d.standing(w) == .open)
        #expect(d.book.slot == nil)
        let fx = d.send(.stopChanged(reason: nil))
        _ = fx
        d.queue = []
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
    }

    @Test func closeUnprovenRecordsWatchAndRuleAppearedStops() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w))
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        d.tick(seconds: 75)
        #expect(d.manualPresses.count == 1)
        let watch = Watch(
            operation: "watch-1", path: "/opt/invented/tool", ruleIDsBefore: ["r0"],
            until: Date(timeIntervalSince1970: 86_400))
        d.reportManualPress(.closeUnproven(watch))
        #expect(d.book.stopReason == nil)
        #expect(d.records(for: w).map(\.outcome) == [.unconfirmed("the close is not proven")])
        #expect(d.standing(w) == .pressed)
        #expect(d.allEffects.contains(.addWatch(watch)))
        d.watchResult = .clear
        d.tick(seconds: 5)
        #expect(d.allEffects.contains(.checkWatch(watch)))
        d.watchResult = .ruleAppeared("invented new block")
        d.tick(seconds: 5)
        #expect(d.book.stopReason != nil)
        #expect(d.allEffects.contains(.endWatch(operation: "watch-1")))
    }

    @Test func pressQueueTieByNumberThenOldestDecisionFirst() {
        var d = Driver()
        d.start()
        let holder = token(1)
        let low = token(2)
        let high = token(3)
        d.addWindow(holder, snapshot: makeSnapshot(holder, pid: 9001, stamp: "10:20:00"))
        d.addWindow(low, snapshot: makeSnapshot(low, pid: 9002, stamp: "10:20:01"))
        d.addWindow(high, snapshot: makeSnapshot(high, pid: 9003, stamp: "10:20:02"))
        d.tick(seconds: 1)
        #expect(d.manualPresses.count == 1)
        let firstWindow = d.manualPresses[0].snapshot.id.window
        let remaining = [holder, low, high].filter { $0 != firstWindow }
        d.reportManualPress(.confirmed(savedRuleID: "rule-first"))
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == remaining.min { $0.number < $1.number })
        d.reportManualPress(.confirmed(savedRuleID: "rule-second"))
        #expect(d.manualPresses[0].snapshot.id.window == remaining.max { $0.number < $1.number })

        var e = Driver()
        e.start()
        e.addWindow(holder, snapshot: makeSnapshot(holder, pid: 9001, stamp: "10:20:00"))
        e.tick(seconds: 1)
        #expect(e.manualPresses.count == 1)
        e.holdDecides = true
        e.addWindow(low, snapshot: makeSnapshot(low, pid: 9002, stamp: "10:20:01"))
        e.addWindow(high, snapshot: makeSnapshot(high, pid: 9003, stamp: "10:20:02"))
        e.tick(seconds: 1)
        let lowTicket = e.pendingDecides.first { $0.0.alert.window == low }?.0
        let highTicket = e.pendingDecides.first { $0.0.alert.window == high }?.0
        #expect(lowTicket != nil)
        #expect(highTicket != nil)
        _ = e.send(.decided(highTicket!, .decided(e.defaultDecision)))
        e.moveClock(seconds: 5)
        _ = e.send(.decided(lowTicket!, .decided(e.defaultDecision)))
        e.reportManualPress(.confirmed(savedRuleID: "rule-holder"))
        #expect(e.manualPresses.count == 1)
        #expect(e.manualPresses[0].snapshot.id.window == high)
    }

    @Test func judgeQueueByAgeThenNumberWhileLocked() {
        var d = Driver()
        d.start()
        let low = token(1)
        let high = token(2)
        d.addWindow(low, snapshot: makeSnapshot(low, pid: 9101, host: "low.example", stamp: "10:21:01"))
        d.addWindow(high, snapshot: makeSnapshot(high, pid: 9102, host: "high.example", stamp: "10:21:02"))
        d.holdDecides = true
        d.tick(seconds: 1)
        let lowTicket = d.pendingDecides.first { $0.0.alert.window == low }?.0
        let highTicket = d.pendingDecides.first { $0.0.alert.window == high }?.0
        #expect(lowTicket != nil)
        #expect(highTicket != nil)
        _ = d.send(.session(.locked))
        d.queue = []
        let queryHigh = JudgeQuery(
            program: "tool", path: "/opt/invented/tool", signer: .unsigned, host: "high.example", port: 443,
            statement: "s", about: "")
        let queryLow = JudgeQuery(
            program: "tool", path: "/opt/invented/tool", signer: .unsigned, host: "low.example", port: 443,
            statement: "s", about: "")
        _ = d.send(.decided(highTicket!, .needsJudge([queryHigh])))
        d.moveClock(seconds: 10)
        _ = d.send(.decided(lowTicket!, .needsJudge([queryLow])))
        let unlockFx = d.send(.session(.usable))
        #expect(unlockFx.judgeTickets.map(\.alert.window) == [high, low])
    }

    @Test func endedCloseNeverForTruncatedPath() {
        var d = Driver()
        d.start()
        let w = token(1)
        d.addWindow(w, snapshot: makeSnapshot(w, path: "/opt/invented/tool…"))
        d.exited.insert(4242)
        d.tick(seconds: 1)
        d.tick(seconds: 1)
        d.tick(seconds: 90)
        #expect(d.presses.isEmpty)
        #expect(d.standing(w) == .open)
    }

    @Test func endedCloseWaitsWhileLiveAlertIsJudged() {
        var d = Driver()
        d.wantJudge = true
        d.holdJudges = true
        d.decideHook = { input in
            if input.snapshot.pid == 9202 {
                return .decided(Decision(verdict: .leave, source: .policy, reason: "sim left"))
            }
            return nil
        }
        d.start()
        let live = token(1)
        let ended = token(2)
        d.addWindow(live, snapshot: makeSnapshot(live, pid: 9201, host: "live.example", stamp: "10:22:01"))
        d.addWindow(ended, snapshot: makeSnapshot(ended, pid: 9202, stamp: "10:22:02"))
        d.tick(seconds: 1)
        #expect(d.pendingJudges.count == 1)
        d.exited.insert(9202)
        d.tick(seconds: 1)
        d.tick(seconds: 75)
        #expect(d.manualPresses.isEmpty)
        d.releaseJudge([.scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))])
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].snapshot.id.window == live)
        d.reportManualPress(.confirmed(savedRuleID: "rule-live"))
        #expect(d.manualPresses.count == 1)
        #expect(d.manualPresses[0].purpose == .closeEnded)
        #expect(d.manualPresses[0].snapshot.id.window == ended)
    }

    @Test func sameEventsReplayedGiveSameEffects() {
        func run() -> (effects: [Effect], alerts: [AlertSummary]) {
            var d = Driver()
            d.wantJudge = true
            d.autoPress = .confirmed(savedRuleID: "rule-replay")
            d.start()
            let w = token(1)
            d.addWindow(w, snapshot: makeSnapshot(w))
            d.tick(seconds: 1)
            d.tick(seconds: 3)
            return (d.allEffects, d.book.alerts)
        }
        let first = run()
        let second = run()
        #expect(second.effects == first.effects)
        #expect(second.alerts == first.alerts)
    }
}

private struct SimRng {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 33
    }

    mutating func below(_ limit: Int) -> Int { Int(next() % UInt64(limit)) }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
}

private struct SimWindow {
    var token: WindowToken
    var snapshot: AlertSnapshot
    var collapsed = false
    var present = true
    var pid: Int32
}

private enum Pending {
    case list
    case read(WindowToken)
    case openDetails(Ticket)
    case checkProcess(Ticket, Int32)
    case verify(Ticket, VerificationRequest)
    case decide(Ticket, DecisionInput)
    case lookUp(Ticket, NameQuery)
    case judge(Ticket, [JudgeQuery])
    case press(PressOrder)
    case watch(Watch)
}

private struct RandomRun {
    var book = AlertBook()
    var now = Instant(.seconds(0))
    var rng: SimRng
    var windows: [SimWindow]
    var exited: Set<Int32> = []
    var pending: [Pending] = []
    var outstandingPresses: [Ticket] = []
    var performedIDs: Set<AlertID> = []
    var recordsHistory: [AlertRecord] = []
    var session: SessionStatus = .locked
    var switchOn = false
    var stopped = false
    var permitted = false
    var journalReady = false
    var policyFingerprint = "pol-sim"
    var policyProblem = false
    var ownerRevision: Int64 = 0
    var pressCounter = 0
    var watchCounter = 0
    var stampCounter = 0
    var quiet = false

    init(seed: UInt64) {
        rng = SimRng(state: seed &* 2_654_435_761 + 97)
        let hosts = ["example.com", "plain.example", "198.51.100.7", "example.com", "unknown"]
        windows = (0..<5).map { i in
            let token = token(UInt64(i + 1))
            let pid = Int32(9500 + i)
            var window = SimWindow(
                token: token, snapshot: makeSnapshot(token, pid: pid, host: hosts[i], stamp: "10:30:0\(i)"),
                collapsed: i == 2, present: true, pid: pid)
            window.collapsed = i == 2
            return window
        }
    }

    var ticks: UInt64 {
        UInt64(now.sinceStart.components.seconds) * 1_000_000_000
            + UInt64(now.sinceStart.components.attoseconds) / 1_000_000_000
    }

    mutating func handle(_ event: Event) -> [Effect] {
        let before = Set(book.alerts.map(\.id))
        let gateSession = session
        let gateSwitch = switchOn
        let gateStopped = stopped
        let gatePermitted = permitted
        let gateJournal = journalReady
        let effects = book.handle(event, now: now)
        var sawStop = false
        for effect in effects {
            switch effect {
            case .press(let order):
                outstandingPresses.append(order.ticket)
                #expect(outstandingPresses.count <= 1)
                #expect(!performedIDs.contains(order.ticket.alert))
                #expect(gateSession == .usable && gateSwitch && !gateStopped && gatePermitted && gateJournal)
                pending.append(.press(order))
            case .openDetails(let ticket, _):
                #expect(gateSession == .usable && gateSwitch && !gateStopped && gatePermitted && gateJournal)
                pending.append(.openDetails(ticket))
            case .listWindows:
                pending.append(.list)
            case .readWindow(let window):
                pending.append(.read(window))
            case .checkProcess(let ticket, let pid):
                pending.append(.checkProcess(ticket, pid))
            case .verify(let ticket, let request):
                pending.append(.verify(ticket, request))
            case .decide(let ticket, let input):
                pending.append(.decide(ticket, input))
            case .lookUp(let ticket, let query):
                pending.append(.lookUp(ticket, query))
            case .judge(let ticket, let queries):
                pending.append(.judge(ticket, queries))
            case .record(let record):
                recordsHistory.append(record)
            case .stop:
                sawStop = true
            case .checkWatch(let watch):
                pending.append(.watch(watch))
            default:
                break
            }
        }
        if sawStop { stopped = true }
        let after = book.alerts
        let afterIDs = Set(after.map(\.id))
        for pair in before where !afterIDs.contains(pair) {
            let completed =
                pair.fingerprint.isEmpty
                && after.contains { $0.id.window == pair.window && !$0.id.fingerprint.isEmpty }
            if !completed {
                #expect(
                    recordsHistory.contains { $0.alert == pair },
                    "alert \(pair) disappeared without a final record")
            }
        }
        #expect(book.alerts.count <= windows.count + 2)
        return effects
    }

    mutating func sendSession(_ status: SessionStatus) {
        session = status
        _ = handle(.session(status))
    }

    mutating func sendSwitch(_ on: Bool) {
        switchOn = on
        _ = handle(.switchChanged(on: on))
    }

    mutating func sendPolicy() {
        _ = handle(
            .policyChanged(
                PolicyStatus(fingerprint: policyFingerprint, problem: policyProblem ? "sim bad policy" : nil))
        )
    }

    mutating func sendOwner() {
        ownerRevision += 1
        _ = handle(.ownerDecisionsChanged(revision: ownerRevision))
    }

    mutating func sendStopClear() {
        stopped = false
        _ = handle(.stopChanged(reason: nil))
    }

    mutating func randomExternal() {
        switch rng.below(100) {
        case 0..<4:
            sendSession(session == .usable ? .locked : .usable)
        case 4..<7:
            sendSwitch(!switchOn)
        case 7..<10:
            policyProblem.toggle()
            sendPolicy()
        case 10..<13:
            sendOwner()
        case 13..<16:
            if stopped { sendStopClear() }
        case 16..<25:
            windowOperation()
        case 25..<28:
            if !windows.isEmpty {
                let pid = windows[rng.below(windows.count)].pid
                if exited.contains(pid) { exited.remove(pid) } else { exited.insert(pid) }
            }
        case 28:
            _ = handle(.storageFailed("sim disk"))
        default:
            break
        }
    }

    mutating func windowOperation() {
        guard !windows.isEmpty else { return }
        let index = rng.below(windows.count)
        switch rng.below(4) {
        case 0:
            windows[index].present.toggle()
        case 1:
            stampCounter += 1
            let old = windows[index].snapshot
            windows[index].snapshot = makeSnapshot(
                windows[index].token, pid: windows[index].pid, host: old.endpoint.shown,
                stamp: "11:\(stampCounter)")
        case 2:
            windows[index].collapsed.toggle()
        default:
            windows[index].present = true
        }
    }

    mutating func deliverSome(maxCount: Int) {
        guard !pending.isEmpty, maxCount > 0 else { return }
        var indices = Array(0..<pending.count)
        for i in indices.indices {
            let j = rng.below(indices.count)
            indices.swapAt(i, j)
        }
        let chosen = indices.prefix(min(maxCount, indices.count))
        let chosenSet = Set(chosen)
        let batch = chosen.map { pending[$0] }
        pending = pending.enumerated().filter { !chosenSet.contains($0.offset) }.map(\.element)
        for item in batch { answer(item) }
    }

    mutating func drainAll() {
        var rounds = 0
        while !pending.isEmpty && rounds < 60 {
            let batch = pending
            pending = []
            for item in batch { answer(item) }
            rounds += 1
        }
        #expect(pending.isEmpty)
    }

    func isFailed(_ outcome: JudgeOutcome) -> Bool {
        if case .failed = outcome { return true }
        return false
    }

    func isScores(_ outcome: JudgeOutcome) -> Bool {
        if case .scores = outcome { return true }
        return false
    }

    mutating func randomDecision() -> Decision {
        let roll = rng.below(100)
        if roll < 45 {
            return Decision(verdict: .allow, source: .policy, reason: "sim allow")
        }
        if roll < 70 {
            return Decision(verdict: .block, source: .policy, reason: "sim block")
        }
        return Decision(verdict: .leave, source: .judge, reason: "sim unsure")
    }

    mutating func decideAnswer(_ input: DecisionInput) -> DecisionAnswer {
        if let judged = input.judged {
            if judged.contains(where: isFailed) {
                if quiet { return .retry(.judgeFailed("sim gateway")) }
                return rng.chance(75)
                    ? .retry(.judgeFailed("sim gateway"))
                    : .decided(Decision(verdict: .leave, source: .judge, reason: "sim unsure"))
            }
            if quiet {
                return .decided(Decision(verdict: .allow, source: .policy, reason: "sim quiet"))
            }
            if judged.contains(where: isScores) { return .decided(randomDecision()) }
            return .retry(.dropped("sim dropped"))
        }
        if quiet {
            return .decided(Decision(verdict: .allow, source: .policy, reason: "sim quiet"))
        }
        if input.names == nil, let address = input.snapshot.endpoint.address, rng.chance(20) {
            return .needsNames(NameQuery(address: IPAddress(address)!, candidates: []))
        }
        if rng.chance(40) {
            let snapshot = input.snapshot
            return .needsJudge([
                JudgeQuery(
                    program: input.program.name, path: input.program.path, signer: input.program.signer,
                    host: snapshot.endpoint.shown, port: snapshot.endpoint.port, statement: "s", about: "")
            ])
        }
        return .decided(randomDecision())
    }

    mutating func randomPressResult(_ order: PressOrder) -> PressResult {
        switch order.purpose {
        case .closeEnded:
            let roll = rng.below(100)
            if roll < 70 { return .closed }
            if roll < 85 {
                watchCounter += 1
                return .closeUnproven(
                    Watch(
                        operation: "sim-watch-\(watchCounter)", path: order.snapshot.path, ruleIDsBefore: [],
                        until: Date(timeIntervalSince1970: 86_400)))
            }
            if roll < 95 { return .notPressed(.held(.pointerMoved)) }
            return .notPressed(.refused("sim control"))
        case .answer:
            let roll = rng.below(100)
            if roll < 62 { return .confirmed(savedRuleID: "sim-rule") }
            if roll < 72 { return .notPressed(.held(.pointerMoved)) }
            if roll < 78 { return .notPressed(.busy) }
            if roll < 84 { return .notPressed(.changed("sim changed")) }
            if roll < 88 { return .notPressed(.unavailable("sim")) }
            if roll < 91 { return .notPressed(.ownerRule("sim owner")) }
            if roll < 94 { return .notPressed(.refused("sim control")) }
            if roll < 96 { return .notPressed(.windowGone) }
            if roll < 98 { return .menuStuck }
            return rng.chance(50) ? .unconfirmed("sim no rule") : .conflict("sim other rule")
        }
    }

    mutating func answer(_ item: Pending) {
        switch item {
        case .list:
            if !quiet && rng.chance(12) {
                let failures: [WindowsUnavailable] = [
                    .noPermission, .unreadable("sim"), .noLuLu, .untrustedLuLu("sim"),
                ]
                let failure = failures[rng.below(failures.count)]
                if failure == .noPermission && session == .usable { permitted = false }
                _ = handle(.windowsListed(.failure(failure)))
                return
            }
            var listed = windows.filter(\.present).map(\.token)
            if !quiet && rng.chance(10) && !listed.isEmpty {
                listed.remove(at: rng.below(listed.count))
            }
            let complete = quiet || rng.chance(85)
            let onScreen = windows.contains(where: \.present)
            if session == .usable { permitted = true }
            _ = handle(
                .windowsListed(
                    .success(
                        WindowList(
                            lulu: lulu1, windows: listed, complete: complete, alertOnScreen: onScreen,
                            listedAt: ticks))))
        case .read(let token):
            guard let window = windows.first(where: { $0.token == token }) else {
                _ = handle(.windowRead(token, .invalid))
                return
            }
            if !window.present {
                _ = handle(
                    .windowRead(token, rng.chance(70) ? .invalid : .reading(.unreadable(token, "sim"))))
            } else if window.collapsed {
                _ = handle(
                    .windowRead(
                        token,
                        .reading(
                            .collapsed(
                                token, name: window.snapshot.name, endpoint: window.snapshot.endpoint.shown)))
                )
            } else if !quiet && rng.chance(12) {
                _ = handle(.windowRead(token, .reading(.unreadable(token, "sim"))))
            } else {
                _ = handle(.windowRead(token, .reading(.full(window.snapshot))))
            }
        case .openDetails(let ticket):
            var result: ControlResult = .done
            if !quiet {
                let roll = rng.below(100)
                if roll >= 15 && roll < 25 { result = .held(.pointerMoved) }
                if roll >= 25 && roll < 35 { result = .refused("sim triangle") }
                if roll >= 35 && roll < 38 { result = .menuStuck }
            }
            if result == .done, let index = windows.firstIndex(where: { $0.token == ticket.alert.window }) {
                windows[index].collapsed = false
            }
            _ = handle(.detailsOpened(ticket, result))
        case .checkProcess(let ticket, let pid):
            _ = handle(.processChecked(ticket, exited: exited.contains(pid)))
        case .verify(let ticket, let request):
            let outcome: VerificationOutcome
            if quiet {
                outcome =
                    exited.contains(request.pid)
                    ? .unverified("sim gone", process: nil)
                    : .verified(makeProgram(path: request.path, pid: request.pid))
            } else {
                let roll = rng.below(100)
                if roll < 8 {
                    outcome = .unverified("sim check failed", process: nil)
                } else if roll < 13 {
                    outcome = .unverified(
                        "sim other process",
                        process: ProcessIdentity(pid: request.pid, startSeconds: 999, startMicroseconds: 0))
                } else if roll < 16 {
                    outcome = .startedAfterAlert(
                        ProcessIdentity(pid: request.pid, startSeconds: 500, startMicroseconds: 0))
                } else if exited.contains(request.pid) {
                    outcome = .unverified("sim gone", process: nil)
                } else {
                    outcome = .verified(makeProgram(path: request.path, pid: request.pid))
                }
            }
            _ = handle(.verified(ticket, outcome))
        case .decide(let ticket, let input):
            _ = handle(.decided(ticket, decideAnswer(input)))
        case .lookUp(let ticket, _):
            let result: NameResult =
                quiet || rng.chance(70)
                ? .bare
                : .recovered(NameCandidate(name: "sim.example", sources: [.policy]))
            _ = handle(.namesResolved(ticket, result))
        case .judge(let ticket, let queries):
            let outcomes = queries.map { _ -> JudgeOutcome in
                if quiet || rng.chance(65) {
                    return .scores(Scores(telemetry: 0, forbidden: 0, expected: 1, known: 1))
                }
                return rng.chance(70) ? .failed("sim gateway") : .dropped("sim dropped")
            }
            _ = handle(.judged(ticket, outcomes))
        case .press(let order):
            outstandingPresses.removeAll { $0 == order.ticket }
            let result: PressResult
            if quiet {
                result = order.purpose == .closeEnded ? .closed : .confirmed(savedRuleID: "sim-rule")
            } else {
                result = randomPressResult(order)
            }
            var performed = true
            switch result {
            case .notPressed, .menuStuck: performed = false
            default: performed = true
            }
            if performed {
                performedIDs.insert(order.snapshot.id)
                if result == .closed,
                    let index = windows.firstIndex(where: { $0.token == order.snapshot.id.window })
                {
                    windows[index].present = false
                }
            }
            pressCounter += 1
            _ = handle(
                .pressFinished(
                    PressReport(
                        ticket: order.ticket, result: result,
                        operation: performed
                            ? "sim-op-\(pressCounter)"
                            : (result == .menuStuck ? "sim-op-\(pressCounter)" : nil),
                        ledgerID: 3)))
        case .watch(let watch):
            let result: WatchResult
            if quiet {
                result = .expired
            } else {
                let roll = rng.below(100)
                if roll < 60 {
                    result = .clear
                } else if roll < 90 {
                    result = .expired
                } else if roll < 95 {
                    result = .unreadable
                } else {
                    result = .ruleAppeared("sim rule")
                }
            }
            _ = handle(.watchChecked(operation: watch.operation, result))
        }
    }

    mutating func run() {
        journalReady = true
        _ = handle(.journalLoaded(JournalState()))
        sendSession(.usable)
        sendSwitch(rng.chance(75))
        sendPolicy()
        for _ in 0..<260 {
            now = now.advanced(by: .milliseconds(500))
            randomExternal()
            deliverSome(maxCount: 1 + rng.below(3))
            _ = handle(.tick)
            deliverSome(maxCount: rng.below(3))
        }
        quiet = true
        if session == .locked { sendSession(.usable) }
        if !switchOn { sendSwitch(true) }
        if policyProblem {
            policyProblem = false
            sendPolicy()
        }
        if stopped { sendStopClear() }
        for index in windows.indices { windows[index].collapsed = false }
        for _ in 0..<360 {
            now = now.advanced(by: .seconds(1))
            drainAll()
            _ = handle(.tick)
            drainAll()
        }
        #expect(outstandingPresses.isEmpty)
        for window in windows where window.present && !exited.contains(window.pid) {
            if let summary = book.alerts.first(where: { $0.id.window == window.token }) {
                #expect(summary.standing != .open)
            }
        }
    }
}

@Test(arguments: Array(1...10))
func randomSimulation(seed: Int) {
    var run = RandomRun(seed: UInt64(seed))
    run.run()
}

// MARK: - Every outcome with every event (F46)

/// Where the one alert stands before an event arrives.
private enum Outcome: CaseIterable {
    case open, pressing, pressed, gone
    case leftDecided, leftSwitchedOff, leftNoEndpoint, leftOwnerRule, leftProcessChanged, leftUnclearTwin

    var standing: AlertStanding? {
        switch self {
        case .open, .pressing: .open
        case .pressed: .pressed
        case .gone: nil
        case .leftDecided: .left(.decided("unsure"))
        case .leftSwitchedOff: .left(.switchedOff)
        case .leftNoEndpoint: .left(.noEndpoint)
        case .leftOwnerRule: .left(.ownerRule("invented"))
        case .leftProcessChanged: .left(.processChanged)
        case .leftUnclearTwin: .left(.unclearTwin)
        }
    }

    var isLeft: Bool {
        switch self {
        case .open, .pressing, .pressed, .gone: false
        default: true
        }
    }
}

/// What an event is allowed to do to an alert.
private enum Change {
    /// The standing stays as it is.
    case nothing
    /// A new basis: a left alert is taken up again, except for the reasons that never are.
    case reopens
    /// The window is proven gone.
    case goes
    /// The window shows another alert now.
    case replaced
}

private struct TableEvent: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let change: Change
    /// A result nobody is waiting for: no effect at all.
    var stale = false
    let send: @Sendable (inout Driver, WindowToken) -> Void
}

private func tableEvent(
    _ name: String, _ change: Change, stale: Bool = false,
    _ send: @escaping @Sendable (inout Driver, WindowToken) -> Void
) -> TableEvent {
    TableEvent(testDescription: name, change: change, stale: stale, send: send)
}

private func tableSnapshot(_ outcome: Outcome, _ window: WindowToken) -> AlertSnapshot {
    guard outcome == .leftNoEndpoint else { return makeSnapshot(window) }
    var snapshot = makeSnapshot(window, host: "unknown")
    snapshot.endpoint.address = nil
    return snapshot
}

private func tableDriver(_ outcome: Outcome) -> (Driver, WindowToken) {
    var d = Driver()
    let w = token(1)
    let snapshot = tableSnapshot(outcome, w)
    var journal = JournalState()
    switch outcome {
    case .open: d.holdDecides = true
    case .pressed: d.autoPress = .confirmed(savedRuleID: "rule-1")
    case .leftDecided:
        d.decideScript = [.decided(Decision(verdict: .leave, source: .judge, reason: "unsure"))]
    case .leftOwnerRule: d.pressScript = [.notPressed(.ownerRule("invented"))]
    case .leftProcessChanged:
        d.verifyScript = [
            .startedAfterAlert(ProcessIdentity(pid: 4242, startSeconds: 900, startMicroseconds: 0))
        ]
    case .leftUnclearTwin:
        journal.pressed = [PressedMark(lulu: lulu1, fingerprint: snapshot.id.fingerprint)]
    case .pressing, .gone, .leftSwitchedOff, .leftNoEndpoint: break
    }
    if outcome == .gone { d.holdDecides = true }
    d.start(switchOn: outcome != .leftSwitchedOff, journal: journal)
    d.addWindow(w, snapshot: snapshot)
    d.tick(seconds: 1)
    if outcome == .gone {
        d.windows = []
        d.tick(seconds: 1)
        d.tick(seconds: 6)
    }
    return (d, w)
}

private func staleTickets(_ d: Driver, _ window: WindowToken) -> [Ticket] {
    let id = d.book.alerts.first?.id ?? .collapsed(window)
    return [
        Ticket(alert: id, generation: 987_654, policy: "pol1"),
        Ticket(alert: id, generation: 1, policy: "pol0"),
    ]
}

private func sendStale(_ event: @escaping @Sendable (Ticket) -> Event)
    -> @Sendable (
        inout Driver, WindowToken
    ) -> Void
{
    { d, w in for ticket in staleTickets(d, w) { d.send(event(ticket)) } }
}

private func sendList(
    _ d: inout Driver, windows: [WindowToken], complete: Bool = true, alertOnScreen: Bool? = nil,
    lulu: ProcessIdentity = lulu1
) {
    let list = WindowList(
        lulu: lulu, windows: windows, complete: complete,
        alertOnScreen: alertOnScreen ?? !windows.isEmpty, listedAt: d.ticks)
    d.send(.windowsListed(.success(list)))
    d.moveClock(seconds: 6)
    d.send(.windowsListed(.success(list)))
}

private let tableEvents: [TableEvent] = [
    tableEvent("tick", .nothing) { d, _ in
        d.moveClock(seconds: 1)
        d.send(.tick)
    },
    tableEvent("screen locked", .nothing) { d, _ in d.send(.session(.locked)) },
    tableEvent("locked and unlocked", .nothing) { d, _ in
        d.send(.session(.locked))
        d.send(.session(.usable))
    },
    tableEvent("switched off", .nothing) { d, _ in d.send(.switchChanged(on: false)) },
    tableEvent("switched on", .reopens) { d, _ in
        d.send(.switchChanged(on: false))
        d.send(.switchChanged(on: true))
    },
    tableEvent("stopped", .nothing) { d, _ in d.send(.stopChanged(reason: "invented")) },
    tableEvent("stop cleared", .nothing) { d, _ in
        d.send(.stopChanged(reason: "invented"))
        d.send(.stopChanged(reason: nil))
    },
    tableEvent("new policy", .reopens) { d, _ in
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol2")))
    },
    tableEvent("policy stops loading", .nothing) { d, _ in
        d.send(.policyChanged(PolicyStatus(fingerprint: "pol1", problem: "broken")))
    },
    tableEvent("owner decision", .reopens) { d, _ in d.send(.ownerDecisionsChanged(revision: 7)) },
    tableEvent("journal loaded", .nothing) { d, _ in d.send(.journalLoaded(JournalState())) },
    tableEvent("journal damaged", .nothing) { d, _ in d.send(.journalDamaged("invented")) },
    tableEvent("journal recovered", .nothing) { d, _ in d.send(.journalRecovered(JournalState())) },
    tableEvent("storage failed", .nothing) { d, _ in d.send(.storageFailed("invented")) },
    tableEvent("watch checked", .nothing) { d, _ in
        d.send(.watchChecked(operation: "nobody", .ruleAppeared("rule-9")))
    },
    tableEvent("list failed", .nothing) { d, _ in
        d.send(.windowsListed(.failure(.unreadable("invented"))))
    },
    tableEvent("permission missing", .nothing) { d, _ in
        d.send(.windowsListed(.failure(.noPermission)))
    },
    tableEvent("window list unchanged", .nothing) { d, _ in sendList(&d, windows: d.windows) },
    tableEvent("window missing for 6 s", .goes) { d, _ in sendList(&d, windows: []) },
    tableEvent("window missing from a partial list", .nothing) { d, _ in
        sendList(&d, windows: [], complete: false)
    },
    tableEvent("empty list, alert still on screen", .nothing) { d, _ in
        sendList(&d, windows: [], alertOnScreen: true)
    },
    tableEvent("LuLu restarted", .goes) { d, _ in sendList(&d, windows: [], lulu: lulu2) },
    tableEvent("read: the same alert", .nothing) { d, w in
        let snapshot = d.snapshots[w]!
        d.send(.windowRead(w, .reading(.full(snapshot))))
    },
    tableEvent("read: another alert", .replaced) { d, w in
        d.send(.windowRead(w, .reading(.full(makeSnapshot(w, stamp: "11:11:11")))))
    },
    tableEvent("read: details closed", .nothing) { d, w in
        let snapshot = d.snapshots[w]!
        d.send(
            .windowRead(
                w, .reading(.collapsed(w, name: snapshot.name, endpoint: snapshot.endpoint.shown))))
    },
    tableEvent("read: closed, another name", .replaced) { d, w in
        d.send(.windowRead(w, .reading(.collapsed(w, name: "other", endpoint: "other.example"))))
    },
    tableEvent("read: unreadable", .nothing) { d, w in
        d.send(.windowRead(w, .reading(.unreadable(w, "invented"))))
    },
    tableEvent("read: invalid while listed", .nothing) { d, w in d.send(.windowRead(w, .invalid)) },
    tableEvent("stale detailsOpened", .nothing, stale: true, sendStale { .detailsOpened($0, .menuStuck) }),
    tableEvent(
        "stale processChecked", .nothing, stale: true, sendStale { .processChecked($0, exited: true) }),
    tableEvent(
        "stale verified", .nothing, stale: true,
        sendStale { .verified($0, .unverified("invented", process: nil)) }),
    tableEvent(
        "stale decided", .nothing, stale: true,
        sendStale { .decided($0, .decided(Decision(verdict: .allow, source: .policy, reason: "late"))) }),
    tableEvent("stale namesResolved", .nothing, stale: true, sendStale { .namesResolved($0, .bare) }),
    tableEvent("stale judged", .nothing, stale: true, sendStale { .judged($0, [.failed("late")]) }),
    tableEvent(
        "stale pressFinished", .nothing, stale: true,
        sendStale {
            .pressFinished(PressReport(ticket: $0, result: .confirmed(savedRuleID: "late")))
        }),
]

@Suite struct AlertBookTableTests {
    @Test("F46: each outcome with each event makes only the stated transition", arguments: tableEvents)
    fileprivate func table(_ event: TableEvent) {
        for outcome in Outcome.allCases {
            var (d, w) = tableDriver(outcome)
            let before = d.book.alerts.map(\.standing)
            #expect(before == (outcome.standing.map { [$0] } ?? []), "setting up \(outcome)")
            let start = d.allEffects.count
            event.send(&d, w)
            let effects = Array(d.allEffects[start...])

            var expected = before
            var records = 0
            switch event.change {
            case .nothing: break
            case .reopens:
                switch outcome {
                case .leftDecided, .leftSwitchedOff, .leftOwnerRule: expected = [.open]
                // Taken up again and left again at once: still no address to decide about.
                case .leftNoEndpoint: records = 1
                default: break
                }
            case .goes:
                // While its press is out the entry waits for the report.
                if outcome != .pressing {
                    expected = []
                    records = outcome == .open ? 1 : 0
                }
            case .replaced:
                switch outcome {
                case .gone: break
                case .pressing: expected = [.open, .open]
                default:
                    expected = [.open]
                    records = outcome == .open ? 1 : 0
                }
            }
            #expect(d.book.alerts.map(\.standing) == expected, "\(outcome) after \(event.testDescription)")
            #expect(effects.recordList.count == records, "\(outcome) after \(event.testDescription)")
            #expect(effects.pressOrders.isEmpty, "\(outcome) after \(event.testDescription)")
            if event.stale {
                #expect(effects.isEmpty, "\(outcome): \(event.testDescription) changed \(effects)")
            }
        }
    }

    @Test(
        "F46: each report of the press that is out ends in the stated outcome",
        arguments: [
            (PressResult.confirmed(savedRuleID: "rule-1"), AlertStanding.pressed),
            (.closed, .pressed),
            (
                .closeUnproven(
                    Watch(
                        operation: "op", path: "/opt/invented/tool", ruleIDsBefore: [], until: .distantFuture)
                ),
                .pressed
            ),
            (.unconfirmed("invented"), .pressed),
            (.conflict("invented"), .pressed),
            (.menuStuck, .open),
            (.notPressed(.held(.pointerMoved)), .open),
            (.notPressed(.busy), .open),
            (.notPressed(.windowGone), .open),
            (.notPressed(.changed("invented")), .open),
            (.notPressed(.unavailable("invented")), .open),
            (.notPressed(.refused("invented")), .open),
            (.notPressed(.ownerRule("invented")), .left(.ownerRule("invented"))),
        ])
    func pressReports(result: PressResult, standing: AlertStanding) {
        var (d, w) = tableDriver(.pressing)
        d.reportPress(d.manualPresses.removeFirst(), result)
        #expect(d.standing(w) == standing)
    }

    @Test("C14.9 F47: an owner decision reopens a left alert, but not one of a changed process")
    func ownerDecisionReopensLeft() {
        var (d, w) = tableDriver(.leftDecided)
        d.send(.ownerDecisionsChanged(revision: 1))
        d.pump()
        #expect(d.presses.count == 1, "taken up again, decided anew and pressed")
        #expect(d.standing(w) == .open)

        var (same, sameWindow) = tableDriver(.leftDecided)
        same.send(.ownerDecisionsChanged(revision: 1))
        same.decideScript = [.decided(Decision(verdict: .leave, source: .judge, reason: "unsure"))]
        same.pump()
        same.send(.ownerDecisionsChanged(revision: 1))
        same.pump()
        #expect(same.standing(sameWindow) == .left(.decided("unsure")), "the same revision changes nothing")

        var (changed, changedWindow) = tableDriver(.leftProcessChanged)
        changed.send(.ownerDecisionsChanged(revision: 1))
        changed.pump()
        #expect(changed.standing(changedWindow) == .left(.processChanged))
        #expect(changed.presses.isEmpty)
    }

    @Test("P14: a conflict stops and notifies exactly once, and nothing else is pressed")
    func conflictStopsOnce() {
        var d = Driver()
        d.autoPress = .conflict("LuLu saved host *")
        d.start()
        for number: UInt64 in 1...2 {
            let w = token(number)
            d.addWindow(w, snapshot: makeSnapshot(w, stamp: "10:00:0\(number)"))
        }
        for _ in 0..<60 { d.tick(seconds: 1) }
        #expect(d.presses.count == 1)
        #expect(d.allEffects.count { if case .stop = $0 { true } else { false } } == 1)
        #expect(d.allEffects.count { if case .notify(.stopped) = $0 { true } else { false } } == 1)
    }

    @Test("L01: after thousands of alerts the book holds only the never-press-twice ids")
    func boundedOverThousands() {
        var d = Driver()
        d.autoPress = .confirmed(savedRuleID: "rule")
        d.removeWindowOnPress = true
        d.start()
        var next: UInt64 = 1
        var most = 0
        while next <= 3000 || !d.windows.isEmpty {
            while next <= 3000, d.windows.count < 8 {
                let w = token(next)
                d.addWindow(w, snapshot: makeSnapshot(w, stamp: "t\(next)"))
                next += 1
            }
            d.tick(seconds: 1)
            most = max(most, d.book.entries.count)
            d.allEffects = []
            d.snapshots = d.snapshots.filter { d.windows.contains($0.key) }
        }
        for _ in 0..<10 { d.tick(seconds: 1) }
        // Eight new ones a tick, each kept until its window has been missing for 5 s.
        #expect(most <= 64)
        #expect(d.book.entries.isEmpty && d.book.asked.isEmpty && d.book.judgeCalls.isEmpty)
        #expect(d.book.watching.isEmpty && d.book.held.isEmpty && d.book.readQueue.isEmpty)
        #expect(d.book.shown.count <= 1)
        #expect(d.book.pressedIDs.count == 3000)
        d.currentLulu = lulu2
        d.tick(seconds: 1)
        #expect(d.book.pressedIDs.isEmpty, "a new LuLu process has no earlier window")
    }
}
