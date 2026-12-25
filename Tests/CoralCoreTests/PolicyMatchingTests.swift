import CoralCore
import Foundation
import Testing

private let now = Date(timeIntervalSince1970: 1_000_000)
private let home = "/Users/ada"

private func policy(_ text: String) throws -> Policy {
    try Policy(data: Data(text.utf8), home: home)
}

private func entry(_ kind: String, _ keys: String, reason: String = "r") -> String {
    "[[\(kind)]]\nreason = \"\(reason)\"\n\(keys)\n"
}
private func allow(_ keys: String, reason: String = "r") -> String { entry("allow", keys, reason: reason) }
private func block(_ keys: String, reason: String = "r") -> String { entry("block", keys, reason: reason) }

private func unsigned(_ path: String) -> Program {
    Program(key: path, path: path, name: (path as NSString).lastPathComponent, signer: .unsigned)
}
private let apple = Program(key: "com.apple.tool", path: "/usr/bin/tool", name: "tool", signer: .apple)
private func developer(_ path: String, id: String = "com.example.app", team: String = "ABC1234567") -> Program
{
    let authority = "Developer ID Application: X (\(team))"
    return Program(key: "\(id):\(authority)", path: path, name: "app", signer: .developer(authority))
}

private func choice(
    _ action: RuleAction, _ host: String, port: String = "443", program: Program = apple,
    expiration: Int? = nil
) -> OwnerChoice {
    OwnerChoice(
        key: program.key, path: program.path, host: host, port: port, action: action, expiration: expiration)
}

private func match(
    _ policy: Policy, _ host: String, program: Program = apple, port: UInt16 = 443, name: String? = nil,
    owner: [OwnerChoice] = []
) -> PolicyMatch? {
    policy.match(
        program: program, host: host, recoveredName: name, port: port, ownerChoices: owner, now: now)
}

private func verdict(
    _ text: String, _ host: String, program: Program = apple, port: UInt16 = 443
) throws -> Verdict? {
    try match(policy(text), host, program: program, port: port)?.decision.verdict
}

private let hostCases: [(String, String, String, [String], Bool)] = [
    (
        "C2.1", "allow", "example.com",
        ["example.com", "api.example.com", "deep.api.example.com", "EXAMPLE.COM", "example.com."], true
    ),
    (
        "C2.2", "allow", "example.com",
        ["notexample.com", "example.com.evil.net", "example.org", "examples.com"], false
    ),
    (
        "C2.3", "block", "203.0.113.0/24\",\"198.51.100.9\",\"2001:db8::/32",
        ["203.0.113.7", "198.51.100.9", "2001:db8:1::1"], true
    ),
    (
        "C2.4", "block", "203.0.113.0/24\",\"198.51.100.9\",\"2001:db8::/32",
        ["203.0.114.7", "198.51.100.10", "2001:db9::1", "example.com"], false
    ),
    ("C2.5", "allow", "192.0.2.44", ["192.0.2.44"], true),
    ("C2.6", "block", "2001:db8:bad::/48", ["2001:db8:bad:::"], true),
    ("C2.7", "block", "203.0.113.0/24", ["::ffff:203.0.113.7", "::ffff:cb00:7107"], true),
    ("C2.8", "allow", "::ffff:192.0.2.44", ["192.0.2.44"], true),
    ("C2.9", "block", "::ffff:203.0.113.0/120", ["203.0.113.9", "::ffff:203.0.113.9"], true),
    (
        "C2.10", "allow", "example.com\",\"203.0.113.0/24",
        ["*", "*.example.com", ".*\\.example\\.com", "203.0.113.0/25", "a b.example.com", "unknown"], false
    ),
    ("C2.12", "allow", "*.cdn.example", ["cdn.example", "a.cdn.example"], true),
    ("C2.13", "allow", "192.0.2.1", ["192.0.2.01", "3221225985"], false),
]

private let scribe = block("programs = [\"/Applications/Quillmark.app\"]\nhosts = [\"quillmark.example\"]")
private let folders =
    block("programs = [\"/Applications/Scribe.app\"]") + allow("programs = [\"/tmp/GoodApp/\"]")
