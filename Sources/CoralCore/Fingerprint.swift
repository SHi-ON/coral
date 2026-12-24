/// FNV-1a 64 as 16 lowercase hex digits. Stored on disk, so it never changes.
public enum Fingerprint {
    public static func of(bytes: some Sequence<UInt8>) -> String {
        hex(bytes.reduce(offset, step))
    }

    /// Each field is followed by the byte `0xff`, which UTF-8 never contains.
    public static func of(fields: some Sequence<String>) -> String {
        hex(fields.reduce(offset) { step($1.utf8.reduce($0, step), 0xff) })
    }

    private static let offset: UInt64 = 0xcbf2_9ce4_8422_2325

    private static func step(_ hash: UInt64, _ byte: UInt8) -> UInt64 {
        (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
    }

    private static func hex(_ value: UInt64) -> String {
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }
}
