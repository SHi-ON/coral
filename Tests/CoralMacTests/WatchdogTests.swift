import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

/// Watchdog cases (docs/test-cases-live.md L05, L06): a fake clock and a fake progress
/// source, ticks driven by hand, no real sleeping. The exit path is observed through
/// the record/children/exit hooks, in order, never by ending the test process.
@Suite struct WatchdogTests {
    private static let smallFootprint: UInt64 = 1024 * 1024
    private static let limit = WatchdogCore.footprintLimit

    /// The mutable side of a fake progress/session/check source.
    private final class Probe: @unchecked Sendable {
        struct State {
            var progress: UInt64 = 7
            var locked = false
            var busy = 0
            var abandoned = 0
            var footprint: UInt64 = WatchdogTests.smallFootprint
            /// Progress values handed out one per read, before the constant one.
            var script: [UInt64] = []
        }

        let state = Locked(State())

        func progress() -> UInt64 {
            state.update { state in
                if !state.script.isEmpty { return state.script.removeFirst() }
                return state.progress
            }
        }
    }

    private func sample(
        _ clock: FakeClock, progress: UInt64, locked: Bool = false, busy: Int = 0,
        abandoned: Int = 0, footprint: UInt64? = WatchdogTests.smallFootprint
    ) -> WatchdogSample {
        WatchdogSample(
            now: clock.now, progress: progress, locked: locked, busyThreads: busy,
            abandonedThreads: abandoned, footprintBytes: footprint)
    }

    /// Ticks `count` times, advancing the clock 5 s (awake) before each tick.
    @discardableResult
    private func ticks(
        _ core: inout WatchdogCore, clock: FakeClock, count: Int, progress: UInt64,
        locked: Bool = false, busy: Int = 0, abandoned: Int = 0,
        footprint: UInt64? = WatchdogTests.smallFootprint
    ) -> WatchdogAction {
        var action: WatchdogAction = .none
        for _ in 0..<count {
            clock.advance(by: .seconds(5))
            action = core.tick(
                sample(
                    clock, progress: progress, locked: locked, busy: busy,
                    abandoned: abandoned, footprint: footprint))
        }
        return action
    }

    private func makeWatchdog(
        clock: FakeClock, probe: Probe, events: Locked<[String]>, statusURL: URL? = nil
    ) -> Watchdog {
        Watchdog(
            progress: { probe.progress() },
            locked: { probe.state.value.locked },
            checkThreads: { (probe.state.value.busy, probe.state.value.abandoned) },
            footprint: { probe.state.value.footprint },
            now: { clock.now },
            recordExit: { exit in
                events.update { $0.append("record:\(exit.text)") }
                if let statusURL {
                    try? WatchdogStatus.record(
                        exit, at: statusURL, pid: 4242,
                        time: Int(clock.date.timeIntervalSince1970))
                }
            },
            endChildren: { events.update { $0.append("children") } },
            exitProcess: { code in events.update { $0.append("exit(\(code))") } })
    }

    // MARK: - L05: stall

    @Test("L05 no progress for 90 seconds awake and unlocked exits, records, ends children")
    func stallExits() throws {
        let folder = try TemporaryFolder()
        let statusURL = folder.url.appending(path: "listen-status.json")
        var status = ListenStatus(
            pid: 4242, ts: 1_800_000_000, permission: .granted,
            openAlerts: [
                ListenStatus.OpenAlert(
                    host: "example.test", program: "tool", since: 1_800_000_000,
                    reason: "waiting")
            ])
        status.screenLockedSince = 1_799_999_000
        try status.save(to: statusURL)
        let journalURL = folder.url.appending(path: "press-journal.json")
        try Data("pressed-once".utf8).write(to: journalURL)

        let clock = FakeClock()
        let probe = Probe()
        let events = Locked<[String]>([])
        let watchdog = makeWatchdog(clock: clock, probe: probe, events: events, statusURL: statusURL)

        watchdog.step()
        for _ in 0..<17 {
            clock.advance(by: .seconds(5))
            watchdog.step()
        }
        #expect(events.value.isEmpty)

        clock.advance(by: .seconds(5))
        watchdog.step()
        let recorded = events.value
        #expect(recorded.count == 3)
        #expect(recorded.first?.hasPrefix("record:no listener progress for 90 seconds") == true)
        #expect(recorded.first?.contains("progress 7") == true)
        #expect(recorded.dropFirst().prefix(2) == ["children", "exit(1)"])

        let saved = try #require(try ListenStatus.load(from: statusURL))
        #expect(saved.watchdogLastReason?.contains("no listener progress") == true)
        #expect(saved.watchdogLastTime == Int(clock.date.timeIntervalSince1970))
        #expect(saved.pid == 4242)
        #expect(saved.permission == .granted)
        #expect(saved.screenLockedSince == 1_799_999_000)
        #expect(saved.openAlerts.count == 1)
        #expect(try Data(contentsOf: journalURL) == Data("pressed-once".utf8))

        clock.advance(by: .seconds(5))
        watchdog.step()
        #expect(events.value.count == 3)
    }

