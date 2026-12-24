import ArgumentParser
import CoralMac
import Foundation

/// `coral listen` with no subcommand: run the listener. The background job starts it this way.
///
/// One listener runs through the flock (a second waits; if the lock file cannot be opened,
/// exit). SIGTERM finishes an outstanding press confirmation attempt, writes nothing else,
/// and ends the judge gateway.
struct ListenRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "listen",
        abstract: "Run the listener that answers LuLu alerts.")

    @Option(name: .customLong("data-dir"), help: "Data folder instead of the default.")
    var dataDir: String?

    func run() async throws {
        let home = try CoralCommandSupport.homeURL()
        let paths = CommandSupport.paths(home: home, dataDirectory: dataDir)
        guard let lock = ListenLock.acquire(paths.lock) else {
            FileHandle.standardError.write(Data("cannot open the listener lock file; exiting\n".utf8))
            throw ExitCode(1)
        }
        defer { lock.release() }
        let listener = try await Listener.live(paths: paths, home: home.path)
        let sessionState = SystemSessionState()
        let watcher = SessionWatcher(
            source: sessionState,
            onChange: { status in Task { await listener.sessionChanged(status) } })
        await listener.attachWatcher(watcher)
        // The watchdog runs on its own thread beside the listener. Ending the children
        // goes through the listener, whose terminate ends the judge gateway (its input
        // closes, and the gateway's process-group teardown kills the group).
        let monotonic = SystemMonotonicClock()
        let wall = SystemWallClock()
        let watchdog = Watchdog(
            progress: { listener.progress },
            locked: { sessionState.status() != .usable },
            checkThreads: { listener.checkThreadCounts },
            now: { monotonic.now },
            recordExit: { exit in
                try? WatchdogStatus.record(
                    exit, at: paths.status,
                    pid: ProcessInfo.processInfo.processIdentifier,
                    time: Int(wall.now.timeIntervalSince1970))
            },
            endChildren: {
                let done = DispatchSemaphore(value: 0)
                Task {
                    await listener.terminate()
                    done.signal()
                }
                _ = done.wait(timeout: .now() + 3)
            })
        watchdog.start()
        defer { watchdog.stop() }
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGTERM, SIG_IGN)
        termination.setEventHandler {
            watchdog.stop()
            Task { await listener.terminate() }
        }
        termination.resume()
        defer { termination.cancel() }
        await listener.run()
    }
}
