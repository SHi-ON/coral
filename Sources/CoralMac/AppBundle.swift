import CoralCore
import CryptoKit
import Foundation
import Security

/// Identifiers every Coral bundle carries.
public enum CoralBundle {
    public static let identifier = "com.shi-on.coral"
    public static let executableName = "coral"
    public static let finalServiceLabel = "com.shi-on.coral.listener"
}

/// Where one installation goes. The final layout is `/Applications/Coral.app` with the default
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

    public static let applications = URL(filePath: "/Applications", directoryHint: .isDirectory)

    public static func final(in applications: URL = InstallLayout.applications) -> InstallLayout {
        InstallLayout(app: applications.appending(path: "Coral.app"))
    }

    /// Where Coral was installed before it went to `/Applications`; install moves it from there.
    public static func former(home: URL) -> InstallLayout {
        final(in: home.appending(path: "Applications"))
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

    /// What strict verification demands of a bundle signed for `teamID`.
    public static func requirementExpression(teamID: String) -> String {
        "anchor apple generic and identifier \"\(CoralBundle.identifier)\" "
            + "and certificate leaf[subject.OU] = \"\(teamID)\""
    }

    public var requirementExpression: String? {
        switch self {
        case .adHoc: nil
        case .developer(_, let teamID): Self.requirementExpression(teamID: teamID)
        }
    }

    /// The designated requirement signing writes into the signature.
    public var requirement: String? { requirementExpression.map { "designated => " + $0 } }

    /// Every identity in `security find-identity` output: the SHA-1 of its certificate and its name.
    public static func parseFindIdentityOutput(_ output: String) -> [(fingerprint: String, name: String)] {
        output.split(separator: "\n").compactMap { line in
            guard let open = line.firstIndex(of: "\""), let close = line.lastIndex(of: "\""), open < close,
                let fingerprint = line[..<open].split(separator: " ").last,
                fingerprint.count == 40, fingerprint.allSatisfy(\.isHexDigit)
            else { return nil }
            return (String(fingerprint), String(line[line.index(after: open)..<close]))
        }
    }

    /// The identity to sign with. A signed installation keeps its team, because macOS holds the
    /// permission to it; a first installation with several teams needs `requested`. Ad hoc only
    /// when nothing signed is installed and there is no candidate.
    public static func choose(
        among candidates: [SigningCandidate], requested: String?, installedTeam: String?
    ) throws -> SigningIdentity {
        let listHint = "`security find-identity -v -p codesigning` lists them"
        if let requested {
            guard
                let chosen = candidates.first(where: {
                    $0.fingerprint.caseInsensitiveCompare(requested) == .orderedSame
                })
            else {
                throw AppBundleError(
                    "--signing-identity names no valid Apple Development identity; \(listHint)")
            }
            if let installedTeam, chosen.teamID != installedTeam {
                throw AppBundleError(
                    "--signing-identity is of team \(chosen.teamID), but the installed app is signed by "
                        + "team \(installedTeam); macOS would no longer grant it access")
            }
            return .developer(identity: chosen.fingerprint, teamID: chosen.teamID)
        }
        let eligible = candidates.filter { installedTeam == nil || $0.teamID == installedTeam }
        let best = eligible.min {
            ($1.expires, $0.fingerprint) < ($0.expires, $1.fingerprint)
        }
        guard let best else {
            guard let installedTeam else { return .adHoc }
            throw AppBundleError(
                "the installed app is signed by team \(installedTeam), and there is no valid Apple "
                    + "Development identity of that team; renew or create the certificate and install again")
        }
        guard eligible.allSatisfy({ $0.teamID == best.teamID }) else {
            let listed = eligible.map { "\($0.fingerprint) team \($0.teamID)" }
            throw AppBundleError(
                ([
                    "there are Apple Development identities of several teams; "
                        + "choose one with --signing-identity <fingerprint>"
                ] + listed)
                .joined(separator: "\n"))
        }
        return .developer(identity: best.fingerprint, teamID: best.teamID)
    }

    /// The team of a signing certificate: its organizational unit, which is what
    /// `certificate leaf[subject.OU]` compares. The text in parentheses of an Apple Development
    /// certificate's name is a different id.
    public static func teamID(of certificate: SecCertificate) -> String? {
        let subject = kSecOIDX509V1SubjectName as String
        let unit = kSecOIDOrganizationalUnitName as String
        guard
            let values = SecCertificateCopyValues(certificate, [subject] as CFArray, nil)
                as? [String: [String: Any]],
            let fields = values[subject]?[kSecPropertyKeyValue as String] as? [[String: Any]],
            let team = fields.first(where: { $0[kSecPropertyKeyLabel as String] as? String == unit })?[
                kSecPropertyKeyValue as String] as? String,
            !team.isEmpty, team.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return nil }
        return team
    }

    /// The certificates of the keychains. Certificates are public, so reading them asks nothing.
    private static func keychainCertificates() throws -> [SecCertificate] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassCertificate, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        guard status == errSecSuccess, let certificates = found as? [SecCertificate] else {
            throw AppBundleError("reading the keychain's certificates failed (\(status))")
        }
        return certificates
    }

    /// The valid Apple Development identities, each with the team its certificate names. One that
    /// cannot be read is an error: leaving it out could silently choose another team.
    public static func developmentCandidates() throws -> [SigningCandidate] {
        let output = try runCodeTool("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"])
        let listed = parseFindIdentityOutput(output).filter { $0.name.hasPrefix("Apple Development:") }
        guard !listed.isEmpty else { return [] }
        var certificates: [String: SecCertificate] = [:]
        for certificate in try keychainCertificates() {
            let digest = Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data)
            certificates[digest.map { String(format: "%02X", $0) }.joined()] = certificate
        }
        return try listed.map { identity in
            let fingerprint = identity.fingerprint.uppercased()
            guard let certificate = certificates[fingerprint], let teamID = teamID(of: certificate),
                let expires = SecCertificateCopyNotValidAfterDate(certificate) as Date?
            else {
                throw AppBundleError("the certificate of \(identity.name) cannot be read or names no team")
            }
            return SigningCandidate(fingerprint: fingerprint, teamID: teamID, expires: expires)
        }
    }
}

