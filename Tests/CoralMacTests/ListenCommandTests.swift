import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

private let lulu = ProcessIdentity(pid: 100, startSeconds: 10, startMicroseconds: 0)
private let programPath = "/opt/invented/tool"

private func snapshot(number: UInt64 = 1, pid: Int32 = 4242) -> AlertSnapshot {
    let endpoint = Endpoint(shown: "example.com", address: "192.0.2.10", port: 443, transport: "TCP")
    let window = WindowToken(lulu: lulu, number: number)
    let fingerprint = AlertID.fingerprint(
        pid: pid, path: programPath, endpoint: endpoint, timeStamp: "10:00:01")
    return AlertSnapshot(
        id: AlertID(window: window, fingerprint: fingerprint), pid: pid, name: "tool",
        path: programPath, args: "--fetch", timeStamp: "10:00:01", endpoint: endpoint,
        scope: .process, duration: .always)
}

private func verifiedProgram(pid: Int32 = 4242) -> VerifiedProgram {
    VerifiedProgram(
        program: Program(
            key: programPath, path: programPath, name: "tool", signer: .unsigned),
        process: ProcessIdentity(pid: pid, startSeconds: 10, startMicroseconds: 0),
        file: FileStamp(device: 1, inode: 2, size: 3, modified: 100, changed: 100))
}

private func intentState() -> JournalState {
    JournalState(
        intent: PressIntent(
            operation: "op-1", lulu: lulu, fingerprint: "0123456789abcdef", program: nil,
            path: programPath,
            endpoint: Endpoint(shown: "example.com", address: "192.0.2.10", port: 443, transport: "TCP"),
            action: .block, duration: .once, time: Date(timeIntervalSince1970: 1_800_000_000),
            ruleIDsBefore: ["rule-1"]))
}

/// Asks like a notifier outside the app, or answers as told. Counts every authorization request.
private final class StubNotifier: Notifier, @unchecked Sendable {
    var status: NotificationStatus
    var granted = true
    var refuseMessage: String?
    private(set) var authorizeCalls = 0

    init(status: NotificationStatus) { self.status = status }

    func status() async -> NotificationStatus { status }

    func requestAuthorization() async throws -> Bool {
        authorizeCalls += 1
        if let refuseMessage { throw NotificationError(refuseMessage) }
        status = granted ? .authorized : .denied
        return granted
    }

    func post(_ notice: Notice) async throws {}
}

@Suite struct ListenCommandTests {
    private struct Scratch {
        let folder: TemporaryFolder
        let paths: CoralPaths

        init() throws {
            folder = try TemporaryFolder()
            paths = CoralPaths(home: folder.url, dataDirectory: folder.url.appending(path: "data"))
        }

        func open() throws -> Ledger { try Ledger(paths.database) }
    }

    @Test("C14.7: listen on sets the switch, removes paused and the stop file, prints the ledger path")
    func listenOn() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setOn(false)
        try ledger.setSetting("paused", to: "1")
        let journal = JournalFile(paths: scratch.paths)
        try journal.saveStop(
            StopRecord(reason: "conflict", at: Date(timeIntervalSince1970: 1_800_000_000), pid: 7))

        let output = try ListenCommand.setOn(
            true, paths: scratch.paths, ledger: ledger, journal: journal)

