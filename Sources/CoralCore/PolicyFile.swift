import Foundation

/// Why a policy file does not load, with the table and entry number it is about.
public struct PolicyError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public enum Undecided: String, Hashable, Sendable {
    case leave
    case allowAll = "allow_all"
}

public struct Cutoffs: Hashable, Sendable {
    public var blockTelemetry = 0.75
    public var blockForbidden = 0.70
    public var allowTelemetryMax = 0.10
    public var allowForbiddenMax = 0.25
    public var allowExpectedMin = 0.75
    public var allowKnownMin = 0.90
}

public struct JudgeSettings: Hashable, Sendable {
    public var omp = "omp"
    public var model = "@judge"
    public var timeoutSeconds = 20
}

/// One item of an entry's `hosts`.
public enum HostPattern: Hashable, Sendable {
    /// `*`, on block entries only.
    case any
    /// A name, which also covers its subdomains. `*.name` means the same.
    case name(String)
    case address(IPAddress)
    /// The first `prefix` bits of 4 or 16 bytes.
    case range(bytes: [UInt8], prefix: Int)
}

/// One item of `programs`, with `~` already expanded.
public struct PathPattern: Hashable, Sendable {
    /// nil for an entry that can never match: relative, containing `..`, or without components.
    let components: [String]?
}

public struct PolicyEntry: Hashable, Sendable {
    public var reason: String
    public var hosts: [HostPattern]
    public var programs: [PathPattern]
    public var signer: String?
    public var ports: [ClosedRange<UInt16>]
    public var expiresHours: Int?
    public var requireSigner: Bool
    public var bundleIDs: [String]
    public var overGeneralBlocks: Bool
    public var anyHost: Bool

    /// Names a program or signer, as opposed to matching every program.
    public var isNamed: Bool { !programs.isEmpty || signer != nil }
}

public struct AboutEntry: Hashable, Sendable {
    public var programs: [PathPattern]
    public var text: String
    public var signer: String?
}

/// The owner's policy, completely checked.
public struct Policy: Sendable {
    public private(set) var statement = ""
    public private(set) var onUndecided = Undecided.leave
    public private(set) var sharedHosts: [String] = []
    public private(set) var judge = JudgeSettings()
    public private(set) var cutoffs = Cutoffs()
    public private(set) var block: [PolicyEntry] = []
    public private(set) var allow: [PolicyEntry] = []
    public private(set) var about: [AboutEntry] = []
    /// Keys of old files that are present and have no effect.
    public private(set) var oldKeys: [String] = []
    /// Of the bytes this policy was read from.
    public let fingerprint: String

    /// `home` replaces `~` in program paths and at the start of `judge.omp`.
    public init(data: Data, home: String) throws(PolicyError) {
        fingerprint = Fingerprint.of(bytes: data)
        guard let text = String(validating: data, as: UTF8.self) else {
            throw PolicyError("the file is not UTF-8 text")
        }
        var root = try StrictTable.document(text)
        do {
            try read(&root, home: home)
            try root.finish()
        } catch let error as PolicyError {
            throw error
        } catch {
            throw PolicyError("\(error)")
        }
    }

    private mutating func read(_ root: inout StrictTable, home: String) throws {
        try readOldKeys(&root)
        statement = try root.string("statement") ?? ""
        if let word = try root.string("on_undecided") {
            guard let value = Undecided(rawValue: word) else {
                throw PolicyError("on_undecided must be \"leave\" or \"allow_all\", not \"\(word)\"")
            }
            onUndecided = value
        }
        sharedHosts = try root.strings("shared_hosts").map(sharedSuffix)
        if var table = try root.table("judge") {
            judge = try judgeSettings(&table, home: home)
        }
        if var table = try root.table("cutoffs") {
            cutoffs = try readCutoffs(&table)
        }
        block = try root.tables("block").map { try policyEntry($0, allow: false, home: home) }
        allow = try root.tables("allow").map { try policyEntry($0, allow: true, home: home) }
        about = try root.tables("about").map { try aboutEntry($0, home: home) }
    }

    private mutating func readOldKeys(_ root: inout StrictTable) throws {
        if let mode = try root.string("mode") {
            guard ["watch", "manual", "auto"].contains(mode) else {
                throw PolicyError("mode must be \"watch\", \"manual\" or \"auto\"")
            }
            oldKeys.append("mode")
        }
        if let hours = try root.integer("auto_interval_hours") {
            guard hours >= 1 else { throw PolicyError("auto_interval_hours must be at least 1") }
            oldKeys.append("auto_interval_hours")
        }
        if try root.bool("listen_act") != nil {
            oldKeys.append("listen_act")
        }
    }
}

/// The last policy that loaded, and why the file does not load now.
public struct PolicyStore: Sendable {
    public private(set) var policy: Policy?
    public private(set) var problem: String?
    private let home: String
    /// The last text parsed and what came of it. The listener reads the file at every tick, and
    /// parsing a large policy each time is most of its idle work.
    private var parsed: (data: Data, problem: String?)?

    public init(home: String) {
        self.home = home
    }

