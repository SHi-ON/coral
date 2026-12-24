import Foundation
import ServiceManagement

/// The launchd plist sealed inside the bundle at `Contents/Library/LaunchAgents`.
/// It holds no per-user log path: launchd does not expand `~`, and the listener opens
/// and rotates its own files. `--data-dir` travels as a program argument instead.
public enum ListenerServicePlist {
    public static func dictionary(layout: InstallLayout) -> [String: Any] {
        [
            "Label": layout.serviceLabel,
            "BundleProgram": "Contents/MacOS/\(CoralBundle.executableName)",
            "ProgramArguments": [CoralBundle.executableName] + layout.serviceArguments,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 30,
            "LimitLoadToSessionType": "Aqua",
        ]
    }

    public static func xmlData(layout: InstallLayout) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: dictionary(layout: layout), format: .xml, options: 0)
    }
}

public enum ListenerServiceStatus: Equatable, Sendable {
    case notRegistered, enabled, requiresApproval, notFound

    public var requiresApproval: Bool { self == .requiresApproval }
}

public struct ListenerServiceError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// The part of `SMAppService` the listener job uses, so tests never register a real service.
protocol ListenerServiceDriving: Sendable {
    func register() throws
    func unregister() throws
    func status() -> ListenerServiceStatus
    func openSystemSettingsLoginItems()
}

struct SystemListenerServiceDriver: ListenerServiceDriving {
    let plistName: String

    private var service: SMAppService { SMAppService.agent(plistName: plistName) }

    func register() throws { try service.register() }

    func unregister() throws { try service.unregister() }

    func status() -> ListenerServiceStatus { Self.map(service.status) }

    func openSystemSettingsLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    static func map(_ status: SMAppService.Status) -> ListenerServiceStatus {
        switch status {
        case .notRegistered: .notRegistered
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }
}

/// The listener job through `SMAppService.agent`, registered from the installed binary.
/// Unregister before replacing the executable or the plist, then register again. Registration
/// is tried once: a missing approval is reported as `requiresApproval`, never looped on, and
/// the settings pane is opened only when the caller asks.
public struct ListenerService: Sendable {
    public let layout: InstallLayout

    private let driver: any ListenerServiceDriving

    public init(layout: InstallLayout) {
        self.layout = layout
        driver = SystemListenerServiceDriver(plistName: layout.servicePlistName)
    }

    init(layout: InstallLayout, driver: any ListenerServiceDriving) {
        self.layout = layout
        self.driver = driver
    }

    public var status: ListenerServiceStatus { driver.status() }

    public var requiresApproval: Bool { status.requiresApproval }

    @discardableResult
    public func register() throws -> ListenerServiceStatus {
        if status == .enabled { return .enabled }
        do {
            try driver.register()
        } catch {
            throw ListenerServiceError(
                "registering \(layout.serviceLabel) failed: \(error.localizedDescription)")
        }
        return status
    }

    /// A job that was never registered needs no unregistering.
    public func unregister() throws {
        if status == .notRegistered || status == .notFound { return }
        do {
            try driver.unregister()
        } catch {
            throw ListenerServiceError(
                "unregistering \(layout.serviceLabel) failed: \(error.localizedDescription)")
        }
    }

    public func openSystemSettingsLoginItems() {
        driver.openSystemSettingsLoginItems()
    }
}
