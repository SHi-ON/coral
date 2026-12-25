/// Working out what to do with an open alert, and asking for it.
extension AlertBook {
    /// The switch, stop, journal, session and permission all allow a change to a window.
    var mayChangeWindows: Bool {
        session == .usable && permitted && switchOn && stopReason == nil && journalDamage == nil
            && journalRead && slot == nil
    }

    var mayPress: Bool { mayChangeWindows && !policy.fingerprint.isEmpty && policy.problem == nil }

    mutating func advance(now: Instant) {
        guard session == .usable, journalRead || journalDamage != nil else { return }
        if !reading, !readQueue.isEmpty {
            reading = true
            effects.append(.readWindow(readQueue.removeFirst()))
        }
        if mayPress { dropStaleDecisions(now: now) }
        for index in entries.indices where isDue(index) {
            if entries[index].closed || entries[index].snapshot == nil {
                openDetails(index)
            } else if !isJudgeStage(index) {
                work(index)
            }
        }
        for index in judgeOrder() where isDue(index) { work(index) }
        guard mayPress else { return }
        if !pressDecided() { closeEnded(now: now) }
    }

    private func isJudgeStage(_ index: Int) -> Bool {
        if case .judge = entries[index].stage { return true }
        return false
    }

    /// Judge effects go out by the time the alert first needed the judge, ties by alert number.
    private func judgeOrder() -> [Int] {
        entries.indices.filter { isDue($0) && isJudgeStage($0) }.sorted { lhs, rhs in
            let left = entries[lhs].judgeWaitSince ?? entries[lhs].since
            let right = entries[rhs].judgeWaitSince ?? entries[rhs].since
            return left != right ? left < right : entries[lhs].number < entries[rhs].number
        }
    }

    private func isDue(_ index: Int) -> Bool {
        let alert = entries[index]
        return alert.standing == .open && !alert.vanished && !alert.absent && alert.exitedSince == nil
            && alert.retryAt == nil && !alert.repeated
            && alert.rest == nil && alert.number != slot?.number
    }

    /// A decision that could not go for a minute is made again. One that waits for a disabled control is
    /// kept: whatever it rests on restarts the alert when it changes.
    private mutating func dropStaleDecisions(now: Instant) {
        for index in entries.indices {
            guard case .ready(_, let at) = entries[index].stage, entries[index].standing == .open,
                entries[index].number != slot?.number,
                at.duration(to: now) >= Timing.decisionLife, disabledControl(entries[index]) == nil
            else { continue }
            restart(index)
        }
    }

    private func isAsked(_ work: Work, _ number: UInt64) -> Bool {
        asked.contains { $0.work == work && $0.number == number }
    }

    mutating func ask(_ work: Work, _ index: Int) -> Ticket {
        let alert = entries[index]
        let ticket = Ticket(alert: alert.id, generation: alert.generation, policy: policy.fingerprint)
        asked.append(Asked(work: work, number: alert.number, ticket: ticket))
        return ticket
    }

    /// The alert a result belongs to, or nil if it no longer fits.
    mutating func answered(_ work: Work, _ ticket: Ticket) -> Int? {
        guard let at = asked.firstIndex(where: { $0.work == work && $0.ticket == ticket }) else { return nil }
        let number = asked.remove(at: at).number
        return fitting(number, generation: ticket.generation, policy: ticket.policy)
    }

    private func fitting(_ number: UInt64, generation: UInt64, policy fingerprint: String) -> Int? {
        guard let index = index(of: number), entries[index].generation == generation,
            fingerprint == policy.fingerprint
        else { return nil }
        return index
    }

    private mutating func openDetails(_ index: Int) {
        let alert = entries[index]
        guard alert.closed, !alert.openedDetails, mayChangeWindows, !isAsked(.openDetails, alert.number),
            !asked.contains(where: { $0.work == .openDetails })
        else { return }
        let binding = DetailsBinding(window: alert.window, name: alert.name, endpoint: alert.endpoint)
        effects.append(.openDetails(ask(.openDetails, index), binding))
    }

