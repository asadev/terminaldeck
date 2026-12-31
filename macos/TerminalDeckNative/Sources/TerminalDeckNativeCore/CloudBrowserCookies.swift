import Foundation

public struct CloudBrowserCookie: Codable, Equatable, Sendable {
    public enum SameSite: String, Codable, Sendable { case unspecified, lax, strict, none }
    public let profileId: String
    public let domain: String
    public let path: String
    public let name: String
    public let value: String
    public let partitionKey: String?
    public let hostOnly: Bool
    public let httpOnly: Bool
    public let secure: Bool
    public let sameSite: SameSite
    public let expires: Double?
    public let session: Bool
    public init(profileId: String, domain: String, path: String, name: String, value: String, partitionKey: String? = nil,
                hostOnly: Bool, httpOnly: Bool, secure: Bool, sameSite: SameSite, expires: Double?, session: Bool) {
        self.profileId = profileId; self.domain = domain; self.path = path; self.name = name; self.value = value
        self.partitionKey = partitionKey; self.hostOnly = hostOnly; self.httpOnly = httpOnly; self.secure = secure
        self.sameSite = sameSite; self.expires = expires; self.session = session
    }
    public var host: String { String(domain.lowercased().drop(while: { $0 == "." })) }
    /// Match existing migration: a host-only/domain-only difference is a conflict,
    /// never permission to replace the destination's signed-in cookie.
    public var identity: String {
        let fields = [profileId, host, path, name, partitionKey ?? ""]
        return CloudSecretsCrypto.hash(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }
    /// One cookie per identity. A site may hold the same name twice, once for its exact host and once for all its
    /// subdomains; both have one identity, and two records under one id stopped ALL browser data (24 Dec). A cookie that
    /// can travel comes first, then the exact host's, then the one that lasts longest. The website store is not touched.
    /// `beside` holds the subdomains' cookie of a kept exact one (31 Dec: both are saved, see `besideIdentity`).
    /// `differing` counts the cookies left out of both whose value is not a saved one's.
    public static func onePerIdentity(_ cookies: [Self], now: Double) -> (kept: [Self], beside: [String: Self], differing: Int) {
        func travels(_ cookie: Self) -> Bool { (cookie.expires.map { $0 > now } ?? true) && (try? cookie.validate()) != nil }
        func rank(_ cookie: Self) -> (Int, Int, Double, String) {
            (travels(cookie) ? 1 : 0, cookie.hostOnly ? 1 : 0, cookie.expires ?? 0, cookie.value)
        }
        var kept: [Self] = [], places: [String: Int] = [:], groups: [String: [Self]] = [:]
        for cookie in cookies {
            let id = cookie.identity
            groups[id, default: []].append(cookie)
            guard let place = places[id] else { places[id] = kept.count; kept.append(cookie); continue }
            if rank(cookie) > rank(kept[place]) { kept[place] = cookie }
        }
        var beside: [String: Self] = [:]
        for cookie in kept where cookie.hostOnly && travels(cookie) {
            let id = cookie.identity
            beside[id] = groups[id]?.filter { !$0.hostOnly && travels($0) }.max { rank($0) < rank($1) }
        }
        let differing = kept.reduce(0) { total, cookie in
            let id = cookie.identity
            return total + (groups[id] ?? []).filter { $0.value != cookie.value && $0.value != beside[id]?.value }.count
        }
        return (kept, beside, differing)
    }
    /// 31 Dec: the same name for the exact host AND for all subdomains are two cookies, and both are saved. The exact one
    /// keeps `identity`; the subdomains' one travels beside it under this second id. `identity` itself must not change:
    /// every Mac refuses a cookie whose id is not its `identity`, and one refused item stops that Mac's whole feed. So the
    /// second item is a cookie of its own name that ended long ago, which older versions read and leave alone, and the
    /// real cookie lies in its field `beside`.
    public var besideIdentity: String { carrier.identity }
    private var carrier: Self {
        // A control character is in no real cookie's name.
        .init(profileId: profileId, domain: domain, path: path, name: name + "\u{1}subdomains", value: "", partitionKey: partitionKey,
              hostOnly: hostOnly, httpOnly: httpOnly, secure: secure, sameSite: sameSite, expires: 1, session: false)
    }
    private enum BesideKey: String, CodingKey { case beside }
    private struct Carried: Encodable {
        let cookie: CloudBrowserCookie
        func encode(to encoder: Encoder) throws {
            try cookie.carrier.encode(to: encoder)
            var fields = encoder.container(keyedBy: BesideKey.self)
            try fields.encode(cookie, forKey: .beside)
        }
    }
    private struct Carrying: Decodable { let beside: CloudBrowserCookie? }
    /// The bytes a cookie travels as.
    public func material(beside: Bool) throws -> Data {
        try beside ? CloudSyncCanonical.encode(Carried(cookie: self)) : CloudSyncCanonical.encode(self)
    }
    /// The real cookie of a received item, its id proved.
    public static func received(_ bytes: Data, id: String) throws -> (cookie: Self, beside: Bool) {
        let item = try JSONDecoder().decode(Self.self, from: bytes)
        try item.validate()
        guard item.identity == id, item.partitionKey == nil else { throw CloudFailure.invalidRequest }
        guard let cookie = try JSONDecoder().decode(Carrying.self, from: bytes).beside else { return (item, false) }
        try cookie.validate()
        guard !cookie.hostOnly, cookie.partitionKey == nil, cookie.profileId == item.profileId,
              cookie.besideIdentity == id else { throw CloudFailure.invalidRequest }
        return (cookie, true)
    }
    public func validate() throws {
        // Discard-at-session-end and an expiry date are independent Foundation attributes.
        guard !profileId.isEmpty, !host.isEmpty, path.hasPrefix("/"), hostOnly == !domain.hasPrefix("."),
              !name.contains(where: { $0.isNewline || $0 == ";" || $0 == "=" }), !value.contains(where: { $0.isNewline || $0 == ";" }),
              !host.contains(where: { $0.isWhitespace || "/:@?#\\".contains($0) }),
              expires?.isFinite != false, session || expires != nil, sameSite != .none || secure,
              !name.hasPrefix("__Secure-") || secure,
              !name.hasPrefix("__Host-") || secure && hostOnly && path == "/" else { throw CloudFailure.invalidRequest }
    }
    public func sameAttributes(as other: Self) -> Bool {
        // Decision: dated cookies are persistent even when an older record has a session flag.
        profileId == other.profileId && domain.lowercased() == other.domain.lowercased() && path == other.path && name == other.name
            && value == other.value && partitionKey == other.partitionKey && hostOnly == other.hostOnly && httpOnly == other.httpOnly
            && secure == other.secure && sameSite == other.sameSite
            && (session == other.session || (expires != nil && other.expires != nil))
            && ((expires == nil && other.expires == nil) || (expires != nil && other.expires != nil && abs(expires! - other.expires!) < 1))
    }
}
public extension TerminalDeckCookieMigration.Cookie {
    init(cloud: CloudBrowserCookie) throws {
        try cloud.validate()
        guard cloud.partitionKey == nil, let site = TerminalDeckCookieMigration.SameSite(rawValue: cloud.sameSite.rawValue) else { throw CloudFailure.unsupportedFormat }
        self.init(host: cloud.host, domainCookie: !cloud.hostOnly, name: cloud.name, value: cloud.value, path: cloud.path,
                  expires: cloud.expires.map(Date.init(timeIntervalSince1970:)), secure: cloud.secure, httpOnly: cloud.httpOnly, sameSite: site)
    }
}
public struct CloudBrowserCoverage: Codable, Equatable, Sendable {
    /// Shown wherever browser sign-ins are switched on or listed: sharing a
    /// site's cookies means two Macs hold the same sign-in.
    public static let renewalNotice = "A site that renews its sign-in can sign one of your devices out."
    public let cookies: Int
    public let passwords: Int
    public let needsSignIn: Int
    public let expired: Int
    public let conflicts: Int
    public init(cookies: Int, passwords: Int, needsSignIn: Int, expired: Int, conflicts: Int) {
        self.cookies = cookies; self.passwords = passwords; self.needsSignIn = needsSignIn; self.expired = expired; self.conflicts = conflicts
    }
}
public protocol CloudBrowserCookiePort: Sendable {
    func cookies(profileId: String) async throws -> [CloudBrowserCookie]
    /// Existing owner serializes with navigation and rejects writes to active profiles.
    func insertKeepingLocal(_ cookie: CloudBrowserCookie) async throws -> CloudApplyStatus
    func needsSignInSites(profileId: String) async throws -> Set<String>
}
public actor CloudBrowserCookieStore: CloudSecretsLogicalStore {
    public nonisolated let sourceId: String
    public nonisolated let inventoryRow = "I22"
    public nonisolated let domain = CloudSecretsDomain.browserCookies
    private let profileId: String
    private let store: any CloudBrowserCookiePort
    private let now: @Sendable () -> Double
    private var expired = 0, conflicts = 0
    public init(sourceId: String, profileId: String, store: any CloudBrowserCookiePort,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) {
        self.sourceId = sourceId; self.profileId = profileId; self.store = store; self.now = now
    }
    public func capture() async throws -> [CloudSecretRecord] {
        let live = try await store.cookies(profileId: profileId).filter { $0.expires.map { $0 > now() } ?? true }
        return try CloudBrowserCookie.onePerIdentity(live, now: now()).kept.map { cookie in
            try cookie.validate()
            guard cookie.profileId == profileId else { throw CloudFailure.invalidRequest }
            return .init(sourceId: sourceId, recordId: cookie.identity, domain: domain.rawValue,
                         payload: .init(try NativeRPCValue.parseJSON(JSONEncoder().encode(cookie))))
        }
    }
    private func cookie(_ record: CloudSecretRecord) throws -> CloudBrowserCookie {
        guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
        let cookie = try CloudWire.decode(CloudBrowserCookie.self, from: CloudSecretsCanonical.encode(record.payload))
        guard cookie.profileId == profileId, cookie.identity == record.recordId,
              try CloudSecretsCanonical.encode(cookie) == CloudSecretsCanonical.encode(record.payload) else { throw CloudFailure.invalidRequest }
        try cookie.validate()
        return cookie
    }
    public func validate(_ record: CloudSecretRecord) async throws {
        guard try cookie(record).partitionKey == nil else { throw CloudFailure.unsupportedFormat }
    }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        let cookie = try cookie(record)
        if cookie.expires.map({ $0 <= now() }) == true { expired += 1; return .alreadyPresent }
        let outcome = try await store.insertKeepingLocal(cookie)
        if outcome == .keptBoth { conflicts += 1 }
        return outcome
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let cookie = try cookie(record)
        if cookie.expires.map({ $0 <= now() }) == true { return true }
        if outcome == .keptBoth { return true } // incoming ciphertext is kept by SYNC's durable prepare journal
        return try await store.cookies(profileId: profileId).contains { $0.sameAttributes(as: cookie) }
    }
    public func coverage() async throws -> CloudBrowserCoverage {
        .init(cookies: try await store.cookies(profileId: profileId).count, passwords: 0,
              needsSignIn: try await store.needsSignInSites(profileId: profileId).count, expired: expired, conflicts: conflicts)
    }
}
