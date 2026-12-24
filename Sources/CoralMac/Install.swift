import Foundation

/// Why an install or uninstall could not be finished.
public struct InstallError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// One `coral install` or `coral uninstall` run against one layout.
///
/// Install writes the default policy only when none exists (create-new, never
/// overwrite), reads the switch from the ledger and then leaves it alone:
/// nothing here calls `setOn`, so the switch survives an update unchanged and
/// a fresh installation, whose ledger has no switch row yet, is off. The
/// bundle is built and checked beside the app in use and swapped by rename,
/// with the job unregistered at the last point before the swap and registered
/// again from the installed app afterwards. The ledger, the stop file and
/// the press journal in the data folder are never touched: a press that is
/// outstanding while the job comes and goes finishes or is covered by the
/// journal the new listener works off at startup. With no codesigning
/// certificate the bundle is signed ad hoc and the run says so; refusing to
/// act with an ad hoc signature is the listener's gate, not install's, and
/// install never turns the switch on to get around it.
public struct CoralInstaller: Sendable {
    public let layout: InstallLayout
    public let home: URL
    public let paths: CoralPaths
    public let sourceExecutable: URL
    public let identity: SigningIdentity

    private let signer: any AppBundleSigning
    private let service: ListenerService
    private let onStep: @Sendable (SwapStep) throws -> Void

    public init(
        layout: InstallLayout,
        home: URL,
        sourceExecutable: URL,
        identity: SigningIdentity,
        signer: (any AppBundleSigning)? = nil,
        service: ListenerService? = nil,
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) {
        self.layout = layout
        self.home = home
        paths = CoralPaths(home: home, dataDirectory: layout.dataDirectory)
        self.sourceExecutable = sourceExecutable
        self.identity = identity
        self.signer = signer ?? CodesignSigner(identity: identity)
        self.service = service ?? ListenerService(layout: layout)
        self.onStep = onStep
    }

    /// The policy a fresh installation gets: switched-off by default, and
    /// unsure cases are left for the owner.
    public static let defaultPolicyText = """
        # Coral policy. Coral installs this file only when none exists and
        # never overwrites it afterwards. Edit it; Coral picks the change up.

        # Your plain words, sent to the judge with every case it is asked about.
        statement = "Allow what a program needs. Do not allow telemetry."

        # When neither this policy nor the judge gives a clear answer, leave
        # the alert open for you. The other choice is "allow_all", which
        # presses Allow for a limited time instead; letting unknown programs
        # through is your explicit choice, so the default is "leave".
        on_undecided = "leave"
        """

    private var binary: URL {
        layout.app.appending(path: "Contents/MacOS/\(CoralBundle.executableName)")
    }

    private var link: URL { home.appending(path: ".local/bin/coral") }

    /// Installs or updates this layout. Returns one line per fact, for the
    /// command to print.
    public func install() throws -> [String] {
        var lines = [try writeDefaultPolicyIfMissing()]

        let ledgerExisted = FileManager.default.fileExists(
            atPath: paths.database.path(percentEncoded: false))
        let ledger = try Ledger(paths.database)
        let wasOn = try ledger.isOn()

        if identity.isAdHoc {
            lines.append(
                "warning: no codesigning certificate found, so this build is signed ad hoc: "
                    + "development only, and Coral refuses to act with an ad hoc signature")
        }

        try AppBundleInstaller(layout: layout, signer: signer).install(
            sourceExecutable: sourceExecutable,
            beforeSwap: { try service.unregister() },
            onStep: onStep)

        lines.append(registrationLine(try service.register()))

        if layout.makeLink {
            try makeLink()
            lines.append(
                "linked \(link.path(percentEncoded: false)) to \(binary.path(percentEncoded: false))")
        }

        lines.append(
            ledgerExisted
                ? "switch unchanged: \(wasOn ? "on" : "off")"
                : "new installation: switch is off")
        return lines
    }

