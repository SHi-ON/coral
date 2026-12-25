import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac
@testable import coral

private let first = "statement = \"invented one\"\n"
private let second = """
    statement = "invented two"

    [[block]]
    reason = "telemetry"
    hosts = ["metrics.example.com", "10.1.0.0/16"]

    [[allow]]
    reason = "tool may reach its host"
    programs = ["~/tools/tool"]
    signer = "EXMPL12345"
    require_signer = true
    hosts = ["files.example.com"]
    ports = ["443"]

    [[allow]]
    reason = "documents for anyone"
    hosts = ["docs.example.com"]

    [[block]]
    reason = "never"
    programs = ["/opt/example/never"]
    """
private let broken = """
    [[allow]]
    reason = "fine"
    hosts = ["a.example"]

    [[allow]]
    reason = "typo"
    host = ["b.example"]
    """

private struct Home {
    let folder: TemporaryFolder
    let paths: CoralPaths

    init() throws {
        folder = try TemporaryFolder()
        paths = CoralPaths(home: folder.url)
    }

    var home: String { folder.url.path(percentEncoded: false) }

    @discardableResult
    func file(_ name: String, _ text: String, mode: Int = 0o600) throws -> URL {
        let url = folder.url.appending(path: name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: mode], ofItemAtPath: url.path(percentEncoded: false))
        return url
    }

    @discardableResult
    func active(_ text: String, mode: Int = 0o600) throws -> URL {
        try file(".config/coral/policy.toml", text, mode: mode)
    }

    func activeText() throws -> String { try String(contentsOf: paths.policy, encoding: .utf8) }

    func siblings() throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            atPath: paths.policy.deletingLastPathComponent().path(percentEncoded: false)
        ).sorted()
    }

    func use(_ url: URL) throws -> CommandOutput {
        try PolicyCommand.use(paths, file: url, home: home)
    }

    func check(_ url: URL? = nil) throws -> CommandOutput {
        try PolicyCommand.check(paths, file: url, home: home)
    }
}

private func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
    return try #require(attributes[.posixPermissions] as? Int)
}

private func message(_ body: () throws -> CommandOutput) -> String {
    do {
        _ = try body()
        Issue.record("expected an error")
        return ""
    } catch {
        return "\(error)"
    }
}

@Suite struct PolicyCommandTests {
    @Test func theFourCommandsParse() throws {
        for words in ["policy path", "policy init", "policy check", "policy use f"] {
            _ = try Coral.parseAsRoot(words.split(separator: " ").map(String.init))
        }
        #expect(throws: (any Error).self) { try Coral.parseAsRoot(["policy", "use"]) }
    }

    @Test func pathIsTheFileTheListenerReads() throws {
        let home = try Home()
        #expect(PolicyCommand.path(home.paths).lines == [home.paths.policy.path(percentEncoded: false)])
    }

    @Test func initWritesAPrivateStarterOnce() throws {
        let home = try Home()
        _ = try PolicyCommand.initialize(home.paths)
        #expect(try mode(home.paths.policy) == 0o600)
        #expect(try mode(home.paths.policy.deletingLastPathComponent()) == 0o700)
        let starter = try Policy(data: Data(try home.activeText().utf8), home: home.home)
        #expect(starter.onUndecided == .leave)

        try home.active("statement = \"mine\"")
        let again = try PolicyCommand.initialize(home.paths)
        #expect(again.lines.contains { $0.contains("left unchanged") })
        #expect(try home.activeText() == "statement = \"mine\"")
    }

    @Test func initDoesNotWriteThroughADanglingLink() throws {
        let home = try Home()
        try FileManager.default.createDirectory(
            at: home.paths.policy.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = home.folder.url.appending(path: "private/policy.toml")
        try FileManager.default.createSymbolicLink(at: home.paths.policy, withDestinationURL: target)

        #expect(message { try PolicyCommand.initialize(home.paths) }.contains("does not exist"))
        #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    }

    @Test func aVersionUnderTestDoesNotWriteThePolicy() throws {
        let home = try Home()
        let app = home.folder.url.appending(path: "Pebble Cove.app")
        try home.file(
            "Pebble Cove.app/Contents/Info.plist",
            "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key>"
                + "<string>com.shi-on.coral</string></dict></plist>")
        try home.file(
            "Pebble Cove.app/Contents/Library/LaunchAgents/job.plist",
            "<plist version=\"1.0\"><dict><key>ProgramArguments</key><array><string>coral</string>"
                + "<string>listen</string><string>--data-dir</string><string>/tmp/next</string>"
                + "</array></dict></plist>")
        let installed = try #require(InstalledApp(bundle: app))
        let other = try home.file("new.toml", second)

        #expect(
            message { try PolicyCommand.initialize(home.paths, installed: installed) }
                .contains("version under test"))
        #expect(!FileManager.default.fileExists(atPath: home.paths.policy.path(percentEncoded: false)))

        try home.active(first)
        #expect(
            message {
                try PolicyCommand.use(home.paths, file: other, home: home.home, installed: installed)
            }.contains("coral policy check"))
        #expect(try home.activeText() == first)
    }

