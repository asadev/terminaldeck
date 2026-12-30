import Foundation
import CryptoKit
import TerminalDeckNativeCore

public struct BackendCloudAccountKeys: Codable, Sendable {
    public let deviceId: String
    public let signing: Data
    public let wrapping: Data
    public init(deviceId: String, signing: Data, wrapping: Data) {
        self.deviceId = deviceId; self.signing = signing; self.wrapping = wrapping
    }
    public static func fresh() -> Self {
        .init(deviceId: UUID().uuidString.lowercased(), signing: P256.Signing.PrivateKey().rawRepresentation,
              wrapping: P256.KeyAgreement.PrivateKey().rawRepresentation)
    }
}
private struct BackendCloudStoredIdentity: Codable, Sendable {
    let session: CloudAuthSession
    let keys: BackendCloudAccountKeys
    /// Leave notes of earlier sign-outs that could not reach Cloud yet (proof 2); kept across a new sign-in.
    var leaveNotes: [BackendCloudLeaveNote]?
    /// The Mac this was saved on (a one-way id, `BackendCloudMachineFacts.machineId`); nil in records saved before 24 Dec.
    var machine: String? = nil
    /// The person paused sync on this Mac: true until they resume it, also after a restart. nil: not paused.
    var paused: Bool? = nil
}
/// What a signed-out Mac keeps: the tombstone, and leave notes still to send.
private struct BackendCloudSignedOutRecord: Codable, Sendable {
    let signedOut: Bool
    var leaveNotes: [BackendCloudLeaveNote]?
}
/// Proof 2 (13 Nov): a Mac that signed out while Cloud could not take its removal keeps ONE signed note per old
/// device: its account, its device id and the time, signed by that device's own key. Sent later to
/// `POST /v1/devices/leave` without any sign-in session (it is gone); it can only remove the device that signed it, so
/// it holds nothing secret and sending it twice changes nothing.
public struct BackendCloudLeaveNote: Codable, Sendable, Equatable {
    public let sub: String
    public let deviceId: String
    public let signedAt: String
    public let signature: String
    public static func text(sub: String, deviceId: String, signedAt: String) -> String {
        "TD-CLOUD-LEAVE-1\n\(sub)\n\(deviceId)\n\(signedAt)"
    }
    /// Notes this old are dropped unsent: the other Macs have long marked that entry stale.
    public static let keepForMilliseconds: Int64 = 30 * 86_400_000
}