    /// The policy to press by: none while the file does not load.
    public var actingPolicy: Policy? { problem == nil ? policy : nil }

    public var status: PolicyStatus {
        PolicyStatus(fingerprint: policy?.fingerprint ?? "", problem: problem)
    }

    public mutating func load(_ data: Data) {
        if let parsed, parsed.data == data {
            problem = parsed.problem
            return
        }
        do {
            policy = try Policy(data: data, home: home)
            problem = nil
        } catch {
            problem = error.description
        }
        parsed = (data, problem)
    }

    /// The file is missing or could not be read.
    public mutating func fail(_ problem: String) {
        self.problem = problem
    }
}

private func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
}

private func sharedSuffix(_ text: String) throws -> String {
    var suffix = normalizedHost(trimmed(text))
    if suffix.hasPrefix("*.") { suffix.removeFirst(2) }
    guard !suffix.isEmpty, suffix != "*", !suffix.contains("/") else {
        throw PolicyError("shared_hosts entry \"\(text)\" is not a host suffix")
    }
    return suffix
}

private func judgeSettings(_ table: inout StrictTable, home: String) throws -> JudgeSettings {
    var judge = JudgeSettings()
    judge.omp = try table.string("omp") ?? judge.omp
    judge.model = try table.string("model") ?? judge.model
    if let seconds = try table.integer("timeout_seconds") {
        guard seconds > 0 else { throw PolicyError("judge.timeout_seconds must be greater than zero") }
        guard seconds <= 300 else { throw PolicyError("judge.timeout_seconds must be at most 300") }
        judge.timeoutSeconds = Int(seconds)
    }
    guard !judge.omp.isEmpty, !trimmed(judge.model).isEmpty else {
        throw PolicyError("judge.omp and judge.model must not be empty")
    }
    if judge.omp.hasPrefix("~/") {
        let parts = pathComponents(home) + pathComponents(String(judge.omp.dropFirst(2)))
        judge.omp = "/" + parts.joined(separator: "/")
    }
    try table.finish()
    return judge
}

private func readCutoffs(_ table: inout StrictTable) throws -> Cutoffs {
    var cutoffs = Cutoffs()
    let keys: [(String, WritableKeyPath<Cutoffs, Double>)] = [
        ("block_telemetry", \.blockTelemetry), ("block_forbidden", \.blockForbidden),
        ("allow_telemetry_max", \.allowTelemetryMax), ("allow_forbidden_max", \.allowForbiddenMax),
        ("allow_expected_min", \.allowExpectedMin), ("allow_known_min", \.allowKnownMin),
    ]
    for (key, path) in keys {
        guard let value = try table.number(key) else { continue }
        guard (0...1).contains(value) else {
            throw PolicyError("cutoff \(key) must be within 0..=1, got \(value)")
        }
        cutoffs[keyPath: path] = value
    }
    try table.finish()
    return cutoffs
}

private func optionalSigner(_ table: inout StrictTable) throws -> String? {
    guard let signer = try table.string("signer").map(trimmed) else { return nil }
    guard !signer.isEmpty else { throw PolicyError("\(table.path): signer must not be empty") }
    return signer
}

private func programList(_ table: inout StrictTable) throws -> [String] {
    try table.strings("programs").map {
        let program = trimmed($0)
        guard !program.isEmpty else { throw PolicyError("\(table.path): program entries must not be empty") }
        return program
    }
}

private func aboutEntry(_ source: StrictTable, home: String) throws -> AboutEntry {
    var table = source
    let text = trimmed(try table.string("text") ?? "")
    let programs = try programList(&table)
    let signer = try optionalSigner(&table)
    try table.finish()
    guard !text.isEmpty else { throw PolicyError("\(table.path): entry must have text") }
    guard !programs.isEmpty else { throw PolicyError("\(table.path): entry needs at least one program") }
    return AboutEntry(programs: programs.map { pathPattern($0, home: home) }, text: text, signer: signer)
}