private let devFolders = allow("programs = [\"~/Development/app/\", \"~/Development/app-*/\"]")
private let required = allow(
    "programs = [\"/usr/bin/xcodebuild\", \"/Applications/Xcode.app\"]\nsigner = \"Apple\"\nrequire_signer = true"
)
private let bundled = allow("programs = [\"/opt/*/tool\"]\nbundle_ids = [\"x\"]\nrequire_signer = false")
private let teamOrPath = allow("programs = [\"/opt/listed/\"]\nsigner = \"ABC1234567\"")

private func apple(at path: String) -> Program {
    Program(key: "com.apple.x", path: path, name: "x", signer: .apple)
}
private func bundle(_ path: String, _ id: String?) -> Program {
    var program = unsigned(path)
    program.bundleID = id
    return program
}

private let programCases: [(String, String, Program, String, Verdict?)] = [
    ("C3.1", scribe, unsigned("/Applications/Quillmark.app/Contents/Helpers/h"), "quillmark.example", .block),
    ("C3.1", scribe, developer("/Applications/Quillmark.app"), "quillmark.example", .block),
    ("C3.2", scribe, unsigned("/Applications/Quillmark.app2/h"), "quillmark.example", nil),
    ("C3.2", scribe, unsigned("/Applications/Quillmark.app/h"), "other.example", nil),
    ("C3.2", scribe, unsigned("/Applications/Other.app/h"), "quillmark.example", nil),
    ("C3.3", folders, unsigned("/applications/scribe.app/x"), "a.example", .block),
    ("C3.4", folders, unsigned("/tmp/GoodApp/prog"), "a.example", .allow),
    ("C3.4", folders, unsigned("/tmp/goodapp/prog"), "a.example", nil),
    (
        "C3.5", allow("programs = [\"~/Development/builds/app-*/\"]"),
        unsigned("\(home)/Development/builds/app-runtime/x/target/debug/y"), "a.example", .allow
    ),
    ("C3.6", allow("programs = [\"/tmp/*/bin\"]"), unsigned("/tmp/a/bin"), "a.example", .allow),
    ("C3.6", allow("programs = [\"/tmp/*/bin\"]"), unsigned("/tmp/a/b/bin"), "a.example", nil),
    ("C3.7", devFolders, unsigned("\(home)/Development/app-runtime/../evil/target"), "a.example", nil),
    ("C3.8", devFolders, unsigned("\(home)/Development/appx/tool"), "a.example", nil),
    ("C3.8", devFolders, unsigned("\(home)/Development/app2/tool"), "a.example", nil),
    ("C3.8", devFolders, unsigned("\(home)/Development/other/app/tool"), "a.example", nil),
    ("C3.9", allow("programs = [\"/tmp/folder/\"]"), unsigned("/tmp/folder/p"), "a.example", .allow),
    ("C3.9", allow("programs = [\"/tmp/folder/\"]"), developer("/tmp/folder/p"), "a.example", nil),
    (
        "C3.9", allow("programs = [\"/tmp/folder/\"]"),
        Program(key: "/tmp/folder/p", path: "/tmp/folder/p", name: "p", signer: .adHoc), "a.example", .allow
    ),
    ("C3.10", allow("hosts = [\"a.example\"]"), developer("/x"), "a.example", .allow),
    (
        "C3.11", allow("signer = \"ABC1234567\"\nhosts = [\"a.example\"]"), developer("/any"), "a.example",
        .allow
    ),
    (
        "C3.11", allow("signer = \"ABC1234567\"\nhosts = [\"a.example\"]"),
        developer("/any", team: "OTHR999999"), "a.example", nil
    ),
    ("C3.12", teamOrPath, developer("/elsewhere/p"), "a.example", .allow),
    ("C3.12", teamOrPath, unsigned("/opt/listed/p"), "a.example", .allow),
    ("C3.12", teamOrPath, developer("/opt/lookalike/p", team: "OTHR999999"), "a.example", nil),
    (
        "C3.13", allow("signer = \"ABC1234567\""),
        developer("/p", id: "x-ABC1234567:", team: "OTHR999999"), "a.example", nil
    ),
    ("C3.14", allow("signer = \"example\""), developer("/p"), "a.example", nil),
    (
        "C3.14", allow("signer = \"com.example.app:Developer ID Application: X (ABC1234567)\""),
        developer("/p"), "a.example", .allow
    ),
    (
        "C3.15", block("programs = [\"/opt/a\"]\nsigner = \"ABC1234567\""), developer("/copy"), "a.example",
        .block
    ),
    (
        "C3.15", block("programs = [\"/opt/a\"]\nsigner = \"ABC1234567\""), unsigned("/other"), "a.example",
        nil
    ),
    ("C3.16", required, apple(at: "/usr/bin/xcodebuild"), "a.example", .allow),
    ("C3.16", required, developer("/usr/bin/xcodebuild"), "a.example", nil),
    ("C3.16", required, apple(at: "/tmp/xcodebuild"), "a.example", nil),
    ("C3.16", required, apple(at: "/usr/bin/curl"), "a.example", nil),
    ("C3.17", bundled, bundle("/opt/a/tool", "x"), "a.example", .allow),
    ("C3.17", bundled, bundle("/opt/a/tool", "y"), "a.example", nil),
    ("C3.17", bundled, bundle("/srv/a/tool", "x"), "a.example", nil),
    ("C3.17", bundled, bundle("/opt/a/tool", nil), "a.example", nil),
]

