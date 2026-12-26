import CoralCore
import Darwin
import Foundation

/// How a command reaches the installed app. Faked in tests.
public protocol AppLaunching: Sendable {
    /// Starts a new instance of `app` through Launch Services with these arguments.
    func launch(app: URL, arguments: [String]) throws
    func open(_ url: URL) throws
}

/// `/usr/bin/open`, which is how a program gets started as the app itself and not as part of
/// the terminal that asked.
public struct SystemAppLauncher: AppLaunching {
    public init() {}

    public func launch(app: URL, arguments: [String]) throws {
        try run(["-n", "-g", "-a", app.path(percentEncoded: false), "--args"] + arguments)
    }

    public func open(_ url: URL) throws {
        try run([url.absoluteString])
    }

    private func run(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/open")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CommandError("open failed with exit \(process.terminationStatus)")
        }
    }
}

/// What the app answers: the lines a command would have printed, or why it failed.
struct AppReply: Codable, Equatable {
    var lines: [String] = []
    var error: String?
}

/// Runs a command inside the installed app and brings its answer back. The app has no terminal,
/// so it writes the answer to a file in a new folder only this user can open.
public struct AppRelay: Sendable {
    public static let replyOption = "--reply-to"

    public let app: URL
    public let launcher: any AppLaunching
    private let clock: any MonotonicClock
    private let temporary: URL

    public init(
        app: URL, launcher: any AppLaunching = SystemAppLauncher(),
        clock: any MonotonicClock = SystemMonotonicClock(),
        temporary: URL = FileManager.default.temporaryDirectory
    ) {
        self.app = app
        self.launcher = launcher
        self.clock = clock
        self.temporary = temporary
    }

    /// The app this command runs from, else the installed one.
    public static func installed(home: URL) -> AppRelay {
        AppRelay(app: InstalledApp.running()?.app ?? InstalledApp.defaultLayout(home: home).app)
    }

    /// Whether this process is the app Launch Services started, which answers itself. A process
    /// started from a terminal acts with the terminal's permissions and has to ask the app.
    public static func runsHere(replyTo: String?, parent: pid_t = getppid()) -> Bool {
        replyTo != nil || (parent == 1 && SystemNotificationCenter.insideAppBundle())
    }

    /// The lines the app printed for `arguments`. Fails when there is no installed app, when the
    /// app reports a failure and when it has not answered within `timeout`.
    public func ask(_ arguments: [String], timeout: Duration) async throws -> [String] {
        guard InstalledApp(bundle: app) != nil else {
            throw CommandError("Coral is not installed yet: run `coral install` first")
        }
        let folder = temporary.appending(path: "coral-reply-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "reply.json")
        try launcher.launch(
            app: app, arguments: arguments + [Self.replyOption, file.path(percentEncoded: false)])
        let deadline = clock.now.advanced(by: timeout)
        while true {
            if let data = try? Data(contentsOf: file) {
                let reply = try JSONDecoder().decode(AppReply.self, from: data)
                if let error = reply.error { throw CommandError(DisplayText.clean(error)) }
                return reply.lines
            }
            guard clock.now < deadline else {
                throw CommandError(
                    "the installed app gave no answer within \(timeout.components.seconds) seconds: "
                        + "run `coral install`, then try again")
            }
            try await clock.sleep(until: clock.now.advanced(by: .milliseconds(100)))
        }
    }

    /// The app's side: runs `work` and, when a terminal waits at `replyTo`, writes the answer
    /// there in one rename, never over a file that exists.
    public static func answer(
        replyTo: String?, _ work: () async throws -> CommandOutput
    ) async throws -> CommandOutput {
        guard let replyTo else { return try await work() }
        var reply = AppReply()
        do {
            let output = try await work()
            reply.lines = output.lines
            if !output.failures.isEmpty { reply.error = output.failures.joined(separator: "; ") }
        } catch {
            reply.error = "\(error)"
        }
        let part = URL(filePath: replyTo + ".part")
        try JSONEncoder().encode(reply).write(to: part, options: .withoutOverwriting)
        try FileManager.default.moveItem(at: part, to: URL(filePath: replyTo))
        return CommandOutput()
    }
}
