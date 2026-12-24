import CoralCore
import Foundation
import Testing

@Suite struct TypesTests {
    @Test(arguments: [
        (Signer.apple, #""apple""#), (.adHoc, #""ad_hoc""#), (.unsigned, #""unsigned""#),
        (.developer("Acme"), #"{"developer":"Acme"}"#),
    ])
    func signerKeepsTheStoredForm(signer: Signer, json: String) throws {
        #expect(String(decoding: try JSONEncoder().encode(signer), as: UTF8.self) == json)
        #expect(try JSONDecoder().decode(Signer.self, from: Data(json.utf8)) == signer)
    }

    @Test func fingerprintIsFNV1a() {
        #expect(Fingerprint.of(bytes: []) == "cbf29ce484222325")
        #expect(Fingerprint.of(bytes: Array("a".utf8)) == "af63dc4c8601ec8c")
        #expect(Fingerprint.of(fields: ["ab", "c"]) != Fingerprint.of(fields: ["a", "bc"]))
    }

    @Test func journalSurvivesEncoding() throws {
        let lulu = ProcessIdentity(pid: 7, startSeconds: 8, startMicroseconds: 9)
        let state = JournalState(
            intent: PressIntent(
                operation: "one", lulu: lulu, fingerprint: "f", program: nil, path: "/opt/tool",
                endpoint: Endpoint(shown: "example.com", address: nil, port: 443, transport: "TCP"),
                action: .block, duration: .once, time: Date(timeIntervalSince1970: 5), ruleIDsBefore: ["r"]),
            pressed: [PressedMark(lulu: lulu, fingerprint: "f")])
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(JournalState.self, from: data) == state)
    }
}
