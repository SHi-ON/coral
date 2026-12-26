// Real registration is not run here: it needs a signed installed app. Everything below uses a fake.
import CoralTestSupport
import Foundation
import ServiceManagement
import Testing

@testable import CoralMac

private final class FakeServiceDriver: ListenerServiceDriving, Sendable {
    struct State: Sendable {
        var status: ListenerServiceStatus = .notRegistered
        var statusAfterRegister: ListenerServiceStatus?
        var registerCalls = 0
        var unregisterCalls = 0
        var openCalls = 0
        var failRegister = false
        var failUnregister = false
    }

    let state = Locked(State())
    let log: Locked<[String]>?

    init(log: Locked<[String]>? = nil) { self.log = log }

    func register() throws {
        log?.update { $0.append("register") }
        state.update { $0.registerCalls += 1 }
        if state.value.failRegister {
            throw NSError(
                domain: "FakeService", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "fake register failed"])
        }
        state.update {
            if let after = $0.statusAfterRegister { $0.status = after }
        }
    }

    func unregister() throws {
        log?.update { $0.append("unregister") }
        state.update { $0.unregisterCalls += 1 }
        if state.value.failUnregister {
            throw NSError(
                domain: "FakeService", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "fake unregister failed"])
        }
        state.update { $0.status = .notRegistered }
    }

    func status() -> ListenerServiceStatus { state.value.status }

    func stopJob() throws { log?.update { $0.append("stopJob") } }

    func openSystemSettingsLoginItems() {
        log?.update { $0.append("openSettings") }
        state.update { $0.openCalls += 1 }
    }
}

@Suite struct ServiceTests {
    private func service(
        _ driver: FakeServiceDriver, layout: InstallLayout? = nil
    ) -> ListenerService {
        ListenerService(
            layout: layout ?? .former(home: URL(filePath: "/Users/someone")), driver: driver)
    }

    @Test("Every SMAppService status maps to a service status")
    func statusMapping() {
        #expect(ListenerServiceStatus(.notRegistered) == .notRegistered)
        #expect(ListenerServiceStatus(.enabled) == .enabled)
        #expect(ListenerServiceStatus(.requiresApproval) == .requiresApproval)
        #expect(ListenerServiceStatus(.notFound) == .notFound)
    }

