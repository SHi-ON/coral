import CoralCore
import Darwin
import Foundation

/// Coral's own files: readable only by the user, and flushed to the disk before a call returns.
public enum PrivateFile {
    /// Readers see the old or the new content, never a part.
    public static func write(_ data: Data, to url: URL) throws {
        try makeFolder(for: url)
        let temporary = url.deletingLastPathComponent()
            .appending(path: ".\(url.lastPathComponent).\(UUID().uuidString)")
        let file = try open(temporary, O_WRONLY | O_CREAT | O_EXCL)
        do {
            defer { close(file) }
            try writeAll(data, to: file)
            try flush(file)
            guard rename(temporary.path, url.path) == 0 else { throw failure() }
        } catch {
            unlink(temporary.path)
            throw error
        }
        try flushFolder(of: url)
    }

    /// A new file only its user can read, or false if something is already there. A file that
    /// could not be written completely is removed.
    static func create(_ data: Data, at url: URL) throws -> Bool {
        let file = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard file >= 0 else {
            if errno == EEXIST { return false }
            throw failure()
        }
        defer { close(file) }
        do {
            try writeAll(data, to: file)
            try flush(file)
        } catch {
            unlink(url.path)
            throw error
        }
        return true
    }

    /// Removing a file that does not exist succeeds.
    public static func remove(_ url: URL) throws {
        if unlink(url.path) != 0 {
            if errno == ENOENT { return }
            throw failure()
        }
        try flushFolder(of: url)
    }

    /// nil only if there is no such file.
    public static func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// The policy file: nil only if there is none. It is read inside a press transaction, so anything
    /// that could block or never end is refused: it must be a regular file below `policyLimit` bytes.
    public static func readPolicy(_ url: URL) throws -> Data? {
        let file = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return nil }
            throw failure()
        }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0 else { throw failure() }
        guard status.st_mode & S_IFMT == S_IFREG else { throw PolicyUnreadable.notRegular }
        guard status.st_size < policyLimit else { throw PolicyUnreadable.tooLarge }
        // One byte more than its size shows a file that grew meanwhile.
        var data = Data(count: Int(status.st_size) + 1)
        var length = 0
        while length < data.count {
            let count = data.withUnsafeMutableBytes {
                Darwin.read(file, $0.baseAddress! + length, $0.count - length)
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw failure()
            }
            length += count
        }
        guard length <= Int(status.st_size) else { throw PolicyUnreadable.changing }
        data.count = length
        return data
    }

    private static let policyLimit = 1 << 20

    private enum PolicyUnreadable: Error, CustomStringConvertible {
        case notRegular, tooLarge, changing

        var description: String {
            switch self {
            case .notRegular: "the policy file is not a regular file"
            case .tooLarge: "the policy file is 1 MiB or larger"
            case .changing: "the policy file grew while it was read"
            }
        }
    }

    static func makeFolder(for url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    static func open(_ url: URL, _ flags: Int32) throws -> Int32 {
        let file = Darwin.open(url.path, flags | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw failure() }
        return file
    }

    static func writeAll(_ data: Data, to file: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var rest = bytes[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw failure()
                }
                rest = rest.dropFirst(count)
            }
        }
    }

    /// `F_FULLFSYNC` also empties the drive's cache; not every file system has it.
    static func flush(_ file: Int32) throws {
        guard fcntl(file, F_FULLFSYNC) != 0 else { return }
        guard fsync(file) == 0 else { throw failure() }
    }

    static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func flushFolder(of url: URL) throws {
        let folder = try open(url.deletingLastPathComponent(), O_RDONLY)
        defer { close(folder) }
        try flush(folder)
    }
}

/// A private log of lines. A line that would pass `limit` starts a new file; one old file, `name.1`, stays.
public struct RotatingFile: Sendable {
    public let url: URL
    public let limit: Int

    public init(url: URL, limit: Int = 5 * 1024 * 1024) {
        self.url = url
        self.limit = limit
    }

    public var oldURL: URL { url.appendingPathExtension("1") }

