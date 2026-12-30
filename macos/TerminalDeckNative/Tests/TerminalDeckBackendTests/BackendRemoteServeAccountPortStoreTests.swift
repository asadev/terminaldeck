import XCTest
import Foundation
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

final class BackendRemoteServeAccountPortStoreTests: XCTestCase {
    func testUnnarrowedSharesEveryLoginAndHasNoRow() async {
        let trust = BackendRemoteTrustStore(directory: BackendRemoteServeAccountPortFixture.root())
        let grant = await trust.remoteServeAccountGrant("device-a"), rows = await trust.remoteServeAccountGrants()
        let shares = await trust.accountAllowed("device-a", account: "system"), any = await trust.hasAnyAccount("device-a")
        XCTAssertNil(grant); XCTAssertEqual(rows, []); XCTAssertTrue(shares); XCTAssertTrue(any)
    }
    func testSelectedRetainsTickOrderAndComparesOpaqueIDsExactly() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            try await trust.remoteServeSetAccountGrants("device-a", mode: .string("selected"), accounts: [.string("p-work"), .string("system")])
            let row = await trust.remoteServeAccountGrant("device-a")
            XCTAssertEqual(row?.wireValue, .object([.init("deviceId", .string("device-a")), .init("mode", .string("selected")), .init("accounts", .array([.string("p-work"), .string("system")]))]))
            let given = await trust.accountAllowed("device-a", account: "p-work"), other = await trust.accountAllowed("device-a", account: "system:codex")
            XCTAssertTrue(given); XCTAssertFalse(other)
        }
    }
    func testForgetRestoresAbsenceAndSecondForgetDoesNothing() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            try await trust.remoteServeSetAccountGrants("device-a", mode: .string("selected"), accounts: [.string("system")])
            let first = try await trust.remoteServeForgetAccountGrants("device-a"), row = await trust.remoteServeAccountGrant("device-a"), second = try await trust.remoteServeForgetAccountGrants("device-a")
            XCTAssertTrue(first); XCTAssertNil(row); XCTAssertFalse(second)
        }
    }
    /// Whose device it was goes with its removal, and what older removals left behind never fills the list of 64.
    func testRemovedDevicesNeverUseUpThePlacesForNewOnes() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, root in
            func letIn(_ byte: UInt8) async throws -> String {
                try await trust.enrollVerifiedDevice(name: "Phone \(byte)", address: "test", publicKey: Data(repeating: byte, count: 32)).device.id
            }
            func lines(_ name: String) throws -> Set<String> {
                Set(try BackendRemoteTrustStorage.read(root.appendingPathComponent(name), maximumBytes: 262144)?["devices"].fields?.map(\.key) ?? [])
            }
            let kept = try await letIn(1)
            await trust.close()
            let line = NativeRPCValue.object([.init("kind", .string("mine")), .init("decidedAt", .number(1))])
            let old = [NativeRPCValue.Field(kept, line)] + (0..<63).map { NativeRPCValue.Field("gone-\($0)", line) }
            try BackendRemoteTrustStorage.write(.object([.init("version", .number(1)), .init("devices", .object(old))]), file: root.appendingPathComponent("remote-device-kinds.json"))
            try await trust.open()
            XCTAssertEqual(try lines("remote-device-kinds.json"), [kept])
            let next = try await letIn(2), kind = await trust.kindOf(kept)
            XCTAssertEqual(kind, .mine); XCTAssertEqual(try lines("remote-device-kinds.json"), [kept, next])

            try await trust.remoteServeForgetKind(next)
            let still = await trust.kindDecided(next); XCTAssertTrue(still, "never for a device that is still let in")
            _ = try await trust.revoke(next); try await trust.remoteServeForgetKind(next)
            XCTAssertEqual(try lines("remote-device-kinds.json"), [kept]); XCTAssertEqual(try lines("remote-access.json"), [kept])
        }
    }
    func testDropDeletedAccountAcrossDevicesNeverWidensSelectedOrAll() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            try await trust.remoteServeSetAccountGrants("device-a", mode: .string("selected"), accounts: [.string("system"), .string("p-gone")])
            try await trust.remoteServeSetAccountGrants("device-b", mode: .string("selected"), accounts: [.string("p-gone")])
            try await trust.remoteServeSetAccountGrants("device-c", mode: .string("all"), accounts: [])
            let changed = try await trust.remoteServeDropAccount("p-gone")
            let a = await trust.remoteServeAccountGrant("device-a"), b = await trust.remoteServeAccountGrant("device-b"), c = await trust.remoteServeAccountGrant("device-c"), any = await trust.hasAnyAccount("device-b")
            XCTAssertTrue(changed); XCTAssertEqual(a?.accounts, ["system"]); XCTAssertEqual(b?.accounts, []); XCTAssertFalse(any)
            XCTAssertEqual(c?.wireValue["mode"], .string("all")); XCTAssertEqual(c?.accounts, [])
            let again = try await trust.remoteServeDropAccount("p-gone"); XCTAssertFalse(again)
        }
    }
}
