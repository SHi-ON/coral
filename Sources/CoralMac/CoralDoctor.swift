import AppKit
import CoralCore
import Foundation

/// Whether LuLu is in passive mode, in which it shows no alerts.
public enum LuLuPassiveMode: Equatable, Sendable {
    case on, off, unknown

    public var word: String {
        switch self {
        case .on: "on"
        case .off: "off"
        case .unknown: "unknown"
        }
    }
}

/// What `doctor` and `status` need to know about LuLu itself.
public struct LuLuState: Equatable, Sendable {
    public var installed: Bool
    public var runningPID: Int32?
    public var verified: Bool
    public var passive: LuLuPassiveMode

    public init(installed: Bool, runningPID: Int32?, verified: Bool, passive: LuLuPassiveMode) {
        self.installed = installed
        self.runningPID = runningPID
        self.verified = verified
        self.passive = passive
    }
}

/// LuLu's installed state, read without asking for permission. Faked in tests.
public protocol LuLuChecking: Sendable {
    func state() -> LuLuState
}

/// The real LuLu check: the app bundle on disk, the running app, its signature and the
/// `passiveMode` preference in LuLu's own preferences file (per current profile).
public struct SystemLuLuChecker: LuLuChecking {
    public static let folder = URL(filePath: "/Library/Objective-See/LuLu")
    public static let bundleIdentifier = "com.objective-see.lulu.app"

    private let folder: URL
    private let verifier: SystemProgramVerifier

    public init(folder: URL = Self.folder, verifier: SystemProgramVerifier = SystemProgramVerifier()) {
        self.folder = folder
        self.verifier = verifier
    }

    public func state() -> LuLuState {
        let installed = FileManager.default.fileExists(
            atPath: folder.appending(path: "LuLu.app").path)
        let pid = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == Self.bundleIdentifier
        }?.processIdentifier
        let running = (pid ?? 0) > 0 ? pid : nil
        return LuLuState(
            installed: installed, runningPID: running,
            verified: running.map { verifier.isVerifiedLuLu(pid: $0) } ?? false,
            passive: Self.passiveMode(in: folder))
    }

    /// LuLu's extension reads `passiveMode` from the default preferences, or from the
    /// current profile's preferences when one is named there and its file exists.
    /// No file or no key means off; an unreadable file or a value of the wrong type is unknown.
    public static func passiveMode(in directory: URL) -> LuLuPassiveMode {
        let file = directory.appending(path: "preferences.plist")
        guard let preferences = plistDictionary(at: file) else {
            return FileManager.default.fileExists(atPath: file.path) ? .unknown : .off
        }
        var effective = preferences
        if let profile = preferences["currentProfile"] as? String, !profile.isEmpty {
            let profileFile = URL(filePath: profile).appending(path: "preferences.plist")
            if let profilePreferences = plistDictionary(at: profileFile) {
                effective = profilePreferences
            }
        }
        guard let value = effective["passiveMode"] else { return .off }
        guard let number = value as? NSNumber else { return .unknown }
        return number.boolValue ? .on : .off
    }

    private static func plistDictionary(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
            let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
            let dictionary = object as? [String: Any]
        else { return nil }
        return dictionary
    }
}

/// One `doctor` check: `ok:` with what was found, or `problem:` with a fix.
public struct DoctorCheck: Equatable, Sendable {
    public var name: String
    public var message: String
    /// The fix, when `problem` is set.
    public var fix: String?
    public var problem: Bool { fix != nil }

    public init(name: String, message: String, fix: String? = nil) {
        self.name = name
        self.message = message
        self.fix = fix
    }

    public var line: String {
        if let fix { return "problem: \(message) - fix: \(fix)" }
        return "ok: \(message)"
    }
}

/// The result of `coral doctor`.
public struct DoctorResult: Equatable, Sendable {
    public var checks: [DoctorCheck]
    /// Things worth mentioning that are not problems.
    public var warnings: [String]

    public init(checks: [DoctorCheck], warnings: [String]) {
        self.checks = checks
        self.warnings = warnings
    }

