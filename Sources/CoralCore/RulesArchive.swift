import Foundation

/// LuLu's rules archive (`NSKeyedArchiver`, binary) and what follows from its rules.
public enum RulesArchive {
    public static let largestFile = 16 << 20

    /// Every rule reachable from the root, in archive order, or an error. Never a part.
    public static func parse(_ bytes: [UInt8]) throws(ArchiveError) -> [LuLuRule] {
        try Archive(bytes).rules()
    }

    /// The owner's decisions among LuLu's rules: his own enabled, permanent ones. A rule that Coral saved
    /// and a broad Allow are not decisions; every Block is.
    public static func ownerChoices(_ rules: [LuLuRule], savedByCoral: Set<String>) -> [OwnerChoice] {
        var seen: Set<OwnerChoice> = []
        return rules.compactMap { rule in
            guard rule.kind == 3, !rule.disabled, !rule.temporary, !savedByCoral.contains(rule.uuid),
                rule.action == .block || !isBroad(rule)
            else { return nil }
            let choice = OwnerChoice(
                key: rule.key, path: rule.path, host: rule.host, port: rule.port, action: rule.action,
                expiration: rule.expiration)
            return seen.insert(choice).inserted ? choice : nil
        }
    }

    private static func isBroad(_ rule: LuLuRule) -> Bool {
        rule.port == "*" || rule.host.contains("*") || rule.host.contains("/")
    }

    // MARK: rules list

    /// The rules whose key, path, host or uuid contains `filter`, ignoring case.
    public static func filtered(_ rules: [LuLuRule], by filter: String?) -> [LuLuRule] {
        guard let needle = filter?.lowercased(), !needle.isEmpty else { return rules }
        return rules.filter { rule in
            [rule.key, rule.path, rule.host, rule.uuid].contains { $0.lowercased().contains(needle) }
        }
    }

    public static func listJSON(_ rules: [LuLuRule], timeZone: TimeZone = .current) -> String {
        if rules.isEmpty { return "[]\n" }
        let objects = rules.map { rule in
            let row = Row(rule, timeZone)
            let fields = [
                ("uuid", quoted(row.uuid)),
                ("key", quoted(row.key)),
                ("path", quoted(row.path)),
                ("name", quoted(row.name)),
                ("signer", quoted(row.signer)),
                ("host", quoted(row.host)),
                ("port", quoted(row.port)),
                ("action", quoted(rule.action.rawValue)),
                ("kind", quoted(row.kind)),
                ("match_type", quoted(row.matchType)),
                ("enabled", String(!rule.disabled)),
                ("created", String(rule.created)),
                ("scope", quoted(row.scope)),
                ("expires", quoted(row.expires)),
                ("pid", rule.pid.map(String.init) ?? "null"),
                ("endpoint_host", row.endpointHost.map(quoted) ?? "null"),
                ("unnamed_stored_fields", String(rule.unnamedStoredFields)),
            ]
            return "  {\n" + fields.map { "    \"\($0.0)\": \($0.1)" }.joined(separator: ",\n") + "\n  }"
        }
        return "[\n" + objects.joined(separator: ",\n") + "\n]\n"
    }

    /// Grouped by key, keys sorted, rules in archive order. Empty for no rules.
    public static func listText(_ rules: [LuLuRule], timeZone: TimeZone = .current) -> String {
        let groups = Dictionary(grouping: rules.map { ($0, Row($0, timeZone)) }) { $0.1.key }
        var text = ""
        for key in groups.keys.sorted() {
            text += "[\(key)]\n"
            for (rule, row) in groups[key] ?? [] {
                text += "  \(row.uuid) | \(rule.action.rawValue) | \(row.name) | host=\(row.host)"
                text += " port=\(row.port) | match=\(row.matchType)"
                text += " | \(rule.disabled ? "disabled" : "enabled") | signer=\(row.signer)\n"
                if row.path != key { text += "    path=\(row.path)\n" }
                let plain =
                    row.scope == "process" && row.expires == "never" && rule.pid == nil
                    && row.endpointHost == nil && !rule.unnamedStoredFields
                if plain { continue }
                text += "    scope=\(row.scope) expires=\(row.expires)"
                text += " pid_tie=\(rule.pid.map(String.init) ?? "none")"
                if let host = row.endpointHost { text += " endpoint_host=\(host)" }
                if rule.unnamedStoredFields { text += " other=\"has unnamed stored fields\"" }
                text += "\n"
            }
        }
        return text
    }

