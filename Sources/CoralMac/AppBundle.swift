import CoralCore
import Foundation

/// Identifiers every Coral bundle carries.
public enum CoralBundle {
    public static let identifier = "com.shi-on.coral"
    public static let executableName = "coral"
    public static let finalServiceLabel = "com.shi-on.coral.listener"
}

/// Where one installation goes. The final layout is `~/Applications/Coral.app` with the default
/// data folder and the `coral` link. A test layout uses another app name, its own `--data-dir`
/// and no link, so its job and data never collide with the version in use.
public struct InstallLayout: Equatable, Sendable {
    public let app: URL
    public let dataDirectory: URL?
    public let makeLink: Bool

    public init(app: URL, dataDirectory: URL? = nil, makeLink: Bool = true) {
        self.app = app
        self.dataDirectory = dataDirectory
        self.makeLink = makeLink
    }

    public static func final(home: URL) -> InstallLayout {
        InstallLayout(app: home.appending(path: "Applications/Coral.app"))
    }

    public static func test(app: URL, dataDirectory: URL) -> InstallLayout {
        InstallLayout(app: app, dataDirectory: dataDirectory, makeLink: false)
    }

    public var isFinal: Bool {
        app.lastPathComponent == "Coral.app" && dataDirectory == nil
    }

    public var bundleStem: String { Self.stem(of: app.lastPathComponent) }

    public var serviceLabel: String {
        guard !isFinal else { return CoralBundle.finalServiceLabel }
        return CoralBundle.finalServiceLabel + "-" + Self.slug(bundleStem)
    }

    public var servicePlistName: String { serviceLabel + ".plist" }

    /// Arguments after the program name. `--data-dir` travels as an argument, never through the sealed plist.
    public var serviceArguments: [String] {
        var arguments = ["listen"]
        if let dataDirectory { arguments += ["--data-dir", dataDirectory.path(percentEncoded: false)] }
        return arguments
    }

    public var stagingApp: URL { sibling("\(bundleStem).coral-staging.app") }
    public var backupApp: URL { sibling("\(bundleStem).coral-backup.app") }

    private func sibling(_ name: String) -> URL {
        app.deletingLastPathComponent().appending(path: name)
    }

    static func stem(of fileName: String) -> String {
        fileName.hasSuffix(".app") ? String(fileName.dropLast(4)) : fileName
    }

    static func slug(_ stem: String) -> String {
        var slug = ""
        var dashed = false
        for character in stem.lowercased() {
            if character.isLetter || character.isNumber {
                slug.append(character)
                dashed = false
            } else if !dashed, !slug.isEmpty {
                slug.append("-")
                dashed = true
            }
        }
        if slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "app" : slug
    }
}

public struct AppBundleError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// How the bundle is signed. The team id and certificate name are read from the certificate at
/// install time and never stored. An ad hoc signature is for development only: any program that
/// claims the same identifier could imitate it, so acting is refused with it.
public enum SigningIdentity: Equatable, Sendable {
    case adHoc
    case developer(identity: String, teamID: String)

    public var isAdHoc: Bool {
        if case .adHoc = self { return true }
        return false
    }

    public var codesignIdentity: String {
        switch self {
        case .adHoc: "-"
        case .developer(let identity, _): identity
        }
    }

    /// The designated requirement signing writes and strict verification demands back.
    public var requirement: String? {
        switch self {
        case .adHoc: nil
        case .developer(_, let teamID):
            "designated => anchor apple generic and identifier \"\(CoralBundle.identifier)\" "
                + "and certificate leaf[subject.OU] = \"\(teamID)\""
        }
    }

    /// The first codesigning identity in `security find-identity` output, with its team id.
    public static func parseFindIdentityOutput(_ output: String) -> (identity: String, teamID: String)? {
        for line in output.split(separator: "\n") {
            guard let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close
            else { continue }
            let identity = String(line[line.index(after: open)..<close])
            guard identity.hasSuffix(")"), let paren = identity.lastIndex(of: "(") else { continue }
            let teamEnd = identity.index(before: identity.endIndex)
            let teamID = String(identity[identity.index(after: paren)..<teamEnd])
            if !teamID.isEmpty, teamID.allSatisfy({ $0.isLetter || $0.isNumber }) {
                return (identity, teamID)
            }
        }
        return nil
    }

    public static func discoverDeveloperIdentity() throws -> SigningIdentity {
        let output = try runCodeTool("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"])
        guard let parsed = parseFindIdentityOutput(output) else {
            throw AppBundleError("no codesigning identity found in the keychain")
        }
        return .developer(identity: parsed.identity, teamID: parsed.teamID)
    }
}

public protocol AppBundleSigning: Sendable {
    func sign(bundle: URL) throws
    func verifyStrict(bundle: URL) throws
}

public struct CodesignSigner: AppBundleSigning {
    public let identity: SigningIdentity

    public init(identity: SigningIdentity) { self.identity = identity }

    public func sign(bundle: URL) throws {
        var arguments = ["--force"]
        if !identity.isAdHoc { arguments += ["--options", "runtime"] }
        arguments += ["--sign", identity.codesignIdentity]
        if let requirement = identity.requirement { arguments += ["-r", requirement] }
        arguments.append(bundle.path(percentEncoded: false))
        do {
            _ = try runCodeTool("/usr/bin/codesign", arguments)
        } catch {
            throw AppBundleError("signing failed: \(errorMessage(error))")
        }
    }

