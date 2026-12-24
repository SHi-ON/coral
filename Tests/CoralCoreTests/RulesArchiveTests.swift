import CoralCore
import Foundation
import Testing

enum PNode {
    case bool(Bool)
    case int(Int)
    case real(Double)
    case date(Double)
    case data([UInt8])
    case string(String)
    case uid(Int)
    case array([Int])
    case dict(keys: [Int], values: [Int])
}

/// Builds a `bplist00` NSKeyedArchiver file from plain plist nodes. `objects` is `$objects`:
/// a slot index is the UID that points at it. Slot 0 is `$null`.
final class PBuilder {
    private(set) var nodes: [PNode] = []
    private(set) var objects: [Int] = []

    init() {
        _ = archivedSlot(.string("$null"))
    }

    @discardableResult
    func put(_ node: PNode) -> Int {
        nodes.append(node)
        return nodes.count - 1
    }

    func slot() -> Int {
        objects.append(-1)
        return objects.count - 1
    }

    func setSlot(_ slot: Int, _ ref: Int) {
        objects[slot] = ref
    }

    @discardableResult
    func archivedSlot(_ node: PNode) -> Int {
        let slot = slot()
        objects[slot] = put(node)
        return slot
    }

    /// A plist reference to a UID object for `slot`, as archived fields hold.
    func ref(_ slot: Int) -> Int {
        put(.uid(slot))
    }

    func key(_ text: String) -> Int {
        put(.string(text))
    }

    /// The `bplist00` bytes for an archive whose `$top.root` is the value `rootValue` holds.
    func finish(rootValue: Int, includeTop: Bool = true) -> [UInt8] {
        let topRef: Int
        if includeTop {
            topRef = put(.dict(keys: [key("root")], values: [rootValue]))
        } else {
            topRef = put(.dict(keys: [], values: []))
        }
        let objectsRef = put(.array(objects))
        var keys = [key("$objects"), key("$archiver")]
        var values = [objectsRef, key("NSKeyedArchiver")]
        if includeTop {
            keys.append(key("$top"))
            values.append(topRef)
        }
        let top = put(.dict(keys: keys, values: values))
        let refSize = byteWidth(max(0, nodes.count - 1))
        let payloads = nodes.map { encode($0, refSize: refSize) }
        var offsets: [Int] = []
        var at = 8
        for payload in payloads {
            offsets.append(at)
            at += payload.count
        }
        let offsetSize = byteWidth(offsets.max() ?? 8)
        var bytes = Array("bplist00".utf8)
        for payload in payloads { bytes += payload }
        for offset in offsets { bytes += bigEndian(offset, size: offsetSize) }
        bytes += [0, 0, 0, 0, 0, 0, UInt8(offsetSize), UInt8(refSize)]
        bytes += bigEndian(nodes.count, size: 8)
        bytes += bigEndian(top, size: 8)
        bytes += bigEndian(at, size: 8)
        return bytes
    }

    func byteWidth(_ value: Int) -> Int {
        var width = 1
        var rest = value
        while rest > 0xFF {
            rest >>= 8
            width += 1
        }
        return width
    }

    func bigEndian(_ value: Int, size: Int) -> [UInt8] {
        (0..<size).map { UInt8((value >> (8 * (size - 1 - $0))) & 0xFF) }
    }

    func intBytes(_ value: Int) -> [UInt8] {
        for size in [1, 2, 4, 8] where value >= 0 && (size == 8 || value < (1 << (8 * size))) {
            return [UInt8(size == 1 ? 0x10 : size == 2 ? 0x11 : size == 4 ? 0x12 : 0x13)]
                + bigEndian(value, size: size)
        }
        return [0x13] + bigEndian(value, size: 8)
    }

    func lengthHeader(_ nibble: UInt8, _ length: Int) -> [UInt8] {
        if length < 15 { return [nibble << 4 | UInt8(length)] }
        return [nibble << 4 | 0x0F] + intBytes(length)
    }

    func refsBytes(_ refs: [Int], refSize: Int) -> [UInt8] {
        refs.flatMap { bigEndian($0, size: refSize) }
    }

