import CoralCore
import CoralMac
import CoralTestSupport
import Darwin
import Foundation
import Testing

private func spawnSleep() throws -> Process {
    let child = Process()
    child.executableURL = URL(filePath: "/bin/sleep")
    child.arguments = ["3600"]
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
    defer {
        child.terminate()
        child.waitUntilExit()
    }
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

    // Spawned without `Process`, which reaps its child on its own as soon as it ends. Only
    // this test waits for this one, so it stays a zombie until the `waitpid` below.
    var pid: pid_t = 0
    var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("3600"), nil]
    defer {
        for argument in arguments { free(argument) }
    }
    try #require(posix_spawn(&pid, "/bin/sleep", nil, nil, &arguments, nil) == 0)
    var reaped = false
    defer {
        if !reaped {
            kill(pid, SIGKILL)
            waitpid(pid, nil, 0)
        }
    }
    #expect(!table.hasExited(pid: pid))
    // SIGKILL: a spawned child inherits the spawning thread's signal mask, which may hold back
    // SIGTERM.
    try #require(kill(pid, SIGKILL) == 0)
    // Returns once the child has ended, and leaves it unreaped.
    var ended = siginfo_t()
    try #require(waitid(P_PID, id_t(pid), &ended, WEXITED | WNOWAIT) == 0)
    // A zombie has no path any more, and still has not exited.
    #expect(table.path(pid: pid) == nil)
    #expect(!table.hasExited(pid: pid))
    try #require(waitpid(pid, nil, 0) == pid)
    reaped = true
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