    @Test func checkSummarizesWithoutUsing() throws {
        let home = try Home()
        try home.active(first)
        let output = try home.check(try home.file("new.toml", second))

        let text = output.lines.joined(separator: "\n")
        #expect(text.contains("left open for you"))
        #expect(
            text.contains(
                "programs allowed:\n  allow[0] tool may reach its host: ~/tools/tool and signer "
                    + "EXMPL12345 -> files.example.com, ports 443"))
        #expect(text.contains("programs blocked:\n  block[1] never: /opt/example/never -> every host"))
        #expect(
            text.contains(
                "hosts allowed for every program:\n  allow[1] documents for anyone: docs.example.com"))
        #expect(
            text.contains(
                "hosts blocked for every program:\n  block[0] telemetry: metrics.example.com, 10.1.0.0/16"))
        #expect(output.notes.isEmpty)
        #expect(try home.activeText() == first)
    }

    @Test func checkNamesTheEntryOfABrokenFile() throws {
        let home = try Home()
        let url = try home.file("broken.toml", broken)
        let text = message { try home.check(url) }
        #expect(text.contains("does not load"))
        #expect(text.contains("allow[1]"))
    }

    @Test func checkOfAMissingFile() throws {
        let home = try Home()
        #expect(message { try home.check() }.contains("coral policy init"))
        let other = message { try home.check(home.folder.url.appending(path: "none.toml")) }
        #expect(other.contains("no policy file at") && !other.contains("init"))
    }

    @Test func checkFollowsALinkAndWarnsAboutOpenRights() throws {
        let home = try Home()
        let real = try home.file("private/policy.toml", first, mode: 0o644)
        let link = home.folder.url.appending(path: "link.toml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let output = try home.check(link)
        #expect(output.lines.first?.hasSuffix("loads") == true)
        #expect(output.notes.contains { $0.contains("open to other users (mode 0644)") })
    }

    @Test func useReplacesAndKeepsEveryEarlierPolicy() throws {
        let home = try Home()
        try home.active(first)
        let new = try home.file("new.toml", second, mode: 0o644)

        let output = try home.use(new)
        #expect(try home.activeText() == second)
        #expect(try mode(home.paths.policy) == 0o600)
        #expect(try home.siblings() == ["policy.toml", "policy.toml.backup-1"])
        let backup = URL(filePath: home.paths.policy.path(percentEncoded: false) + ".backup-1")
        #expect(try String(contentsOf: backup, encoding: .utf8) == first)
        #expect(try mode(backup) == 0o600)
        #expect(output.lines.contains { $0.contains(".backup-1") })

        // The same again changes nothing and makes no backup.
        _ = try home.use(new)
        #expect(try home.siblings().count == 2)

        // Going back keeps the one gone back from.
        _ = try home.use(backup)
        #expect(try home.activeText() == first)
        #expect(try home.siblings() == ["policy.toml", "policy.toml.backup-1", "policy.toml.backup-2"])
    }

    @Test func useWithoutAPolicyNeedsNoBackup() throws {
        let home = try Home()
        _ = try home.use(try home.file("new.toml", second))
        #expect(try home.siblings() == ["policy.toml"])
        #expect(try mode(home.paths.policy) == 0o600)
    }

    @Test func useMakesAnOpenPolicyPrivate() throws {
        let home = try Home()
        try home.active(first, mode: 0o644)
        _ = try home.use(try home.file("new.toml", first))
        #expect(try mode(home.paths.policy) == 0o600)
    }

    @Test func useRefusesABrokenOrMissingFile() throws {
        let home = try Home()
        try home.active(first)
        let url = try home.file("broken.toml", broken)

        #expect(message { try home.use(url) }.contains("allow[1]"))
        #expect(message { try home.use(home.folder.url.appending(path: "none.toml")) }.contains("no policy"))
        #expect(try home.activeText() == first)
        #expect(try home.siblings() == ["policy.toml"])
    }

    @Test func useRepairsABrokenPolicyAndKeepsIt() throws {
        let home = try Home()
        try home.active(broken)
        _ = try home.use(try home.file("new.toml", first))
        #expect(try home.activeText() == first)
        #expect(try home.siblings() == ["policy.toml", "policy.toml.backup-1"])
    }

    @Test func useLeavesALinkedPolicyAlone() throws {
        let home = try Home()
        let real = try home.file("private/policy.toml", first)
        try FileManager.default.createDirectory(
            at: home.paths.policy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.paths.policy, withDestinationURL: real)

        let new = try home.file("new.toml", second)
        #expect(message { try home.use(new) }.contains("is a link to"))
        #expect(try String(contentsOf: real, encoding: .utf8) == first)
        #expect(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: home.paths.policy.path(percentEncoded: false)) == real.path(percentEncoded: false))
        #expect(try home.siblings() == ["policy.toml"])
    }

    @Test func exampleIsTheStarterInTheApp() throws {
        #expect(try repositoryText("policy/example.toml") == StarterPolicy.text)
    }

    @Test func everyExampleOfTheGuideLoads() throws {
        let parts = try repositoryText("docs/policy.md").components(separatedBy: "\n```")
        let examples = parts.indices.filter { parts[$0].hasPrefix("toml\n") }.map {
            String(parts[$0].dropFirst("toml\n".count))
        }
        #expect(examples.count >= 10)
        for example in examples {
            #expect(throws: Never.self, "\(example)") {
                try Policy(data: Data(example.utf8), home: "/home/tester")
            }
        }
    }
}

private func repositoryText(_ path: String) throws -> String {
    let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    return try String(contentsOf: root.appending(path: path), encoding: .utf8)
}
