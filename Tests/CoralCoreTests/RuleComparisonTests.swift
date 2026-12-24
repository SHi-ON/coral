import CoralCore
import Foundation
import Testing

@Suite struct RuleComparisonTests {
    static let pressTime = Date(timeIntervalSince1970: 1_778_307_200)
    static let program = Program(
        key: "com.example.tool:Developer ID Application: Example (EXAMPLE1)",
        path: "/opt/example/tool", name: "tool", signer: .developer("Example (EXAMPLE1)"))
    static let endpoint = Endpoint(shown: "api.site.example", address: nil, port: 443, transport: "TCP")

    static func intent(
        action: RuleAction = .allow, duration: RuleDuration = .always,
        endpoint: Endpoint = RuleComparisonTests.endpoint, before: [String] = []
    ) -> PressIntent {
        PressIntent(
            operation: "op-1", lulu: ProcessIdentity(pid: 100, startSeconds: 1, startMicroseconds: 2),
            fingerprint: "fp", program: program, path: program.path, endpoint: endpoint,
            action: action, duration: duration, time: pressTime, ruleIDsBefore: before)
    }

    /// A rule for the bound program with the intended endpoint, port, scope and duration.
    static func exactRule(
        _ uuid: String, action: RuleAction = .allow, host: String = "api.site.example",
        port: String = "443", key: String = program.key, path: String = program.path,
        matchType: MatchType = .exact, scope: Int? = 1, expiration: Int? = nil, pid: Int? = nil,
        temporary: Bool = false, disabled: Bool = false, created: Int = 1_778_307_300
    ) -> LuLuRule {
        LuLuRule(
            uuid: uuid, key: key, path: path, name: "tool", signer: .developer("Example (EXAMPLE1)"),
            host: host, port: port, action: action, matchType: matchType, disabled: disabled,
            created: created, scope: scope, expiration: expiration, pid: pid, temporary: temporary)
    }

    static func expectConfirmed(_ result: RuleComparison, _ uuid: String, _ comment: String = "") {
        guard case .confirmed(let id) = result else {
            Issue.record("expected confirmed \(uuid), got \(result) \(comment)")
            return
        }
        #expect(id == uuid)
    }

    static func expectConflict(_ result: RuleComparison, _ uuid: String, _ comment: String = "") {
        guard case .conflict(let reason) = result else {
            Issue.record("expected conflict naming \(uuid), got \(result) \(comment)")
            return
        }
        #expect(reason.contains(uuid))
    }

    static func expectNotYet(_ result: RuleComparison, _ comment: String = "") {
        #expect(result == .notYet, "\(result) \(comment)")
    }

    @Test("P12 a saved rule confirms, P13 no rule yet does not")
    func savedRule() {
        let intent = Self.intent()
        Self.expectConfirmed(
            RuleComparison.of([Self.exactRule("new-1")], intent: intent, windowGone: false), "new-1")
        Self.expectNotYet(RuleComparison.of([], intent: intent, windowGone: false))
        Self.expectNotYet(RuleComparison.of([], intent: intent, windowGone: true))
    }

    @Test("P14 the wrong rule for this program is a conflict: host, port, scope, duration, pid")
    func wrongRule() {
        let intent = Self.intent()
        let cases: [(String, LuLuRule)] = [
            ("host-star", Self.exactRule("host-star", host: "*")),
            ("port-star", Self.exactRule("port-star", port: "*")),
            ("port-other", Self.exactRule("port-other", port: "8443")),
            ("scope-process", Self.exactRule("scope-process", scope: 0)),
            ("scope-missing", Self.exactRule("scope-missing", scope: nil)),
            ("scope-child", Self.exactRule("scope-child", scope: 2)),
            (
                "expires", Self.exactRule("expires", expiration: 1_778_393_600, temporary: true)
            ),
            ("with-pid", Self.exactRule("with-pid", pid: 4242, temporary: true)),
            ("other-host", Self.exactRule("other-host", host: "other.site.example", port: "53")),
        ]
        for (comment, rule) in cases {
            Self.expectConflict(
                RuleComparison.of([rule], intent: intent, windowGone: false), rule.uuid, comment)
        }
    }