    public func verifyStrict(bundle: URL) throws {
        var arguments = ["--verify", "--strict", "--deep"]
        if let requirement = identity.requirement { arguments += ["-R", requirement] }
        arguments.append(bundle.path(percentEncoded: false))
        do {
            _ = try runCodeTool("/usr/bin/codesign", arguments)
        } catch {
            throw AppBundleError("strict verification failed: \(errorMessage(error))")
        }
    }
}

private func errorMessage(_ error: any Error) -> String {
    if let bundleError = error as? AppBundleError { return bundleError.description }
    return error.localizedDescription
}

/// Runs a signing tool and returns its output. A nonzero exit throws with the tool's own text.
private func runCodeTool(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        throw AppBundleError("\(executable) could not be run: \(error.localizedDescription)")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output =
        String(data: data, encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard process.terminationStatus == 0 else {
        throw AppBundleError(output.isEmpty ? "\(executable) failed" : output)
    }
    return output
}

/// Points where a crash leaves the bundle swap half done. Tests throw at each one and then
/// recover; the code itself never catches these.
public enum SwapStep: String, Sendable, Equatable {
    case stagingReady, oldMovedAside, newMovedIn, installedVerified
}

/// Builds a signed bundle beside the app in use, checks it, then swaps by rename. A failure
/// before the swap leaves the old app and its job untouched; `beforeSwap` runs at that last
/// point, where the caller unregisters the job. An interrupted swap is recovered at the next run.
public struct AppBundleInstaller: Sendable {
    public let layout: InstallLayout
    public let signer: any AppBundleSigning

    public init(layout: InstallLayout, signer: any AppBundleSigning) {
        self.layout = layout
        self.signer = signer
    }

    public var app: URL { layout.app }
    public var stagingApp: URL { layout.stagingApp }
    public var backupApp: URL { layout.backupApp }

    public func install(
        sourceExecutable: URL,
        beforeSwap: @escaping @Sendable () throws -> Void = {},
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) throws {
        try recover()
        try buildStaging(sourceExecutable: sourceExecutable)
        try onStep(.stagingReady)
        do {
            try beforeSwap()
        } catch {
            try? FileManager.default.removeItem(at: stagingApp)
            throw error
        }

        let home = layout.app
        let backup = backupApp
        if fileExists(home) {
            try move(home, backup)
        }
        try onStep(.oldMovedAside)

        do {
            try move(stagingApp, home)
        } catch {
            if fileExists(backup) { try? FileManager.default.moveItem(at: backup, to: home) }
            throw error
        }
        try onStep(.newMovedIn)

        do {
            try signer.verifyStrict(bundle: home)
        } catch {
            try? FileManager.default.removeItem(at: home)
            if fileExists(backup) { try? FileManager.default.moveItem(at: backup, to: home) }
            throw error
        }
        try onStep(.installedVerified)

        if fileExists(backup) { try FileManager.default.removeItem(at: backup) }
    }

    /// Finishes an interrupted swap: the old app comes back when the new one never landed, the
    /// backup goes when it did, and a half-built staging bundle never survives.
    public func recover() throws {
        if fileExists(backupApp) {
            if fileExists(layout.app) {
                try FileManager.default.removeItem(at: backupApp)
            } else {
                try FileManager.default.moveItem(at: backupApp, to: layout.app)
            }
        }
        if fileExists(stagingApp) {
            try FileManager.default.removeItem(at: stagingApp)
        }
    }

    private func buildStaging(sourceExecutable: URL) throws {
        let manager = FileManager.default
        let sourcePath = sourceExecutable.path(percentEncoded: false)
        guard manager.fileExists(atPath: sourcePath) else {
            throw AppBundleError("source executable not found: \(sourcePath)")
        }
        let contents = stagingApp.appending(path: "Contents")
        let macOS = contents.appending(path: "MacOS")
        let agents = contents.appending(path: "Library/LaunchAgents")
        do {
            try manager.createDirectory(at: macOS, withIntermediateDirectories: true)
            try manager.createDirectory(at: agents, withIntermediateDirectories: true)
            let binary = macOS.appending(path: CoralBundle.executableName)
            try manager.copyItem(at: sourceExecutable, to: binary)
            let binaryPath = binary.path(percentEncoded: false)
            try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binaryPath)
            try writePlist(Self.infoPlist(layout: layout), to: contents.appending(path: "Info.plist"))
            try writePlist(
                ListenerServicePlist.dictionary(layout: layout),
                to: agents.appending(path: layout.servicePlistName))
        } catch let error as AppBundleError {
            try? manager.removeItem(at: stagingApp)
            throw error
        } catch {
            try? manager.removeItem(at: stagingApp)
            throw AppBundleError("assembling the bundle failed: \(error.localizedDescription)")
        }
        do {
            try signer.sign(bundle: stagingApp)
            try signer.verifyStrict(bundle: stagingApp)
        } catch {
            try? manager.removeItem(at: stagingApp)
            throw error
        }
    }

    private func move(_ source: URL, _ destination: URL) throws {
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            let detail = error.localizedDescription
            throw AppBundleError(
                "could not move \(source.path(percentEncoded: false)) "
                    + "to \(destination.path(percentEncoded: false)): \(detail)")
        }
    }

    private func fileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    private func writePlist(_ plist: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: url)
    }

    static func infoPlist(layout: InstallLayout) -> [String: Any] {
        [
            "CFBundleIdentifier": CoralBundle.identifier,
            "CFBundleExecutable": CoralBundle.executableName,
            "CFBundleName": layout.bundleStem,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": CoralVersion.current,
            "CFBundleVersion": CoralVersion.current,
            "LSMinimumSystemVersion": "27.0",
            "LSUIElement": true,
        ]
    }
}
