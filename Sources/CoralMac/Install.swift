import Darwin
import Foundation
import os

/// Why an install or uninstall could not be finished.
public struct InstallError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// One `coral install` or `coral uninstall` run against one layout.
///
/// Install writes the starter policy only when none exists (create-new, never
/// overwrite), reads the switch from the ledger and then leaves it alone:
/// nothing here calls `setOn`, so the switch survives an update unchanged and
/// a fresh installation, whose ledger has no switch row yet, is off. A swap an
/// earlier run broke off is finished first. The bundle is built beside the app
/// in use, refused if it would not keep that app's access, and swapped by
/// rename, with the job unregistered at the last point before the swap and
/// registered again from the installed app afterwards. The ledger, the stop
/// file and the press journal in the data folder are never touched: a press
/// that is outstanding while the job comes and goes finishes or is covered by
/// the journal the new listener works off at startup. An ad hoc signature is
/// announced; refusing to act with one is the listener's gate, not install's,
/// and install never turns the switch on to get around it.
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

    private var binary: URL {
        layout.app.appending(path: "Contents/MacOS/\(CoralBundle.executableName)")
    }

    private var link: URL { home.appending(path: ".local/bin/coral") }

    /// Installs or updates this layout. Returns one line per fact, for the
    /// command to print.
    public func install() throws -> [String] {
        var lines = try finishInterruptedSwap()
        // Refused before anything else changes.
        if layout.makeLink { try checkLinkPlace() }
        lines += try writeDefaultPolicyIfMissing()

        let ledgerExisted = FileManager.default.fileExists(
            atPath: paths.database.path(percentEncoded: false))
        let ledger = try Ledger(paths.database)
        let wasOn = try ledger.isOn()
        let switchLine =
            ledgerExisted ? "switch unchanged: \(wasOn ? "on" : "off")" : "new installation: switch is off"

        if identity.isAdHoc {
            lines.append(
                "warning: no Apple Development certificate found, so this build is signed ad hoc: "
                    + "development only, and Coral refuses to act with an ad hoc signature")
        }

        // The old app's program unregisters itself; after the swap the new one registers.
        let removal = OSAllocatedUnfairLock<ListenerService.Removal?>(initialState: nil)
        let updating = FileManager.default.fileExists(atPath: layout.app.path(percentEncoded: false))
        do {
            try AppBundleInstaller(layout: layout, signer: signer).install(
                sourceExecutable: sourceExecutable,
                beforeSwap: {
                    let removed = try service.unregister()
                    removal.withLock { $0 = removed }
                },
                onStep: onStep)
        } catch {
            // The old app is back, so its job comes back too.
            if updating, removal.withLock({ $0 }) == .unregistered {
                do {
                    _ = try service.register()
                } catch let second {
                    throw failure(
                        ["\(error)", "the old job could not be registered again: \(second)"],
                        after: lines, switchLine)
                }
            }
            throw error
        }

        var stale = false
        if updating, case .stopped(let reason) = removal.withLock({ $0 }) {
            stale = true
            lines.append(
                "note: the old program could not unregister its job (\(reason)), so the job was stopped")
        }
        do {
            lines.append(registrationLine(try service.register(replacingStale: stale)))
            if layout.makeLink { lines += try makeLink() }
        } catch {
            throw failure(["the new app is in place, but: \(error)"], after: lines, switchLine)
        }

        lines.append(switchLine)
        return lines
    }

    /// Recovers a swap an earlier run broke off and registers the job of the app that is there
    /// again, so that a later refusal does not leave it without its listener.
    public func finishInterruptedSwap() throws -> [String] {
        let bundles = AppBundleInstaller(layout: layout, signer: signer)
        guard bundles.isInterrupted else { return [] }
        try bundles.recover()
        guard InstalledApp(bundle: layout.app) != nil else { return [] }
        let recovered = "an earlier update had been interrupted; recovered the app"
        do {
            return [recovered, registrationLine(try service.register())]
        } catch {
            return [recovered, "note: its job could not be registered again: \(error)"]
        }
    }

    /// An install that failed with something to tell: what went wrong, then what had been done.
    private func failure(_ problems: [String], after lines: [String], _ switchLine: String) -> InstallError {
        InstallError((problems + lines + [switchLine]).joined(separator: "\n"))
    }

    /// Unregisters this layout's job and removes its job plist file and its
    /// link. The policy, the ledger and the app bundle stay.
    public func uninstall() throws -> [String] {
        var lines: [String]
        switch try service.unregister() {
        case .unregistered: lines = ["unregistered background job \(layout.serviceLabel)"]
        case .stopped(let reason):
            lines = [
                "stopped background job \(layout.serviceLabel), but could not unregister it (\(reason)); "
                    + "switch Coral off in System Settings > General > Login Items if it is still listed"
            ]
        }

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

    /// The starter policy, if there is none. A folder that is world-readable is only noted.
    private func writeDefaultPolicyIfMissing() throws -> [String] {
        let folder = paths.policy.deletingLastPathComponent().path(percentEncoded: false)
        let policyPath = paths.policy.path(percentEncoded: false)
        let written: StarterPolicy.Written
        do {
            written = try StarterPolicy.writeIfMissing(at: paths.policy)
        } catch {
            throw InstallError("\(error)")
        }
        var lines: [String] = []
        if written.folderIsWorldReadable {
            lines.append(
                "note: the policy folder at \(folder) already existed and is world-readable; "
                    + "leaving its permissions unchanged")
        }
        lines.append(
            written.created
                ? "installed default policy at \(policyPath)"
                : "policy already exists at \(policyPath); leaving it unchanged")
        return lines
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

    /// Throws unless the link can be made without losing something: the place is free, or holds a
    /// link or file that is Coral's.
    private func checkLinkPlace() throws {
        let path = link.path(percentEncoded: false)
        // `fileExists` follows links, so a dangling one counts as free.
        guard FileManager.default.fileExists(atPath: path), !linkPointsToBinary() else { return }
        guard Self.isCoralProgram(link.resolvingSymlinksInPath()) else {
            throw InstallError(
                "\(path) is not a program Coral recognizes as its own, so it stays; "
                    + "move it away or install with --no-link")
        }
    }

    /// What the older version and this one say about themselves in their help.
    private static let ownWords = [
        "Reviews new LuLu passive blocks and decides which ones to allow",
        "Answers the connection alerts of the LuLu firewall",
    ]

    private static func isCoralProgram(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        // A compiled program, not a script or a note that quotes these words.
        let magic = [UInt8](data.prefix(4))
        guard magic == [0xCF, 0xFA, 0xED, 0xFE] || magic == [0xCA, 0xFE, 0xBA, 0xBE] else {
            return false
        }
        return ownWords.contains { data.range(of: Data($0.utf8)) != nil }
    }

    private func makeLink() throws -> [String] {
        let folder = link.deletingLastPathComponent()
        let path = link.path(percentEncoded: false)
        let target = binary.path(percentEncoded: false)
        let linked = ["linked \(path) to \(target)"]
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true)
        } catch {
            throw InstallError(
                "creating \(folder.path(percentEncoded: false)) failed: \(error.localizedDescription)")
        }
        try checkLinkPlace()
        var moved: [String] = []
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: path) {
            if resolvesToBinary(destination) { return linked }
            try remove(link, "link")
        } else if FileManager.default.fileExists(atPath: path) {
            var aside = path + ".older"
            var number = 2
            while (try? FileManager.default.attributesOfItem(atPath: aside)) != nil {
                aside = "\(path).older-\(number)"
                number += 1
            }
            do {
                try FileManager.default.moveItem(atPath: path, toPath: aside)
            } catch {
                throw InstallError("moving \(path) to \(aside) failed: \(error.localizedDescription)")
            }
            moved = ["moved the older Coral at \(path) to \(aside)"]
        }
        do {
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        } catch {
            throw InstallError("linking \(path) failed: \(error.localizedDescription)")
        }
        return moved + linked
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
