import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

private final class FakeSigner: AppBundleSigning, Sendable {
    struct State: Sendable {
        var signed: [String] = []
        var verified: [String] = []
        /// The installed app and the staged one, as read; nil cannot be read.
        var old: BundleSignature? = FakeSigner.team("TESTTEAM001")
        var new: BundleSignature? = FakeSigner.team("TESTTEAM001")
        var unmet: Set<String> = []
    }

    let state = Locked(State())

    static let adHoc = BundleSignature(isAdHoc: true, teamID: nil, requirement: "cdhash")

    static func team(_ id: String) -> BundleSignature {
        BundleSignature(isAdHoc: false, teamID: id, requirement: "team \(id)")
    }

    private static func isStaged(_ bundle: URL) -> Bool {
        bundle.lastPathComponent.contains("coral-staging")
    }

    func sign(bundle: URL) throws {
        state.update { $0.signed.append(bundle.path()) }
    }

    func verifyStrict(bundle: URL) throws {
        state.update { $0.verified.append(bundle.path()) }
    }

    func signature(of bundle: URL) throws -> BundleSignature {
        let value = state.value
        guard let signature = Self.isStaged(bundle) ? value.new : value.old else {
            throw AppBundleError("fake unreadable signature")
        }
        return signature
    }

    func bundle(_ bundle: URL, satisfies requirement: String) throws -> Bool {
        !state.value.unmet.contains(Self.isStaged(bundle) ? "new" : "old")
    }
}

// Real registration is not run here: every service below is this fake, and the
// permission outcome stays unproven until it is run on a signed installed app.
private final class FakeServiceDriver: ListenerServiceDriving, Sendable {
    struct State: Sendable {
        var status: ListenerServiceStatus = .notRegistered
        var statusAfterRegister: ListenerServiceStatus = .enabled
        var registerCalls = 0
        var unregisterCalls = 0
        var failUnregister = false
        /// The first question fails as a broken or missing program does.
        var unusable = false
        var failStop = false
        var failRegister = false
    }

    let state = Locked(State())
    let log: Locked<[String]>?

    init(log: Locked<[String]>? = nil) { self.log = log }

    func register() throws {
        log?.update { $0.append("register") }
        if state.value.failRegister {
            throw NSError(
                domain: "FakeService", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "fake register failed"])
        }
        state.update {
            $0.registerCalls += 1
            $0.status = $0.statusAfterRegister
        }
    }

    func unregister() throws {
        log?.update { $0.append("unregister") }
        if state.value.failUnregister {
            throw NSError(
                domain: "FakeService", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "fake unregister failed"])
        }
        state.update {
            $0.unregisterCalls += 1
            $0.status = .notRegistered
        }
    }

    func status() throws -> ListenerServiceStatus {
        let value = state.value
        if value.unusable {
            state.update { $0.unusable = false }
            throw ServiceBinaryUnusable("fake broken program")
        }
        return value.status
    }

    func stopJob() throws {
        log?.update { $0.append("stopJob") }
        if state.value.failStop { throw ListenerServiceError("fake job still loaded") }
    }

    func openSystemSettingsLoginItems() {}
}

private struct Crash: Error {}

@Suite struct InstallTests {
    private var developerIdentity: SigningIdentity {
        .developer(identity: "Apple Development: Example Person", teamID: "TESTTEAM001")
    }

    private func source(in folder: TemporaryFolder, content: String) throws -> URL {
        let url = folder.url.appending(path: "source-\(UUID().uuidString)")
        try Data(content.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path())
        return url
    }

    private func binaryText(at layout: InstallLayout) throws -> String {
        try String(
            contentsOf: layout.app.appending(path: "Contents/MacOS/coral"), encoding: .utf8)
    }

    private func makeInstaller(
        home: URL,
        layout: InstallLayout,
        driver: FakeServiceDriver,
        identity: SigningIdentity? = nil,
        signer: FakeSigner = FakeSigner(),
        source: URL,
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) -> CoralInstaller {
        CoralInstaller(
            layout: layout,
            home: home,
            sourceExecutable: source,
            identity: identity ?? developerIdentity,
            signer: signer,
            service: ListenerService(layout: layout, driver: driver),
            onStep: onStep)
    }

    private func paths(home: URL, layout: InstallLayout) -> CoralPaths {
        CoralPaths(home: home, dataDirectory: layout.dataDirectory)
    }

    private func switchIsOn(home: URL, layout: InstallLayout) throws -> Bool {
        try Ledger(paths(home: home, layout: layout).database).isOn()
    }