    @Test("pattern rules instead of the exact rule are a conflict")
    func patternRule() {
        let intent = Self.intent()
        Self.expectConflict(
            RuleComparison.of(
                [Self.exactRule("glob", host: "*.site.example", matchType: .glob)],
                intent: intent, windowGone: false),
            "glob")
        Self.expectConflict(
            RuleComparison.of(
                [Self.exactRule("regex", host: "^api\\.site\\.example$", matchType: .regex)],
                intent: intent, windowGone: false),
            "regex")
        // The exact host spelled as a pattern is still not the exact rule.
        let pattern = Self.exactRule("cidr", host: "203.0.113.0/24", matchType: .cidr)
        Self.expectConflict(
            RuleComparison.of([pattern], intent: intent, windowGone: false), "cidr")
    }

    @Test("P15 and P26 conflicts are checked first, beside the right rule")
    func conflictBesideRightRule() {
        let intent = Self.intent()
        let right = Self.exactRule("right")
        let opposite = Self.exactRule("opposite", action: .block)
        Self.expectConflict(
            RuleComparison.of([right, opposite], intent: intent, windowGone: false), "opposite")
        Self.expectConflict(
            RuleComparison.of([opposite, right], intent: intent, windowGone: false), "opposite")
        let wildcard = Self.exactRule(
            "wildcard", action: .block, host: "*.site.example", port: "*", matchType: .glob)
        Self.expectConflict(
            RuleComparison.of([right, wildcard], intent: intent, windowGone: false), "wildcard")
        let wider = Self.exactRule("wider", host: "*", port: "*")
        Self.expectConflict(
            RuleComparison.of([right, wider], intent: intent, windowGone: false), "wider")
        // An opposite rule that does not cover this endpoint and port is no conflict.
        let elsewhere = Self.exactRule("elsewhere", action: .block, host: "other.site.example", port: "53")
        Self.expectConfirmed(
            RuleComparison.of([right, elsewhere], intent: intent, windowGone: false), "right")
    }

    @Test("P16 an identical rule from the twin press confirms only once the window is gone")
    func identicalTwin() {
        let intent = Self.intent(before: ["twin-rule"])
        let identical = Self.exactRule("twin-rule", created: 1_778_307_200 + 60)
        Self.expectConfirmed(
            RuleComparison.of([identical], intent: intent, windowGone: true), "twin-rule")
        Self.expectNotYet(RuleComparison.of([identical], intent: intent, windowGone: false))
    }

    @Test("P22 an identical rule saved days ago, or outside the window, never confirms")
    func oldIdentical() {
        let intent = Self.intent(before: ["old-rule"])
        let daysAgo = Self.exactRule("old-rule", created: 1_778_307_200 - 3 * 86_400)
        Self.expectNotYet(RuleComparison.of([daysAgo], intent: intent, windowGone: true))
        for created in [1_778_307_200 - 121, 1_778_307_200 + 601] {
            let rule = Self.exactRule("old-rule", created: created)
            Self.expectNotYet(
                RuleComparison.of([rule], intent: intent, windowGone: true), "created \(created)")
        }
        for created in [1_778_307_200 - 120, 1_778_307_200 + 600] {
            let rule = Self.exactRule("edge-rule", created: created)
            let edgeIntent = Self.intent(before: ["edge-rule"])
            Self.expectConfirmed(
                RuleComparison.of([rule], intent: edgeIntent, windowGone: true), "edge-rule")
        }
    }

