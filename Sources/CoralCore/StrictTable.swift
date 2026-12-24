import TOMLDecoder

/// One table of an already validated document. Every key has to be taken with its exact type;
/// whatever is left when `finish` runs is an unknown key, named with its table and entry number.
struct StrictTable {
    let path: String
    private var rest: [String: Any]

    /// Parses the whole document, unpacking every value: the parser alone leaves values unchecked
    /// until they are read, so `mode = garbage` would pass for a key nobody reads.
    static func document(_ text: String) throws(PolicyError) -> StrictTable {
        do {
            return StrictTable(path: "", rest: try [String: Any](TOMLTable(source: text)))
        } catch {
            throw PolicyError("\(error)")
        }
    }

    private func name(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

    private mutating func take<T>(_ key: String, _ expected: String) throws -> T? {
        guard let value = rest.removeValue(forKey: key) else { return nil }
        guard let typed = value as? T else { throw PolicyError("\(name(key)): expected \(expected)") }
        return typed
    }

    mutating func string(_ key: String) throws -> String? { try take(key, "a string") }
    mutating func bool(_ key: String) throws -> Bool? { try take(key, "true or false") }
    mutating func integer(_ key: String) throws -> Int64? { try take(key, "a whole number") }

    /// An integer counts as a number.
    mutating func number(_ key: String) throws -> Double? {
        if let value = rest[key] as? Int64 {
            rest[key] = nil
            return Double(value)
        }
        return try take(key, "a number")
    }

    mutating func strings(_ key: String) throws -> [String] {
        guard let items: [Any] = try take(key, "a list of strings") else { return [] }
        return try items.map {
            guard let text = $0 as? String else {
                throw PolicyError("\(name(key)): expected a list of strings")
            }
            return text
        }
    }

    mutating func table(_ key: String) throws -> StrictTable? {
        guard let rest: [String: Any] = try take(key, "a table") else { return nil }
        return StrictTable(path: name(key), rest: rest)
    }

    mutating func tables(_ key: String) throws -> [StrictTable] {
        guard let items: [Any] = try take(key, "a list of tables") else { return [] }
        return try items.enumerated().map { index, item in
            guard let rest = item as? [String: Any] else {
                throw PolicyError("\(name(key)): expected tables")
            }
            return StrictTable(path: "\(name(key))[\(index)]", rest: rest)
        }
    }

    func finish() throws {
        guard rest.isEmpty else {
            let keys = rest.keys.sorted().map { "\"\($0)\"" }.joined(separator: ", ")
            throw PolicyError("unknown key \(keys) in \(path.isEmpty ? "the top table" : path)")
        }
    }
}
