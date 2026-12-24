import Foundation

/// The launchd plist sealed inside the bundle at `Contents/Library/LaunchAgents`.
/// It holds no per-user log path: launchd does not expand `~`, and the listener opens
/// and rotates its own files. `--data-dir` travels as a program argument instead.
public enum ListenerServicePlist {
    public static func dictionary(layout: InstallLayout) -> [String: Any] {
        [
            "Label": layout.serviceLabel,
            "BundleProgram": "Contents/MacOS/\(CoralBundle.executableName)",
            "ProgramArguments": [CoralBundle.executableName] + layout.serviceArguments,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua",
        ]
    }

    public static func xmlData(layout: InstallLayout) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: dictionary(layout: layout), format: .xml, options: 0)
    }
}
