import AppKit
import Observation
import SwiftUI
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckNative

/// 31 Dec 2026: the Agents page in card view showed 1 of 22 agents, its list view all 22. Every card
/// is a NativeSessionButton, which carried its screen's owner id on its outside: one identity for all
/// cards, and a lazy grid lays out one view per identity. These tests mount the real card view inside a
/// session scope (as the main window does) and count the cards a person can press.
/// Offscreen windows and fixture data only: no engine, no app data, no activation.
@MainActor final class AgentCardsAllShownTests: XCTestCase {
    private struct Page: View {
        let width: CGFloat
        var body: some View {
            ScrollView {
                AGFRAMEAllAgentsContent(projectID: nil, live: false, onImport: {}, focusSearch: .constant(false))
            }
            .nativeSessionInputScope(ownerID: "agents-cards-fixture")
            .environment(\.nativeScreenActive, true)
            .frame(width: width, height: 3000)
        }
    }

    func testCardViewLaysOutEveryAgentInNarrowAndWideWindows() throws {
        let store = AGTAgentsStore.shared, labels = NativePROJLabels.shared, defaults = UserDefaults.standard
        let saved = (store.fixture, store.live, store.liveLoaded, store.layout, labels.projects)
        let keys = ["AGFRAME.search21", "AGFRAME.filter21"]
        let choices = keys.map { defaults.object(forKey: $0) }
        defer {
            store.fixture = saved.0; store.live = saved.1; store.liveLoaded = saved.2; store.layout = saved.3
            labels.projects = saved.4
            for (key, value) in zip(keys, choices) { defaults.set(value, forKey: key) }
        }
        for key in keys { defaults.removeObject(forKey: key) }
        labels.projects = PROJProjects.defaults
        store.live = []; store.liveLoaded = true; store.layout = .cards

        for count in [22, 1, 0] {
            let names = (0..<count).map { "seat-\($0)-end" }
            store.fixture = TasksState(agents: names.map {
                AgentProfile(id: $0, name: $0, role: "Fixture", provider: "claude", model: "Opus", status: .active, projectID: "crm")
            })
            XCTAssertEqual(store.scopedAgents(projectID: nil).count, count, "The fixture itself")
            for width: CGFloat in [700, 1440] {   // two columns and four
                let host = NSHostingView(rootView: Page(width: width))
                let window = self.window(host, size: NSSize(width: width, height: 3000))
                defer { window.contentView = nil; window.close() }
                let shown = labelsShown(in: host)
                let cards = names.filter { name in shown.contains { $0.hasPrefix(name + ", ") } }
                XCTAssertEqual(cards, names, "\(count) agents in a window \(Int(width)) wide")
            }
        }
    }

    /// The shared cause: session buttons that are the direct children of a lazy container.
    func testSessionButtonsInALazyStackAreAllShownWithAndWithoutAScope() {
        for scoped in [true, false] {
            let stack = ScrollView {
                LazyVStack { ForEach(0..<12, id: \.self) { row in NativeSessionButton("Row \(row) end") {} } }
            }.frame(width: 400, height: 900)
            let root = scoped ? AnyView(stack.nativeSessionInputScope(ownerID: "lazy-fixture")) : AnyView(stack)
            let host = NSHostingView(rootView: root.environment(\.nativeScreenActive, true))
            let window = self.window(host, size: NSSize(width: 400, height: 900))
            defer { window.contentView = nil; window.close() }
            let shown = labelsShown(in: host)
            XCTAssertEqual((0..<12).filter { shown.contains("Row \($0) end") }, Array(0..<12), "scope: \(scoped)")
        }
    }

    @Observable final class Owner { var id = "a"; var ran: [String] = [] }
    private struct OwnedButton: View {
        let owner: Owner
        var body: some View {
            let id = owner.id
            NativeSessionButton("Run owned") { owner.ran.append(id) }
                .frame(width: 300, height: 100)
                .nativeSessionInputScope(ownerID: id)
                .environment(\.nativeScreenActive, true)
        }
    }

    /// Without the outside id the same button serves the next owner: it must work for that one only.
    func testAButtonKeptAcrossAnOwnerChangeRunsForTheNewOwnerOnly() throws {
        let owner = Owner()
        let host = NSHostingView(rootView: OwnedButton(owner: owner))
        let window = self.window(host, size: NSSize(width: 300, height: 100))
        defer { window.contentView = nil; window.close() }
        try press("Run owned", in: host)
        XCTAssertEqual(owner.ran, ["a"])
        owner.id = "b"
        settle(host)
        try press("Run owned", in: host)
        XCTAssertEqual(owner.ran, ["a", "b"])
    }

    // MARK: harness (as ComposerMenuAndPanel1112bTests: the rendered accessibility tree)

    private func window(_ content: NSView, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -32000, y: -32000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
        NSApplication.shared.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        settle(content)
        return window
    }
    private func settle(_ view: NSView) {
        for _ in 0..<8 { view.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
    }
    private func property(_ object: NSObject, _ name: String) -> AnyObject? {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector), let implementation = object.method(for: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> AnyObject?
        return unsafeBitCast(implementation, to: Getter.self)(object, selector)
    }
    private func nodes(_ root: NSObject) -> [NSObject] {
        var seen = Set<ObjectIdentifier>()
        func walk(_ object: NSObject) -> [NSObject] {
            guard seen.insert(ObjectIdentifier(object)).inserted else { return [] }
            let children = (property(object, "accessibilityChildren") as? [NSObject] ?? []) + ((object as? NSView)?.subviews ?? [])
            return [object] + children.flatMap(walk)
        }
        return walk(root)
    }
    private func labelsShown(in host: NSView) -> [String] {
        nodes(host).compactMap { property($0, "accessibilityLabel") as? String }
    }
    private func press(_ label: String, in host: NSView) throws {
        let selector = NSSelectorFromString("accessibilityPerformPress")
        let node = try XCTUnwrap(nodes(host).first {
            $0.responds(to: selector) && (property($0, "accessibilityLabel") as? String) == label
        }, "The rendered button \(label)")
        typealias Press = @convention(c) (AnyObject, Selector) -> Bool
        _ = unsafeBitCast(try XCTUnwrap(node.method(for: selector)), to: Press.self)(node, selector)
        settle(host)
    }
}
