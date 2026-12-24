import CoralCore
import Foundation

/// An error a command reports as `Error: <message>` with exit 1.
public struct CommandError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// What a command prints: lines for standard output, notes for standard error, and one failure
/// message per failed item. Failures make the exit code 1 after every item was processed.
public struct CommandOutput: Sendable {
    public var lines: [String]
    public var failures: [String]
    /// Never mixed into `lines`, so `--json` output stays clean.
    public var notes: [String]

    public init(lines: [String] = [], failures: [String] = [], notes: [String] = []) {
        self.lines = lines
        self.failures = failures
        self.notes = notes
    }

    public var exitCode: Int32 { failures.isEmpty ? 0 : 1 }
}

/// Shared pieces of the commands in `Sources/coral`.
public enum CommandSupport {
    /// The home folder; every command fails without one.
    public static func homeURL(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        guard let home = environment["HOME"], !home.isEmpty else {
            throw CommandError("HOME is not set")
        }
        return URL(filePath: home)
    }

    public static func paths(
        home: URL, dataDirectory: String?
    ) -> CoralPaths {
        CoralPaths(
            home: home, dataDirectory: dataDirectory.map { URL(filePath: $0) })
    }

    /// The one missing-policy message (§1.7).
    public static func missingPolicy(at url: URL) -> CommandError {
        CommandError(
            "missing policy file \(DisplayText.clean(url.path(percentEncoded: false))): "
                + "run \"coral install\" first")
    }

    /// A policy from a file, or the missing-file error. Never a built-in default.
    public static func loadPolicy(at url: URL, home: String) throws -> Policy {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw missingPolicy(at: url)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            throw missingPolicy(at: url)
        } catch {
            throw CommandError(DisplayText.clean("\(error)"))
        }
        do {
            return try Policy(data: data, home: home)
        } catch {
            throw CommandError(DisplayText.clean(error.description))
        }
    }

    /// `host:port (signer) "name" "path"`, cleaned, for one saved connection.
    public static func who(_ rule: LuLuRule) -> String {
        DisplayText.connection(
            host: rule.host, port: rule.port, signer: rule.signer, name: rule.name, path: rule.path)
    }

    /// `ask` for a left entry, as the ledger stores it; `allow` and `block` stay themselves.
    public static func verdictWord(_ verdict: Verdict) -> String {
        verdict == .leave ? "ask" : verdict.rawValue
    }

    /// `telemetry=0.05,forbidden=0.05,expected=0.90,known=0.95`, or `-` without scores.
    public static func scoresText(_ scores: Scores?) -> String {
        guard let scores else { return "-" }
        return "telemetry=\(twoDecimals(scores.telemetry))"
            + ",forbidden=\(twoDecimals(scores.forbidden))"
            + ",expected=\(twoDecimals(scores.expected))"
            + ",known=\(twoDecimals(scores.known))"
    }

    /// Two decimals, as `%.2f`, without a locale's decimal separator.
    static func twoDecimals(_ value: Double) -> String {
        let cents = Int((value * 100).rounded())
        let sign = cents < 0 ? "-" : ""
        let amount = abs(cents)
        let fraction = amount % 100
        return "\(sign)\(amount / 100).\(fraction < 10 ? "0" : "")\(fraction)"
    }
}