    func encode(_ node: PNode, refSize: Int) -> [UInt8] {
        switch node {
        case .bool(let value):
            return [value ? 0x09 : 0x08]
        case .int(let value):
            return intBytes(value)
        case .real(let value):
            return [0x23] + bigEndian(Int(Int64(bitPattern: value.bitPattern)), size: 8)
        case .date(let value):
            return [0x33] + bigEndian(Int(Int64(bitPattern: value.bitPattern)), size: 8)
        case .data(let bytes):
            return lengthHeader(0x4, bytes.count) + bytes
        case .string(let text):
            if text.utf8.allSatisfy({ $0 < 0x80 }) {
                return lengthHeader(0x5, text.utf8.count) + Array(text.utf8)
            }
            let units = Array(text.utf16)
            return lengthHeader(0x6, units.count)
                + units.flatMap { bigEndian(Int($0), size: 2) }
        case .uid(let value):
            let size = byteWidth(value)
            return [UInt8(0x80 | (size - 1))] + bigEndian(value, size: size)
        case .array(let refs):
            return lengthHeader(0xA, refs.count) + refsBytes(refs, refSize: refSize)
        case .dict(let keys, let values):
            return lengthHeader(0xD, keys.count) + refsBytes(keys, refSize: refSize)
                + refsBytes(values, refSize: refSize)
        }
    }
}

@Suite struct RulesArchiveTests {
    static let utc = TimeZone(secondsFromGMT: 0)!
    static let leaf = "Developer ID Application: Example (EXAMPLE1)"

    static func packageRoot() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func fixtureRules() throws -> [LuLuRule] {
        let url = packageRoot().appending(path: "Tests/Fixtures/rules.plist")
        return try RulesArchive.parse([UInt8](try Data(contentsOf: url)))
    }

