import ArgumentParser
import CoralMac
import Foundation

/// `coral block ID…` (§8.6): records an owner block. Never refused; it outranks policy allows.
struct Block: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "block",
        abstract: "Record an owner block for a logged connection.")

    @Argument(help: "Entry ids from `coral log`.")
    var ids: [Int64]

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let ledger = try CommandSupport.existingLedger(paths)
        CoralCommandSupport.announceWaits(ledger)
        try CoralCommandSupport.emit(
            OwnerDecisionCommand.run(
                verdict: .block, ids: ids, ledger: ledger, policy: nil, now: Date()))
    }
}
