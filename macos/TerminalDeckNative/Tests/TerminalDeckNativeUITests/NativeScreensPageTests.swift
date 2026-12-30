import AppKit
import SwiftUI
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// The Screens page (Asad, 26 Dec), all that needs no window: its place, when it reads the list, and its watch-only pictures.
@MainActor final class NativeScreensPageTests: XCTestCase {
    private final class Calls { var channels: [String] = []; var devices: [[String: Any]] = []; var refuse = "" }
    private func model(_ calls: Calls, has: Bool = true) -> NativeScreensModel {
        NativeScreensModel(invoke: { channel, _ in
            calls.channels.append(channel)
            if channel == "devices:list" { return ["available": true, "devices": calls.devices] as [String: Any] }
            return calls.refuse.isEmpty ? ["ok": true] as [String: Any] : ["ok": false, "message": calls.refuse] as [String: Any]
        }, ready: { true }, look: { has })
    }
    private func row(_ id: String, on: Bool) -> [String: Any] {
        ["id": id, "platform": "ios", "kind": "simulator", "state": on ? "ready" : "shutdown", "available": on, "name": id, "runtime": "iOS 27.0", "canBoot": !on, "canShutDown": on]
    }

    func testScreensIsPinnedOnceAndUnpinnedStaysUnpinned() throws {
        let suite = "NativeScreensPageTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        let pins = Sidebar21Store(defaults: defaults)
        pins.addScreensOnce()
        XCTAssertFalse(pins.isPinned(Sidebar21Pages.screensID), "not before the side panel has its pages")
        pins.initialize(existingUser: false, pages: Sidebar21Pages.standard)
        pins.addCloudOnce(); pins.addScreensOnce()
        XCTAssertEqual(pins.ids, ["agents-all", "tasks", Sidebar21Pages.cloudID, Sidebar21Pages.screensID])
        pins.setPinned(Sidebar21Pages.screensID, pinned: false, pages: Sidebar21Pages.standard)
        pins.addScreensOnce()
        XCTAssertFalse(Sidebar21Store(defaults: defaults).isPinned(Sidebar21Pages.screensID))
    }

    func testThePageOpensAndTheOldSimulatorsIdIsLeftAlone() {
        XCTAssertTrue(SHELLRoutes.owns(Sidebar21Pages.screensID))
        XCTAssertNotNil(SHELLRoutes.detail(kind: "panel", id: Sidebar21Pages.screensID))
        XCTAssertFalse(SHELLRoutes.owns("simulators"))
    }