private let partner =
    allow("programs = [\"/opt/p\"]", reason: "p")
    + block("programs = [\"/opt/p\"]\nhosts = [\"partner.example\"]", reason: "no partner")
private let ephemeral = allow(
    "programs = [\"/opt/p\"]\nports = [\"53\", \"49152-65535\"]\nexpires_hours = 23")
private let anyHost = allow("programs = [\"/opt/p\"]\nany_host = true")
private let program = unsigned("/opt/p")
private let general = block("hosts = [\"203.0.113.0/24\", \"g.example\"]", reason: "general")

private let orderCases: [(String, String, String, UInt16, Verdict?, RuleDuration)] = [
    ("C4.1", partner, "192.0.2.1", 443, nil, .always),
    ("C4.1", partner, "2001:db8::1", 443, nil, .always),
    ("C4.3", partner, "a.example", 443, .allow, .always),
    ("C4.4", partner, "partner.example", 443, .block, .always),
    ("C4.5", general + allow("programs = [\"/opt/p\"]"), "198.51.100.200", 443, .allow, .hours(23)),
    ("C4.6", general + allow("programs = [\"/opt/p\"]"), "a.example", 443, .allow, .always),
    ("C4.7", ephemeral, "a.example", 52000, .allow, .hours(23)),
    ("C4.7", ephemeral, "a.example", 443, nil, .always),
    ("C4.8", ephemeral + allow("programs = [\"/opt/p\"]"), "a.example", 49991, .allow, .hours(23)),
    ("C4.8", ephemeral + allow("programs = [\"/opt/p\"]"), "a.example", 443, .allow, .always),
    ("C4.9", allow("hosts = [\"127.0.0.0/8\", \"::1/128\"]"), "192.0.2.4", 443, nil, .always),
    ("C4.9", allow("hosts = [\"127.0.0.0/8\", \"::1/128\"]"), "192.168.1.5", 443, nil, .always),
    ("C4.9", allow("hosts = [\"127.0.0.0/8\", \"::1/128\"]"), "10.0.0.5", 443, nil, .always),
    ("C4.11", allow("hosts = [\"a.example\"]\nports = [\"53\"]"), "a.example", 53, .allow, .always),
    ("C4.11", allow("hosts = [\"a.example\"]\nports = [\"53\"]"), "a.example", 443, nil, .always),
    ("C4.14", general + allow("programs = [\"/opt/p\"]"), "g.example", 443, .block, .always),
    ("C4.15", anyHost, "192.0.2.1", 443, .allow, .always),
    ("C4.15", anyHost + "expires_hours = 5", "192.0.2.1", 443, .allow, .hours(5)),
    ("C4.16", allow("hosts = [\"192.0.2.1\"]"), "192.0.2.1", 443, .allow, .always),
    ("C4.17", general + anyHost + "over_general_blocks = true", "203.0.113.9", 443, .allow, .always),
    ("C4.18", general + anyHost, "203.0.113.9", 443, .block, .always),
    ("C4.18", general + anyHost, "g.example", 443, .block, .always),
]

