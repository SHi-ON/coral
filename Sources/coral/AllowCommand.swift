import ArgumentParser
import CoralMac
import Foundation

/// `coral allow ID…` (§8.6): records an owner allow unless the policy blocks the connection.
struct Allow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "allow",
        abstract: "Record an owner allow for a logged connection.")

    @Argument(help: "Entry ids from `coral log`.")
    var ids: [Int64]

    @Option(name: .customLong("data-dir"), help: "Use this data folder instead of the default.")
    var dataDir: String?

    func run() throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        let policy = try CommandSupport.loadPolicy(
            at: paths.policy, home: CoralCommandSupport.homePath(home))
        let ledger = try CommandSupport.existingLedger(paths)
        CoralCommandSupport.announceWaits(ledger)
        try CoralCommandSupport.emit(
            OwnerDecisionCommand.run(
                verdict: .allow, ids: ids, ledger: ledger, policy: policy, now: Date()))
    }
}