    public var problemCount: Int { checks.count(where: \.problem) }
}

/// The seams `doctor` reads and calls through. Faked in tests.
public struct DoctorSources: Sendable {
    public var lulu: any LuLuChecking
    public var rules: any RulesSource
    public var jobStatus: @Sendable () -> ListenerServiceStatus
    public var signing: any SigningChecking
    public var notificationStatus: @Sendable () async -> NotificationStatus
    /// Builds the judge for one run from the configured judge program and model.
    public var makeJudge: @Sendable (_ omp: String, _ model: String) -> any Judge
    /// Finds a judge program by the configured name or path; nil when not found.
    public var judgePath: @Sendable (String) -> String?

    public init(
        lulu: any LuLuChecking,
        rules: any RulesSource,
        jobStatus: @escaping @Sendable () -> ListenerServiceStatus,
        signing: any SigningChecking,
        notificationStatus: @escaping @Sendable () async -> NotificationStatus,
        makeJudge: @escaping @Sendable (_ omp: String, _ model: String) -> any Judge,
        judgePath: @escaping @Sendable (String) -> String? = {
            CoralDoctor.resolveProgram($0, pathEnvironment: ProcessInfo.processInfo.environment["PATH"])
        }
    ) {
        self.lulu = lulu
        self.rules = rules
        self.jobStatus = jobStatus
        self.signing = signing
        self.notificationStatus = notificationStatus
        self.makeJudge = makeJudge
        self.judgePath = judgePath
    }

    /// The real seams for the installation in `layout`.
    public static func live(layout: InstallLayout) -> DoctorSources {
        let notifications: @Sendable () async -> NotificationStatus = {
            @MainActor in await SystemNotifier().status()
        }
        return DoctorSources(
            lulu: SystemLuLuChecker(), rules: LuLuRulesFile(),
            jobStatus: { ListenerService(layout: layout).status },
            signing: SecuritySigningChecker(),
            notificationStatus: notifications,
            makeJudge: { JudgeGateway(omp: $0, model: $1) })
    }
}

/// `coral doctor`: check LuLu, the rules, the policy, the background job, Coral's own
/// signature, the listener's permission report, notifications and the judge, then make
/// one live judge call. Every problem exits 1 at the command layer.
public enum CoralDoctor {
    /// The PATH a configured judge name is searched on when the environment has none.
    static let fallbackPath = "/opt/homebrew/bin:/usr/bin:/bin"

