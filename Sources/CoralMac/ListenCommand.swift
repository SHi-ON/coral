import CoralCore
import Foundation

/// `coral listen on|off` and `coral listen check` (§8.1 of spec-core, §§11–12 of spec-live).
public enum ListenCommand {
    /// Sets the one switch in the ledger. `on` also removes the stop file. The journal is never
    /// touched: an open intent is worked off at listener start and can stop Coral again, and a
    /// damaged journal keeps Coral stopped. Both print one warning line in those cases and still
    /// set the switch. Prints the ledger path that was switched.
    public static func setOn(
        _ on: Bool, paths: CoralPaths, ledger: any LedgerStore, journal: any Journal
    ) throws -> CommandOutput {
        let journalPath = DisplayText.clean(paths.journal.path(percentEncoded: false))
        var warning: String?
        do {
            if try journal.load().intent != nil {
                warning =
                    "warning: the press journal at \(journalPath) holds an unresolved intent; "
                    + "Coral stays stopped until it is settled"
            }
        } catch {
            warning =
                "warning: the press journal at \(journalPath) is damaged; "
                + "Coral stays stopped until it is settled"
        }
        try ledger.setOn(on)
        if on { try journal.removeStop() }
        let line = on ? "listen acting: on" : "listen acting: off, log-only"
        var lines = [
            line,
            "ledger: \(DisplayText.clean(paths.database.path(percentEncoded: false)))",
        ]
        if let warning { lines.append(warning) }
        return CommandOutput(lines: lines)
    }

    /// Read-only dump of every open LuLu window. Permission is only checked, never asked for, and
    /// no window is opened, changed or pressed, so the result is always exit 0.
    public static func check(
        windows: any WindowDriver,
        verifier: any ProgramVerifier,
        luluVerified: @escaping @Sendable (Int32) -> Bool
    ) async -> CommandOutput {
        var lines: [String] = []
        let permitted = windows.isPermitted()
        lines.append("permission for LuLu: \(permitted ? "granted" : "not granted")")
        if !permitted {
            lines.append("LuLu windows: no permission for LuLu")
            lines.append("check changed nothing in the window")
            return CommandOutput(lines: lines)
        }
        let list: WindowList
        switch windows.list() {
        case .success(let listed):
            list = listed
        case .failure(let failure):
            lines.append("LuLu windows: \(unavailableText(failure))")
            lines.append("check changed nothing in the window")
            return CommandOutput(lines: lines)
        }
        let verified = luluVerified(list.lulu.pid)
        lines.append("LuLu (pid \(list.lulu.pid)): \(verified ? "verified" : "not verified")")
        if list.windows.isEmpty { lines.append("LuLu windows: none") }
        for token in list.windows {
            switch windows.read(token) {
            case .invalid:
                lines.append("window \(token.number): invalid")
                lines.append("  would do: press nothing")
            case .reading(.unreadable(_, let reason)):
                lines.append(
                    "window \(token.number): unreadable: \(DisplayText.clean(reason))")
                lines.append("  program check: not checked")
                lines.append("  would do: press nothing")
            case .reading(.collapsed(_, let name, let endpoint)):
                lines.append("window \(token.number): details closed")
                lines.append(
                    "  program: \"\(DisplayText.quotable(name))\" "
                        + "endpoint: \(DisplayText.clean(endpoint))")
                lines.append("  program check: not checked (details closed)")
                lines.append(
                    "  would do: when switched on and untouched, open the details once, "
                        + "read the full alert and decide; this check opens nothing")
            case .reading(.full(let snapshot)):
                lines.append(
                    contentsOf: await fullLines(
                        snapshot, verifier: verifier, luluVerified: verified, listedAt: list.listedAt))
            }
        }
        lines.append("check changed nothing in the window")
        return CommandOutput(lines: lines)
    }

    private static func fullLines(
        _ snapshot: AlertSnapshot, verifier: any ProgramVerifier, luluVerified: Bool, listedAt: UInt64
    ) async -> [String] {
        var lines = ["window \(snapshot.id.window.number): full"]
        var endpoint =
            "\(DisplayText.clean(snapshot.endpoint.shown)):\(snapshot.endpoint.port) "
            + "(\(DisplayText.clean(snapshot.endpoint.transport)))"
        if let address = snapshot.endpoint.address {
            endpoint += " address \(DisplayText.clean(address))"
        }
        lines.append(
            "  program: \"\(DisplayText.quotable(snapshot.name, limit: 40))\" "
                + "pid \(snapshot.pid) path \"\(DisplayText.quotable(snapshot.path))\" "
                + "args \"\(DisplayText.quotable(snapshot.args))\"")
        lines.append("  endpoint: \(endpoint)")
        lines.append(
            "  scope: \(scopeWord(snapshot.scope)) duration: \(durationWord(snapshot.duration)) "
                + "time stamp: \(DisplayText.clean(snapshot.timeStamp))")
        let request = VerificationRequest(
            pid: snapshot.pid, path: snapshot.path, windowFirstSeen: listedAt)
        switch await verifier.verify(request) {
        case .verified(let checked):
            lines.append(
                "  program check: verified (\(DisplayText.signer(checked.program.signer)))")
            lines.append(
                luluVerified
                    ? "  would do: decide from the policy and press Allow or Block "
                        + "if every guard still passes"
                    : "  would do: press nothing until LuLu verifies")
        case .unverified(let reason, _):
            lines.append(
                "  program check: not verified: \(DisplayText.clean(reason))")
            lines.append("  would do: press nothing; the listener tries again")
        case .startedAfterAlert:
            lines.append(
                "  program check: not verified: the process started after the alert appeared")
            lines.append("  would do: leave this alert for good")
        }
        return lines
    }

    private static func unavailableText(_ failure: WindowsUnavailable) -> String {
        switch failure {
        case .noPermission: "no permission for LuLu"
        case .noLuLu: "LuLu is not running"
        case .untrustedLuLu(let reason): "LuLu is not verified: \(DisplayText.clean(reason))"
        case .unreadable(let reason): "unreadable: \(DisplayText.clean(reason))"
        }
    }

    private static func scopeWord(_ scope: RuleScope) -> String {
        switch scope {
        case .process: "process"
        case .processAndChildren: "process + kids"
        case .remoteEndpoint: "remote endpoint"
        }
    }

    private static func durationWord(_ duration: ShownDuration) -> String {
        switch duration {
        case .always: return "always"
        case .processLifetime: return "process lifetime"
        case .once: return "once"
        case .expires(let hours, let minutes):
            let h = hours.map(String.init) ?? "?"
            let m = minutes.map(String.init) ?? "?"
            return "expires in \(h)h \(m)m"
        }
    }
}
