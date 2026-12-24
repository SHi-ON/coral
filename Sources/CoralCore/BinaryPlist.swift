/// Why LuLu's rules could not be read. Any of these means that there are no rules, not some of them.
public enum ArchiveError: Error, Hashable, Sendable, CustomStringConvertible {
    case notAPlist
    case tooLarge
    case wrongRoot(String)
    case invalid(String)

    public var description: String {
        switch self {
        case .notAPlist: "not a binary property list"
        case .tooLarge: "the file is too large to read"
        case .wrongRoot(let why): "wrong root: \(why)"
        case .invalid(let why): why
        }
    }
}

/// A strict reader for `bplist00`: one object at a time, containers hold references.
///
/// Foundation is not used: `PropertyListSerialization` gives no access to the references of a keyed
/// archive. The file may be hostile, so its size is limited and so is all work done on it.
final class BinaryPlist {
    enum Object {
        case null
        case bool(Bool)
        case int(Int)
        case real(Double)
        /// Seconds since 2001-01-01.
        case date(Double)
        case data
        case string(String)
        case uid(Int)
        case array([Int])
        case dictionary(keys: [Int], values: [Int])
    }

    private let bytes: [UInt8]
    private let offsets: [Int]
    private let refSize: Int
    /// Where the offset table starts, and so where the objects end.
    private let end: Int
    /// What may still be decoded or copied. A small file can name the same large object very often.
    private var budget: Int
    private var strings: [Int: String] = [:]
    let top: Int

    init(_ bytes: [UInt8]) throws(ArchiveError) {
        guard bytes.count <= RulesArchive.largestFile else { throw .tooLarge }
        guard bytes.count >= 40, bytes.starts(with: "bplist00".utf8) else { throw .notAPlist }
        let trailer = bytes.count - 32
        let offsetSize = Int(bytes[trailer + 6])
        let refSize = Int(bytes[trailer + 7])
        guard (1...8).contains(offsetSize), (1...8).contains(refSize),
            let count = Self.uint(bytes, at: trailer + 8, size: 8),
            let top = Self.uint(bytes, at: trailer + 16, size: 8),
            let table = Self.uint(bytes, at: trailer + 24, size: 8),
            count > 0, top < count, table >= 8, table <= trailer,
            count <= (trailer - table) / offsetSize, count * offsetSize == trailer - table
        else { throw .notAPlist }
        var offsets = [Int]()
        offsets.reserveCapacity(count)
        for i in 0..<count {
            guard let offset = Self.uint(bytes, at: table + i * offsetSize, size: offsetSize),
                offset >= 8, offset < table
            else { throw .notAPlist }
            offsets.append(offset)
        }
        self.bytes = bytes
        self.offsets = offsets
        self.refSize = refSize
        self.end = table
        self.top = top
        self.budget = 16 * bytes.count + 65_536
    }

    var count: Int { offsets.count }

    /// Takes `amount` from the work that is left.
    func spend(_ amount: Int) throws(ArchiveError) {
        budget -= amount
        if budget < 0 { throw .tooLarge }
    }

    func object(_ ref: Int) throws(ArchiveError) -> Object {
        guard ref >= 0, ref < offsets.count else { throw .notAPlist }
        try spend(1)
        if let text = strings[ref] { return .string(text) }
        var at = offsets[ref]
        let marker = bytes[at]
        let low = Int(marker & 0x0F)
        at += 1
        switch marker >> 4 {
        case 0x0:
            switch low {
            case 0: return .null
            case 8: return .bool(false)
            case 9: return .bool(true)
            default: throw .notAPlist
            }
        case 0x1:
            // 8-byte integers are signed, shorter ones unsigned.
            guard low <= 3 else { throw .notAPlist }
            return .int(Int(Int64(bitPattern: try bits(at: at, size: 1 << low))))
        case 0x2:
            switch low {
            case 2: return .real(Double(Float(bitPattern: UInt32(try bits(at: at, size: 4)))))
            case 3: return .real(Double(bitPattern: try bits(at: at, size: 8)))
            default: throw .notAPlist
            }
        case 0x3:
            guard low == 3 else { throw .notAPlist }
            return .date(Double(bitPattern: try bits(at: at, size: 8)))
        case 0x8:
            guard low < 8, let value = Int(exactly: try bits(at: at, size: low + 1)) else { throw .notAPlist }
            return .uid(value)
        default: break
        }

        var length = low
        if low == 0x0F {
            guard at < end, bytes[at] >> 4 == 0x1, bytes[at] & 0x0F <= 3 else { throw .notAPlist }
            let size = 1 << Int(bytes[at] & 0x0F)
            guard size <= end - at - 1, let value = Self.uint(bytes, at: at + 1, size: size) else {
                throw .notAPlist
            }
            length = value
            at += 1 + size
        }
        guard length <= end - at else { throw .notAPlist }
        switch marker >> 4 {
        case 0x4: return .data
        case 0x5:
            try spend(length)
            let text = bytes[at..<at + length]
            guard text.allSatisfy({ $0 < 0x80 }) else { throw .notAPlist }
            return remember(String(decoding: text, as: UTF8.self), ref)
        case 0x6:
            guard length <= (end - at) / 2 else { throw .notAPlist }
            try spend(2 * length)
            let units = (0..<length).map { UInt16(bytes[at + 2 * $0]) << 8 | UInt16(bytes[at + 2 * $0 + 1]) }
            guard let text = String(validating: units, as: UTF16.self) else { throw .notAPlist }
            return remember(text, ref)
        case 0xA, 0xC: return .array(try refs(at: at, count: length))
        case 0xD:
            let keys = try refs(at: at, count: length)
            return .dictionary(keys: keys, values: try refs(at: at + length * refSize, count: length))
        default: throw .notAPlist
        }
    }

    private func remember(_ text: String, _ ref: Int) -> Object {
        strings[ref] = text
        return .string(text)
    }

    private static func uint(_ bytes: [UInt8], at start: Int, size: Int) -> Int? {
        guard size >= 0, size <= 8, start >= 0, start <= bytes.count - size else { return nil }
        var value: UInt64 = 0
        for i in start..<start + size { value = value << 8 | UInt64(bytes[i]) }
        return Int(exactly: value)
    }

    /// Big-endian bytes of one object.
    private func bits(at: Int, size: Int) throws(ArchiveError) -> UInt64 {
        guard size <= end - at else { throw .notAPlist }
        // A 16-byte integer keeps its low half.
        return bytes[at..<at + size].reduce(0) { $0 << 8 | UInt64($1) }
    }

    private func refs(at: Int, count: Int) throws(ArchiveError) -> [Int] {
        guard count <= (end - at) / refSize else { throw .notAPlist }
        try spend(count)
        var refs = [Int]()
        refs.reserveCapacity(count)
        for i in 0..<count {
            guard let ref = Self.uint(bytes, at: at + i * refSize, size: refSize), ref < offsets.count
            else { throw .notAPlist }
            refs.append(ref)
        }
        return refs
    }
}