    /// A configured judge program by name: a path must be an executable file; a bare name
    /// is searched on the given PATH.
    public static func resolveProgram(_ name: String, pathEnvironment: String?) -> String? {
        let files = FileManager.default
        if name.contains("/") {
            return files.isExecutableFile(atPath: name) ? name : nil
        }
        for entry in (pathEnvironment ?? fallbackPath).split(separator: ":") where !entry.isEmpty {
            let candidate = "\(entry)/\(name)"
            if files.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// The host a judge model talks to: `@judge` is the hosted model, a URL gives its host,
    /// a dotted name is itself. Anything else names no host (nil).
    public static func modelHost(of model: String) -> (host: String, port: UInt16)? {
        if model == "@judge" { return ("generativelanguage.googleapis.com", 443) }
        if model.contains("://") {
            guard let components = URLComponents(string: model), let host = components.host else {
                return nil
            }
            return (host, UInt16(clamping: components.port ?? 443))
        }
        let host = normalizedHost(model)
        guard host.contains("."), host.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
        else {
            return nil
        }
        return (host, 443)
    }

    public static func run(
        paths: CoralPaths, home: String, layout: InstallLayout, now: Date, sources: DoctorSources
    ) async -> DoctorResult {
        var checks: [DoctorCheck] = []
        var warnings: [String] = []

        let lulu = sources.lulu.state()
        checks.append(
            lulu.installed
                ? DoctorCheck(name: "LuLu installed", message: "LuLu is installed")
                : DoctorCheck(
                    name: "LuLu installed", message: "LuLu is not installed",
                    fix: "install LuLu 4.6.0"))
        checks.append(
            lulu.runningPID != nil
                ? DoctorCheck(
                    name: "LuLu running", message: "LuLu is running (pid \(lulu.runningPID!))")
                : DoctorCheck(
                    name: "LuLu running", message: "LuLu is not running",
                    fix: "start LuLu"))
        if lulu.runningPID == nil {
            checks.append(
                DoctorCheck(
                    name: "LuLu verified", message: "LuLu cannot be verified because it is not running",
                    fix: "start LuLu"))
        } else {
            checks.append(
                lulu.verified
                    ? DoctorCheck(name: "LuLu verified", message: "LuLu's signature is verified")
                    : DoctorCheck(
                        name: "LuLu verified",
                        message: "the running LuLu does not pass Coral's signature check",
                        fix: "reinstall LuLu 4.6.0 from Objective-See"))
        }
        switch lulu.passive {
        case .off:
            checks.append(DoctorCheck(name: "LuLu passive mode", message: "LuLu passive mode is off"))
        case .on:
            checks.append(
                DoctorCheck(
                    name: "LuLu passive mode", message: "LuLu passive mode is on (no alerts are shown)",
                    fix: "turn passive mode off in LuLu's Modes settings"))
        case .unknown:
            checks.append(
                DoctorCheck(
                    name: "LuLu passive mode", message: "LuLu's passive mode could not be read",
                    fix: "check passive mode in LuLu's Modes settings and turn it off"))
        }

        let rules: [LuLuRule]?
        do {
            let loaded = try sources.rules.rules()
            rules = loaded
            checks.append(
                DoctorCheck(name: "LuLu rules", message: "LuLu's rules are readable (\(loaded.count))"))
        } catch {
            rules = nil
            checks.append(
                DoctorCheck(
                    name: "LuLu rules",
                    message: "LuLu's rules cannot be read: \(DisplayText.clean("\(error)"))",
                    fix: "check that LuLu is installed and its rules file is readable"))
        }

        let reading = loadPolicy(paths: paths, home: home)
        let policy = reading.policy
        if let policy {
            checks.append(DoctorCheck(name: "policy", message: "the policy loads"))
            if !policy.oldKeys.isEmpty {
                warnings.append(
                    "old policy keys are ignored: \(policy.oldKeys.joined(separator: ", "))")
            }
            warnings.append(contentsOf: entryWarnings(policy))
        } else {
            let message =
                reading.problem.map { "the policy does not load: \(DisplayText.clean($0))" }
                ?? "the policy does not load"
            checks.append(
                DoctorCheck(
                    name: "policy", message: message,
                    fix: "run coral install, then fix the policy file"))
        }

        switch sources.jobStatus() {
        case .enabled:
            checks.append(
                DoctorCheck(
                    name: "background job",
                    message: "background job \(layout.serviceLabel) is registered"))
        case .requiresApproval:
            checks.append(
                DoctorCheck(
                    name: "background job",
                    message: "background job \(layout.serviceLabel) is waiting for approval",
                    fix: "approve Coral under System Settings > General > Login Items"))
        case .notRegistered, .notFound:
            checks.append(
                DoctorCheck(
                    name: "background job",
                    message: "background job \(layout.serviceLabel) is not registered",
                    fix: "run coral install"))
        }

        checks.append(signatureCheck(layout: layout, signing: sources.signing))
        checks.append(permissionCheck(paths: paths, now: now))
        checks.append(await notificationCheck(sources: sources))

        let ompName = policy?.judge.omp ?? "omp"
        let modelName = policy?.judge.model ?? "@judge"
        let ompPath = sources.judgePath(ompName)
        if let ompPath {
            checks.append(
                DoctorCheck(
                    name: "judge program",
                    message: "judge program found at \(DisplayText.clean(ompPath))"))
        } else {
            checks.append(
                DoctorCheck(
                    name: "judge program",
                    message: "judge program \(DisplayText.clean(ompName)) not found",
                    fix: "install the judge (omp) or set [judge] omp in the policy"))
        }
        checks.append(
            await judgeCallCheck(omp: ompName, model: modelName, found: ompPath != nil, sources: sources))
        checks.append(
            judgeBlockCheck(
                ompName: ompName, modelName: modelName, ompPath: ompPath, rules: rules,
                signing: sources.signing))

        return DoctorResult(checks: checks, warnings: warnings)
    }

    private static func signatureCheck(layout: InstallLayout, signing: any SigningChecking) -> DoctorCheck {
        let name = "app signature"
        let app = layout.app
        guard FileManager.default.fileExists(atPath: app.path) else {
            return DoctorCheck(
                name: name, message: "Coral app not found at \(DisplayText.clean(app.path))",
                fix: "run coral install")
        }
        let info: SigningInfo
        switch signing.staticInfo(at: app, strict: true, requirement: nil, enumerateSlices: false) {
        case .signed(let found): info = found
        case .unsigned:
            return DoctorCheck(
                name: name, message: "the Coral app is not signed",
                fix: "run coral install to sign it with a Developer certificate")
        case .incomplete:
            return DoctorCheck(
                name: name, message: "the Coral app signature check is incomplete",
                fix: "run coral install again")
        case .failed(let status):
            return DoctorCheck(
                name: name, message: "the Coral app signature check failed (\(status))",
                fix: "run coral install again")
        }
        guard info.identifier == CoralBundle.identifier, !info.isAdHoc else {
            return DoctorCheck(
                name: name,
                message:
                    "the Coral app signature is ad hoc or has the wrong identifier "
                    + "(\(DisplayText.clean(info.identifier ?? "")))",
                fix: "run coral install to sign it with a Developer certificate")
        }
        let team = info.teamIdentifier ?? ""
        guard !team.isEmpty else {
            return DoctorCheck(
                name: name, message: "the Coral app signature names no team",
                fix: "run coral install again")
        }
        let requirement =
            "designated => anchor apple generic and identifier \"\(CoralBundle.identifier)\" "
            + "and certificate leaf[subject.OU] = \"\(team)\""
        switch signing.staticInfo(at: app, strict: true, requirement: requirement, enumerateSlices: false) {
        case .signed:
            return DoctorCheck(name: name, message: "the Coral app signature and requirement are valid")
        default:
            return DoctorCheck(
                name: name, message: "the Coral app does not meet its signing requirement",
                fix: "run coral install again")
        }
    }

    private static func permissionCheck(paths: CoralPaths, now: Date) -> DoctorCheck {
        let name = "permission"
        let status: ListenStatus?
        do {
            status = try ListenStatus.load(from: paths.status)
        } catch {
            return DoctorCheck(
                name: name,
                message: "the listener report cannot be read: \(DisplayText.clean("\(error)"))",
                fix: "start the listener with coral install")
        }
        guard let status else {
            return DoctorCheck(
                name: name, message: "the listener has not reported",
                fix: "start the listener with coral install")
        }
        if status.isStale(at: now) {
            return DoctorCheck(
                name: name, message: "the listener report is stale (older than 120 seconds)",
                fix: "check that the listener is running (coral install)")
        }
        switch status.permission {
        case .granted:
            return DoctorCheck(name: name, message: "permission for LuLu only is granted")
        case .missing:
            let since = status.permissionLostSince.map { " since \(DisplayText.time(unixDate($0)))" } ?? ""
            return DoctorCheck(
                name: name, message: "permission for LuLu is missing\(since)",
                fix: "run coral permission and allow Coral for LuLu only")
        case .unknown:
            return DoctorCheck(
                name: name, message: "permission for LuLu is unknown",
                fix: "run coral permission and allow Coral for LuLu only")
        }
    }

    private static func unixDate(_ seconds: Int) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    private static func notificationCheck(sources: DoctorSources) async -> DoctorCheck {
        let name = "notifications"
        switch await sources.notificationStatus() {
        case .authorized:
            return DoctorCheck(name: name, message: "notifications are authorized")
        case .denied:
            return DoctorCheck(
                name: name, message: "notifications are denied",
                fix: "run coral notify on inside Coral.app and allow notifications")
        case .notDetermined:
            return DoctorCheck(
                name: name, message: "notifications are not determined",
                fix: "run coral notify on inside Coral.app and allow notifications")
        case .unavailable:
            return DoctorCheck(
                name: name, message: "notifications are not available outside Coral.app",
                fix: "run coral doctor from the installed Coral.app (coral install)")
        }
    }

    private static func judgeCallCheck(
        omp: String, model: String, found: Bool, sources: DoctorSources
    ) async -> DoctorCheck {
        let name = "judge call"
        guard found else {
            return DoctorCheck(
                name: name, message: "one live judge call was not tried (judge program not found)",
                fix: "install the judge (omp) or set [judge] omp in the policy")
        }
        let judge = sources.makeJudge(omp, model)
        let query = JudgeQuery(
            program: "coral doctor", path: "coral doctor", signer: .unsigned, host: "example.com",
            port: 443, statement: "", about: "")
        let outcomes = await judge.judge([query])
        if let gateway = judge as? JudgeGateway { await gateway.shutdown() }
        switch outcomes.first {
        case .scores:
            return DoctorCheck(
                name: name, message: "one live judge call answered (model \(DisplayText.clean(model)))")
        case .failed(let message), .dropped(let message):
            return DoctorCheck(
                name: name, message: "one live judge call failed: \(DisplayText.clean(message))",
                fix: "check the judge program and its model")
        case nil:
            return DoctorCheck(
                name: name, message: "one live judge call gave no answer",
                fix: "check the judge program and its model")
        }
    }

    private static func judgeBlockCheck(
        ompName: String, modelName: String, ompPath: String?, rules: [LuLuRule]?,
        signing: any SigningChecking
    ) -> DoctorCheck {
        let name = "no LuLu block on the judge"
        guard let model = modelHost(of: modelName) else {
            return DoctorCheck(
                name: name,
                message: "judge block check skipped (model \(DisplayText.clean(modelName)) names no host)")
        }
        guard let rules else {
            return DoctorCheck(
                name: name, message: "the judge block check could not read LuLu's rules",
                fix: "check that LuLu is installed and its rules file is readable")
        }
        let judgePath = ompPath ?? ompName
        let key = judgeKey(path: judgePath, signing: signing)
        guard
            let rule = blockingRule(
                rules: rules, judgePath: judgePath, judgeKey: key, modelHost: model.host,
                modelPort: model.port)
        else {
            return DoctorCheck(
                name: name, message: "no LuLu block rule stops the judge from \(model.host)")
        }
        return DoctorCheck(
            name: name,
            message:
                "a LuLu block rule stops the judge program from \(model.host): "
                + "\(DisplayText.clean(rule.path)) to \(DisplayText.clean(rule.host)):\(DisplayText.clean(rule.port))",
            fix: "delete or disable that rule in LuLu's Rules window")
    }

    /// LuLu's key for the judge program: a signed program is its signing identifier (and leaf
    /// for a developer); anything else is its path.
    static func judgeKey(path: String, signing: any SigningChecking) -> String {
        guard path.contains("/"),
            case .signed(let info) = signing.staticInfo(
                at: URL(filePath: path), strict: false, requirement: nil, enumerateSlices: false),
            let identifier = info.identifier, !identifier.isEmpty
        else { return path }
        if info.isAdHoc { return path }
        switch signingSigner(info) {
        case .apple:
            return identifier
        case .developer(let leaf):
            return leaf.isEmpty ? identifier : "\(identifier):\(leaf)"
        case .adHoc, .unsigned:
            return path
        }
    }

    private static func signingSigner(_ info: SigningInfo) -> Signer {
        if info.isAdHoc { return .adHoc }
        guard let leaf = info.certificates.first else { return .developer("") }
        if leaf == "Apple" || info.identifier?.hasPrefix("com.apple.") == true { return .apple }
        return .developer(leaf)
    }

    /// The first enabled permanent block rule that stops this judge program from this host.
    /// Program match: the same key, the exact path, its folder or `folder/*`, the bundle
    /// holding it, or its file name. A sibling folder is not a match.
    public static func blockingRule(
        rules: [LuLuRule], judgePath: String, judgeKey: String, modelHost: String, modelPort: UInt16
    ) -> LuLuRule? {
        let folder = (judgePath as NSString).deletingLastPathComponent
        let bundle = bundlePath(of: judgePath)
        let fileName = (judgePath as NSString).lastPathComponent
        return rules.first { rule in
            guard rule.action == .block, !rule.disabled, !rule.temporary,
                rule.expiration == nil, rule.pid == nil
            else { return false }
            let programMatches =
                (!judgeKey.isEmpty && rule.key == judgeKey)
                || rule.path == judgePath
                || rule.path == folder
                || rule.path == folder + "/*"
                || (bundle != nil && rule.path == bundle)
                || rule.path == fileName
                || rule.name == fileName
            guard programMatches else { return false }
            guard rule.port == "*" || rule.port == String(modelPort) else { return false }
            return hostCovers(pattern: rule.host, host: modelHost)
        }
    }

    private static func bundlePath(of path: String) -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        var current = ""
        for part in parts {
            current += "/" + part
            if part.hasSuffix(".app") { return current }
        }
        return nil
    }

    /// Whether a LuLu rule host pattern covers the model host: `*`, an exact name, a leading
    /// `*.`, or a pattern value (anchors, escapes, `*` globs) as in the related-host rules.
    static func hostCovers(pattern: String, host: String) -> Bool {
        let pattern = normalizedHost(pattern)
        let host = normalizedHost(host)
        if pattern == "*" { return true }
        if pattern == host { return true }
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            return host == suffix || host.hasSuffix("." + suffix)
        }
        var value = pattern
        if value.hasPrefix("^") { value.removeFirst() }
        if value.hasSuffix("$") { value.removeLast() }
        value = value.replacingOccurrences(of: "\\.", with: ".")
        if value == host { return true }
        if value.contains("*") { return glob(value, host) }
        if let star = value.lastIndex(of: "*") {
            return host.hasSuffix(String(value[value.index(after: star)...]))
        }
        return false
    }