    private func setSwitch(_ on: Bool, home: URL, layout: InstallLayout) throws {
        try Ledger(paths(home: home, layout: layout).database).setOn(on)
    }

    private func modeBits(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path())
        return try #require(attributes[.posixPermissions] as? Int)
    }

    private func linkTarget(home: URL) throws -> String {
        try FileManager.default.destinationOfSymbolicLink(
            atPath: home.appending(path: ".local/bin/coral").path())
    }

    @Test("C14.28: a fresh install writes the default policy, is switched off and links the binary")
    func freshInstall() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let driver = FakeServiceDriver()
        let installer = makeInstaller(
            home: home, layout: layout, driver: driver,
            source: try source(in: folder, content: "v1"))

        let lines = try installer.install()

        let policy = paths(home: home, layout: layout).policy
        #expect(lines.contains("installed default policy at \(policy.path())"))
        let text = try String(contentsOf: policy, encoding: .utf8)
        #expect(text.contains("on_undecided = \"leave\""))
        var store = PolicyStore(home: home.path())
        store.load(Data(text.utf8))
        #expect(store.problem == nil)
        #expect(store.policy?.onUndecided == .leave)

        #expect(try switchIsOn(home: home, layout: layout) == false)
        #expect(lines.contains("new installation: switch is off"))
        #expect(try binaryText(at: layout) == "v1")
        #expect(try linkTarget(home: home) == layout.app.appending(path: "Contents/MacOS/coral").path())
        #expect(driver.state.value.registerCalls == 1)
        #expect(lines.contains("background job registered: com.shi-on.coral.listener"))
    }

    @Test("The default policy is 0600 and a pre-existing wide-open folder is only noted")
    func defaultPolicyModes() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let coralPaths = paths(home: home, layout: layout)
        let policyFolder = coralPaths.policy.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: policyFolder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: policyFolder.path())
        let installer = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1"))

        let lines = try installer.install()

        #expect(lines.contains { $0.contains("world-readable") && $0.contains(policyFolder.path()) })
        #expect(try modeBits(policyFolder) == 0o755)
        #expect(try modeBits(coralPaths.policy) == 0o600)
        #expect(
            try String(contentsOf: coralPaths.policy, encoding: .utf8).contains("on_undecided = \"leave\""))

        // A fresh install creates the policy folder at 0700.
        let freshFolder = try TemporaryFolder()
        let freshHome = freshFolder.url
        let freshLayout = InstallLayout.former(home: freshHome)
        let freshPaths = paths(home: freshHome, layout: freshLayout)
        let freshInstaller = makeInstaller(
            home: freshHome, layout: freshLayout, driver: FakeServiceDriver(),
            source: try source(in: freshFolder, content: "v1"))
        _ = try freshInstaller.install()
        #expect(try modeBits(freshPaths.policy.deletingLastPathComponent()) == 0o700)
        #expect(try modeBits(freshPaths.policy) == 0o600)
    }

    @Test("An existing policy is never overwritten, on this install or the next")
    func policyNeverOverwritten() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let coralPaths = paths(home: home, layout: layout)
        try FileManager.default.createDirectory(
            at: coralPaths.policy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sentinel = "sentinel policy: do not replace\n"
        try Data(sentinel.utf8).write(to: coralPaths.policy)

        for content in ["v1", "v2"] {
            let installer = makeInstaller(
                home: home, layout: layout, driver: FakeServiceDriver(),
                source: try source(in: folder, content: content))
            let lines = try installer.install()
            #expect(
                lines.contains(
                    "policy already exists at \(coralPaths.policy.path()); leaving it unchanged"))
            #expect(try String(contentsOf: coralPaths.policy, encoding: .utf8) == sentinel)
            #expect(try binaryText(at: layout) == content)
        }
    }

    @Test("C14.28: the switch survives a reinstall on and off, with the job swapped around it")
    func switchSurvivesReinstall() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let firstDriver = FakeServiceDriver()
        let first = makeInstaller(
            home: home, layout: layout, driver: firstDriver,
            source: try source(in: folder, content: "v1"))
        _ = try first.install()
        try setSwitch(true, home: home, layout: layout)

        let log = Locked<[String]>([])
        let driver = FakeServiceDriver(log: log)
        driver.state.update { $0.status = .enabled }
        let second = makeInstaller(
            home: home, layout: layout, driver: driver,
            source: try source(in: folder, content: "v2"),
            onStep: { step in log.update { $0.append(step.rawValue) } })
        let lines = try second.install()

        #expect(try switchIsOn(home: home, layout: layout))
        #expect(lines.contains("switch unchanged: on"))
        #expect(
            log.value == [
                "stagingReady", "unregister", "oldMovedAside", "newMovedIn", "installedVerified",
                "register",
            ])
        #expect(try binaryText(at: layout) == "v2")

        try setSwitch(false, home: home, layout: layout)
        let third = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v3"))
        let thirdLines = try third.install()
        #expect(try switchIsOn(home: home, layout: layout) == false)
        #expect(thirdLines.contains("switch unchanged: off"))
    }

    @Test(arguments: [
        SwapStep.stagingReady, .oldMovedAside, .newMovedIn, .installedVerified,
    ])
    func interruptedSwapRecovers(_ step: SwapStep) throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let coralPaths = paths(home: home, layout: layout)
        let first = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1"))
        _ = try first.install()
        try setSwitch(true, home: home, layout: layout)
        let policyBefore = try String(contentsOf: coralPaths.policy, encoding: .utf8)
        let stopText = "{\"pid\": 7, \"reason\": \"test stop\"}\n"
        try Data(stopText.utf8).write(to: coralPaths.stopFile)

        let crashed = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v2"),
            onStep: { if $0 == step { throw Crash() } })
        #expect(throws: Crash.self) { try crashed.install() }

        // L08, install side: a working app remains, the switch and a saved
        // stop survive, and the next run recovers the swap.
        try crashed.recover()
        let recovered = step == .newMovedIn || step == .installedVerified ? "v2" : "v1"
        #expect(try binaryText(at: layout) == recovered)
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
        #expect(try switchIsOn(home: home, layout: layout))
        #expect(try String(contentsOf: coralPaths.stopFile, encoding: .utf8) == stopText)
        #expect(try String(contentsOf: coralPaths.policy, encoding: .utf8) == policyBefore)

        let next = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v3"))
        _ = try next.install()
        #expect(try binaryText(at: layout) == "v3")
        #expect(try switchIsOn(home: home, layout: layout))
    }

    private enum Incompatible: CaseIterable {
        case adHocOverSigned, otherTeam, newFailsOldRequirement, oldFailsNewRequirement, unreadableOld
    }

    @Test(
        "C14.27: a replacement that would lose access is refused before the job is touched",
        arguments: Incompatible.allCases)
    private func incompatibleRefused(_ kind: Incompatible) throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()

        let signer = FakeSigner()
        signer.state.update {
            switch kind {
            case .adHocOverSigned: $0.new = FakeSigner.adHoc
            case .otherTeam: $0.new = FakeSigner.team("TESTTEAM002")
            case .newFailsOldRequirement: $0.unmet = ["new"]
            case .oldFailsNewRequirement: $0.unmet = ["old"]
            case .unreadableOld: $0.old = nil
            }
        }
        let log = Locked<[String]>([])
        let driver = FakeServiceDriver(log: log)
        driver.state.update { $0.status = .enabled }
        let next = makeInstaller(
            home: home, layout: layout, driver: driver, signer: signer,
            source: try source(in: folder, content: "v2"))

        let error = #expect(throws: AppBundleError.self) { try next.install() }

        #expect(error?.description.contains("was not replaced") == true)
        #expect(log.value.isEmpty)
        #expect(try binaryText(at: layout) == "v1")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
    }

    @Test("An ad hoc development copy is replaced by a signed one")
    func adHocReplaced() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let signer = FakeSigner()
        signer.state.update {
            $0.old = FakeSigner.adHoc
            $0.unmet = ["new", "old"]
        }
        for content in ["dev", "signed"] {
            _ = try makeInstaller(
                home: home, layout: layout, driver: FakeServiceDriver(), signer: signer,
                source: try source(in: folder, content: content)
            ).install()
        }
        #expect(try binaryText(at: layout) == "signed")
    }

    @Test(
        "C14.27: an interrupted update gets its job back even when the next one is refused",
        arguments: [SwapStep.stagingReady, .oldMovedAside, .newMovedIn])
    func refusalAfterInterruption(_ step: SwapStep) throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        let crashed = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v2"),
            onStep: { if $0 == step { throw Crash() } })
        #expect(throws: Crash.self) { try crashed.install() }

        let signer = FakeSigner()
        signer.state.update { $0.new = FakeSigner.team("TESTTEAM002") }
        let driver = FakeServiceDriver()
        let next = makeInstaller(
            home: home, layout: layout, driver: driver, signer: signer,
            source: try source(in: folder, content: "v3"))

        #expect(throws: AppBundleError.self) { try next.install() }

        #expect(driver.state.value.status == .enabled)
        #expect(try binaryText(at: layout) == (step == .newMovedIn ? "v2" : "v1"))
    }

    @Test("An app set aside by an interrupted swap still names its data folder")
    func backupNamesDataFolder() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let data = home.appending(path: "other-data")
        let layout = InstallLayout(app: InstallLayout.former(home: home).app, dataDirectory: data)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        try FileManager.default.moveItem(at: layout.app, to: layout.backupApp)

        let found = InstalledApp.layoutToInstall(
            app: nil, dataDirectory: nil, running: nil, home: home,
            applications: home.appending(path: "Applications"))

        #expect(found.dataDirectory?.path() == data.path())
    }

    /// A Coral installed in `~/Applications` and switched on, and where it goes now.
    private struct Move {
        let folder: TemporaryFolder
        let home: URL
        let old: InstallLayout
        let new: InstallLayout
        let oldDriver = FakeServiceDriver()
        let newDriver = FakeServiceDriver()
        let forgotten = Locked<[String]>([])

        init() throws {
            folder = try TemporaryFolder()
            home = folder.url.appending(path: "home")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            old = InstallLayout.former(home: home)
            new = InstallLayout.final(in: folder.url.appending(path: "System"))
        }
    }

    private func installed(_ move: Move) throws {
        _ = try makeInstaller(
            home: move.home, layout: move.old, driver: move.oldDriver,
            source: try source(in: move.folder, content: "old")
        ).install()
        try setSwitch(true, home: move.home, layout: move.old)
    }

    private func mover(
        _ move: Move, source: URL, signer: FakeSigner = FakeSigner(),
        onStep: @escaping @Sendable (SwapStep) throws -> Void = { _ in }
    ) -> CoralInstaller {
        let forgotten = move.forgotten
        return CoralInstaller(
            layout: move.new, home: move.home, sourceExecutable: source, identity: developerIdentity,
            signer: signer,
            service: ListenerService(layout: move.new, driver: move.newDriver),
            formerService: ListenerService(layout: move.old, driver: move.oldDriver),
            forget: { app in forgotten.update { $0.append(app.path) } },
            onStep: onStep)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path()) }

    private func expectOldStillInUse(_ move: Move) throws {
        #expect(try binaryText(at: move.old) == "old")
        #expect(!exists(move.new.app))
        #expect(move.oldDriver.state.value.status == .enabled)
        #expect(move.newDriver.state.value.status == .notRegistered)
        #expect(try switchIsOn(home: move.home, layout: move.old))
    }

    @Test("A Coral in ~/Applications moves: one app, one job, same policy and switch, no old link")
    func move() throws {
        let move = try Move()
        try installed(move)
        let policy = paths(home: move.home, layout: move.new).policy
        try Data("the owner's policy".utf8).write(to: policy)
        let brew = try homebrew(in: move.folder, version: "9.0.0", content: "new")

        let lines = try mover(move, source: brew.keg).install()

        #expect(!exists(move.old.app))
        #expect(try binaryText(at: move.new) == "new")
        #expect(move.oldDriver.state.value.status == .notRegistered)
        #expect(move.newDriver.state.value.status == .enabled)
        #expect(move.forgotten.value == [move.old.app.path])
        #expect(!linkExists(home: move.home))
        #expect(try switchIsOn(home: move.home, layout: move.new))
        #expect(try String(contentsOf: policy, encoding: .utf8) == "the owner's policy")
        #expect(lines.contains("switch unchanged: on"))
        #expect(lines.contains { $0.hasPrefix("moved Coral from ") })
    }

    @Test("Without Homebrew a move points the coral link at the new app")
    func moveRelinks() throws {
        let move = try Move()
        try installed(move)

        _ = try mover(move, source: try source(in: move.folder, content: "new")).install()

        #expect(
            try linkTarget(home: move.home)
                == move.new.app.appending(path: "Contents/MacOS/coral").path())
    }

    @Test("A folder that cannot be written stops the move before anything changes")
    func notWritable() throws {
        let move = try Move()
        try installed(move)
        let system = move.new.app.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: system, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: system.path())
        }

        let error = #expect(throws: InstallError.self) {
            try mover(move, source: try source(in: move.folder, content: "new")).install()
        }

        #expect(error?.description.contains("is not writable") == true)
        #expect(error?.description.contains("--app") == true)
        #expect(move.oldDriver.state.value.unregisterCalls == 0)
        try expectOldStillInUse(move)
    }

    @Test("A new app of another team does not take over from the old one")
    func moveKeepsAccess() throws {
        let move = try Move()
        try installed(move)
        let signer = FakeSigner()
        signer.state.update { $0.new = FakeSigner.team("OTHERTEAM02") }

        #expect(throws: AppBundleError.self) {
            try mover(move, source: try source(in: move.folder, content: "new"), signer: signer).install()
        }

        #expect(move.oldDriver.state.value.unregisterCalls == 0)
        try expectOldStillInUse(move)
    }

    @Test("A new job that cannot be registered sends the move back")
    func moveRegistrationFails() throws {
        let move = try Move()
        try installed(move)
        move.newDriver.state.update { $0.failRegister = true }

        let error = #expect(throws: InstallError.self) {
            try mover(move, source: try source(in: move.folder, content: "new")).install()
        }

        #expect(error?.description.contains("stays in use") == true)
        try expectOldStillInUse(move)
        #expect(
            try linkTarget(home: move.home)
                == move.old.app.appending(path: "Contents/MacOS/coral").path())
    }

    @Test(
        "A move broken off at any step leaves an app, and the next install finishes it",
        arguments: [SwapStep.stagingReady, .oldMovedAside, .newMovedIn, .installedVerified])
    func moveBrokenOff(step: SwapStep) throws {
        let move = try Move()
        try installed(move)
        let new = try source(in: move.folder, content: "new")

        #expect(throws: Crash.self) {
            try mover(move, source: new, onStep: { if $0 == step { throw Crash() } }).install()
        }
        #expect(try binaryText(at: move.old) == "old")

        _ = try mover(move, source: new).install()

        #expect(!exists(move.old.app))
        #expect(try binaryText(at: move.new) == "new")
        #expect(move.newDriver.state.value.status == .enabled)
        #expect(try switchIsOn(home: move.home, layout: move.new))
    }

    /// A Homebrew prefix with Coral in its keg and the `opt` and `bin` links.
    private func homebrew(
        in folder: TemporaryFolder, version: String, content: String
    ) throws -> (keg: URL, opt: URL, prefix: URL) {
        let manager = FileManager.default
        let prefix = folder.url.appending(path: "custom prefix")
        let keg = prefix.appending(path: "Cellar/coral/\(version)")
        let binary = keg.appending(path: "bin/coral")
        try manager.createDirectory(
            at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.moveItem(at: try source(in: folder, content: content), to: binary)
        for name in ["opt", "bin"] {
            try manager.createDirectory(at: prefix.appending(path: name), withIntermediateDirectories: true)
        }
        try manager.createSymbolicLink(
            atPath: prefix.appending(path: "opt/coral").path(percentEncoded: false),
            withDestinationPath: "../Cellar/coral/\(version)")
        try manager.createSymbolicLink(
            atPath: prefix.appending(path: "bin/coral").path(percentEncoded: false),
            withDestinationPath: "../Cellar/coral/\(version)/bin/coral")
        return (binary, prefix.appending(path: "opt/coral/bin/coral"), prefix)
    }

    private func linkExists(home: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(
            atPath: home.appending(path: ".local/bin/coral").path())) != nil
    }

    @Test("C14.44: from a Homebrew keg no link is made, Coral's own goes and the next steps say coral")
    func homebrewInstall() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        #expect(linkExists(home: home))
        let brew = try homebrew(in: folder, version: "0.3.0", content: "v2")

        let lines = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(), source: brew.opt
        ).install()

        #expect(!linkExists(home: home))
        #expect(lines.contains { $0.hasPrefix("removed link at ") })
        #expect(
            lines.suffix(4) == [
                "next:",
                "  coral permission    # give Coral access to LuLu",
                "  coral notify on     # allow its notifications",
                "  coral listen on     # start answering alerts",
            ])

        try setSwitch(true, home: home, layout: layout)
        let again = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(), source: brew.keg
        ).install()
        #expect(!linkExists(home: home))
        #expect(again.last == "next: coral status")
    }

    @Test("C14.45: a Homebrew install leaves a file or link that is not Coral's own")
    func homebrewKeepsForeign() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let link = home.appending(path: ".local/bin/coral")
        try FileManager.default.createDirectory(
            at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: link)
        let brew = try homebrew(in: folder, version: "0.3.0", content: "v1")

        let lines = try makeInstaller(
            home: home, layout: .former(home: home), driver: FakeServiceDriver(), source: brew.keg
        ).install()

        #expect(try String(contentsOf: link, encoding: .utf8) == "mine")
        #expect(lines.contains { $0.hasPrefix("note: ") && $0.contains("stays") })
    }

    @Test("C14.46: a Homebrew copy is found on PATH or by prefix, through its links")
    func findsHomebrew() throws {
        let folder = try TemporaryFolder()
        let brew = try homebrew(in: folder, version: "0.3.1_1", content: "v")
        let prefix = brew.prefix.path(percentEncoded: false)

        for environment in [["PATH": "/nowhere:\(prefix)/bin"], ["HOMEBREW_PREFIX": prefix]] {
            let found = try #require(HomebrewCopy.find(environment: environment, prefixes: []))
            #expect(found.version == "0.3.1")
            #expect(found.executable.path().hasSuffix("/opt/coral/bin/coral"))
        }
        #expect(HomebrewCopy.find(environment: [:], prefixes: []) == nil)
        #expect(HomebrewCopy(executable: try source(in: folder, content: "plain")) == nil)
    }

    @Test("C14.47: install run by the installed app points to the Homebrew copy instead of copying itself")
    func installedAppPointsToHomebrew() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        let installed = try #require(InstalledApp(bundle: layout.app))
        let brew = try homebrew(in: folder, version: "9.0.0", content: "v2")
        let copy = try #require(HomebrewCopy(executable: brew.keg))

        let error = #expect(throws: InstallError.self) {
            try CoralInstaller.checkSource(layout: layout, running: installed, homebrew: copy)
        }
        #expect(error?.description.contains("Homebrew has 9.0.0") == true)
        #expect(error?.description.contains("/opt/coral/bin/coral' install") == true)
        let note = try CoralInstaller.checkSource(layout: layout, running: installed, homebrew: nil)
        #expect(note?.contains("installed again") == true)
        #expect(try CoralInstaller.checkSource(layout: layout, running: nil, homebrew: copy) == nil)
    }

    @Test("C14.29: a second installation under another name touches neither the first job nor its data")
    func secondInstallationLeavesFirstAlone() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let final = InstallLayout.former(home: home)
        let finalDriver = FakeServiceDriver()
        let first = makeInstaller(
            home: home, layout: final, driver: finalDriver,
            source: try source(in: folder, content: "final"))
        _ = try first.install()
        try setSwitch(true, home: home, layout: final)
        let finalPaths = paths(home: home, layout: final)
        let policyBefore = try String(contentsOf: finalPaths.policy, encoding: .utf8)
        let sentinel = finalPaths.data.appending(path: "sentinel.txt")
        try Data("first data".utf8).write(to: sentinel)
        let finalBinary = try binaryText(at: final)
        let finalLink = try linkTarget(home: home)
        let finalCounts = (finalDriver.state.value.registerCalls, finalDriver.state.value.unregisterCalls)

        let next = InstallLayout(
            app: home.appending(path: "Applications/Pebble Cove.app"),
            dataDirectory: home.appending(path: "pebble-data"), makeLink: false)
        let nextDriver = FakeServiceDriver()
        let second = makeInstaller(
            home: home, layout: next, driver: nextDriver,
            source: try source(in: folder, content: "next"))
        _ = try second.install()

        #expect(try binaryText(at: final) == finalBinary)
        #expect(try switchIsOn(home: home, layout: final))
        #expect(try String(contentsOf: sentinel, encoding: .utf8) == "first data")
        #expect(try String(contentsOf: finalPaths.policy, encoding: .utf8) == policyBefore)
        #expect(try linkTarget(home: home) == finalLink)
        #expect(finalDriver.state.value.registerCalls == finalCounts.0)
        #expect(finalDriver.state.value.unregisterCalls == finalCounts.1)

        #expect(try binaryText(at: next) == "next")
        #expect(try switchIsOn(home: home, layout: next) == false)
        #expect(next.serviceLabel == "com.shi-on.coral.listener-pebble-cove")
        let plistData = try Data(
            contentsOf: next.app.appending(
                path: "Contents/Library/LaunchAgents/\(next.servicePlistName)"))
        let plist =
            try PropertyListSerialization.propertyList(from: plistData, format: nil)
            as? [String: Any]
        #expect(plist?["Label"] as? String == next.serviceLabel)

        _ = try second.uninstall()
        #expect(try binaryText(at: final) == finalBinary)
        #expect(try linkTarget(home: home) == finalLink)
        #expect(finalDriver.state.value.unregisterCalls == finalCounts.1)
        #expect(FileManager.default.fileExists(atPath: next.app.path(percentEncoded: false)))
    }

    @Test("C14.30 install side: ad hoc warns and never turns the switch on")
    func adHocWarnsAndLeavesSwitchAlone() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)

        let fresh = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(), identity: .adHoc,
            source: try source(in: folder, content: "dev"))
        let freshLines = try fresh.install()
        #expect(freshLines.contains { $0.contains("ad hoc") && $0.contains("refuses to act") })
        #expect(try switchIsOn(home: home, layout: layout) == false)

        try setSwitch(true, home: home, layout: layout)
        let again = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(), identity: .adHoc,
            source: try source(in: folder, content: "dev2"))
        let againLines = try again.install()
        #expect(againLines.contains { $0.contains("ad hoc") })
        #expect(try switchIsOn(home: home, layout: layout))
    }

    @Test("C14.33: uninstall removes the job plist and link, and keeps policy, ledger and bundle")
    func uninstallKeepsPolicyLedgerAndBundle() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let coralPaths = paths(home: home, layout: layout)
        let driver = FakeServiceDriver()
        let installer = makeInstaller(
            home: home, layout: layout, driver: driver,
            source: try source(in: folder, content: "v1"))
        _ = try installer.install()

        let plist = home.appending(path: "Library/LaunchAgents/\(layout.servicePlistName)")
        try FileManager.default.createDirectory(
            at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("job".utf8).write(to: plist)
        let policyBefore = try Data(contentsOf: coralPaths.policy)
        let ledgerBefore = try Data(contentsOf: coralPaths.database)

        let lines = try installer.uninstall()

        #expect(driver.state.value.unregisterCalls == 1)
        #expect(!FileManager.default.fileExists(atPath: plist.path()))
        #expect(
            !FileManager.default.fileExists(
                atPath: home.appending(path: ".local/bin/coral").path()))
        #expect(try Data(contentsOf: coralPaths.policy) == policyBefore)
        #expect(try Data(contentsOf: coralPaths.database) == ledgerBefore)
        #expect(try binaryText(at: layout) == "v1")
        #expect(lines.contains("unregistered background job com.shi-on.coral.listener"))
        #expect(lines.contains { $0.contains("kept policy") })
        #expect(lines.contains { $0.contains("kept ledger") })
        #expect(lines.contains { $0.contains("app bundle stays") })
    }

    @Test("Missing approval after registration is reported, not thrown")
    func requiresApprovalReported() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let driver = FakeServiceDriver()
        driver.state.update { $0.statusAfterRegister = .requiresApproval }
        let installer = makeInstaller(
            home: home, layout: layout, driver: driver,
            source: try source(in: folder, content: "v1"))

        let lines = try installer.install()

        #expect(lines.contains { $0.contains("waiting for approval") })
        #expect(try binaryText(at: layout) == "v1")
        #expect(try linkTarget(home: home).hasSuffix("Coral.app/Contents/MacOS/coral"))
    }

    @Test("A job that cannot be unregistered stops the swap and leaves the old app")
    func unregisterFailureLeavesOldApp() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        let first = makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1"))
        _ = try first.install()
        try setSwitch(true, home: home, layout: layout)

        let failing = FakeServiceDriver()
        failing.state.update {
            $0.status = .enabled
            $0.failUnregister = true
        }
        let second = makeInstaller(
            home: home, layout: layout, driver: failing,
            source: try source(in: folder, content: "v2"))
        #expect(throws: ListenerServiceError.self) { try second.install() }

        #expect(try binaryText(at: layout) == "v1")
        #expect(!FileManager.default.fileExists(atPath: layout.stagingApp.path()))
        #expect(!FileManager.default.fileExists(atPath: layout.backupApp.path()))
        #expect(try switchIsOn(home: home, layout: layout))
        #expect(failing.state.value.registerCalls == 0)
    }

    @Test("A broken old program does not block: its job is stopped, the new one replaces it")
    func brokenOldProgram() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        let log = Locked<[String]>([])
        let driver = FakeServiceDriver(log: log)
        driver.state.update {
            $0.status = .enabled
            $0.unusable = true
        }

        let lines = try makeInstaller(
            home: home, layout: layout, driver: driver,
            source: try source(in: folder, content: "v2"),
            onStep: { step in log.update { $0.append(step.rawValue) } }
        ).install()

        #expect(try binaryText(at: layout) == "v2")
        #expect(
            log.value == [
                "stagingReady", "stopJob", "oldMovedAside", "newMovedIn", "installedVerified",
                "unregister", "register",
            ])
        #expect(lines.contains { $0.contains("job was stopped") })
    }

    @Test("A job that cannot be stopped either keeps the old app, with no second listener")
    func unstoppableJob() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        let driver = FakeServiceDriver()
        driver.state.update {
            $0.unusable = true
            $0.failStop = true
        }
        let second = makeInstaller(
            home: home, layout: layout, driver: driver, source: try source(in: folder, content: "v2"))

        #expect(throws: ListenerServiceError.self) { try second.install() }

        #expect(try binaryText(at: layout) == "v1")
        #expect(driver.state.value.registerCalls == 0)
    }

    @Test("A swap that fails after unregistering registers the job again")
    func failedSwapRegistersAgain() throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        let driver = FakeServiceDriver()
        driver.state.update { $0.status = .enabled }
        let second = makeInstaller(
            home: home, layout: layout, driver: driver, source: try source(in: folder, content: "v2"),
            onStep: { if $0 == .newMovedIn { throw Crash() } })

        #expect(throws: Crash.self) { try second.install() }

        #expect(driver.state.value.registerCalls == 1)
    }

    @Test(
        "A registration that fails is named in the error, with what was done and the switch",
        arguments: [true, false])
    func failedRegistrationKeepsTheLines(swapFails: Bool) throws {
        let folder = try TemporaryFolder()
        let home = folder.url
        let layout = InstallLayout.former(home: home)
        _ = try makeInstaller(
            home: home, layout: layout, driver: FakeServiceDriver(),
            source: try source(in: folder, content: "v1")
        ).install()
        try setSwitch(true, home: home, layout: layout)
        let driver = FakeServiceDriver()
        driver.state.update {
            $0.status = .enabled
            $0.failRegister = true
        }
        let second = makeInstaller(
            home: home, layout: layout, driver: driver, source: try source(in: folder, content: "v2"),
            onStep: { if swapFails, $0 == .newMovedIn { throw Crash() } })

        let error = #expect(throws: (any Error).self) { try second.install() }

        let text = String(describing: try #require(error))
        #expect(text.contains("fake register failed"))
        #expect(text.contains("switch unchanged: on"))
        #expect(text.contains("policy already exists"))
        #expect(!swapFails || text.contains("Crash"))
    }
}