/// One valid Apple Development identity of the keychain.
public struct SigningCandidate: Equatable, Sendable {
    public let fingerprint: String
    public let teamID: String
    public let expires: Date

    public init(fingerprint: String, teamID: String, expires: Date) {
        self.fingerprint = fingerprint
        self.teamID = teamID
        self.expires = expires
    }
}

/// What a verified Coral bundle's signature says.
public struct BundleSignature: Equatable, Sendable {
    public let isAdHoc: Bool
    public let teamID: String?
    /// The designated requirement: what macOS holds a permission to.
    public let requirement: String

    public init(isAdHoc: Bool, teamID: String?, requirement: String) {
        self.isAdHoc = isAdHoc
        self.teamID = teamID
        self.requirement = requirement
    }
}

public protocol AppBundleSigning: Sendable {
    func sign(bundle: URL) throws
    func verifyStrict(bundle: URL) throws
    /// The signature of an installed bundle. Throws unless it passes the strict check and is Coral's.
    func signature(of bundle: URL) throws -> BundleSignature
    /// Whether the bundle passes the strict check and meets `requirement`.
    func bundle(_ bundle: URL, satisfies requirement: String) throws -> Bool
}

public struct CodesignSigner: AppBundleSigning {
    public let identity: SigningIdentity

    public init(identity: SigningIdentity) { self.identity = identity }

    public func sign(bundle: URL) throws {
        var arguments = ["--force"]
        if !identity.isAdHoc { arguments += ["--options", "runtime"] }
        arguments += ["--sign", identity.codesignIdentity]
        // A leading "=" makes codesign read the text itself; without it, it is a file name.
        if let requirement = identity.requirement { arguments += ["-r", "=" + requirement] }
        arguments.append(bundle.path(percentEncoded: false))
        do {
            _ = try runCodeTool("/usr/bin/codesign", arguments)
        } catch {
            throw AppBundleError("signing failed: \(errorMessage(error))")
        }
    }

    public func verifyStrict(bundle: URL) throws {
        var arguments = ["--verify", "--strict", "--deep"]
        if let expression = identity.requirementExpression { arguments += ["-R", "=" + expression] }
        arguments.append(bundle.path(percentEncoded: false))
        do {
            _ = try runCodeTool("/usr/bin/codesign", arguments)
        } catch {
            throw AppBundleError("strict verification failed: \(errorMessage(error))")
        }
    }

    public func signature(of bundle: URL) throws -> BundleSignature {
        let path = bundle.path(percentEncoded: false)
        switch SecuritySigningChecker().staticInfo(
            at: bundle, strict: true, requirement: nil, enumerateSlices: false)
        {
        case .signed(let info):
            guard info.identifier == CoralBundle.identifier else {
                throw AppBundleError("\(path) is not Coral: it is signed as \(info.identifier ?? "nothing")")
            }
            return BundleSignature(
                isAdHoc: info.isAdHoc, teamID: info.teamIdentifier,
                requirement: try designatedRequirement(of: bundle))
        case .unsigned:
            throw AppBundleError("\(path) is not signed")
        case .incomplete:
            throw AppBundleError("the signature of \(path) cannot be read")
        case .failed(let status):
            throw AppBundleError("the signature of \(path) does not verify (\(status))")
        }
    }

