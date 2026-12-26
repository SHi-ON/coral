import ArgumentParser
import CoralMac
import Foundation

/// `coral install`: default policy if none exists, the app bundle swapped by
/// rename, the background job reregistered from the installed app, and the
/// `coral` link, which a Homebrew copy does not make. With `--app`, `--data-dir` and `--no-link` a version under
/// test is installed without touching the one in use.
struct InstallCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract:
            "Install Coral: a default policy if none exists, the app bundle, the background job and the link."
    )

    @Option(
        name: .customLong("app"),
        help: "App bundle path (default: the installed app running this, else /Applications/Coral.app).")
    var app: String?

    @Option(
        name: .customLong("data-dir"),
        help: "Data folder (default: the installed app's, else ~/Library/Application Support/Coral).")
    var dataDir: String?

    @Flag(
        name: .customLong("no-link"),
        help: "Leave ~/.local/bin/coral alone. Only Coral.app is ever linked, and never by a Homebrew copy.")
    var noLink = false

    @Option(
        name: .customLong("signing-identity"),
        help: ArgumentHelp(
            "Fingerprint of the Apple Development identity to sign with, as `security find-identity "
                + "-v -p codesigning` lists it. Needed only on a first install with several teams.",
            valueName: "fingerprint"))
    var signingIdentity: String?

    func run() throws {
        let home = try CommandSupport.homeURL()
        var layout = InstalledApp.layoutToInstall(
            app: url(app), dataDirectory: url(dataDir), running: .running(), home: home)
        if noLink {
            layout = InstallLayout(app: layout.app, dataDirectory: layout.dataDirectory, makeLink: false)
        }
        let running = InstalledApp.running()
        let unsigned = makeInstaller(layout, home: home, identity: .adHoc)
        if let note = try CoralInstaller.checkSource(
            layout: layout, running: running, homebrew: .find(), moving: unsigned.appToMove)
        {
            print(note)
        }
        // Before the identity is chosen: a refusal there must not leave a broken-off update as it is.
        for line in try unsigned.finishInterruptedSwap() {
            print(line)
        }
        let installed = AppBundleInstaller(
            layout: layout, signer: CodesignSigner(identity: .adHoc), previous: unsigned.appToMove)
        let identity = try SigningIdentity.choose(
            among: SigningIdentity.developmentCandidates(), requested: signingIdentity,
            installedTeam: installed.installedTeam())
        let installer = makeInstaller(layout, home: home, identity: identity)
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
        help: "App bundle path (default: the installed app running this, else /Applications/Coral.app).")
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
