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

    @Option(name: .customLong("app"), help: "App bundle path (default: ~/Applications/Coral.app).")
    var app: String?

    @Option(
        name: .customLong("data-dir"), help: "Data folder (default: ~/Library/Application Support/Coral).")
    var dataDir: String?

    @Flag(name: .customLong("no-link"), help: "Do not link ~/.local/bin/coral to the installed binary.")
    var noLink = false

    func run() throws {
        let installer = try makeInstaller(app: app, dataDir: dataDir, makeLink: !noLink)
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

    @Option(name: .customLong("app"), help: "App bundle path (default: ~/Applications/Coral.app).")
    var app: String?

    @Option(
        name: .customLong("data-dir"), help: "Data folder (default: ~/Library/Application Support/Coral).")
    var dataDir: String?

    func run() throws {
        let installer = try makeInstaller(app: app, dataDir: dataDir, makeLink: false)
        for line in try installer.uninstall() { print(line) }
    }
}

private func makeInstaller(app: String?, dataDir: String?, makeLink: Bool) throws -> CoralInstaller {
    guard let homePath = ProcessInfo.processInfo.environment["HOME"], !homePath.isEmpty else {
        throw InstallError("the HOME environment variable is not set")
    }
    let home = URL(filePath: homePath)
    let appURL = app.map { URL(filePath: $0) } ?? InstallLayout.final(home: home).app
    let layout = InstallLayout(
        app: appURL,
        dataDirectory: dataDir.map { URL(filePath: $0) },
        makeLink: makeLink)
    // The team id comes from the certificate at install time and is never
    // stored. Without a certificate the build is ad hoc, and install says so.
    let identity = (try? SigningIdentity.discoverDeveloperIdentity()) ?? .adHoc
    return CoralInstaller(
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