    @Test("P21 timed rules confirm by their expiry, a wrong expiry conflicts")
    func timedRules() {
        let intent = Self.intent(duration: .hours(23))
        let press = Int(Self.pressTime.timeIntervalSince1970)
        func timed(_ uuid: String, _ ahead: Int) -> LuLuRule {
            Self.exactRule(uuid, expiration: press + ahead, temporary: true)
        }
        Self.expectConfirmed(
            RuleComparison.of([timed("exact", 23 * 3600)], intent: intent, windowGone: false), "exact")
        Self.expectConfirmed(
            RuleComparison.of([timed("late-edge", 23 * 3600 + 600)], intent: intent, windowGone: false),
            "late-edge")
        Self.expectConflict(
            RuleComparison.of([timed("one-hour", 3600)], intent: intent, windowGone: false), "one-hour")
        Self.expectConflict(
            RuleComparison.of([timed("too-far", 25 * 3600)], intent: intent, windowGone: false), "too-far")
        Self.expectConflict(
            RuleComparison.of([timed("past-edge", 23 * 3600 + 601)], intent: intent, windowGone: false),
            "past-edge")
        let noExpiry = Self.exactRule("no-expiry")
        Self.expectConflict(
            RuleComparison.of([noExpiry], intent: intent, windowGone: false), "no-expiry")
    }

    @Test("P25 new rules for other programs are ignored, wider or opposite")
    func otherPrograms() {
        let intent = Self.intent()
        let otherExact = Self.exactRule(
            "other-exact", key: "/opt/example/other", path: "/opt/example/other")
        Self.expectNotYet(RuleComparison.of([otherExact], intent: intent, windowGone: false))
        let otherOpposite = Self.exactRule(
            "other-opposite", action: .block, host: "*", port: "*", key: "/opt/example/other",
            path: "/opt/example/other")
        Self.expectNotYet(RuleComparison.of([otherOpposite], intent: intent, windowGone: false))
        Self.expectConfirmed(
            RuleComparison.of(
                [Self.exactRule("right"), otherExact, otherOpposite], intent: intent, windowGone: false),
            "right")
    }

    @Test("a disabled rule confirms nothing and conflicts with nothing")
    func disabledRules() {
        let intent = Self.intent()
        Self.expectNotYet(
            RuleComparison.of([Self.exactRule("off", disabled: true)], intent: intent, windowGone: false))
        let oppositeOff = Self.exactRule("opposite-off", action: .block, disabled: true)
        Self.expectConfirmed(
            RuleComparison.of([Self.exactRule("right"), oppositeOff], intent: intent, windowGone: false),
            "right")
    }

    @Test("exact endpoint by address, case and trailing dot")
    func endpointForms() {
        let byAddress = Endpoint(shown: "203.0.113.7", address: "203.0.113.7", port: 443, transport: "TCP")
        let addressIntent = Self.intent(endpoint: byAddress)
        Self.expectConfirmed(
            RuleComparison.of(
                [Self.exactRule("by-address", host: "203.0.113.7")],
                intent: addressIntent, windowGone: false),
            "by-address")
        let shownIntent = Self.intent()
        Self.expectConfirmed(
            RuleComparison.of(
                [Self.exactRule("upper", host: "API.SITE.EXAMPLE.")],
                intent: shownIntent, windowGone: false),
            "upper")
        // An opposite rule for the address covers a named endpoint with that address.
        let named = Endpoint(
            shown: "api.site.example", address: "203.0.113.7", port: 443, transport: "TCP")
        let namedIntent = Self.intent(endpoint: named)
        Self.expectConflict(
            RuleComparison.of(
                [
                    Self.exactRule("right"),
                    Self.exactRule("address-block", action: .block, host: "203.0.113.7"),
                ],
                intent: namedIntent, windowGone: false),
            "address-block")
    }

    @Test("a blocked intent confirms a block rule and conflicts with an allow for this endpoint")
    func blockIntent() {
        let intent = Self.intent(action: .block)
        Self.expectConfirmed(
            RuleComparison.of([Self.exactRule("blocked", action: .block)], intent: intent, windowGone: false),
            "blocked")
        Self.expectConflict(
            RuleComparison.of([Self.exactRule("allowed")], intent: intent, windowGone: false), "allowed")
    }

    @Test("once saves no rule: nothing yet, and a saved rule conflicts")
    func onceIntent() {
        let intent = Self.intent(duration: .once)
        Self.expectNotYet(RuleComparison.of([], intent: intent, windowGone: true))
        Self.expectConflict(
            RuleComparison.of([Self.exactRule("saved-once")], intent: intent, windowGone: false),
            "saved-once")
    }
}