    /// The texts of one rule as both listings show them.
    private struct Row {
        let uuid, key, path, name, signer, host, port, kind, matchType, scope, expires: String
        /// nil when it says nothing that `host` does not.
        let endpointHost: String?

        init(_ rule: LuLuRule, _ timeZone: TimeZone) {
            uuid = DisplayText.clean(rule.uuid)
            key = DisplayText.clean(rule.key)
            path = DisplayText.clean(rule.path)
            name = DisplayText.clean(rule.name)
            signer = DisplayText.signer(rule.signer)
            host = DisplayText.clean(rule.host)
            port = DisplayText.clean(rule.port)
            kind =
                switch rule.kind {
                case 0: "default"
                case 1: "apple"
                case 2: "baseline"
                case 3: "user"
                case 4: "passive"
                case 5: "recent"
                default: "unknown(\(rule.kind))"
                }
            matchType =
                switch rule.matchType {
                case .exact: "exact"
                case .regex: "regex"
                case .cidr: "cidr"
                case .glob: "glob"
                case .other: "other"
                }
            scope =
                switch rule.scope {
                case nil, 0: "process"
                case 1: "endpoint"
                case 2: "also covers child processes"
                case let other?: "unknown(\(other))"
                }
            expires = rule.expiration.map { localTime($0, timeZone) } ?? "never"
            endpointHost =
                rule.endpointHost == rule.host ? nil : rule.endpointHost.map { DisplayText.clean($0) }
        }
    }

    private static func localTime(_ unix: Int, _ timeZone: TimeZone) -> String {
        if unix <= 0 { return "unknown" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute], from: Date(timeIntervalSince1970: Double(unix)))
        func two(_ value: Int?) -> String {
            let value = value ?? 0
            return value < 10 ? "0\(value)" : "\(value)"
        }
        return
            "\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day)) \(two(parts.hour)):\(two(parts.minute))"
    }

    /// Cleaned text holds no control characters, so only these two need escaping.
    private static func quoted(_ text: String) -> String {
        "\"" + text.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"") + "\""
    }
}

/// Seconds between the Unix epoch and 2001-01-01.
private let plistEpoch = 978_307_200.0

private let namedFields: Set<String> = [
    "key", "uuid", "pid", "path", "name", "csInfo", "endpointAddr", "endpointHost", "endpointPort",
    "isEndpointAddrRegex", "type", "scope", "action", "isDisabled", "creation", "expiration", "$class",
]

private struct Archive {
    typealias Object = BinaryPlist.Object
    let plist: BinaryPlist
    /// References of `$objects`, indexed by UID.
    let objects: [Int]
    let root: Int

    init(_ bytes: [UInt8]) throws(ArchiveError) {
        let plist = try BinaryPlist(bytes)
        self.plist = plist
        guard case .dictionary(let keys, let values) = try plist.object(plist.top) else {
            throw .wrongRoot("archive is not a dictionary")
        }
        var top: [String: Int] = [:]
        for (key, value) in zip(keys, values) {
            guard case .string(let name) = try plist.object(key) else {
                throw .wrongRoot("top key is not a string")
            }
            top[name] = value
        }
        guard let ref = top["$objects"], case .array(let objects) = try plist.object(ref),
            let first = objects.first, case .string("$null") = try plist.object(first)
        else { throw .wrongRoot("$objects is missing or does not start with $null") }
        self.objects = objects
        if let ref = top["$archiver"] {
            guard case .string("NSKeyedArchiver") = try plist.object(ref) else {
                throw .wrongRoot("unsupported archiver")
            }
        }
        guard let ref = top["$top"], case .dictionary(let topKeys, let topValues) = try plist.object(ref)
        else { throw .wrongRoot("$top is missing or not a dictionary") }
        var root: Int?
        for (key, value) in zip(topKeys, topValues) {
            guard case .string(let name) = try plist.object(key) else {
                throw .wrongRoot("$top key is not a string")
            }
            if name == "root", case .uid(let uid) = try plist.object(value) {
                root = uid
            }
        }
        guard let root, root > 0, root < objects.count,
            case .dictionary = try plist.object(objects[root])
        else { throw .wrongRoot("$top.root is not a UID of a dictionary") }
        self.root = root
    }

