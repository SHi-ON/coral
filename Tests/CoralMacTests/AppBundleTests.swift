import CoralCore
import CoralTestSupport
import Foundation
import ImageIO
import Security
import Testing

@testable import CoralMac

private final class FakeSigner: AppBundleSigning, Sendable {
    struct State: Sendable {
        var signed: [String] = []
        var verified: [String] = []
        var requirements: [String?] = []
        var failSign = false
        var failVerifyAtPaths: Set<String> = []
        /// What is read from a bundle, by path; a path that is not listed cannot be read.
        var signatures: [String: BundleSignature] = [:]
        var unreadable = false
    }

    let state = Locked(State())
    let identity: SigningIdentity

    init(identity: SigningIdentity = .adHoc) { self.identity = identity }

    func sign(bundle: URL) throws {
        if state.value.failSign { throw AppBundleError("fake signing failed") }
        state.update {
            $0.signed.append(bundle.path())
            $0.requirements.append(identity.requirement)
        }
    }

    func verifyStrict(bundle: URL) throws {
        if state.value.failVerifyAtPaths.contains(bundle.path()) {
            throw AppBundleError("fake verification failed")
        }
        state.update { $0.verified.append(bundle.path()) }
    }

    func signature(of bundle: URL) throws -> BundleSignature {
        if let signature = state.value.signatures[bundle.path()] { return signature }
        if state.value.unreadable { throw AppBundleError("fake unreadable signature") }
        return BundleSignature(isAdHoc: identity.isAdHoc, teamID: nil, requirement: "r")
    }

    func bundle(_ bundle: URL, satisfies requirement: String) throws -> Bool { true }
}

private struct Crash: Error {}

