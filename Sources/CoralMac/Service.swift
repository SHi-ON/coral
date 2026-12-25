import Darwin
import Foundation
import ServiceManagement
import os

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
}

public enum ListenerServiceStatus: Equatable, Sendable {
    case notRegistered, enabled, requiresApproval, notFound

    public var requiresApproval: Bool { self == .requiresApproval }

    private static let words: [(String, ListenerServiceStatus)] = [
        ("not_registered", .notRegistered), ("enabled", .enabled),
        ("requires_approval", .requiresApproval), ("not_found", .notFound),
    ]

    var word: String { Self.words.first { $0.1 == self }?.0 ?? "not_found" }

    init?(word: String) {
        guard let known = Self.words.first(where: { $0.0 == word }) else { return nil }
        self = known.1
    }

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .notFound
        }
    }
}

public struct ListenerServiceError: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// The installed program could not be asked: it is missing, broke, gave no answer in time, or
/// is not a Coral that knows the question. Unlike a `ListenerServiceError`, nothing was answered.
public struct ServiceBinaryUnusable: Error, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

/// The part of `SMAppService` the listener job uses, so tests never register a real service.
protocol ListenerServiceDriving: Sendable {
    func register() throws
    func unregister() throws
    func status() throws -> ListenerServiceStatus
    /// Stops the loaded job without the program's help. Throws while it is still loaded.
    func stopJob() throws
    func openSystemSettingsLoginItems()
}

/// What the hidden `service` subcommand of the installed program prints.
struct ServiceAnswer: Codable, Equatable {
    var status: String?
    var error: String?
}

/// `SMAppService` looks for the job plist inside the calling app, so only the installed binary
/// can register, unregister and ask. This runs it, with a time limit.
struct BinaryListenerServiceDriver: ListenerServiceDriving {
    let layout: InstallLayout
    var timeout: TimeInterval = 20

    func register() throws { _ = try ask(.register) }

    func unregister() throws { _ = try ask(.unregister) }

    func status() throws -> ListenerServiceStatus {
        guard let word = try ask(.status).status, let status = ListenerServiceStatus(word: word) else {
            throw ServiceBinaryUnusable("the installed program gave no job status")
        }
        return status
    }

    private func ask(_ verb: ServiceCommand.Verb) throws -> ServiceAnswer {
        // Never run another program that happens to sit there, such as the older version.
        guard let installed = InstalledApp(bundle: layout.app) else {
            throw ServiceBinaryUnusable("no installed Coral at \(layout.app.path(percentEncoded: false))")
        }
        let run = try runBounded(installed.binary, ["service", verb.rawValue], timeout: timeout)
        guard let answer = try? JSONDecoder().decode(ServiceAnswer.self, from: run.output),
            answer.status != nil || answer.error != nil
        else {
            throw ServiceBinaryUnusable("the installed program failed with exit \(run.exit)")
        }
        if let error = answer.error { throw ListenerServiceError(error) }
        return answer
    }

    func stopJob() throws {
        let target = "gui/\(getuid())/\(layout.serviceLabel)"
        let launchctl = URL(filePath: "/bin/launchctl")
        // Fails when nothing is loaded; what counts is that `print` no longer finds it.
        _ = try runBounded(launchctl, ["bootout", target], timeout: timeout)
        for _ in 0..<50 {
            if try runBounded(launchctl, ["print", target], timeout: timeout).exit != 0 { return }
            usleep(100_000)
        }
        throw ListenerServiceError("the job \(layout.serviceLabel) could not be stopped")
    }

    func openSystemSettingsLoginItems() { SMAppService.openSystemSettingsLoginItems() }
}

/// Runs a program to its end or kills it at the time limit.
private func runBounded(_ program: URL, _ arguments: [String], timeout: TimeInterval) throws
    -> (exit: Int32, output: Data)
{
    let process = Process()
    process.executableURL = program
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    let ended = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in ended.signal() }
    do {
        try process.run()
    } catch {
        throw ServiceBinaryUnusable(
            "\(program.path(percentEncoded: false)) could not be run: \(error.localizedDescription)")
    }
    guard ended.wait(timeout: .now() + timeout) == .success else {
        kill(process.processIdentifier, SIGKILL)
        throw ServiceBinaryUnusable("\(program.path(percentEncoded: false)) gave no answer in time")
    }
    return (process.terminationStatus, pipe.fileHandleForReading.readDataToEndOfFile())
}

