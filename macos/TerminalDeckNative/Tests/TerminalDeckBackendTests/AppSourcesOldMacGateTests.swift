import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 22 Dec (Stage A): the new sources in the saved-password domain "app" and the "routing" field of AI sign-ins stall a
/// 0.23.7 Mac's whole saved-password feed. They wait until every Mac SEEN within 3 days announced the new mark.
/// Fixture-owned stores and records only; no Cloud, no running app.
@Suite("App sources wait for old Macs", .serialized)
struct AppSourcesOldMacGateTests {
    static let feature = "app-sources", format = 1
    nonisolated static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    static func device(_ id: String, _ seen: Int64) -> CloudDevice {
        let key = P256.Signing.PrivateKey()
        var device = CloudDevice(deviceId: id, label: id, platform: .macos, appVersion: "0.23.7", status: .active, secretsApproved: true,
            lastSeenAt: seen, signPublicJwk: CloudUpgradeFromShip0220Tests.jwk(key), wrapPublicJwk: CloudUpgradeFromShip0220Tests.jwk(key), registeredAt: seen)
        device.lastPulledAt = seen
        return device
    }

    @Test func aRecentOldMacHoldsTheNewSourcesAnOffMacNeverDoes() async throws {
        let me = UUID().uuidString.lowercased(), macBook = UUID().uuidString.lowercased(), off = UUID().uuidString.lowercased()
        let now = Self.now()
        let account = CloudAccountSnapshot(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true),
            devices: [Self.device(me, now), Self.device(macBook, now - 3_600_000), Self.device(off, now - 5 * 86_400_000)])
        let f = try CloudBrainMemoryFixture(now: { Date() })
        do {
            try await f.store.start()
            try await f.capture()
            await f.store.cloudSetDevice(me)
            await f.store.cloudSetClock { Self.now() }
            await f.store.cloudOneRuleSetAccountMacs(DeckMemoryStore.oneRuleAccountMacs(account), seen: DeckMemoryStore.oneRuleAccountMacsSeen(account))
            _ = try await f.store.cloudFeatureAnnounce(Self.feature, format: Self.format)
            // The MacBook ran 0.23.7.8 for minutes: its instruction-assets v2 mark is fresh. It must not count.
            try await f.store.setSetting(DeckMemoryStore.understandsValue(format: 2, at: now - 60_000),
                key: DeckMemoryStore.featureKey("instruction-assets", device: macBook), owner: nil)
            #expect(!(await f.store.cloudFeatureEveryRecentMacUnderstands(Self.feature, format: Self.format)),
                "a 0.23.7 Mac seen an hour ago, without the new mark: nothing new is sent")
            // The MacBook updates and announces: sent. The Mac off for 5 days never announced and never blocks.
            try await f.store.setSetting(DeckMemoryStore.understandsValue(format: Self.format, at: now - 1_000),
                key: DeckMemoryStore.featureKey(Self.feature, device: macBook), owner: nil)
            #expect(await f.store.cloudFeatureEveryRecentMacUnderstands(Self.feature, format: Self.format))
            // This Mac's own mark is still required.
            let other = UUID().uuidString.lowercased()
            await f.store.cloudSetDevice(other)
            #expect(!(await f.store.cloudFeatureEveryRecentMacUnderstands(Self.feature, format: Self.format)), "a Mac not on the list: closed")
        }
        await f.close()
    }

    struct Logins: Sendable {
        static func profile(_ id: String) -> BackendAccountProfile {
            .init(id: id, name: "Work", provider: "claude", configDir: "", system: false, color: "--accent", createdAt: 1)
        }
        static func record(_ id: String, slots: [String: String], routing: BackendCloudAccountRouting?) throws -> CloudSecretRecord {
            try BackendCloudSecretsRecords.record("provider-logins", id, .app,
                BackendCloudProviderLogins.Value(profile: profile(id), slots: slots, needsSignIn: false, routing: routing))
        }
    }

    @Test func routingIsLeftOutUntilEveryRecentMacUnderstands() async throws {
        let routing = BackendCloudAccountRouting(app: true)
        let withSlots = try Logins.record("work", slots: ["env:ANTHROPIC_API_KEY": "made-up"], routing: routing)
        let routingOnly = try Logins.record("other", slots: [:], routing: routing)
        let encoded = try NativeRPCValue.parseJSON(JSONEncoder().encode([withSlots, routingOnly]))
        let logins = BackendCloudProviderLogins(forward: { operation, _ in
            guard operation == "capture" else { throw CloudFailure.unavailable }
            return encoded
        })
        let open = BoolBox(false)
        await logins.setRoutingGate { open.value }
        let closed = try await logins.capture()
        #expect(closed.count == 1, "a record that existed only for its routing waits")
        #expect(closed.first?.recordId == "work")
        let plain = try Logins.record("work", slots: ["env:ANTHROPIC_API_KEY": "made-up"], routing: nil)
        #expect(closed.first == plain, "byte for byte what 0.23.7 makes and decodes strictly")
        open.value = true
        let sent = try await logins.capture()
        #expect(sent == [withSlots, routingOnly])
    }

    final class BoolBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
