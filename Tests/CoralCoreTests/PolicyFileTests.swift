import CoralCore
import Foundation
import Testing

private func load(_ text: String) throws(PolicyError) -> Policy {
    try Policy(data: Data(text.utf8), home: "/Users/ada")
}

private func allow(_ keys: String) -> String { "[[allow]]\nreason = \"r\"\n\(keys)" }
private func block(_ keys: String) -> String { "[[block]]\nreason = \"r\"\n\(keys)" }

private let broken: [(String, String)] = [
    ("C1.2", "on_undecided = \"guess\""),
    ("C1.3", "[judge]\ntimeout_seconds = 301"),
    ("C1.3", "[judge]\ntimeout_seconds = 86400"),
    ("C1.3", "[judge]\ntimeout_seconds = 0"),
    ("C1.4", "[nope]\nx = 1"),
    ("C1.4", "judge.nope = 1"),
    ("C1.4", block("hosts = [\"a.example\"]\n[block.nope]\nx = 1")),
    ("C1.4", "statment = \"x\""),
    ("C1.4", "[judge]\nmodle = \"x\""),
    ("C1.4", "[cutoffs]\nblock = 0.5"),
    ("C1.4", allow("hosts = [\"a.example\"]\nport = [\"1\"]")),
    ("C1.4", "[[about]]\nprograms = [\"/a\"]\ntext = \"t\"\nsignre = \"x\""),
    ("C1.5", allow("hosts = [\"a.example\"]\nports = [443]")),
    ("C1.5", "statement = 1"),
    ("C1.5", "shared_hosts = \"a.example\""),
    ("C1.5", allow("programs = \"/a\"")),
    ("C1.5", allow("hosts = [\"a.example\"]\nexpires_hours = \"2\"")),
    ("C1.5", "listen_act = 1"),
    ("C1.5", "auto_interval_hours = true"),
    ("C1.5", allow("hosts = [\"a.example\"]\nexpires_hours = true")),
    ("C1.5", "[cutoffs]\nblock_telemetry = true"),
    ("C1.5", "statement = 1979-05-27"),
    ("C1.5", "[judge]\ntimeout_seconds = 20.5"),
    ("C1.5", "[judge]\ntimeout_seconds = 9223372036854775808"),
    ("C1.6", "[cutoffs]\nblock_telemetry = 9223372036854775808"),
    ("C1.6", "[cutoffs]\nblock_telemetry = 1.5"),
    ("C1.6", "[cutoffs]\nblock_forbidden = -0.1"),
    ("C1.6", "[cutoffs]\nallow_known_min = nan"),
    ("C1.6", "[cutoffs]\nallow_expected_min = inf"),
    ("C1.7", "[[block]]\nhosts = [\"a.example\"]"),
    ("C1.7", "[[allow]]\nreason = \" \"\nhosts = [\"a.example\"]"),
    ("C1.8", block("ports = [\"443\"]")),
    ("C1.9", allow("signer = \"\"\nhosts = [\"a.example\"]")),
    ("C1.9", block("signer = \"\"\nhosts = [\"a.example\"]")),
    ("C1.13", block("hosts = [\"10.0.0.0/33\"]")),
    ("C1.13", block("hosts = [\"999.0.0.0/24\"]")),
    ("C1.13", block("hosts = [\"example.com/24\"]")),
    ("C1.14", block("hosts = [\"foo*bar\"]")),
    ("C1.14", block("hosts = [\"a.*.example\"]")),
    ("C1.14", allow("hosts = [\"example.*\"]")),
    ("C1.14", allow("hosts = [\"*.\"]")),
    ("C1.15", block("programs = [\"\"]")),
    ("C1.16", "[[about]]\nprograms = [\"/a\"]"),
    ("C1.16", "[[about]]\nprograms = [\"/a\"]\ntext = \"\""),
    ("C1.16", "[[about]]\ntext = \"t\""),
    ("C1.16", "[[about]]\nprograms = [\"\"]\ntext = \"t\""),
    ("C1.16", "[[about]]\nprograms = [\"/a\"]\ntext = \"t\"\nsigner = \"\""),
    ("C1.17", "shared_hosts = [\"\"]"),
    ("C1.17", "shared_hosts = [\"*\"]"),
    ("C1.17", "shared_hosts = [\"a/b\"]"),
    ("C1.18", allow("programs = [\"/a\"]\nrequire_signer = true")),
    ("C1.18", allow("signer = \"X\"\nrequire_signer = true")),
    ("C1.19", allow("hosts = [\"a.example\"]\nexpires_hours = 0")),
    ("C1.19", allow("hosts = [\"a.example\"]\nexpires_hours = 24")),
    ("C1.19", block("hosts = [\"a.example\"]\nexpires_hours = 2")),
    ("C1.20", allow("hosts = [\"a.example\"]\nports = [\"0\"]")),
    ("C1.20", allow("hosts = [\"a.example\"]\nports = [\"65536\"]")),
    ("C1.20", allow("hosts = [\"a.example\"]\nports = [\"5000-4000\"]")),
    ("C1.20", allow("hosts = [\"a.example\"]\nports = [\"https\"]")),
    ("C1.21", allow("hosts = [\"a.example\"]\nbundle_ids = [\"a.b\"]")),
    ("C1.21", allow("signer = \"X\"\nbundle_ids = [\"a.b.*\"]")),
    ("C1.22", allow("signer = \"X\"\nany_host = true\nhosts = [\"a.example\"]")),
    ("C1.22", allow("hosts = [\"a.example\"]\nany_host = true")),
    ("C1.22", allow("hosts = [\"a.example\"]\nover_general_blocks = true")),
    ("C1.22", block("signer = \"X\"\nany_host = true")),
    ("C1.22", block("signer = \"X\"\nover_general_blocks = true")),
    ("C1.25", "mode = \"always\""),
    ("C1.25", "auto_interval_hours = 0"),
    ("C1.25", "listen_act = \"yes\""),
]

