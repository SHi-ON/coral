import CoralMac
import Foundation

/// Shared wiring of the command wrappers: paths from `HOME` and `--data-dir`, one way to print
/// an engine's output and turn its failures into the exit-1 error.
enum CoralCommandSupport {
    static func homeURL() throws -> URL {
        try CommandSupport.homeURL()
    }

    static func homePath(_ home: URL) -> String {
        home.path(percentEncoded: false)
    }
    /// Says on standard error why a switch or owner command has not returned yet.
    static func announceWaits(_ ledger: Ledger) {
        ledger.onWait = {
            FileHandle.standardError.write(Data("waiting for the press in progress to finish\n".utf8))
        }
    }

    /// Lines to standard output, notes to standard error; failures become one error, joined.
    static func emit(_ output: CommandOutput) throws {
        for line in output.lines { print(line) }
        for note in output.notes {
            FileHandle.standardError.write(Data((note + "\n").utf8))
        }
        if !output.failures.isEmpty {
            throw CommandError(output.failures.joined(separator: "; "))
        }
    }
}