    private mutating func work(_ index: Int) {
        let alert = entries[index]
        guard let snapshot = alert.snapshot else { return }
        if snapshot.endpoint.address == nil, snapshot.endpoint.shown == "unknown" {
            return leave(index, .noEndpoint)
        }
        guard !policy.fingerprint.isEmpty else { return }
        switch alert.stage {
        case .verify:
            guard !isAsked(.verify, alert.number) else { return }
            let request = VerificationRequest(
                pid: snapshot.pid, path: snapshot.path, windowFirstSeen: alert.firstSeenTicks)
            effects.append(.verify(ask(.verify, index), request))
        case .decide:
            guard !isAsked(.decide, alert.number), let program = alert.program else { return }
            let input = DecisionInput(
                snapshot: snapshot, program: program.program, shownNames: names(shownBy: program.process),
                names: alert.names, judged: alert.judged)
            effects.append(.decide(ask(.decide, index), input))
        case .lookUp(let query):
            guard !isAsked(.lookUp, alert.number) else { return }
            effects.append(.lookUp(ask(.lookUp, index), query))
        case .judge(let queries):
            judge(index, queries)
        case .awaitingJudge, .ready:
            break
        }
    }

    /// Identical alerts share one call.
    private mutating func judge(_ index: Int, _ queries: [JudgeQuery]) {
        let waiter = (number: entries[index].number, generation: entries[index].generation)
        if let call = judgeCalls.firstIndex(where: {
            $0.queries == queries && $0.ticket.policy == policy.fingerprint
        }) {
            judgeCalls[call].waiters.append(waiter)
        } else {
            guard !isAsked(.judge, waiter.number) else { return }
            let ticket = ask(.judge, index)
            judgeCalls.append(JudgeCall(ticket: ticket, queries: queries, waiters: [waiter]))
            effects.append(.judge(ticket, queries))
        }
        settle(index, .judgeFailed, .press)
        entries[index].stage = .awaitingJudge
        entries[index].judgeWaitSince = nil
    }

    private func names(shownBy process: ProcessIdentity) -> [String] {
        var names: [String] = []
        for entry in shown where entry.process == process && !names.contains(entry.name) {
            names.append(entry.name)
        }
        return names
    }

    mutating func checkProcesses() {
        guard journalRead || journalDamage != nil else { return }
        for index in entries.indices {
            let alert = entries[index]
            guard let snapshot = alert.snapshot, !alert.vanished, alert.standing != .pressed,
                alert.standing != .left(.unclearTwin), !alert.repeated, !isAsked(.checkProcess, alert.number)
            else { continue }
            effects.append(.checkProcess(ask(.checkProcess, index), pid: snapshot.pid))
        }
    }

    mutating func processChecked(_ ticket: Ticket, exited: Bool, now: Instant) {
        guard let index = answered(.checkProcess, ticket) else { return }
        if !exited {
            entries[index].exitedSince = nil
        } else if entries[index].exitedSince == nil {
            entries[index].exitedSince = now
        }
    }

    mutating func detailsOpened(_ ticket: Ticket, _ result: ControlResult, now: Instant) {
        guard let number = asked.first(where: { $0.work == .openDetails && $0.ticket == ticket })?.number
        else { return }
        let index = answered(.openDetails, ticket)
        // What happened to the window counts even if the alert changed meanwhile.
        if result == .menuStuck { stop("a menu could not be closed") }
        if result == .done, let opened = self.index(of: number) {
            entries[opened].openedDetails = true
        }
        guard let index else { return }
        if case .done = result { entries[index].refusals = 0 }
        switch result {
        case .done, .menuStuck: break
        case .held: wait(index, .zero, .details, "you are using the alert", now: now)
        case .refused(let why): refused(index, .details, "details cannot be opened: \(why)", now: now)
        case .changed(let why):
            entries[index].refusals = 0
            retry(index, .details, "details cannot be opened: \(why)", now: now)
        }
    }

