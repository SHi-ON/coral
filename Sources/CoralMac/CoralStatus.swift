import CoralCore
import Darwin
import Foundation

/// Why no command context could be built. Shown by the command as an error.
public struct MissingHomeError: Error, Equatable, CustomStringConvertible {
    public var description = "HOME is not set; run Coral from a normal login shell"

    public init() {}
}

/// What the terminal commands need before they read anything: the folders, the home name for
/// policy paths and the installation layout whose background job they ask about.
public struct CommandContext: Sendable {
    public var paths: CoralPaths
    public var home: String
    public var layout: InstallLayout

    /// An installed app speaks for itself: its own path, job and data folder. A plain build
    /// means the final app. `--data-dir` only moves the folder that is read.
    public static func build(
        dataDirectory: String?, installed: InstalledApp? = .running()
    ) throws -> CommandContext {
        guard let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty else {
            throw MissingHomeError()
        }
        let homeURL = URL(filePath: home)
        return CommandContext(
            paths: CommandSupport.paths(home: homeURL, dataDirectory: dataDirectory, installed: installed),
            home: home, layout: installed?.layout ?? InstalledApp.defaultLayout(home: homeURL))
    }
}

/// The seams `status` reads through. Everything is read only; nothing here writes.
public struct StatusSources: Sendable {
    public var jobStatus: @Sendable () -> ListenerServiceStatus
    public var lulu: any LuLuChecking
    public var rules: any RulesSource
    public var notificationStatus: @Sendable () async -> NotificationStatus
    /// The installed app's version; nil without an installed app.
    public var installedVersion: @Sendable () -> String?
    public var isProcessAlive: @Sendable (Int32) -> Bool

    public init(
        jobStatus: @escaping @Sendable () -> ListenerServiceStatus,
        lulu: any LuLuChecking,
        rules: any RulesSource,
        notificationStatus: @escaping @Sendable () async -> NotificationStatus,
        isProcessAlive: @escaping @Sendable (Int32) -> Bool = CoralStatus.systemProcessAlive,
        installedVersion: @escaping @Sendable () -> String? = { nil }
    ) {
        self.jobStatus = jobStatus
        self.lulu = lulu
        self.rules = rules
        self.notificationStatus = notificationStatus
        self.isProcessAlive = isProcessAlive
        self.installedVersion = installedVersion
    }

    /// The real seams for the installation in `layout`.
    public static func live(layout: InstallLayout, luluRulesPath: String? = nil) -> StatusSources {
        let job: @Sendable () -> ListenerServiceStatus = { ListenerService(layout: layout).status }
        let relay = AppRelay(app: layout.app)
        let notifications: @Sendable () async -> NotificationStatus = {
            await NotifyCommand.appStatus(relay: relay)
        }
        return StatusSources(
            jobStatus: job, lulu: SystemLuLuChecker(),
            rules: LuLuRulesFile(
                path: luluRulesPath ?? LuLuRulesFile.path),
            notificationStatus: notifications,
            installedVersion: { InstalledApp(bundle: layout.app)?.version })
    }
}

/// One line of the policy file as `status` and `doctor` both read it.
struct PolicyReading {
    var policy: Policy?
    /// Why there is no usable policy: the file is missing, unreadable or refused.
    var problem: String?
}

func loadPolicy(paths: CoralPaths, home: String) -> PolicyReading {
    do {
        guard let data = try PrivateFile.readPolicy(paths.policy) else {
            return PolicyReading(
                policy: nil,
                problem: "missing policy file \(paths.policy.path): run \"coral install\" first")
        }
        return PolicyReading(policy: try Policy(data: data, home: home), problem: nil)
    } catch let error as PolicyError {
        return PolicyReading(policy: nil, problem: error.description)
    } catch {
        return PolicyReading(policy: nil, problem: "\(error)")
    }
}

/// Everything `coral status` reports, gathered without writing anything.
public struct CoralStatusReport: Equatable, Sendable {
    public struct OpenAlert: Equatable, Sendable {
        public var host, program, reason: String
        public var since: Date
        public var ageSeconds: Int
    }