@Suite struct AppBundleTests {
    private func source(in folder: TemporaryFolder, content: String) throws -> URL {
        let url = folder.url.appending(path: "source-\(UUID().uuidString)")
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path())
        return url
    }

    private func binary(at layout: InstallLayout) -> URL {
        layout.app.appending(path: "Contents/MacOS/coral")
    }

    private func binaryText(at layout: InstallLayout) throws -> String {
        try String(contentsOf: binary(at: layout), encoding: .utf8)
    }

    private func plist(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
    }

    private func install(
        _ layout: InstallLayout, signer: FakeSigner, content: String, in folder: TemporaryFolder
    ) throws {
        try AppBundleInstaller(layout: layout, signer: signer)
            .install(sourceExecutable: try source(in: folder, content: content))
    }

    @Test("A temporary build has the bundle structure, versions and the sealed service plist")
    func structure() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        let signer = FakeSigner()
        try install(layout, signer: signer, content: "the binary", in: folder)

        #expect(try binaryText(at: layout) == "the binary")
        let permissions = try FileManager.default.attributesOfItem(atPath: binary(at: layout).path())
        #expect((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o755)

        let info = try plist(at: layout.app.appending(path: "Contents/Info.plist"))
        #expect(info["CFBundleIdentifier"] as? String == "com.shi-on.coral")
        #expect(info["CFBundleExecutable"] as? String == "coral")
        #expect(info["CFBundlePackageType"] as? String == "APPL")
        #expect(info["CFBundleShortVersionString"] as? String == CoralVersion.current)
        #expect(info["CFBundleVersion"] as? String == CoralVersion.current)
        #expect(info["LSMinimumSystemVersion"] as? String == "27.0")
        #expect(info["LSUIElement"] as? Bool == true)

        let service = try plist(
            at: layout.app.appending(
                path: "Contents/Library/LaunchAgents/com.shi-on.coral.listener.plist"))
        #expect(service["Label"] as? String == "com.shi-on.coral.listener")
        #expect(service["BundleProgram"] as? String == "Contents/MacOS/coral")
        #expect(service["ProgramArguments"] as? [String] == ["coral", "listen"])
        #expect(service["RunAtLoad"] as? Bool == true)
        #expect(service["KeepAlive"] as? Bool == true)
        #expect(service["ThrottleInterval"] as? Int == 30)
        #expect(service["LimitLoadToSessionType"] as? String == "Aqua")
        #expect(service["StandardOutPath"] == nil)
        #expect(service["StandardErrorPath"] == nil)

        #expect(signer.state.value.signed == [layout.stagingApp.path()])
        #expect(signer.state.value.verified == [layout.stagingApp.path(), layout.app.path()])
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("The app has its icon at every size, and Info.plist names it")
    func icon() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "the binary", in: folder)
        let info = try plist(at: layout.app.appending(path: "Contents/Info.plist"))
        let name = try #require(info["CFBundleIconFile"] as? String)
        let file = layout.app.appending(path: "Contents/Resources/\(name)")
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))

        var widths: Set<Int> = []
        for index in 0..<CGImageSourceGetCount(source) {
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            widths.insert(image.width)
        }
        #expect(widths == [16, 32, 64, 128, 256, 512, 1024])
    }

    @Test("The app carries a license notice for every pinned package")
    func licenses() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "the binary", in: folder)
        let notices = try String(
            contentsOf: layout.app.appending(path: "Contents/Resources/Licenses.txt"), encoding: .utf8)

        let resolved = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Package.resolved").standardized
        let pins = try JSONSerialization.jsonObject(with: Data(contentsOf: resolved)) as? [String: Any]
        let names = (pins?["pins"] as? [[String: Any]] ?? []).compactMap { $0["identity"] as? String }
        #expect(!names.isEmpty)
        for name in names { #expect(notices.lowercased().contains(name), "no notice for \(name)") }
    }

    @Test("A test layout carries --data-dir as a service argument and its own label")
    func testLayoutArguments() throws {
        let folder = try TemporaryFolder()
        let data = folder.url.appending(path: "data")
        let layout = InstallLayout(
            app: folder.url.appending(path: "Pebble Cove.app"), dataDirectory: data, makeLink: false)
        try install(layout, signer: FakeSigner(), content: "next", in: folder)

        let service = try plist(
            at: layout.app.appending(path: "Contents/Library/LaunchAgents/\(layout.servicePlistName)"))
        #expect(service["Label"] as? String == "com.shi-on.coral.listener-pebble-cove")
        #expect(
            service["ProgramArguments"] as? [String]
                == ["coral", "listen", "--data-dir", data.path()])
    }

    @Test("Signing and verifying demand the team and identifier requirement, twice alike")
    func requirement() throws {
        let identity = SigningIdentity.developer(
            identity: "Apple Development: Example Person", teamID: "TESTTEAM001")
        let expected =
            "designated => anchor apple generic and identifier \"com.shi-on.coral\" "
            + "and certificate leaf[subject.OU] = \"TESTTEAM001\""
        #expect(identity.requirement == expected)
        #expect(SigningIdentity.adHoc.requirement == nil)

        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        let signer = FakeSigner(identity: identity)
        try install(layout, signer: signer, content: "one", in: folder)
        try install(layout, signer: signer, content: "two", in: folder)
        #expect(signer.state.value.requirements == [expected, expected])
    }

    @Test("codesign takes the team requirement as source text, not as a file name")
    func requirementReachesCodesign() throws {
        let folder = try TemporaryFolder()
        let bundle = folder.url.appending(path: "tool")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: bundle)
        // Ad hoc ("-") needs no keychain; only the requirement is the developer's.
        let signer = CodesignSigner(identity: .developer(identity: "-", teamID: "TESTTEAM001"))

        try signer.sign(bundle: bundle)

        // An ad hoc signature cannot satisfy it: a refusal of the requirement, not of its syntax.
        let error = #expect(throws: AppBundleError.self) { try signer.verifyStrict(bundle: bundle) }
        #expect(error?.description.contains("failed to satisfy") == true, "\(error?.description ?? "")")
    }

    @Test("The signing identity is read out of find-identity output with its certificate's fingerprint")
    func findIdentity() throws {
        let output = """
              1) 0123456789ABCDEF0123456789ABCDEF01234567 "Apple Development: Example Person (PERSON0001)"
                 1 valid identities found
            """
        let parsed = SigningIdentity.parseFindIdentityOutput(output)
        #expect(parsed.map(\.fingerprint) == ["0123456789ABCDEF0123456789ABCDEF01234567"])
        #expect(parsed.map(\.name) == ["Apple Development: Example Person (PERSON0001)"])
        #expect(SigningIdentity.parseFindIdentityOutput("     0 valid identities found").isEmpty)
    }

    private func candidate(_ digit: String, _ team: String, expires: TimeInterval) -> SigningCandidate {
        SigningCandidate(
            fingerprint: String(repeating: digit, count: 40), teamID: team,
            expires: Date(timeIntervalSince1970: expires))
    }

    private func chosen(_ digit: String, _ team: String) -> SigningIdentity {
        .developer(identity: String(repeating: digit, count: 40), teamID: team)
    }

    @Test("C14.26: the installed team is kept, its newest certificate first, whatever the order")
    func installedTeamKept() throws {
        let candidates = [
            candidate("A", "TESTTEAM002", expires: 900), candidate("B", "TESTTEAM001", expires: 100),
            candidate("D", "TESTTEAM001", expires: 200), candidate("C", "TESTTEAM001", expires: 200),
        ]
        for order in [candidates, candidates.reversed()] {
            let identity = try SigningIdentity.choose(
                among: order, requested: nil, installedTeam: "TESTTEAM001")
            #expect(identity == chosen("C", "TESTTEAM001"))
        }
        let named = try SigningIdentity.choose(
            among: candidates, requested: String(repeating: "b", count: 40), installedTeam: "TESTTEAM001")
        #expect(named == chosen("B", "TESTTEAM001"))
    }

    @Test("C14.26: a first install takes the only team, and asks when there are several")
    func firstInstall() throws {
        let one = [candidate("A", "TESTTEAM001", expires: 100), candidate("B", "TESTTEAM001", expires: 200)]
        #expect(
            try SigningIdentity.choose(among: one, requested: nil, installedTeam: nil)
                == chosen("B", "TESTTEAM001"))
        #expect(try SigningIdentity.choose(among: [], requested: nil, installedTeam: nil) == .adHoc)

        let two = one + [candidate("C", "TESTTEAM002", expires: 300)]
        let error = #expect(throws: AppBundleError.self) {
            try SigningIdentity.choose(among: two, requested: nil, installedTeam: nil)
        }
        #expect(error?.description.contains("--signing-identity") == true)
        #expect(
            try SigningIdentity.choose(
                among: two, requested: String(repeating: "C", count: 40), installedTeam: nil)
                == chosen("C", "TESTTEAM002"))
    }

    @Test(
        "C14.26: an unknown fingerprint, another team and no certificate of the installed team are refused",
        arguments: [
            (String(repeating: "F", count: 40), "TESTTEAM001"),
            (String(repeating: "B", count: 40), "TESTTEAM001"),
            (nil, "TESTTEAM003"),
        ] as [(String?, String)])
    func selectionRefused(requested: String?, installedTeam: String) {
        let candidates = [
            candidate("A", "TESTTEAM001", expires: 100), candidate("B", "TESTTEAM002", expires: 200),
        ]
        #expect(throws: AppBundleError.self) {
            try SigningIdentity.choose(
                among: candidates, requested: requested, installedTeam: installedTeam)
        }
    }

    @Test("The installed team is read from the app, else from the backup of an interrupted swap")
    func installedTeam() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        let signer = FakeSigner()
        let installer = AppBundleInstaller(layout: layout, signer: signer)
        #expect(try installer.installedTeam() == nil)

        try FileManager.default.createDirectory(at: layout.backupApp, withIntermediateDirectories: true)
        signer.state.update {
            $0.signatures[layout.backupApp.path()] = BundleSignature(
                isAdHoc: false, teamID: "TESTTEAM001", requirement: "r")
        }
        #expect(try installer.installedTeam() == "TESTTEAM001")

        try FileManager.default.createDirectory(at: layout.app, withIntermediateDirectories: true)
        signer.state.update { $0.unreadable = true }
        #expect(throws: AppBundleError.self) { try installer.installedTeam() }
        signer.state.update {
            $0.signatures[layout.app.path()] = BundleSignature(isAdHoc: true, teamID: nil, requirement: "r")
        }
        #expect(try installer.installedTeam() == nil)
    }

    @Test("The team is the certificate's organizational unit, not the id in its name")
    func teamFromCertificate() throws {
        let folder = try TemporaryFolder()
        let file = folder.url.appending(path: "certificate.der")
        let openssl = Process()
        openssl.executableURL = URL(filePath: "/usr/bin/openssl")
        openssl.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-outform", "DER",
            "-keyout", folder.url.appending(path: "key.pem").path(), "-out", file.path(),
            "-subj", "/CN=Apple Development: Example Person (PERSON0001)/OU=TESTTEAM001/O=Example",
        ]
        openssl.standardError = FileHandle.nullDevice
        try openssl.run()
        openssl.waitUntilExit()
        let certificate = try #require(
            SecCertificateCreateWithData(nil, try Data(contentsOf: file) as CFData))

        #expect(SigningIdentity.teamID(of: certificate) == "TESTTEAM001")
    }

    @Test("A signing failure leaves the old app untouched and no staging behind")
    func signingFailure() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let failing = FakeSigner()
        failing.state.update { $0.failSign = true }
        #expect(throws: AppBundleError.self) {
            try install(layout, signer: failing, content: "new", in: folder)
        }
        #expect(try binaryText(at: layout) == "old")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("A verification failure of the staging bundle leaves the old app untouched")
    func stagingVerificationFailure() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let failing = FakeSigner()
        failing.state.update { $0.failVerifyAtPaths = [layout.stagingApp.path()] }
        #expect(throws: AppBundleError.self) {
            try install(layout, signer: failing, content: "new", in: folder)
        }
        #expect(try binaryText(at: layout) == "old")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
    }

    @Test("A refusal at the last point before the swap leaves the old app untouched")
    func beforeSwapFailure() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let installer = AppBundleInstaller(layout: layout, signer: FakeSigner())
        #expect(throws: Crash.self) {
            try installer.install(sourceExecutable: try source(in: folder, content: "new")) {
                throw Crash()
            }
        }
        #expect(try binaryText(at: layout) == "old")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("A bundle that fails verification after the swap rolls back to the old app")
    func installedVerificationFailureRollsBack() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let failing = FakeSigner()
        failing.state.update { $0.failVerifyAtPaths = [layout.app.path()] }
        #expect(throws: AppBundleError.self) {
            try install(layout, signer: failing, content: "new", in: folder)
        }
        #expect(try binaryText(at: layout) == "old")
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test(arguments: [
        SwapStep.stagingReady, .oldMovedAside, .newMovedIn, .installedVerified,
    ])
    func breakAtEachStep(_ step: SwapStep) throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let installer = AppBundleInstaller(layout: layout, signer: FakeSigner())
        #expect(throws: Crash.self) {
            try installer.install(
                sourceExecutable: try source(in: folder, content: "new"),
                beforeSwap: {},
                onStep: { if $0 == step { throw Crash() } })
        }

        let newLanded = step == .newMovedIn || step == .installedVerified
        if step == .oldMovedAside {
            #expect(!FileManager.default.fileExists(atPath: layout.app.path()))
        }
        try installer.recover()
        #expect(try binaryText(at: layout) == (newLanded ? "new" : "old"))
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("The next install recovers an interrupted swap before building its own")
    func nextInstallRecovers() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        try install(layout, signer: FakeSigner(), content: "old", in: folder)

        let crashed = AppBundleInstaller(layout: layout, signer: FakeSigner())
        #expect(throws: Crash.self) {
            try crashed.install(
                sourceExecutable: try source(in: folder, content: "crashed"),
                beforeSwap: {},
                onStep: { if $0 == .oldMovedAside { throw Crash() } })
        }
        #expect(!FileManager.default.fileExists(atPath: layout.app.path()))

        try install(layout, signer: FakeSigner(), content: "next", in: folder)
        #expect(try binaryText(at: layout) == "next")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("The designated requirement read from a signed bundle is met by it and not by another build")
    func realRequirement() throws {
        let folder = try TemporaryFolder()
        let signer = CodesignSigner(identity: .adHoc)
        let first = InstallLayout.former(home: folder.url.appending(path: "first"))
        let second = InstallLayout.former(home: folder.url.appending(path: "second"))
        try AppBundleInstaller(layout: first, signer: signer)
            .install(sourceExecutable: URL(filePath: "/usr/bin/true"))
        try AppBundleInstaller(layout: second, signer: signer)
            .install(sourceExecutable: URL(filePath: "/usr/bin/false"))

        let signature = try signer.signature(of: first.app)
        #expect(signature.isAdHoc)
        #expect(try signer.bundle(first.app, satisfies: signature.requirement))
        #expect(try !signer.bundle(second.app, satisfies: signature.requirement))
        #expect(throws: AppBundleError.self) { try signer.signature(of: URL(filePath: "/usr/bin/true")) }
    }

    // Development only: an ad hoc signature. This bundle must never act; acting is refused with it.
    @Test("An ad hoc signed temporary bundle passes strict verification")
    func adHocBundleVerifies() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        let signer = CodesignSigner(identity: .adHoc)
        try AppBundleInstaller(layout: layout, signer: signer)
            .install(sourceExecutable: URL(filePath: "/usr/bin/true"))
        try signer.verifyStrict(bundle: layout.app)
        #expect(FileManager.default.fileExists(atPath: binary(at: layout).path()))
    }
}