private func policyEntry(_ source: StrictTable, allow: Bool, home: String) throws -> PolicyEntry {
    var table = source
    let reason = trimmed(try table.string("reason") ?? "")
    let name = reason.isEmpty ? table.path : "\(table.path) (\(reason))"
    func fail(_ what: String) -> PolicyError { PolicyError("\(name): \(what)") }

    let hosts = try table.strings("hosts").map { text in
        let host = trimmed(text)
        guard let pattern = hostPattern(host) else { throw fail("invalid host \"\(text)\"") }
        if allow, matchesEveryHost(pattern) { throw fail("allow host \"\(text)\" matches everything") }
        return pattern
    }
    let programs = try programList(&table)
    let signer = try optionalSigner(&table)
    let ports = try table.strings("ports").map {
        guard let range = portRange($0) else { throw fail("invalid port \"\($0)\"") }
        return range
    }
    let hours = try table.integer("expires_hours")
    let requireSigner = try table.bool("require_signer") ?? false
    let bundleIDs = try table.strings("bundle_ids").map {
        let id = trimmed($0)
        guard !id.isEmpty, !id.contains(where: { $0.isWhitespace || $0 == "*" }) else {
            throw fail("bundle_ids entries must be exact bundle identifiers")
        }
        return id
    }
    let overGeneralBlocks = try table.bool("over_general_blocks")
    let anyHost = try table.bool("any_host")
    try table.finish()

    let named = !programs.isEmpty || signer != nil
    guard !reason.isEmpty else { throw fail("entry must have a reason") }
    guard !hosts.isEmpty || named else { throw fail("entry needs hosts, programs or signer") }
    if allow, let broad = programs.first(where: { matchesEveryProgram($0, home: home) }) {
        throw fail("allow program \"\(broad)\" matches everything")
    }
    if !bundleIDs.isEmpty && !named { throw fail("bundle_ids needs programs or signer") }
    if let hours {
        guard (1...23).contains(hours) else {
            throw fail("expires_hours must be between 1 and 23, got \(hours)")
        }
        guard allow else { throw fail("expires_hours is only meaningful on an allow entry") }
    }
    if requireSigner && (programs.isEmpty || signer == nil) {
        throw fail("require_signer needs both programs and a signer")
    }
    for (key, value) in [("over_general_blocks", overGeneralBlocks), ("any_host", anyHost)] where value != nil
    {
        guard allow else { throw fail("\(key) belongs on an allow entry") }
        guard named else { throw fail("\(key) needs a named program (programs or signer)") }
    }
    if anyHost == true && !hosts.isEmpty { throw fail("any_host cannot be combined with hosts") }
    return PolicyEntry(
        reason: reason, hosts: hosts, programs: programs.map { pathPattern($0, home: home) }, signer: signer,
        ports: ports, expiresHours: hours.map(Int.init), requireSigner: requireSigner, bundleIDs: bundleIDs,
        overGeneralBlocks: overGeneralBlocks ?? false, anyHost: anyHost ?? false)
}

/// `"443"` or `"lo-hi"`, digits only.
private func portRange(_ text: String) -> ClosedRange<UInt16>? {
    let bounds = trimmed(text).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map {
        $0.utf8.allSatisfy { (48...57).contains($0) } ? UInt16($0) : nil
    }
    guard let low = bounds.first ?? nil, let high = bounds.last ?? nil, low > 0, low <= high else {
        return nil
    }
    return low...high
}

/// nil for a host that is no name, address, range, `*` or `*.name`.
private func hostPattern(_ host: String) -> HostPattern? {
    if host == "*" { return .any }
    // Checked before any case folding, as in Names.validName: a non-ASCII host is refused rather
    // than folded onto an ASCII one.
    guard host.utf8.allSatisfy({ $0 < 128 }) else { return nil }
    if host.isEmpty || host.contains(where: \.isWhitespace) { return nil }
    if host.contains("/") { return rangeOf(host) }
    var name = normalizedHost(host)
    if let address = IPAddress(name) { return .address(address) }
    if name.hasPrefix("*.") { name.removeFirst(2) }
    guard !name.isEmpty, !name.hasSuffix("."), !name.contains("*") else { return nil }
    return .name(name)
}

func rangeOf(_ text: String) -> HostPattern? {
    let parts = text.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let address = IPAddress(parts[0]),
        parts[1].utf8.allSatisfy({ (48...57).contains($0) }), let prefix = Int(parts[1])
    else { return nil }
    var bytes = address.bytes
    if parts[0].contains(":") && address.isIPv4 {
        // IPv4-mapped text: a range inside the mapped block is an IPv4 range, a wider one is IPv6.
        if (96...128).contains(prefix) { return .range(bytes: bytes, prefix: prefix - 96) }
        bytes = [UInt8](repeating: 0, count: 10) + [0xff, 0xff] + bytes
    }
    guard prefix <= bytes.count * 8 else { return nil }
    return .range(bytes: bytes, prefix: prefix)
}

private func matchesEveryHost(_ pattern: HostPattern) -> Bool {
    switch pattern {
    case .any: true
    case .range(_, let prefix): prefix == 0
    case .name(let name): name == "~"
    case .address: false
    }
}

/// `~` and `~/…` are below `home`; `~//x` is `/x`.
private func expanded(_ program: String, home: String) -> String {
    if program == "~" { return home }
    guard program.hasPrefix("~/") else { return program }
    let rest = program.dropFirst(2)
    return rest.hasPrefix("/") ? String(rest) : "\(home)/\(rest)"
}

private func matchesEveryProgram(_ program: String, home: String) -> Bool {
    if ["*", "/", "~", "~/"].contains(program) { return true }
    return pathComponents(expanded(program, home: home)).allSatisfy { $0.allSatisfy { $0 == "*" } }
}

private func pathPattern(_ program: String, home: String) -> PathPattern {
    let path = expanded(program, home: home)
    let components = pathComponents(path)
    let usable = path.hasPrefix("/") && !components.isEmpty && !components.contains("..")
    return PathPattern(components: usable ? components : nil)
}

/// Without empty components and `.`.
func pathComponents(_ path: String) -> [String] {
    path.split(separator: "/").filter { $0 != "." }.map(String.init)
}
