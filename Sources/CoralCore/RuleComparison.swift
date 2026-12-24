import Foundation

/// What LuLu's rules say about one press: its rules now, against the intent and the ids from before.
public enum RuleComparison: Hashable, Sendable {
    case confirmed(ruleID: String)
    /// A rule other than the intended one appeared for this program. Coral stops.
    case conflict(String)
    case notYet

    /// How long before and after the press LuLu may have created an identical rule that counts.
    private static let identicalBefore = 120.0
    private static let identicalAfter = 600.0
    private static let expiryTolerance = 600.0
    private static let longestExpiry = 86_400.0

    /// `rules` is a complete reading. `windowGone` says that this very window is gone.
    public static func of(_ rules: [LuLuRule], intent: PressIntent, windowGone: Bool) -> RuleComparison {
        let before = Set(intent.ruleIDsBefore)
        let ours = rules.filter { !$0.disabled && isForProgram($0, intent) }
        var saved: String?
        // Every new rule is looked at first: a conflict counts even beside the right rule.
        for rule in ours where !before.contains(rule.uuid) {
            if rule.action != intent.action {
                if covers(rule, intent.endpoint) { return .conflict("opposite rule \(rule.uuid)") }
            } else if let difference = difference(of: rule, from: intent) {
                return .conflict("rule \(rule.uuid) has another \(difference)")
            } else if isForKey(rule, intent) {
                saved = rule.uuid
            }
        }
        if let saved { return .confirmed(ruleID: saved) }

        // LuLu adds no rule when an identical one exists.
        let pressed = intent.time.timeIntervalSince1970
        let identical = ours.first { rule in
            before.contains(rule.uuid) && rule.action == intent.action && isForKey(rule, intent)
                && difference(of: rule, from: intent) == nil
                && (pressed - identicalBefore...pressed + identicalAfter).contains(Double(rule.created))
        }
        if windowGone, let identical { return .confirmed(ruleID: identical.uuid) }
        return .notYet
    }

    /// Wider than `isForKey`: LuLu applies a rule by its key, and a rule for the same path is about this
    /// program too. An ended program has only its path.
    private static func isForProgram(_ rule: LuLuRule, _ intent: PressIntent) -> Bool {
        rule.path == intent.path || rule.key == intent.program?.key
    }

    private static func isForKey(_ rule: LuLuRule, _ intent: PressIntent) -> Bool {
        rule.path == intent.path && rule.key == intent.program?.key
    }

    /// Whether the rule applies to this connection. What a pattern matches is not worked out: a new
    /// opposite pattern rule for this program and port counts as covering.
    private static func covers(_ rule: LuLuRule, _ endpoint: Endpoint) -> Bool {
        guard rule.port == "*" || rule.port == String(endpoint.port) else { return false }
        if rule.host == "*" || rule.matchType != .exact { return true }
        let host = normalizedHost(rule.host)
        return host == normalizedHost(endpoint.shown) || host == endpoint.address
    }

    /// The first thing in which a rule of the intended action is not the intended rule; nil if it is.
    private static func difference(of rule: LuLuRule, from intent: PressIntent) -> String? {
        let endpoint = intent.endpoint
        let shown = endpoint.shown == "unknown" ? endpoint.address ?? endpoint.shown : endpoint.shown
        if rule.matchType != .exact || normalizedHost(rule.host) != normalizedHost(shown) {
            return "endpoint"
        }
        if rule.port != String(endpoint.port) { return "port" }
        if rule.scope != 1 { return "scope" }
        if rule.pid != nil || !lasts(rule, intent) { return "duration" }
        return nil
    }

    private static func lasts(_ rule: LuLuRule, _ intent: PressIntent) -> Bool {
        switch intent.duration {
        case .always:
            return !rule.temporary && rule.expiration == nil
        case .hours(let hours):
            guard let expiration = rule.expiration else { return false }
            let ahead = Double(expiration) - intent.time.timeIntervalSince1970
            return abs(ahead - Double(hours) * 3600) <= expiryTolerance && ahead <= longestExpiry
        case .once:
            // LuLu saves no rule for Once.
            return false
        }
    }
}