private struct Fixture: Decodable, Sendable, CustomTestStringConvertible {
    struct Who: Decodable, Sendable {
        struct Kind: Decodable, Sendable {
            var kind: String
            var authority: String?
        }
        var name, path, key: String
        var signer: Kind
    }
    struct Choice: Decodable, Sendable {
        var key, program, host, port: String
        var action: RuleAction
    }
    struct Expect: Decodable, Sendable {
        var verdict, fixedVerdict: Verdict?
        var source: Source?
        var reason, about, dropped: String?
        var expiresHours: Int?
        var decidedWithoutJudge, loadRefused: Bool?

        enum CodingKeys: String, CodingKey {
            case verdict
            case fixedVerdict = "fixed_verdict"
            case source, reason, about, dropped
            case expiresHours = "expires_hours"
            case decidedWithoutJudge = "decided_without_judge"
            case loadRefused = "load_refused"
        }
    }
    var id, host, port: String
    var onUndecided: String?
    var program: Who
    var ownerChoices: [Choice]?
    var expect: Expect

    enum CodingKeys: String, CodingKey {
        case id, host, port, program, expect
        case onUndecided = "on_undecided"
        case ownerChoices = "owner_choices"
    }
    var testDescription: String { id }

    var subject: Program {
        let signer: Signer =
            switch program.signer.kind {
            case "apple": .apple
            case "developer": .developer(program.signer.authority ?? "")
            case "ad_hoc", "adhoc": .adHoc
            default: .unsigned
            }
        return Program(key: program.key, path: program.path, name: program.name, signer: signer)
    }
}

private let fixtureFolder = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../Fixtures").standardized

private func fixtures(_ name: String) -> [Fixture] {
    let data = try! Data(contentsOf: fixtureFolder.appending(path: name))
    return try! JSONDecoder().decode([Fixture].self, from: data)
}

private func fixturePolicy(_ name: String, undecided: String? = nil) throws -> Policy {
    var text = try String(contentsOf: fixtureFolder.appending(path: name), encoding: .utf8)
    if let undecided {
        text = text.replacing("on_undecided = \"leave\"", with: "on_undecided = \"\(undecided)\"")
    }
    return try policy(text)
}

@Suite struct PolicyMatchingTests {
    @Test(arguments: hostCases)
    func hosts(id: String, kind: String, hosts: String, shown: [String], matches: Bool) throws {
        let text = entry(kind, "hosts = [\"\(hosts)\"]")
        let expected: Verdict? = matches ? (kind == "allow" ? .allow : .block) : nil
        for host in shown {
            #expect(try verdict(text, host) == expected, "\(host)")
        }
    }

    @Test(arguments: ["a..b", ".a.example", ".."])
    func shownHostWithAnEmptyLabelMatchesNothing(shown: String) throws {  // C2.10
        #expect(try verdict(allow("hosts = [\"a.example\", \"b\"]"), shown) == nil)
    }

    @Test func shownHostAndOwnerHostAreTrimmed() throws {
        let found = try match(policy(""), "  a.example  ", owner: [choice(.block, " a.example ")])
        #expect(found?.step == .ownerBlock)
    }

    @Test(arguments: [UInt16(53), 443])
    func programBlockWinsOverItsAllow(port: UInt16) throws {  // C2.11
        let text = block("hosts = [\"example.com\"]", reason: "no") + allow("programs = [\"/tmp/good/\"]")
        let found = try match(policy(text), "example.com", program: unsigned("/tmp/good/prog"), port: port)
        #expect(found?.decision == Decision(verdict: .block, source: .policy, reason: "no"))
    }

    @Test(arguments: programCases)
    func programs(id: String, text: String, who: Program, host: String, expected: Verdict?) throws {
        #expect(try verdict(text, host, program: who) == expected)
    }

    @Test func signedProgramNamedByItsSignerHasForbiddenHostsToo() throws {  // C4.2
        let text =
            allow("signer = \"ABC1234567\"")
            + block("signer = \"ABC1234567\"\nhosts = [\"partner.example\"]")
        #expect(try verdict(text, "192.0.2.1", program: developer("/p")) == nil)
    }

