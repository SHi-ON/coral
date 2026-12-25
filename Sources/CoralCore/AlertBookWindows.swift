/// The window list, the readings and the proof that an alert is gone.
extension AlertBook {
    mutating func askForList() {
        guard journalRead || journalDamage != nil, session == .usable, !listing else { return }
        listing = true
        effects.append(.listWindows)
    }

    mutating func windowsListed(_ result: Result<WindowList, WindowsUnavailable>, now: Instant) {
        listing = false
        guard session == .usable else { return }
        switch result {
        case .failure(let failure): listFailed(failure, now: now)
        case .success(let list): listSucceeded(list, now: now)
        }
    }

    private mutating func listFailed(_ failure: WindowsUnavailable, now: Instant) {
        if failure == .noPermission {
            permitted = false
            if permissionLostSince == nil {
                permissionLostSince = now
                effects.append(.notify(.permissionLost))
            }
        }
        lastListComplete = false
        for index in entries.indices { entries[index].missingSince = nil }
    }

    private mutating func listSucceeded(_ list: WindowList, now: Instant) {
        permitted = true
        permissionLostSince = nil
        if list.lulu != lulu { luluChanged(to: list.lulu) }
        listedAt = list.listedAt
        // An empty list while an alert is still on screen proves nothing.
        lastListComplete = list.complete && !(list.windows.isEmpty && list.alertOnScreen)
        var gone: [UInt64] = []
        var absentWindows: [WindowToken] = []
        for index in entries.indices where !entries[index].vanished {
            let present = list.windows.contains(entries[index].window)
            entries[index].absent = !present
            if present || !lastListComplete {
                entries[index].missingSince = nil
                if present { entries[index].invalid = false }
                continue
            }
            let since = entries[index].missingSince ?? now
            entries[index].missingSince = since
            // While its press is out the evidence is only collected.
            if slot?.number == entries[index].number { continue }
            if entries[index].invalid || since.duration(to: now) >= Timing.gone {
                gone.append(entries[index].number)
            } else {
                absentWindows.append(entries[index].window)
            }
        }
        for number in gone { finishGone(number) }
        var new: [WindowToken] = []
        for window in list.windows
        where current(window) == nil
            && !entries.contains(where: { $0.window == window })
        {
            add(window, now: now)
            new.append(window)
        }
        // Absent windows join the rotation, or their invalid reads would starve behind present ones.
        let all = absentWindows + list.windows
        guard readQueue.isEmpty else {
            // The reads of the last list are still out: they go on, after the new windows.
            readQueue = new + readQueue.filter(all.contains)
            return
        }
        round += 1
        let start = all.isEmpty ? 0 : round % all.count
        readQueue = all.isEmpty ? [] : Array(all[start...]) + all[..<start]
    }

    private mutating func luluChanged(to new: ProcessIdentity) {
        if lulu != nil { effects.append(.reportLuLuRestart) }
        lulu = new
        for number in entries.map(\.number) { finishGone(number) }
        for mark in oldMarks where mark.lulu != new { effects.append(.forgetPressed(mark)) }
        oldMarks.removeAll { $0.lulu != new }
        pressedIDs = pressedIDs.filter { $0.window.lulu == new }
        pressedKeys = pressedKeys.filter { $0.window.lulu == new }
    }

    /// The alert the window shows now.
    func current(_ window: WindowToken) -> Int? {
        entries.firstIndex { $0.window == window && !$0.vanished }
    }

    @discardableResult
    private mutating func add(_ window: WindowToken, now: Instant) -> Int {
        var alert = Alert(number: next(), id: .collapsed(window), since: now, firstSeenTicks: listedAt)
        alert.generation = next()
        entries.append(alert)
        return entries.count - 1
    }

    mutating func windowRead(_ window: WindowToken, _ read: WindowRead, now: Instant) {
        reading = false
        guard session == .usable, let index = current(window) else { return }
        switch read {
        case .invalid:
            entries[index].invalid = true
            if entries[index].absent && lastListComplete && slot?.number != entries[index].number {
                finishGone(entries[index].number)
            }
        case .reading(.unreadable(_, let why)):
            entries[index].trouble = (.read, "not readable: \(why)")
        case .reading(.collapsed(_, let name, let endpoint)):
            settle(index, .read)
            collapsed(index, name: name, endpoint: endpoint, now: now)
        case .reading(.full(let snapshot)):
            guard snapshot.id.window == window else { return }
            full(index, snapshot, now: now)
        }
    }

