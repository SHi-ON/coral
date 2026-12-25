import ArgumentParser
import CoralMac
import Foundation

/// `coral policy …`: the owner's policy file.
struct PolicyTool: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy",
        abstract: "Find, start, check and replace your policy file.",
        subcommands: [Path.self, Init.self, Check.self, Use.self])

    struct Path: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print where your policy is.")

        func run() throws {
            try CoralCommandSupport.emit(PolicyCommand.path(try paths().paths))
        }
    }

    struct Init: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Write the commented starter policy if you have none. Never overwrites.")

        func run() throws {
            try CoralCommandSupport.emit(try PolicyCommand.initialize(try paths().paths))
        }
    }

    struct Check: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Load a policy without using it, and say what it does.")

        @Argument(help: "Policy file. Default: your policy.")
        var file: String?

        func run() throws {
            let (paths, home) = try paths()
            try CoralCommandSupport.emit(
                try PolicyCommand.check(paths, file: file.map { URL(filePath: $0) }, home: home))
        }
    }

    struct Use: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Check a policy file, keep the present policy beside it, and replace it.")

        @Argument(help: "Policy file to use. It is copied; the file itself stays as it is.")
        var file: String

        func run() throws {
            let (paths, home) = try paths()
            try CoralCommandSupport.emit(try PolicyCommand.use(paths, file: URL(filePath: file), home: home))
        }
    }
}

private func paths() throws -> (paths: CoralPaths, home: String) {
    let home = try CoralCommandSupport.homeURL()
    return (CommandSupport.paths(home: home, dataDirectory: nil), CoralCommandSupport.homePath(home))
}