    /// Unregisters this layout's job and removes its job plist file and its
    /// link. The policy, the ledger and the app bundle stay.
    public func uninstall() throws -> [String] {
        try service.unregister()
        var lines = ["unregistered background job \(layout.serviceLabel)"]

        let plist = home.appending(path: "Library/LaunchAgents/\(layout.servicePlistName)")
        if FileManager.default.fileExists(atPath: plist.path(percentEncoded: false)) {
            try remove(plist, "job plist")
            lines.append("removed job plist at \(plist.path(percentEncoded: false))")
        }

        if linkPointsToBinary() {
            try remove(link, "link")
            lines.append("removed link at \(link.path(percentEncoded: false))")
        }

        lines.append("kept policy at \(paths.policy.path(percentEncoded: false))")
        lines.append("kept ledger at \(paths.database.path(percentEncoded: false))")
        lines.append("app bundle stays at \(layout.app.path(percentEncoded: false))")
        return lines
    }

    /// Finishes an interrupted bundle swap, as the next install does first.
    public func recover() throws {
        try AppBundleInstaller(layout: layout, signer: signer).recover()
    }

    private func writeDefaultPolicyIfMissing() throws -> String {
        let folder = paths.policy.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            throw InstallError(
                "creating \(folder.path(percentEncoded: false)) failed: \(error.localizedDescription)")
        }
        do {
            try Data(Self.defaultPolicyText.utf8).write(
                to: paths.policy, options: [.withoutOverwriting])
        } catch {
            if FileManager.default.fileExists(atPath: paths.policy.path(percentEncoded: false)) {
                return
                    "policy already exists at \(paths.policy.path(percentEncoded: false)); "
                    + "leaving it unchanged"
            }
            throw InstallError(
                "writing the default policy at \(paths.policy.path(percentEncoded: false)) "
                    + "failed: \(error.localizedDescription)")
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: paths.policy.path(percentEncoded: false))
        return "installed default policy at \(paths.policy.path(percentEncoded: false))"
    }

    private func registrationLine(_ status: ListenerServiceStatus) -> String {
        switch status {
        case .enabled:
            return "background job registered: \(layout.serviceLabel)"
        case .requiresApproval:
            return
                "background job \(layout.serviceLabel) is waiting for approval: "
                + "enable Coral in System Settings > General > Login Items"
        case .notRegistered, .notFound:
            return "background job \(layout.serviceLabel) is not registered"
        }
    }

    private func makeLink() throws {
        let folder = link.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        } catch {
            throw InstallError(
                "creating \(folder.path(percentEncoded: false)) failed: \(error.localizedDescription)")
        }
        if let destination = try? FileManager.default.destinationOfSymbolicLink(
            atPath: link.path(percentEncoded: false))
        {
            if resolvesToBinary(destination) { return }
            try remove(link, "link")
        } else if FileManager.default.fileExists(atPath: link.path(percentEncoded: false)) {
            throw InstallError(
                "\(link.path(percentEncoded: false)) already exists and is not a link; "
                    + "remove it and run install again")
        }
        do {
            try FileManager.default.createSymbolicLink(
                atPath: link.path(percentEncoded: false),
                withDestinationPath: binary.path(percentEncoded: false))
        } catch {
            throw InstallError(
                "linking \(link.path(percentEncoded: false)) failed: \(error.localizedDescription)")
        }
    }

    private func linkPointsToBinary() -> Bool {
        guard
            let destination = try? FileManager.default.destinationOfSymbolicLink(
                atPath: link.path(percentEncoded: false))
        else { return false }
        return resolvesToBinary(destination)
    }

    private func resolvesToBinary(_ destination: String) -> Bool {
        let url: URL
        if destination.hasPrefix("/") {
            url = URL(filePath: destination)
        } else {
            url = link.deletingLastPathComponent().appending(path: destination)
        }
        return url.resolvingSymlinksInPath().path(percentEncoded: false)
            == binary.resolvingSymlinksInPath().path(percentEncoded: false)
    }

    private func remove(_ url: URL, _ what: String) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw InstallError(
                "removing the \(what) at \(url.path(percentEncoded: false)) failed: "
                    + error.localizedDescription)
        }
    }
}