    // MARK: resolving

    /// Follows a UID chain. nil is `$null`.
    func resolve(_ ref: Int, _ context: String) throws(ArchiveError) -> (ref: Int, object: Object)? {
        var ref = ref
        var seen: Set<Int> = []
        while true {
            let object = try plist.object(ref)
            guard case .uid(let uid) = object else { return (ref, object) }
            if uid == 0 { return nil }
            guard uid < objects.count else { throw .invalid("\(context): dangling UID \(uid)") }
            guard seen.insert(uid).inserted else { throw .invalid("\(context): UID cycle") }
            ref = objects[uid]
        }
    }

    func value(_ ref: Int?, _ context: String) throws(ArchiveError) -> Object? {
        guard let ref else { return nil }
        return try resolve(ref, context)?.object
    }

    func key(_ ref: Int, _ context: String) throws(ArchiveError) -> String {
        guard case .string(let name) = try plist.object(ref) else {
            throw .invalid("\(context): dictionary key is not a string")
        }
        return name
    }

    /// Entries of a plain or an archived (`NS.keys`/`NS.objects`) dictionary, in stored order.
    func entries(_ object: Object, _ context: String) throws(ArchiveError) -> [(String, Int)] {
        guard case .dictionary(let keys, let values) = object else {
            throw .invalid("\(context): expected a dictionary")
        }
        var plain: [(String, Int)] = []
        plain.reserveCapacity(keys.count)
        for (ref, value) in zip(keys, values) { plain.append((try key(ref, context), value)) }
        let archivedKeys = plain.first { $0.0 == "NS.keys" }?.1
        let archivedValues = plain.first { $0.0 == "NS.objects" }?.1
        if archivedKeys == nil, archivedValues == nil { return plain }
        guard case .array(let names)? = try value(archivedKeys, context),
            case .array(let items)? = try value(archivedValues, context), names.count == items.count
        else { throw .invalid("\(context): damaged archived dictionary") }
        var result: [(String, Int)] = []
        result.reserveCapacity(names.count)
        for (name, item) in zip(names, items) {
            guard case .string(let name)? = try value(name, context) else {
                throw .invalid("\(context): dictionary key is not a string")
            }
            result.append((name, item))
        }
        return result
    }

    func integer(_ object: Object, _ context: String) throws(ArchiveError) -> Int {
        switch object {
        case .int(let value): return value
        case .real(let value):
            if let exact = Int(exactly: value) { return exact }
        case .dictionary:
            // An NSNumber kept as a dictionary; only a plain number may follow (no recursion).
            for (key, ref) in try entries(object, context)
            where ["NS.number", "number", "NS.value", "value"].contains(key) {
                switch try value(ref, context) {
                case .int(let value): return value
                case .real(let value):
                    if let exact = Int(exactly: value) { return exact }
                default: break
                }
                break
            }
        default: break
        }
        throw .invalid("\(context): expected a number")
    }

    /// Unix seconds. A bare number counts from 2001-01-01.
    func date(_ object: Object, _ context: String) throws(ArchiveError) -> Int {
        let seconds: Double
        switch object {
        case .date(let value): seconds = value
        case .int(let value): seconds = Double(value)
        case .real(let value): seconds = value
        case .dictionary:
            guard let ref = try entries(object, context).first(where: { $0.0 == "NS.time" })?.1 else {
                throw .invalid("\(context): NSDate has no NS.time")
            }
            switch try value(ref, context) {
            case .int(let value): seconds = Double(value)
            case .real(let value): seconds = value
            case .date(let value): seconds = value
            default: throw .invalid("\(context): NS.time is not a number")
            }
        default: throw .invalid("\(context): expected an NSDate")
        }
        guard let unix = Int(exactly: (plistEpoch + seconds).rounded(.towardZero)) else {
            throw .invalid("\(context): date is out of range")
        }
        return unix
    }

    // MARK: walking

