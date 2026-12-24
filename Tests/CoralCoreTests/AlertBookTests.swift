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
