import Foundation

/// Where Coral keeps its files.
public struct CoralPaths: Equatable, Sendable {
    public let policy: URL
    public let data: URL
    public let log: URL
    /// LuLu's rules. Read only.
    public let luluRules = URL(filePath: "/Library/Objective-See/LuLu/rules.plist")

    /// `dataDirectory` moves Coral's own folder and log there; the policy stays where it is.
    public init(home: URL, dataDirectory: URL? = nil) {
        policy = home.appending(path: ".config/coral/policy.toml")
        data = dataDirectory ?? home.appending(path: "Library/Application Support/Coral")
        log = (dataDirectory ?? home.appending(path: "Library/Logs/Coral")).appending(path: "listen.log")
    }

    public var database: URL { data.appending(path: "coral.db") }
    public var decisionLog: URL { data.appending(path: "listen-log.jsonl") }
    public var status: URL { data.appending(path: "listen-status.json") }
    public var stopFile: URL { data.appending(path: "listen-stopped.json") }
    public var journal: URL { data.appending(path: "press-journal.json") }
    public var lock: URL { data.appending(path: "listen.lock") }
}
