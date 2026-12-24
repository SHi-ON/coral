import CoralCore
import CoralTestSupport
import Foundation
import Testing

@testable import CoralMac

@Suite struct RulesArchiveTests {
    static func fixtureURL() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Tests/Fixtures/rules.plist")
    }

    static func fixtureBytes() throws -> [UInt8] {
        [UInt8](try Data(contentsOf: fixtureURL()))
    }

    @Test("C13.16 a torn read is retried and then succeeds")
    func tornThenWhole() throws {
        let whole = try Self.fixtureBytes()
        let loads = Locked(0)
        let pauses = Locked(0)
        let source = LuLuRulesFile(
            load: {
                let count = loads.update {
                    $0 += 1
                    return $0
                }
                return count == 1 ? Array(whole.prefix(whole.count / 2)) : whole
            },
            pause: {
                _ = pauses.update {
                    $0 += 1
                    return $0
                }
            })
        #expect(try source.rules().count == 6)
        #expect(loads.value == 2 && pauses.value == 1)
    }

    @Test("C13.16 five torn reads fail with five loads and four pauses")
    func alwaysTorn() throws {
        let whole = try Self.fixtureBytes()
        let loads = Locked(0)
        let pauses = Locked(0)
        let source = LuLuRulesFile(
            load: {
                _ = loads.update {
                    $0 += 1
                    return $0
                }
                return Array(whole.prefix(whole.count / 2))
            },
            pause: {
                _ = pauses.update {
                    $0 += 1
                    return $0
                }
            })
        #expect(throws: ArchiveError.self) { _ = try source.rules() }
        #expect(loads.value == 5 && pauses.value == 4)
    }

    @Test("an oversized file is refused as too large, however often it is read")
    func oversized() {
        let loads = Locked(0)
        let source = LuLuRulesFile(
            load: {
                _ = loads.update {
                    $0 += 1
                    return $0
                }
                return [UInt8](repeating: 0, count: RulesArchive.largestFile + 1)
            },
            pause: {})
        #expect(throws: ArchiveError.tooLarge) { _ = try source.rules() }
        #expect(loads.value == 5)
    }

    @Test("the real file path reads the fixture archive")
    func filePath() throws {
        let folder = try TemporaryFolder()
        let url = folder.url.appending(path: "rules.plist")
        try Data(Self.fixtureBytes()).write(to: url)
        #expect(try LuLuRulesFile(path: url.path()).rules().count == 6)
    }
}
