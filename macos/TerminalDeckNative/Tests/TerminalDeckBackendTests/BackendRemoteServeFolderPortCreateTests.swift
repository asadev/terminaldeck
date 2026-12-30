import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

final class BackendRemoteServeFolderPortCreateTests: XCTestCase {
    func testRealGrantReachAllowsOnlyTheRequestingPhonesChosenFolder() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            let spawn = Spawn(), creator = Self.creator(trust, spawn)
            try await trust.remoteServeSetFolderGrants("phone", folders: [.string("/Users/riley/Projects/alpha")])
            try await trust.remoteServeSetFolderGrants("tablet", folders: [.string("/Users/riley/Projects/beta")])
            let allowed = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/alpha"))
            let other = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/beta"))
            XCTAssertNotNil(allowed.session); XCTAssertNil(other.session); XCTAssertEqual(try other.message().value["code"], .string("unauthorized"))
            let inputs = await spawn.inputs(); XCTAssertEqual(inputs.map(\.cwd), ["/Users/riley/Projects/alpha"])
        }
    }
    func testTakingFolderAwayChangesTheVeryNextTapWithoutReconnect() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            let spawn = Spawn(), creator = Self.creator(trust, spawn)
            try await trust.remoteServeSetFolderGrants("phone", folders: [.string("/Users/riley/Projects/alpha"), .string("/Users/riley/Projects/beta")])
            let before = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/beta")); XCTAssertNotNil(before.session)
            try await trust.remoteServeSetFolderGrants("phone", folders: [.string("/Users/riley/Projects/alpha")])
            let after = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/beta")); XCTAssertNil(after.session)
            let inputs = await spawn.inputs(); XCTAssertEqual(inputs.count, 1)
        }
    }
    func testUnchosenAndExplicitlyEmptyPhoneStartNothing() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            let spawn = Spawn(), creator = Self.creator(trust, spawn)
            let unchosen = await creator.create(.init(deviceID: "phone-that-predates-grants", cwd: "/Users/riley/Projects/whatever-is-open")); XCTAssertNil(unchosen.session)
            try await trust.remoteServeSetFolderGrants("phone", folders: [])
            let named = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/alpha")), absent = await creator.create(.init(deviceID: "phone"))
            XCTAssertNil(named.session); XCTAssertNil(absent.session)
            let inputs = await spawn.inputs(); XCTAssertEqual(inputs.count, 0)
        }
    }
    /// The live registration's own rule: a given folder that is no project of this Mac starts, named or not; nothing else does.
    func testAGuestStartsInTheFolderItWasGivenEvenWhenItIsNoProjectOfThisMac() async throws {
        try await BackendRemoteServeAccountPortFixture.withTrust { trust, _ in
            let spawn = Spawn(), projects = ["/Users/riley/Projects/own", "/Users/riley/Given/app"]
            let creator = BackendRemoteServeSessionCreate(folders: { await BackendRemoteServeRegistration.startFolders($0, trust: trust, offered: projects) },
                                                          spawn: { try await spawn.create($0) })
            try await trust.remoteServeSetFolderGrants("phone", folders: [.string("/Users/riley/Given")])
            let named = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Given")), absent = await creator.create(.init(deviceID: "phone"))
            let inside = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Given/app"))
            let other = await creator.create(.init(deviceID: "phone", cwd: "/Users/riley/Projects/own"))
            XCTAssertNotNil(named.session); XCTAssertNotNil(absent.session); XCTAssertNotNil(inside.session); XCTAssertNil(other.session)
            let inputs = await spawn.inputs(); XCTAssertEqual(inputs.map(\.cwd), ["/Users/riley/Given", "/Users/riley/Given", "/Users/riley/Given/app"])
            let none = await creator.create(.init(deviceID: "guest-without-folders")); XCTAssertNil(none.session)
        }
    }
    private static func creator(_ trust: BackendRemoteTrustStore, _ spawn: Spawn) -> BackendRemoteServeSessionCreate {
        .init(folders: { device in await trust.reach(device, offered: ["/Users/riley/Projects/whatever-is-open"], home: "/Users/riley").folders }, spawn: { try await spawn.create($0) })
    }
    private actor Spawn {
        var requested: [BackendRemoteCreateRequest] = []
        func create(_ input: BackendRemoteCreateRequest) throws -> BackendSessionMeta { requested.append(input); return try BackendRemoteServeAccountPortFixture.meta(cwd: input.cwd) }
        func inputs() -> [BackendRemoteCreateRequest] { requested }
    }
}
