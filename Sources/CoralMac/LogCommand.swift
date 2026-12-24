import CoralCore
import Foundation

/// `coral log [ID] [--left] [--limit N]` (§8.7). Newest first; a left entry is one whose latest
/// verdict is `ask`, whatever LuLu holds.
public enum LogCommand {
    public static func run(
        ledger: any LedgerStore, id: Int64? = nil, left: Bool = false, limit: Int = 20
    ) throws -> CommandOutput {
        guard limit >= 0 else { throw CommandError("--limit must not be negative") }
        if let id { return try one(ledger, id: id) }
        let entries = try ledger.entries(verdict: left ? .leave : nil, limit: limit)
        if left, entries.isEmpty { return CommandOutput(lines: ["nothing left"]) }
        return CommandOutput(lines: entries.map(line))
    }

    /// `entry ID: who verdict source applied=… last=T`, then one line per history row.
    private static func one(_ ledger: any LedgerStore, id: Int64) throws -> CommandOutput {
        guard let entry = try ledger.entry(id) else {
            throw CommandError("id \(id): no such entry")
        }
        var lines = [
            "entry \(id): \(CommandSupport.who(entry.rule)) "
                + "\(CommandSupport.verdictWord(entry.decision.verdict)) \(entry.decision.source.rawValue) "
                + "applied=\(entry.applied ? "yes" : "no") last=\(DisplayText.time(entry.lastTried))"
        ]
        for row in try ledger.history(id) {
            var line =
                "\(DisplayText.time(row.decided))  "
                + "\(CommandSupport.verdictWord(row.decision.verdict))/\(row.decision.source.rawValue) "
                + "applied=\(row.applied ? "yes" : "no") scores=\(CommandSupport.scoresText(row.decision.scores))"
            let reason = DisplayText.clean(row.decision.reason)
            if !reason.isEmpty { line += " \(reason)" }
            lines.append(line)
        }
        return CommandOutput(lines: lines)
    }

    /// `T  #ID verdict/source who applied=yes|no scores=k=0.00,…|- reason`
    private static func line(_ entry: LedgerEntry) -> String {
        var text =
            "\(DisplayText.time(entry.decided))  #\(entry.id) "
            + "\(CommandSupport.verdictWord(entry.decision.verdict))/\(entry.decision.source.rawValue) "
            + "\(CommandSupport.who(entry.rule)) applied=\(entry.applied ? "yes" : "no") "
            + "scores=\(CommandSupport.scoresText(entry.decision.scores))"
        let reason = DisplayText.clean(entry.decision.reason)
        if !reason.isEmpty { text += " \(reason)" }
        return text
    }
}