    public var switchOn: Bool?
    public var installedVersion: String?
    public var ledgerMissing = false
    public var ledgerProblem: String?
    public var listenerPID: Int32?
    public var listenerRunning = false
    public var listenerStale = false
    public var listenerProblem: String?
    public var reportTime: Date?
    public var reportAgeSeconds: Int?
    /// Permission as the listener last reported it; nil when there is no usable report.
    public var permission: ListenStatus.Permission?
    public var permissionLostSince: Date?
    public var screenLockedSince: Date?
    public var judgeDownSince: Date?
    public var judgeError: String?
    public var lastAnswerMilliseconds: Int?
    public var slowestAnswerMilliseconds: Int?
    public var watchdogLastReason: String?
    public var watchdogLastTime: Date?
    public var stoppedSince: Date?
    public var stopReason: String?
    public var stopPID: Int32?
    public var stopProblem: String?
    public var journalDamagedPath: String?
    public var journalIntent = false
    public var journalWatches = 0
    public var journalPressedMarks = 0
    public var jobStatus: ListenerServiceStatus = .notFound
    public var luluInstalled = false
    public var luluRunningPID: Int32?
    public var luluPassive: LuLuPassiveMode = .unknown
    public var notifications: NotificationStatus = .unavailable
    public var policyLoads = false
    public var policyProblem: String?
    public var onUndecided: Undecided?
    public var oldKeys: [String] = []
    public var rulesCount: Int?
    public var rulesProblem: String?
    public var allowCount = 0
    public var blockCount = 0
    public var askCount = 0
    public var lastDecision: Date?
    public var openAlerts: [OpenAlert] = []
    public var unclearTwins = 0

    public init() {}

    /// A stale or missing report is never "fine": permission counts only from a fresh one.
    public var permissionWord: String {
        guard !listenerStale, let permission else { return "unknown" }
        return permission.rawValue
    }
}

/// `coral status`: read the policy, ledger, rules, status, stop and journal files and the
/// background job state, and report what Coral is doing. It writes nothing.
public enum CoralStatus {
    /// `kill(pid, 0)`: alive, or alive but not ours to signal.
    public static func systemProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    public static func gather(
        paths: CoralPaths, home: String, now: Date, sources: StatusSources
    ) async -> CoralStatusReport {
        var report = CoralStatusReport()
        let reading = loadPolicy(paths: paths, home: home)
        report.policyLoads = reading.policy != nil
        report.policyProblem = reading.problem
        report.onUndecided = reading.policy?.onUndecided
        report.oldKeys = reading.policy?.oldKeys ?? []

        gatherLedger(paths, into: &report)
        gatherListener(paths, now: now, sources: sources, into: &report)
        gatherStopAndJournal(paths, into: &report)

        report.jobStatus = sources.jobStatus()
        let lulu = sources.lulu.state()
        report.luluInstalled = lulu.installed
        report.luluRunningPID = lulu.runningPID
        report.luluPassive = lulu.passive
        do {
            report.rulesCount = try sources.rules.rules().count
        } catch {
            report.rulesProblem = DisplayText.clean("\(error)")
        }
        report.installedVersion = sources.installedVersion()
        report.notifications = await sources.notificationStatus()
        return report
    }

    private static func gatherLedger(_ paths: CoralPaths, into report: inout CoralStatusReport) {
        guard FileManager.default.fileExists(atPath: paths.database.path) else {
            // Missing means off, and opening would create the file: status writes nothing.
            report.ledgerMissing = true
            report.switchOn = false
            return
        }
        do {
            let ledger = try Ledger(paths.database)
            report.switchOn = try ledger.isOn()
            let entries = try ledger.entries(verdict: nil, limit: Int.max)
            for entry in entries {
                switch entry.decision.verdict {
                case .allow: report.allowCount += 1
                case .block: report.blockCount += 1
                case .leave: report.askCount += 1
                }
            }
            report.lastDecision = entries.map(\.decided).max()
        } catch {
            report.ledgerProblem = DisplayText.clean("\(error)")
        }
    }