@Suite struct PolicyFileTests {
    @Test func emptyFileHasTheDefaults() throws {  // C1.1
        let policy = try load("")
        #expect(policy.judge.timeoutSeconds == 20 && policy.judge.model == "@judge")
        #expect(policy.cutoffs.blockTelemetry == 0.75 && policy.cutoffs.allowForbiddenMax == 0.25)
        #expect(policy.onUndecided == .leave)
    }

    @Test(arguments: [("leave", Undecided.leave), ("allow_all", .allowAll)])
    func undecidedWords(word: String, value: Undecided) throws {  // C1.2
        #expect(try load("on_undecided = \"\(word)\"").onUndecided == value)
    }

    @Test(arguments: ["block", "allow"])
    func removedUndecidedWordsNameTheValidOnes(word: String) {  // C1.2
        let error = #expect(throws: PolicyError.self) { try load("on_undecided = \"\(word)\"") }
        #expect(error?.description.contains("\"leave\" or \"allow_all\"") == true)
    }

    @Test func timeoutAtTheCapLoads() throws {  // C1.3
        #expect(try load("[judge]\ntimeout_seconds = 300").judge.timeoutSeconds == 300)
    }

    @Test(arguments: broken)
    func refused(id: String, text: String) {
        #expect(throws: PolicyError.self) { try load(text) }
    }

    @Test func homeFolderStartsTheJudgePath() throws {
        #expect(try load("[judge]\nomp = \"~/.local/bin/omp\"").judge.omp == "/Users/ada/.local/bin/omp")
        #expect(try load("[judge]\nomp = \"/opt/x/~/omp\"").judge.omp == "/opt/x/~/omp")
        #expect(try load("[judge]\nomp = \"~bob/omp\"").judge.omp == "~bob/omp")
    }

    @Test(arguments: ["*", "", "/", "~", "0.0.0.0/0", "::/0", "::ffff:0.0.0.0/96", "10.0.0.0/00"])
    func allowHostMatchingEverything(host: String) {  // C1.10
        #expect(throws: PolicyError.self) { try load(allow("hosts = [\"\(host)\"]")) }
    }

    @Test(arguments: ["*", "", "/", "~", "/*", "/**", "//", "~//", "/*/", "/*/*", "~//*", "///"])
    func allowProgramMatchingEverything(program: String) {  // C1.11
        #expect(throws: PolicyError.self) { try load(allow("programs = [\"\(program)\"]")) }
    }

    @Test func blockMayMatchEverything() throws {  // C1.12
        let policy = try load(block("hosts = [\"*\"]\nprograms = [\"/\"]"))
        #expect(policy.block.first?.hosts == [.any])
    }

    @Test func oldKeysLoadAndAreReported() throws {  // C1.25, C1.26
        let policy = try load("mode = \"auto\"\nauto_interval_hours = 4\nlisten_act = true")
        #expect(policy.oldKeys == ["mode", "auto_interval_hours", "listen_act"])
    }

    @Test func errorNamesTheEntry() {  // C1.27
        let good = block("hosts = [\"a.example\"]\n")
        let error = #expect(throws: PolicyError.self) {
            try load(good + good + block("hosts = [\"a*\"]"))
        }
        #expect(error?.description == "block[2] (r): invalid host \"a*\"")
    }

    @Test func fingerprintFollowsTheBytes() throws {  // C1.28
        #expect(try load("").fingerprint == "cbf29ce484222325")
        #expect(try load("statement = \"a\"").fingerprint == load("statement = \"a\"").fingerprint)
        #expect(try load("statement = \"a\"").fingerprint != load("statement = \"b\"").fingerprint)
    }

    @Test func aBrokenFileKeepsTheLastGoodPolicyAndStopsActing() {  // C1.23
        var store = PolicyStore(home: "/Users/ada")
        store.load(Data("statement = \"first\"".utf8))
        let good = store.status
        store.load(Data("statement = 1".utf8))
        #expect(store.policy?.statement == "first" && store.actingPolicy == nil)
        #expect(store.status.fingerprint == good.fingerprint && store.status.problem != nil)
        store.load(Data("statement = \"second\"".utf8))
        #expect(store.actingPolicy?.statement == "second" && store.status.problem == nil)
        store.fail("missing")
        #expect(store.actingPolicy == nil && store.policy != nil)
    }

    @Test func theSameTextAgainGivesTheSameOutcome() {
        var store = PolicyStore(home: "/Users/ada")
        let good = Data("statement = \"first\"".utf8)
        store.load(good)
        store.fail("missing")
        store.load(good)
        #expect(store.actingPolicy?.statement == "first" && store.problem == nil)
        let broken = Data("statement = 1".utf8)
        store.load(broken)
        let refused = store.status
        store.fail("missing")
        store.load(broken)
        #expect(store.actingPolicy == nil && store.status == refused)
    }

    @Test func aBrokenFileAtStartGivesNoPolicy() {  // C1.24
        var store = PolicyStore(home: "/Users/ada")
        store.load(Data([0xff]))
        #expect(store.actingPolicy == nil && store.status.fingerprint == "" && store.status.problem != nil)
    }
}
