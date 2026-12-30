import AppKit
import Foundation
import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// d9f23658ff28, the app's own terminal: a tab opened on a session that is printing, from the app's events to the rows.
@MainActor
final class S26N2TerminalOnceTests: XCTestCase {
    private var directory: URL!
    private var graph: BackendCompositionRoot!
    private let asked = Asked()

    override func setUp() async throws {
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("s26-n2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        graph = try BackendCompositionRoot(dataRoot: directory, state: NativeStateStore(), environment: [:], home: directory.path)
        let asked = asked
        let handlers: [String: @Sendable (NativeRPCContext, [NativeRPCValue]) async throws -> NativeRPCValue] = [
            "session:scrollback": { _, args in await asked.read(args) },
            "session:list": { _, _ in .array([]) },
            "settings:get": { _, _ in .object([]) }, "prefs:get": { _, _ in .object([]) }]
        for (channel, handler) in handlers { try await graph.registry.register(channel, ownerID: "n2", handler: handler) }
        try await graph.retain(.init(name: "n2", domains: ["n2"], ownerID: "n2", invokes: Set(handlers.keys), events: ["session:data", "session:exit"], stop: {}))
        await graph.seal()
        try await EngineBridge.shared.configure(native: graph)
    }
    override func tearDown() async throws {
        await EngineBridge.shared.disconnectNative()
        try await graph.shutdown()
        try FileManager.default.removeItem(at: directory)
    }

    private func prints(_ text: String, _ number: Double? = nil) async throws {
        try await graph.registry.publish("session:data", arguments: [.string("s"), .string(text)] + (number.map { [NativeRPCValue.number($0)] } ?? []))
    }
    private func text(_ session: NativeTerminalSession) -> [String] {
        (0..<20).compactMap { session.terminal.getTerminal().getScrollInvariantLine(row: $0)?.translateToString(trimRight: true) }.filter { !$0.isEmpty }
    }
    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(condition(), "Fixture did not settle", file: file, line: line)
    }

    func testOutputThatArrivedBeforeTheHistoryIsShownOnce() async throws {
        let session = NativeTerminalSession(target: .local("s"))
        defer { session.shutDown() }
        await asked.started()
        try await prints("one\r\n"); try await prints("two\r\n", 7); try await prints("three\r\n", 9)
        try await graph.registry.publish("session:exit", arguments: [.string("s"), .number(0)])
        await wait { session.ended }
        await asked.answer("one\r\ntwo\r\n", through: 7)
        await wait { self.text(session).last == "[process exited]" }
        XCTAssertEqual(text(session), ["one", "two", "three", "[process exited]"])
        let args = await asked.args
        XCTAssertEqual(args, [.string("s"), .bool(true)])
    }

    func testOutputThatArrivesAfterTheHistoryThatHoldsItIsShownOnce() async throws {
        let session = NativeTerminalSession(target: .local("s"))
        defer { session.shutDown() }
        await asked.started()
        await asked.answer("one\r\ntwo\r\n", through: 7)
        await wait { self.text(session) == ["one", "two"] }
        try await prints("one\r\n"); try await prints("two\r\n", 7); try await prints("three\r\n", 9); try await prints("four\r\n")
        await wait { self.text(session).last == "four" }
        XCTAssertEqual(text(session), ["one", "two", "three", "four"])
    }
}

private actor Asked {
    private(set) var args: [NativeRPCValue] = []
    private var observers: [CheckedContinuation<Void, Never>] = []
    private var waiting: CheckedContinuation<NativeRPCValue, Never>?
    func read(_ args: [NativeRPCValue]) async -> NativeRPCValue {
        self.args = args
        return await withCheckedContinuation { waiting = $0; for observer in observers { observer.resume() }; observers = [] }
    }
    func started() async { if waiting == nil { await withCheckedContinuation { observers.append($0) } } }
    func answer(_ text: String, through: Double) {
        waiting?.resume(returning: .object([.init("text", .string(text)), .init("through", .number(through))])); waiting = nil
    }
}
