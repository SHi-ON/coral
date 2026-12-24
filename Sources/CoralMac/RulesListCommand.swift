import CoralCore
import Foundation

/// `coral rules list [FILTER] [--json]` (§8.13): read only, archive order in JSON, grouped by
/// key in text. Both forms are the ones `RulesArchive` builds for the fixtures.
public enum RulesListCommand {
    public static func run(
        rules: any RulesSource, filter: String? = nil, json: Bool = false,
        timeZone: TimeZone = .current
    ) throws -> CommandOutput {
        let all: [LuLuRule]
        do {
            all = try rules.rules()
        } catch let error as ArchiveError {
            throw CommandError(DisplayText.clean(error.description))
        } catch {
            throw CommandError(DisplayText.clean("\(error)"))
        }
        let filtered = RulesArchive.filtered(all, by: filter)
        let text =
            json
            ? RulesArchive.listJSON(filtered, timeZone: timeZone)
            : RulesArchive.listText(filtered, timeZone: timeZone)
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return CommandOutput(lines: lines)
    }
}