    static func fixtureText(_ name: String) throws -> String {
        let url = packageRoot().appending(path: "Tests/Fixtures/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// A field value held in its own `$objects` slot, reached by UID.
    static func field(_ builder: PBuilder, _ node: PNode) -> Int {
        builder.ref(builder.archivedSlot(node))
    }

    static func defaultFields(_ builder: PBuilder, uuid: String = "u1") -> [(String, Int)] {
        [
            ("uuid", field(builder, .string(uuid))),
            ("key", field(builder, .string("com.example.tool"))),
            ("path", field(builder, .string("/opt/example/tool"))),
            ("name", field(builder, .string("tool"))),
            ("endpointAddr", field(builder, .string("api.site.example"))),
            ("endpointPort", field(builder, .string("443"))),
            ("type", field(builder, .int(3))),
            ("action", field(builder, .int(1))),
            ("creation", field(builder, .date(800_000_000))),
        ]
    }

    static func replacing(
        _ fields: [(String, Int)], _ name: String, _ value: Int?
    ) -> [(String, Int)] {
        var result = fields.filter { $0.0 != name }
        if let value { result.append((name, value)) }
        return result
    }

    static func classSlot(
        _ builder: PBuilder, name: PNode = .string("Rule"), includeName: Bool = true
    ) -> Int {
        let classes = builder.archivedSlot(
            .array([
                builder.ref(builder.archivedSlot(.string("Rule"))),
                builder.ref(builder.archivedSlot(.string("NSObject"))),
            ]))
        var keys: [Int] = []
        var values: [Int] = []
        if includeName {
            keys.append(builder.key("$classname"))
            values.append(builder.ref(builder.archivedSlot(name)))
        }
        keys.append(builder.key("$classes"))
        values.append(builder.ref(classes))
        let slot = builder.slot()
        builder.setSlot(slot, builder.put(.dict(keys: keys, values: values)))
        return slot
    }

    static func ruleSlot(
        _ builder: PBuilder, fields: [(String, Int)], givenClassSlot: Int? = nil
    ) -> Int {
        var all = fields
        all.append(("$class", builder.ref(givenClassSlot ?? classSlot(builder))))
        let slot = builder.slot()
        builder.setSlot(
            slot,
            builder.put(.dict(keys: all.map { builder.key($0.0) }, values: all.map { $0.1 })))
        return slot
    }

    /// An archive whose root holds program "com.example.tool" with the given rule slots.
    static func archiveBytes(_ builder: PBuilder, ruleSlots: [Int]) -> [UInt8] {
        let rules = builder.archivedSlot(.array(ruleSlots.map { builder.ref($0) }))
        let program = builder.archivedSlot(
            .dict(keys: [builder.key("rules")], values: [builder.ref(rules)]))
        let root = builder.archivedSlot(
            .dict(keys: [builder.key("com.example.tool")], values: [builder.ref(program)]))
        return builder.finish(rootValue: builder.ref(root))
    }

    static func oneRule(_ fields: [(String, Int)]) throws -> LuLuRule {
        let builder = PBuilder()
        let rules = try RulesArchive.parse(
            archiveBytes(builder, ruleSlots: [ruleSlot(builder, fields: fields)]))
        return try #require(rules.first)
    }

    static func oneRule(_ build: (PBuilder) -> [(String, Int)]) throws -> LuLuRule {
        let builder = PBuilder()
        let fields = build(builder)
        let rules = try RulesArchive.parse(
            archiveBytes(builder, ruleSlots: [ruleSlot(builder, fields: fields)]))
        return try #require(rules.first)
    }

    static func parseError(_ bytes: [UInt8]) -> ArchiveError? {
        do {
            _ = try RulesArchive.parse(bytes)
            return nil
        } catch {
            return error
        }
    }

    static func expectError(_ bytes: [UInt8], contains texts: [String]) {
        guard let error = parseError(bytes) else {
            Issue.record("expected an error")
            return
        }
        for text in texts {
            #expect(error.description.contains(text), "error '\(error)' should name '\(text)'")
        }
    }

    @Test("C13.1 a full rule decodes every field")
    func fullRule() throws {
        let rule = try Self.oneRule { builder in
            var fields = Self.defaultFields(builder, uuid: "full-1")
            fields = Self.replacing(fields, "key", Self.field(builder, .string("com.example.full")))
            fields = Self.replacing(fields, "path", Self.field(builder, .string("/opt/example/full")))
            fields = Self.replacing(fields, "name", Self.field(builder, .string("full")))
            fields = Self.replacing(fields, "endpointAddr", Self.field(builder, .string("*.site.example")))
            fields = Self.replacing(fields, "endpointPort", Self.field(builder, .string("*")))
            fields = Self.replacing(fields, "type", Self.field(builder, .int(4)))
            fields = Self.replacing(fields, "action", Self.field(builder, .int(0)))
            fields = Self.replacing(fields, "creation", Self.field(builder, .date(700_000_000.5)))
            fields = Self.replacing(fields, "isDisabled", Self.field(builder, .int(1)))
            fields = Self.replacing(fields, "pid", Self.field(builder, .int(4242)))
            fields = Self.replacing(fields, "expiration", Self.field(builder, .date(800_086_400)))
            fields = Self.replacing(fields, "scope", Self.field(builder, .int(2)))
            fields = Self.replacing(
                fields, "endpointHost", Self.field(builder, .string("files.site.example")))
            fields = Self.replacing(fields, "isEndpointAddrRegex", Self.field(builder, .int(3)))
            fields = Self.replacing(fields, "mystery", Self.field(builder, .string("x")))
            let authorities = builder.archivedSlot(
                .array([builder.ref(builder.archivedSlot(.string(Self.leaf)))]))
            let csInfo = builder.archivedSlot(
                .dict(
                    keys: [
                        builder.key("signatureStatus"), builder.key("signatureSigner"),
                        builder.key("signatureAuthorities"),
                    ],
                    values: [
                        Self.field(builder, .int(0)), Self.field(builder, .int(2)),
                        builder.ref(authorities),
                    ]))
            fields.append(("csInfo", builder.ref(csInfo)))
            return fields
        }
        #expect(
            rule
                == LuLuRule(
                    uuid: "full-1", key: "com.example.full", path: "/opt/example/full", name: "full",
                    signer: .developer(Self.leaf), host: "*.site.example", port: "*", action: .block,
                    kind: 4, matchType: .glob, disabled: true, created: 1_678_307_200, scope: 2,
                    expiration: 1_778_393_600, pid: 4242, temporary: true,
                    endpointHost: "files.site.example", unnamedStoredFields: true))
    }

    @Test("C13.2 kind words for types 0, 1, 2, 3, 4, 5 and 99")
    func kindWords() throws {
        let builder = PBuilder()
        var slots: [Int] = []
        for (index, type) in [0, 1, 2, 3, 4, 5, 99].enumerated() {
            var fields = Self.defaultFields(builder, uuid: "kind-\(index)")
            fields = Self.replacing(fields, "type", Self.field(builder, .int(type)))
            slots.append(Self.ruleSlot(builder, fields: fields))
        }
        let rules = try RulesArchive.parse(Self.archiveBytes(builder, ruleSlots: slots))
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(Self.listJSON(rules).utf8)) as? [[String: Any]])
        #expect(
            json.compactMap { $0["kind"] as? String }
                == ["default", "apple", "baseline", "user", "passive", "recent", "unknown(99)"])
    }

    static func listJSON(_ rules: [LuLuRule]) -> String {
        RulesArchive.listJSON(rules, timeZone: utc)
    }

    @Test("C13.3 inline action and disabled values")
    func inlineValues() throws {
        let rule = try Self.oneRule { builder in
            var fields = Self.defaultFields(builder)
            fields = Self.replacing(fields, "action", builder.put(.int(1)))
            fields = Self.replacing(fields, "isDisabled", builder.put(.int(1)))
            return fields
        }
        #expect(rule.action == .allow && rule.disabled)
    }

    @Test("C13.4 disabled, pid, expiration and creation forms")
    func optionalForms() throws {
        for (value, expected) in [(0, false), (1, true)] {
            let rule = try Self.oneRule { builder in
                Self.replacing(
                    Self.defaultFields(builder), "isDisabled", Self.field(builder, .int(value)))
            }
            #expect(rule.disabled == expected)
        }
        let nilDisabled = try Self.oneRule { builder in
            Self.replacing(Self.defaultFields(builder), "isDisabled", builder.ref(0))
        }
        #expect(!nilDisabled.disabled)
        let withPid = try Self.oneRule { builder in
            Self.replacing(Self.defaultFields(builder), "pid", Self.field(builder, .int(4242)))
        }
        #expect(withPid.pid == 4242 && withPid.temporary)
        let withExpiration = try Self.oneRule { builder in
            Self.replacing(
                Self.defaultFields(builder), "expiration", Self.field(builder, .date(800_086_400)))
        }
        #expect(withExpiration.expiration == 1_778_393_600 && withExpiration.temporary)
        // A bare number counts from 2001-01-01; an inline plist date converts the same way.
        let intCreation = try Self.oneRule { builder in
            Self.replacing(Self.defaultFields(builder), "creation", Self.field(builder, .int(800_000_000)))
        }
        let inlineCreation = try Self.oneRule { builder in
            Self.replacing(Self.defaultFields(builder), "creation", builder.put(.date(800_000_000)))
        }
        #expect(intCreation.created == 1_778_307_200)
        #expect(inlineCreation.created == 1_778_307_200)
    }

    @Test("C13.5 signer from csInfo")
    func signerForms() throws {
        func rule(signer: Int, status: Int = 0, authorities: Bool = true) throws -> Signer {
            try Self.oneRule { builder in
                var keys = [builder.key("signatureStatus"), builder.key("signatureSigner")]
                var values = [Self.field(builder, .int(status)), Self.field(builder, .int(signer))]
                if authorities {
                    let list = builder.archivedSlot(
                        .array([builder.ref(builder.archivedSlot(.string(Self.leaf)))]))
                    keys.append(builder.key("signatureAuthorities"))
                    values.append(builder.ref(list))
                }
                let csInfo = builder.archivedSlot(.dict(keys: keys, values: values))
                var fields = Self.defaultFields(builder)
                fields.append(("csInfo", builder.ref(csInfo)))
                return fields
            }.signer
        }
        #expect(try rule(signer: 0) == .unsigned)
        #expect(try rule(signer: 1) == .apple)
        #expect(try rule(signer: 2) == .developer(Self.leaf))
        #expect(try rule(signer: 3) == .developer(Self.leaf))
        #expect(try rule(signer: 4) == .adHoc)
        #expect(try rule(signer: 1, status: -1) == .unsigned)
        #expect(try rule(signer: 1, status: 7) == .unsigned)
        #expect(try rule(signer: 2, authorities: false) == .developer(""))
        let nilInfo = try Self.oneRule { builder in
            var fields = Self.defaultFields(builder)
            fields.append(("csInfo", builder.ref(0)))
            return fields
        }
        #expect(nilInfo.signer == .unsigned)
        let noInfo = try Self.oneRule { builder in Self.defaultFields(builder) }
        #expect(noInfo.signer == .unsigned)
        // A leaf authority that is not a string fails the whole reading.
        let badLeaf = PBuilder()
        let authorities = badLeaf.archivedSlot(.array([badLeaf.ref(badLeaf.archivedSlot(.int(7)))]))
        let csInfo = badLeaf.archivedSlot(
            .dict(
                keys: [
                    badLeaf.key("signatureStatus"), badLeaf.key("signatureSigner"),
                    badLeaf.key("signatureAuthorities"),
                ],
                values: [
                    Self.field(badLeaf, .int(0)), Self.field(badLeaf, .int(2)), badLeaf.ref(authorities),
                ]))
        var badFields = Self.defaultFields(badLeaf)
        badFields.append(("csInfo", badLeaf.ref(csInfo)))
        Self.expectError(
            Self.archiveBytes(badLeaf, ruleSlots: [Self.ruleSlot(badLeaf, fields: badFields)]),
            contains: ["signatureAuthorities"])
    }

    @Test("C13.6 an unreachable rule is not listed")
    func unreachableRule() throws {
        let builder = PBuilder()
        let listed = Self.ruleSlot(builder, fields: Self.defaultFields(builder, uuid: "listed"))
        _ = Self.ruleSlot(builder, fields: Self.defaultFields(builder, uuid: "hidden"))
        let rules = try RulesArchive.parse(Self.archiveBytes(builder, ruleSlots: [listed]))
        #expect(rules.map(\.uuid) == ["listed"])
    }

    @Test("C13.7 a damaged reachable rule fails the whole reading, naming the rule")
    func damagedRules() throws {
        let missingUUID = PBuilder()
        let missingFields = Self.replacing(Self.defaultFields(missingUUID), "uuid", nil)
        Self.expectError(
            Self.archiveBytes(missingUUID, ruleSlots: [Self.ruleSlot(missingUUID, fields: missingFields)]),
            contains: ["uuid"])
        let missingPath = PBuilder()
        let noPath = Self.replacing(
            Self.defaultFields(missingPath, uuid: "broken-path"), "path", nil)
        Self.expectError(
            Self.archiveBytes(missingPath, ruleSlots: [Self.ruleSlot(missingPath, fields: noPath)]),
            contains: ["broken-path", "path"])
        let badAction = PBuilder()
        let actionSeven = Self.replacing(
            Self.defaultFields(badAction, uuid: "broken-action"), "action",
            Self.field(badAction, .int(7)))
        Self.expectError(
            Self.archiveBytes(badAction, ruleSlots: [Self.ruleSlot(badAction, fields: actionSeven)]),
            contains: ["broken-action", "invalid action 7"])
        let dangling = PBuilder()
        let danglingFields = Self.replacing(
            Self.defaultFields(dangling), "uuid", dangling.put(.uid(9999)))
        Self.expectError(
            Self.archiveBytes(dangling, ruleSlots: [Self.ruleSlot(dangling, fields: danglingFields)]),
            contains: ["dangling UID 9999"])
    }

    @Test("C13.8 wrong roots fail")
    func wrongRoots() throws {
        let stringRoot = PBuilder()
        let textSlot = stringRoot.archivedSlot(.string("not a dictionary"))
        #expect(
            Self.parseError(stringRoot.finish(rootValue: stringRoot.ref(textSlot)))
                == .wrongRoot("$top.root is not a UID of a dictionary"))
        let danglingRoot = PBuilder()
        #expect(
            Self.parseError(danglingRoot.finish(rootValue: danglingRoot.put(.uid(9999))))
                == .wrongRoot("$top.root is not a UID of a dictionary"))
        let noTop = PBuilder()
        #expect(Self.parseError(noTop.finish(rootValue: noTop.put(.uid(0)), includeTop: false)) != nil)
        #expect(Self.parseError(Array("not a plist at all, really".utf8)) == .notAPlist)
        #expect(Self.parseError([]) == .notAPlist)
    }

    @Test("C13.9 self references and UID cycles fail instead of hanging")
    func cycles() throws {
        // The uuid field is a UID to its own slot, which holds that same UID object.
        let selfField = PBuilder()
        let uuidSlot = selfField.slot()
        let uuidRef = selfField.put(.uid(uuidSlot))
        selfField.setSlot(uuidSlot, uuidRef)
        var fields = Self.defaultFields(selfField)
        fields = Self.replacing(fields, "uuid", uuidRef)
        Self.expectError(
            Self.archiveBytes(selfField, ruleSlots: [Self.ruleSlot(selfField, fields: fields)]),
            contains: ["UID cycle"])
        // NS.number points back at its own dictionary.
        let numbering = PBuilder()
        let numberSlot = numbering.slot()
        let numberDict = numbering.put(
            .dict(keys: [numbering.key("NS.number")], values: [numbering.ref(numberSlot)]))
        numbering.setSlot(numberSlot, numberDict)
        var numberFields = Self.defaultFields(numbering, uuid: "broken-number")
        numberFields = Self.replacing(numberFields, "action", numbering.ref(numberSlot))
        Self.expectError(
            Self.archiveBytes(numbering, ruleSlots: [Self.ruleSlot(numbering, fields: numberFields)]),
            contains: ["broken-number", "action"])
        // A UID chain cycle reachable from the root but used by no field still fails the reading.
        let looped = PBuilder()
        let loopA = looped.slot()
        let loopB = looped.slot()
        looped.setSlot(loopA, looped.put(.uid(loopB)))
        looped.setSlot(loopB, looped.put(.uid(loopA)))
        let rule = Self.ruleSlot(looped, fields: Self.defaultFields(looped))
        let rules = looped.archivedSlot(.array([looped.ref(rule)]))
        let program = looped.archivedSlot(
            .dict(
                keys: [looped.key("rules"), looped.key("loop")],
                values: [looped.ref(rules), looped.ref(loopA)]))
        let root = looped.archivedSlot(
            .dict(keys: [looped.key("com.example.tool")], values: [looped.ref(program)]))
        Self.expectError(looped.finish(rootValue: looped.ref(root)), contains: ["UID cycle"])
    }

    @Test("C13.10 a reachable dictionary that references itself finishes the walk")
    func selfReferencingDictionary() throws {
        let builder = PBuilder()
        let rule = Self.ruleSlot(builder, fields: Self.defaultFields(builder, uuid: "kept"))
        let rules = builder.archivedSlot(.array([builder.ref(rule)]))
        let program = builder.slot()
        let programDict = builder.put(
            .dict(
                keys: [builder.key("rules"), builder.key("self")],
                values: [builder.ref(rules), builder.ref(program)]))
        builder.setSlot(program, programDict)
        let root = builder.archivedSlot(
            .dict(keys: [builder.key("com.example.tool")], values: [builder.ref(program)]))
        let parsed = try RulesArchive.parse(builder.finish(rootValue: builder.ref(root)))
        #expect(parsed.map(\.uuid) == ["kept"])
    }

    @Test("C13.10 deeply nested containers finish without recursion")
    func deeplyNested() throws {
        let builder = PBuilder()
        var slot = builder.archivedSlot(.string("core"))
        for _ in 0..<20_000 {
            slot = builder.archivedSlot(.array([builder.ref(slot)]))
        }
        let program = builder.archivedSlot(
            .dict(keys: [builder.key("deep")], values: [builder.ref(slot)]))
        let root = builder.archivedSlot(
            .dict(keys: [builder.key("com.example.tool")], values: [builder.ref(program)]))
        let parsed = try RulesArchive.parse(builder.finish(rootValue: builder.ref(root)))
        #expect(parsed == [])
    }

    @Test("C13.11 numbers held in an NS.number dictionary, and archived dictionaries, decode")
    func wrappedNumbers() throws {
        let wrapped = try Self.oneRule { builder in
            let number = builder.archivedSlot(.int(2))
            let dict = builder.archivedSlot(
                .dict(keys: [builder.key("NS.number")], values: [builder.ref(number)]))
            return Self.replacing(Self.defaultFields(builder), "type", builder.ref(dict))
        }
        #expect(wrapped.kind == 2)
        // The rule itself stored as NS.keys/NS.objects.
        let builder = PBuilder()
        let plain = Self.defaultFields(builder)
        let keysArray = builder.archivedSlot(
            .array(plain.map { builder.ref(builder.archivedSlot(.string($0.0))) }))
        let valuesArray = builder.archivedSlot(.array(plain.map(\.1)))
        let rule = builder.slot()
        let dict = builder.put(
            .dict(
                keys: [builder.key("NS.keys"), builder.key("NS.objects"), builder.key("$class")],
                values: [
                    builder.ref(keysArray), builder.ref(valuesArray),
                    builder.ref(Self.classSlot(builder)),
                ]))
        builder.setSlot(rule, dict)
        let parsed = try RulesArchive.parse(Self.archiveBytes(builder, ruleSlots: [rule]))
        #expect(parsed.first?.uuid == "u1")
    }

    @Test("C13.12 a missing or non-string name falls back to the last path component")
    func nameFallbacks() throws {
        enum Variant { case int, bool, array, dict, data, null, missing, empty }
        let variants: [(Variant, String)] = [
            (.int, "tool"), (.bool, "tool"), (.array, "tool"), (.dict, "tool"), (.data, "tool"),
            (.null, "tool"), (.missing, "tool"), (.empty, ""),
        ]
        for (variant, expected) in variants {
            let rule = try Self.oneRule { builder in
                var fields = Self.defaultFields(builder)
                fields = Self.replacing(fields, "path", Self.field(builder, .string("/opt/example/tool/")))
                let value: Int? =
                    switch variant {
                    case .int: Self.field(builder, .int(7))
                    case .bool: builder.put(.bool(true))
                    case .array: Self.field(builder, .array([]))
                    case .dict: Self.field(builder, .dict(keys: [], values: []))
                    case .data: Self.field(builder, .data([1, 2]))
                    case .null: builder.ref(0)
                    case .missing: nil
                    case .empty: Self.field(builder, .string(""))
                    }
                return Self.replacing(fields, "name", value)
            }
            #expect(rule.name == expected)
        }
    }

    @Test("C13.13 and C13.14 match types from the stored field and derived from the address")
    func matchTypes() throws {
        func derived(_ host: String) throws -> MatchType {
            try Self.oneRule { builder in
                Self.replacing(
                    Self.defaultFields(builder), "endpointAddr", Self.field(builder, .string(host)))
            }.matchType
        }
        func stored(_ value: PNode, direct: Bool = false) throws -> MatchType {
            try Self.oneRule { builder in
                let ref = direct ? builder.put(value) : Self.field(builder, value)
                return Self.replacing(Self.defaultFields(builder), "isEndpointAddrRegex", ref)
            }.matchType
        }
        #expect(try stored(.int(0)) == .exact)
        #expect(try stored(.int(1)) == .regex)
        #expect(try stored(.int(2)) == .cidr)
        #expect(try stored(.int(3)) == .glob)
        #expect(try stored(.int(99)) == .other(99))
        #expect(try derived("api.site.example") == .exact)
        #expect(try stored(.string("yes")) == .regex)
        #expect(try stored(.bool(true)) == .regex)
        #expect(try stored(.bool(true), direct: true) == .regex)
        #expect(try stored(.bool(false), direct: true) == .exact)
        #expect(try stored(.int(0), direct: true) == .exact)
        let glob = try Self.oneRule { builder in
            var fields = Self.defaultFields(builder)
            fields = Self.replacing(fields, "endpointAddr", Self.field(builder, .string("*.site.example")))
            fields = Self.replacing(fields, "isEndpointAddrRegex", builder.put(.int(0)))
            return fields
        }
        #expect(glob.matchType == .glob)
        let range = try Self.oneRule { builder in
            var fields = Self.defaultFields(builder)
            fields = Self.replacing(fields, "endpointAddr", Self.field(builder, .string("10.9.0.0/24")))
            fields = Self.replacing(fields, "isEndpointAddrRegex", builder.put(.int(0)))
            return fields
        }
        #expect(range.matchType == .cidr)
        #expect(try derived("^a[0-9]+\\.site\\.example$") == .regex)
        #expect(try derived("203.0.113.0/24") == .cidr)
        #expect(try derived("203.0.113.1 - 203.0.113.9") == .cidr)
        #expect(try derived("*") == .exact)
    }

    @Test("C13.15 a wrong header, truncated file or bad offset fails the whole reading")
    func damagedFixture() throws {
        var bytes = [UInt8](
            try Data(contentsOf: Self.packageRoot().appending(path: "Tests/Fixtures/rules.plist")))
        #expect(Self.parseError(bytes) == nil)
        bytes.replaceSubrange(0..<8, with: Array("bplist01".utf8))
        #expect(Self.parseError(bytes) == .notAPlist)
        var truncated = [UInt8](
            try Data(contentsOf: Self.packageRoot().appending(path: "Tests/Fixtures/rules.plist")))
        truncated.removeLast(10)
        #expect(Self.parseError(truncated) != nil)
        var badOffset = [UInt8](
            try Data(contentsOf: Self.packageRoot().appending(path: "Tests/Fixtures/rules.plist")))
        let trailer = badOffset.count - 32
        let table = badOffset[(trailer + 24)..<(trailer + 32)].reduce(0) { $0 << 8 | Int($1) }
        let offsetSize = Int(badOffset[trailer + 6])
        badOffset.replaceSubrange(
            table..<(table + offsetSize), with: [UInt8](repeating: 0, count: offsetSize))
        #expect(Self.parseError(badOffset) == .notAPlist)
    }

    @Test("C13.17 the fixture archive lists byte-identically as JSON and text")
    func fixtureListing() throws {
        let rules = try Self.fixtureRules()
        #expect(rules.count == 6)
        let json = try Self.fixtureText("rules-list.json")
        let text = try Self.fixtureText("rules-list.txt")
        #expect(Self.listJSON(rules) == json)
        #expect(RulesArchive.listText(rules, timeZone: Self.utc) == text)
    }

    @Test("C13.18 empty and filtered listings")
    func emptyAndFiltered() throws {
        #expect(Self.listJSON([]) == "[]\n")
        #expect(RulesArchive.listText([], timeZone: Self.utc) == "")
        let builder = PBuilder()
        let root = builder.archivedSlot(.dict(keys: [], values: []))
        let parsed = try RulesArchive.parse(builder.finish(rootValue: builder.ref(root)))
        #expect(parsed == [])
        let rules = try Self.fixtureRules()
        #expect(RulesArchive.filtered(rules, by: "no-such-thing") == [])
        #expect(Self.listJSON(RulesArchive.filtered(rules, by: "no-such-thing")) == "[]\n")
        #expect(
            RulesArchive.listText(RulesArchive.filtered(rules, by: "no-such-thing"), timeZone: Self.utc) == ""
        )
        #expect(RulesArchive.filtered(rules, by: "api.site").map(\.uuid) == [rules[0].uuid])
        #expect(RulesArchive.filtered(rules, by: "33333333").map(\.uuid) == rules.suffix(2).map(\.uuid))
        #expect(RulesArchive.filtered(rules, by: "COM.APPLE.SAMPLED").map(\.uuid) == [rules[2].uuid])
        let tool = RulesArchive.filtered(rules, by: "OPT/UNKNOWN")
        #expect(tool.map(\.uuid) == rules.suffix(2).map(\.uuid))
        #expect(Self.listJSON(tool) == Self.toolJSON)
        #expect(RulesArchive.listText(tool, timeZone: Self.utc) == Self.toolText)
    }

    static let toolJSON = """
        [
          {
            "uuid": "33333333-0000-4000-8000-000000000001",
            "key": "/opt/unknown/tool",
            "path": "/opt/unknown/tool",
            "name": "tool",
            "signer": "unsigned",
            "host": "2001:db8::1",
            "port": "8443",
            "action": "allow",
            "kind": "user",
            "match_type": "exact",
            "enabled": true,
            "created": 1778307200,
            "scope": "endpoint",
            "expires": "2026-05-10 06:13",
            "pid": 4242,
            "endpoint_host": "files.site.example",
            "unnamed_stored_fields": false
          },
          {
            "uuid": "33333333-0000-4000-8000-000000000002",
            "key": "/opt/unknown/tool",
            "path": "/opt/unknown/tool",
            "name": "tool",
            "signer": "unsigned",
            "host": "*",
            "port": "*",
            "action": "block",
            "kind": "user",
            "match_type": "exact",
            "enabled": true,
            "created": 1778307300,
            "scope": "process",
            "expires": "never",
            "pid": null,
            "endpoint_host": null,
            "unnamed_stored_fields": true
          }
        ]
        """
        + "\n"

    static let toolText = """
        [/opt/unknown/tool]
          33333333-0000-4000-8000-000000000001 | allow | tool | host=2001:db8::1 port=8443 | match=exact | enabled | signer=unsigned
            scope=endpoint expires=2026-05-10 06:13 pid_tie=4242 endpoint_host=files.site.example
          33333333-0000-4000-8000-000000000002 | block | tool | host=* port=* | match=exact | enabled | signer=unsigned
            scope=process expires=never pid_tie=none other="has unnamed stored fields"
        """
        + "\n"

    @Test("owner choices from rules: enabled permanent user rules, every block, never a broad allow")
    func ownerChoices() throws {
        let rules = try Self.fixtureRules()
        let choices = RulesArchive.ownerChoices(rules, savedByCoral: [])
        #expect(
            choices
                == [
                    OwnerChoice(
                        key: "com.example.acme:Developer ID Application: Acme Ltd (ACME123456)",
                        path: "/Applications/Acme.app/Contents/MacOS/Acme",
                        host: "api.site.example", port: "443", action: .allow),
                    OwnerChoice(
                        key: "/opt/unknown/tool", path: "/opt/unknown/tool", host: "*", port: "*",
                        action: .block),
                ])
        #expect(
            RulesArchive.ownerChoices(
                rules, savedByCoral: ["11111111-0000-4000-8000-000000000001"]
            ).map(\.action) == [.block])
        func manual(
            uuid: String, host: String, port: String, action: RuleAction, kind: Int = 3,
            disabled: Bool = false, temporary: Bool = false
        ) -> LuLuRule {
            LuLuRule(
                uuid: uuid, key: "k", path: "/opt/tool", name: "tool", host: host, port: port,
                action: action, kind: kind, disabled: disabled, temporary: temporary)
        }
        let candidates = [
            manual(uuid: "broad-host", host: "*.site.example", port: "443", action: .allow),
            manual(uuid: "broad-range", host: "203.0.113.0/24", port: "443", action: .allow),
            manual(uuid: "broad-port", host: "api.site.example", port: "*", action: .allow),
            manual(uuid: "saved", host: "api.site.example", port: "443", action: .allow),
            manual(uuid: "exact", host: "api.site.example", port: "443", action: .allow),
            manual(uuid: "exact", host: "api.site.example", port: "443", action: .allow),
            manual(uuid: "broad-block", host: "*", port: "*", action: .block),
            manual(uuid: "apple", host: "api.site.example", port: "443", action: .block, kind: 1),
            manual(uuid: "off", host: "api.site.example", port: "443", action: .block, disabled: true),
            manual(uuid: "temp", host: "api.site.example", port: "443", action: .block, temporary: true),
        ]
        #expect(
            RulesArchive.ownerChoices(candidates, savedByCoral: ["saved"])
                == [
                    OwnerChoice(
                        key: "k", path: "/opt/tool", host: "api.site.example", port: "443", action: .allow),
                    OwnerChoice(key: "k", path: "/opt/tool", host: "*", port: "*", action: .block),
                ])
    }

    @Test("listing words for recent kind, other match, unknown scope and unknown expiry")
    func listingWords() throws {
        let rules = [
            LuLuRule(
                uuid: "w1", key: "k", path: "/opt/tool", name: "tool", host: "api.site.example",
                port: "443", action: .allow, kind: 5, matchType: .other(9), created: 7, scope: -1,
                expiration: 0, temporary: true)
        ]
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(Self.listJSON(rules).utf8)) as? [[String: Any]])
        let row = try #require(json.first)
        #expect(row["kind"] as? String == "recent")
        #expect(row["match_type"] as? String == "other")
        #expect(row["scope"] as? String == "unknown(-1)")
        #expect(row["expires"] as? String == "unknown")
        #expect(
            RulesArchive.listText(rules, timeZone: Self.utc).contains("scope=unknown(-1) expires=unknown"))
    }
}