    public func bundle(_ bundle: URL, satisfies requirement: String) throws -> Bool {
        let result = SecuritySigningChecker().staticInfo(
            at: bundle, strict: true, requirement: requirement, enumerateSlices: false)
        switch result {
        case .signed: return true
        case .failed(errSecCSReqFailed), .unsigned: return false
        case .failed(let status):
            throw AppBundleError(
                "checking \(bundle.path(percentEncoded: false)) against a requirement failed (\(status))")
        case .incomplete:
            throw AppBundleError("the signature of \(bundle.path(percentEncoded: false)) cannot be read")
        }
    }

    private func designatedRequirement(of bundle: URL) throws -> String {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
            SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
            SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text
        else {
            throw AppBundleError(
                "the designated requirement of \(bundle.path(percentEncoded: false)) cannot be read")
        }
        return text as String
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

/// Builds a signed bundle beside the app in use, checks it and that it may replace that app,
/// then swaps by rename. A failure or refusal before the swap leaves the old app and its job
/// untouched; `beforeSwap` runs at that last point, where the caller unregisters the job. An
/// interrupted swap is recovered at the next run.
public struct AppBundleInstaller: Sendable {
    public let layout: InstallLayout
    public let signer: any AppBundleSigning
    /// An app elsewhere that this installation takes over from, and whose access it must keep.
    public let previous: URL?

    public init(layout: InstallLayout, signer: any AppBundleSigning, previous: URL? = nil) {
        self.layout = layout
        self.signer = signer
        self.previous = previous
    }

    public var app: URL { layout.app }
    public var stagingApp: URL { layout.stagingApp }
    public var backupApp: URL { layout.backupApp }

    /// The team of the signed app in use, of the one an interrupted swap set aside, or of the one
    /// that is moving here. Nil when nothing is installed or it is an ad hoc development copy.
    public func installedTeam() throws -> String? {
        let known = [layout.app, backupApp] + [previous].compactMap { $0 }
        guard let installed = known.first(where: fileExists) else { return nil }
        let signature = try signer.signature(of: installed)
        guard !signature.isAdHoc else { return nil }
        guard let team = signature.teamID else {
            throw AppBundleError("\(installed.path(percentEncoded: false)) is signed but names no team")
        }
        return team
    }

    public func install(
        sourceExecutable: URL,
        beforeSwap: @escaping @Sendable () throws -> Void = {},
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) throws {
        try recover()
        try buildStaging(sourceExecutable: sourceExecutable)
        do {
            for old in [layout.app, previous].compactMap({ $0 }) where fileExists(old) {
                try checkReplacement(of: old)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagingApp)
            throw error
        }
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

    /// Throws unless the staged bundle keeps what the installed app was granted: the same team,
    /// and each meeting the other's designated requirement, so the old one can also come back.
    /// An ad hoc development copy has nothing to keep.
    private func checkReplacement(of installed: URL) throws {
        do {
            let old = try signer.signature(of: installed)
            let new = try signer.signature(of: stagingApp)
            if old.isAdHoc { return }
            if new.isAdHoc { throw AppBundleError("the new build would be signed ad hoc") }
            guard new.teamID == old.teamID else {
                throw AppBundleError("the new build is signed by another team")
            }
            guard try signer.bundle(stagingApp, satisfies: old.requirement),
                try signer.bundle(installed, satisfies: new.requirement)
            else {
                throw AppBundleError("the old and the new app do not meet each other's signing requirement")
            }
        } catch let error as AppBundleError {
            throw AppBundleError(
                "\(installed.path(percentEncoded: false)) was not replaced: \(error). To replace it anyway, "
                    + "back it up, run `coral uninstall`, move it away and install again")
        }
    }

    /// Whether a swap was broken off and left a bundle beside the app.
    public var isInterrupted: Bool { fileExists(backupApp) || fileExists(stagingApp) }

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
        let resources = contents.appending(path: "Resources")
        do {
            try manager.createDirectory(at: macOS, withIntermediateDirectories: true)
            try manager.createDirectory(at: agents, withIntermediateDirectories: true)
            try manager.createDirectory(at: resources, withIntermediateDirectories: true)
            try Data(PackageResources.Licenses_txt).write(to: resources.appending(path: "Licenses.txt"))
            try AppIcon.write(to: resources.appending(path: AppIcon.fileName))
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
            "CFBundleIconFile": AppIcon.fileName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": CoralVersion.current,
            "CFBundleVersion": CoralVersion.current,
            "LSMinimumSystemVersion": "27.0",
            "LSUIElement": true,
        ]
    }
}
