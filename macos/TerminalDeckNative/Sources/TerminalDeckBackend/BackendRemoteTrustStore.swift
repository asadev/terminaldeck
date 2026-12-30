import Foundation
import CryptoKit
import TerminalDeckNativeCore

public enum BackendRemoteDeviceKind: String, Sendable { case mine, guest }
public struct BackendRemoteDevice: Equatable, Sendable {
    public let id: String
    public let name: String
    public let addedAt: Double
    public let lastSeenAt: Double?
    public let approved: Bool
    public let revoked: Bool
    public let fingerprint: String?
    /// What the device named itself at pairing ("iOS 18.1", "android"); chooses its icon (#405).
    public var platform: String? = nil
    public var status: String { revoked ? "revoked" : approved ? "approved" : "pending" }
    public var value: NativeRPCValue { .object([.init("id", .string(id)), .init("name", .string(name)), .init("addedAt", .number(addedAt)),
        .init("lastSeenAt", lastSeenAt.map(NativeRPCValue.number) ?? .null), .init("approved", .bool(approved)), .init("revoked", .bool(revoked)),
        .init("status", .string(status)), .init("fingerprint", fingerprint.map(NativeRPCValue.string) ?? .null),
        .init("platform", platform.map(NativeRPCValue.string) ?? .null)]) }
}
public struct BackendRemotePairingOffer: Sendable { public let token: String; public let expiresAt: Double }
public struct BackendRemoteCredential: Sendable { public let credential: String; public let device: BackendRemoteDevice }
public enum BackendRemoteTrustFailure: Error, Sendable { case denied(String), storage(String), closed }