    /// A `$class` that does not lead to a class name fails the read: skipping it could skip a rule.
    func isRule(keys: [Int], values: [Int], _ context: String) throws(ArchiveError) -> Bool {
        for (name, ref) in zip(keys, values) where try key(name, context) == "$class" {
            guard case .dictionary(let names, let items)? = try value(ref, context) else {
                throw .invalid("\(context): damaged class reference")
            }
            for (name, item) in zip(names, items) where try key(name, context) == "$classname" {
                guard case .string(let className)? = try value(item, context) else { break }
                return className == "Rule"
            }
            throw .invalid("\(context): class without a name")
        }
        return false
    }

    /// Every `Rule` reachable from the root, depth first. Each object is visited once, so shared and
    /// self-containing objects cost nothing extra. Dangling UIDs are reported after the rules are
    /// decoded, so a dangling field is named after its rule.
    func rules() throws(ArchiveError) -> [LuLuRule] {
        var found: [Int] = []
        var dangling: Int?
        var visited = [Bool](repeating: false, count: plist.count)
        var stack = [objects[root]]
        while let ref = stack.popLast() {
            if visited[ref] { continue }
            visited[ref] = true
            switch try plist.object(ref) {
            case .array(let items): stack.append(contentsOf: items.reversed())
            case .dictionary(let keys, let values):
                if try isRule(keys: keys, values: values, "object \(ref)") { found.append(ref) }
                stack.append(contentsOf: values.reversed())
                stack.append(contentsOf: keys.reversed())
            case .uid(let uid) where uid != 0:
                // A chain of UIDs that repeats a slot can never be resolved, wherever it is reached.
                var chain = uid
                var seen: Set<Int> = []
                while true {
                    guard seen.insert(chain).inserted else { throw .invalid("UID cycle") }
                    guard chain < objects.count else {
                        if dangling == nil { dangling = chain }
                        break
                    }
                    guard case .uid(let next) = try plist.object(objects[chain]), next != 0 else { break }
                    chain = next
                }
                if uid < objects.count { stack.append(objects[uid]) }
            default: break
            }
        }
        var rules: [LuLuRule] = []
        rules.reserveCapacity(found.count)
        for ref in found { rules.append(try decode(ref)) }
        if let dangling { throw .invalid("dangling UID \(dangling) reachable from root") }
        return rules
    }

    // MARK: one rule

    func decode(_ ref: Int) throws(ArchiveError) -> LuLuRule {
        var context = "rule object \(ref)"
        var fields: [String: Int] = [:]
        for (key, value) in try entries(plist.object(ref), context) { fields[key] = value }

        func optional(_ name: String) throws(ArchiveError) -> Object? {
            try value(fields[name], "\(context): field '\(name)'")
        }
        func required(_ name: String) throws(ArchiveError) -> Object {
            guard let object = try optional(name) else {
                throw .invalid("\(context): missing required field '\(name)'")
            }
            return object
        }
        func string(_ name: String) throws(ArchiveError) -> String {
            guard case .string(let text) = try required(name) else {
                throw .invalid("\(context): field '\(name)' is not a string")
            }
            return text
        }

        let uuid = try string("uuid")
        context = "rule \(uuid)"
        let key = try string("key")
        let path = try string("path")
        // LuLu can store a non-string name (a malformed CFBundleName).
        let name: String
        if case .string(let text)? = try? optional("name") { name = text } else { name = lastComponent(path) }
        let host = try string("endpointAddr")
        let port: String
        switch try required("endpointPort") {
        case .string(let text): port = text
        case let other: port = String(try integer(other, "\(context): field 'endpointPort'"))
        }
        let kind = try integer(required("type"), "\(context): field 'type'")
        let action = try integer(required("action"), "\(context): field 'action'")
        guard action == 0 || action == 1 else {
            throw .invalid("\(context): invalid action \(action) (expected 0 or 1)")
        }
        let disabled: Bool
        switch try optional("isDisabled") {
        case nil: disabled = false
        case .bool(let value): disabled = value
        case let other?: disabled = try integer(other, "\(context): field 'isDisabled'") != 0
        }
        let pid = (try? optional("pid")).flatMap { try? integer($0, context) }
        let expiration = (try? optional("expiration")).flatMap { try? date($0, context) }
        // A stored pid or expiration makes the rule temporary even when unreadable.
        let hasPid = try optional("pid") != nil
        let hasExpiration = try optional("expiration") != nil
        let created = try date(required("creation"), "\(context): field 'creation'")
        let scope = (try? optional("scope")).map { (try? integer($0, context)) ?? -1 }
        var endpointHost: String?
        if case .string(let text)? = try optional("endpointHost") { endpointHost = text }
        let signer = try signer(fields["csInfo"], "\(context): field 'csInfo'")

        // Many rules may share one long string; what is handed on is limited as a whole.
        let authority = if case .developer(let text) = signer { text } else { "" }
        for text in [uuid, key, path, name, host, port, authority, endpointHost ?? ""] {
            try plist.spend(text.utf8.count)
        }

        return LuLuRule(
            uuid: uuid, key: key, path: path, name: name, signer: signer, host: host, port: port,
            action: action == 1 ? .allow : .block, kind: kind,
            matchType: matchType(fields["isEndpointAddrRegex"], host: host), disabled: disabled,
            created: created, scope: scope, expiration: expiration, pid: pid,
            temporary: hasPid || hasExpiration, endpointHost: endpointHost,
            unnamedStoredFields: fields.keys.contains { !namedFields.contains($0) })
    }

