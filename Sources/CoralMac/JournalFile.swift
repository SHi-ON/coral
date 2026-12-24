import CoralCore
import Foundation

/// The journal file cannot be trusted. Coral stays stopped until the owner has looked and removed it.
public struct JournalDamaged: Error, Hashable, Sendable, CustomStringConvertible {
    public var path: String

    public var description: String { "the press journal is damaged: \(path)" }
}

/// `press-journal.json` and `listen-stopped.json`.
///
/// The journal is `{"check":"<fingerprint of the state>","state":…}` and only that exact form is read, so a
/// cut or changed byte anywhere is noticed, also where the rest is still valid JSON.
public struct JournalFile: Journal {
    private static let opening = Array(#"{"check":""#.utf8)
    private static let middle = Array(#"","state":"#.utf8)
    private static let closing = UInt8(ascii: "}")

    private let journal, stop: URL

    public init(paths: CoralPaths) {
        journal = paths.journal
        stop = paths.stopFile
    }

    public func load() throws -> JournalState {
        guard let data = try PrivateFile.read(journal) else { return JournalState() }
        var rest = data[...]
        let damaged = JournalDamaged(path: journal.path)
        guard rest.starts(with: Self.opening) else { throw damaged }
        rest = rest.dropFirst(Self.opening.count)
        let check = rest.prefix(16)
        rest = rest.dropFirst(16)
        guard rest.starts(with: Self.middle), rest.last == Self.closing else { throw damaged }
        let body = rest.dropFirst(Self.middle.count).dropLast()
        guard check.elementsEqual(Fingerprint.of(bytes: body).utf8),
            let state = try? JSONDecoder().decode(JournalState.self, from: body)
        else { throw damaged }
        return state
    }

    public func save(_ state: JournalState) throws {
        let body = try JSONEncoder().encode(state)
        var data = Data(Self.opening)
        data.append(contentsOf: Fingerprint.of(bytes: body).utf8)
        data.append(contentsOf: Self.middle)
        data.append(body)
        data.append(Self.closing)
        try PrivateFile.write(data, to: journal)
    }

    /// A file that cannot be read or decoded throws; the caller counts that as stopped.
    public func stopRecord() throws -> StopRecord? {
        try PrivateFile.read(stop).map { try JSONDecoder().decode(StopRecord.self, from: $0) }
    }

    public func saveStop(_ record: StopRecord) throws {
        try PrivateFile.write(JSONEncoder().encode(record), to: stop)
    }

    public func removeStop() throws {
        try PrivateFile.remove(stop)
    }
}
