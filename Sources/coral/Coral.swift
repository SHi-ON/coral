import ArgumentParser
import CoralCore
import CoralMac
import Foundation

@main
struct Coral: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "coral",
        abstract: "Answers the connection alerts of the LuLu firewall.",
        version: "coral \(CoralVersion.current)",
        subcommands: [
            InstallCommand.self, UninstallCommand.self, Log.self, Allow.self, Block.self, Undo.self,
            Judge.self, PolicyTool.self, Rules.self, StatusCommand.self, DoctorCommand.self, Listen.self,
            Permission.self, Notify.self, Service.self,
        ])
}

private func commandContext(_ dataDir: String?) throws -> CommandContext {
    do { return try CommandContext.build(dataDirectory: dataDir) } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        throw ExitCode(1)
    }
}

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show the switch, listener, judge and open alerts.")

    @Flag(help: "Print one JSON object instead of text.")
    var json = false

    @Option(help: "Data folder instead of the default.")
    var dataDir: String?

    func run() async throws {
        let context = try commandContext(dataDir)
        let now = Date()
        let report = await CoralStatus.gather(
            paths: context.paths, home: context.home, now: now,
            sources: .live(layout: context.layout, luluRulesPath: context.paths.luluRules.path))
        print(json ? CoralStatus.json(report) : CoralStatus.text(report, now: now))
    }
}

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check LuLu, the policy, the background job, the signature and the judge.")

    @Option(help: "Data folder instead of the default.")
    var dataDir: String?

    func run() async throws {
        let context = try commandContext(dataDir)
        let result = await CoralDoctor.run(
            paths: context.paths, home: context.home, layout: context.layout, now: Date(),
            sources: .live(layout: context.layout))
        print(CoralDoctor.text(result))
        if result.problemCount > 0 { throw ExitCode(1) }
    }
}
