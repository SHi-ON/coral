import Foundation
import Testing

@testable import CoralCore

@Suite struct StrictTableTests {
    @Test func aLeftOverKeyIsNamedWithItsTable() throws {
        var root = try StrictTable.document("[[block]]\nhost = 1")
        let tables = try root.tables("block")
        #expect(throws: PolicyError("unknown key \"host\" in block[0]")) { try tables[0].finish() }
    }

    @Test func aWrongTypeNamesTheKey() throws {
        var root = try StrictTable.document("ports = [443]")
        #expect(throws: PolicyError("ports: expected a list of strings")) { try root.strings("ports") }
    }

    @Test func aBrokenValueNobodyReadsStillFails() {
        #expect(throws: PolicyError.self) { try StrictTable.document("mode = garbage") }
    }

    @Test(arguments: [
        "a = 1\na = 2", "[judge]\n[judge]", "judge = {}\n[judge]", "a = [1,,2]", "a = {b=1,,}", "a = ",
        "[judge", "= 1", "a = 01", "a = 1.", "a = .5", "a = +_1", "a = \"x\" extra = 1", "a = \"\\q\"",
        "a = tru", "mode = garbage",
    ])
    func invalidTOML(_ text: String) {  // C1.5
        #expect(throws: PolicyError.self) { try StrictTable.document(text) }
    }

    @Test func aWholeNumberCountsAsANumber() throws {
        var root = try StrictTable.document("x = 1")
        #expect(try root.number("x") == 1)
    }
}
