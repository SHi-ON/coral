import CoralCore
import Foundation

/// LuLu's saved rules, read from disk and never written.
public struct LuLuRulesFile: RulesSource {
    public static let path = "/Library/Objective-See/LuLu/rules.plist"

    private static let attempts = 5
    private let load: @Sendable () throws -> [UInt8]
    private let pause: @Sendable () -> Void

    public init(path: String = LuLuRulesFile.path) {
        self.init(
            load: { try Self.contents(of: path) },
            pause: { Thread.sleep(forTimeInterval: 0.25) })
    }

    init(load: @escaping @Sendable () throws -> [UInt8], pause: @escaping @Sendable () -> Void) {
        self.load = load
        self.pause = pause
    }

    /// LuLu may be replacing the file, so a failed read is tried again before it counts.
    public func rules() throws -> [LuLuRule] {
        for _ in 1..<Self.attempts {
            do { return try RulesArchive.parse(load()) } catch { pause() }
        }
        return try RulesArchive.parse(load())
    }

    /// Never reads more than the parser accepts, whatever the file's size.
    private static func contents(of path: String) throws -> [UInt8] {
        let file = try FileHandle(forReadingFrom: URL(filePath: path))
        defer { try? file.close() }
        let data = try file.read(upToCount: RulesArchive.largestFile + 1) ?? Data()
        return [UInt8](data)
    }
}
