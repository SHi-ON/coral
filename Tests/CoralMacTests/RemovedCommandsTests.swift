import ArgumentParser
import Testing

@testable import coral

@Suite struct RemovedCommandsTests {
    @Test(
        "C14.36: a removed command is a usage error, exit 64",
        arguments: [
            "pending", "review", "rules recent", "rules show", "pause", "resume", "listen permission",
        ])
    func removed(command: String) {
        do {
            _ = try Coral.parseAsRoot(command.split(separator: " ").map(String.init))
            Issue.record("\(command) parsed")
        } catch {
            #expect(Coral.exitCode(for: error).rawValue == 64)
        }
    }
}
