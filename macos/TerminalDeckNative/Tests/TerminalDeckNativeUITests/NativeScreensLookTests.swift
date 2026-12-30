#if DEBUG
import AppKit
import SwiftUI
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// The Screens page and the sheet of one AI app's key, drawn offscreen to be looked at. No device, engine or window.
/// TD_SCREENS_LOOK=<folder of pictures to write> TD_SCREENS_PICTURES=<iphone.png:iphone2.png:android.png>
@MainActor final class NativeScreensLookTests: XCTestCase {
    private var out: URL!
    private var shots: [CGImage] = []

    override func setUp() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["TD_SCREENS_LOOK"], let files = environment["TD_SCREENS_PICTURES"] else {
            throw XCTSkip("Only for a look: TD_SCREENS_LOOK and TD_SCREENS_PICTURES.")
        }
        out = URL(fileURLWithPath: folder)
        shots = files.split(separator: ":").compactMap { NSImage(contentsOfFile: String($0))?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        XCTAssertEqual(shots.count, 3)
    }

    private func draw<V: View>(_ name: String, _ size: CGSize = .init(width: 1640, height: 936), _ view: () -> V) throws {
        for dark in [false, true] {
            let host = NSHostingView(rootView: view().environment(\.colorScheme, dark ? .dark : .light).environment(\.controlActiveState, .key).environment(\.agkitOffscreenSolid, true)
                .frame(width: size.width, height: size.height).background(DeckTokens.page))
            let panel = NativePassiveChatPanel(contentRect: .init(x: -30000, y: -30000, width: size.width, height: size.height),
                                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.prepareForPassiveCapture()
            panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            panel.contentView = host
            defer { panel.contentView = nil; panel.close() }
            for _ in 0..<5 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.effectiveAppearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
            XCTAssertFalse(panel.isVisible)
        }
    }

    private func row(_ id: String, _ name: String, _ platform: String = "ios", on: Bool = true, state: String? = nil) -> [String: Any] {
        ["id": id, "platform": platform, "kind": platform == "ios" ? "simulator" : "emulator", "state": state ?? (on ? "ready" : "shutdown"),
         "available": on, "name": name, "runtime": platform == "ios" ? (name.contains("Watch") ? "watchOS 27.0" : "iOS 27.0") : "Android 16", "canBoot": !on, "canShutDown": on]
    }
    private func model(_ rows: [[String: Any]], others: Bool = true, pictures: [String: CGImage], used: [(String, String, String, Bool)] = []) async -> NativeScreensModel {
        let all = rows + (others ? [row("ios:O1", "iPad Pro 13-inch (M5)", on: false), row("ios:O2", "iPhone 17e", on: false), row("ios:O3", "iPhone Air", on: false),
                                    row("avd:O4", "Pixel 9", "android", on: false), row("ios:O5", "Apple Watch Series 11", on: false)] : [])
        let suite = "NativeScreensLookTests." + UUID().uuidString
        let model = NativeScreensModel(invoke: { channel, args in
            let droid = (args.first as? String)?.hasPrefix("a") == true
            switch channel {
            case "devices:settings":
                let size: [String: Any] = droid ? ["value": "1.0", "steps": ["0.85", "1.0", "1.15", "1.3", "1.5", "1.8", "2.0"]]
                    : ["value": "4", "steps": (1...12).map(String.init)]
                return droid ? ["appearance": "light", "textSize": size] as [String: Any] : ["appearance": "dark", "textSize": size, "language": "en-US"] as [String: Any]
            case "devices:apps":
                return [["app": "ae.island.app", "name": "Island", "version": "4.2"], ["app": "dev.terminaldeck.phone", "name": "Terminal Deck", "version": "0.23.7"],
                        ["app": "com.example.notes", "name": "Notes Sample", "version": "1.0"]] as [[String: Any]]
            case "devices:about":
                let id = args.first as? String ?? "", name = all.first { $0["id"] as? String == id }?["name"] as? String ?? ""
                return ["model": name.contains("iPad") ? "iPad mini (A17 Pro)" : name, "screen": droid ? "1280 × 2856" : name.contains("iPad") ? "1488 × 2266" : name.contains("Max") ? "1320 × 2868" : "1206 × 2622"] as [String: Any]
            default: return ["available": true, "devices": all] as [String: Any]
            }
        }, ready: { true }, look: { true }, defaults: UserDefaults(suiteName: suite)!)
        model.phone = { entry, large in
            let phone = NativeSimulatorModel(watchOnly: !large, inPage: large)
            var details = NativeScreensGuess.details(entry)
            details.buttons = entry.platform == "ios" ? ["home", "lock", "volume-up", "volume-down", "action"] : ["back", "home", "overview", "lock", "volume-up", "volume-down"]
            details.canRotate = true
            let points = NativeScreensGuess.points(entry)
            details.pointWidth = points.width; details.pointHeight = points.height
            if entry.available { phone.installScreensRenderFixture(details) }
            return phone
        }
        await model.opened()
        for (id, picture) in pictures { model.keep(picture, of: id) }
        for (id, who, words, tapped) in used {
            var step: [String: Any] = ["who": who, "name": who == "agent" ? "Claude" : "Hoot", "words": words, "at": Date().addingTimeInterval(tapped ? 0.5 : -60).timeIntervalSince1970 * 1000]
            if tapped { step["from"] = ["x": 0.5, "y": 0.46] }
            model.received("devices:used", [id, step])
        }
        return model
    }

    /// The page where it stands in the app: our side panel at its left, the strip of tabs over it.
    private func window(_ width: CGFloat, _ model: NativeScreensModel) -> some View {
        let defaults = UserDefaults(suiteName: "NativeScreensLookTests.pins")!
        defaults.removePersistentDomain(forName: "NativeScreensLookTests.pins")
        let pins = Sidebar21Store(defaults: defaults)
        pins.initialize(existingUser: false, pages: Sidebar21Pages.standard); pins.addCloudOnce(); pins.addScreensOnce()
        let one = SidebarItem(id: "one", title: "Desk App", kind: .session, status: "idle"), two = SidebarItem(id: "two", title: "Island", kind: .session, status: "idle")
        let state = SidebarState(groups: [], projects: [.init(id: "/scratch/a", title: "Desk App", expanded: false, sessions: [one, two])], selectedId: Sidebar21Pages.screensID)
        let store = SIDEBARProjectStore()
        store.projects = [.init(id: "a", name: "Desk App", folders: ["/scratch/a"], colour: "blue"), .init(id: "b", name: "CRM", folders: ["/scratch/b"], colour: "purple")]
        let tabs = TabsState(tabs: [.init(id: "one", title: "Desk App", kind: "session", closable: true), .init(id: "two", title: "Island", kind: "session", closable: true)], canNewTerminal: true, canNewBrowser: true)
        return HStack(spacing: 0) {
            SIDEBARPanel(state: state, selected: state.selectedId, store: store, choose: { _ in }, openProject: {}, newSession: { _ in }, closeProject: { _ in }, openWindow: { _ in },
                         rename: { _ in }, close: { _ in }, stop: { _ in }, pagePins: pins) {
                HStack { Label("Settings", systemImage: "gearshape"); Spacer() }.font(.system(size: 13)).foregroundStyle(.secondary)
            } hostFailure: { EmptyView() }
                .padding(.top, 40).frame(width: 264).background(DeckSidebarMaterial())
            VStack(spacing: 0) {
                TabStrip(state: tabs, width: width - 264, anchor: StripAnchorBox(), select: { _ in }, close: { _ in }, newTerminal: {}, newBrowser: {}, openInNewWindow: { _ in }, details: false)
                    .frame(width: width - 264, height: 40).background(DeckSidebarMaterial())
                NativeScreensBoard(model: model)
            }
        }
    }

    func testTheScreensPage() async throws {
        _ = await NativeScreensModel.shared.lookForDevices() // the side panel's own row
        let a = row("ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22", "iPhone 17 Pro"), b = row("ios:5C1D90E2-77B4-4E0F-9A53-0B6F2D81C7A9", "iPhone 17 Pro Max"), c = row("android:emulator-5554", "Pixel 9 Pro", "android")
        let pictures = ["ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22": shots[0], "ios:5C1D90E2-77B4-4E0F-9A53-0B6F2D81C7A9": shots[1], "android:emulator-5554": shots[2]]
        func size(_ width: CGFloat) -> CGSize { .init(width: width, height: width >= 1280 ? 900 : 700) }

        let one = await model([a], pictures: pictures)
        for width in [1000, 1280, 1600] as [CGFloat] { try draw("1-one-running-\(Int(width))", size(width)) { window(width, one) } }
        let off = await model([a, b, row("ios:E7F2B1C4-19D8-4C66-8E2A-6D3A94B05F1E", "iPad mini (A17 Pro)", on: false)], others: false, pictures: pictures)
        off.choose("ios:E7F2B1C4-19D8-4C66-8E2A-6D3A94B05F1E")
        for width in [1000, 1600] as [CGFloat] { try draw("2-off-start-\(Int(width))", size(width)) { window(width, off) } }
        let starting = await model([a, row("ios:E7F2B1C4-19D8-4C66-8E2A-6D3A94B05F1E", "iPhone 17e", on: false, state: "booting")], pictures: pictures)
        starting.choose("ios:E7F2B1C4-19D8-4C66-8E2A-6D3A94B05F1E")
        try draw("2b-starting-1280", size(1280)) { window(1280, starting) }
        let driven = await model([a, c], pictures: pictures, used: [("ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22", "agent", "opened Settings", false), ("android:emulator-5554", "hoot", "typed 12 characters", false)])
        for width in [1280, 1600] as [CGFloat] { try draw("3-ai-driving-\(Int(width))", size(width)) { window(width, driven) } }
        driven.choose("android:emulator-5554")
        try draw("3b-android-1280", size(1280)) { window(1280, driven) }
        one.side = .apps
        try draw("4-apps-1280", size(1280)) { window(1280, one) }
        one.side = .info
        try draw("5-info-1280", size(1280)) { window(1280, one) }
        let phone = await model([c], pictures: pictures); phone.side = .info
        try draw("5b-info-android-1280", size(1280)) { window(1280, phone) }
        one.side = .settings; one.asksForSide = true
        try draw("6-settings-asked-1000", size(1000)) { window(1000, one) }
        one.asksForSide = false; one.showsSide = false
        try draw("6b-settings-hidden-1280", size(1280)) { window(1280, one) }
        let grid = await model([a, b, c], pictures: pictures, used: [("ios:AE0835B7-3AC6-467D-AB49-EF48CE064D22", "agent", "tapped “General”", false)])
        grid.showsGrid = true
        for width in [1000, 1280, 1600] as [CGFloat] { try draw("7-grid-\(Int(width))", size(width)) { window(width, grid) } }
        let none = await model([], others: false, pictures: [:])
        try draw("8-nothing-1280", size(1280)) { window(1280, none) }
        let narrow = await model([a], pictures: pictures)
        try draw("9-list-folded-820", .init(width: 820, height: 640)) { window(820, narrow) }
    }

    func testTheSidePanelsDot() throws {
        func line(_ symbol: String, _ name: String, on: Bool = false, dot: Bool = false, needs: Bool = false) -> some View {
            HStack(spacing: 8) {
                Image(systemName: symbol).foregroundStyle(on ? Color.white : Color.secondary).frame(width: 18)
                Text(name).foregroundStyle(on ? Color.white : Color.primary)
                Spacer(minLength: 0)
                if dot { NativeScreensDot(onAccent: on) }
            }
            .padding(.horizontal, 8).frame(height: 32).background(on ? Color.accentColor : .clear, in: .rect(cornerRadius: 8))
            .overlay(alignment: .trailing) { if needs { SIDEBARNeedsYouDot(needsYou: true).frame(width: 22, height: 22).padding(.trailing, 6) } }
        }
        try draw("9-side-panel-dot", .init(width: 280, height: 200)) {
            VStack(spacing: 0) {
                line("cloud", "Cloud"); line("iphone", "Screens", dot: true); line("iphone", "Screens", on: true, dot: true)
                line("iphone", "Screens"); line("terminal", "Desk App", needs: true)
            }.padding(12).background(DeckTokens.frame)
        }
    }

    func testTheKeySheet() throws {
        let raw = """
        {"on":true,"keys":[{"id":"k1","name":"Claude","level":"full","tasks":true,"compact":false,"createdAt":1,"notify":{"mode":"when-asked"}}],"folders":["/tmp/a"]}
        """
        let state = try XCTUnwrap(AiAppsState.from(CodingAIJSON.parse(raw)))
        let key = try XCTUnwrap(state.keys.first)
        XCTAssertTrue(key.offersEverythingHootCan)
        let model = AiAppsSettingsModel(); model.state = state
        try draw("B-key-sheet", .init(width: 560, height: 520)) { NativeAIKeySettingsEditor(key: key, state: state, model: model, done: {}) }
    }
}
#endif
