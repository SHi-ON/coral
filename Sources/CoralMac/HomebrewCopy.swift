import Foundation

/// A `coral` that Homebrew installed: its binary lies in a keg, `<prefix>/Cellar/coral/<version>/bin`,
/// under any prefix.
public struct HomebrewCopy: Equatable, Sendable {
    /// What to run it by: the `opt` link, which outlives upgrades, else the binary in the keg.
    public let executable: URL
    public let version: String

    /// Nil unless `executable`, followed through every link, is Coral's binary in a keg.
    public init?(executable: URL) {
        guard let keg = Self.keg(of: executable) else { return nil }
        let opt = keg.prefix.appending(path: "opt/coral/bin/coral")
        if let current = Self.keg(of: opt) {
            self.executable = opt
            version = current.version
        } else {
            self.executable = executable.resolvingSymlinksInPath()
            version = keg.version
        }
    }

    /// The Homebrew copy of this user: on `PATH`, under `HOMEBREW_PREFIX` or under `prefixes`.
    public static func find(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        prefixes: [String] = ["/opt/homebrew"]
    ) -> HomebrewCopy? {
        var candidates = (environment["PATH"] ?? "").split(separator: ":").map { "\($0)/coral" }
        let known = [environment["HOMEBREW_PREFIX"]].compactMap { $0 } + prefixes
        candidates += known.map { "\($0)/opt/coral/bin/coral" }
        return candidates.lazy.compactMap { HomebrewCopy(executable: URL(filePath: $0)) }.first
    }

    private static func keg(of executable: URL) -> (prefix: URL, version: String)? {
        let file = executable.resolvingSymlinksInPath()
        let parts = file.pathComponents
        let count = parts.count
        guard count >= 6, parts[count - 1] == "coral", parts[count - 2] == "bin",
            parts[count - 4] == "coral", parts[count - 5] == "Cellar",
            FileManager.default.isExecutableFile(atPath: file.path(percentEncoded: false))
        else { return nil }
        var prefix = file
        for _ in 0..<5 { prefix.deleteLastPathComponent() }
        // A rebuilt formula's keg is `<version>_<revision>`.
        return (prefix, String(parts[count - 3].prefix { $0 != "_" }))
    }
}
