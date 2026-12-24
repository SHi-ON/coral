/// The one press slot.
extension AlertBook {
    /// The oldest decision goes first. False if none is ready to go.
    mutating func pressDecided() -> Bool {
        var best: (index: Int, decision: Decision, at: Instant, number: UInt64)?
        for index in entries.indices {
            let alert = entries[index]
            guard case .ready(let decision, let at) = alert.stage, alert.standing == .open, !alert.vanished,
                !alert.absent, !alert.closed, alert.exitedSince == nil, alert.retryAt == nil,
                alert.id.fingerprint.isEmpty || !pressedIDs.contains(alert.id)
            else { continue }
            let older = best.map { at < $0.at || (at == $0.at && alert.number < $0.number) } ?? true
            if older { best = (index, decision, at, alert.number) }
        }
        guard let best, let program = entries[best.index].program else { return false }
        press(best.index, .answer(best.decision, program))
        return true
    }

    /// Closes the alert of an ended program once nothing is going on for a live one.
    mutating func closeEnded(now: Instant) {
        guard !entries.contains(where: isBusy) else { return }
        let index = entries.firstIndex { alert in
            guard let since = alert.exitedSince, since.duration(to: now) >= Timing.ended,
                let path = alert.snapshot?.path
            else { return false }
            return alert.standing != .pressed && alert.standing != .left(.unclearTwin) && !alert.noClose
                && !alert.vanished && !alert.absent && !alert.closed && alert.retryAt == nil
                && (alert.id.fingerprint.isEmpty || !pressedIDs.contains(alert.id))
                && !path.isEmpty && !path.contains("…")
        }
        if let index { press(index, .closeEnded) }
    }

    /// A live alert that is being judged, ready or due.
    private func isBusy(_ alert: Alert) -> Bool {
        guard alert.standing == .open, alert.exitedSince == nil, !alert.vanished, !alert.closed else {
            return false
        }
        switch alert.stage {
        case .awaitingJudge, .ready: return true
        case .verify, .decide, .lookUp, .judge:
            return asked.contains { $0.number == alert.number && $0.work != .checkProcess }
        }
    }

    private mutating func press(_ index: Int, _ purpose: PressOrder.Purpose) {
        let alert = entries[index]
        guard let snapshot = alert.snapshot else { return }
        let ticket = Ticket(alert: alert.id, generation: alert.generation, policy: policy.fingerprint)
        let order = PressOrder(ticket: ticket, snapshot: snapshot, purpose: purpose)
        slot = Slot(number: alert.number, order: order)
        effects.append(.press(order))
    }

    mutating func pressFinished(_ report: PressReport, now: Instant) {
        guard let held = slot, held.order.ticket == report.ticket else { return }
        slot = nil
        guard let index = index(of: held.number) else { return }
        let decision: Decision? =
            switch held.order.purpose {
            case .answer(let decision, _): decision
            case .closeEnded: nil
            }
        switch report.result {
        case .notPressed(let abort):
            notPressed(index, abort, held.order, report: report, now: now)
        case .menuStuck:
            stop("the scope menu could not be closed")
            retire(report)
            retry(index, "the scope menu could not be closed", now: now)
        case .confirmed(let rule):
            record(
                index, .pressed(decision?.verdict == .allow ? .allow : .block), decision: decision,
                report: report, savedRuleID: rule)
            pressed(index, "answered")
            retire(report)
            askForList()
        case .closed:
            record(index, .closedEnded, report: report)
            pressed(index, "closed after the program ended")
            retire(report)
            askForList()
        case .closeUnproven(let watch):
            record(index, .unconfirmed("the close is not proven"), report: report)
            pressed(index, "close not proven")
            watching.append(Watching(watch: watch, due: now))
            effects.append(.addWatch(watch))
            retire(report)
        case .unconfirmed(let why):
            failedPress(index, .unconfirmed(why), "not confirmed: \(why)", decision, report)
        case .conflict(let why):
            failedPress(index, .conflict(why), "another rule appeared: \(why)", decision, report)
        }
        if entries[index].vanished { finishGone(held.number) }
    }

    private mutating func retire(_ report: PressReport) {
        if let operation = report.operation { effects.append(.retireIntent(operation: operation)) }
    }

    private mutating func pressed(_ index: Int, _ reason: String) {
        entries[index].standing = .pressed
        entries[index].generation = next()
        pressedIDs.insert(entries[index].id)
        // A second entry for this very window and fingerprint is the same press, never a new one.
        let id = entries[index].id
        for other in entries.indices
        where other != index && entries[other].id == id
            && !id.fingerprint.isEmpty
        {
            entries[other].standing = .pressed
            entries[other].recorded = true
            entries[other].generation = next()
            entries[other].judgeWaitSince = nil
        }
        explain(index, reason)
    }

    /// The stop is stored before the record, and both before the intent goes.
    private mutating func failedPress(
        _ index: Int, _ outcome: RecordOutcome, _ why: String, _ decision: Decision?, _ report: PressReport
    ) {
        stopReason = why
        effects.append(.stop(reason: why))
        record(index, outcome, decision: decision, report: report)
        pressed(index, why)
        retire(report)
        effects.append(.notify(.stopped(why)))
    }

    private mutating func notPressed(
        _ index: Int, _ abort: PressAbort, _ order: PressOrder, report: PressReport, now: Instant
    ) {
        // A report that still carries its operation could not remove the intent itself
        // (its save failed). Retiring it here turns that failure into the listener's
        // storageFailed stop instead of a leaked intent that busies every later press.
        retire(report)
        // A report for a superseded incarnation changes nothing in the new one.
        guard entries[index].generation == order.ticket.generation else {
            if order.purpose == .closeEnded {
                switch abort {
                case .ownerRule, .refused: entries[index].noClose = true
                default: break
                }
            }
            return
        }
        // A decision stays only for a passing hindrance.
        let keeps =
            switch abort {
            case .held, .busy: true
            default: false
            }
        if !keeps { restart(index) }
        switch abort {
        case .held: wait(index, .zero, "you are using the mouse or the alert", now: now)
        case .busy: wait(index, .zero, "the database is busy", now: now)
        case .windowGone: retry(index, "the window was not there", now: now)
        case .changed(let why): retry(index, "changed before the press: \(why)", now: now)
        case .unavailable(let why): retry(index, "cannot press: \(why)", now: now)
        case .ownerRule(let rule): refused(index, .ownerRule(rule), order)
        case .refused(let why): refused(index, .controlRefused(why), order)
        }
    }

    private mutating func refused(_ index: Int, _ reason: LeftReason, _ order: PressOrder) {
        if order.purpose == .closeEnded { entries[index].noClose = true }
        if entries[index].standing == .open, !entries[index].vanished { leave(index, reason) }
    }
}
