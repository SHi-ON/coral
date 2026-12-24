/// Who signed a program.
public enum Signer: Hashable, Sendable {
    case apple
    /// The name of the leaf certificate.
    case developer(String)
    case adHoc
    case unsigned
}

/// The wire form of the ledger and the judge: `"apple"`, `"ad_hoc"`, `"unsigned"` or `{"developer":"…"}`.
extension Signer: Codable {
    private enum Key: String, CodingKey { case developer }

    public init(from decoder: any Decoder) throws {
        if let word = try? decoder.singleValueContainer().decode(String.self) {
            switch word {
            case "apple": self = .apple
            case "ad_hoc": self = .adHoc
            case "unsigned": self = .unsigned
            default:
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "unknown signer"))
            }
        } else {
            let container = try decoder.container(keyedBy: Key.self)
            self = .developer(try container.decode(String.self, forKey: .developer))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        let word: String
        switch self {
        case .apple: word = "apple"
        case .adHoc: word = "ad_hoc"
        case .unsigned: word = "unsigned"
        case .developer(let authority):
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(authority, forKey: .developer)
            return
        }
        var container = encoder.singleValueContainer()
        try container.encode(word)
    }
}

/// A verified program in LuLu's terms.
public struct Program: Hashable, Sendable, Codable {
    /// LuLu's key: `ID:LEAF` for Developer ID, the identifier for Apple and App Store, else the path.
    public var key: String
    /// LuLu's path form.
    public var path: String
    public var name: String
    public var signer: Signer
    public var bundleID: String?

    public init(key: String, path: String, name: String, signer: Signer, bundleID: String? = nil) {
        self.key = key
        self.path = path
        self.name = name
        self.signer = signer
        self.bundleID = bundleID
    }
}

/// One process: a pid alone is reused, a pid with its start time is not.
public struct ProcessIdentity: Hashable, Sendable, Codable {
    public var pid: Int32
    public var startSeconds: UInt64
    public var startMicroseconds: UInt64

    public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }
}

/// Where the program wants to connect, as the alert shows it.
public struct Endpoint: Hashable, Sendable, Codable {
    /// The text after "is connecting to": a name, an address or `unknown`.
    public var shown: String
    /// The "ip address" field in `IPAddress` form; nil if the alert gives none.
    public var address: String?
    public var port: UInt16
    /// `TCP`, `UDP` or what else LuLu shows.
    public var transport: String

    public init(shown: String, address: String?, port: UInt16, transport: String) {
        self.shown = shown
        self.address = address
        self.port = port
        self.transport = transport
    }
}

public enum Verdict: String, Hashable, Sendable, Codable {
    case allow, block, leave
}

/// What a pressed button or a saved rule does.
public enum RuleAction: String, Hashable, Sendable, Codable {
    case allow, block
}

/// Who decided. `fallback` is a press the judge never saw or could not answer.
public enum Source: String, Hashable, Sendable, Codable {
    case policy, owner, judge, fallback
    case programEnded = "program_ended"
}

public enum RuleDuration: Hashable, Sendable, Codable {
    case always
    /// 1 to 23.
    case hours(Int)
    case once
}

/// The judge's answers, each from 0 to 1.
public struct Scores: Hashable, Sendable, Codable {
    public var telemetry, forbidden, expected, known: Double

    public init(telemetry: Double, forbidden: Double, expected: Double, known: Double) {
        self.telemetry = telemetry
        self.forbidden = forbidden
        self.expected = expected
        self.known = known
    }
}

public struct Decision: Hashable, Sendable, Codable {
    public var verdict: Verdict
    public var source: Source
    public var reason: String
    public var duration: RuleDuration
    public var scores: Scores?
    /// Fingerprint of everything a judged answer depended on; saved scores count only with the same one.
    public var basis: String?

    public init(
        verdict: Verdict, source: Source, reason: String, duration: RuleDuration = .always,
        scores: Scores? = nil, basis: String? = nil
    ) {
        self.verdict = verdict
        self.source = source
        self.reason = reason
        self.duration = duration
        self.scores = scores
        self.basis = basis
    }
}
