import CoralCore
import Foundation

/// `coral permission` (§8.1): the only command that may prompt, and only for access to LuLu.
/// Below macOS 27.3 there is no per-app option, so it refuses instead of asking for broad access.
public enum PermissionCommand {
    public static let unsupportedText =
        "this macOS version has no LuLu-only access option; Coral refuses to act "
        + "rather than ask for broad access"

    /// The pane macOS 27 titles System & App Protection Override.
    static let settings = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
            + "?Privacy_Accessibility")!

    public static var perAppAccessSupported: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }

    static func line(granted: Bool) -> String {
        granted
            ? "permission for LuLu: granted - Coral may now make requests to LuLu"
            : "permission for LuLu: not granted - Coral may not make requests to LuLu"
    }

    /// Inside the app: ask, and say what holds now.
    public static func run(driver: any WindowDriver, perAppSupported: Bool) throws -> CommandOutput {
        guard perAppSupported else { throw CommandError(unsupportedText) }
        driver.requestPermission()
        return CommandOutput(lines: [line(granted: driver.isPermitted())])
    }

    /// From a terminal: let the app ask, and unless it is granted open the settings page and
    /// say what to click there.
    public static func fromTerminal(
        relay: AppRelay, home: URL, perAppSupported: Bool
    ) async throws -> CommandOutput {
        guard perAppSupported else { throw CommandError(unsupportedText) }
        var lines = try await relay.ask(["permission"], timeout: .seconds(30))
        guard lines != [line(granted: true)] else { return CommandOutput(lines: lines) }
        let place = "Privacy & Security > System & App Protection Override."
        do {
            try relay.launcher.open(settings)
            lines.append("System Settings: \(place)")
        } catch {
            lines.append("Open System Settings > \(place)")
        }
        var app = relay.app.path(percentEncoded: false)
        let homePath = home.path(percentEncoded: false)
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        if app.hasPrefix(prefix) { app = "~/" + app.dropFirst(prefix.count) }
        if app.hasSuffix("/") { app.removeLast() }
        lines.append("Set Coral's access to LuLu to At Any Time.")
        lines.append("If Coral is not listed, add \(app) with +.")
        return CommandOutput(lines: lines)
    }
}
