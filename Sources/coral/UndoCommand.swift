import ArgumentParser
import CoralMac
import Foundation

/// `coral undo ID` (§8.6): removes the owner's decision; a LuLu rule for it is left in place.
struct Undo: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo",
        abstract: "Remove your decision for a logged connection.")

    @Argument(help: "The entry id from `coral log`.")
    var id: Int64

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let ledger = try CommandSupport.existingLedger(paths)
        CoralCommandSupport.announceWaits(ledger)
        try CoralCommandSupport.emit(
            OwnerDecisionCommand.undo(id: id, ledger: ledger, rules: LuLuRulesFile()))
    }
}
