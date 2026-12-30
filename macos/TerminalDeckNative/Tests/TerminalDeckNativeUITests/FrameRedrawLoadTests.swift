import AppKit
import Observation
import SwiftUI
import Testing
import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 25 Dec: the running app spent 72 % of its main thread in redraws nobody could see. These count the redraws: what a
/// view reads is followed the way SwiftUI follows it, and every publish that would redraw it counts once.
@Suite(.serialized) @MainActor
struct FrameRedrawLoadTests {
    /// Counts the times a body that reads `read` would be drawn again.
    @MainActor private final class Redraws {
        private(set) var count = 0
        private var stale = false
        private let read: () -> Void
        init(_ read: @escaping () -> Void) { self.read = read; follow() }
        private func follow() {
            stale = false
            withObservationTracking(read) { [weak self] in MainActor.assumeIsolated { self?.stale = true } }
        }
        /// One turn of the run loop: a stale body is drawn once.
        func turn() { if stale { count += 1; follow() } }
    }

    private func reading(tokens: Int, state: String = "ok", at: Double) -> [String: Any] {
        ["contextReading": ["state": state, "tokens": tokens, "window": 200_000, "percent": Double(tokens) / 2_000,
                            "reportedAt": state == "ok" ? at : 0, "observedAt": at] as [String: Any]]
    }

    /// 200 pieces of terminal output: every read brings a new time and the same figure. Before: 200 redraws of the
    /// session bar (each one builds its three candidate rows again).
    @Test func twoHundredReadingsOfOneFigureRedrawTheSessionBarOnce() {
        let usage = NativeUsageState(target: .local("redraw"))
        let bar = Redraws { _ = usage.context }
        let now = Date().timeIntervalSince1970 * 1000
        for step in 0..<200 { usage.acceptChatContext(reading(tokens: 80_000, at: now + Double(step))); bar.turn() }
        #expect(bar.count == 1, "the first figure, then nothing new to draw")
        #expect(usage.context?.reportedAt == now + 199, "a redraw for another reason still says the newest time")
        usage.acceptChatContext(reading(tokens: 81_000, at: now + 200)); bar.turn()
        #expect(bar.count == 2, "a new figure is drawn at once")
    }

    /// A session with no figure yet is stamped with the time of each read: nothing is drawn, so nothing redraws.
    @Test func anEmptyReadingNeverRedraws() {
        let usage = NativeUsageState(target: .local("redraw-empty"))
        let now = Date().timeIntervalSince1970 * 1000
        usage.acceptChatContext(reading(tokens: 0, state: "nothing-yet", at: now))
        let bar = Redraws { _ = usage.context }
        for step in 1...200 { usage.acceptChatContext(reading(tokens: 0, state: "nothing-yet", at: now + Double(step) * 60_000)); bar.turn() }
        #expect(bar.count == 0)
    }

