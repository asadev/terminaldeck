import Foundation

/// The machine's answer to a reach device's first sealed frame (design section 2, "End-to-end key"). Same Noise IK
/// handshake as a paired device today (`BackendSealedHost`), so the relay sees nothing of the session; the only
/// difference is WHICH keys are accepted: the account roster's, judged by `BackendReachAccountGate`. The reply is
/// handed back only after the gate admits the device, so a refused device never gets a working channel.
///
/// `BackendRemoteRelayClient.channelData` calls this ONLY for a channel the relay marked as an account channel
/// (R2 decision 1); an unmarked channel never reaches it, and a marked one never reaches the paired-key path.
public struct BackendReachAccountDoor: Sendable {
    public let gate: BackendReachAccountGate
    public init(gate: BackendReachAccountGate) { self.gate = gate }

    public struct Opened: Sendable {
        /// Send this back on the channel (already carries the sealed version byte).
        public let reply: Data
        public let transport: BackendSealedTransport
        public let admission: BackendReachAdmission
    }

    /// Throws `BackendReachFailure.refused` for every refusal; the caller closes the channel and says nothing more.
    /// `marked`: the device id from the relay's open mark; the key that finished the handshake must be that device's.
    public func answer(identity: BackendSealedIdentity, frame: Data, marked: String? = nil) async throws -> Opened {
        guard await gate.settings().enabled else { throw BackendReachFailure.refused(.switchOff) }
        let keys = await gate.candidateKeys()
        var answered = keys.isEmpty ? nil : try? BackendSealedHost.respondRelayFrame(identity: identity, frame: frame, approvedKeys: keys, permitUnknownPeer: false)
        if answered == nil {
            // Perhaps a device that signed in since the list was read.
            let fresh = await gate.candidateKeys(unknownKey: true)
            if !fresh.isEmpty, fresh != keys {
                answered = try? BackendSealedHost.respondRelayFrame(identity: identity, frame: frame, approvedKeys: fresh, permitUnknownPeer: false)
            }
        }
        guard let response = answered else { throw BackendReachFailure.refused(.unknownDevice) }
        switch await gate.admit(key: response.devicePublicKey, marked: marked) {
        case .refused(let why): throw BackendReachFailure.refused(why)
        case .admitted(let admission): return Opened(reply: response.reply, transport: response.transport, admission: admission)
        }
    }
}

/// Publishes this machine for its account while reach is on, and withdraws it when it is not (design section 1:
/// a machine appears only while signed in, entitled, running and switched on). The coordinator calls `sync()` every
/// 60 seconds, on sign-in/out and when the switch changes. The relay room is tied with a relay token only while
/// published; the token is renewed when less than five minutes of it are left.
public actor BackendReachPresence {
    public enum Status: String, Sendable, Equatable { case off, signedOut, notEntitled, notRegistered, published, failed }
    public struct HostCard: Sendable { public let hostId: String; public let hostKey: String; public let name: String
        public init(hostId: String, hostKey: String, name: String) { self.hostId = hostId; self.hostKey = hostKey; self.name = name } }
    static let tokenRenewMs = 300_000.0

    private let gate: BackendReachAccountGate
    private let service: any BackendReachAccountService
    private let relay: any BackendReachRelayDoor
    private let host: @Sendable () async -> HostCard?
    private let now: @Sendable () -> Double
    private var publishedAs: String?
    /// The device id whose record must go and the service has not confirmed yet: asked again by every sync.
    private var owed: String?
    /// Counts withdrawals, so a publish that was under way when the switch went off is seen as overtaken.
    private var withdrawals = 0
    private var token: BackendReachRelayToken?
    public private(set) var last: Status = .off

    public init(gate: BackendReachAccountGate, service: any BackendReachAccountService, relay: any BackendReachRelayDoor,
                host: @escaping @Sendable () async -> HostCard?,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1_000 }) {
        self.gate = gate; self.service = service; self.relay = relay; self.host = host; self.now = now
    }

    @discardableResult
    public func sync() async -> Status {
        last = await decide()
        return last
    }

    private func decide() async -> Status {
        let settings = await gate.settings()
        guard settings.enabled else { await withdraw(); return .off }
        guard await service.signedInAccount() != nil else { await withdraw(); return .signedOut }
        guard await gate.entitledNow() == true else { await withdraw(); return .notEntitled }
        guard let deviceId = await service.machineDeviceId(), let card = await host() else { await withdraw(); return .notRegistered }
        // Switched off while the account, the entitlement or this Mac's card was read: nothing is published.
        guard await gate.settings().enabled else { await withdraw(); return .off }
        let round = withdrawals
        do {
            if token == nil || token!.expiresAtMs - now() < Self.tokenRenewMs {
                let fresh = try await service.relayToken()
                guard round == withdrawals else { return publishedAs == nil ? .off : .published }
                token = fresh
                try await relay.attachAccount(fresh)
                if round != withdrawals {
                    // The untying ran before this tie: untie again (unless a newer sync has published meanwhile).
                    guard publishedAs == nil else { return .published }
                    token = nil
                    await relay.detachAccount()
                    return .off
                }
            }
            publishedAs = deviceId   // from here a later withdraw also unties the relay room
            try await service.publish(.init(deviceId: deviceId, hostId: card.hostId, hostKey: card.hostKey, name: card.name, policy: settings.policy))
            guard round == withdrawals else { return await overtaken(deviceId) }
            owed = nil
            return .published
        } catch {
            // It may have arrived all the same.
            guard round == withdrawals else { return await overtaken(deviceId) }
            return .failed
        }
    }

    /// The switch went off while the record was being published, so the record may have landed after its withdrawal:
    /// it is withdrawn again. A newer sync that has published since stays.
    private func overtaken(_ deviceId: String) async -> Status {
        guard publishedAs == nil else { return .published }
        owed = deviceId
        await withdraw()
        return .off
    }

    /// Off, signed out, not entitled or the app quitting: the record goes and the relay room is untied. Not confirmed by
    /// the service (offline for a moment): it stays owed, and the next sync asks again (it is safe to repeat).
    public func withdraw() async {
        token = nil
        withdrawals += 1
        if let deviceId = publishedAs {
            publishedAs = nil; owed = deviceId
            await relay.detachAccount()
        }
        guard let deviceId = owed, publishedAs == nil else { return }
        do {
            try await service.withdraw(deviceId: deviceId)
            if owed == deviceId { owed = nil }
        } catch {}
    }
}