    mutating func verified(_ ticket: Ticket, _ outcome: VerificationOutcome, now: Instant) {
        guard let index = answered(.verify, ticket) else { return }
        let process: ProcessIdentity? =
            switch outcome {
            case .verified(let program): program.process
            case .unverified(_, let process): process
            case .startedAfterAlert(let process): process
            }
        if let process {
            if let seen = entries[index].seen, seen != process { return leave(index, .processChanged) }
            entries[index].seen = process
        }
        switch outcome {
        case .startedAfterAlert:
            leave(index, .processChanged)
        case .unverified(let why, _):
            retry(index, .verify, "not verified: \(why)", now: now)
        case .verified(let program):
            entries[index].program = program
            settle(index, .verify)
            entries[index].stage = .decide
            remember(index, program, now: now)
        }
    }

    private mutating func remember(_ index: Int, _ program: VerifiedProgram, now: Instant) {
        guard let endpoint = entries[index].snapshot?.endpoint, endpoint.shown != "unknown",
            IPAddress(endpoint.shown) == nil
        else { return }
        shown.removeAll { $0.process == program.process && $0.name == endpoint.shown }
        shown.append(Shown(process: program.process, name: endpoint.shown, at: now))
    }

    mutating func decided(_ ticket: Ticket, _ answer: DecisionAnswer, now: Instant) {
        guard let index = answered(.decide, ticket) else { return }
        switch answer {
        case .needsNames, .needsJudge: settle(index, .decide)
        case .decided: settle(index, .decide, .judgeDropped, .judgeFailed)
        case .retry: break
        }
        switch answer {
        case .needsNames(let query): entries[index].stage = .lookUp(query)
        case .needsJudge(let queries):
            entries[index].stage = .judge(queries)
            if entries[index].judgeWaitSince == nil { entries[index].judgeWaitSince = now }
        case .retry(let reason): decisionFailed(index, reason, now: now)
        case .decided(let decision): take(index, decision, now: now)
        }
    }

    private mutating func take(_ index: Int, _ decision: Decision, now: Instant) {
        entries[index].judgeFailures = 0
        let action: RuleAction
        switch decision.verdict {
        case .leave: return leave(index, .decided(decision.reason), decision: decision)
        case .allow: action = .allow
        case .block: action = .block
        }
        if switchOn {
            entries[index].stage = .ready(decision, at: now)
        } else {
            record(index, .wouldPress(action), decision: decision)
            entries[index].standing = .left(.switchedOff)
            entries[index].generation = next()
            explain(index, Self.describe(.switchedOff))
        }
    }

    private mutating func decisionFailed(_ index: Int, _ reason: DecisionRetry, now: Instant) {
        entries[index].judged = nil
        entries[index].judgeWaitSince = nil
        entries[index].stage = .decide
        switch reason {
        case .judgeFailed(let why):
            if judgeDownSince == nil { judgeDownSince = now }
            judgeError = why
            let pauses: [Duration] = [.seconds(1), .seconds(3), .seconds(30)]
            let failures = entries[index].judgeFailures
            entries[index].judgeFailures += 1
            wait(
                index, failures < pauses.count ? pauses[failures] : .seconds(300), .judgeFailed,
                "judge failed: \(why)", now: now)
        case .dropped(let why): retry(index, .judgeDropped, "judge request dropped: \(why)", now: now)
        case .unavailable(let why): retry(index, .decide, "cannot decide: \(why)", now: now)
        }
    }

    mutating func namesResolved(_ ticket: Ticket, _ result: NameResult) {
        guard let index = answered(.lookUp, ticket) else { return }
        entries[index].names = result
        entries[index].stage = .decide
    }

    mutating func judged(_ ticket: Ticket, _ outcomes: [JudgeOutcome]) {
        guard let at = judgeCalls.firstIndex(where: { $0.ticket == ticket }) else { return }
        let call = judgeCalls.remove(at: at)
        asked.removeAll { $0.work == .judge && $0.ticket == ticket }
        if outcomes.contains(where: { if case .scores = $0 { true } else { false } }) {
            judgeDownSince = nil
            judgeError = nil
            judgeOutageReported = false
        }
        for waiter in call.waiters {
            guard let index = fitting(waiter.number, generation: waiter.generation, policy: ticket.policy)
            else { continue }
            entries[index].judged = outcomes
            entries[index].judgeWaitSince = nil
            entries[index].stage = .decide
        }
    }
}