public actor BackendCloudAccountIdentity: CloudAuthenticationPort, CloudDeviceKeyPort {
    public nonisolated let configuration: CloudAccountConfiguration
    private let store: BackendCloudAccountProtectedStore
    private let http: any BackendCloudAccountHTTP
    private let clock: @Sendable () -> Int64
    private let makeKeys: @Sendable () -> BackendCloudAccountKeys
    /// This Mac's id for an account (its subject); nil when it cannot be read: nothing is then compared.
    private let machine: @Sendable (_ subject: String) -> String?
    private var saved: BackendCloudStoredIdentity?
    private var pendingLeave: [BackendCloudLeaveNote] = []
    private var generation = 0
    private var arrivalLifetime: CloudArrivalWriteLifetime?
    private var loaded = false
    private var refreshing: Task<CloudAuthSession, Error>?
    /// How far the service's clock is from this Mac's, learned when a fresh pair is saved (its `iat` is "now" there).
    /// 0 while they agree, and after a start until the next refresh: the service then answers `token_expired` if needed.
    private var serviceOffset: Int64 = 0
    public init(configuration: CloudAccountConfiguration, store: BackendCloudAccountProtectedStore,
                http: any BackendCloudAccountHTTP, clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                makeKeys: @escaping @Sendable () -> BackendCloudAccountKeys = { .fresh() },
                machine: @escaping @Sendable (_ subject: String) -> String? = { _ in nil }) {
        self.configuration = configuration; self.store = store; self.http = http; self.clock = clock; self.makeKeys = makeKeys
        self.machine = machine
    }
    private func load() throws {
        guard !loaded else { return }
        if let text = try store.read() {
            if let raw = try? CloudWire.decode(CloudValue.self, from: Data(text.utf8)), raw.raw["signedOut"].bool == true {
                pendingLeave = (try? CloudWire.decode(BackendCloudSignedOutRecord.self, from: Data(text.utf8), maximumBytes: 65_536))?.leaveNotes ?? []
                loaded = true; return
            }
            let record = try CloudWire.decode(BackendCloudStoredIdentity.self, from: Data(text.utf8), maximumBytes: 65_536)
            guard UUID(uuidString: record.keys.deviceId) != nil else { throw CloudFailure.invalidRequest }
            _ = try P256.Signing.PrivateKey(rawRepresentation: record.keys.signing)
            _ = try P256.KeyAgreement.PrivateKey(rawRepresentation: record.keys.wrapping)
            pendingLeave = record.leaveNotes ?? []
            // Migration Assistant copies this item to a new Mac: the other Mac still lives under this device id, its keys
            // and its refresh token (using that token here would end the other Mac's sign-in). So a copy counts as "not
            // signed in here": one sign-in makes this Mac a device of its own, with new keys (`install`).
            if let savedOn = record.machine, let here = machine(record.session.user.id), savedOn != here { loaded = true; return }
            saved = record
        }
        loaded = true
    }
    /// TLS handoff is followed by server-verified device registration; a decoded JWT alone never opens the UI gate.
    public func install(_ session: CloudAuthSession) throws {
        let issuedAt = try validate(session)
        try load()
        let next = BackendCloudStoredIdentity(session: session, keys: saved?.keys ?? makeKeys(), leaveNotes: pendingLeave.isEmpty ? nil : pendingLeave,
                                               machine: machine(session.user.id) ?? saved?.machine, paused: saved?.paused)
        _ = try P256.Signing.PrivateKey(rawRepresentation: next.keys.signing)
        _ = try P256.KeyAgreement.PrivateKey(rawRepresentation: next.keys.wrapping)
        if let previous = saved?.session,
           previous.user.id != session.user.id || (try? BackendArrivalComposition.sessionId(previous)) != (try? BackendArrivalComposition.sessionId(session)) {
            arrivalLifetime?.invalidate()
            arrivalLifetime = nil
        }
        try store.write(String(decoding: CloudWire.canonical(next), as: UTF8.self))
        saved = next
        let offset = issuedAt - clock()
        serviceOffset = abs(offset) > 30_000 ? offset : 0
        generation += 1
    }
    public func arrivalWriteLifetime(subject: String, sessionId: String) throws -> CloudArrivalWriteLifetime {
        try load()
        guard let session = saved?.session, session.user.id == subject,
              try BackendArrivalComposition.sessionId(session) == sessionId else { throw CloudFailure.gateClosed }
        if let arrivalLifetime, arrivalLifetime.isActive { return arrivalLifetime }
        let made = CloudArrivalWriteLifetime()
        arrivalLifetime = made
        return made
    }
    public func existing() throws -> CloudAuthSession? { try load(); return saved?.session }
    /// Whether the PERSON paused sync here. The engine's own flag cannot tell: a closed account or a sign-out sets it too.
    public func syncPaused() throws -> Bool { try load(); return saved?.paused == true }
    public func keepSyncPaused(_ paused: Bool) throws {
        try load()
        guard var record = saved, (record.paused == true) != paused else { return }
        record.paused = paused ? true : nil
        try store.write(String(decoding: CloudWire.canonical(record), as: UTF8.self))
        saved = record
    }
    /// What this Mac had saved (its sign-in and its device keys) before a fresh sign-in replaced the session (C53).
    public struct SavedSignIn: Sendable { fileprivate let record: BackendCloudStoredIdentity }
    public func savedSignIn() throws -> SavedSignIn? { try load(); return saved.map { SavedSignIn(record: $0) } }
    /// C53: a fresh sign-in over a saved one that could not finish puts the saved sign-in and its device keys back as
    /// they were, keeping the leave notes this Mac holds now. Only a sign-in that is still saved is put back: a flow
    /// that ended in a sign-out (refused session, revoked device) stays signed out.
    public func restore(_ previous: SavedSignIn) throws {
        try load()
        guard let current = saved, current.keys.deviceId == previous.record.keys.deviceId else { return }
        var record = previous.record
        record.leaveNotes = pendingLeave.isEmpty ? nil : pendingLeave
        record.paused = current.paused
        if current.session.user.id != record.session.user.id
            || (try? BackendArrivalComposition.sessionId(current.session)) != (try? BackendArrivalComposition.sessionId(record.session)) {
            arrivalLifetime?.invalidate()
            arrivalLifetime = nil
        }
        refreshing?.cancel(); refreshing = nil
        try store.write(String(decoding: CloudWire.canonical(record), as: UTF8.self))
        saved = record
        generation += 1
    }
    public func clear(leaving note: BackendCloudLeaveNote? = nil) throws {
        arrivalLifetime?.invalidate(); arrivalLifetime = nil
        refreshing?.cancel(); refreshing = nil
        try? load()
        if let note { pendingLeave = Array((pendingLeave.filter { $0.deviceId != note.deviceId } + [note]).suffix(8)) }
        // A durable non-secret tombstone also protects a later restart if Keychain deletion fails. With leave notes
        // still to send, the tombstone carries them and stays.
        try writeSignedOut()
        saved = nil; loaded = true; generation += 1
        if pendingLeave.isEmpty { try? store.remove() }
    }
    private func writeSignedOut() throws {
        try store.write(String(decoding: try CloudWire.canonical(BackendCloudSignedOutRecord(signedOut: true, leaveNotes: pendingLeave.isEmpty ? nil : pendingLeave)), as: UTF8.self))
    }
    /// The leave note for the device this Mac is signed in as, signed now by its own key (before sign-out drops it).
    public func leaveNote() throws -> BackendCloudLeaveNote? {
        try load()
        guard let saved else { return nil }
        let signedAt = String(clock())
        let text = BackendCloudLeaveNote.text(sub: saved.session.user.id, deviceId: saved.keys.deviceId, signedAt: signedAt)
        let signature = try P256.Signing.PrivateKey(rawRepresentation: saved.keys.signing).signature(for: Data(text.utf8)).rawRepresentation
        return .init(sub: saved.session.user.id, deviceId: saved.keys.deviceId, signedAt: signedAt, signature: Self.base64(signature))
    }
    /// Leave notes still to send, without those past their keep time.
    public func leaveNotes() throws -> [BackendCloudLeaveNote] {
        try load()
        let now = clock()
        return pendingLeave.filter { (Int64($0.signedAt) ?? 0) + BackendCloudLeaveNote.keepForMilliseconds > now }
    }
    /// The note was taken (or can never be): forget it, keeping whatever else this Mac holds.
    public func dropLeaveNote(deviceId: String) throws {
        try load()
        let now = clock()
        let left = pendingLeave.filter { $0.deviceId != deviceId && (Int64($0.signedAt) ?? 0) + BackendCloudLeaveNote.keepForMilliseconds > now }
        guard left != pendingLeave else { return }
        pendingLeave = left
        if var record = saved {
            record.leaveNotes = left.isEmpty ? nil : left
            try store.write(String(decoding: try CloudWire.canonical(record), as: UTF8.self))
            saved = record
        } else {
            try writeSignedOut()
            if left.isEmpty { try? store.remove() }
        }
    }
    public func credentials() async throws -> CloudAuthSession { try await credentials(force: false) }
    /// `force`: the service said the access token is not accepted (sign_in_required / token_expired), so refresh it
    /// now even though this Mac's clock thinks it is still valid.
    public func credentials(force: Bool) async throws -> CloudAuthSession {
        try load()
        guard let record = saved else { throw CloudFailure.gateClosed }
        if !force, record.session.expiresAt > clock() + serviceOffset + 60_000 { return record.session }
        if let refreshing { return try await refreshing.value }
        let version = generation
        let task = Task<CloudAuthSession, Error> { [http, configuration] in
            var parts = URLComponents(url: configuration.storeAuthURL.appendingPathComponent("token"), resolvingAgainstBaseURL: false)!
            parts.queryItems = [.init(name: "grant_type", value: "refresh_token")]
            let body = try CloudWire.canonical(CloudValue(.object([.init("refresh_token", .string(record.session.refreshToken))])))
            var headers = ["content-type": "application/json"]
            if !configuration.publishableKey.isEmpty { headers["apikey"] = configuration.publishableKey }
            let response = try await http.send(.init(url: parts.url!, method: "POST", headers: headers, body: body))
            let raw: NativeRPCValue
            do { raw = try response.decoded(CloudValue.self).raw }
            catch CloudFailure.remote(let detail) where detail.code == "refresh_token_already_used" {
                // The phones' rule: another refresh may have won, so the saved pair is looked at once more. Without a
                // newer pair the Store's answer stands and the sign-in is over (`sessionRefused`).
                guard let newer = try await self.newerPair(than: record) else { throw CloudFailure.remote(detail) }
                return newer
            }
            guard let access = raw["access_token"].string, let refresh = raw["refresh_token"].string,
                  let expiry = raw["expires_at"].number, expiry > 0, expiry < 1e12,
                  raw["user"]["id"].string == record.session.user.id else { throw CloudFailure.invalidRequest }
            let session = CloudAuthSession(accessToken: access, refreshToken: refresh, expiresAt: Int64(expiry * 1000), user: record.session.user, capabilities: .closed)
            return try await self.finishRefresh(session, generation: version, previous: record.session.refreshToken)
        }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }
    /// The pair saved after `old`, for the same sign-in and device: in memory, else in the protected store. nil = none.
    private func newerPair(than old: BackendCloudStoredIdentity) throws -> CloudAuthSession? {
        guard let current = saved else { throw CloudFailure.gateClosed }
        var newest = current
        if current.session.refreshToken == old.session.refreshToken {
            guard let text = try store.read(),
                  let stored = try? CloudWire.decode(BackendCloudStoredIdentity.self, from: Data(text.utf8), maximumBytes: 65_536) else { return nil }
            newest = stored
        }
        guard newest.session.refreshToken != old.session.refreshToken, newest.session.user.id == old.session.user.id,
              newest.keys.deviceId == old.keys.deviceId else { return nil }
        saved = newest
        return newest.session
    }
    private func finishRefresh(_ session: CloudAuthSession, generation expected: Int, previous: String) throws -> CloudAuthSession {
        guard generation == expected, saved?.session.refreshToken == previous else { throw CloudFailure.gateClosed }
        // Every waiter receives only the token pair already committed to the protected store.
        try install(session)
        return session
    }
    /// Checks a pair the service has just issued and returns when it was issued, by the service's clock (ms). This Mac's
    /// own clock decides nothing here: a pair thrown away for a wrong clock leaves this Mac with a spent refresh token.
    private func validate(_ session: CloudAuthSession) throws -> Int64 {
        guard UUID(uuidString: session.user.id) != nil, !session.refreshToken.isEmpty else { throw CloudFailure.invalidRequest }
        let parts = session.accessToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let bytes = Self.unbase64(String(parts[1])) else { throw CloudFailure.invalidRequest }
        let claims = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: 32_768).raw
        guard claims["iss"].string == configuration.issuer, claims["sub"].string == session.user.id,
              claims["role"].string == "authenticated", claims["aud"].string == "authenticated",
              let exp = claims["exp"].number, let iat = claims["iat"].number, iat > 0, exp < 1e12, exp > iat, exp - iat <= 3600,
              Double(session.expiresAt) > iat * 1000, Double(session.expiresAt) <= exp * 1000 + 30_000,
              UUID(uuidString: claims["session_id"].string ?? "") != nil else { throw CloudFailure.invalidRequest }
        return Int64(iat * 1000)
    }
    public func deviceRegistration() async throws -> CloudDeviceRegistration {
        try load()
        guard let record = saved else { throw CloudFailure.gateClosed }
        let sign = try P256.Signing.PrivateKey(rawRepresentation: record.keys.signing).publicKey.x963Representation
        let wrap = try P256.KeyAgreement.PrivateKey(rawRepresentation: record.keys.wrapping).publicKey.x963Representation
        return .init(deviceId: record.keys.deviceId, label: configuration.deviceLabel, platform: .macos, appVersion: configuration.appVersion,
                     signPublicJwk: Self.jwk(sign), wrapPublicJwk: Self.jwk(wrap))
    }
    public func signDevicePayload(_ bytes: Data) async throws -> Data {
        try load()
        guard let saved else { throw CloudFailure.gateClosed }
        return try P256.Signing.PrivateKey(rawRepresentation: saved.keys.signing).signature(for: bytes).rawRepresentation
    }
    /// Signs only for the registration named by `deviceId`; a request for any other (older or foreign) registration throws.
    public func signDevicePayload(_ bytes: Data, deviceId: String) async throws -> Data {
        try load()
        guard let saved else { throw CloudFailure.gateClosed }
        guard saved.keys.deviceId == deviceId else { throw CloudFailure.unsafeConfiguration }
        return try P256.Signing.PrivateKey(rawRepresentation: saved.keys.signing).signature(for: bytes).rawRepresentation
    }
    public func deviceSharedSecret(peer: CloudPublicJWK) async throws -> Data {
        try load()
        guard let saved, peer.kty == "EC", peer.crv == "P-256", let y = peer.y,
              let xData = Self.unbase64(peer.x), let yData = Self.unbase64(y), xData.count == 32, yData.count == 32 else { throw CloudFailure.invalidRequest }
        let point = Data([4]) + xData + yData
        let key = try P256.KeyAgreement.PublicKey(x963Representation: point)
        let shared = try P256.KeyAgreement.PrivateKey(rawRepresentation: saved.keys.wrapping).sharedSecretFromKeyAgreement(with: key)
        return shared.withUnsafeBytes { Data($0) }
    }
    public func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
        // A file upload is a PUT to /v1/transfers/… (13 Dec 2026: refusing it held every record of this Mac); no other PUT.
        guard ["GET", "POST"].contains(method) || (method == "PUT" && pathAndQuery.hasPrefix("/v1/transfers/")), pathAndQuery.hasPrefix("/v1/"),
              !pathAndQuery.contains("\n"), !pathAndQuery.contains("\r"), UUID(uuidString: requestId) != nil,
              abs(timestamp - clock()) <= 7 * 86_400_000 else { throw CloudFailure.invalidRequest }
        // The sync transport may sign with a service-corrected time after a 400 clock_skew answer (round 5), so this Mac's
        // own clock only bounds the time loosely here; the service enforces its 60-second window.
        let registration = try await deviceRegistration()
        let hash = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let bytes = Data("TD-CLOUD-1\n\(method)\n\(pathAndQuery)\n\(timestamp)\n\(requestId)\n\(hash)".utf8)
        return .init(deviceId: registration.deviceId, time: timestamp, requestId: requestId, signature: Self.base64(try await signDevicePayload(bytes)))
    }
    public static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    public static func unbase64(_ text: String) -> Data? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        let t = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: t + String(repeating: "=", count: (4 - t.count % 4) % 4))
    }
    private static func jwk(_ point: Data) -> CloudPublicJWK {
        .init(kty: "EC", crv: "P-256", x: base64(Data(point[1..<33])), y: base64(Data(point[33..<65])))
    }
}