@Suite struct InstallLinkTests {
    /// The first bytes of a program, then what its help says about it.
    private func program(_ words: String) -> Data {
        Data([0xCF, 0xFA, 0xED, 0xFE] + Array(words.utf8))
    }

    private func install(_ folder: TemporaryFolder) throws -> [String] {
        let source = folder.url.appending(path: "source")
        try program("new").write(to: source)
        let layout = InstallLayout.former(home: folder.url)
        return try CoralInstaller(
            layout: layout, home: folder.url, sourceExecutable: source, identity: .adHoc,
            signer: FakeSigner(), service: ListenerService(layout: layout, driver: FakeServiceDriver())
        ).install()
    }

    private func link(in folder: TemporaryFolder) throws -> URL {
        let bin = folder.url.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        return bin.appending(path: "coral")
    }

    @Test("The older Coral at the link's place is moved aside, never over an earlier one")
    func olderVersionMovedAside() throws {
        let folder = try TemporaryFolder()
        let link = try link(in: folder)
        let older = program("Reviews new LuLu passive blocks and decides which ones to allow")
        try older.write(to: link)
        let earlier = link.deletingLastPathComponent().appending(path: "coral.older")
        try Data("kept".utf8).write(to: earlier)

        let lines = try install(folder)

        let aside = link.deletingLastPathComponent().appending(path: "coral.older-2")
        #expect(try Data(contentsOf: aside) == older)
        #expect(try String(contentsOf: earlier, encoding: .utf8) == "kept")
        #expect(lines.contains { $0.contains("moved the older Coral") && $0.contains("coral.older-2") })
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
                .hasSuffix("Coral.app/Contents/MacOS/coral"))
    }

    @Test(
        "Another program there, as a file or behind a link, is left alone and nothing is installed",
        arguments: [false, true])
    func otherProgramKept(linked: Bool) throws {
        let folder = try TemporaryFolder()
        let link = try link(in: folder)
        let other = folder.url.appending(path: "other-tool")
        try Data("#!/bin/sh\necho other\n".utf8).write(to: linked ? other : link)
        if linked { try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other) }

        #expect(throws: InstallError.self) { try install(folder) }

        #expect(try String(contentsOf: link, encoding: .utf8) == "#!/bin/sh\necho other\n")
        #expect(
            !FileManager.default.fileExists(
                atPath: InstallLayout.former(home: folder.url).app.path))
    }
}