/// Same files/credential hashing as RemoteAuth, not a parallel trust database.
/// open() is explicit; construction never reads credentials or creates files.
public actor BackendRemoteTrustStore {
    struct Credential: Sendable {
        let n: Int, r: Int, p: Int, keylen: Int
        let salt: String, hash: String
        var value: NativeRPCValue { .object([.init("n", .number(Double(n))), .init("r", .number(Double(r))), .init("p", .number(Double(p))),
            .init("keylen", .number(Double(keylen))), .init("salt", .string(salt)), .init("hash", .string(hash))]) }
    }
    struct StoredDevice: Sendable {
        let id: String
        var name: String
        let addedAt: Double
        var lastSeenAt: Double?
        var approved: Bool
        var revoked: Bool
        var credential: Credential
        var publicKey: String?
        var platform: String? = nil
        var key: Data? { publicKey.flatMap(BackendRemoteTrustStorage.base64).flatMap { $0.count == 32 ? $0 : nil } }
        var publicDevice: BackendRemoteDevice { .init(id: id, name: name, addedAt: addedAt, lastSeenAt: lastSeenAt, approved: approved, revoked: revoked,
            fingerprint: key.map(sealedFingerprint), platform: platform) }
        var value: NativeRPCValue { .object([.init("id", .string(id)), .init("name", .string(name)), .init("addedAt", .number(addedAt)),
            .init("lastSeenAt", lastSeenAt.map(NativeRPCValue.number) ?? .null), .init("approved", .bool(approved)), .init("revoked", .bool(revoked)),
            .init("credential", credential.value), .init("publicKey", publicKey.map(NativeRPCValue.string) ?? .missing),
            .init("platform", platform.map(NativeRPCValue.string) ?? .missing)]) }
    }
    struct Token: Sendable { let hash: Data; let expiresAt: Double; var used: Bool }
    struct Attempt: Sendable { var failures = 0; var blockedUntil = 0.0; var updatedAt = 0.0 }
    struct KindRecord: Sendable { let kind: BackendRemoteDeviceKind; let decidedAt: Double }
    struct Share: Sendable { var all: Bool; var ids: [String] }

    public nonisolated let directory: URL
    let clock: @Sendable () -> Double
    var lease: BackendRemoteTrustLease?
    var identity: BackendRemoteHostIdentity?
    var devices: [StoredDevice] = []
    var tokens: [Token] = []
    var liveOffer: (hash: Data, expiresAt: Double, misses: Int)?
    var localWebPairing = BackendRemoteLocalWebPairing()
    var attempts: [String: Attempt] = [:]
    var decoySalt = Data()
    var folderGrants: [String: [String]] = [:]
    var sessionGrants: [String: Share] = [:]
    var accountGrants: [String: Share] = [:]
    var kinds: [String: KindRecord] = [:]
    var windowAllowed: Set<String> = [], windowDenied: Set<String> = []
    var phoneAccessLevels: [String: BackendINT2PhoneAccessLevel] = [:]
    private var phoneListGrants: [String: (BackendRemoteDeviceKind, BackendINT2PhoneAccessLevel, BackendMCPCancellation)] = [:]
    private var phoneContinuationGrants: [String: BackendMCPCancellation] = [:]
    /// Reach by account (R2): devices of this Mac's account admitted by the sealed handshake and the reach gate, by
    /// their host id (`reach-<deviceId>`, never a minted pairing id). In memory only, never in remote-auth.json; the
    /// pairing roster, its credentials and its approvals are not touched. Full access, as the person's own device.
    var reachAdmitted: [String: BackendRemoteDevice] = [:]
    /// Reach by account ON for this Mac (switch on, signed in, entitled): no pairing code can be made.
    var pairingLockedByReach = false
    public func setPairingLockedByReach(_ on: Bool) { pairingLockedByReach = on; if on { cancelPairing() } }
    public func pairingLocked() -> Bool { pairingLockedByReach }
    /// 13 Nov (phone speed): resume tickets by id, memory only (BackendRemoteResume.swift).
    var resumeTickets: [String: BackendRemoteResumeTicket] = [:]
    private var changeObservers: [UUID: @Sendable () -> Void] = [:]
    public var onChanged: (@Sendable () -> Void)?

    public init(directory: URL, clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }) { self.directory = directory; self.clock = clock }
    public func observeChanges(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID(); changeObservers[id] = handler; return id
    }
    public func removeChangeObserver(_ id: UUID) { changeObservers[id] = nil }
    func changed() {
        invalidatePhoneGrants()
        onChanged?(); for handler in changeObservers.values { handler() }
    }
    func phoneContinuationGrant(_ id: String) -> BackendMCPCancellation? {
        guard kindOf(id) == .mine, phoneAccess(id) == .full else { return nil }
        if let grant = phoneContinuationGrants[id] { return grant }
        let grant = BackendMCPCancellation()
        phoneContinuationGrants[id] = grant
        return grant
    }
    func phoneListAccess(_ id: String) -> (BackendINT2PhoneAccessLevel?, BackendMCPCancellation?) {
        let level = phoneAccess(id)
        guard let level, level.permits("list") else { return (level, nil) }
        if let saved = phoneListGrants[id] { return (level, saved.2) }
        let grant = BackendMCPCancellation()
        phoneListGrants[id] = (kindOf(id), level, grant)
        return (level, grant)
    }
    private func invalidatePhoneGrants() {
        for (id, saved) in phoneListGrants where kindOf(id) != saved.0 || phoneAccess(id) != saved.1 {
            phoneListGrants.removeValue(forKey: id)?.2.cancel()
        }
        for id in Array(phoneContinuationGrants.keys) where kindOf(id) != .mine || phoneAccess(id) != .full {
            phoneContinuationGrants.removeValue(forKey: id)?.cancel()
        }
    }
    public func approvedPhoneCount() -> Int {
        devices.filter { $0.approved && !$0.revoked && (phoneAccessLevels[$0.id] != nil || ["ios", "android"].contains($0.platform ?? "")) }.count
    }
    public func setChangeHandler(_ handler: (@Sendable () -> Void)?) { onChanged = handler }
    public func open() throws {
        if lease != nil { return }
        let held = try BackendRemoteTrustLease(directory: directory)
        do {
            let loaded = try BackendRemoteTrustStorage.identity(directory: directory)
            try loadDevices()
            loadGrants()
            try? forgetGoneDevices() // tried again when the list is full
            decoySalt = try BackendRemoteTrustStorage.random(16)
            identity = loaded; lease = held
        } catch { throw error }
    }
    /// Remote access was switched off: nothing handed out while it was on is good any more. The list of devices stays
    /// open, as after a start with access off: the Devices page still shows them and Remove still works.
    public func endRun() {
        localWebPairing.cancel(); cancelPairing(); attempts = [:]; reachAdmitted = [:]; resumeTickets = [:]
        for grant in phoneListGrants.values { grant.2.cancel() }
        for grant in phoneContinuationGrants.values { grant.cancel() }
        phoneListGrants = [:]; phoneContinuationGrants = [:]
    }
    public func close() { endRun(); lease = nil; identity = nil; devices = []; decoySalt = Data(); phoneAccessLevels = [:] }
    public func hostIdentity() throws -> BackendRemoteHostIdentity { try requireOpen(); guard let identity else { throw BackendRemoteTrustFailure.closed }; return identity }
    public func listDevices() -> [BackendRemoteDevice] { devices.map(\.publicDevice) }
    public func device(_ id: String) -> BackendRemoteDevice? { devices.first { $0.id == id }?.publicDevice }
    public func isApproved(_ id: String) -> Bool { devices.contains { $0.id == id && $0.approved && !$0.revoked } || reachAdmitted[id] != nil }
    /// Reach by account: the session host calls this only for a hello on a wire whose sealed handshake the reach
    /// door admitted (`BackendRemoteHostWire.reach`).
    public func admitReachDevice(_ admission: BackendReachAdmission) -> BackendRemoteDevice {
        let device = BackendRemoteDevice(id: admission.hostDeviceId, name: admission.label, addedAt: clock(), lastSeenAt: clock(),
                                         approved: true, revoked: false, fingerprint: nil, platform: admission.platform)
        reachAdmitted[device.id] = device
        return device
    }
    /// Removed, switched off or signed out: nil forgets every reach device.
    public func forgetReachDevice(_ hostDeviceId: String?) {
        if let hostDeviceId { reachAdmitted[hostDeviceId] = nil } else { reachAdmitted = [:] }
        invalidatePhoneGrants()
    }
    public func isReachDevice(_ id: String) -> Bool { reachAdmitted[id] != nil }
    public func handshakePolicy() -> (knownKeys: Set<Data>, permitUnknown: Bool) {
        (Set(devices.filter { !$0.revoked }.compactMap(\.key)), pairingOpen())
    }
    public func deviceHoldsKey(_ id: String, key: Data) -> Bool { devices.first { $0.id == id }?.key.map { BackendRemoteTrustStorage.equal($0, key) } ?? false }

    public func createLocalWebOffer() throws -> BackendRemotePairingOffer {
        try requireOpen()
        return try localWebPairing.create(now: clock())
    }
    public func cancelLocalWebOffers() { localWebPairing.cancel() }
    /// Only the listener's exact localhost-origin wire may invoke this path.
    /// Spend before hashing so two connections cannot redeem the same fragment.
    public func redeemLocalWeb(_ token: String, name: String) async throws -> BackendRemoteCredential {
        try requireOpen()
        let generation = localWebPairing.generation
        guard let name = cleanName(name), localWebPairing.consume(token, now: clock()) else {
            throw BackendRemoteTrustFailure.denied("The browser link has expired or was already used. Open the web version again from this Mac.")
        }
        guard rosterWithRoom().count < 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        let secret = try BackendRemoteTrustStorage.random(32), salt = try BackendRemoteTrustStorage.random(16)
        let credential = try await makeCredential(secret, salt: salt)
        try Task.checkCancellation()
        try requireOpen()
        guard generation == localWebPairing.generation else { throw CancellationError() }
        let id = try mintDeviceID(), now = clock()
        var roster = rosterWithRoom()
        guard roster.count < 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        let record = StoredDevice(id: id, name: name, addedAt: now, lastSeenAt: nil,
            approved: true, revoked: false, credential: credential, publicKey: nil, platform: "web")
        // The desktop Open action is the owner's approval. Persist its grants
        // before exposing the approved row or returning its ordinary credential.
        try claimKind(id, kind: .mine)
        var levels = phoneAccessLevels; levels[id] = .full
        try writePhoneAccessLevels(levels)
        roster.append(record)
        try commit(roster)
        return .init(credential: id + "." + BackendRemoteTrustStorage.base64URL(secret), device: record.publicDevice)
    }

    public func createPairingOffer() throws -> BackendRemotePairingOffer {
        try requireOpen()
        // Reach by account ON for this Mac: no pairing codes (owner, 13 Nov). Off (the default): unchanged.
        guard !pairingLockedByReach else { throw BackendRemoteTrustFailure.denied(BackendReachPairingLock.refusal) }
        let now = clock()
        tokens.removeAll { now >= $0.expiresAt }
        while tokens.count >= 16 { tokens.removeFirst() }
        let random = [UInt8](try BackendRemoteTrustStorage.random(16))
        let code: String
        do { code = try BackendShortCode.codeFromBytes(random) } catch { throw BackendRemoteTrustFailure.storage("Could not create unbiased pairing randomness") }
        let digest = Data(SHA256.hash(data: Data(code.utf8))), expiry = now + 60000
        tokens.append(Token(hash: digest, expiresAt: expiry, used: false))
        liveOffer = (digest, expiry, 0)
        return .init(token: code, expiresAt: expiry)
    }
    public func cancelPairing() { liveOffer = nil }
    public func pairingOpen() -> Bool {
        guard let live = liveOffer, clock() < live.expiresAt else { liveOffer = nil; return false }
        return true
    }
    /// Misses belong to the offer, not the peer's freely minted relay key.
    private func offers(_ text: String) -> Bool {
        guard pairingOpen(), var offer = liveOffer else { return false }
        if BackendRemoteTrustStorage.equal(Data(SHA256.hash(data: Data(text.utf8))), offer.hash) { return true }
        offer.misses += 1
        liveOffer = offer.misses >= 5 ? nil : offer
        return false
    }
    public func redeem(_ token: String, name: String, address: String, publicKey: Data?, platform: String? = nil) async throws -> BackendRemoteCredential {
        try requireOpen()
        guard !token.isEmpty, token.utf16.count <= 512, offers(token) else { throw BackendRemoteTrustFailure.denied("That pairing code is not right.") }
        let now = clock(), keys = [addressKey(address)]
        guard blocked(keys, now: now) == 0 else { throw BackendRemoteTrustFailure.denied("Too many failed attempts. Try again later.") }
        let hash = Data(SHA256.hash(data: Data(token.utf8)))
        var found: Int?
        for index in tokens.indices { if BackendRemoteTrustStorage.equal(tokens[index].hash, hash) { found = index } }
        guard let index = found else { failed(keys, now: now); throw BackendRemoteTrustFailure.denied("That pairing code is not right.") }
        let spent = tokens[index].used; tokens[index].used = true
        guard !spent, now < tokens[index].expiresAt else { throw BackendRemoteTrustFailure.denied("That pairing code has already been used or has expired.") }
        guard let name = cleanName(name) else { throw BackendRemoteTrustFailure.denied("The device name is unusable.") }
        let key = publicKey.flatMap { $0.count == 32 ? $0 : nil }
        let previous = key.flatMap { wanted in devices.first { !$0.revoked && $0.key.map { BackendRemoteTrustStorage.equal($0, wanted) } == true } }
        let roster = rosterWithRoom()
        guard previous != nil || roster.count < 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        let secret = try BackendRemoteTrustStorage.random(32), salt = try BackendRemoteTrustStorage.random(16)
        let credential = try await makeCredential(secret, salt: salt)
        try requireOpen()
        if let previous, devices.first(where: { $0.id == previous.id })?.revoked != false {
            throw BackendRemoteTrustFailure.denied("This device was revoked while pairing.")
        }
        // The code is consumed before any asynchronous hash or persistence.
        cancelPairing()
        let deviceID = try previous?.id ?? mintDeviceID()
        let record = StoredDevice(id: deviceID, name: name, addedAt: previous?.addedAt ?? now,
            lastSeenAt: previous?.lastSeenAt, approved: previous?.approved ?? false, revoked: false, credential: credential,
            publicKey: key?.base64EncodedString() ?? previous?.publicKey, platform: Self.cleanPlatform(platform) ?? previous?.platform)
        let currentRoster = rosterWithRoom()
        guard previous != nil || currentRoster.count < 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        var next = currentRoster.filter { $0.id != record.id }; next.append(record)
        try commit(next)
        clearFailures(keys)
        return .init(credential: record.id + "." + BackendRemoteTrustStorage.base64URL(secret), device: record.publicDevice)
    }
    public func verify(_ text: String, address: String, peerKey: Data?) async throws -> BackendRemoteDevice {
        try requireOpen()
        guard text.utf16.count <= 512, let dot = text.firstIndex(of: "."), dot != text.startIndex else { throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        let id = String(text[..<dot]), encoded = String(text[text.index(after: dot)...])
        guard BackendRemoteTrustStorage.decodeURL(id) != nil, let secret = BackendRemoteTrustStorage.decodeURL(encoded), !secret.isEmpty else { throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        // Every direct connection comes from this Mac's own address (the listener is on the loopback only), so a count for
        // that address would lock everybody out for one stale sign-in: there it counts for the named device, and for the
        // address only among devices this Mac does not know.
        let shared = peerKey == nil && Self.loopback(address), known = devices.contains { $0.id == id }
        let now = clock(), limits = ["device:" + id] + (!shared ? [addressKey(address)] : known ? [] : ["unknown:" + addressKey(address)])
        guard blocked(limits, now: now) == 0 else { throw BackendRemoteTrustFailure.denied("Too many failed attempts. Try again later.") }
        // Over the relay the device's key is already proven: a caller without this device's own key is refused here, before
        // the costly password check, and counts against itself only, so it cannot lock the named device out. The answer is
        // the same for a device id that does not exist.
        if let peerKey, !deviceHoldsKey(id, key: peerKey) { failed([addressKey(address)], now: now); throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        let captured = devices.first { $0.id == id }
        let params = captured?.credential ?? Credential(n: 16384, r: 8, p: 1, keylen: 32, salt: decoySalt.base64EncodedString(), hash: "")
        let salt = BackendRemoteTrustStorage.base64(params.salt) ?? Data()
        // A phone waits on this for every connection (m5-direct-only): user-initiated, never queued behind background work.
        let actual = try await Task.detached(priority: .userInitiated) { try BackendPairingDerivation.scrypt(password: secret, salt: salt, n: params.n, r: params.r, p: params.p, length: params.keylen) }.value
        try requireOpen()
        guard let old = captured, let expected = BackendRemoteTrustStorage.base64(old.credential.hash), BackendRemoteTrustStorage.equal(actual, expected),
              let index = devices.firstIndex(where: { $0.id == id }), devices[index].credential.hash == old.credential.hash else {
            failed(limits, now: now); throw BackendRemoteTrustFailure.denied("This device is not allowed in.")
        }
        guard !devices[index].revoked else { failed(limits, now: now); throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        guard devices[index].approved else { throw BackendRemoteTrustFailure.denied("This device is waiting to be approved. Approve it in the app on this Mac, then reconnect.") }
        if let peerKey, !deviceHoldsKey(id, key: peerKey) { failed(limits, now: now); throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        clearFailures(limits)
        let previous = devices[index].lastSeenAt
        devices[index].lastSeenAt = now
        if previous == nil || now - (previous ?? 0) >= 60000 {
            do { try persist(devices) } catch { devices[index].lastSeenAt = previous }
        }
        return devices[index].publicDevice
    }
    /// Counted for the whole Mac too: over the relay the address is the device's own key, which a stranger can change
    /// for every try. Only the app's own account can sign in, so this is also the count for that user name.
    private static let everySignIn = "enroll-mac", everySignInLimit = 20
    public func enrollmentAllowed(address: String) -> Bool { blocked(["enroll:" + addressKey(address), Self.everySignIn], now: clock()) == 0 }
    public func noteEnrollmentFailure(address: String) {
        failed(["enroll:" + addressKey(address)], now: clock())
        failed([Self.everySignIn], now: clock(), limit: Self.everySignInLimit)
    }
    /// Call only after the supplied system-login verifier proves the login.
    public func enrollVerifiedDevice(name: String, address: String, publicKey: Data) async throws -> BackendRemoteCredential {
        try requireOpen()
        guard publicKey.count == 32, let name = cleanName(name), enrollmentAllowed(address: address) else { throw BackendRemoteTrustFailure.denied("Sign-in could not be accepted.") }
        let previous = devices.first { !$0.revoked && $0.key.map { BackendRemoteTrustStorage.equal($0, publicKey) } == true }
        guard previous != nil || rosterWithRoom().count < 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        let secret = try BackendRemoteTrustStorage.random(32), salt = try BackendRemoteTrustStorage.random(16)
        let credential = try await makeCredential(secret, salt: salt)
        try requireOpen()
        if let previous, devices.first(where: { $0.id == previous.id })?.revoked != false { throw BackendRemoteTrustFailure.denied("This device was revoked while signing in.") }
        let id = try previous?.id ?? mintDeviceID()
        try claimKind(id, kind: .mine)
        // #27: a computer that proved this Mac's own login is the person's own device, so it gets Full control, as a
        // browser opened from this Mac's own button does. Without a level it could do nothing at all. A device signing
        // in again keeps the access chosen for it since.
        if phoneAccessLevels[id] == nil { var levels = phoneAccessLevels; levels[id] = .full; try writePhoneAccessLevels(levels) }
        let record = StoredDevice(id: id, name: name, addedAt: previous?.addedAt ?? clock(), lastSeenAt: previous?.lastSeenAt,
            approved: true, revoked: false, credential: credential, publicKey: publicKey.base64EncodedString(), platform: previous?.platform)
        var next = rosterWithRoom().filter { $0.id != id }; next.append(record)
        guard next.count <= 64 else { throw BackendRemoteTrustFailure.denied("This host has too many paired devices.") }
        try commit(next); clearFailures(["enroll:" + addressKey(address)])
        return .init(credential: id + "." + BackendRemoteTrustStorage.base64URL(secret), device: record.publicDevice)
    }
    @discardableResult
    public func approve(_ id: String, kind: BackendRemoteDeviceKind) throws -> Bool {
        try requireOpen()
        guard let index = devices.firstIndex(where: { $0.id == id }), !devices[index].revoked else { return false }
        try claimKind(id, kind: kind)
        if devices[index].approved { return false }
        var next = devices; next[index].approved = true; try commit(next); return true
    }
    /// The Devices page's Rename: a paired, unrevoked device's shown name (1-128 characters, cleaned).
    public func rename(_ id: String, to name: String) throws {
        try requireOpen()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128, let clean = cleanName(trimmed) else {
            throw NativeRPCError.invalidArguments("Use a name from 1 to 128 characters.")
        }
        guard let index = devices.firstIndex(where: { $0.id == id }), !devices[index].revoked else {
            throw NativeRPCError(code: "missing-device", message: "That device is no longer paired.")
        }
        var next = devices; next[index].name = clean; try commit(next)
    }
    /// A device paired before platforms were kept names it on its next verified hello; saved only when it changed.
    public func notePlatform(_ id: String, _ platform: String?) {
        guard lease != nil, let clean = Self.cleanPlatform(platform),
              let index = devices.firstIndex(where: { $0.id == id }), !devices[index].revoked, devices[index].platform != clean else { return }
        var next = devices; next[index].platform = clean; try? commit(next)
    }
    static func cleanPlatform(_ platform: String?) -> String? {
        guard let trimmed = platform?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty, trimmed.count <= 64,
              trimmed.lowercased() != "unknown", !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return trimmed
    }
    /// `quietBefore` (14 Nov, the 30-day clean-up, `BackendRemoteStaleDevices`): only when the device has not been
    /// seen after that time. Checked here, in the same actor turn as the removal, so a device whose connection was
    /// verified after the clean-up's snapshot (`verify` sets `lastSeenAt` first) is never removed. Nil: always.
    @discardableResult
    public func revoke(_ id: String, quietBefore: Double? = nil) throws -> Bool {
        try requireOpen()
        guard let index = devices.firstIndex(where: { $0.id == id }), !devices[index].revoked else { return false }
        if let quietBefore, let seen = devices[index].lastSeenAt, seen > quietBefore { return false }
        var next = devices; next[index].revoked = true; try commit(next); clearFailures(["device:" + id]); return true
    }
    /// The 30-day clean-up's first step (14 Nov): the devices connected right now were seen now, saved, so a device
    /// that stays connected for weeks never looks old after an app restart.
    public func noteSeen(_ ids: Set<String>, at now: Double) throws {
        try requireOpen()
        var next = devices, changed = false
        for index in next.indices where ids.contains(next[index].id) && !next[index].revoked && (next[index].lastSeenAt ?? -Double.infinity) < now {
            next[index].lastSeenAt = now; changed = true
        }
        if changed { try persist(next); devices = next }
    }
    func requireOpen() throws { guard lease != nil else { throw BackendRemoteTrustFailure.closed } }
    private func makeCredential(_ secret: Data, salt: Data) async throws -> Credential {
        let hash = try await Task.detached(priority: .utility) { try BackendPairingDerivation.scrypt(password: secret, salt: salt, n: 16384, r: 8, p: 1, length: 32) }.value
        return Credential(n: 16384, r: 8, p: 1, keylen: 32, salt: salt.base64EncodedString(), hash: hash.base64EncodedString())
    }
    private func mintDeviceID() throws -> String {
        for _ in 0..<64 {
            let id = BackendRemoteTrustStorage.base64URL(try BackendRemoteTrustStorage.random(12))
            if id.first?.isLetter == true || id.first?.isNumber == true { return id }
        }
        throw BackendRemoteTrustFailure.storage("Could not mint a device id")
    }
    private func cleanName(_ name: String) -> String? {
        let source = String(name.prefix(512))
        let text = String(String.UnicodeScalarView(source.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 })).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = String(text.prefix(64)); return cleaned.isEmpty ? nil : cleaned
    }
    private func rosterWithRoom() -> [StoredDevice] {
        var next = devices
        if next.count >= 64, let index = next.enumerated().filter({ $0.element.revoked }).min(by: { $0.element.addedAt < $1.element.addedAt })?.offset { next.remove(at: index) }
        return next
    }
    private static func loopback(_ address: String) -> Bool { address.hasPrefix("127.") || address.hasPrefix("::1") }
    private func addressKey(_ address: String) -> String { "addr:" + String(address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(64)) }
    private func blocked(_ keys: [String], now: Double) -> Double { keys.map { max(0, (attempts[$0]?.blockedUntil ?? 0) - now) }.max() ?? 0 }
    private func failed(_ keys: [String], now: Double, limit: Int = 5) {
        for key in keys {
            var attempt = attempts[key] ?? Attempt()
            if now >= attempt.blockedUntil && (attempt.blockedUntil != 0 || now - attempt.updatedAt > 900000) { attempt.failures = 0; attempt.blockedUntil = 0 }
            attempt.failures += 1; attempt.updatedAt = now
            if attempt.failures >= limit { attempt.blockedUntil = now + 900000 }
            attempts[key] = attempt
        }
        attempts = attempts.filter { now - $0.value.updatedAt <= 900000 || $0.value.blockedUntil > now }
        if attempts.count > 1024 { for key in attempts.filter({ $0.key != Self.everySignIn }).sorted(by: { $0.value.updatedAt < $1.value.updatedAt }).prefix(attempts.count - 1024).map(\.key) { attempts[key] = nil } }
    }
    private func clearFailures(_ keys: [String]) { for key in keys { attempts[key] = nil } }
    private func commit(_ next: [StoredDevice]) throws { try persist(next); devices = next; changed() }
    func persist(_ rows: [StoredDevice]) throws { try BackendRemoteTrustStorage.write(.object([.init("version", .number(1)), .init("devices", .array(rows.map(\.value)))]), file: directory.appendingPathComponent("remote-auth.json")) }
    private func loadDevices() throws {
        let file = directory.appendingPathComponent("remote-auth.json")
        let raw: NativeRPCValue?
        do { raw = try BackendRemoteTrustStorage.read(file, maximumBytes: 262144) }
        catch { try BackendRemoteTrustStorage.quarantine(file); devices = []; return }
        guard let raw else { devices = []; return }
        guard let rows = raw["devices"].elements else { try BackendRemoteTrustStorage.quarantine(file); devices = []; return }
        var found: [StoredDevice] = []
        for value in rows.prefix(64) {
            guard let id = value["id"].string, id.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil,
                  let name = value["name"].string.flatMap(cleanName), let addedAt = value["addedAt"].number,
                  let credential = decodeCredential(value["credential"]) else { continue }
            if let index = found.firstIndex(where: { $0.id == id }) { found[index].approved = false; found[index].revoked = true; continue }
            let key = value["publicKey"].string.flatMap { $0.utf16.count <= 256 ? $0 : nil }
            found.append(StoredDevice(id: id, name: name, addedAt: addedAt, lastSeenAt: value["lastSeenAt"].number,
                approved: value["approved"].bool == true, revoked: value["revoked"].bool != false, credential: credential, publicKey: key,
                platform: Self.cleanPlatform(value["platform"].string)))
        }
        var byKey: [Data: StoredDevice] = [:]
        for row in found where !row.revoked {
            guard let key = row.key else { continue }
            if let previous = byKey[key] {
                if row.approved && !previous.approved || row.approved == previous.approved && (row.lastSeenAt ?? row.addedAt) > (previous.lastSeenAt ?? previous.addedAt) { byKey[key] = row }
            } else { byKey[key] = row }
        }
        devices = found.filter { $0.revoked || $0.key == nil || byKey[$0.key!]?.id == $0.id }
        if devices.count != found.count { try persist(devices) }
    }
    private func decodeCredential(_ value: NativeRPCValue) -> Credential? {
        guard let salt = value["salt"].string, let hash = value["hash"].string, salt.utf16.count <= 256, hash.utf16.count <= 256,
              let n = integer(value["n"], 2, 262144), n & (n - 1) == 0,
              let r = integer(value["r"], 1, 32), let p = integer(value["p"], 1, 16), let length = integer(value["keylen"], 16, 128) else { return nil }
        return Credential(n: n, r: r, p: p, keylen: length, salt: salt, hash: hash)
    }
    private func integer(_ value: NativeRPCValue, _ min: Int, _ max: Int) -> Int? { guard let n = value.number, n.rounded() == n, n >= Double(min), n <= Double(max) else { return nil }; return Int(n) }
}
