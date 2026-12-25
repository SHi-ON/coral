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
        #expect(
            SystemSessionState.status(dictionary: nil, mainDisplayOnline: true, mainDisplayAsleep: false)
                == .locked)
    }

    @Test("A missing on-console key means locked")
    func missingOnConsole() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: nil), mainDisplayOnline: true, mainDisplayAsleep: false)
                == .locked)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: false), mainDisplayOnline: true, mainDisplayAsleep: false)
                == .locked)
    }

    @Test("A missing lock key means unlocked, an unreadable one locked")
    func missingLockKey() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(locked: nil), mainDisplayOnline: true, mainDisplayAsleep: false)
                == .usable)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(locked: "yes"), mainDisplayOnline: true, mainDisplayAsleep: false)
                == .locked)
    }

    @Test("The dictionary of a real unlocked session is usable")
    func realUnlockedSession() {
        // The keys macOS 27.3 returns while unlocked; the values are invented.
        let session: [String: Any] = [
            "CGSSessionUniqueSessionUUID": "00000000-0000-0000-0000-000000000000",
            "kCGSSessionAuditIDKey": 100_000,
            "kCGSSessionGroupIDKey": 20,
            "kCGSSessionLoginwindowSafeLogin": false,
            "kCGSSessionOnConsoleKey": true,
            "kCGSSessionSystemSafeBoot": false,
            "kCGSSessionUserIDKey": 501,
            "kCGSSessionUserNameKey": "someone",
            "kCGSessionLoginDoneKey": true,
            "kCGSessionLongUserNameKey": "Some One",
            "kSCSecuritySessionID": 100_000,
        ]
        #expect(
            SystemSessionState.status(dictionary: session, mainDisplayOnline: true, mainDisplayAsleep: false)
                == .usable)
    }

    @Test("Locked, unlocked and a gone display")
    func states() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(locked: true), mainDisplayOnline: true, mainDisplayAsleep: false)
                == .locked)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(), mainDisplayOnline: true, mainDisplayAsleep: false) == .usable)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(), mainDisplayOnline: false, mainDisplayAsleep: false) == .locked)
    }

    @Test("A sleeping display means locked although it is online")
    func sleepingDisplay() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(), mainDisplayOnline: true, mainDisplayAsleep: true) == .locked)
    }

    @Test("Numbers from the session dictionary are flags too")
    func numericFlags() {
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: NSNumber(value: 1), locked: NSNumber(value: 0)),
                mainDisplayOnline: true, mainDisplayAsleep: false) == .usable)
        #expect(
            SystemSessionState.status(
                dictionary: dictionary(onConsole: NSNumber(value: 1), locked: NSNumber(value: 1)),
                mainDisplayOnline: true, mainDisplayAsleep: false) == .locked)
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
