import CoralCore
import Foundation

/// An installed Coral bundle and what it says about itself: its sealed job plist names the job
/// and, for a version under test, the data folder.
public struct InstalledApp: Equatable, Sendable {
    public let app: URL
    public let dataDirectory: URL?
    public let version: String?

    public var layout: InstallLayout {
        InstallLayout(app: app, dataDirectory: dataDirectory, makeLink: dataDirectory == nil)
    }

    public var binary: URL { app.appending(path: "Contents/MacOS/\(CoralBundle.executableName)") }

    /// Nil when there is no Coral bundle there, for example the older version's app.
    public init?(bundle: URL) {
        guard
            let info = Self.plist(bundle.appending(path: "Contents/Info.plist")),
            info["CFBundleIdentifier"] as? String == CoralBundle.identifier
        else { return nil }
        app = bundle
        version = info["CFBundleShortVersionString"] as? String
        let agents = bundle.appending(path: "Contents/Library/LaunchAgents")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: agents.path)) ?? []
        let job = names.first { $0.hasSuffix(".plist") }.flatMap { Self.plist(agents.appending(path: $0)) }
        let arguments = job?["ProgramArguments"] as? [String] ?? []
        if let flag = arguments.firstIndex(of: "--data-dir"), flag + 1 < arguments.count {
            dataDirectory = URL(filePath: arguments[flag + 1])
        } else {
            dataDirectory = nil
        }
    }

    /// The one line `status` and `doctor` say when the installed app is another version than
    /// this command, which is what `brew upgrade` leaves until `coral install`.
    static func versionMismatch(installed: String?, command: String = CoralVersion.current) -> String? {
        guard let installed, installed != command else { return nil }
        return "the installed app is \(DisplayText.clean(installed)) and this command is \(command)"
    }

    /// The bundle an executable lives in, through the `coral` link too; nil for a plain build.
    public static func containing(executable: URL) -> InstalledApp? {
        let file = executable.resolvingSymlinksInPath()
        let folder = file.deletingLastPathComponent()
        let contents = folder.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard folder.lastPathComponent == "MacOS", contents.lastPathComponent == "Contents",
            bundle.pathExtension == "app"
        else { return nil }
        return InstalledApp(bundle: bundle)
    }

    public static func running() -> InstalledApp? {
        Bundle.main.executableURL.flatMap { containing(executable: $0) }
    }

    /// Where the installed app is: in `/Applications`, else still in `~/Applications`. With neither,
    /// where it would go.
    public static func defaultLayout(
        home: URL, applications: URL = InstallLayout.applications
    ) -> InstallLayout {
        let current = InstallLayout.final(in: applications)
        let former = InstallLayout.former(home: home)
        if InstalledApp(bundle: current.app) == nil, InstalledApp(bundle: former.app) != nil {
            return former
        }
        return current
    }

    /// The layout `install` works on: the options, else what the running app or the app already
    /// at that path says about itself. An app running from `~/Applications` is not kept there.
    /// Only the app named Coral gets the `coral` link.
    public static func layoutToInstall(
        app: URL?, dataDirectory: URL?, running: InstalledApp?, home: URL,
        applications: URL = InstallLayout.applications
    ) -> InstallLayout {
        let former = InstallLayout.former(home: home).app
        var kept = running
        if let running, running.dataDirectory == nil, sameFile(running.app, former) { kept = nil }
        let target = app ?? kept?.app ?? InstallLayout.final(in: applications).app
        // An interrupted swap may have left the app only as its backup.
        let installed =
            InstalledApp(bundle: target) ?? InstalledApp(bundle: InstallLayout(app: target).backupApp)
        return InstallLayout(
            app: target,
            dataDirectory: dataDirectory ?? installed?.dataDirectory,
            makeLink: target.lastPathComponent == "Coral.app")
    }

    /// The layout `uninstall` works on: the installed bundle's own record comes first, because it
    /// names the job that was registered.
    public static func layoutToUninstall(
        app: URL?, dataDirectory: URL?, running: InstalledApp?, home: URL,
        applications: URL = InstallLayout.applications
    ) -> InstallLayout {
        let target = app ?? running?.app ?? defaultLayout(home: home, applications: applications).app
        return InstalledApp(bundle: target)?.layout
            ?? InstallLayout(app: target, dataDirectory: dataDirectory)
    }

    static func sameFile(_ one: URL, _ other: URL) -> Bool {
        one.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path
    }

    private static func plist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }
}