    private mutating func collapsed(_ index: Int, name: String, endpoint: String, now: Instant) {
        var index = index
        let alert = entries[index]
        if !(alert.name.isEmpty && alert.endpoint.isEmpty), alert.name != name || alert.endpoint != endpoint {
            index = replace(index, now: now)
        }
        entries[index].name = name
        entries[index].endpoint = endpoint
        entries[index].closed = true
    }

    private mutating func full(_ index: Int, _ snapshot: AlertSnapshot, now: Instant) {
        var index = index
        let alert = entries[index]
        let other =
            alert.id.fingerprint.isEmpty
            ? !(alert.name.isEmpty && alert.endpoint.isEmpty)
                && (alert.name != snapshot.name || alert.endpoint != snapshot.endpoint.shown)
            : alert.id != snapshot.id
        if other { index = replace(index, now: now) }
        let waited = disabledControl(entries[index]) != nil
        if let rest = entries[index].rest {
            // Details that were closed before are a change in themselves.
            if entries[index].closed || (rest.seen != nil && rest.seen != snapshot) {
                unrest(index)
            } else {
                entries[index].rest?.seen = snapshot
            }
        }
        settle(index, .read, .details)
        // Other controls than at the failed attempt: try again at once.
        if let old = entries[index].snapshot, old.disabled != snapshot.disabled,
            entries[index].trouble?.step == .press
        {
            entries[index].retryAt = nil
            entries[index].trouble = nil
        }
        let first = entries[index].id.fingerprint.isEmpty
        entries[index].id = snapshot.id
        entries[index].snapshot = snapshot
        entries[index].name = snapshot.name
        entries[index].endpoint = snapshot.endpoint.shown
        entries[index].closed = false
        // Details that were open once are never opened again: the owner closed them.
        entries[index].openedDetails = true
        if first { firstFullReading(index, snapshot) }
        // The decision that waited for the control goes now, as one just made.
        if waited, disabledControl(entries[index]) == nil,
            case .ready(let decision, _) = entries[index].stage
        {
            entries[index].stage = .ready(decision, at: now)
        }
    }

    private mutating func firstFullReading(_ index: Int, _ snapshot: AlertSnapshot) {
        let mark = PressedMark(lulu: snapshot.id.window.lulu, fingerprint: snapshot.id.fingerprint)
        if pressedIDs.contains(snapshot.id) {
            entries[index].standing = .pressed
            entries[index].recorded = true
            explain(index, "already pressed")
        } else if pressedKeys.contains(PressedKey(snapshot)) {
            entries[index].repeated = true
            entries[index].recorded = true
        } else if oldMarks.contains(mark) {
            leave(index, .unclearTwin)
        }
    }

    /// The window shows another alert now. The new one is added first, so that the old one does
    /// not count as a window gone.
    private mutating func replace(_ index: Int, now: Instant) -> Int {
        let window = entries[index].window
        let old = entries[index].number
        let number = entries[add(window, now: now)].number
        finishGone(old)
        return entries.firstIndex { $0.number == number }!
    }

    /// The only way an alert leaves the book. While its press is out it stays until the report.
    mutating func finishGone(_ number: UInt64) {
        guard let index = index(of: number) else { return }
        if slot?.number == number {
            entries[index].vanished = true
            entries[index].generation = next()
            return
        }
        if !entries[index].recorded { record(index, .closedBeforeAnswered) }
        let alert = entries.remove(at: index)
        let shown = entries.contains { $0.window == alert.window }
        if case .left(.unclearTwin) = alert.standing {
            if shown {
                // Maybe pressed: its mark stays with the window.
                hold(alert.id)
            } else {
                forgetUnclear(alert)
            }
        }
        guard !shown else { return }
        for id in held where id.window == alert.window {
            effects.append(.forgetPressed(PressedMark(lulu: id.window.lulu, fingerprint: id.fingerprint)))
        }
        held.removeAll { $0.window == alert.window }
    }

    /// A mark stays while as many identical alerts are shown as there are marks.
    private mutating func forgetUnclear(_ alert: Alert) {
        let mark = PressedMark(lulu: alert.window.lulu, fingerprint: alert.id.fingerprint)
        let twins = entries.count {
            $0.standing == .left(.unclearTwin) && $0.id.fingerprint == mark.fingerprint
        }
        if oldMarks.count(where: { $0 == mark }) > twins, let at = oldMarks.firstIndex(of: mark) {
            oldMarks.remove(at: at)
            effects.append(.forgetPressed(mark))
        }
    }
}
