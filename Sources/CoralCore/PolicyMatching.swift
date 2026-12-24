import Foundation

/// A fixed answer: steps 1 to 7 of the order of decision.
public struct PolicyMatch: Hashable, Sendable {
    /// In the order of decision: the lower one wins.
    public enum Step: Int, Comparable, Sendable {
        case programBlock = 1
        case ownerBlock, priorityAllow, generalBlock, allow, ownerAllow, relatedOwnerBlock

        public static func < (left: Step, right: Step) -> Bool { left.rawValue < right.rawValue }
    }

    public var step: Step
    public var decision: Decision
    /// The recovered name decided, not the address.
    public var byName: Bool
}

/// Trimmed, then in the form hosts are compared in.
private func trimmedHost(_ text: String) -> String {
    normalizedHost(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// One exact name or address: not empty, not `unknown`, no pattern, range or empty label.
public func isExactHost(_ shown: String) -> Bool {
    let host = trimmedHost(shown)
    if IPAddress(host) != nil { return true }
    return !host.isEmpty && host != "unknown" && !host.hasPrefix(".") && !host.contains("..")
        && !host.contains { $0.isWhitespace || $0 == "/" || $0 == ":" || patternCharacters.contains($0) }
}

private let patternCharacters: Set<Character> = [
    "*", "^", "$", "[", "]", "(", ")", "\\", "+", "?", "|", "{", "}",
]

private let builtInSharedHosts = """
    amazonaws.com cloudfront.net core.windows.net cloudapp.azure.com on.aws r2.cloudflarestorage.com
    firebaseio.com firebasestorage.googleapis.com loca.lt hooks.slack.com discord.com api.telegram.org
    azurewebsites.net azureedge.net trafficmanager.net cloudapp.net storage.googleapis.com appspot.com
    run.app web.app firebaseapp.com workers.dev pages.dev r2.dev vercel.app netlify.app herokuapp.com
    heroku.com fly.dev onrender.com render.com ngrok.io ngrok-free.app ngrok.app trycloudflare.com
    github.io gitlab.io bitbucket.io akamaiedge.net edgekey.net edgesuite.net akamaized.net fastly.net
    fastlylb.net webhook.site requestbin.com hookbin.com pipedream.net pastebin.com hastebin.com
    ghostbin.com localtunnel.me localhost.run serveo.net deno.dev replit.dev glitch.me railway.app
    supabase.co digitaloceanspaces.com linodeobjects.com backblazeb2.com
    """.split(whereSeparator: \.isWhitespace).map(String.init)

extension Policy {
    /// The first of steps 1 to 7 that matches, or nil. `host` is what the alert shows; anything but one
    /// exact name or address matches nothing. With a `recoveredName` for a shown address, both are tried
    /// and the higher step wins, the address on a tie. The rule always covers the shown host.
    public func match(
        program: Program, host: String, recoveredName: String? = nil, port: UInt16,
        ownerChoices: [OwnerChoice], now: Date
    ) -> PolicyMatch? {
        guard isExactHost(host) else { return nil }
        let request = Request(
            program: program, shownAddress: IPAddress(normalizedHost(host)), port: port,
            ownerChoices: ownerChoices, now: now)
        let shown = first(for: Host(host), in: request)
        guard request.shownAddress != nil, let name = recoveredName, isExactHost(name),
            var named = first(for: Host(name), in: request),
            shown.map({ named.step < $0.step }) ?? true
        else { return shown }
        named.byName = true
        return named
    }

    /// The text of the first `[[about]]` for this program, else empty.
    public func about(for program: Program) -> String {
        let entry = about.first { entry in
            entry.programs.contains { $0.matches(program.path, strict: false) }
                && (program.key == program.path || entry.signer.map { signs($0, program) } == true)
        }
        return entry?.text ?? ""
    }

    /// Anyone can rent a name like this one.
    public func isSharedHost(_ host: String) -> Bool {
        let host = normalizedHost(host)
        return builtInSharedHosts.contains { isWithin(host, $0) }
            || sharedHosts.contains { isWithin(host, $0) }
    }

    private func first(for host: Host, in request: Request) -> PolicyMatch? {
        func entryMatch(_ entries: [PolicyEntry], _ step: PolicyMatch.Step, named: Bool?) -> PolicyEntry? {
            entries.first { entry in
                if let named, entry.isNamed != named { return false }
                return entry.covers(host) && entry.covers(port: request.port)
                    && entry.covers(request.program, allow: step == .priorityAllow || step == .allow)
            }
        }
        if let entry = entryMatch(block, .programBlock, named: true) {
            return blocked(.programBlock, .policy, entry.reason)
        }
        if ownerBlocks(host, in: request) {
            return blocked(.ownerBlock, .owner, "you blocked this connection")
        }
        let allowed = allow.filter { !($0.hosts.isEmpty && !$0.anyHost && refusesBare(host, request)) }
        if let entry = entryMatch(allowed.filter(\.overGeneralBlocks), .priorityAllow, named: nil) {
            return allowedByEntry(entry, .priorityAllow, request)
        }
        if let entry = entryMatch(block, .generalBlock, named: false) {
            return blocked(.generalBlock, .policy, entry.reason)
        }
        if let entry = entryMatch(allowed.filter { !$0.overGeneralBlocks }, .allow, named: nil) {
            return allowedByEntry(entry, .allow, request)
        }
        if let choice = request.ownerChoices.first(where: {
            $0.action == .allow && $0.isFor(request.program) && $0.port == String(request.port)
                && trimmedHost($0.host) == host.text
        }) {
            return allowedByOwner(choice, request)
        }
        if request.ownerChoices.contains(where: {
            $0.action == .block && $0.isFor(request.program) && host.isRelated(to: $0.host)
        }) {
            return blocked(.relatedOwnerBlock, .owner, "you blocked this host before")
        }
        return nil
    }

    private func ownerBlocks(_ host: Host, in request: Request) -> Bool {
        request.ownerChoices.contains {
            $0.action == .block && $0.isFor(request.program)
                && ($0.port == String(request.port) || $0.port == "*") && trimmedHost($0.host) == host.text
        }
    }

    /// A program with hosts it may not reach gets no host-less allow for an address: it could be one of them.
    private func refusesBare(_ host: Host, _ request: Request) -> Bool {
        host.address != nil
            && block.contains { !$0.hosts.isEmpty && $0.isNamed && $0.covers(request.program, allow: false) }
    }

    private func blocked(_ step: PolicyMatch.Step, _ source: Source, _ reason: String) -> PolicyMatch {
        PolicyMatch(
            step: step, decision: Decision(verdict: .block, source: source, reason: reason), byName: false)
    }

    private func allowedByEntry(
        _ entry: PolicyEntry, _ step: PolicyMatch.Step, _ request: Request
    ) -> PolicyMatch {
        var decision = Decision(verdict: .allow, source: .policy, reason: entry.reason)
        if let hours = entry.expiresHours {
            decision.duration = .hours(hours)
            decision.reason += "; this allow expires after \(hours) hours"
        } else if request.shownAddress != nil && entry.hosts.isEmpty && !entry.anyHost {
            decision.duration = .hours(23)
            decision.reason += "; bare address under a host-unrestricted allow, pressed for 23 hours only"
        }
        return PolicyMatch(step: step, decision: decision, byName: false)
    }

    private func allowedByOwner(_ choice: OwnerChoice, _ request: Request) -> PolicyMatch {
        let decision = Decision(
            verdict: .allow, source: .owner, reason: "you allowed this connection",
            duration: request.shownAddress == nil ? .always : .hours(remainingHours(choice, request.now)))
        return PolicyMatch(step: .ownerAllow, decision: decision, byName: false)
    }

    /// What is left of the owner's decision, rounded up, at most 23; 23 without an expiry or after it.
    private func remainingHours(_ choice: OwnerChoice, _ now: Date) -> Int {
        guard let expiration = choice.expiration else { return 23 }
        let hours = ((Double(expiration) - now.timeIntervalSince1970) / 3600).rounded(.up)
        return hours >= 1 ? Int(min(hours, 23)) : 23
    }
}

private struct Request {
    var program: Program
    var shownAddress: IPAddress?
    var port: UInt16
    var ownerChoices: [OwnerChoice]
    var now: Date
}

/// The one name or address being tried.
private struct Host {
    var text: String
    var address: IPAddress?

    init(_ shown: String) {
        text = trimmedHost(shown)
        address = IPAddress(text)
    }

    /// Related to the host of one of the owner's blocks, which may also be a range or a LuLu pattern.
    func isRelated(to blocked: String) -> Bool {
        let other = trimmedHost(blocked)
        if other == "*" || other == text { return true }
        if other.contains("/") {
            guard let address, case .range(let bytes, let prefix) = rangeOf(other) else { return false }
            return address.isIn(bytes, prefix)
        }
        if other.contains(where: patternCharacters.contains) { return matches(pattern: other) }
        return address == nil && IPAddress(other) == nil && (isWithin(text, other) || isWithin(other, text))
    }

    private func matches(pattern: String) -> Bool {
        if pattern.hasPrefix("*."), isWithin(text, String(pattern.dropFirst(2))) { return true }
        var plain = pattern.replacing("\\.", with: ".")
        if plain.hasPrefix("^") { plain.removeFirst() }
        if plain.hasSuffix("$") { plain.removeLast() }
        if plain == text { return true }
        guard let star = plain.lastIndex(of: "*") else { return false }
        let tail = plain[plain.index(after: star)...]
        return glob(plain, text) || (!tail.isEmpty && text.hasSuffix(tail))
    }
}

private func isWithin(_ name: String, _ suffix: String) -> Bool {
    name == suffix || name.hasSuffix("." + suffix)
}

extension IPAddress {
    fileprivate func isIn(_ range: [UInt8], _ prefix: Int) -> Bool {
        guard bytes.count == range.count else { return false }
        let whole = prefix / 8
        guard bytes[..<whole] == range[..<whole] else { return false }
        let rest = prefix % 8
        return rest == 0 || (bytes[whole] ^ range[whole]) >> (8 - rest) == 0
    }
}

extension PolicyEntry {
    fileprivate func covers(_ host: Host) -> Bool {
        hosts.isEmpty
            || hosts.contains { pattern in
                switch pattern {
                case .any: true
                case .name(let name): host.address == nil && isWithin(host.text, name)
                case .address(let address): host.address == address
                case .range(let bytes, let prefix): host.address?.isIn(bytes, prefix) == true
                }
            }
    }

    fileprivate func covers(port: UInt16) -> Bool {
        ports.isEmpty || ports.contains { $0.contains(port) }
    }

    fileprivate func covers(_ program: Program, allow: Bool) -> Bool {
        if !bundleIDs.isEmpty, !bundleIDs.contains(where: { $0 == program.bundleID }) { return false }
        guard isNamed else { return true }
        // A folder allow must not cover a signed program that merely lies there: LuLu would apply its
        // rule to every copy of it.
        let pathCounts = !allow || requireSigner || program.key == program.path
        let pathOK = pathCounts && programs.contains { $0.matches(program.path, strict: allow) }
        let signerOK = signer.map { signs($0, program) } == true
        return requireSigner ? pathOK && signerOK : pathOK || signerOK
    }
}

/// The signer is the program's key, its authority, or the team at the end of a Developer ID authority.
/// Never a substring: a signing identifier is chosen freely by whoever signs.
private func signs(_ signer: String, _ program: Program) -> Bool {
    if signer == program.key { return true }
    switch program.signer {
    case .apple: return signer == "Apple"
    case .adHoc: return signer == "ad-hoc"
    case .unsigned: return signer.isEmpty
    case .developer(let authority): return signer == authority || authority.hasSuffix("(\(signer))")
    }
}

extension PathPattern {
    /// A component-wise prefix. `strict` (allow entries) compares case and refuses `..`; without it case is
    /// ignored, as the file system usually does.
    fileprivate func matches(_ path: String, strict: Bool) -> Bool {
        guard let components, path.hasPrefix("/") else { return false }
        let actual = pathComponents(path)
        guard actual.count >= components.count, !strict || !actual.contains("..") else { return false }
        return zip(components, actual).allSatisfy { pattern, component in
            strict ? glob(pattern, component) : glob(folded(pattern), folded(component))
        }
    }
}

private func folded(_ text: String) -> String {
    text.lowercased().precomposedStringWithCanonicalMapping
}

/// `*` stands for any run of bytes; everything else is literal.
private func glob(_ pattern: String, _ text: String) -> Bool {
    let pattern = Array(pattern.utf8)
    let text = Array(text.utf8)
    var p = 0
    var t = 0
    var retry: (p: Int, t: Int)?
    while t < text.count {
        if p < pattern.count && pattern[p] == UInt8(ascii: "*") {
            p += 1
            retry = (p, t)
        } else if p < pattern.count && pattern[p] == text[t] {
            p += 1
            t += 1
        } else if let last = retry {
            p = last.p
            t = last.t + 1
            retry = (p, t)
        } else {
            return false
        }
    }
    return pattern[p...].allSatisfy { $0 == UInt8(ascii: "*") }
}

private func isOwnerPath(_ left: String, _ right: String) -> Bool {
    func plain(_ path: String) -> Substring {
        for folder in ["/private/tmp/", "/private/var/", "/private/etc/"] where path.hasPrefix(folder) {
            return path.dropFirst("/private".count)
        }
        return path[...]
    }
    return plain(left) == plain(right)
}

extension OwnerChoice {
    /// The same program. By path or display name only where that makes things stricter, or where the
    /// decision has no key: an allow must not carry over to another program at the same path.
    fileprivate func isFor(_ program: Program) -> Bool {
        if !key.isEmpty {
            if key == program.key { return true }
            if key.hasPrefix("/") && program.key.hasPrefix("/") && isOwnerPath(key, program.key) {
                return true
            }
        }
        guard action == .block || key.isEmpty else { return false }
        let byPath = !path.isEmpty && isOwnerPath(path, program.path)
        let byName = action == .block && !program.name.isEmpty && path == program.name
        return byPath || byName
    }
}
