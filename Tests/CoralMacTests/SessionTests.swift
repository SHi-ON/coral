import CoralCore
import CoralTestSupport
import CoreGraphics
import Foundation
import Testing

@testable import CoralMac

private func dictionary(onConsole: Any? = true, locked: Any? = false) -> [String: Any] {
    var dictionary: [String: Any] = [:]
    if let onConsole { dictionary[String(kCGSessionOnConsoleKey)] = onConsole }
    if let locked { dictionary[SystemSessionState.screenIsLockedKey] = locked }
    return dictionary
}

@Suite struct SessionTests {
    @Test("A missing dictionary means locked")
    func missingDictionary() {
        #expect(SystemSessionState.status(dictionary: nil, mainDisplayOnline: true) == .locked)
    }

    @Test("A missing on-console key means locked")
    func missingOnConsole() {
        #expect(
            SystemSessionState.status(dictionary: dictionary(onConsole: nil), mainDisplayOnline: true)
                == .locked)
        #expect(
            SystemSessionState.status(dictionary: dictionary(onConsole: false), mainDisplayOnline: true)
                == .locked)
    }

    @Test("A missing lock key means locked")
    func missingLockKey() {
        #expect(
            SystemSessionState.status(dictionary: dictionary(locked: nil), mainDisplayOnline: true)
                == .locked)
        #expect(
            SystemSessionState.status(dictionary: dictionary(locked: "yes"), mainDisplayOnline: true)
                == .locked)
    }

    @Test("Locked, unlocked and a gone display")
    func states() {
        #expect(
            SystemSessionState.status(dictionary: dictionary(locked: true), mainDisplayOnline: true)
                == .locked)
        #expect(
            SystemSessionState.status(dictionary: dictionary(), mainDisplayOnline: true) == .usable)
        #expect(
            SystemSessionState.status(dictionary: dictionary(), mainDisplayOnline: false) == .locked)
    }

    @Test("Numbers from the session dictionary are flags too")
    func numericFlags() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: NSNumber(value: 1), locked: NSNumber(value: 0)),
                mainDisplayOnline: true) == .usable)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: NSNumber(value: 1), locked: NSNumber(value: 1)),
                mainDisplayOnline: true) == .locked)
    }

    @Test("The watcher reports the start status and then only changes")
    func watcherChanges() {
        let clock = FakeClock()
        let source = FakeSessionState(clock: clock)
        let reported = Locked<[SessionStatus]>([])
        let watcher = SessionWatcher(source: source) { status in reported.update { $0.append(status) } }

        watcher.refresh()
        #expect(reported.value.isEmpty)

        watcher.start()
        #expect(reported.value == [.usable])
        watcher.refresh()
        #expect(reported.value == [.usable])

        source.state.update { $0 = .locked }
        watcher.refresh()
        watcher.refresh()
        #expect(reported.value == [.usable, .locked])

        source.state.update { $0 = .usable }
        watcher.refresh()
        #expect(reported.value == [.usable, .locked, .usable])

        watcher.stop()
        source.state.update { $0 = .locked }
        watcher.refresh()
        #expect(reported.value == [.usable, .locked, .usable])
    }

    @Test("Starting twice reports once")
    func watcherStartsOnce() {
        let clock = FakeClock()
        let source = FakeSessionState(clock: clock)
        source.state.update { $0 = .locked }
        let reported = Locked<[SessionStatus]>([])
        let watcher = SessionWatcher(source: source) { status in reported.update { $0.append(status) } }
        watcher.start()
        watcher.start()
        #expect(reported.value == [.locked])
        watcher.stop()
    }
}
