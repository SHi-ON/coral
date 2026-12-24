import CoralCore
import CoralMac
import CoralTestSupport
import Darwin
import Foundation
import Testing

private func spawnSleep() throws -> Process {
    let child = Process()
    child.executableURL = URL(filePath: "/bin/sleep")
    child.arguments = ["5"]
    try child.run()
    return child
}

@Test func systemTableReadsAChildProcess() throws {
    let table = SystemProcessTable()
    let me = table.identity(pid: getpid())
    #expect(me?.pid == getpid())
    #expect((me?.startSeconds ?? 0) > 0)

    let child = try spawnSleep()
    defer {
        child.terminate()
        child.waitUntilExit()
    }
    let pid = child.processIdentifier
    let identity = table.identity(pid: pid)
    #expect(identity?.pid == pid)
    #expect(identity?.startSeconds == table.identity(pid: pid)?.startSeconds)
    #expect(table.path(pid: pid) == "/bin/sleep")
    let abstime = table.startAbstime(pid: pid)
    #expect(abstime != nil)
    #expect((abstime ?? 0) > 0)
    #expect((abstime ?? UInt64.max) <= mach_absolute_time())
    // The child started after this test process.
    #expect((abstime ?? 0) > (table.startAbstime(pid: getpid()) ?? 0))
}

@Test func otherUsersProcessHasIdentityAndPathButNoAbstime() throws {
    let table = SystemProcessTable()
    #expect(table.identity(pid: 1)?.pid == 1)
    #expect(table.path(pid: 1) == "/sbin/launchd")
    if getuid() != 0 {
        #expect(table.startAbstime(pid: 1) == nil)
    }
}

@Test func deadProcessHasNoIdentityPathOrAbstime() throws {
    let table = SystemProcessTable()
    let child = try spawnSleep()
    child.terminate()
    child.waitUntilExit()
    let pid = child.processIdentifier
    #expect(table.identity(pid: pid) == nil)
    #expect(table.path(pid: pid) == nil)
    #expect(table.startAbstime(pid: pid) == nil)
}

@Test func onlyESRCHCountsAsExited() throws {
    let table = SystemProcessTable()
    #expect(!table.hasExited(pid: getpid()))
    #expect(!table.hasExited(pid: 1))

    let child = try spawnSleep()
    let pid = child.processIdentifier
    #expect(!table.hasExited(pid: pid))
    child.terminate()
    // Not waited for yet: running or zombie, both count as alive.
    #expect(!table.hasExited(pid: pid))
    child.waitUntilExit()
    #expect(table.hasExited(pid: pid))
}

@Test func badPidsAreSafe() {
    let table = SystemProcessTable()
    #expect(table.identity(pid: 0) == nil)
    #expect(table.identity(pid: -1) == nil)
    #expect(table.startAbstime(pid: 0) == nil)
    #expect(table.path(pid: -1) == nil)
    #expect(!table.hasExited(pid: 0))
    #expect(!table.hasExited(pid: -1))
}
