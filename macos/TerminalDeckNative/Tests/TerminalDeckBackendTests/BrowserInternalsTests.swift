import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BrowserInternalsTests: XCTestCase {
    @MainActor
    func testPartitionsAndSessionSlotRetirement() throws {
        let id = UUID().uuidString.lowercased()
        XCTAssertEqual(BackendBrowserProfile.profileID(fromPartition: BackendBrowserProfile.partition(for: id)), id)
        XCTAssertEqual(BackendBrowserProfile.partition(for: ""), BackendBrowserProfile.partition(for: "default"))
        XCTAssertNil(BackendBrowserProfile.profileID(fromPartition: "persist:terminaldeck-browser-invalid"))
        let bindings = BackendBrowserBindings()
        let session = BrowserDriverSession(sessionId: "agent", machineId: "local")
        bindings.sessionStarted(session)
        let slot = "session:" + BrowserBindings.key(session)
        bindings.setOwnTab(slot, "tab")
        bindings.setOwnTab("own", "person-tab")
        bindings.sessionExited(session)
        XCTAssertNil(bindings.ownTab(slot))
        XCTAssertEqual(bindings.ownTab("own"), "person-tab")
    }

    func testStoredBlocksDoNotBreakMetadataCaptureAndFulfillmentIsRefused() async throws {
        let rig = try Rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await rig.store.setConfig("default", patch: .object([.init("requests", .object([.init("image", .string("block"))]))]))
        let answer = try await rig.network.invoke(.object([.init("action", .string("start")), .init("capture", .bool(true))]), caller: rig.caller)
        XCTAssertEqual(answer["armed"].bool, true)
        _ = try await rig.network.invoke(.object([.init("action", .string("stop"))]), caller: rig.caller)
        for action in ["fulfill", "cheap"] {
            do {
                _ = try await rig.store.setConfig("default", patch: .object([.init("requests", .object([.init("image", .string(action))]))]))
                XCTFail("Unsupported fulfillment was stored")
            } catch {}
        }
        do {
            _ = try await rig.network.invoke(.object([.init("action", .string("start")), .init("rules", .object([.init("image", .string("block"))]))]), caller: rig.caller)
            XCTFail("Explicit interception was silently accepted")
        } catch {}
    }

    func testFailedCloseStillRemovesTheWatchedTab() async throws {
        let rig = try Rig(), fail = FailureSwitch()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let denied = NativeRPCError(code: "fixture", message: "Unused hook")
        let assets = BackendBrowserScrapingAssets(store: rig.store, hooks: .init(
            resolveProfile: { _, _ in throw denied }, fetch: { _, _, _, _, _ in throw denied },
            probe: { _, _, _, _ in throw denied }, directory: { _, _ in throw denied }, file: { _, _ in throw denied },
            authorize: { _, _, _, _, _ in }))
        let manager = BackendWebKitProfileArming(store: rig.store, network: rig.network, assets: assets, hooks: .init(
            authorize: { _, _, _, _, _ in }, baton: { _ in .unclaimed }, networkArguments: { _ in .object([]) },
            applyRules: { _, _, _ in }, removeRules: { _ in if await fail.enabled { throw denied } },
            recordBlock: { _, _, _, _, _ in nil }, safeText: { _, _, _ in "" }, changed: { _, _ in }))
        let token = try await manager.watch(target: rig.target, caller: rig.caller)
        await fail.enable()
        do { try await manager.close(token); XCTFail("Cleanup failure disappeared") } catch {}
        do { _ = try await manager.status(token); XCTFail("Closed tab is still retained") } catch {}
        await fail.disable()
        let replacement = try await manager.watch(target: rig.target, caller: rig.caller)
        try await manager.close(replacement)
    }

    func testACaptureStartedDuringTheTakeOverIsStillStopped() async throws {
        let rig = try Rig(), late = LateSettings()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let manager = Self.arming(rig, authorize: { operation in
            // The person's capture finishes starting while the take-over waits for its permission check.
            if operation == "browser.profile-arm.yield" { await late.apply() }
        })
        let token = try await manager.watch(target: rig.target, caller: rig.caller)
        _ = try await rig.store.setConfig("default", patch: .object([.init("capture", .object([.init("on", .bool(true))]))]))
        await late.set { await manager.settingsChanged(profileID: "default") }
        let yielded = try await manager.yieldToDrive(token)
        XCTAssertEqual(yielded["heldByDrive"].bool, true); XCTAssertEqual(yielded["metadataCapture"].bool, false)
        let network = try await rig.network.invoke(.object([.init("action", .string("status"))]), caller: rig.caller)
        XCTAssertEqual(network["armed"].bool, false, "no capture may keep running under the person's run")
        try await manager.close(token)
    }

    func testARuleWebKitCannotApplyIsRefusedAndNeverStopsAPage() async throws {
        let rig = try Rig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        for kind in ["xhr", "fetch"] {
            do {
                _ = try await rig.store.setConfig("default", patch: .object([.init("requests", .object([.init(kind, .string("block"))]))]))
                XCTFail("A rule WebKit cannot apply was saved")
            } catch {}
        }
        // One saved by an earlier version: the rules beside it still work, and later changes can still be saved.
        let old = try Rig()
        defer { try? FileManager.default.removeItem(at: old.root) }
        try FileManager.default.createDirectory(at: old.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data(#"{"version":1,"profiles":{"default":{"requests":{"xhr":"block","media":"fulfill","image":"block"}}}}"#.utf8)
            .write(to: old.root.appendingPathComponent("browser-scraping.json"))
        let manager = Self.arming(old)
        let token = try await manager.watch(target: old.target, caller: old.caller)
        let state = try await manager.navigationStarted(token, url: old.target.pageURL)
        XCTAssertEqual(state["state"].string, "armed"); XCTAssertEqual(state["contentRuleList"].bool, true)
        let saved = try await old.store.setConfig("default", patch: .object([.init("requests", .object([.init("font", .string("block"))]))]))
        XCTAssertNil(saved["requests"]["xhr"].string); XCTAssertNil(saved["requests"]["media"].string); XCTAssertEqual(saved["requests"]["image"].string, "block")
        try await manager.close(token)
    }
    func testThePersonsRulesComeBackOnceNobodyHoldsTheTab() async throws {
        let rig = try Rig(), holder = Holder()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        _ = try await rig.store.setConfig("default", patch: .object([.init("requests", .object([.init("image", .string("block"))]))]))
        let manager = Self.arming(rig, baton: { await holder.baton })
        let token = try await manager.watch(target: rig.target, caller: rig.caller)
        let before = try await manager.status(token); XCTAssertEqual(before["contentRuleList"].bool, true)
        await holder.give(.agent)
        let yielded = try await manager.yieldToDrive(token)
        XCTAssertEqual(yielded["contentRuleList"].bool, false); XCTAssertEqual(yielded["heldByDrive"].bool, true)
        let during = try await manager.navigationStarted(token, url: rig.target.pageURL)
        XCTAssertEqual(during["contentRuleList"].bool, false, "the AI still has the page")
        await holder.give(.unclaimed)
        let after = try await manager.navigationStarted(token, url: rig.target.pageURL)
        XCTAssertEqual(after["contentRuleList"].bool, true); XCTAssertEqual(after["heldByDrive"].bool, false)
        try await manager.close(token)
    }

    private actor Holder {
        var baton = BackendWebKitProfileArmingBaton.unclaimed
        func give(_ value: BackendWebKitProfileArmingBaton) { baton = value }
    }
    private actor LateSettings {
        private var work: (@Sendable () async -> Void)?
        func set(_ value: @escaping @Sendable () async -> Void) { work = value }
        func apply() async { await work?() }
    }
    private static func arming(_ rig: Rig, authorize: @escaping @Sendable (String) async -> Void = { _ in },
                               baton: @escaping @Sendable () async -> BackendWebKitProfileArmingBaton = { .unclaimed },
                               applyRules: @escaping @Sendable () async throws -> Void = {}) -> BackendWebKitProfileArming {
        let denied = NativeRPCError(code: "fixture", message: "Unused hook")
        let assets = BackendBrowserScrapingAssets(store: rig.store, hooks: .init(
            resolveProfile: { _, _ in throw denied }, fetch: { _, _, _, _, _ in throw denied },
            probe: { _, _, _, _ in throw denied }, directory: { _, _ in throw denied }, file: { _, _ in throw denied },
            authorize: { _, _, _, _, _ in }))
        return BackendWebKitProfileArming(store: rig.store, network: rig.network, assets: assets, hooks: .init(
            authorize: { _, operation, _, _, _ in await authorize(operation) }, baton: { _ in await baton() },
            networkArguments: { _ in .object([]) }, applyRules: { _, _, _ in try await applyRules() }, removeRules: { _ in },
            recordBlock: { _, _, _, _, _ in nil }, safeText: { _, _, _ in "" }, changed: { _, _ in }))
    }
    private actor FailureSwitch {
        var enabled = false
        func enable() { enabled = true }
        func disable() { enabled = false }
    }
    private struct Rig {
        let root: URL
        let store: BackendBrowserScrapingStore
        let network: BackendBrowserNetworkCapture
        let target: BackendBrowserCaptureTarget
        let caller = BackendBrowserScrapingCaller.native(.init(caller: .nativeApp, ownerID: "fixture"))
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("browser-internals-" + UUID().uuidString)
            store = BackendBrowserScrapingStore(dataRoot: root, changed: { _ in })
            let target = BackendBrowserCaptureTarget(tabID: "tab", profileID: "default", pageURL: URL(string: "https://example.invalid/")!, title: "Fixture")
            self.target = target
            let finish = BackendBrowserCaptureFinish(pageURL: target.pageURL.absoluteString, title: target.title, tabClosed: false)
            network = BackendBrowserNetworkCapture(store: store, hooks: .init(target: { _, _ in target },
                observe: { _, _, _ in .init(stop: { finish }, retire: { finish }, diagnostics: { .null }) },
                authorize: { _, _, _, _, _ in }))
        }
    }
}
