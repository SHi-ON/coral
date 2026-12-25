import ArgumentParser
import CoralMac
import Foundation

/// `coral install`: default policy if none exists, the app bundle swapped by
/// rename, the background job reregistered from the installed app, and the
/// `coral` link. With `--app`, `--data-dir` and `--no-link` a version under
/// test is installed without touching the one in use.
struct InstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract:
            "Install Coral: a default policy if none exists, the app bundle, the background job and the link."
    )

    @Option(
        name: .customLong("app"),
        help: "App bundle path (default: the installed app running this, else ~/Applications/Coral.app).")
    var app: String?

    @Option(
        name: .customLong("data-dir"),
        help: "Data folder (default: the installed app's, else ~/Library/Application Support/Coral).")
    var dataDir: String?

    @Flag(
        name: .customLong("no-link"),
        help: "Do not link ~/.local/bin/coral to the installed binary; only Coral.app is ever linked.")
    var noLink = false

    func run() throws {
        let home = try CommandSupport.homeURL()
        var layout = InstalledApp.layoutToInstall(
            app: url(app), dataDirectory: url(dataDir), running: .running(), home: home)
        if noLink {
            layout = InstallLayout(app: layout.app, dataDirectory: layout.dataDirectory, makeLink: false)
        }
        let installer = makeInstaller(
            layout, home: home, identity: try SigningIdentity.discoverDeveloperIdentity())
        for line in try installer.install() { print(line) }
    }
}

/// `coral uninstall`: unregister the job, remove its plist file and link.
/// The policy, the ledger and the app bundle stay.
struct UninstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract:
            "Remove the Coral background job and link. The policy, ledger and app bundle stay.")

    @Option(
        name: .customLong("app"),
        help: "App bundle path (default: the installed app running this, else ~/Applications/Coral.app).")
    var app: String?

    @Option(
        name: .customLong("data-dir"),
        help: "Data folder (default: the installed app's, else ~/Library/Application Support/Coral).")
    var dataDir: String?

    func run() throws {
        let home = try CommandSupport.homeURL()
        let layout = InstalledApp.layoutToUninstall(
            app: url(app), dataDirectory: url(dataDir), running: .running(), home: home)
        // Nothing is signed here.
        let installer = makeInstaller(layout, home: home, identity: .adHoc)
        for line in try installer.uninstall() { print(line) }
    }
}

private func url(_ path: String?) -> URL? {
    path.map { URL(filePath: $0).absoluteURL }
}

private func makeInstaller(_ layout: InstallLayout, home: URL, identity: SigningIdentity) -> CoralInstaller {
    CoralInstaller(
        layout: layout, home: home, sourceExecutable: ownExecutable(), identity: identity)
}

/// The binary to put in the bundle: this running executable, resolved through
/// the `~/.local/bin/coral` link when install runs from the installed app.
private func ownExecutable() -> URL {
    if let bundled = Bundle.main.executableURL,
        FileManager.default.fileExists(atPath: bundled.path(percentEncoded: false))
    {
        return bundled.resolvingSymlinksInPath()
    }
    let argument = CommandLine.arguments.first ?? ""
    var url = URL(filePath: argument)
    if !argument.hasPrefix("/") {
        url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: argument)
    }
    return url.resolvingSymlinksInPath()
}
