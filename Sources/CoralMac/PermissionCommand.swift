import CoralCore
import Foundation

/// `coral permission` (§8.1): the only command that may prompt, and only for access to LuLu.
/// Below macOS 27.3 there is no per-app option, so it refuses instead of asking for broad access.
public enum PermissionCommand {
    public static let unsupportedText =
        "this macOS version has no LuLu-only access option; Coral refuses to act "
        + "rather than ask for broad access"

    public static var perAppAccessSupported: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }

    public static var insideAppBundle: Bool {
        SystemNotificationCenter.insideAppBundle()
    }

    /// `insideAppBundle` false means this process is not Coral.app: the prompt and the answer then
    /// apply to this process only, while the listener's own answer comes from its status file.
    public static func run(
        driver: any WindowDriver, perAppSupported: Bool, insideAppBundle: Bool
    ) throws -> CommandOutput {
        guard perAppSupported else { throw CommandError(unsupportedText) }
        driver.requestPermission()
        let granted = driver.isPermitted()
        var lines = [
            granted
                ? "permission for LuLu: granted - Coral may now make requests to LuLu"
                : "permission for LuLu: not granted - Coral may not make requests to LuLu",
            "To grant it, open System Settings > Privacy & Security > System & App Protection "
                + "Override and set Coral's access to LuLu to At Any Time.",
        ]
        if !insideAppBundle {
            lines.append(
                "This coral is not running from Coral.app, so this answer applies to this "
                    + "process only; the listener's own answer comes from its status file. "
                    + "Run the coral inside Coral.app instead, for example "
                    + "~/Applications/Coral.app/Contents/MacOS/coral permission.")
        }
        return CommandOutput(lines: lines)
    }
}
