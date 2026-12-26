import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

/// Stands for Launch Services: the started app answers at once through the real reply writer,
/// or not at all.
private final class FakeLauncher: AppLaunching, Sendable {
    struct State: Sendable {
        var started: [[String]] = []
        var opened: [URL] = []
    }

    let state = Locked(State())
    let lines: [String]?
    let failure: String?

    init(lines: [String]? = nil, failure: String? = nil) {
        self.lines = lines
        self.failure = failure
    }

    func launch(app: URL, arguments: [String]) throws {
        state.update { $0.started.append(Array(arguments.dropLast(2))) }
        guard lines != nil || failure != nil else { return }
        #expect(arguments[arguments.count - 2] == "--reply-to")
        var reply = AppReply(lines: lines ?? [])
        reply.error = failure
        let file = URL(filePath: arguments[arguments.count - 1])
        try JSONEncoder().encode(reply).write(to: file)
    }

    func open(_ url: URL) throws {
        state.update { $0.opened.append(url) }
    }
}

@Suite struct AppRelayTests {
    private func installedApp(in folder: TemporaryFolder) throws -> URL {
        let app = folder.url.appending(path: "Applications/Coral.app")
        let contents = app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": CoralBundle.identifier], format: .xml, options: 0
        ).write(to: contents.appending(path: "Info.plist"))
        return app
    }

    private func replyFolders(_ folder: TemporaryFolder) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.url.path(percentEncoded: false))
            .filter { $0.hasPrefix("coral-reply-") }
    }

    private func relay(
        _ folder: TemporaryFolder, _ launcher: FakeLauncher, clock: FakeClock = FakeClock()
    ) throws -> AppRelay {
        AppRelay(
            app: try installedApp(in: folder), launcher: launcher, clock: clock, temporary: folder.url)
    }

    @Test("C14.48: notify starts the app with the same arguments and prints its answer")
    func notifyAsksTheApp() async throws {
        let folder = try TemporaryFolder()
        let launcher = FakeLauncher(lines: ["notifications: denied"])
        let relay = try relay(folder, launcher)

        let output = try await NotifyCommand.fromTerminal(relay: relay, asking: true)

        #expect(output.lines == ["notifications: denied"])
        #expect(launcher.state.value.started == [["notify", "on"]])
        #expect(await NotifyCommand.appStatus(relay: relay) == .denied)
        #expect(try replyFolders(folder).isEmpty)
    }

    @Test("C14.48: a failure in the app is the command's failure")
    func appFailure() async throws {
        let folder = try TemporaryFolder()
        let relay = try relay(folder, FakeLauncher(failure: "a notification call timed out"))

        await #expect(throws: CommandError("a notification call timed out")) {
            try await NotifyCommand.fromTerminal(relay: relay, asking: true)
        }
        #expect(await NotifyCommand.appStatus(relay: relay) == .unavailable)
    }

    @Test("C14.48: an app that stays silent is given up at the time limit")
    func silence() async throws {
        let folder = try TemporaryFolder()
        let clock = FakeClock()
        let relay = try relay(folder, FakeLauncher(), clock: clock)
        let asked = Task { try await relay.ask(["permission"], timeout: .seconds(30)) }

        await clock.waitForSleepers()
        clock.advance(by: .seconds(30))

        let error = await #expect(throws: CommandError.self) { try await asked.value }
        #expect(error?.description.contains("no answer within 30 seconds") == true)
        #expect(try replyFolders(folder).isEmpty)
    }

    @Test("C14.48: without an installed app nothing is started and install is named")
    func notInstalled() async throws {
        let folder = try TemporaryFolder()
        let launcher = FakeLauncher(lines: [])
        let relay = AppRelay(app: folder.url.appending(path: "Coral.app"), launcher: launcher)

        let error = await #expect(throws: CommandError.self) {
            try await PermissionCommand.fromTerminal(relay: relay, home: folder.url, perAppSupported: true)
        }
        #expect(error?.description.contains("coral install") == true)
        #expect(launcher.state.value.started.isEmpty)
    }

    @Test("C14.49: permission that is missing opens the settings page and says what to click")
    func permissionMissing() async throws {
        let folder = try TemporaryFolder()
        let launcher = FakeLauncher(lines: [PermissionCommand.line(granted: false)])

        let output = try await PermissionCommand.fromTerminal(
            relay: try relay(folder, launcher), home: folder.url, perAppSupported: true)

        #expect(
            output.lines == [
                "LuLu access: not granted yet.",
                "In System Settings > Privacy & Security > System & App Protection Override:",
                "  1. Turn on Coral. If it is not listed, click + and choose ~/Applications/Coral.app.",
                "  2. Click Choose Apps and select only LuLu.",
                "  3. Choose At Any Time, then Done.",
            ])
        #expect(launcher.state.value.started == [["permission"]])
        #expect(launcher.state.value.opened == [PermissionCommand.settings])
    }

    @Test("C14.49: a granted permission is one line, with listen on only while the switch is off")
    func permissionGranted() async throws {
        let folder = try TemporaryFolder()
        let launcher = FakeLauncher(lines: [PermissionCommand.line(granted: true)])
        let relay = try relay(folder, launcher)
        func printed() async throws -> [String] {
            try await PermissionCommand.fromTerminal(
                relay: relay, home: folder.url, perAppSupported: true
            ).lines
        }

        #expect(try await printed() == ["LuLu access: granted. Next: coral listen on"])
        try Ledger(CoralPaths(home: folder.url).database).setOn(true)
        #expect(try await printed() == ["LuLu access: granted."])
        #expect(launcher.state.value.opened.isEmpty)
    }

    @Test("The app's side writes its answer once and never over a file")
    func answer() async throws {
        let folder = try TemporaryFolder()
        let file = folder.url.appending(path: "reply.json")
        let path = file.path(percentEncoded: false)

        let printed = try await AppRelay.answer(replyTo: path) { throw CommandError("no") }

        #expect(printed.lines.isEmpty)
        #expect(try JSONDecoder().decode(AppReply.self, from: Data(contentsOf: file)).error == "no")
        await #expect(throws: (any Error).self) {
            try await AppRelay.answer(replyTo: path) { CommandOutput(lines: ["second"]) }
        }
        #expect(try JSONDecoder().decode(AppReply.self, from: Data(contentsOf: file)).error == "no")
    }

    @Test("Only a process Launch Services started, or one given a reply file, answers itself")
    func runsHere() {
        #expect(AppRelay.runsHere(replyTo: "/tmp/x", parent: 500))
        #expect(!AppRelay.runsHere(replyTo: nil, parent: 500))
    }
}
