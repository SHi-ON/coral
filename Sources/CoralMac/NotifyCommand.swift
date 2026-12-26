import CoralCore
import Foundation

/// `coral notify on|status` (§8.2). Only `on` asks for authorization, and only the app may;
/// `status` never prompts.
public enum NotifyCommand {
    /// The answer after asking, or the refusal from outside the app bundle. The waiting bound
    /// (120 s) is the notifier's.
    public static func on(notifier: any Notifier) async throws -> CommandOutput {
        let granted: Bool
        do {
            granted = try await notifier.requestAuthorization()
        } catch let error as NotificationError {
            throw CommandError(error.description)
        } catch {
            throw CommandError(DisplayText.clean("\(error)"))
        }
        return CommandOutput(
            lines: ["notifications: \(granted ? "authorized" : "denied")"])
    }

    /// Reports the authorization state without asking for it.
    public static func status(notifier: any Notifier) async -> CommandOutput {
        CommandOutput(lines: ["notifications: \(word(await notifier.status()))"])
    }

    /// From a terminal: the app asks or looks, and `on` waits longer than the app's own 120 s
    /// for the owner's answer.
    public static func fromTerminal(relay: AppRelay, asking: Bool) async throws -> CommandOutput {
        CommandOutput(
            lines: try await relay.ask(
                ["notify", asking ? "on" : "status"], timeout: .seconds(asking ? 150 : 20)))
    }

    /// The app's authorization for `status` and `doctor`: `unavailable` when it cannot be asked.
    public static func appStatus(relay: AppRelay) async -> NotificationStatus {
        guard let lines = try? await relay.ask(["notify", "status"], timeout: .seconds(20)) else {
            return .unavailable
        }
        return [NotificationStatus.notDetermined, .denied, .authorized].first {
            lines == ["notifications: \(word($0))"]
        } ?? .unavailable
    }

    static func word(_ status: NotificationStatus) -> String {
        switch status {
        case .notDetermined: "not determined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .unavailable: "not available outside Coral.app"
        }
    }
}
