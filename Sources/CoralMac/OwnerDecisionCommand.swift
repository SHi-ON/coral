import CoralCore
import Foundation

/// `coral allow ID…`, `coral block ID…` and `coral undo ID` (§8.6). Every id is processed;
/// the failures are reported together and make the exit code 1.
public enum OwnerDecisionCommand {
    /// Records an owner allow or block. An allow the policy blocks is refused and not recorded;
    /// a block is never refused. `policy` is needed for the allow check only.
    public static func run(
        verdict: Verdict, ids: [Int64], ledger: any LedgerStore, policy: Policy?, now: Date
    ) throws -> CommandOutput {
        var output = CommandOutput()
        for id in ids {
            guard let entry = try ledger.entry(id) else {
                output.failures.append("id \(id): no such entry")
                continue
            }
            let who = CommandSupport.who(entry.rule)
            if verdict == .allow {
                guard let policy else { throw CommandError("allow needs a policy") }
                if let blocked = policyBlock(entry, policy: policy, now: now) {
                    output.failures.append(
                        "id \(id): refused: policy blocks \(who) "
                            + "(\(DisplayText.clean(blocked.reason))) - edit the policy to allow it")
                    continue
                }
            }
            let reason = verdict == .allow ? "you allowed this connection" : "you blocked this connection"
            _ = try ledger.record(
                entry.rule, Decision(verdict: verdict, source: .owner, reason: reason), at: now)
            output.lines.append(
                "\(id): owner \(verdict.rawValue) recorded for \(who); "
                    + "Coral presses it at the next alert")
        }
        return output
    }

    /// Removes the owner's decision and says what LuLu holds for the connection. No LuLu rule
    /// is deleted or disabled here.
    public static func undo(
        id: Int64, ledger: any LedgerStore, rules: any RulesSource
    ) throws -> CommandOutput {
        guard let entry = try ledger.entry(id) else {
            return CommandOutput(failures: ["id \(id): no such entry"])
        }
        let wasOwner = entry.decision.source == .owner
        if wasOwner { try ledger.removeOwnerDecision(id) }
        let who = CommandSupport.who(entry.rule)
        var line =
            wasOwner
            ? "\(id): owner decision removed for \(who)"
            : "\(id): no owner decision for \(who)"
        do {
            let held = try rules.rules().contains { holds($0, entry.rule) }
            line +=
                held
                ? "; LuLu holds a rule for it - delete or disable it in LuLu's Rules window"
                : "; LuLu holds no rule for it - nothing to delete"
        } catch {
            line += "; LuLu's rules could not be read; check yourself"
        }
        return CommandOutput(lines: [line])
    }

    /// Steps 1 and 4 of §1.5: a block by the policy itself. Owner choices are left out, so an
    /// owner block cannot hide a policy block behind it.
    private static func policyBlock(_ entry: LedgerEntry, policy: Policy, now: Date) -> Decision? {
        let rule = entry.rule
        guard let port = UInt16(rule.port), isExactHost(rule.host) else { return nil }
        let program = Program(key: rule.key, path: rule.path, name: rule.name, signer: rule.signer)
        guard
            let match = policy.match(
                program: program, host: rule.host, port: port, ownerChoices: [], now: now),
            match.decision.verdict == .block, match.decision.source == .policy
        else { return nil }
        return match.decision
    }

    /// An enabled LuLu rule for this program, host and port.
    private static func holds(_ rule: LuLuRule, _ saved: LuLuRule) -> Bool {
        !rule.disabled
            && normalizedHost(rule.host) == normalizedHost(saved.host)
            && rule.port == saved.port
            && (rule.key == saved.key || rule.path == saved.path)
    }
}
