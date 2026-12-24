/// How LuLu compares a rule's host.
public enum MatchType: Hashable, Sendable {
    case exact, regex, cidr, glob
    case other(Int)
}

/// One rule of LuLu's archive, with the fields of `rules list --json`.
public struct LuLuRule: Hashable, Sendable {
    public var uuid, key, path, name: String
    public var signer: Signer
    public var host, port: String
    public var action: RuleAction
    /// 0 default, 1 Apple, 2 baseline, 3 user, 4 passive.
    public var kind: Int
    public var matchType: MatchType
    public var disabled: Bool
    /// Unix seconds.
    public var created: Int
    /// 0 process, 1 endpoint, 2 also child processes; nil is process, -1 unreadable.
    public var scope: Int?
    /// Unix seconds; nil when absent or unreadable. `temporary` says whether one is stored.
    public var expiration: Int?
    public var pid: Int?
    /// A pid or an expiration is stored.
    public var temporary: Bool
    public var endpointHost: String?
    public var unnamedStoredFields: Bool

    public init(
        uuid: String, key: String, path: String, name: String, signer: Signer = .unsigned, host: String,
        port: String, action: RuleAction, kind: Int = 3, matchType: MatchType = .exact,
        disabled: Bool = false, created: Int = 0, scope: Int? = 1, expiration: Int? = nil, pid: Int? = nil,
        temporary: Bool = false, endpointHost: String? = nil, unnamedStoredFields: Bool = false
    ) {
        self.uuid = uuid
        self.key = key
        self.path = path
        self.name = name
        self.signer = signer
        self.host = host
        self.port = port
        self.action = action
        self.kind = kind
        self.matchType = matchType
        self.disabled = disabled
        self.created = created
        self.scope = scope
        self.expiration = expiration
        self.pid = pid
        self.temporary = temporary
        self.endpointHost = endpointHost
        self.unnamedStoredFields = unnamedStoredFields
    }
}

/// What the owner decided himself, in LuLu or with `coral allow` and `block`.
public struct OwnerChoice: Hashable, Sendable {
    public var key, path, host: String
    /// A number or `*`.
    public var port: String
    public var action: RuleAction
    /// Unix seconds; nil if the decision does not expire.
    public var expiration: Int?

    public init(
        key: String, path: String, host: String, port: String, action: RuleAction, expiration: Int? = nil
    ) {
        self.key = key
        self.path = path
        self.host = host
        self.port = port
        self.action = action
        self.expiration = expiration
    }
}
