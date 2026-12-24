import CoralCore
import Foundation
import Testing

@Suite struct DisplayTextTests {
    @Test(arguments: [
        ("C14.1", "say \"hi\"\n$(rm -rf /);\r\n`x`\tend", "say 'hi' $(rm -rf /); `x` end"),
        ("C14.1", "a\u{2028}b\u{2029}c\u{85}d\u{0}e", "a b c d e"),
        ("C14.2", "pay\u{202E}lap\u{200B}.ex\u{2066}a\u{FEFF}m\u{AD}ple", "paylap.example"),
        ("C14.2", "a\u{E0041}b\u{3164}c\u{200D}d", "abcd"),
        ("C14.5", "\u{1B}[31mred\u{1B}[0m \u{1B}]0;title\u{07}tool\u{1B}c", "red tool"),
        ("C14.5", "/opt/\u{9B}2Ja\u{1B}]8;;x\u{1B}\\b", "/opt/ab"),
        ("C14.5", "  Über   Tool \u{1B}", "Über Tool"),
    ])
    func cleans(id: String, input: String, expected: String) {
        #expect(DisplayText.quotable(input) == expected)
    }

    @Test(arguments: [("C14.3 title", 60), ("C14.3 body", 240)])
    func cuts(id: String, limit: Int) {
        let long = String(repeating: "a", count: limit + 1)
        #expect(DisplayText.clean(long, limit: limit) == String(repeating: "a", count: limit - 1) + "…")
        let exact = String(repeating: "a", count: limit)
        #expect(DisplayText.clean(exact, limit: limit) == exact)
    }

    @Test func cutToOneOrNothing() {
        #expect(DisplayText.clean("tool", limit: 1) == "…")
        #expect(DisplayText.clean("tool", limit: 0) == "")
        #expect(DisplayText.clean("", limit: 0) == "")
    }

    @Test func cleanLeavesQuotes() {
        #expect(DisplayText.clean("a \"b\"") == "a \"b\"")
    }

    @Test(arguments: [
        (Signer.apple, "Apple"), (.adHoc, "ad-hoc"), (.unsigned, "unsigned"),
        (.developer("Developer ID: \"Example\""), "Developer ID: 'Example'"), (.developer(""), "Developer"),
    ])
    func signerText(signer: Signer, expected: String) {
        #expect(DisplayText.signer(signer) == expected)
    }

    @Test func connectionPutsHostFirstAndBoundsStrangers() {
        let text = DisplayText.connection(
            host: "example.com", port: "443", signer: .unsigned,
            name: "x\" example.org:443 (Apple) " + String(repeating: "n", count: 60),
            path: "/" + String(repeating: "p", count: 80) + "/tool")
        #expect(
            text == "example.com:443 (unsigned) \"x' example.org:443 (Apple) nnnnnnnnnnnn…\" \"…"
                + String(repeating: "p", count: 54) + "/tool\"")
    }

    @Test func timeIsYearFirst() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(DisplayText.time(date, in: .gmt) == "2023-11-14 22:13:20")
    }
}