        #expect(output.lines.first == "listen acting: on")
        #expect(output.lines.contains { $0.contains(scratch.paths.database.path) })
        #expect(try ledger.isOn())
        #expect(try journal.stopRecord() == nil)
    }

    @Test("C14.7: listen off clears the switch only and keeps the stop file")
    func listenOff() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setOn(true)
        let journal = JournalFile(paths: scratch.paths)
        let stop = StopRecord(
            reason: "conflict", at: Date(timeIntervalSince1970: 1_800_000_000), pid: 7)
        try journal.saveStop(stop)

        let output = try ListenCommand.setOn(
            false, paths: scratch.paths, ledger: ledger, journal: journal)

        #expect(output.lines.first == "listen acting: off, log-only")
        #expect(output.lines.contains { $0.contains(scratch.paths.database.path) })
        #expect(try !ledger.isOn())
        #expect(try journal.stopRecord() == stop)
    }

    @Test("C14.7: a damaged journal warns once, the switch is still set, the journal bytes stay unchanged")
    func damagedJournalWarns() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setOn(true)
        let journal = JournalFile(paths: scratch.paths)
        let stop = StopRecord(
            reason: "conflict", at: Date(timeIntervalSince1970: 1_800_000_000), pid: 7)
        try journal.saveStop(stop)
        try PrivateFile.write(Data("cut off".utf8), to: scratch.paths.journal)
        let bytesBefore = try Data(contentsOf: scratch.paths.journal)

        let off = try ListenCommand.setOn(
            false, paths: scratch.paths, ledger: ledger, journal: journal)
        #expect(off.lines.first == "listen acting: off, log-only")
        #expect(try !ledger.isOn())
        #expect(try journal.stopRecord() == stop)

        let on = try ListenCommand.setOn(
            true, paths: scratch.paths, ledger: ledger, journal: journal)
        #expect(on.lines.first == "listen acting: on")
        #expect(try ledger.isOn())
        #expect(try journal.stopRecord() == nil)

        for output in [off, on] {
            let warnings = output.lines.filter { $0.hasPrefix("warning:") }
            #expect(warnings.count == 1)
            #expect(warnings.first?.contains(scratch.paths.journal.path) == true)
            #expect(warnings.first?.contains("is damaged") == true)
            #expect(warnings.first?.contains("stays stopped until it is settled") == true)
        }
        #expect(try Data(contentsOf: scratch.paths.journal) == bytesBefore)
    }

    @Test("C14.7: an unresolved intent warns once, the switch is still set, the journal bytes stay unchanged")
    func intentWarns() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        try ledger.setOn(true)
        let journal = JournalFile(paths: scratch.paths)
        try journal.save(intentState())
        let bytesBefore = try Data(contentsOf: scratch.paths.journal)

        let off = try ListenCommand.setOn(
            false, paths: scratch.paths, ledger: ledger, journal: journal)
        #expect(try !ledger.isOn())
        #expect(try JournalFile(paths: scratch.paths).load().intent != nil)

        let on = try ListenCommand.setOn(
            true, paths: scratch.paths, ledger: ledger, journal: journal)
        #expect(try ledger.isOn())

        for output in [off, on] {
            let warnings = output.lines.filter { $0.hasPrefix("warning:") }
            #expect(warnings.count == 1)
            #expect(warnings.first?.contains(scratch.paths.journal.path) == true)
            #expect(warnings.first?.contains("unresolved intent") == true)
            #expect(warnings.first?.contains("stays stopped until it is settled") == true)
        }
        #expect(try Data(contentsOf: scratch.paths.journal) == bytesBefore)
    }

    @Test("watches and pressed marks alone print no journal warning")
    func watchesDoNotWarn() throws {
        let scratch = try Scratch()
        let ledger = try scratch.open()
        let journal = JournalFile(paths: scratch.paths)
        try journal.save(
            JournalState(
                watches: [
                    Watch(
                        operation: "op-0", path: programPath, ruleIDsBefore: [],
                        until: Date(timeIntervalSince1970: 1_800_000_120))
                ],
                pressed: [PressedMark(lulu: lulu, fingerprint: "0123456789abcdef")]))

        let output = try ListenCommand.setOn(
            true, paths: scratch.paths, ledger: ledger, journal: journal)

        #expect(output.lines.first == "listen acting: on")
        #expect(output.lines.allSatisfy { !$0.hasPrefix("warning:") })
        #expect(try ledger.isOn())
    }

    @Test("C14.24: check dumps a full verified window and changes nothing in it")
    func checkFull() async {
        let clock = FakeClock()
        let windows = FakeWindowDriver(clock: clock)
        let snap = snapshot()
        windows.state.update { $0.windows = [.full(snap)] }
        let verifier = FakeProgramVerifier(clock: clock)
        verifier.state.update { $0.outcomes[snap.pid] = .verified(verifiedProgram(pid: snap.pid)) }

        let output = await ListenCommand.check(
            windows: windows, verifier: verifier, luluVerified: { _ in true })

        let text = output.lines.joined(separator: "\n")
        #expect(output.failures.isEmpty)
        #expect(text.contains("permission for LuLu: granted"))
        #expect(text.contains("LuLu (pid 100): verified"))
        #expect(text.contains("window 1: full"))
        #expect(text.contains("example.com:443 (TCP) address 192.0.2.10"))
        #expect(text.contains(programPath))
        #expect(text.contains("pid 4242"))
        #expect(text.contains("program check: verified (unsigned)"))
        #expect(text.contains("would do:"))
        #expect(output.lines.last == "check changed nothing in the window")
        #expect(windows.state.value.changes.isEmpty)
    }

    @Test("C14.24: check reports details closed for a collapsed window and opens nothing")
    func checkCollapsed() async {
        let clock = FakeClock()
        let windows = FakeWindowDriver(clock: clock)
        let token = WindowToken(lulu: lulu, number: 2)
        windows.state.update {
            $0.windows = [.collapsed(token, name: "tool", endpoint: "example.com")]
        }
        let verifier = FakeProgramVerifier(clock: clock)

        let output = await ListenCommand.check(
            windows: windows, verifier: verifier, luluVerified: { _ in true })

        let text = output.lines.joined(separator: "\n")
        #expect(output.failures.isEmpty)
        #expect(text.contains("window 2: details closed"))
        #expect(text.contains("endpoint: example.com"))
        #expect(text.contains("program check: not checked (details closed)"))
        #expect(text.contains("this check opens nothing"))
        #expect(output.lines.last == "check changed nothing in the window")
        #expect(windows.state.value.changes.isEmpty)
    }

    @Test("C14.24: check reports an unreadable window and an unverified program, exits 0")
    func checkRefused() async {
        let clock = FakeClock()
        let windows = FakeWindowDriver(clock: clock)
        let snap = snapshot(number: 1)
        let other = WindowToken(lulu: lulu, number: 3)
        windows.state.update {
            $0.windows = [.full(snap), .unreadable(other, "window is too deep")]
        }
        let verifier = FakeProgramVerifier(clock: clock)
        verifier.state.update {
            $0.outcomes[snap.pid] = .unverified(
                "running code differs from the file",
                process: ProcessIdentity(pid: snap.pid, startSeconds: 10, startMicroseconds: 0))
        }

        let output = await ListenCommand.check(
            windows: windows, verifier: verifier, luluVerified: { _ in false })

        let text = output.lines.joined(separator: "\n")
        #expect(output.failures.isEmpty)
        #expect(text.contains("LuLu (pid 100): not verified"))
        #expect(text.contains("window 3: unreadable: window is too deep"))
        #expect(text.contains("program check: not verified: running code differs from the file"))
        #expect(text.contains("would do: press nothing"))
        #expect(output.lines.last == "check changed nothing in the window")
        #expect(windows.state.value.changes.isEmpty)
    }

    @Test("C14.24: check without permission prompts for nothing and still exits 0")
    func checkNoPermission() async {
        let clock = FakeClock()
        let windows = FakeWindowDriver(clock: clock)
        windows.state.update { $0.permitted = false }
        let verifier = FakeProgramVerifier(clock: clock)

        let output = await ListenCommand.check(
            windows: windows, verifier: verifier, luluVerified: { _ in true })

        let text = output.lines.joined(separator: "\n")
        #expect(output.failures.isEmpty)
        #expect(text.contains("permission for LuLu: not granted"))
        #expect(text.contains("no permission for LuLu"))
        #expect(output.lines.last == "check changed nothing in the window")
        // requestPermission is the only recorded change the fake can make without a window.
        #expect(windows.state.value.changes.isEmpty)
    }

    @Test("permission prompts once for LuLu and prints the grant, or its absence")
    func permissionGrantedAndNot() throws {
        let clock = FakeClock()
        let grantedDriver = FakeWindowDriver(clock: clock)
        let granted = try PermissionCommand.run(
            driver: grantedDriver, perAppSupported: true, insideAppBundle: true)
        let grantedText = granted.lines.joined(separator: "\n")
        #expect(grantedText.contains("permission for LuLu: granted"))
        #expect(grantedText.contains("may now make requests to LuLu"))
        #expect(
            grantedText.contains(
                "System Settings > Privacy & Security > System & App Protection Override"))
        #expect(grantedText.contains("At Any Time"))
        #expect(grantedDriver.state.value.changes == [.requestPermission])

        let refusedDriver = FakeWindowDriver(clock: clock)
        refusedDriver.state.update { $0.permitted = false }
        let refused = try PermissionCommand.run(
            driver: refusedDriver, perAppSupported: true, insideAppBundle: true)
        #expect(refused.lines.joined(separator: "\n").contains("may not make requests to LuLu"))
    }

    @Test("C14.25: permission below macOS 27.3 refuses with the spec text and prompts for nothing")
    func permissionUnsupported() {
        let driver = FakeWindowDriver(clock: FakeClock())
        do {
            _ = try PermissionCommand.run(
                driver: driver, perAppSupported: false, insideAppBundle: true)
            Issue.record("expected a refusal")
        } catch let error as CommandError {
            #expect(error.description == PermissionCommand.unsupportedText)
            #expect(
                error.description.contains(
                    "has no LuLu-only access option; Coral refuses to act "
                        + "rather than ask for broad access"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(driver.state.value.changes.isEmpty)
    }

    @Test("permission outside Coral.app says the answer applies here only and names the status file")
    func permissionOutsideApp() throws {
        let driver = FakeWindowDriver(clock: FakeClock())
        let output = try PermissionCommand.run(
            driver: driver, perAppSupported: true, insideAppBundle: false)
        let text = output.lines.joined(separator: "\n")
        #expect(text.contains("not running from Coral.app"))
        #expect(text.contains("status file"))
        #expect(text.contains("open -n ~/Applications/Coral.app --args permission"))
    }

    @Test("C14.4: notify status reports the state and never prompts")
    func notifyStatusNeverPrompts() async {
        for (status, word) in [
            (NotificationStatus.notDetermined, "notifications: not determined"),
            (.denied, "notifications: denied"),
            (.authorized, "notifications: authorized"),
            (.unavailable, "notifications: not available outside Coral.app"),
        ] {
            let notifier = StubNotifier(status: status)
            let output = await NotifyCommand.status(notifier: notifier)
            #expect(output.lines == [word])
            #expect(notifier.authorizeCalls == 0)
            #expect(notifier.status == status)
        }
    }

    @Test("notify on asks and reports the answer; outside the app it refuses without asking")
    func notifyOn() async throws {
        let allowed = StubNotifier(status: .notDetermined)
        let output = try await NotifyCommand.on(notifier: allowed)
        #expect(output.lines == ["notifications: authorized"])
        #expect(allowed.authorizeCalls == 1)

        let denied = StubNotifier(status: .notDetermined)
        denied.granted = false
        #expect(try await NotifyCommand.on(notifier: denied).lines == ["notifications: denied"])

        let outside = StubNotifier(status: .unavailable)
        outside.refuseMessage = "notifications can only be allowed from inside Coral.app"
        do {
            _ = try await NotifyCommand.on(notifier: outside)
            Issue.record("expected a refusal")
        } catch let error as CommandError {
            #expect(error.description == "notifications can only be allowed from inside Coral.app")
        }
    }
}