    func testTheListIsReadOnceOnOpenAndOnceForEachMessage() async {
        let calls = Calls(), model = model(calls)
        calls.devices = [row("ios:A", on: true), row("ios:B", on: false)]
        await model.changed()
        XCTAssertEqual(calls.channels, [], "the page is not open: nothing is read")
        XCTAssertTrue(model.macHasDevices)
        await model.opened()
        XCTAssertEqual(calls.channels, ["devices:list"])
        XCTAssertEqual(model.running.map(\.id), ["ios:A"]); XCTAssertEqual(model.everything.others.map(\.id), ["ios:B"])
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.channels.count, 1, "no loop")
        await model.changed()
        XCTAssertEqual(calls.channels.count, 2)
        model.left(); await model.changed()
        XCTAssertEqual(calls.channels.count, 2)
    }

    func testAMacWithoutDevicesHasNoPage() async {
        let model = model(Calls(), has: false)
        await model.lookForDevices()
        XCTAssertFalse(model.macHasDevices)
        XCTAssertFalse(Sidebar21Pages.catalogue(nil, cloud: false, screens: model.macHasDevices).contains { $0.id == Sidebar21Pages.screensID })
    }

    func testAStartedPhoneAppearsByItselfAndARefusalIsSaid() async throws {
        let calls = Calls(), model = model(calls)
        calls.devices = [row("ios:B", on: false)]
        await model.opened()
        let entry = try XCTUnwrap(model.everything.others.first)
        await model.startDevice(entry)
        XCTAssertEqual(calls.channels, ["devices:list", "devices:boot"], "no reading of its own")
        XCTAssertEqual(model.running.map(\.id), ["ios:B"], "its place is there while it starts"); XCTAssertTrue(model.everything.others.isEmpty)
        calls.devices = [row("ios:B", on: true)]
        await model.changed()
        XCTAssertTrue(model.working.isEmpty); XCTAssertEqual(model.running.map(\.available), [true])
        calls.refuse = "It is busy."
        await model.shutDown(try XCTUnwrap(model.running.first))
        XCTAssertEqual(model.problem, "It is busy."); XCTAssertTrue(model.working.isEmpty)
        calls.refuse = ""
        await model.shutDown(try XCTUnwrap(model.running.first))
        XCTAssertEqual(model.working["ios:B"], .shuttingDown)
        calls.devices = [row("ios:B", on: false)]
        await model.changed()
        XCTAssertTrue(model.running.isEmpty && model.working.isEmpty)
    }

    /// The real board in a window nobody sees; `opened` is every device a picture was asked for.
    private func board(_ model: NativeScreensModel, _ opened: @escaping (String, Bool) -> Void) -> NSWindow {
        model.phone = { entry, large in
            let phone = NativeSimulatorModel(watchOnly: !large, inPage: large)
            phone.appInvoke = { channel, args in
                if channel == "devices:open" { opened(args.first as? String ?? "", large) }
                throw NSError(domain: "test", code: 1)
            }
            return phone
        }
        let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 1200, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: NativeScreensBoard(model: model).frame(width: 1200, height: 800))
        return window
    }
    private func settle() async { for _ in 0..<12 { try? await Task.sleep(for: .milliseconds(40)) } }

    func testOnlyTheDeviceOnTheCanvasIsStreamedAndTheGridOnlyWhileItIsShown() async {
        let calls = Calls(), model = model(calls)
        calls.devices = [row("ios:A", on: true), row("ios:B", on: true), row("ios:C", on: false)]
        await model.opened()
        var opened: Set<String> = [], small: Set<String> = []
        let window = board(model) { id, large in if large { opened.insert(id) } else { small.insert(id) } }
        window.contentView?.layoutSubtreeIfNeeded(); await settle()
        XCTAssertEqual(opened, ["ios:A"]); XCTAssertEqual(small, [])
        opened = []; model.choose("ios:B"); await settle()
        XCTAssertEqual(opened, ["ios:B"]); XCTAssertEqual(small, [])
        opened = []; model.showsGrid = true; await settle()
        XCTAssertEqual(small, ["ios:A", "ios:B"]); XCTAssertEqual(opened, [])
        window.contentView = nil; window.close()
    }

    func testAnOffDeviceWaitsForStartAndStartsNothingByItself() async throws {
        let calls = Calls(), model = model(calls)
        calls.devices = [row("ios:A", on: true), row("ios:C", on: false)]
        await model.opened()
        model.choose("ios:C")
        XCTAssertEqual(model.selected?.id, "ios:C"); XCTAssertEqual(model.selected?.canBoot, true)
        var opened: [String] = []
        let window = board(model) { id, _ in opened.append(id) }
        window.contentView?.layoutSubtreeIfNeeded(); await settle()
        XCTAssertEqual(opened, [], "no picture of a device that is off")
        XCTAssertEqual(Set(calls.channels), ["devices:list", "devices:about"], "only what it is was read")
        XCTAssertTrue(model.working.isEmpty)
        await model.startDevice(try XCTUnwrap(model.selected))
        XCTAssertEqual(model.working["ios:C"], .starting); XCTAssertEqual(model.selected?.id, "ios:C", "it stays on the canvas")
        window.contentView = nil; window.close()
    }

    func testASettingIsShownAtOnceAndThenReadFromTheDevice() async {
        var sent: [[String: String]] = [], look = "light"
        let model = NativeScreensModel(invoke: { channel, args in
            if channel == "devices:set", let asked = args[1] as? [String: String] { sent.append(asked); throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "It said no."]) }
            return ["appearance": look] as [String: Any]
        }, ready: { true }, look: { true })
        let facts = NativeScreensFacts(id: "ios:A", model: model)
        await facts.read(.settings)
        XCTAssertEqual(facts.settings.rows, [.appearance])
        await facts.set(.appearance, "dark")
        XCTAssertEqual(sent, [["appearance": "dark"]])
        XCTAssertEqual(facts.settings.appearance, "light", "refused: the row says what the device says"); XCTAssertFalse(model.problem.isEmpty)
        look = "dark"; await facts.set(.appearance, "dark")
        XCTAssertEqual(facts.settings.appearance, "dark")
    }

    func testTheRightPartIsRemembered() throws {
        let suite = "NativeScreensPageTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        func fresh() -> NativeScreensModel { .init(invoke: { _, _ in NSNull() }, ready: { true }, look: { true }, defaults: defaults) }
        XCTAssertTrue(fresh().showsSide); XCTAssertEqual(fresh().side, .settings)
        let model = fresh(); model.showsSide = false; model.side = .apps
        XCTAssertFalse(fresh().showsSide); XCTAssertEqual(fresh().side, .apps)
    }

    func testAMessageAboutAUseReadsNoList() async {
        let calls = Calls(), model = model(calls)
        await model.opened()
        model.received("devices:used", ["ios:A", ["who": "agent", "name": "Claude", "words": "tapped “Sign in”", "at": 1_000.0] as [String: Any]])
        XCTAssertEqual(model.uses.current("ios:A").map(model.line), "Claude · tapped “Sign in”")
        model.received("devices:used", ["ios:A", NSNull()])
        XCTAssertNil(model.uses.current("ios:A"))
        XCTAssertEqual(calls.channels.count, 1)
    }

    /// SwiftUI lets go of a tile's model right after it disappears: its picture must still be turned off.
    func testLeavingEndsThePictureEvenWhenTheModelIsGone() async throws {
        final class Watches { var sent: [(on: Bool?, token: String?)] = [] }
        let watches = Watches(), ended = expectation(description: "the off was sent")
        weak var gone: NativeSimulatorModel?
        do {
            let tile = NativeSimulatorModel(watchOnly: true)
            tile.appInvoke = { channel, args in
                // A phone on a cable: no direct picture, so no helper process starts here.
                if channel == "devices:open" { return ["id": "ios:A", "name": "A", "platform": "ios", "kind": "physical"] as [String: Any] }
                if channel == "devices:watch" {
                    watches.sent.append((args[1] as? Bool, args.count > 2 ? args[2] as? String : nil))
                    if args[1] as? Bool == false { ended.fulfill() }
                }
                return NSNull()
            }
            tile.appear()
            await tile.open("ios:A")
            for _ in 0..<200 where watches.sent.isEmpty { await Task.yield() }
            XCTAssertEqual(watches.sent.map(\.on), [true])
            tile.disappear()
            gone = tile
        }
        XCTAssertNil(gone, "nothing holds the model any more")
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(watches.sent.map(\.on), [true, false], "exactly one off")
        XCTAssertNotNil(watches.sent.last?.token)
        XCTAssertEqual(watches.sent.first?.token, watches.sent.last?.token, "its own token")
    }

    /// The large phone in the page takes his hand, reads no list, and is no phone "he has open" for an agent.
    func testTheLargePhoneTakesHisHandAndClaimsNothing() {
        let large = NativeSimulatorModel(inPage: true)
        large.installScreensRenderFixture(.init(id: "ios:A", name: "A"))
        XCTAssertFalse(large.watchOnly); XCTAssertNil(large.openDevice)
        XCTAssertFalse(DeviceDirectInputs.hisViews.contains(large))
        XCTAssertFalse(large.readsListItself)
    }

    /// An app that opens is white for a moment: the last picture lies over it, four seconds at most.
    func testAWhiteScreenKeepsTheLastPictureForAMoment() async throws {
        func sheet(_ value: UInt8) -> ScreenSignature {
            .init(columns: ScreenSignature.columns, rows: ScreenSignature.rows,
                  samples: .init(repeating: value, count: ScreenSignature.columns * ScreenSignature.rows))
        }
        let still = NativeScreensStill(most: .milliseconds(80))
        still.saw(sheet(40)) {}
        XCTAssertFalse(still.covers)
        still.saw(sheet(255)) {}
        XCTAssertTrue(still.covers)
        still.saw(sheet(40)) {}
        XCTAssertFalse(still.covers, "the app has drawn")
        still.saw(sheet(255)) {}
        for _ in 0..<100 where still.covers { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(still.covers, "really white: shown as it is")
        still.saw(sheet(255)) {}
        XCTAssertFalse(still.covers)
    }

    func testPicturesGoWithTheirDevice() async {
        let calls = Calls(), model = model(calls)
        calls.devices = [row("ios:A", on: true)]
        await model.opened()
        let space = CGColorSpaceCreateDeviceRGB()
        let picture = CGContext(data: nil, width: 40, height: 80, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        model.keep(picture, of: "ios:A")
        XCTAssertNotNil(model.pictures["ios:A"])
        calls.devices = [row("ios:A", on: false)]
        await model.changed()
        XCTAssertTrue(model.pictures.isEmpty && model.running.isEmpty)
    }

    /// 27 Dec: five clicks on the X of a phone's own window did nothing.
    func testTheFloatingWindowsXCloses() async {
        let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 200, height: 400), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NativeDeviceFloatingWindow.Host(model: NativeSimulatorModel(watchOnly: true), returns: false)
        let closed = expectation(forNotification: NSWindow.willCloseNotification, object: window)
        window.contentView?.addSubview(host)
        host.closeWindow()
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertNil(host.moveBack); XCTAssertFalse(host.returns)
        host.removeFromSuperview()
    }

    func testAWatchOnlyPictureReadsNoListAndTakesNoTouch() {
        let tile = NativeSimulatorModel(watchOnly: true), panel = NativeSimulatorModel(deviceRail: true)
        tile.appear(); panel.appear()
        XCTAssertFalse(tile.readsListItself, "no list loop on the Screens page")
        XCTAssertTrue(panel.readsListItself, "everywhere else as before")
        tile.disappear(); panel.disappear()
        XCTAssertFalse(panel.readsListItself)
        let view = DeviceScreenNSView(frame: .init(x: 0, y: 0, width: 100, height: 200))
        XCTAssertTrue(view.acceptsFirstResponder)
        view.watchOnly = true
        XCTAssertFalse(view.acceptsFirstResponder); XCTAssertNil(view.hitTest(.init(x: 50, y: 50)))
        XCTAssertFalse(tile.pinch(phase: "down", first: .zero, second: .zero))
    }
}
