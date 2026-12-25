import ArgumentParser
import CoralMac
import Foundation

/// `coral log [ID] [--left] [--limit N]` (§8.7).
struct Log: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "log", abstract: "Show recorded decisions, newest first.")

    @Argument(help: "One entry to show in full, with its history.")
    var id: Int64?

    @Flag(help: "Only entries whose latest verdict is ask (left).")
    var left = false

    @Option(help: "How many entries to show. Default 20.")
    var limit = 20

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let ledger = try CommandSupport.existingLedger(paths)
        try CoralCommandSupport.emit(
            CoralMac.LogCommand.run(ledger: ledger, id: id, left: left, limit: limit))
    }
}
