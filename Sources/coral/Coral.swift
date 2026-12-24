import ArgumentParser
import CoralCore

@main
struct Coral: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "coral",
        abstract: "Answers the connection alerts of the LuLu firewall.",
        version: "coral \(CoralVersion.current)",
        subcommands: [
            InstallCommand.self, UninstallCommand.self, Log.self, Allow.self, Block.self, Undo.self,
            Judge.self, Rules.self,
        ])
}