    /// The time still counts through its words: "just now" against "10m ago".
    @Test func aReadingThatReadsOlderIsDrawn() throws {
        let now = 1_000_000_000.0
        func made(_ at: Double) throws -> ContextReading { try #require(ContextReading.decode(["state": "ok", "tokens": 1_000, "reportedAt": at])) }
        #expect(try ContextReading.showsSame(made(now), made(now - 30_000), now: now))
        #expect(try !ContextReading.showsSame(made(now), made(now - 600_000), now: now))
        #expect(try !ContextReading.showsSame(nil, made(now), now: now))
        #expect(ContextReading.showsSame(nil, nil, now: now))
    }

    private func agent(cpu: Double, state: AWWatchState = .working) -> AWWatchAgent {
        var row = AWWatchAgent(id: "redraw-a", sourceID: "redraw-s", kind: "session", name: "Build", provider: "claude", project: "/p",
                               machineID: "", machineName: "This Mac", sessionID: "redraw-s", taskID: nil, taskTitle: nil, state: state,
                               action: "Working", since: nil, updatedAt: cpu)
        row.cpuPercent = cpu
        return row
    }

    /// The live rows carry processor and time figures. Before: each of them rebuilt the agent directory and redrew the
    /// tab strip and the side panel (`before` reads what they used to read).
    @Test func liveFiguresOfAgentsDoNotRedrawTheFrame() {
        let store = AGTAgentsStore.shared, kept = store.live
        defer { store.live = kept }
        store.live = [agent(cpu: 0)]
        let before = Redraws { _ = store.agents; _ = store.counts }
        let after = Redraws { _ = store.ownedSessionIDs; _ = store.workingCount }
        for step in 1...50 { store.live = [agent(cpu: Double(step))]; before.turn(); after.turn() }
        #expect(before.count == 50)
        #expect(after.count == 0)
        #expect(store.workingCount == 1)
        store.live = [agent(cpu: 1, state: .waiting)]; after.turn()
        #expect(after.count == 1, "the number beside Agents changed")
        #expect(store.workingCount == 0)
    }

    /// 50 sync steps in a second. Before: 50 redraws, and the whole Cloud overview built at each.
    @Test func fiftySyncStepsDoNotRedrawTheFrame() async throws {
        let account = NativeCloudAccount()
        func step(_ waiting: Int) -> CloudAccountSnapshot {
            .init(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true), waitingRecords: waiting)
        }
        account.fixtureSnapshot(step(1_000))
        let model = NativeCloudStatusLineModel(account: account)
        model.fixture(memoryAnswer: nil, levelAt: nil)
        #expect(model.frame() == NativeCloudStatusLineModel.Frame(model.current()))
        let before = Redraws { _ = account.snapshot }
        let after = Redraws { _ = model.frame(); _ = account.phase; _ = account.subscription }
        let reads = model.frameReads
        for left in 1...50 {
            account.fixtureSnapshot(step(1_000 - left)); before.turn(); after.turn()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(before.count == 50)
        #expect(after.count <= 1)
        #expect(model.frameReads - reads <= 2, "built at most once in two seconds")
        // A real change still arrives: signing out is the next answer, within the spacing.
        account.fixtureSnapshot(.signedOut)
        try await Task.sleep(for: NativeCloudStatusLineModel.frameSpacing + .milliseconds(300))
        #expect(model.frame() == NativeCloudStatusLineModel.Frame(model.current()))
        #expect(account.phase == .signedOut)
    }

    /// The real side panel in a window of its own: its foot is made once per redraw of the whole panel, so it counts them.
    @Test func theSidePanelStaysStillWhileSessionsPrintAndCloudSyncs() async throws {
        let agents = AGTAgentsStore.shared, kept = agents.live
        defer { agents.live = kept }
        agents.live = [agent(cpu: 0)]
        final class Count { var bodies = 0 }
        let count = Count(), usage = NativeUsageState(target: .local("redraw-panel"))
        let session = SidebarItem(id: "redraw-s", title: "Build", symbol: nil, kind: .session, unread: false, status: "working", subtitle: nil, help: nil)
        let state = SidebarState(groups: [.init(id: "g", title: "Sessions", items: [session])], projects: [], selectedId: nil)
        func foot() -> EmptyView { count.bodies += 1; return EmptyView() }
        let panel = SIDEBARPanel(state: state, selected: nil, store: .shared, choose: { _ in }, openProject: {}, newSession: { _ in },
                                 closeProject: { _ in }, openWindow: { _ in }, rename: { _ in }, close: { _ in }, stop: { _ in },
                                 cloudLine: false) { foot() } hostFailure: { EmptyView() }
        _ = NSApplication.shared
        let host = NSHostingView(rootView: panel)
        host.frame = .init(x: 0, y: 0, width: 264, height: 600)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        #expect(count.bodies > 0)
        let drawn = count.bodies, now = Date().timeIntervalSince1970 * 1000
        for step in 1...200 {
            usage.acceptChatContext(reading(tokens: 80_000, at: now + Double(step)))
            if step % 4 == 0 { agents.live = [agent(cpu: Double(step))] }
            try await Task.sleep(for: .milliseconds(5))
            host.layoutSubtreeIfNeeded()
        }
        #expect(count.bodies - drawn <= 1)
    }

    /// The working glyph breathes in its own layer: the panel's view tree has no running animation to follow.
    @Test func theWorkingGlyphBreathesInItsOwnLayerAndLetsClicksThrough() {
        _ = NSApplication.shared
        let view = DeckWorkingBreathView(NSView())
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 40, height: 40), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        #expect(!view.isBreathing)
        window.contentView?.addSubview(view)
        #expect(view.isBreathing)
        #expect(view.hitTest(.init(x: 9, y: 9)) == nil)
        view.removeFromSuperview()
        #expect(!view.isBreathing, "out of the window nothing runs")
    }
}
