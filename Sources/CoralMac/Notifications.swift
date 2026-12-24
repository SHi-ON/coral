import CoralCore
import Foundation
import Synchronization
import UserNotifications

public struct NotificationError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }

    static let outsideAppBundle = NotificationError("notifications can only be allowed from inside Coral.app")
    static let timedOut = NotificationError("a notification call timed out")
}

/// What the notification center answered, before it becomes a `NotificationStatus`.
enum CenterAuthorization: Sendable {
    case notDetermined, denied, authorized, provisional, other
}

/// The part of `UNUserNotificationCenter` Coral uses. It is only touched from inside the app bundle.
protocol NotificationCenterDriving: Sendable {
    var insideAppBundle: Bool { get }
    func authorization() async -> CenterAuthorization
    func requestAuthorization() async throws -> Bool
    func submit(title: String, body: String) async throws
}

struct SystemNotificationCenter: NotificationCenterDriving {
    var insideAppBundle: Bool { Self.insideAppBundle() }

    func authorization() async -> CenterAuthorization {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized: .authorized
        case .provisional: .provisional
        default: .other
        }
    }

    func requestAuthorization() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    func submit(title: String, body: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }

    /// The listener job runs the binary from the bundle; a command may reach it through a link.
    static func insideAppBundle() -> Bool {
        if Bundle.main.bundleIdentifier == "com.shi-on.coral" { return true }
        guard let executable = Bundle.main.executableURL else { return false }
        return executable.resolvingSymlinksInPath().path(percentEncoded: false).contains(".app/")
    }
}

/// Posts notices with `UNUserNotificationCenter`. Never asks for authorization: only
/// `requestAuthorization()` does, for the explicit `notify on` command. Posting waits at most
/// `postTimeout`; the caller decides what each notice means and sends it at most once.
@MainActor
public final class SystemNotifier: Notifier {
    private let center: any NotificationCenterDriving
    private let clock: any MonotonicClock
    private let postTimeout: Duration
    private let authorizationTimeout: Duration

    public convenience init() {
        self.init(
            center: SystemNotificationCenter(), clock: SystemMonotonicClock(),
            postTimeout: .seconds(5), authorizationTimeout: .seconds(120))
    }

    init(
        center: any NotificationCenterDriving, clock: any MonotonicClock,
        postTimeout: Duration, authorizationTimeout: Duration
    ) {
        self.center = center
        self.clock = clock
        self.postTimeout = postTimeout
        self.authorizationTimeout = authorizationTimeout
    }

    public func status() async -> NotificationStatus {
        guard center.insideAppBundle else { return .unavailable }
        return switch await center.authorization() {
        case .notDetermined: .notDetermined
        case .denied: .denied
        case .authorized, .provisional: .authorized
        case .other: .unavailable
        }
    }

    /// Only for `notify on`.
    public func requestAuthorization() async throws -> Bool {
        guard center.insideAppBundle else { throw NotificationError.outsideAppBundle }
        let center = center
        return try await bounded(clock: clock, timeout: authorizationTimeout) {
            try await center.requestAuthorization()
        }
    }

    /// Never asks. Outside the bundle or without authorization nothing is submitted.
    public func post(_ notice: Notice) async throws {
        guard center.insideAppBundle else { return }
        let allowed: Bool =
            switch await center.authorization() {
            case .authorized, .provisional: true
            default: false
            }
        guard allowed else { return }
        let text = Self.text(for: notice)
        let center = center
        try await bounded(clock: clock, timeout: postTimeout) {
            try await center.submit(title: text.title, body: text.body)
        }
    }

    static func text(for notice: Notice) -> (title: String, body: String) {
        let title: String
        let body: String
        switch notice {
        case .permissionLost:
            title = "Coral cannot press LuLu alerts"
            body = "Nothing is being pressed. Run `coral permission` to grant access to LuLu."
        case .stopped(let reason):
            title = "Coral stopped acting"
            body = "\(reason) Run `coral listen on` to start again."
        case .judgeUnreachable(let text):
            title = "Coral cannot reach the judge"
            body =
                text.isEmpty
                ? "The judge has been unreachable for 10 minutes. Run `coral doctor`."
                : "\(text) Run `coral doctor`."
        case .luluRestarted(let rules):
            title = "LuLu restarted"
            body =
                rules.isEmpty
                ? "LuLu restarted. No new allow rules for any host."
                : "New allow rules for any host: \(rules.map(\.host).joined(separator: ", "))."
        case .policyRefused(let problem):
            title = "Coral refused the policy"
            body = "\(problem) Nothing is pressed until the policy loads."
        }
        return (DisplayText.clean(title, limit: 60), DisplayText.clean(body, limit: 240))
    }
}

/// Runs `work` and gives up waiting after `timeout` on `clock`. The work keeps running abandoned
/// until it answers or is cancelled; its late answer is dropped.
private func bounded<T: Sendable>(
    clock: any MonotonicClock, timeout: Duration, _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let deadline = clock.now.advanced(by: timeout)
    return try await withCheckedThrowingContinuation { continuation in
        let box = BoundedBox(continuation)
        let workTask = Task {
            do {
                box.finish(.success(try await work()))
            } catch {
                box.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await clock.sleep(until: deadline)
            if box.finish(.failure(NotificationError.timedOut)) {
                workTask.cancel()
            }
        }
        box.setTimer(timer)
    }
}

private final class BoundedBox<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var timer: Task<Void, Never>?
    }

    private let state: Mutex<State>

    init(_ continuation: CheckedContinuation<T, Error>) {
        state = Mutex(State(continuation: continuation))
    }

    @discardableResult
    func finish(_ result: Result<T, any Error>) -> Bool {
        let taken = state.withLock { state -> (CheckedContinuation<T, Error>?, Task<Void, Never>?) in
            let taken = (state.continuation, state.timer)
            state.continuation = nil
            state.timer = nil
            return taken
        }
        guard let continuation = taken.0 else { return false }
        continuation.resume(with: result)
        taken.1?.cancel()
        return true
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let done = state.withLock { state -> Bool in
            if state.continuation == nil { return true }
            state.timer = timer
            return false
        }
        if done { timer.cancel() }
    }
}
