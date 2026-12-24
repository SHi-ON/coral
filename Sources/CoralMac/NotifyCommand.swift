import CoralCore
import Foundation

/// `coral notify on|status` (§8.2). Only `on` asks for authorization, and only from inside the app
/// bundle; `status` never prompts.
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

    static func word(_ status: NotificationStatus) -> String {
        switch status {
        case .notDetermined: "not determined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .unavailable: "not available outside Coral.app"
        }
    }
}
