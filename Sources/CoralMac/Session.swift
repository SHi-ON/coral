import AppKit
import CoralCore
import CoreGraphics
import Foundation

/// The screen session, read from the current session dictionary. A missing dictionary, no local
/// console, a main display that is not online or is asleep, or an unreadable value all mean
/// `locked`. macOS puts the lock
/// key into the dictionary only while the screen is locked, so its absence means unlocked.
public struct SystemSessionState: SessionState {
    /// The undocumented lock key; read only in `status(dictionary:mainDisplayOnline:)`.
    static let screenIsLockedKey = "CGSSessionScreenIsLocked"

    public init() {}

    public func status() -> SessionStatus {
        let display = CGMainDisplayID()
        return Self.status(
            dictionary: CGSessionCopyCurrentDictionary() as? [String: Any],
            mainDisplayOnline: CGDisplayIsOnline(display) != 0,
            mainDisplayAsleep: CGDisplayIsAsleep(display) != 0)
    }

    /// A sleeping display stays online, so the two are asked apart.
    static func status(
        dictionary: [String: Any]?, mainDisplayOnline: Bool, mainDisplayAsleep: Bool
    ) -> SessionStatus {
        guard mainDisplayOnline, !mainDisplayAsleep, let dictionary else { return .locked }
        guard flag(dictionary[String(kCGSessionOnConsoleKey)]) == true else { return .locked }
        guard let lockValue = dictionary[screenIsLockedKey] else { return .usable }
        return flag(lockValue) == false ? .usable : .locked
    }

    private static func flag(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        if let bool = value as? Bool { return bool }
        return nil
    }
}

/// Reports usable/locked changes to the listener. System hints only wake a re-read of the source;
/// the source decides, so a hint that changes nothing reports nothing. The listener still polls
/// `status()` as a fallback. Nothing here watches LuLu, and nothing polls.
public final class SessionWatcher: NSObject, @unchecked Sendable {
    private struct State {
        var last: SessionStatus?
        var started = false
        var tokens: [NSObjectProtocol] = []
    }

    private let source: any SessionState
    private let onChange: @Sendable (SessionStatus) -> Void
    private let lock = NSLock()
    private var state = State()

    public init(source: any SessionState, onChange: @escaping @Sendable (SessionStatus) -> Void) {
        self.source = source
        self.onChange = onChange
        super.init()
    }

    deinit { stop() }

    /// Registers the hints and reports the current status once.
    public func start() {
        lock.lock()
        guard !state.started else {
            lock.unlock()
            return
        }
        state.started = true
        lock.unlock()

        let workspace = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.didWakeNotification,
        ]
        let tokens = names.map { name in
            workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.refresh()
            }
        }
        lock.lock()
        state.tokens = tokens
        lock.unlock()

        let distributed = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            distributed.addObserver(
                self, selector: #selector(screenLockHint), name: Notification.Name(name),
                object: nil, suspensionBehavior: .deliverImmediately)
        }
        refresh()
    }

    public func stop() {
        lock.lock()
        let tokens = state.tokens
        state.tokens = []
        state.started = false
        lock.unlock()
        let workspace = NSWorkspace.shared.notificationCenter
        for token in tokens { workspace.removeObserver(token) }
        DistributedNotificationCenter.default().removeObserver(self)
    }

    /// Re-reads the source and reports the status if it changed since the last report.
    func refresh() {
        let status = source.status()
        lock.lock()
        guard state.started, state.last != status else {
            lock.unlock()
            return
        }
        state.last = status
        lock.unlock()
        onChange(status)
    }

    @objc private func screenLockHint() {
        refresh()
    }
}