    @Test("progress resuming during the exit preparation cancels it once")
    func resumedProgressCancelsExit() {
        let clock = FakeClock()
        let probe = Probe()
        let events = Locked<[String]>([])
        let watchdog = makeWatchdog(clock: clock, probe: probe, events: events)

        watchdog.step()
        for _ in 0..<17 {
            clock.advance(by: .seconds(5))
            watchdog.step()
        }
        probe.state.update { $0.script = [7, 8] }
        clock.advance(by: .seconds(5))
        watchdog.step()
        #expect(events.value.isEmpty)

        probe.state.update { $0.progress = 8 }
        for _ in 0..<18 {
            clock.advance(by: .seconds(5))
            watchdog.step()
        }
        #expect(events.value.count == 3)
        #expect(events.value.last == "exit(1)")
    }

    // MARK: - L05: check threads and memory

    @Test("L05 all 4 check threads hanging exits; 4 busy within their limit does not")
    func allCheckThreadsHanging() {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7))
        #expect(
            ticks(&core, clock: clock, count: 3, progress: 10, busy: 4, abandoned: 0) == .none)
        #expect(core.stallAccumulated == .seconds(10))

        var hanging = WatchdogCore()
        let hangingClock = FakeClock()
        _ = hanging.tick(sample(hangingClock, progress: 7))
        // One abandoned reading is not yet an exit: the condition must sustain.
        #expect(
            hanging.tick(sample(hangingClock, progress: 7, busy: 4, abandoned: 4)) == .none)
        hangingClock.advance(by: .seconds(5))
        let action = hanging.tick(
            sample(hangingClock, progress: 7, busy: 4, abandoned: 4))
        guard case .prepareExit(let prepared) = action else {
            Issue.record("expected an exit preparation, got \(action)")
            return
        }
        #expect(prepared.kind == .allCheckThreadsAbandoned)
        #expect(prepared.text.contains("busy 4, abandoned 4"))
        let confirmed = hanging.finishPreparation(
            sample(hangingClock, progress: 7, busy: 4, abandoned: 4))
        #expect(confirmed == .exit(prepared))
    }

    @Test("S6: abandoned threads that clear within the sustain window start the count over")
    func abandonedClearingResetsSustain() {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7))
        #expect(core.tick(sample(clock, progress: 7, busy: 4, abandoned: 4)) == .none)
        clock.advance(by: .seconds(5))
        // The slow checks finish: no exit, and the sustain clock resets.
        #expect(core.tick(sample(clock, progress: 8, busy: 2, abandoned: 2)) == .none)
        clock.advance(by: .seconds(5))
        #expect(core.tick(sample(clock, progress: 8, busy: 4, abandoned: 4)) == .none)
        clock.advance(by: .seconds(5))
        guard case .prepareExit = core.tick(sample(clock, progress: 8, busy: 4, abandoned: 4))
        else {
            Issue.record("expected preparation after a fresh sustained window")
            return
        }
    }

    @Test("L05 memory footprint above 1 GiB exits; exactly 1 GiB does not")
    func footprintLimit() {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7, footprint: Self.limit))
        #expect(ticks(&core, clock: clock, count: 3, progress: 10, footprint: Self.limit) == .none)

        let over = hangingCore(footprint: Self.limit + 1)
        #expect(
            over
                == .prepareExit(
                    WatchdogExit(
                        kind: .memoryFootprint, progress: 7, busyThreads: 0, abandonedThreads: 0,
                        footprintBytes: Self.limit + 1)))
    }

    private func hangingCore(footprint: UInt64) -> WatchdogAction {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7))
        return core.tick(sample(clock, progress: 7, footprint: footprint))
    }

    @Test("memory over the limit while locked does not exit; after unlocking it does")
    func lockedMemoryWaitsForUnlock() {
        let clock = FakeClock()
        let probe = Probe()
        probe.state.update {
            $0.locked = true
            $0.footprint = Self.limit + 1
        }
        let events = Locked<[String]>([])
        let watchdog = makeWatchdog(clock: clock, probe: probe, events: events)

        watchdog.step()
        clock.advance(by: .seconds(5))
        watchdog.step()
        #expect(events.value.isEmpty)

        probe.state.update { $0.locked = false }
        clock.advance(by: .seconds(5))
        watchdog.step()
        #expect(events.value.count == 3)
        #expect(events.value.first?.hasPrefix("record:memory footprint") == true)
        #expect(events.value.last == "exit(1)")
    }

    // MARK: - L06 and lock: time that does not count

    @Test("L06 sleep does not count, and one delayed tick credits at most tick plus 2 seconds")
    func sleepDoesNotCount() {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7))
        #expect(ticks(&core, clock: clock, count: 16, progress: 7) == .none)
        #expect(core.stallAccumulated == .seconds(80))

        clock.moveWall(by: .seconds(3600))
        #expect(core.tick(sample(clock, progress: 7)) == .none)
        #expect(core.stallAccumulated == .seconds(80))

        clock.advance(by: .seconds(3600))
        #expect(core.tick(sample(clock, progress: 7)) == .none)
        #expect(core.stallAccumulated == .seconds(87))

        clock.advance(by: .seconds(5))
        guard case .prepareExit = core.tick(sample(clock, progress: 7)) else {
            Issue.record("expected preparation after 92 credited seconds")
            return
        }
    }

    @Test("lock does not count toward the stall")
    func lockDoesNotCount() {
        var core = WatchdogCore()
        let clock = FakeClock()
        _ = core.tick(sample(clock, progress: 7))
        ticks(&core, clock: clock, count: 8, progress: 7)
        #expect(core.stallAccumulated == .seconds(40))

        clock.advance(by: .seconds(3600))
        #expect(core.tick(sample(clock, progress: 7, locked: true)) == .none)
        #expect(core.stallAccumulated == .seconds(40))

        #expect(ticks(&core, clock: clock, count: 9, progress: 7) == .none)
        #expect(core.stallAccumulated == .seconds(85))
        guard case .prepareExit = ticks(&core, clock: clock, count: 1, progress: 7) else {
            Issue.record("expected preparation at 90 unlocked seconds")
            return
        }
        #expect(core.finishPreparation(sample(clock, progress: 7, locked: true)) == .cancelled)
    }

    // MARK: - Healthy running

    @Test("healthy progress never exits, and the counters reset after 10 healthy minutes")
    func healthyProgressAndCounterReset() {
        var core = WatchdogCore()
        let clock = FakeClock()
        var progress: UInt64 = 7
        _ = core.tick(sample(clock, progress: progress))
        for step in 1...121 {
            clock.advance(by: .seconds(5))
            progress += 1
            #expect(core.tick(sample(clock, progress: progress)) == .none)
            #expect(core.stallAccumulated == .zero)
            if step == 119 {
                #expect(core.healthyAccumulated == .seconds(595))
            }
            if step == 120 {
                #expect(core.healthyAccumulated == .zero)
            }
            if step == 121 {
                #expect(core.healthyAccumulated == .seconds(5))
            }
        }
    }

    @Test("a stopped watchdog ends nothing")
    func stoppedWatchdogNeverExits() {
        let clock = FakeClock()
        let probe = Probe()
        probe.state.update { $0.footprint = Self.limit + 1 }
        let events = Locked<[String]>([])
        let watchdog = makeWatchdog(clock: clock, probe: probe, events: events)
        watchdog.stop()
        watchdog.step()
        clock.advance(by: .seconds(5))
        watchdog.step()
        #expect(events.value.isEmpty)
    }
}