    /// `line` has no newline. A line cut off by an earlier crash is ended first.
    public func append(_ line: Data) throws {
        try PrivateFile.makeFolder(for: url)
        var status = stat()
        if stat(url.path, &status) == 0, status.st_size > 0, Int(status.st_size) + line.count + 1 > limit {
            guard rename(url.path, oldURL.path) == 0 else { throw PrivateFile.failure() }
        }
        let file = try PrivateFile.open(url, O_RDWR | O_APPEND | O_CREAT)
        defer { close(file) }
        guard fstat(file, &status) == 0 else { throw PrivateFile.failure() }
        var data = Data(capacity: line.count + 2)
        var last: UInt8 = 0
        if status.st_size > 0, pread(file, &last, 1, status.st_size - 1) == 1, last != UInt8(ascii: "\n") {
            data.append(UInt8(ascii: "\n"))
        }
        data.append(line)
        data.append(UInt8(ascii: "\n"))
        try PrivateFile.writeAll(data, to: file)
        try PrivateFile.flush(file)
    }
}

extension LeftReason {
    /// For records and `status`. May contain text from strangers.
    public var text: String {
        switch self {
        case .decided(let reason): reason
        case .switchedOff: "Coral is switched off"
        case .noEndpoint: "the alert shows neither a name nor an address"
        case .ownerRule(let reason): reason
        case .processChanged: "another process now has this process id"
        case .unclearTwin: "which of two identical alerts was pressed is unclear"
        }
    }
}

/// One line of `listen-log.jsonl`. Text from alerts is cleaned when the record is made.
public struct LogRecord: Hashable, Sendable, Codable {
    public enum Verdict: String, Hashable, Sendable, Codable {
        case allow, block, left, closed, unconfirmed, notice
        case confirmationMismatch = "confirmation_mismatch"
        case closedBeforeAnswered = "closed_before_answered"
    }

    public enum Source: String, Hashable, Sendable, Codable {
        case policy, owner, judge, fallback, listener
        case programEnded = "program_ended"

        public init(_ source: CoralCore.Source) {
            switch source {
            case .policy: self = .policy
            case .owner: self = .owner
            case .judge: self = .judge
            case .fallback: self = .fallback
            case .programEnded: self = .programEnded
            }
        }
    }

    public struct Timings: Hashable, Sendable, Codable {
        public var total, verify, decide, judge, press: Int?

        enum CodingKeys: String, CodingKey {
            case total = "total_ms"
            case verify = "verify_ms"
            case decide = "decide_ms"
            case judge = "judge_ms"
            case press = "press_ms"
        }

        public init(
            total: Int? = nil, verify: Int? = nil, decide: Int? = nil, judge: Int? = nil, press: Int? = nil
        ) {
            self.total = total
            self.verify = verify
            self.decide = decide
            self.judge = judge
            self.press = press
        }
    }

    /// Unix seconds.
    public var ts: Int
    /// Local time.
    public var time: String
    public var version: String
    public var verdict: Verdict
    public var source: Source
    public var reason: String
    public var program, name, host, ip: String?
    public var port: UInt16?
    public var pid: Int32?
    public var ruleUUID, savedRuleUUID: String?
    public var ledgerID: Int64?
    public var duration, expires: String?
    public var scores: Scores?
    public var timings: Timings?

    enum CodingKeys: String, CodingKey {
        case ts, time, version, verdict, source, reason, program, name, host, ip, port, pid, duration, expires
        case scores, timings
        case ruleUUID = "rule_uuid"
        case savedRuleUUID = "saved_rule_uuid"
        case ledgerID = "ledger_id"
    }

    /// A line about Coral itself.
    public init(notice reason: String, at date: Date) {
        self.init(verdict: .notice, source: .listener, reason: reason, at: date)
    }

