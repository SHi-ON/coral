import Testing

@testable import CoralCore

@Suite struct BinaryPlistTests {
    static func be64(_ value: Int) -> [UInt8] {
        (0..<8).map { UInt8((value >> (8 * (7 - $0))) & 0xFF) }
    }

    /// One-object `bplist00` file holding `object` at offset 8.
    static func plist(_ object: [UInt8], header: [UInt8] = Array("bplist00".utf8)) -> [UInt8] {
        header + object + [8]
            + [0, 0, 0, 0, 0, 0, 1, 1] + be64(1) + be64(0) + be64(8 + object.count)
    }

    static func decode(_ bytes: [UInt8]) throws(ArchiveError) -> BinaryPlist.Object {
        let plist = try BinaryPlist(bytes)
        return try plist.object(0)
    }

    static func error(_ bytes: [UInt8]) -> ArchiveError? {
        do {
            _ = try decode(bytes)
            return nil
        } catch {
            return error
        }
    }

    static func intValue(_ object: BinaryPlist.Object) -> Int? {
        if case .int(let value) = object { return value }
        return nil
    }

    @Test("C13.15 simple objects decode")
    func simpleObjects() throws {
        #expect(Self.intValue(try Self.decode(Self.plist([0x10, 42]))) == 42)
        #expect(Self.intValue(try Self.decode(Self.plist([0x13] + [UInt8](repeating: 0xFF, count: 8)))) == -1)
        guard case .uid(let uid) = try Self.decode(Self.plist([0x81, 0x01, 0x00])) else {
            Issue.record("expected a UID")
            return
        }
        #expect(uid == 256)
        guard case .real(let value) = try Self.decode(Self.plist([0x23] + Self.be64Bits(1.5))) else {
            Issue.record("expected a real")
            return
        }
        #expect(value == 1.5)
        guard case .bool(true) = try Self.decode(Self.plist([0x09])) else {
            Issue.record("expected true")
            return
        }
        guard case .null = try Self.decode(Self.plist([0x00])) else {
            Issue.record("expected null")
            return
        }
        guard case .string("abc") = try Self.decode(Self.plist([0x53] + Array("abc".utf8))) else {
            Issue.record("expected an ASCII string")
            return
        }
        // UTF-16BE for "aé".
        guard case .string("aé") = try Self.decode(Self.plist([0x62, 0x00, 0x61, 0x00, 0xE9])) else {
            Issue.record("expected a UTF-16 string")
            return
        }
        guard case .data = try Self.decode(Self.plist([0x42, 0x01, 0x02])) else {
            Issue.record("expected data")
            return
        }
    }

    static func be64Bits(_ value: Double) -> [UInt8] {
        be64(Int(Int64(bitPattern: value.bitPattern)))
    }

    @Test("C13.15 extended lengths decode, and bad lengths fail")
    func extendedLengths() throws {
        // Array of 3 references, length in an following integer object.
        guard case .array(let refs) = try Self.decode(Self.plist([0xAF, 0x10, 0x03, 0, 0, 0])) else {
            Issue.record("expected an array")
            return
        }
        #expect(refs == [0, 0, 0])
        // 16 ASCII characters need the extended length form.
        let text = String(repeating: "a", count: 16)
        guard
            case .string(let decoded) = try Self.decode(
                Self.plist([0x5F, 0x10, 0x10] + Array(text.utf8)))
        else {
            Issue.record("expected a long string")
            return
        }
        #expect(decoded == text)
        // A length reaching past the offset table, a reference out of range, a 16-byte length integer.
        #expect(Self.error(Self.plist([0xAF, 0x10, 0x7F, 0, 0])) == .notAPlist)
        #expect(Self.error(Self.plist([0xA1, 0x05])) == .notAPlist)
        #expect(Self.error(Self.plist([0xAF, 0x14, 0, 0])) == .notAPlist)
        // Non-ASCII bytes in an ASCII string and an unpaired UTF-16 surrogate.
        #expect(Self.error(Self.plist([0x51, 0xFF])) == .notAPlist)
        #expect(Self.error(Self.plist([0x61, 0xD8, 0x00])) == .notAPlist)
        // A truncated integer payload.
        #expect(Self.error(Self.plist([0x12, 0x01])) == .notAPlist)
    }

    @Test(
        "C13.15 wrong headers fail",
        arguments: [
            Array("bplist01".utf8), Array("Bplist00".utf8), Array("bplist0\u{0}".utf8),
            Array("plist00x".utf8),
        ])
    func wrongHeader(header: [UInt8]) {
        #expect(Self.error(Self.plist([0x00], header: header)) == .notAPlist)
    }

    @Test(
        "C13.15 invalid markers fail",
        arguments: [[0x70], [0x01], [0xB0], [0x14, 0, 0], [0x24, 0, 0, 0, 0]])
    func invalidMarkers(marker: [UInt8]) {
        #expect(Self.error(Self.plist(marker)) == .notAPlist)
    }

    @Test("C13.15 bad trailer fields and offsets fail, truncated files fail")
    func badTrailer() {
        var bytes = Self.plist([0x10, 42])
        let trailer = bytes.count - 32
        var zeroOffsetSize = bytes
        zeroOffsetSize[trailer + 6] = 0
        #expect(Self.error(zeroOffsetSize) == .notAPlist)
        var twoObjects = bytes
        twoObjects.replaceSubrange((trailer + 8)..<(trailer + 16), with: Self.be64(2))
        #expect(Self.error(twoObjects) == .notAPlist)
        var topOutOfRange = bytes
        topOutOfRange.replaceSubrange((trailer + 16)..<(trailer + 24), with: Self.be64(1))
        #expect(Self.error(topOutOfRange) == .notAPlist)
        bytes[10] = 0
        #expect(Self.error(bytes) == .notAPlist)
        var intoTrailer = Self.plist([0x10, 42])
        intoTrailer[8] = UInt8(intoTrailer.count - 32)
        #expect(Self.error(intoTrailer) == .notAPlist)
        #expect(Self.error(Array(Self.plist([0x10, 42]).dropLast(4))) == .notAPlist)
        #expect(Self.error(Array("bplist00".utf8)) == .notAPlist)
        #expect(Self.error([]) == .notAPlist)
    }
}
