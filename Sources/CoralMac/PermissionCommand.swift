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
        granted ? "LuLu access: granted." : "LuLu access: not granted yet."
    }

    /// Inside the app: ask, and say what holds now.
    public static func run(driver: any WindowDriver, perAppSupported: Bool) throws -> CommandOutput {
        guard perAppSupported else { throw CommandError(unsupportedText) }
        driver.requestPermission()
        return CommandOutput(lines: [line(granted: driver.isPermitted())])
    }

    /// From a terminal: let the app ask. Unless it is granted, open the settings page and say
    /// what to click there; once it is, name the next command while the switch is off.
    public static func fromTerminal(
        relay: AppRelay, home: URL, perAppSupported: Bool
    ) async throws -> CommandOutput {
        guard perAppSupported else { throw CommandError(unsupportedText) }
        let answer = try await relay.ask(["permission"], timeout: .seconds(30))
        if answer == [line(granted: true)] {
            let next = switchIsOff(relay: relay, home: home) ? " Next: coral listen on" : ""
            return CommandOutput(lines: [line(granted: true) + next])
        }
        // The clicks are printed either way, so a page that does not open costs nothing.
        try? relay.launcher.open(settings)
        var app = relay.app.path(percentEncoded: false)
        let homePath = home.path(percentEncoded: false)
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        if app.hasPrefix(prefix) { app = "~/" + app.dropFirst(prefix.count) }
        if app.hasSuffix("/") { app.removeLast() }
        return CommandOutput(
            lines: answer + [
                "In System Settings > Privacy & Security > System & App Protection Override:",
                "  1. Turn on Coral. If it is not listed, click + and choose \(app).",
                "  2. Click Choose Apps and select only LuLu.",
                "  3. Choose At Any Time, then Done.",
            ])
    }

    /// A ledger that is missing means off; one that cannot be read says nothing.
    private static func switchIsOff(relay: AppRelay, home: URL) -> Bool {
        let paths = CoralPaths(home: home, dataDirectory: InstalledApp(bundle: relay.app)?.dataDirectory)
        guard FileManager.default.fileExists(atPath: paths.database.path(percentEncoded: false)) else {
            return true
        }
        return (try? Ledger(paths.database).isOn()) == false
    }
}