    @Test(arguments: orderCases)
    func order(
        id: String, text: String, host: String, port: UInt16, expected: Verdict?, duration: RuleDuration
    ) throws {
        let found = try match(policy(text), host, program: program, port: port)
        #expect(found?.decision.verdict == expected)
        if expected != nil { #expect(found?.decision.duration == duration) }
    }

    @Test(arguments: [
        ("xp.apple.example", UInt16(443), Verdict.block as Verdict?), ("www.apple.example", 8443, nil),
        ("evilapple.example", 443, nil),
    ])
    func portsAndSubdomains(host: String, port: UInt16, expected: Verdict?) throws {  // C4.10
        let text =
            allow("hosts = [\"apple.example\"]\nports = [\"53\", \"80\", \"443\"]")
            + block("hosts = [\"xp.apple.example\"]")
        #expect(try verdict(text, host, port: port) == expected)
    }

    @Test func ranks() throws {  // C4.12, C4.13, C4.20
        let programBlock = block("programs = [\"/opt/p\"]", reason: "program")
        let generalBlock = block("hosts = [\"g.example\"]", reason: "general")
        let priority = allow("programs = [\"/opt/p\"]\nover_general_blocks = true", reason: "priority")
        func reason(_ text: String, owner: [OwnerChoice] = []) throws -> String? {
            try match(policy(text), "g.example", program: program, owner: owner)?.decision.reason
        }
        #expect(try reason(generalBlock + programBlock) == "program")
        #expect(try reason(generalBlock + priority) == "priority")
        #expect(try reason(generalBlock + priority + programBlock) == "program")
        #expect(try reason(programBlock, owner: [choice(.block, "g.example", program: program)]) == "program")
    }

    @Test(arguments: ["priority", "ordinary"])
    func ownersExactBlockBeatsEveryAllow(kind: String) throws {  // C4.19, C5.14
        let keys = "programs = [\"/usr/bin/tool\"]\nsigner = \"Apple\"\nrequire_signer = true"
        let text = allow(kind == "priority" ? keys + "\nover_general_blocks = true" : keys)
        let found = try match(policy(text), "a.example", owner: [choice(.block, "a.example")])
        #expect(found?.step == .ownerBlock && found?.decision.source == .owner)
    }

    @Test(arguments: ["a.example", "files.api.a.example"])
    func fixedAllowBeatsBlockOfARelatedHost(blocked: String) throws {  // C5.1
        let text = allow("hosts = [\"a.example\"]")
        let found = try match(policy(text), "api.a.example", owner: [choice(.block, blocked)])
        #expect(found?.step == .allow)
    }

    @Test func ownerAllowNeverOverridesAPolicyBlock() throws {  // C5.15
        let text = block("hosts = [\"a.example\"]")
        let owner = [choice(.allow, "a.example"), choice(.allow, "b.example")]
        #expect(try match(policy(text), "a.example", owner: owner)?.decision.source == .policy)
        #expect(try match(policy(text), "b.example", owner: owner)?.decision.source == .owner)
    }

    @Test(arguments: [
        ("C5.2", "www.a.example", "www.a.example", Verdict.block as Verdict?),
        ("C5.5", "other.example", "www.a.example", nil),
        ("C5.5", "notexample.com", "example.com", nil),
        ("C5.7", "*.files.example", "api.files.example", .block),
        ("C5.7", ".*\\.files\\.example", "api.files.example", .block),
        ("C5.7", "^.*files\\.example$", "api.files.example", .block),
        ("C5.8", ".*\\.other\\.example", "api.files.example", nil),
        ("C5.9", "*", "www.a.example", .block),
        ("parent", "a.example", "www.a.example", .block),
        ("child", "www.a.example", "a.example", .block),
        ("range", "203.0.113.0/24", "203.0.113.9", .block),
        ("range", "203.0.113.0/24", "203.0.114.9", nil),
    ])
    func ownerBlockOfTheSameProgram(id: String, blocked: String, host: String, expected: Verdict?) throws {
        let found = try match(policy(""), host, port: 80, owner: [choice(.block, blocked)])
        #expect(found?.decision.verdict == expected)
        #expect(found == nil || found?.decision.source == .owner)
    }

    @Test func otherProgramsBlocksPlayNoPart() throws {  // C5.3, C5.4, C5.9
        let other = unsigned("/opt/other")
        let owner = ["a.example", "www.a.example", "example", "*"].map {
            choice(.block, $0, program: other)
        }
        #expect(try match(policy(""), "a.example", owner: owner) == nil)
    }

    @Test func ownerAllowNeverBlocks() throws {  // C5.6
        #expect(
            try match(policy(""), "a.example", owner: [choice(.allow, "a.example")])?.decision.verdict
                == .allow)
    }

