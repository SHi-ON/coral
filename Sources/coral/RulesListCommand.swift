import ArgumentParser
import CoralMac
import Foundation

/// `coral rules …` (§8.13): `list` is the only form.
struct Rules: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rules",
        abstract: "Read LuLu's saved rules.",
        subcommands: [RulesList.self])
}

/// `coral rules list [FILTER] [--json]` (§8.13).
struct RulesList: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List LuLu's rules, optionally filtered.")

    @Argument(help: "Case-insensitive substring of key, path, host or uuid.")
    var filter: String?

    @Flag(help: "Print a JSON array.")
    var json = false

    func run() throws {
        _ = try CoralCommandSupport.homeURL()
        try CoralCommandSupport.emit(
            CoralMac.RulesListCommand.run(rules: LuLuRulesFile(), filter: filter, json: json))
    }
}