    private static func glob(_ pattern: String, _ value: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false)
        var rest = Substring(value)
        for (index, part) in parts.enumerated() {
            if part.isEmpty { continue }
            if index == 0 {
                guard rest.hasPrefix(part) else { return false }
                rest = rest.dropFirst(part.count)
            } else if index == parts.count - 1 {
                return rest.hasSuffix(part)
            } else {
                guard let range = rest.range(of: String(part)) else { return false }
                rest = rest[range.upperBound...]
            }
        }
        return parts.last?.isEmpty == true || rest.hasSuffix(parts.last ?? "")
    }

    private static func entryWarnings(_ policy: Policy) -> [String] {
        var warnings: [String] = []
        for entry in policy.allow {
            let reason = DisplayText.quotable(entry.reason)
            if !entry.programs.isEmpty, entry.signer == nil {
                warnings.append(
                    "allow entry \"\(reason)\" names a program by path without a signer: "
                        + "a signed copy at that path is not covered; add signer "
                        + "(and require_signer to pin the path)")
            }
            if entry.anyHost {
                warnings.append(
                    "allow entry \"\(reason)\" has any_host = true: it covers every host and "
                        + "address, and a program block on a host name does not catch the same "
                        + "server by bare address unless a name is recovered")
            }
        }
        return warnings
    }

    /// The text form: one `ok:` or `problem: ... - fix: ...` line per check, then warnings,
    /// then the summary when anything is wrong.
    public static func text(_ result: DoctorResult) -> String {
        var lines = result.checks.map(\.line)
        lines.append(contentsOf: result.warnings.map { "warning: \($0)" })
        if result.problemCount > 0 {
            lines.append("doctor found \(result.problemCount) problem(s)")
        }
        return lines.joined(separator: "\n")
    }
}