    @Test func movedProgramKeepsItsBlockButNotItsAllow() throws {  // C5.10
        let old = unsigned("/opt/old/tool")
        let moved = unsigned("/opt/new/tool")
        let named = OwnerChoice(key: old.key, path: "tool", host: "a.example", port: "443", action: .block)
        #expect(try match(policy(""), "a.example", program: moved, owner: [named])?.step == .ownerBlock)
        let fixed = try match(
            policy(allow("hosts = [\"a.example\"]")), "a.example", program: moved,
            owner: [choice(.block, "b.a.example", program: old)])
        #expect(fixed?.step == .allow)
        var replaced = developer(apple.path)
        replaced.name = apple.name
        #expect(
            try match(policy(""), "a.example", program: replaced, owner: [choice(.allow, "a.example")]) == nil
        )
    }

    @Test func aKelvinSignHostDoesNotAllowTheAsciiHost() throws {
        let kelvin = "\u{212A}elvin.example"
        #expect(normalizedHost(kelvin) == kelvin)
        #expect(normalizedHost(kelvin) != "kelvin.example")
        #expect(throws: (any Error).self) { try policy(allow("hosts = [\"\(kelvin)\"]")) }
        #expect(throws: (any Error).self) { try policy(allow("hosts = [\"*.\(kelvin)\"]")) }
    }

    @Test func anEmptyKeyOwnerAllowMatchesNoProgramByPathAlone() throws {
        let replaced = developer("/opt/unknown/tool")
        let allow = OwnerChoice(
            key: "", path: "/opt/unknown/tool", host: "a.example", port: "443", action: .allow)
        #expect(try match(policy(""), "a.example", program: replaced, owner: [allow]) == nil)
        let block = OwnerChoice(
            key: "", path: "/opt/unknown/tool", host: "a.example", port: "443", action: .block)
        #expect(
            try match(policy(""), "a.example", program: replaced, owner: [block])?.step == .ownerBlock)
    }

    @Test func anEmptyOwnerPathMatchesNoProgramByNameOrPath() throws {  // C5.10
        var nameless = unsigned("/opt/p")
        nameless.name = ""
        let byName = OwnerChoice(key: "other", path: "", host: "a.example", port: "443", action: .block)
        #expect(try match(policy(""), "a.example", program: nameless, owner: [byName]) == nil)
        let pathless = Program(key: "elsewhere", path: "", name: "x", signer: .unsigned)
        #expect(try match(policy(""), "a.example", program: pathless, owner: [byName]) == nil)
    }

    @Test(arguments: [("a.example", "*"), ("*", "443"), ("*.example", "443")])
    func broadAllowIsNoOwnerDecision(host: String, port: String) throws {  // C5.11
        #expect(try match(policy(""), "a.example", owner: [choice(.allow, host, port: port)]) == nil)
    }

    @Test(arguments: [(UInt16(443), Verdict.block as Verdict?), (80, .block)])
    func ownerDecisionForExactlyThisPort(port: UInt16, expected: Verdict?) throws {  // C5.13
        let block = try match(policy(""), "a.example", port: port, owner: [choice(.block, "a.example")])
        #expect(block?.step == (port == 443 ? .ownerBlock : .relatedOwnerBlock))
        let allow = try match(policy(""), "a.example", port: port, owner: [choice(.allow, "a.example")])
        #expect(allow?.decision.verdict == (port == 443 ? .allow : nil))
    }

    @Test(arguments: [
        (nil as Int?, 23), (1_000_000 + 3601, 2), (1_000_000 + 1, 1), (1_000_000 + 90_000, 23),
        (999_999, 23),
    ])
    func ownerAllowOfAnAddressLastsWhatIsLeft(expiration: Int?, hours: Int) throws {
        let owner = [choice(.allow, "192.0.2.1", expiration: expiration)]
        #expect(try match(policy(""), "192.0.2.1", owner: owner)?.decision.duration == .hours(hours))
    }

    @Test(arguments: [
        ("C12.14", block("hosts = [\"192.0.2.1\"]") + allow("hosts = [\"n.example\"]"), Verdict.block, false),
        ("C12.15", allow("hosts = [\"192.0.2.1\"]") + block("hosts = [\"n.example\"]"), .block, true),
        (
            "C12.15",
            allow("programs = [\"/opt/p\"]\nhosts = [\"192.0.2.1\"]\nover_general_blocks = true")
                + block("hosts = [\"n.example\"]"), .allow, false
        ),
        ("C12.16", allow("hosts = [\"n.example\"]"), .allow, true),
        (
            "C12.18",
            allow("programs = [\"/opt/p\"]\nhosts = [\"192.0.2.1\"]\nover_general_blocks = true")
                + block("hosts = [\"n.example\"]"), .allow, false
        ),
    ])
    func recoveredName(id: String, text: String, expected: Verdict, byName: Bool) throws {
        let found = try match(policy(text), "192.0.2.1", program: program, name: "n.example")
        #expect(found?.decision.verdict == expected && found?.byName == byName)
    }

    @Test func hostlessAllowReachedByNameStillLastsADayAtMost() throws {
        let text = partner
        let found = try match(policy(text), "192.0.2.1", program: program, name: "n.example")
        #expect(found?.decision.duration == .hours(23))
    }

    @Test func aboutText() throws {  // C6.1 to C6.5
        let text = """
            [[about]]
            programs = ["/bin/omp"]
            text = "first"
            [[about]]
            programs = ["/BIN/omp"]
            text = "second"
            [[about]]
            programs = ["/opt/app"]
            signer = "ABC1234567"
            text = "signed"
            """
        let about = try policy(text).about(for:)
        #expect(about(unsigned("/bin/omp")) == "first")
        #expect(about(unsigned("/bin/omp2")) == "")
        #expect(about(apple(at: "/bin/omp")) == "")
        #expect(about(developer("/opt/app")) == "signed")
        #expect(about(developer("/opt/app", id: "x-ABC1234567", team: "OTHR999999")) == "")
        #expect(about(unsigned("/srv/x")) == "")
    }

    @Test(arguments: ["s3.amazonaws.com", "github.io", "app.tenant.example"])
    func sharedHost(host: String) throws {
        #expect(try policy("shared_hosts = [\"*.Tenant.Example.\"]").isSharedHost(host))
        #expect(try !policy("").isSharedHost("not" + "amazonaws.com"))
    }

    @Test(arguments: fixtures("policy-decisions.json").filter { $0.expect.dropped == nil })
    fileprivate func decisionFixtures(fixture: Fixture) throws {
        if fixture.expect.loadRefused == true {
            #expect(throws: PolicyError.self) {
                try fixturePolicy("policy.toml", undecided: fixture.onUndecided)
            }
            return
        }
        let policy = try fixturePolicy("policy.toml", undecided: fixture.onUndecided)
        let owner = (fixture.ownerChoices ?? []).map {
            OwnerChoice(key: $0.key, path: $0.program, host: $0.host, port: $0.port, action: $0.action)
        }
        let found = match(
            policy, fixture.host, program: fixture.subject, port: UInt16(fixture.port)!, owner: owner)
        #expect(policy.about(for: fixture.subject) == fixture.expect.about)
        guard fixture.expect.decidedWithoutJudge == true else {
            #expect(found == nil)
            return
        }
        #expect(found?.decision.verdict == fixture.expect.verdict)
        #expect(found?.decision.source == fixture.expect.source)
        #expect(found?.decision.reason == fixture.expect.reason)
        #expect(found?.decision.duration == fixture.expect.expiresHours.map(RuleDuration.hours) ?? .always)
    }

    @Test(arguments: fixtures("policy-new-decisions.json"))
    fileprivate func priorityFixtures(fixture: Fixture) throws {
        let found = try match(
            fixturePolicy("policy-new.toml"), fixture.host, program: fixture.subject,
            port: UInt16(fixture.port)!)
        #expect(found?.decision.verdict == fixture.expect.fixedVerdict)
        #expect(found?.decision.reason == fixture.expect.reason)
        if found != nil {
            #expect(
                found?.decision.duration == fixture.expect.expiresHours.map(RuleDuration.hours) ?? .always)
        }
    }
}
