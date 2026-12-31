import AppKit
import Observation
import SwiftUI
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The side panel's show/hide for a command: ContentView owns the panel, follows `asked` and says whether it is hidden.
@MainActor @Observable
final class NativeSidePanelSwitch {
    static let shared = NativeSidePanelSwitch()
    private(set) var asked = 0
    var hidden: Bool?
    var menuTitle: String { hidden == false ? "Hide Sidebar" : "Show Sidebar" }
    func toggle() { asked += 1 }
}

struct NativeSidePanelFollower: ViewModifier {
    @Binding var visibility: NavigationSplitViewVisibility
    let detailMinX: CGFloat
    private var hidden: Bool { NativeCloudStatusShort.panelHidden(visibility, detailMinX: detailMinX) }
    func body(content: Content) -> some View {
        content
            .onChange(of: hidden, initial: true) { _, now in NativeSidePanelSwitch.shared.hidden = now }
            .onChange(of: NativeSidePanelSwitch.shared.asked) { visibility = hidden ? .all : .detailOnly }
    }
}

/// Runs `NativeWindowCommand` on the native window and answers from what the window shows afterwards, never from the
/// command having been sent. Used by `ui.do` and by the menu bar's own items for the same commands.
@MainActor
enum NativeWindowCommands {
    /// What a person can see of the window. Names, status and content are left out: they change by themselves.
    struct Look: Equatable {
        // One line each: in one declaration with optional ones the compiler leaves a property without a value.
        let screen: String?
        let tabs: [String]
        let split: Bool
        let swarm: Bool
        let panes: PaneNode?
        let pane: String?
        let panelHidden: Bool?
        let windows: [String]
        let dialog: Bool
        let settings: String?
        let zoom: Double?
    }
    static func look() -> Look {
        let app = AppModel.shared, layout = app.tabs?.layout
        return Look(screen: app.currentScreen.map { $0.kind + "/" + $0.id }, tabs: app.stripTabs?.tabs.map(\.id) ?? [],
                    split: layout?.splitting == true, swarm: layout?.swarm == true, panes: layout?.root, pane: layout?.focusedPaneId,
                    panelHidden: NativeSidePanelSwitch.shared.hidden,
                    windows: NSApp.windows.filter(\.isVisible).map { "\($0.windowNumber) \(NSStringFromRect($0.frame))" }.sorted(),
                    dialog: app.pageModalOpen, settings: settingsShown ? app.settingsSelection ?? "" : nil,
                    zoom: AppCommandRunner.shownZoom(model: app))
    }
    static var settingsShown: Bool {
        NSApp.windows.contains { $0.isVisible && $0.identifier?.rawValue.hasPrefix(SettingsWindow.sceneID) == true }
    }
    /// True as soon as `there` holds; false when it does not within 1.5 seconds.
    static func settled(_ there: () -> Bool) async -> Bool {
        for _ in 0..<15 {
            if there() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return there()
    }

    nonisolated static func done(_ words: String) -> NativeRPCValue { .object([.init("ok", .bool(true)), .init("did", .string(words))]) }
    nonisolated static func refused(_ why: String) -> NativeRPCValue { .object([.init("ok", .bool(false)), .init("why", .string(why))]) }
    /// The command was taken, and nothing in the window shows it.
    nonisolated static func unseen(_ words: String) -> NativeRPCValue { done(words).setting("seen", .bool(false)) }

    /// `thisComputerOnly`: asked by a key limited to folders; sessions of other computers are passed over and never named.
    static func run(_ command: NativeWindowCommand, thisComputerOnly: Bool = false) async -> NativeRPCValue {
        let app = AppModel.shared
        switch command {
        case .page(let page): return await open(page: page)
        case .hoot:
            app.select("hoot") // window-tool-ok: an explicit window tool (its job is moving the view when asked)
            let window = ScreenRef(kind: .panel, id: "hoot", isHoot: true)
            return await settled { app.currentScreen?.kind == "hoot" || NativePageWindows.shared.contains(window) }
                ? done("opened Hoot") : refused("Hoot could not be opened in this window.")
        case .session:
            guard let id = frontSession(thisComputerOnly) else { return refused("There is no open session to show.") }
            return await focus(id)
        case .step(let by):
            let tabs = app.stripTabs?.tabs ?? []
            guard let at = NativeWindowCommand.step(by, in: tabs.map(\.id), active: tabs.firstIndex(where: \.active), thisComputerOnly: thisComputerOnly) else {
                return refused("There is no other tab to go to.")
            }
            let next = tabs[at]
            app.selectTab(next.id) // window-tool-ok: an explicit window tool (its job is moving the view when asked)
            return await settled { app.currentScreen?.id == next.id || next.isHoot && app.currentScreen?.kind == "hoot" } ? done("brought \(next.title) to the front") : refused("\(next.title) could not be brought to the front.")
        case .everySession: return await everySession(thisComputerOnly)
        case .sidePanel:
            let panel = NativeSidePanelSwitch.shared
            guard let before = panel.hidden else { return refused("The main window is not open.") }
            panel.toggle()
            return await settled { panel.hidden == !before } ? done(before ? "showed the side panel" : "hid the side panel") : refused("The side panel did not change.")
        case .pane(let id):
            guard id == "pane.split" || app.splitTakesBrowsers else { return refused("The window is not split.") }
            let before = look()
            guard app.runPaneCommand(id) else { return refused("That pane is not available.") }
            let changed = await settled { let now = look(); return now.panes != before.panes || now.pane != before.pane || now.split != before.split }
            return changed ? done("ran \(id)") : refused(id.hasPrefix("pane.focus") ? "There is no pane on that side." : "The split did not change.")
        case .browserTab:
            let before = Set(app.stripBrowserTabs.map(\.id))
            app.newBrowserTab()
            return await settled { !Set(app.stripBrowserTabs.map(\.id)).subtracting(before).isEmpty } ? done("opened a browser tab") : refused("A browser tab could not be opened.")
        }
    }

    static func focus(_ id: String) async -> NativeRPCValue {
        let app = AppModel.shared
        guard let title = app.tabs?.tabs.first(where: { $0.id == id && $0.kind == "session" })?.title
                ?? app.sidebar?.allItems.first(where: { $0.id == id && $0.kind == .session })?.title else {
            return refused("This window has no session \(id).")
        }
        let outcome = await app.runButtonForTool(.select(id)).value // window-tool-ok: an explicit window tool (its job is moving the view when asked)
        guard outcome.succeeded else { return refused(outcome.message) }
        return await settled { app.currentScreen?.id == id } ? done("brought \(title) to the front") : refused("\(title) could not be brought to the front.")
    }

    private static func open(page asked: String) async -> NativeRPCValue {
        let app = AppModel.shared
        let page = asked == SHELLRoutes.retiredOverview ? SHELLRoutes.overviewStandIn() : asked
        let more = Sidebar21Pages.standard.first { $0.id == page }
        let name = more?.title ?? app.sidebar?.item(id: page)?.title ?? (page == asked ? page : "the project's page")
        guard more == nil || Sidebar21MCP.pages().contains(where: { $0.id == page }),
              AppModel.nativeOnly(page) || page == SHELLRoutes.devices || app.sidebar?.item(id: page) != nil else {
            return refused("\(name) is not available in this window.")
        }
        app.select(page) // window-tool-ok: an explicit window tool (its job is moving the view when asked)
        // Devices is a page of Settings.
        if page == SHELLRoutes.devices { return await settings("opened \(name)", section: NativeSettingsNavigation.devicesID) }
        let window = NativePageWindows.page(kind: "panel", id: page)
        return await settled { app.currentScreen?.id == page || window.map(NativePageWindows.shared.contains) == true }
            ? done("opened \(name)") : refused("\(name) could not be opened in this window.")
    }
    /// Settings waits for the person when nobody is using the app (NativeFront.whenPersonActs): then it is not open yet.
    static func settings(_ words: String, section: String?) async -> NativeRPCValue {
        if await settled({ settingsShown && (section == nil || AppModel.shared.settingsSelection == section) }) { return done(words) }
        return unseen(settingsShown ? "Settings is open, but not at the page that was asked for."
            : "Settings is not on the screen yet: nobody is using Terminal Deck now. It opens there when somebody next does.")
    }

    private static func frontSession(_ thisComputerOnly: Bool) -> String? {
        func may(_ id: String) -> Bool { !thisComputerOnly || !NativeWindowCommand.onAnotherComputer(id) }
        let app = AppModel.shared, tabs = app.stripTabs?.tabs.filter { $0.kind == "session" && may($0.id) } ?? []
        return tabs.first(where: \.active)?.id ?? tabs.first?.id ?? app.visibleSidebar.flatMap { SIDEBARLayout.running($0).first { may($0.id) }?.id }
    }
    private static func everySession(_ thisComputerOnly: Bool) async -> NativeRPCValue {
        let app = AppModel.shared
        func shown() -> Bool { app.tabs?.layout?.swarm == true && app.currentScreen.map { NativeLayoutScreen.wants(kind: $0.kind, id: $0.id) } == true }
        let was = shown()
        if !was, app.currentScreen?.kind != "session" {
            guard let id = frontSession(thisComputerOnly) else { return refused("There is no open session to show.") }
            let front = await focus(id)
            guard front["ok"].bool == true else { return front }
        }
        let outcome = await app.runButtonForTool(was ? .setMode("terminal") : .showSessions).value
        guard outcome.succeeded else { return refused(outcome.message) }
        return await settled { shown() != was } ? done(was ? "went back to one session" : "showed every session at once") : refused("The window did not change.")
    }
}
