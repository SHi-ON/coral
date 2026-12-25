import Darwin

/// An IPv4 or IPv6 address. IPv4-mapped IPv6 is held as IPv4, so both spellings compare equal.
public struct IPAddress: Hashable, Sendable, CustomStringConvertible {
    /// 4 bytes for IPv4, 16 for IPv6, network order.
    public let bytes: [UInt8]

    /// nil unless the whole text is one address. IPv4 is four decimal parts without leading zeros, also
    /// inside IPv6. Zone ids are refused. LuLu's IPv6 text may carry one stray trailing colon, but an
    /// all-colons text longer than `::` is not an address.
    public init?(_ text: some StringProtocol) {
        let text = String(text)
        if let bytes = Self.parse(text) {
            self.bytes = bytes
        } else if text.hasSuffix(":"), !text.allSatisfy({ $0 == ":" }), text.dropLast().contains(":"),
            let bytes = Self.parse(String(text.dropLast()))
        {
            self.bytes = bytes
        } else {
            return nil
        }
    }

    /// 4 or 16 bytes, as in a range of the policy.
    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var isIPv4: Bool { bytes.count == 4 }

    public var description: String {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = isIPv4 ? AF_INET : AF_INET6
        _ = bytes.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func parse(_ text: String) -> [UInt8]? {
        guard text.utf8.contains(UInt8(ascii: ":")) else { return parseIPv4(text[...]) }
        // `inet_pton` accepts zone ids, stops at NUL and takes zero-padded embedded IPv4.
        guard text.utf8.allSatisfy({ isHexDigit($0) || $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: ".") })
        else { return nil }
        if text.utf8.contains(UInt8(ascii: ".")) {
            guard let colon = text.lastIndex(of: ":"), parseIPv4(text[text.index(after: colon)...]) != nil
            else { return nil }
        }
        var address = in6_addr()
        guard text.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &address) { [UInt8]($0) }
        let mapped = bytes[..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
        return mapped ? Array(bytes[12...]) : bytes
    }

    private static func parseIPv4(_ text: Substring) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(4)
        for part in parts {
            // `UInt8` alone would take "+1" and "010".
            guard let first = part.utf8.first, part.utf8.allSatisfy({ (48...57).contains($0) }),
                first != UInt8(ascii: "0") || part.utf8.count == 1, let byte = UInt8(part)
            else { return nil }
            bytes.append(byte)
        }
        return bytes
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }
}

/// The form in which two host texts are compared: ASCII lowercase without one trailing dot, or the
/// canonical address text. The caller trims surrounding space. Text with a non-ASCII byte is left
/// as it is: Unicode lowercasing folds some other letters onto ASCII ones (the Kelvin sign onto
/// `k`), which must never widen a host into an ASCII one.
public func normalizedHost(_ text: String) -> String {
    if let address = IPAddress(text) { return address.description }
    guard text.utf8.allSatisfy({ $0 < 128 }) else { return text }
    var host = text.lowercased()
    if host.hasSuffix(".") { host.removeLast() }
    return host
}
