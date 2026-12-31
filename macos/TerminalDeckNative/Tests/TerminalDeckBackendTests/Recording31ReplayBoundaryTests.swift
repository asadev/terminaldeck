import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// No process, network socket, real phone or session. Suspend the output permission check, then begin a replay.
final class Recording31ReplayBoundaryTests: XCTestCase {
    private actor Permission {
        let entered: XCTestExpectation
        var armed = false
        var held: CheckedContinuation<Void, Never>?
        init(_ entered: XCTestExpectation) { self.entered = entered }
        func arm() { armed = true }
        func visible() async -> Bool {
            if armed {
                armed = false; entered.fulfill()
                await withCheckedContinuation { held = $0 }
            }
            return true
        }
        func release() { held?.resume(); held = nil }
    }
    private actor Wire {
        var frames: [NativeRPCValue] = []
        var holdFirst = false
        var held: CheckedContinuation<Void, Never>?
        func arm() { frames = []; holdFirst = true }
        func receive(_ text: String) async throws {
            let frame = try NativeRPCValue.parseJSON(Data(text.utf8))
            frames.append(frame)
            if holdFirst, frame["replay"] == .bool(true) {
                holdFirst = false
                await withCheckedContinuation { held = $0 }
            }
        }
        func release() { held?.resume(); held = nil; holdFirst = false }
        func all() -> [NativeRPCValue] { frames }
    }
    private final class Source: BackendRemoteServePTYSource, @unchecked Sendable {
        let session: BackendSessionMeta
        private let lock = NSLock()
        private var callback: (@Sendable (BackendRemoteServePTYEvent) -> Void)?
        private var sequence: UInt64 = 0
        private var printed = ""
        init(_ cwd: String) {
            session = .init(id: "recording31-fixture", input: .init(cwd: cwd),
                spawn: .init(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin"))
        }
        func list() -> [BackendSessionMeta] { [session] }
        func write(_ id: String, data: String) throws {}
        func resize(_ id: String, cols: Int, rows: Int) throws {}
        func kill(_ id: String) {}
        func currentSequence() -> UInt64 { lock.withLock { sequence } }
        func snapshot(_ id: String) -> BackendRemoteServePTYSnapshot? {
            let (sequence, printed) = lock.withLock { (self.sequence, self.printed) }
            return .init(sequence: sequence, session: session,
                replay: String(repeating: "A synthetic saved terminal row.\r\n", count: 4000) + printed, status: .idle)
        }
        func observe(_ callback: @escaping @Sendable (BackendRemoteServePTYEvent) -> Void) -> NativeRPCSubscription {
            lock.withLock { self.callback = callback }
            return .init { [weak self] in
                guard let self else { return }
                self.lock.withLock { self.callback = nil }
            }
        }
        func emit(status: Bool) {
            let (callback, sequence) = lock.withLock {
                self.sequence += 1
                if !status { printed += "LATE LIVE UPDATE\r\n" }
                return (self.callback, self.sequence)
            }
            callback?(.init(sequence: sequence, event: status ? .status(id: session.id, status: .working) : .data(id: session.id, text: "LATE LIVE UPDATE\r\n")))
        }
    }

    func testAStatusWhosePermissionCheckWaitsCannotEndTheNextReplayHalfway() async throws {
        try await exercise(status: true)
    }
    func testLiveOutputWhosePermissionCheckWaitsCannotEnterTheNextReplayHalfway() async throws {
        try await exercise(status: false)
    }
    private func exercise(status: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rec31-boundary-" + UUID().uuidString)
        let trust = BackendRemoteTrustStore(directory: root.appendingPathComponent("remote"))
        try await trust.open()
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let source = Source(root.path), permission = Permission(expectation(description: "status permission check suspended")), wire = Wire()
        let host = BackendRemoteHost(trust: trust, manager: manager, state: NativeStateStore(), home: root.path,
            hostName: "Fixture Mac", appVersion: "test", privateRoots: [], ptySource: source)
        let suppliers = BackendRemoteServeRegistration.Suppliers(requireReady: {}, create: nil, enrollment: nil,
            drivesWindows: { _ in false }, sessionVisible: { _, _ in await permission.visible() }, isHidden: { _ in false },
            accountShared: { _, _ in false }, anyAccount: { _ in false }, legacyCredential: { _, _ in },
            missingFeature: { _ in nil }, guestRefusal: { _ in nil })
        let hooks = BackendRemoteServeRegistration.Hooks(connectionsChanged: {}, rosterChanged: {}, lastDeviceDisconnected: { _ in }, windowHolds: { _, _ in })
        let lease = try await host.installRemoteServe(ownerID: "recording31", features: [], suppliers: suppliers, hooks: hooks)
        addTeardownBlock {
            await permission.release(); await wire.release()
            await host.stop(); await lease.cancelAndWait(); await trust.close()
            manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2000)
            try FileManager.default.removeItem(at: root)
        }
        try await host.start()
        let offer = try await trust.createPairingOffer()
        let phone = try await trust.redeem(offer.token, name: "Fixture phone", address: "fixture", publicKey: nil)
        _ = try await trust.approve(phone.device.id, kind: .mine)
        try await trust.setPhoneAccess(phone.device.id, level: .full)
        let connection = await host.accept(.init(address: "fixture", send: { try await wire.receive($0) }, close: { _, _ in }))
        let id = try XCTUnwrap(connection)
        await host.receive(id, text: #"{"t":"hello","protocol":1,"token":"\#(phone.credential)","device":{"name":"Fixture phone","platform":"ios"}}"#)
        try await host.deliverSession(id, source.session.id, from: source)
        await wire.arm(); await permission.arm()
        source.emit(status: status)
        await fulfillment(of: [permission.entered], timeout: 5)
        let replay = Task { try await host.deliverSession(id, source.session.id, from: source) }
        // Give the competing replay a turn while the grant remains suspended. The first chunk is held on the wire.
        try await Task.sleep(for: .milliseconds(50))
        await permission.release()
        try await Task.sleep(for: .milliseconds(50))
        await wire.release()
        try await replay.value
        let frames = await wire.all(), history = frames.indices.filter { frames[$0]["replay"] == .bool(true) }
        XCTAssertGreaterThan(history.count, 1)
        if let first = history.first, let last = history.last {
            XCTAssertFalse(frames[first...last].contains { $0["t"].string == "status" || $0["t"].string == "output" && $0["replay"] != .bool(true) },
                "live events stay outside the snapshot's complete history")
        }
    }
}