    func signer(_ ref: Int?, _ context: String) throws(ArchiveError) -> Signer {
        guard let info = try value(ref, context) else { return .unsigned }
        var fields: [String: Int] = [:]
        for (key, value) in try entries(info, context) { fields[key] = value }
        guard let status = try value(fields["signatureStatus"], context),
            try integer(status, context) == 0,
            let signer = try value(fields["signatureSigner"], context)
        else { return .unsigned }
        switch try integer(signer, context) {
        case 1: return .apple
        case 4: return .adHoc
        case 2, 3: break
        default: return .unsigned
        }
        guard var list = try value(fields["signatureAuthorities"], context) else { return .developer("") }
        // An archived array is a dictionary holding `NS.objects`.
        if case .dictionary(let keys, let values) = list {
            for (name, ref) in zip(keys, values) where try key(name, context) == "NS.objects" {
                if let items = try value(ref, context) { list = items }
            }
        }
        guard case .array(let items) = list else { throw .invalid("\(context): expected an array") }
        guard let first = items.first, let leaf = try value(first, context) else { return .developer("") }
        guard case .string(let name) = leaf else {
            throw .invalid("\(context): signatureAuthorities[0] is not a string")
        }
        return .developer(name)
    }

    /// LuLu's `isEndpointAddrRegex`, failing closed (as a pattern) on anything unreadable.
    func matchType(_ ref: Int?, host: String) -> MatchType {
        guard let ref else { return derivedMatchType(host) }
        switch try? plist.object(ref) {
        case .uid:
            do {
                switch try value(ref, "match type") {
                case .bool(let value): return value ? .regex : .exact
                case nil: return .regex
                case let object?:
                    switch try integer(object, "match type") {
                    case 0: return .exact
                    case 1: return .regex
                    case 2: return .cidr
                    case 3: return .glob
                    case let other: return .other(other)
                    }
                }
            } catch {
                return .regex
            }
        case .bool(let value): return value ? .regex : .exact
        case .int(0): return derivedMatchType(host)
        default: return .regex
        }
    }
}

/// LuLu's `endpointTypeForAddress`.
private func derivedMatchType(_ address: String) -> MatchType {
    if address.isEmpty || address == "*" { return .exact }
    if address.contains(where: { "\\()[]{}|^$+?".contains($0) }) { return .regex }
    if address.contains("*") { return .glob }
    return isAddressRange(address) ? .cidr : .exact
}

/// A CIDR prefix or an `ip - ip` range.
private func isAddressRange(_ text: String) -> Bool {
    let parts = text.split(separator: "/", omittingEmptySubsequences: false)
    if parts.count == 2, IPAddress(parts[0]) != nil, parts[1].first?.isNumber == true,
        let prefix = Int(parts[1]), prefix <= (parts[0].contains(":") ? 128 : 32)
    {
        return true
    }
    let ends = text.split(separator: " - ", maxSplits: 1, omittingEmptySubsequences: false)
    return ends.count == 2 && ends.allSatisfy { IPAddress($0.trimmingCharacters(in: .whitespaces)) != nil }
}

private func lastComponent(_ path: String) -> String {
    path.split(separator: "/").last.map(String.init) ?? path
}