/// The work of the hidden `coral service` subcommand, run inside the installed app.
public enum ServiceCommand {
    public enum Verb: String, Sendable, CaseIterable {
        case register, unregister, status
    }

    /// One line of JSON and whether it reports success.
    public static func run(_ verb: Verb, app: InstalledApp?) -> (line: String, succeeded: Bool) {
        guard let app else {
            return answer(ServiceAnswer(error: "not running from an installed Coral"))
        }
        return run(verb, service: SMAppService.agent(plistName: app.layout.servicePlistName))
    }

    private static func run(_ verb: Verb, service: SMAppService) -> (line: String, succeeded: Bool) {
        do {
            switch verb {
            case .register: try service.register()
            case .unregister: try unregisterAndWait(service)
            case .status: break
            }
        } catch {
            return answer(ServiceAnswer(error: error.localizedDescription))
        }
        return answer(ServiceAnswer(status: ListenerServiceStatus(service.status).word))
    }

    /// The completion handler runs once the job's process has ended, so registering again is safe.
    private static func unregisterAndWait(_ service: SMAppService) throws {
        let done = DispatchSemaphore(value: 0)
        let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        service.unregister { error in
            failure.withLock { $0 = error }
            done.signal()
        }
        guard done.wait(timeout: .now() + 15) == .success else {
            throw ListenerServiceError("macOS did not finish unregistering in time")
        }
        if let error = failure.withLock({ $0 }) { throw error }
    }

    static func answer(_ answer: ServiceAnswer) -> (line: String, succeeded: Bool) {
        let data = (try? JSONEncoder().encode(answer)) ?? Data()
        return (String(decoding: data, as: UTF8.self), answer.error == nil)
    }
}

/// The listener job, registered from the installed binary. Unregister before replacing the
/// executable or the plist, then register again. Registration is tried once: a missing approval
/// is reported as `requiresApproval`, never looped on, and the settings pane is opened only when
/// the caller asks.
public struct ListenerService: Sendable {
    public let layout: InstallLayout

    private let driver: any ListenerServiceDriving

    public init(layout: InstallLayout) {
        self.layout = layout
        driver = BinaryListenerServiceDriver(layout: layout)
    }

    init(layout: InstallLayout, driver: any ListenerServiceDriving) {
        self.layout = layout
        self.driver = driver
    }

    /// `notFound` also when the installed program cannot be asked.
    public var status: ListenerServiceStatus { (try? driver.status()) ?? .notFound }

    public var requiresApproval: Bool { status.requiresApproval }

    /// `replacingStale` removes a registration that the replaced program could not remove.
    @discardableResult
    public func register(replacingStale: Bool = false) throws -> ListenerServiceStatus {
        if replacingStale {
            try? driver.unregister()
        } else if status == .enabled {
            return .enabled
        }
        do {
            try driver.register()
        } catch {
            throw ListenerServiceError("registering \(layout.serviceLabel) failed: \(Self.text(error))")
        }
        return status
    }

    public enum Removal: Equatable, Sendable {
        case unregistered
        /// The program could not be asked; its job was stopped, its registration may remain.
        case stopped(reason: String)
    }

    /// A job that was never registered needs no unregistering. A program that cannot be asked
    /// does not block: its job is stopped instead. A program that answers with a failure does,
    /// so that its listener never runs beside a second one.
    @discardableResult
    public func unregister() throws -> Removal {
        do {
            let status = try driver.status()
            if status == .enabled || status == .requiresApproval { try driver.unregister() }
            return .unregistered
        } catch let unusable as ServiceBinaryUnusable {
            try driver.stopJob()
            return .stopped(reason: unusable.description)
        } catch {
            throw ListenerServiceError("unregistering \(layout.serviceLabel) failed: \(Self.text(error))")
        }
    }

    public func openSystemSettingsLoginItems() {
        driver.openSystemSettingsLoginItems()
    }

    private static func text(_ error: any Error) -> String {
        (error as? ListenerServiceError)?.description ?? (error as? ServiceBinaryUnusable)?.description
            ?? error.localizedDescription
    }
}