    private static func gatherListener(
        _ paths: CoralPaths, now: Date, sources: StatusSources, into report: inout CoralStatusReport
    ) {
        let status: ListenStatus?
        do {
            status = try ListenStatus.load(from: paths.status)
        } catch {
            report.listenerProblem = DisplayText.clean("\(error)")
            return
        }
        guard let status else { return }
        report.reportTime = unixDate(status.ts)
        report.reportAgeSeconds = max(0, Int(now.timeIntervalSince1970) - status.ts)
        report.listenerPID = status.pid
        report.listenerStale = status.isStale(at: now)
        report.listenerRunning = sources.isProcessAlive(status.pid)
        report.permission = status.permission
        report.permissionLostSince = status.permissionLostSince.map(unixDate)
        report.screenLockedSince = status.screenLockedSince.map(unixDate)
        report.judgeDownSince = status.judgeDownSince.map(unixDate)
        report.judgeError = status.judgeError.map { DisplayText.clean($0) }
        report.lastAnswerMilliseconds = status.lastAnswerMilliseconds
        report.slowestAnswerMilliseconds = status.slowestAnswerMilliseconds
        report.watchdogLastReason = status.watchdogLastReason.map { DisplayText.clean($0) }
        report.watchdogLastTime = status.watchdogLastTime.map(unixDate)
        report.openAlerts = status.openAlerts.map { alert in
            CoralStatusReport.OpenAlert(
                host: DisplayText.clean(alert.host), program: DisplayText.clean(alert.program),
                reason: DisplayText.clean(alert.reason),
                since: unixDate(alert.since),
                ageSeconds: max(0, Int(now.timeIntervalSince1970) - alert.since))
        }
        report.unclearTwins = report.openAlerts.count { $0.reason == LeftReason.unclearTwin.text }
    }

    private static func gatherStopAndJournal(
        _ paths: CoralPaths, into report: inout CoralStatusReport
    ) {
        let journal = JournalFile(paths: paths)
        do {
            if let stop = try journal.stopRecord() {
                report.stoppedSince = stop.at
                report.stopReason = DisplayText.clean(stop.reason)
                report.stopPID = stop.pid
            }
        } catch {
            report.stopProblem = DisplayText.clean("\(error)")
        }
        do {
            let state = try journal.load()
            report.journalIntent = state.intent != nil
            report.journalWatches = state.watches.count
            report.journalPressedMarks = state.pressed.count
        } catch {
            report.journalDamagedPath = paths.journal.path
        }
    }

