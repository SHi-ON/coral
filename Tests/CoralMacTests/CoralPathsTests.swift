import CoralMac
import CoralTestSupport
import Foundation
import Testing

@Test func dataDirectoryMovesDataAndLogButNotThePolicy() throws {
    let folder = try TemporaryFolder()
    let home = URL(filePath: "/Users/someone")
    let paths = CoralPaths(home: home, dataDirectory: folder.url)
    #expect(paths.database.deletingLastPathComponent().path() == folder.url.path() + "/")
    #expect(paths.log.path().hasPrefix(folder.url.path()))
    #expect(paths.policy == CoralPaths(home: home).policy)
}
