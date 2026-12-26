import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

@Suite struct InstalledAppTests {
    private struct World {
        let folder: TemporaryFolder
        let next: InstallLayout
        var home: URL { folder.url }
        var data: URL { folder.url.appending(path: "pebble-data") }

        /// A test version installed the way `install` builds it.
        init() throws {
            folder = try TemporaryFolder()
            next = InstallLayout(
                app: folder.url.appending(path: "Applications/Pebble Cove.app"),
                dataDirectory: folder.url.appending(path: "pebble-data"), makeLink: false)
            try AppBundleInstaller(layout: next, signer: CodesignSigner(identity: .adHoc))
                .install(sourceExecutable: URL(filePath: "/usr/bin/true"))
        }
    }

    @Test("A plain build asks about the final job, also with another data folder")
    func plainBuild() throws {
        let context = try CommandContext.build(dataDirectory: "/tmp/elsewhere", installed: nil)

        #expect(context.layout.serviceLabel == CoralBundle.finalServiceLabel)
        #expect(context.paths.data.path == "/tmp/elsewhere")
    }

    @Test("An installed test app knows its app, job and data folder without options")
    func installedTestApp() throws {
        let world = try World()
        let link = world.home.appending(path: "coral")
        let binary = world.next.app.appending(path: "Contents/MacOS/coral")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

        let installed = try #require(InstalledApp.containing(executable: link))
        let context = try CommandContext.build(dataDirectory: nil, installed: installed)

        #expect(context.layout.app.lastPathComponent == "Pebble Cove.app")
        #expect(context.layout.serviceLabel == world.next.serviceLabel)
        #expect(context.paths.data.path == world.data.path)
        let paths = CommandSupport.paths(home: world.home, dataDirectory: nil, installed: installed)
        #expect(paths.database.path == world.data.appending(path: "coral.db").path)
    }

    @Test("Install and uninstall of an installed test app keep its job and data folder")
    func installAndUninstallDefaults() throws {
        let world = try World()
        let running = InstalledApp(bundle: world.next.app)
        for (app, from) in [(nil, running), (world.next.app, nil)] as [(URL?, InstalledApp?)] {
            let install = InstalledApp.layoutToInstall(
                app: app, dataDirectory: nil, running: from, home: world.home)
            let uninstall = InstalledApp.layoutToUninstall(
                app: app, dataDirectory: nil, running: from, home: world.home)
            for layout in [install, uninstall] {
                #expect(layout.serviceLabel == world.next.serviceLabel)
                #expect(layout.dataDirectory?.path == world.data.path)
            }
            #expect(!install.makeLink)
        }
    }

    @Test("Without an installed app, install and uninstall mean the final one")
    func finalDefaults() throws {
        let folder = try TemporaryFolder()
        let applications = folder.url.appending(path: "System")
        let install = InstalledApp.layoutToInstall(
            app: nil, dataDirectory: nil, running: nil, home: folder.url, applications: applications)
        let uninstall = InstalledApp.layoutToUninstall(
            app: nil, dataDirectory: nil, running: nil, home: folder.url, applications: applications)

        #expect(install == .final(in: applications))
        #expect(uninstall == .final(in: applications))
        #expect(InstallLayout.final().app.path == "/Applications/Coral.app")
    }

    @Test("A Coral still in ~/Applications is found there, and install leaves that place")
    func formerApp() throws {
        let folder = try TemporaryFolder()
        let applications = folder.url.appending(path: "System")
        let former = InstallLayout.former(home: folder.url)
        let contents = former.app.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.shi-on.coral"], format: .xml, options: 0
        ).write(to: contents.appending(path: "Info.plist"))
        let running = InstalledApp(bundle: former.app)

        let install = InstalledApp.layoutToInstall(
            app: nil, dataDirectory: nil, running: running, home: folder.url, applications: applications)
        let uninstall = InstalledApp.layoutToUninstall(
            app: nil, dataDirectory: nil, running: nil, home: folder.url, applications: applications)
        let chosen = InstalledApp.layoutToInstall(
            app: former.app, dataDirectory: nil, running: nil, home: folder.url, applications: applications)

        #expect(install == .final(in: applications))
        #expect(uninstall.app == former.app)
        #expect(chosen.app == former.app)
    }

    @Test("A bundle of another program is not an installed Coral")
    func foreignBundle() throws {
        let folder = try TemporaryFolder()
        let app = folder.url.appending(path: "Coral.app")
        try FileManager.default.createDirectory(
            at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.older"], format: .xml, options: 0
        ).write(to: app.appending(path: "Contents/Info.plist"))

        #expect(InstalledApp(bundle: app) == nil)
    }

    @Test("A command that only reads creates no data folder")
    func readingCreatesNothing() throws {
        let folder = try TemporaryFolder()
        let paths = CommandSupport.paths(home: folder.url, dataDirectory: nil, installed: nil)

        #expect(throws: CommandError.self) { try CommandSupport.existingLedger(paths) }
        #expect(!FileManager.default.fileExists(atPath: paths.data.path))
    }
}
