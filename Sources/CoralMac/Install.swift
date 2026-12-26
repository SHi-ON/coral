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
/// A Coral that is still in `~/Applications` moves to the layout: the new app is built and checked
/// against the old one's signature first, the old job is unregistered, the new app is put in place
/// and its job registered, and only then the old app is removed. Until then any failure leaves the
/// old app in use.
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

    private let former: InstallLayout
    private let signer: any AppBundleSigning
    private let service: ListenerService
    private let formerService: ListenerService
    /// Drops a bundle's Launch Services record, so that macOS does not list an app that is gone.
    private let forget: @Sendable (URL) -> Void
    private let onStep: @Sendable (SwapStep) throws -> Void

    public init(
        layout: InstallLayout,
        home: URL,
        sourceExecutable: URL,
        identity: SigningIdentity,
        signer: (any AppBundleSigning)? = nil,
        service: ListenerService? = nil,
        formerService: ListenerService? = nil,
        forget: @escaping @Sendable (URL) -> Void = CoralInstaller.unregisterFromLaunchServices,
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) {
        self.layout = layout
        self.home = home
        paths = CoralPaths(home: home, dataDirectory: layout.dataDirectory)
        self.sourceExecutable = sourceExecutable
        self.identity = identity
        self.signer = signer ?? CodesignSigner(identity: identity)
        self.service = service ?? ListenerService(layout: layout)
        former = InstallLayout.former(home: home)
        self.formerService = formerService ?? ListenerService(layout: former)
        self.forget = forget
        self.onStep = onStep
    }

    private var binary: URL { Self.binary(in: layout.app) }

    private static func binary(in app: URL) -> URL {
        app.appending(path: "Contents/MacOS/\(CoralBundle.executableName)")
    }

    /// Whether this layout takes over from `~/Applications`: it is the final one, somewhere else.
    private var replacesFormer: Bool {
        layout.isFinal && !InstalledApp.sameFile(layout.app, former.app)
    }

    /// The Coral in `~/Applications` that install moves; nil when there is none.
    public var appToMove: URL? {
        guard replacesFormer, let installed = InstalledApp(bundle: former.app),
            installed.dataDirectory == nil
        else { return nil }
        return former.app
    }

    public static func unregisterFromLaunchServices(_ app: URL) {
        let process = Process()
        process.executableURL = URL(
            filePath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
                + "LaunchServices.framework/Support/lsregister")
        process.arguments = ["-u", app.path(percentEncoded: false)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Best effort: macOS drops the record of a deleted app by itself, only later.
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }

    /// Throws unless this user can write where the app goes. Coral never asks for more rights
    /// and never picks another folder by itself.
    private func checkDestination() throws {
        let parent = layout.app.deletingLastPathComponent()
        var folder = parent
        while !FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)),
            folder.pathComponents.count > 1
        {
            folder.deleteLastPathComponent()
        }
        guard !FileManager.default.isWritableFile(atPath: folder.path(percentEncoded: false)) else {
            return
        }
        let own = former.app.path(percentEncoded: false)
        throw InstallError(
            "\(parent.path(percentEncoded: false)) is not writable for your user, so nothing was changed. "
                + "Coral never uses sudo. Run this from an administrator account, or choose a folder "
                + "you can write to: coral install --app \(Self.shellWord(own))")
    }

    private var link: URL { home.appending(path: ".local/bin/coral") }

    /// Installing from the installed app copies the version that is already there. With a
    /// Homebrew copy on this Mac that is refused and points there; without one it is said.
    public static func checkSource(
        layout: InstallLayout, running: InstalledApp?, homebrew: HomebrewCopy?, moving: URL? = nil
    ) throws -> String? {
        guard let running,
            [layout.app, moving].compactMap({ $0 }).contains(where: {
                InstalledApp.sameFile(running.app, $0)
            })
        else { return nil }
        let version = running.version ?? "unknown"
        guard let homebrew else {
            return "note: this is the installed app, so version \(version) is installed again; "
                + "to update, run install from the new coral"
        }
        throw InstallError(
            "this coral is the installed app (\(version)), which cannot update itself; Homebrew has "
                + "\(homebrew.version): run \(shellWord(homebrew.executable)) install")
    }

    /// Installs or updates this layout. Returns one line per fact, for the
    /// command to print, and then the next steps.
    public func install() throws -> [String] {
        try checkDestination()
        var lines = try finishInterruptedSwap()
        let moving = appToMove
        let existed = FileManager.default.fileExists(atPath: layout.app.path(percentEncoded: false))
        // From a Homebrew keg, `coral` on PATH is Homebrew's, so no link is made.
        let fromHomebrew = HomebrewCopy(executable: sourceExecutable) != nil
        let linking = layout.makeLink && !fromHomebrew
        // Refused before anything else changes.
        if linking { try checkLinkPlace() }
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
        let removals = OSAllocatedUnfairLock<[ListenerService.Removal]>(initialState: [])
        let updating = existed || moving != nil
        do {
            try AppBundleInstaller(layout: layout, signer: signer, previous: moving).install(
                sourceExecutable: sourceExecutable,
                beforeSwap: {
                    if moving != nil {
                        let removed = try formerService.unregister()
                        removals.withLock { $0.append(removed) }
                    }
                    if existed || moving == nil {
                        let removed = try service.unregister()
                        removals.withLock { $0.append(removed) }
                    }
                },
                onStep: onStep)
        } catch {
            // The old app is still or again there, so its job comes back too.
            if updating, removals.withLock({ $0.contains(.unregistered) }) {
                do {
                    _ = try (existed ? service : formerService).register()
                } catch let second {
                    throw failure(
                        ["\(error)", "the old job could not be registered again: \(second)"],
                        after: lines, switchLine)
                }
            }
            throw error
        }

        var stale = false
        if updating {
            for case .stopped(let reason) in removals.withLock({ $0 }) {
                stale = true
                lines.append(
                    "note: the old program could not unregister its job (\(reason)), so the job was stopped"
                )
            }
        }
        do {
            let status = try service.register(replacingStale: stale)
            if moving != nil, status != .enabled, status != .requiresApproval {
                throw ListenerServiceError("macOS does not list the job after registering it")
            }
            lines.append(registrationLine(status))
        } catch {
            guard let moving, !existed else {
                throw failure(["the new app is in place, but: \(error)"], after: lines, switchLine)
            }
            throw failure(backOut(to: moving, because: error), after: lines, switchLine)
        }
        if let moving { lines += remove(former: moving) }

        do {
            if linking {
                lines += try makeLink()
            } else if layout.makeLink && fromHomebrew {
                lines += try removeOwnLink()
            } else if moving != nil, linkPoints(to: Self.binary(in: former.app)) {
                try remove(link, "link")
                lines.append("removed link at \(link.path(percentEncoded: false)): its app has moved")
            }
        } catch {
            throw failure(["the new app is in place, but: \(error)"], after: lines, switchLine)
        }

        lines.append(switchLine)
        if moving != nil {
            lines.append(
                "macOS holds the access to LuLu to the app's signature, which is unchanged; "
                    + "`coral doctor` says whether it came along")
        }
        // A bare `coral` reaches this installation only from Homebrew or through the link.
        let command = layout.isFinal && (fromHomebrew || linking) ? "coral" : Self.shellWord(binary)
        return lines + Self.nextSteps(command: command, isOn: wasOn)
    }

    /// The moved app could not take over: it goes again, and the old one gets its job back.
    private func backOut(to old: URL, because error: any Error) -> [String] {
        var problems = [
            "\(old.path(percentEncoded: false)) stays in use: the app could not be moved: \(error)"
        ]
        _ = try? service.unregister()
        forget(layout.app)
        do {
            try remove(layout.app, "new app")
        } catch let second {
            problems.append("\(second)")
        }
        do {
            _ = try formerService.register(replacingStale: true)
        } catch let second {
            problems.append("the old job could not be registered again: \(second)")
        }
        return problems
    }

    /// Removes the app that has moved, once the new one is in place.
    private func remove(former old: URL) -> [String] {
        let from = old.path(percentEncoded: false)
        forget(old)
        do {
            try remove(old, "old app")
        } catch {
            return ["note: \(error); delete \(from) yourself, the app in use is the new one"]
        }
        return [
            "moved Coral from \(from) to \(layout.app.path(percentEncoded: false)); "
                + "the policy and records are where they were"
        ]
    }

    static func nextSteps(command: String, isOn: Bool) -> [String] {
        if isOn { return ["next: \(command) status"] }
        return [
            "next:",
            "  \(command) permission    # give Coral access to LuLu",
            "  \(command) notify on     # allow its notifications",
            "  \(command) listen on     # start answering alerts",
        ]
    }

    private static func shellWord(_ file: URL) -> String {
        shellWord(file.path(percentEncoded: false))
    }

    private static func shellWord(_ path: String) -> String {
        guard path.contains(where: { !($0.isLetter || $0.isNumber || "/._-".contains($0)) }) else {
            return path
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Removes the link only if it is Coral's own, into this app or the one in `~/Applications`;
    /// anything else there stays.
    private func removeOwnLink() throws -> [String] {
        let path = link.path(percentEncoded: false)
        if isOwnLink() {
            try remove(link, "link")
            return ["removed link at \(path): coral is now Homebrew's (a shell may need `hash -r`)"]
        }
        guard (try? FileManager.default.attributesOfItem(atPath: path)) != nil else { return [] }
        return ["note: \(path) stays; where it comes first on PATH, coral runs it"]
    }

    /// Recovers a swap an earlier run broke off and registers the job of the app that is there
    /// again, so that a later refusal does not leave it without its listener.
    public func finishInterruptedSwap() throws -> [String] {
        var places = [(layout, service)]
        if replacesFormer { places.append((former, formerService)) }
        var interrupted = false
        for (place, _) in places {
            let bundles = AppBundleInstaller(layout: place, signer: signer)
            guard bundles.isInterrupted else { continue }
            try bundles.recover()
            interrupted = true
        }
        guard interrupted,
            let (_, job) = places.first(where: { InstalledApp(bundle: $0.0.app) != nil })
        else { return [] }
        let recovered = "an earlier update had been interrupted; recovered the app"
        do {
            return [recovered, registrationLine(try job.register())]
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

        if isOwnLink() {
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
        guard FileManager.default.fileExists(atPath: path), !isOwnLink() else { return }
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
            if resolves(destination, to: binary) { return linked }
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

    /// Whether the link is Coral's own: into this app, or into the one it took over from.
    private func isOwnLink() -> Bool {
        linkPoints(to: binary) || (replacesFormer && linkPoints(to: Self.binary(in: former.app)))
    }

    private func linkPoints(to program: URL) -> Bool {
        guard
            let destination = try? FileManager.default.destinationOfSymbolicLink(
                atPath: link.path(percentEncoded: false))
        else { return false }
        return resolves(destination, to: program)
    }

    private func resolves(_ destination: String, to program: URL) -> Bool {
        let url: URL
        if destination.hasPrefix("/") {
            url = URL(filePath: destination)
        } else {
            url = link.deletingLastPathComponent().appending(path: destination)
        }
        return InstalledApp.sameFile(url, program)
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
