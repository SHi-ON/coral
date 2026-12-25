import CoralCore
import CoralTestSupport
import Foundation
import Testing

@Suite struct FakesTests {
    private let clock = FakeClock()
    private let window = WindowToken(
        lulu: ProcessIdentity(pid: 100, startSeconds: 1, startMicroseconds: 0), number: 1)

    @Test func clockStandsStillWhileTheMacSleeps() async throws {
        let start = clock.date
        let task = Task { try await clock.sleep(until: clock.now.advanced(by: .seconds(5))) }
        await clock.waitForSleepers()
        clock.moveWall(by: .seconds(3600))
        #expect(clock.now == Instant(.zero) && clock.wall.now == start + 3600)
        clock.advance(by: .seconds(5))
        try await task.value
    }

    @Test func clockSleepEndsWhenCancelled() async {
        let task = Task { try await clock.sleep(until: clock.now.advanced(by: .seconds(5))) }
        await clock.waitForSleepers()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func windowDriverHangsUntilReleased() async {
        let driver = FakeWindowDriver(clock: clock)
        driver.state.update { $0.windows = [.collapsed(window, name: "tool", endpoint: "example.com")] }
        driver.faults.set(.hang, on: .read)
        let read = Task.detached { [window] in driver.read(window) }
        await driver.faults.waitUntilHung(.read)
        driver.faults.release(.read)
        #expect(await read.value == .reading(.collapsed(window, name: "tool", endpoint: "example.com")))
        driver.faults.set(.fail("gone wrong"), on: .press, times: 1)
        #expect(driver.press(.block, in: window, unless: { nil }) == .performed(error: "gone wrong"))
        #expect(driver.read(window) == .invalid)
    }

    @Test func programVerifierAnswersLate() async {
        let verifier = FakeProgramVerifier(clock: clock)
        verifier.faults.set(.late(.seconds(9)), on: .verify)
        let request = VerificationRequest(pid: 5, path: "/opt/tool", windowFirstSeen: 1)
        let answer = Task { await verifier.verify(request) }
        await clock.waitForSleepers()
        clock.advance(by: .seconds(9))
        #expect(await answer.value == .unverified("unknown process", process: nil))
        verifier.state.update { $0.exited = [5] }
        #expect(verifier.hasExited(pid: 5))
        verifier.faults.set(.fail("no"), on: .exited)
        #expect(!verifier.hasExited(pid: 5))
    }

    @Test func rulesSourceFailsAsAWhole() throws {
        let source = FakeRulesSource(clock: clock)
        source.faults.set(.fail("torn"), on: .rules, times: 1)
        #expect(throws: InjectedFault.self) { try source.rules() }
        #expect(try source.rules().isEmpty)
    }

    @Test func judgeAnswersEveryQuery() async {
        let judge = FakeJudge(clock: clock)
        let query = JudgeQuery(
            program: "tool", path: "/opt/tool", signer: .unsigned, host: "example.com", port: 443,
            statement: "", about: "")
        judge.faults.set(.fail("down"), on: .judge, times: 1)
        #expect(await judge.judge([query, query]) == [.failed("down"), .failed("down")])
        #expect(await judge.judge([query]) == [judge.state.value.other])
    }

    @Test func nameResolverHangs() async {
        let resolver = FakeNameResolver(clock: clock)
        resolver.faults.set(.hang, on: .lookUp)
        let answer = Task { await resolver.addresses(of: "example.com", within: .seconds(2)) }
        await resolver.faults.waitUntilHung(.lookUp)
        resolver.faults.release(.lookUp)
        #expect(await answer.value == .failed("no such name"))
    }

    @Test func ledgerKeepsTheOwnerDecisionAndCanBeBusy() throws {
        let ledger = FakeLedgerStore(clock: clock)
        let rule = LuLuRule(
            uuid: "u", key: "/opt/tool", path: "/opt/tool", name: "tool", host: "Example.com.", port: "443",
            action: .block)
        let owner = Decision(verdict: .block, source: .owner, reason: "owner")
        let id = try ledger.record(rule, owner, at: clock.date)
        let later = Decision(verdict: .allow, source: .judge, reason: "judge")
        #expect(try ledger.record(rule, later, at: clock.date) == id)
        #expect(try ledger.withPressLock { $0.ownerChoices.map(\.action) } == [.block])
        ledger.state.update { $0.busy = true }
        #expect(try ledger.withPressLock { $0.isOn } == nil)
        ledger.faults.set(.fail("read only"), on: .write)
        #expect(throws: InjectedFault.self) { try ledger.setOn(true) }
    }

    @Test func journalFailsToSaveAndKeepsWhatItHad() throws {
        let journal = FakeJournal(clock: clock)
        journal.faults.set(.fail("full"), on: .save)
        let state = JournalState(pressed: [PressedMark(lulu: window.lulu, fingerprint: "f")])
        #expect(throws: InjectedFault.self) { try journal.save(state) }
        #expect(try journal.load() == JournalState())
    }

    @Test func notifierFailsToPost() async throws {
        let notifier = FakeNotifier(clock: clock)
        notifier.faults.set(.fail("no"), on: .post, times: 1)
        await #expect(throws: InjectedFault.self) { try await notifier.post(.permissionLost) }
        try await notifier.post(.permissionLost)
        #expect(notifier.state.value.posted == [.permissionLost])
    }

    @Test func sessionWithoutAnAnswerIsLocked() {
        let session = FakeSessionState(clock: clock)
        #expect(session.status() == .usable)
        session.faults.set(.fail("no dictionary"), on: .status)
        #expect(session.status() == .locked)
    }
}