    private static func unixDate(_ seconds: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    /// `45s`, `5m`, `2h` or `3d`.
    public static func ageText(seconds: Int) -> String {
        let seconds = max(0, seconds)
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }

    private static func timeText(_ date: Date?) -> String {
        date.map { DisplayText.time($0) } ?? "unknown"
    }

    private static func durationText(since date: Date?, now: Date) -> String {
        guard let date else { return "" }
        return ageText(seconds: Int(now.timeIntervalSince1970 - date.timeIntervalSince1970))
    }

    /// The text form. Health notes appear only for things that need the owner's eye.
    public static func text(_ report: CoralStatusReport, now: Date) -> String {
        var lines: [String] = []
        if let problem = report.ledgerProblem {
            lines.append("switch: unknown (ledger: \(problem))")
        } else if report.ledgerMissing {
            lines.append("switch: off (no ledger yet)")
        } else {
            lines.append("switch: \(report.switchOn == true ? "on" : "off")")
        }
        if let mismatch = InstalledApp.versionMismatch(installed: report.installedVersion) {
            lines.append("version: \(mismatch); run coral install")
        }
        if let stopped = report.stoppedSince {
            lines.append("stopped since \(timeText(stopped)): \(report.stopReason ?? "")")
        } else if let problem = report.stopProblem {
            lines.append("stopped: the stop file cannot be read: \(problem)")
        }
        if let path = report.journalDamagedPath {
            lines.append(
                "damaged press journal \(DisplayText.clean(path)): look at the alert in LuLu, "
                    + "then remove the file")
        }
        if report.unclearTwins > 0 {
            lines.append(
                "held for you: \(report.unclearTwins) identical alerts cannot be told apart, "
                    + "so Coral presses neither")
        }
        lines.append(listenerLine(report))
        lines.append(permissionLine(report))
        if let locked = report.screenLockedSince {
            lines.append("screen locked since \(timeText(locked)) (\(durationText(since: locked, now: now)))")
        }
        lines.append(contentsOf: judgeLines(report, now: now))
        if let reason = report.watchdogLastReason, let at = report.watchdogLastTime {
            lines.append("watchdog: last ended \(timeText(at)): \(reason)")
        } else if let reason = report.watchdogLastReason {
            lines.append("watchdog: last ended with reason: \(reason)")
        }
        lines.append("background job: \(jobWord(report.jobStatus))")
        if report.luluPassive == .on {
            lines.append("LuLu: passive mode is on (no alerts are shown)")
        } else if report.luluPassive == .unknown && report.luluInstalled {
            lines.append("LuLu: passive mode unknown (the preferences could not be read)")
        }
        if !report.luluInstalled {
            lines.append("LuLu: not installed")
        } else if report.luluRunningPID == nil {
            lines.append("LuLu: not running")
        }
        if report.notifications != .authorized {
            lines.append("notifications: \(notificationWord(report.notifications))")
        }
        if let problem = report.policyProblem {
            lines.append("policy: does not load: \(DisplayText.clean(problem))")
        } else if let undecided = report.onUndecided {
            lines.append("on_undecided: \(undecidedWords(undecided))")
            if undecided == .allowAll {
                lines.append(
                    "warning: on_undecided = allow_all presses Allow for 23 hours when unsure "
                        + "(unknown and unsigned programs get through)")
            }
        }
        if let problem = report.rulesProblem {
            lines.append("rules: unreadable: \(problem)")
        }
        lines.append(
            "decisions: allow=\(report.allowCount) block=\(report.blockCount) ask=\(report.askCount)")
        lines.append("last decision: \(report.lastDecision.map { timeText($0) } ?? "never")")
        if !report.openAlerts.isEmpty {
            lines.append("open alerts (\(report.openAlerts.count)):")
            for alert in report.openAlerts {
                lines.append(
                    "  \(alert.host) \(alert.program) - \(alert.reason) "
                        + "- open \(ageText(seconds: alert.ageSeconds)) (since \(timeText(alert.since)))")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func listenerLine(_ report: CoralStatusReport) -> String {
        if let problem = report.listenerProblem {
            return "listener: report is damaged: \(problem)"
        }
        guard let pid = report.listenerPID else { return "listener: not running" }
        let age = report.reportAgeSeconds.map { ageText(seconds: $0) } ?? "unknown"
        if report.listenerStale {
            return "listener: stale report from pid \(pid) at \(timeText(report.reportTime)) (\(age) ago)"
        }
        if report.listenerRunning {
            return "listener: pid \(pid), reported \(timeText(report.reportTime)) (\(age) ago)"
        }
        return "listener: not running (last report pid \(pid) at \(timeText(report.reportTime)))"
    }

    private static func permissionLine(_ report: CoralStatusReport) -> String {
        if report.listenerStale {
            return "permission: unknown (listener report is stale, last \(timeText(report.reportTime)))"
        }
        switch report.permission {
        case .granted:
            return "permission: granted for LuLu only"
        case .missing:
            if let since = report.permissionLostSince {
                return "permission: missing since \(timeText(since))"
            }
            return "permission: missing"
        case .unknown:
            return "permission: unknown"
        case nil:
            return "permission: unknown (no listener report)"
        }
    }

    private static func judgeLines(_ report: CoralStatusReport, now: Date) -> [String] {
        var lines: [String] = []
        if let down = report.judgeDownSince {
            var line = "judge: unreachable since \(timeText(down)) (\(durationText(since: down, now: now)))"
            if let error = report.judgeError { line += ": \(error)" }
            lines.append(line)
        } else if let last = report.lastAnswerMilliseconds {
            var line = "judge: answering (last answer \(last) ms"
            if let slowest = report.slowestAnswerMilliseconds {
                line += ", slowest \(slowest) ms"
            }
            lines.append(line + ")")
        }
        return lines
    }

    public static func jobWord(_ status: ListenerServiceStatus) -> String {
        switch status {
        case .enabled: "registered"
        case .requiresApproval: "waiting for approval"
        case .notRegistered: "not registered"
        case .notFound: "not found (not registered)"
        }
    }

    static func notificationWord(_ status: NotificationStatus) -> String {
        switch status {
        case .authorized: "authorized"
        case .denied: "denied - run coral notify on"
        case .notDetermined: "not determined - run coral notify on"
        case .unavailable: "unknown (the installed app did not answer)"
        }
    }

    /// The status words of spec-core section 2.4.
    static func undecidedWords(_ undecided: Undecided) -> String {
        switch undecided {
        case .leave: return "leave (press nothing)"
        case .allowAll:
            return "allow_all - allow for 23 hours, even when unsure "
                + "(unknown and unsigned programs get through)"
        }
    }

    /// The same facts as one JSON object. Valid in every state, with nothing else around it.
    public static func json(_ report: CoralStatusReport) -> String {
        var object: [String: Any] = [:]
        object["switch_on"] = report.switchOn.map { $0 as Any } ?? NSNull()
        object["ledger_missing"] = report.ledgerMissing
        object["command_version"] = CoralVersion.current
        object["installed_version"] = report.installedVersion as Any? ?? NSNull()
        object["ledger_problem"] = report.ledgerProblem as Any? ?? NSNull()
        object["listener"] =
            [
                "pid": report.listenerPID.map { $0 as Any } ?? NSNull(),
                "running": report.listenerRunning,
                "stale": report.listenerStale,
                "problem": report.listenerProblem as Any? ?? NSNull(),
                "report_time": report.reportTime.map { DisplayText.time($0) } as Any? ?? NSNull(),
                "report_age_seconds": report.reportAgeSeconds.map { $0 as Any } ?? NSNull(),
            ] as [String: Any]
        object["permission"] = report.permissionWord
        object["permission_lost_since"] =
            report.permissionLostSince.map { DisplayText.time($0) } as Any? ?? NSNull()
        object["screen_locked_since"] =
            report.screenLockedSince.map { DisplayText.time($0) } as Any? ?? NSNull()
        object["judge"] =
            [
                "down_since": report.judgeDownSince.map { DisplayText.time($0) } as Any? ?? NSNull(),
                "error": report.judgeError as Any? ?? NSNull(),
                "last_answer_ms": report.lastAnswerMilliseconds.map { $0 as Any } ?? NSNull(),
                "slowest_answer_ms": report.slowestAnswerMilliseconds.map { $0 as Any } ?? NSNull(),
            ] as [String: Any]
        if let reason = report.watchdogLastReason {
            object["watchdog_last"] =
                [
                    "reason": reason,
                    "time": report.watchdogLastTime.map { DisplayText.time($0) } as Any? ?? NSNull(),
                ] as [String: Any]
        } else {
            object["watchdog_last"] = NSNull()
        }
        if let since = report.stoppedSince {
            object["stopped"] =
                [
                    "since": DisplayText.time(since),
                    "reason": report.stopReason ?? "",
                    "pid": report.stopPID.map { $0 as Any } ?? NSNull(),
                ] as [String: Any]
        } else {
            object["stopped"] = NSNull()
        }
        object["stop_problem"] = report.stopProblem as Any? ?? NSNull()
        object["journal_damaged"] = report.journalDamagedPath as Any? ?? NSNull()
        object["journal"] =
            [
                "intent": report.journalIntent,
                "watches": report.journalWatches,
                "pressed_marks": report.journalPressedMarks,
            ] as [String: Any]
        object["background_job"] = jobWord(report.jobStatus)
        object["lulu"] =
            [
                "installed": report.luluInstalled,
                "running_pid": report.luluRunningPID.map { $0 as Any } ?? NSNull(),
                "passive": report.luluPassive.word,
            ] as [String: Any]
        object["notifications"] = notificationWord(report.notifications)
        object["policy"] =
            [
                "loads": report.policyLoads,
                "problem": report.policyProblem as Any? ?? NSNull(),
                "on_undecided": report.onUndecided?.rawValue as Any? ?? NSNull(),
                "old_keys": report.oldKeys,
            ] as [String: Any]
        object["rules"] =
            [
                "count": report.rulesCount.map { $0 as Any } ?? NSNull(),
                "problem": report.rulesProblem as Any? ?? NSNull(),
            ] as [String: Any]
        object["counts"] =
            [
                "allow": report.allowCount,
                "block": report.blockCount,
                "ask": report.askCount,
            ] as [String: Any]
        object["last_decision"] = report.lastDecision.map { DisplayText.time($0) } as Any? ?? NSNull()
        object["open_alerts"] = report.openAlerts.map { alert in
            [
                "host": alert.host,
                "program": alert.program,
                "since": DisplayText.time(alert.since),
                "age_seconds": alert.ageSeconds,
                "reason": alert.reason,
            ] as [String: Any]
        }
        object["unclear_twins"] = report.unclearTwins
        let data = try! JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}
