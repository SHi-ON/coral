import ArgumentParser
import CoralMac
import Foundation

/// `coral listen on|off|check` (§8.1). Bare `coral listen` runs the listener.
struct Listen: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "listen",
        abstract: "Switch Coral on or off, or check the open LuLu windows without changing anything.",
        subcommands: [ListenOn.self, ListenOff.self, ListenCheck.self, ListenRun.self],
        defaultSubcommand: ListenRun.self)
}

/// `coral listen on`: set the switch on and remove the stop file. The journal is never touched;
/// one warning line when it is damaged or holds an unresolved intent.
struct ListenOn: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "on", abstract: "Switch Coral on so it presses buttons.")

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let ledger = try Ledger(paths.database)
        CoralCommandSupport.announceWaits(ledger)
        try CoralCommandSupport.emit(
            CoralMac.ListenCommand.setOn(
                true, paths: paths, ledger: ledger,
                journal: JournalFile(paths: paths)))
    }
}

/// `coral listen off`: clear the switch. Coral still records what it would have done.
struct ListenOff: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "off", abstract: "Switch Coral off so it presses nothing.")

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let ledger = try Ledger(paths.database)
        CoralCommandSupport.announceWaits(ledger)
        try CoralCommandSupport.emit(
            CoralMac.ListenCommand.setOn(
                false, paths: paths, ledger: ledger,
                journal: JournalFile(paths: paths)))
    }
}

/// `coral listen check`: read-only dump of the open LuLu windows. Never prompts, opens details
/// or presses, and exits 0 in every case.
struct ListenCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Show the open LuLu windows, their program checks and what Coral would do.")

    @Option(name: .customLong("data-dir"), help: "Accepted for uniformity; check reads no data folder.")
    var dataDir: String?

    func run() async throws {
        _ = try CoralCommandSupport.homeURL()
        let verifier = SystemProgramVerifier()
        let output = await CoralMac.ListenCommand.check(
            windows: LuLuWindows(clock: SystemMonotonicClock()),
            verifier: verifier,
            luluVerified: { verifier.isVerifiedLuLu(pid: $0) })
        try CoralCommandSupport.emit(output)
    }
}

/// `coral permission`: the only command that may prompt, for access to LuLu only.
struct Permission: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permission",
        abstract: "Ask for access to LuLu only, the smallest grant macOS offers.")

    func run() throws {
        _ = try CoralCommandSupport.homeURL()
        try CoralCommandSupport.emit(
            CoralMac.PermissionCommand.run(
                driver: LuLuWindows(clock: SystemMonotonicClock()),
                perAppSupported: CoralMac.PermissionCommand.perAppAccessSupported,
                insideAppBundle: CoralMac.PermissionCommand.insideAppBundle))
    }
}

/// `coral notify on|status` (§8.2).
struct Notify: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "notify",
        abstract: "Allow notifications, or show whether they are allowed.",
        subcommands: [NotifyOn.self, NotifyStatus.self])
}

/// `coral notify on`: ask for authorization. Only works from inside Coral.app.
struct NotifyOn: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "on", abstract: "Ask for notification authorization.")

    func run() async throws {
        _ = try CoralCommandSupport.homeURL()
        let notifier = await MainActor.run { SystemNotifier() }
        try CoralCommandSupport.emit(try await CoralMac.NotifyCommand.on(notifier: notifier))
    }
}

/// `coral notify status`: show the authorization state. Never prompts.
struct NotifyStatus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "Show the notification authorization state.")

    func run() async throws {
        _ = try CoralCommandSupport.homeURL()
        let notifier = await MainActor.run { SystemNotifier() }
        try CoralCommandSupport.emit(await CoralMac.NotifyCommand.status(notifier: notifier))
    }
}