    public init(_ record: AlertRecord, at date: Date, timings: Timings? = nil) {
        let decision = record.decision
        let verdict: Verdict
        var reason = decision?.reason ?? ""
        // Only an ended program's alert is pressed without a decision.
        var unsettled: Source { decision.map { Source($0.source) } ?? .programEnded }
        var source = decision.map { Source($0.source) } ?? .listener
        switch record.outcome {
        case .pressed(let action):
            verdict = action == .allow ? .allow : .block
        case .wouldPress(let action):
            // Never `allow` or `block`: nothing was pressed.
            verdict = .left
            reason = "switched off, would \(action.rawValue): \(reason)"
        case .left(let why):
            verdict = .left
            reason = why.text
        case .closedEnded:
            verdict = .closed
            source = .programEnded
            reason = "the program has ended"
        case .unconfirmed(let why):
            verdict = .unconfirmed
            source = unsettled
            reason = why
        case .conflict(let why):
            verdict = .confirmationMismatch
            source = unsettled
            reason = why
        case .closedBeforeAnswered:
            verdict = .closedBeforeAnswered
            source = .listener
            reason = "the window closed before Coral answered"
        }
        self.init(verdict: verdict, source: source, reason: reason, at: date)
        let snapshot = record.snapshot
        program = (record.program?.path ?? snapshot?.path).map { DisplayText.clean($0) }
        name = DisplayText.clean(record.name)
        host = DisplayText.clean(snapshot?.endpoint.shown ?? record.endpoint)
        ip = snapshot?.endpoint.address.map { DisplayText.clean($0) }
        port = snapshot?.endpoint.port
        pid = snapshot?.pid
        ruleUUID = record.causedRuleID
        savedRuleUUID = record.savedRuleID
        ledgerID = record.ledgerID
        scores = decision?.scores
        self.timings = timings
        // Also for what was not pressed while switched off, to compare with another version.
        let chosen =
            switch record.outcome {
            case .pressed, .wouldPress: decision
            default: nil as Decision?
            }
        if let decision = chosen {
            switch decision.duration {
            case .always: duration = "always"
            case .once: duration = "once"
            case .hours(let hours):
                duration = "expires in \(hours) hours"
                expires = DisplayText.time(date.addingTimeInterval(Double(hours) * 3600))
            }
        }
    }

    private init(verdict: Verdict, source: Source, reason: String, at date: Date) {
        ts = Int(date.timeIntervalSince1970)
        time = DisplayText.time(date)
        version = CoralVersion.current
        self.verdict = verdict
        self.source = source
        self.reason = DisplayText.clean(reason)
    }
}

/// `listen-log.jsonl`.
public struct DecisionLog: Sendable {
    public let file: RotatingFile

    public init(url: URL, limit: Int = 5 * 1024 * 1024) {
        file = RotatingFile(url: url, limit: limit)
    }

    public func append(_ record: LogRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try file.append(encoder.encode(record))
    }
}

/// The content of `listen-status.json`. Times are Unix seconds.
public struct ListenStatus: Hashable, Sendable, Codable {
    public enum Permission: String, Hashable, Sendable, Codable {
        case granted, missing, unknown
    }

    public struct OpenAlert: Hashable, Sendable, Codable {
        public var host, program: String
        public var since: Int
        public var reason: String

        public init(host: String, program: String, since: Int, reason: String) {
            self.host = DisplayText.clean(host)
            self.program = DisplayText.clean(program)
            self.since = since
            self.reason = DisplayText.clean(reason)
        }
    }

    public var pid: Int32
    public var ts: Int
    public var permission: Permission
    public var permissionLostSince, screenLockedSince, judgeDownSince: Int?
    public var judgeError: String?
    public private(set) var lastAnswerMilliseconds, slowestAnswerMilliseconds: Int?
    public var watchdogLastReason: String?
    public var watchdogLastTime: Int?
    public var openAlerts: [OpenAlert]

    enum CodingKeys: String, CodingKey {
        case pid, ts, permission
        case permissionLostSince = "permission_lost_since"
        case screenLockedSince = "screen_locked_since"
        case judgeDownSince = "judge_down_since"
        case judgeError = "judge_error"
        case lastAnswerMilliseconds = "last_answer_ms"
        case slowestAnswerMilliseconds = "slowest_answer_ms"
        case watchdogLastReason = "watchdog_last_reason"
        case watchdogLastTime = "watchdog_last_ts"
        case openAlerts = "open_alerts"
    }

    public init(pid: Int32, ts: Int, permission: Permission = .unknown, openAlerts: [OpenAlert] = []) {
        self.pid = pid
        self.ts = ts
        self.permission = permission
        self.openAlerts = openAlerts
    }

    public mutating func answered(afterMilliseconds milliseconds: Int) {
        lastAnswerMilliseconds = milliseconds
        slowestAnswerMilliseconds = max(milliseconds, slowestAnswerMilliseconds ?? 0)
    }

    /// Four reports were missed; a stale report is never shown as fine.
    public func isStale(at date: Date) -> Bool {
        Int(date.timeIntervalSince1970) - ts > 120
    }

    public func save(to url: URL) throws {
        try PrivateFile.write(JSONEncoder().encode(self), to: url)
    }

    /// nil if no listener has written one.
    public static func load(from url: URL) throws -> ListenStatus? {
        try PrivateFile.read(url).map { try JSONDecoder().decode(ListenStatus.self, from: $0) }
    }
}