    /// An installed bundle whose program is a stand-in that answers, breaks or hangs.
    private func installed(_ folder: TemporaryFolder, program: String?) throws -> InstallLayout {
        let layout = InstallLayout.former(home: folder.url)
        let macOS = layout.app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": CoralBundle.identifier], format: .xml, options: 0
        ).write(to: layout.app.appending(path: "Contents/Info.plist"))
        if let program {
            let binary = macOS.appending(path: "coral")
            try Data("#!/bin/sh\n\(program)\n".utf8).write(to: binary)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path())
        }
        return layout
    }

    @Test("The job is asked about through the installed program")
    func installedProgramAnswers() throws {
        let folder = try TemporaryFolder()
        let layout = try installed(
            folder, program: #"[ "$1 $2" = "service status" ] && echo '{"status":"enabled"}'"#)

        #expect(ListenerService(layout: layout).status == .enabled)
    }

    @Test(
        "A program that is missing, broken or silent is unusable, not a refusal",
        arguments: [nil, "exit 3", "echo nonsense", "exec sleep 30"])
    func unusableProgram(program: String?) throws {
        let folder = try TemporaryFolder()
        let driver = BinaryListenerServiceDriver(
            layout: try installed(folder, program: program), timeout: 2)

        #expect(throws: ServiceBinaryUnusable.self) { try driver.status() }
    }

    @Test("A program that reports a failure is believed")
    func programReportsFailure() throws {
        let folder = try TemporaryFolder()
        let layout = try installed(folder, program: #"echo '{"error":"no"}'; exit 1"#)

        #expect(throws: ListenerServiceError.self) { try ListenerService(layout: layout).unregister() }
    }

    @Test("Outside an installed app the hidden command refuses with a readable answer")
    func commandOutsideBundle() throws {
        let answer = ServiceCommand.run(.register, app: nil)

        #expect(!answer.succeeded)
        let parsed = try JSONDecoder().decode(ServiceAnswer.self, from: Data(answer.line.utf8))
        #expect(parsed.error != nil)
    }

    @Test("Registration happens once and reports the approval that is missing")
    func registerReportsRequiresApprovalWithoutLooping() throws {
        let driver = FakeServiceDriver()
        driver.state.update { $0.statusAfterRegister = .requiresApproval }
        let result = try service(driver).register()
        #expect(result == .requiresApproval)
        #expect(service(driver).requiresApproval)
        #expect(driver.state.value.registerCalls == 1)
        #expect(driver.state.value.openCalls == 0)
    }

    @Test("An enabled job is not registered again")
    func registerEnabledIsANoOp() throws {
        let driver = FakeServiceDriver()
        driver.state.update { $0.status = .enabled }
        #expect(try service(driver).register() == .enabled)
        #expect(driver.state.value.registerCalls == 0)
    }

    @Test("A registration failure is reported once, not retried")
    func registerFailure() {
        let driver = FakeServiceDriver()
        driver.state.update {
            $0.failRegister = true
            $0.statusAfterRegister = .enabled
        }
        #expect(throws: ListenerServiceError.self) { try service(driver).register() }
        #expect(driver.state.value.registerCalls == 1)
    }

    @Test("Unregistering a job that never registered is a no-op")
    func unregisterWhenNotRegistered() throws {
        let driver = FakeServiceDriver()
        try service(driver).unregister()
        #expect(driver.state.value.unregisterCalls == 0)
    }

    @Test("Unregistering runs once before a replacement")
    func unregisterEnabled() throws {
        let driver = FakeServiceDriver()
        driver.state.update { $0.status = .enabled }
        try service(driver).unregister()
        #expect(driver.state.value.unregisterCalls == 1)
        #expect(service(driver).status == .notRegistered)
    }

    @Test("The settings pane opens only when asked")
    func openSettingsOnlyWhenAsked() throws {
        let driver = FakeServiceDriver()
        driver.state.update { $0.statusAfterRegister = .requiresApproval }
        _ = try service(driver).register()
        service(driver).openSystemSettingsLoginItems()
        #expect(driver.state.value.openCalls == 1)
    }

    @Test("The sealed plist carries exactly the decided keys and no log path")
    func plistContents() throws {
        let home = URL(filePath: "/Users/someone")
        let final = ListenerServicePlist.dictionary(layout: .former(home: home))
        #expect(
            Set(final.keys) == [
                "Label", "BundleProgram", "ProgramArguments", "RunAtLoad", "KeepAlive",
                "ThrottleInterval", "LimitLoadToSessionType",
            ])
        #expect(final["Label"] as? String == "com.shi-on.coral.listener")
        #expect(final["BundleProgram"] as? String == "Contents/MacOS/coral")
        #expect(final["ProgramArguments"] as? [String] == ["coral", "listen"])
        #expect(final["RunAtLoad"] as? Bool == true)
        #expect(final["KeepAlive"] as? Bool == true)
        #expect(final["ThrottleInterval"] as? Int == 30)
        #expect(final["LimitLoadToSessionType"] as? String == "Aqua")

        let data = URL(filePath: "/Users/someone/test-data")
        let test = ListenerServicePlist.dictionary(
            layout: InstallLayout(
                app: URL(filePath: "/Users/someone/Applications/Pebble Cove.app"),
                dataDirectory: data, makeLink: false))
        #expect(test["ProgramArguments"] as? [String] == ["coral", "listen", "--data-dir", data.path()])
        #expect(test["StandardOutPath"] == nil)
        #expect(test["StandardErrorPath"] == nil)
    }

    @Test("The final and test layouts never collide in app, data dir or label")
    func twoLayouts() {
        let home = URL(filePath: "/Users/someone")
        let final = InstallLayout.former(home: home)
        let test = InstallLayout(
            app: home.appending(path: "Applications/Pebble Cove.app"),
            dataDirectory: home.appending(path: "test-data"), makeLink: false)

        #expect(final.app.path() != test.app.path())
        #expect(final.dataDirectory == nil)
        #expect(test.dataDirectory != nil)
        #expect(final.makeLink)
        #expect(!test.makeLink)
        #expect(final.serviceLabel == "com.shi-on.coral.listener")
        #expect(test.serviceLabel == "com.shi-on.coral.listener-pebble-cove")
        #expect(final.serviceLabel != test.serviceLabel)
        #expect(final.servicePlistName != test.servicePlistName)
        #expect(final.serviceArguments == ["listen"])
        #expect(test.serviceArguments == ["listen", "--data-dir", test.dataDirectory!.path()])

        let sameNameWithData = InstallLayout(
            app: final.app, dataDirectory: home.appending(path: "elsewhere"))
        #expect(sameNameWithData.serviceLabel != final.serviceLabel)
    }

    @Test("The job unregisters before the swap and registers from the installed app")
    func unregisterBeforeReplace() throws {
        let folder = try TemporaryFolder()
        let layout = InstallLayout.former(home: folder.url)
        let log = Locked<[String]>([])
        let driver = FakeServiceDriver(log: log)
        driver.state.update { $0.status = .enabled }
        let service = ListenerService(layout: layout, driver: driver)

        try AppBundleInstaller(layout: layout, signer: CodesignSigner(identity: .adHoc))
            .install(sourceExecutable: URL(filePath: "/usr/bin/true")) {
                try service.unregister()
            } onStep: { step in
                log.update { $0.append(step.rawValue) }
            }
        _ = try service.register()

        #expect(
            log.value == [
                "stagingReady", "unregister", "oldMovedAside", "newMovedIn", "installedVerified",
                "register",
            ])
    }
}
