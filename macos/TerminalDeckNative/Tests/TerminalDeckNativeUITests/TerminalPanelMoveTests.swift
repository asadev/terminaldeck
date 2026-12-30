import AppKit
import Foundation
import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 24 Dec: a panel opened or closed beside a session gives it one size, the last one, and a Claude Code session's
/// terminal keeps its old text until the finished screen for that size is here.
@MainActor
final class TerminalPanelMoveTests: XCTestCase {
    private var directory: URL!
    private var graph: BackendCompositionRoot!
    private var window: NSWindow!
    private let sent = Sent()
    private var sizes: NativeRPCSubscription?

    private actor Sent { private(set) var sizes: [String] = []; func add(_ text: String) { sizes.append(text) } }

    override func setUp() async throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("panel-move-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        graph = try BackendCompositionRoot(dataRoot: directory, state: NativeStateStore(), environment: [:], home: directory.path)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
    }
    override func tearDown() async throws {
        window.contentView = nil; window.close(); sizes = nil
        await EngineBridge.shared.disconnectNative()
        try await graph.shutdown()
        try FileManager.default.removeItem(at: directory)
    }

    private func open(_ provider: String, id: String = "s", manager: BackendPTYManager? = nil, shows: String = "old text") async throws -> (NativeTerminalSession, DeckTerminalContainer) {
        let sent = sent
        let handlers: [String: @Sendable (NativeRPCContext, [NativeRPCValue]) async throws -> NativeRPCValue] = [
            "session:scrollback": { _, _ in
                guard let manager else { return .string("old text\r\n") }
                _ = await manager.cleanScreen(id)
                return .string(manager.remount(id) ?? "")
            },
            "session:list": { _, _ in .array([.object([.init("id", .string(id)), .init("cwd", .string("/fixture")), .init("provider", .string(provider))])]) },
            "settings:get": { _, _ in .object([]) }, "prefs:get": { _, _ in .object([]) }]
        for (channel, handler) in handlers { try await graph.registry.register(channel, ownerID: "panel", handler: handler) }
        // One-way in the app too (`BackendCompositionSessions.sendChannels`): the terminal sends its size, it does not ask.
        sizes = try await graph.registry.onSend("session:resize", ownerID: "panel") { _, values in
            let cols = Int(values[1].number ?? 0), rows = Int(values[2].number ?? 0)
            await sent.add("\(cols)x\(rows)")
            defer { if values.count > 3, case .bool(true) = values[3] { manager?.answerSize(id, cols: cols, rows: rows) } }
            try manager?.resize(id, cols: cols, rows: rows)
        }
        try await graph.retain(.init(name: "panel", domains: ["panel"], ownerID: "panel", invokes: Set(handlers.keys), sends: ["session:resize"], events: ["session:data", "session:exit"], stop: {}))
        await graph.seal()
        try await EngineBridge.shared.configure(native: graph)
        let session = NativeTerminalSession(target: .local(id))
        session.adoptSessionMetadata(["id": id, "cwd": "/fixture", "provider": provider])
        let container = DeckTerminalContainer(terminal: session.terminal)
        container.frame = NSRect(x: 0, y: 0, width: 1_000, height: 600)
        window.contentView = NSView(frame: container.frame); window.contentView?.addSubview(container)
        container.layoutSubtreeIfNeeded()
        try await wait { self.text(session).contains(shows) }
        try await Task.sleep(for: .milliseconds(400))
        return (session, container)
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
    private func text(_ session: NativeTerminalSession) -> String {
        let terminal = session.terminal.getTerminal()
        return (0..<400).compactMap { terminal.getScrollInvariantLine(row: $0)?.translateToString(trimRight: true) }.joined(separator: "\n")
    }
    /// A panel sliding in: twelve widths, one after the other.
    private func slide(_ container: DeckTerminalContainer, to width: CGFloat) async throws {
        let from = container.frame.width
        for step in 1...12 {
            container.setFrameSize(NSSize(width: from + (width - from) * CGFloat(step) / 12, height: 600))
            container.needsLayout = true; container.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    func testAPanelMoveGivesAShellOneSize() async throws {
        let (session, container) = try await open("shell"); defer { session.shutDown() }
        let before = await sent.sizes.count, wide = session.terminal.getTerminal().cols
        try await slide(container, to: 600)
        try await wait { session.terminal.getTerminal().cols < wide }
        try await Task.sleep(for: .milliseconds(250))
        let now = await sent.sizes
        XCTAssertEqual(Array(now.dropFirst(before)), ["\(session.terminal.getTerminal().cols)x\(session.terminal.getTerminal().rows)"])
        XCTAssertTrue(text(session).contains("old text"))
    }

    func testAClaudeSessionKeepsItsTextUntilTheFinishedScreenIsHere() async throws {
        let (session, container) = try await open("claude"); defer { session.shutDown() }
        let before = await sent.sizes.count, wide = session.terminal.getTerminal().cols, rows = session.terminal.getTerminal().rows
        try await slide(container, to: 600)
        try await Task.sleep(for: .milliseconds(300))
        let given = await sent.sizes
        XCTAssertEqual(given.count, before + 1, "one size for the whole move")
        XCTAssertEqual(session.terminal.getTerminal().cols, wide, "not wrapped again: the old text stays as it is")
        let cols = try XCTUnwrap(given.last?.split(separator: "x").first.flatMap { Int($0) })
        XCTAssertLessThan(cols, wide)

        // A finished screen for a size it has left already is not shown; the one for its size is, once.
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(BackendTerminalRedraw.mark(cols: cols + 9, rows: rows, screen: true) + "stale")])
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(BackendTerminalRedraw.mark(cols: cols, rows: rows, screen: true) + BackendTerminalRedraw.clear + "clean text\r\n")])
        try await wait { self.text(session).contains("clean text") }
        XCTAssertEqual(session.terminal.getTerminal().cols, cols)
        XCTAssertFalse(text(session).contains("stale")); XCTAssertFalse(text(session).contains("old text"))
        try await Task.sleep(for: .milliseconds(200))
        let after = await sent.sizes
        XCTAssertEqual(after.count, before + 1, "the finished screen asks for no other size")
    }

    /// The panel moves again before the finished screen is here: that screen is not squeezed into the newer place.
    func testAScreenForAnEarlierPlaceIsNotShown() async throws {
        let (session, container) = try await open("claude"); defer { session.shutDown() }
        let wide = session.terminal.getTerminal().cols, rows = session.terminal.getTerminal().rows
        try await slide(container, to: 600)
        try await Task.sleep(for: .milliseconds(300))
        let first = await sent.sizes.last
        let cols = try XCTUnwrap(first?.split(separator: "x").first.flatMap { Int($0) })
        try await slide(container, to: 800)
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(BackendTerminalRedraw.mark(cols: cols, rows: rows, screen: true) + BackendTerminalRedraw.clear + "too early")])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(text(session).contains("too early")); XCTAssertEqual(session.terminal.getTerminal().cols, wide)
        let second = await sent.sizes.last
        let next = try XCTUnwrap(second?.split(separator: "x").first.flatMap { Int($0) })
        XCTAssertGreaterThan(next, cols)
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(BackendTerminalRedraw.mark(cols: next, rows: rows, screen: true) + BackendTerminalRedraw.clear + "clean text")])
        try await wait { self.text(session).contains("clean text") }
        XCTAssertEqual(session.terminal.getTerminal().cols, next)
    }

    /// Nothing changes for the session (it has that size already): the terminal takes its place at once.
    func testAnAnswerWithoutAScreenEndsTheWait() async throws {
        let (session, container) = try await open("claude"); defer { session.shutDown() }
        let before = await sent.sizes.count
        try await slide(container, to: 600)
        try await Task.sleep(for: .milliseconds(300))
        let given = await sent.sizes
        XCTAssertEqual(given.count, before + 1)
        let cols = try XCTUnwrap(given.last?.split(separator: "x").first.flatMap { Int($0) })
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(BackendTerminalRedraw.mark(cols: cols, rows: session.terminal.getTerminal().rows, screen: false))])
        let asked = Date()
        try await wait { session.terminal.getTerminal().cols == cols }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1)
        XCTAssertTrue(text(session).contains("old text"))
    }

    // MARK: The whole way: program, session manager, this Mac's terminal

    /// Draws as Claude Code does: a list of answers with its rows broken at its own width; a new size makes it draw as
    /// many of them as the screen has rows. Its frames are the line characters Claude Code draws with: their number
    /// changes with the width, and the joining of old and new text leaves exactly those out (`BackendTerminalRedraw.rows`).
    private static let program = #"""
    $| = 1;
    sub draw { my ($r, $c) = split / /, `stty size`; chomp $c; my @l;
        for my $n (1..12) { my $t = "answer $n: " . ("the words of answer $n go on to the edge, " x 6); push @l, "├" . ("─" x ($c - 3)) . "┤";
            while (length $t) { push @l, "│" . sprintf("%-" . ($c - 3) . "s", substr($t, 0, $c - 3, "")) . "│" } }
        my $o = "\e[?2026h"; my $n = @l < $r ? @l : $r; @l = @l[@l - $n .. $#l];
        if ($_[0]) { $o .= "\e[H" . join("\r\n", map { "\e[2K" . ($l[$_] // "") } 0..$r-1) . "\e[$n;1H" } else { $o .= join("\r\n", @l) }
        print $o . "\e[?2026l"; }
    $SIG{WINCH} = sub { draw(1) }; draw(0);
    sleep 1 while 1;
    """#

    /// Wide, a panel opens, it closes. With TD_PANEL_PICTURES=<folder> it also saves what the app's own terminal shows.
    func testAPanelOpenedAndClosedLeavesEveryAnswerOnce() async throws {
        let script = directory.appendingPathComponent("draws.pl")
        try Self.program.write(to: script, atomically: true, encoding: .utf8)
        let (events, more) = AsyncStream.makeStream(of: (String, String).self)
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { if case .data(let id, let text) = $0 { more.yield((id, text)) } })
        manager.enableCleanRedraws()
        let id = try manager.create(.init(cwd: directory.path, provider: "claude"),
                                    spawn: .init(provider: "claude", command: "/usr/bin/perl", args: [script.path], path: "/usr/bin:/bin")).id
        // It has drawn once before it is opened, as a session he comes back to has.
        try await wait { manager.scrollbackText(id)?.contains("answer 12:") == true }
        let registry = graph.registry
        let feed = Task { for await (id, text) in events { try? await registry.publish("session:data", arguments: [.string(id), .string(text)]) } }
        let (session, container) = try await open("claude", id: id, manager: manager, shows: "answer 12:")
        let wide = session.terminal.getTerminal().cols
        for (name, width) in [("1-wide", 1_000.0), ("2-panel-open", 600.0), ("3-panel-closed", 1_000.0)] {
            if container.frame.width != width { try await slide(container, to: width) }
            try await wait { (session.terminal.getTerminal().cols < wide) == (width < 1_000) }
            try await Task.sleep(for: .milliseconds(300))
            let shown = text(session)
            for n in 1...12 { XCTAssertEqual(shown.components(separatedBy: "answer \(n): ").count - 1, 1, "\(name), answer \(n)\n\(shown)") }
            if let folder = ProcessInfo.processInfo.environment["TD_PANEL_PICTURES"] {
                let picture = try XCTUnwrap(container.bitmapImageRepForCachingDisplay(in: container.bounds))
                container.cacheDisplay(in: container.bounds, to: picture)
                try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("app-\(name).png"))
            }
        }
        XCTAssertEqual(session.terminal.getTerminal().cols, wide)
        session.shutDown(); feed.cancel()
        manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2_000)
    }
}
