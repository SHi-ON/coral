import CoralCore
import CoralMac
import CoralTestSupport
import Foundation
import Testing

@Suite struct JournalFileTests {
    private let folder: TemporaryFolder
    private let paths: CoralPaths
    private let file: JournalFile

    init() throws {
        folder = try TemporaryFolder()
        paths = CoralPaths(home: folder.url, dataDirectory: folder.url.appending(path: "data"))
        file = JournalFile(paths: paths)
    }

    private static let state: JournalState = {
        let lulu = ProcessIdentity(pid: 500, startSeconds: 1_700_000_000, startMicroseconds: 42)
        let endpoint = Endpoint(shown: "example.com", address: "192.0.2.1", port: 443, transport: "TCP")
        return JournalState(
            intent: PressIntent(
                operation: "op-1", lulu: lulu, fingerprint: "0123456789abcdef", program: nil,
                path: "/opt/tool", endpoint: endpoint, action: .block, duration: .once,
                time: Date(timeIntervalSince1970: 1_800_000_000.25), ruleIDsBefore: ["rule-1"]),
            watches: [
                Watch(
                    operation: "op-0", path: "/opt/old", ruleIDsBefore: [],
                    until: Date(timeIntervalSince1970: 1_800_000_120))
            ],
            pressed: [PressedMark(lulu: lulu, fingerprint: "0123456789abcdef")])
    }()

    @Test func missingMeansNone() throws {
        #expect(try file.load() == JournalState())
        #expect(try file.stopRecord() == nil)
    }

    @Test("P49: written privately, replaced whole, nothing left beside it")
    func privateRoundTrip() throws {
        try file.save(JournalState())
        try file.save(Self.state)
        #expect(try file.load() == Self.state)
        let manager = FileManager.default
        let permissions = try manager.attributesOfItem(atPath: paths.journal.path)[.posixPermissions]
        #expect(permissions as? Int == 0o600)
        #expect(try manager.contentsOfDirectory(atPath: paths.data.path) == ["press-journal.json"])
    }

    @Test("P23: cut off at any byte means damaged")
    func cutOff() throws {
        try file.save(Self.state)
        let whole = try Data(contentsOf: paths.journal)
        for length in 0..<whole.count {
            try whole.prefix(length).write(to: paths.journal)
            #expect(throws: JournalDamaged.self, "length \(length)") { try file.load() }
        }
    }

    @Test("P23: altered at any byte means damaged", arguments: [UInt8(0x01), 0x20])
    func altered(bit: UInt8) throws {
        try file.save(Self.state)
        let whole = try Data(contentsOf: paths.journal)
        for index in whole.indices {
            var data = whole
            data[index] ^= bit
            try data.write(to: paths.journal)
            #expect(throws: JournalDamaged.self, "byte \(index)") { try file.load() }
        }
    }

    @Test func unreadableIsNotNone() throws {
        try FileManager.default.createDirectory(at: paths.journal, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try file.load() }
    }

    @Test func stopIsKeptUntilRemoved() throws {
        let record = StopRecord(reason: "conflict", at: Date(timeIntervalSince1970: 1_800_000_000), pid: 7)
        try file.saveStop(record)
        #expect(try JournalFile(paths: paths).stopRecord() == record)
        try file.removeStop()
        try file.removeStop()
        #expect(try file.stopRecord() == nil)
    }

    @Test func damagedStopIsNotNone() throws {
        try PrivateFile.write(Data("{".utf8), to: paths.stopFile)
        #expect(throws: (any Error).self) { try file.stopRecord() }
    }
}
