import Darwin
import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec, lane m2: the tools door (access keys, listener, server).
final class S25M2ToolsDoorTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("S25M2Door-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }
    private func input(_ name: String) -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("level", .string("full")), .init("askFirst", .bool(false)), .init("folders", .null)])
    }

    // 5a2c25b889ba: a revoke or a switched-off internet address that cannot be saved is not shown as done, and the
    // calls it was meant to stop are stopped.
    func testAChoiceThatCannotBeSavedIsRefusedAndStillStopsTheRunningCalls() async throws {
        let root = try temporary(), keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let made = try await keys.create(input("Claude")), id = try XCTUnwrap(made["view"]["id"].string)
        _ = try await keys.setInternet(.bool(true))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys); await door.activate()
        let openedRemote = await door.grant(credential: made["key"].string, via: "internet")
        let openedLocal = await door.grant(credential: made["key"].string, via: "this-mac")
        let remote = try XCTUnwrap(openedRemote), local = try XCTUnwrap(openedLocal)
        let file = root.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName)
        // The file's place is taken by a folder that is not empty: no save can replace it.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.appendingPathComponent("held"), withIntermediateDirectories: true)

        do { _ = try await keys.setInternet(.bool(false)); XCTFail("Nothing was saved") } catch {}
        let stillOn = await keys.internet(); XCTAssertTrue(stillOn, "the screen shows what the next start will read")
        XCTAssertTrue(remote.cancellation.isCancelled); XCTAssertFalse(local.cancellation.isCancelled)

        do { _ = try await keys.revoke(id: id); XCTFail("Nothing was saved") } catch {}
        let listed = await keys.get(id: id); XCTAssertNotNil(listed)
        XCTAssertTrue(local.cancellation.isCancelled)

        try FileManager.default.removeItem(at: file)
        let revoked = try await keys.revoke(id: id); XCTAssertTrue(revoked)
        let gone = await BackendDeckCoreSecurityAccessKeys(directory: root).get(id: id); XCTAssertNil(gone)
        await remote.done(); await local.done(); await door.stop()
    }

    // f68607876c9f: more than fifty revoked names on one Mac do not stop the next revoke from reaching the other one.
    func testManyRevokedNamesDoNotStopTheKeySettingsBetweenMacs() async throws {
        let first = BackendDeckCoreSecurityAccessKeys(directory: try temporary()), second = BackendDeckCoreSecurityAccessKeys(directory: try temporary())
        _ = try await second.create(input("App 59"))
        for index in 0..<60 {
            let made = try await first.create(input("App \(index)"))
            _ = try await first.revoke(id: XCTUnwrap(made["view"]["id"].string))
        }
        _ = try await first.create(input("Kept"))
        let bytes = try await first.cloudSettingsBytes(home: "/Users/first")
        // 60 removals, the one key, and the entry with the credentials.
        XCTAssertEqual(try NativeRPCValue.parseJSON(bytes).elements?.count, 62)
        _ = try await second.cloudSettingsApply(bytes, home: "/Users/second")
        let names = await second.list().compactMap { $0["name"].string }
        XCTAssertEqual(names, ["Kept"])
        // More than fifty keys is still refused.
        let tooMany = NativeRPCValue.array(Array(repeating: NativeRPCValue.object([.init("name", .string("x"))]), count: 51))
        do { _ = try await second.cloudSettingsApply(tooMany.encodedJSON(), home: "/Users/second"); XCTFail("Over the limit") } catch {}
    }

    private func connect(_ port: Int, _ text: String) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian; address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        let joined = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard joined == 0, text.withCString({ Darwin.write(fd, $0, strlen($0)) }) == text.utf8.count else { Darwin.close(fd); throw POSIXError(.ECONNREFUSED) }
        return fd
    }

    // 4249882b608c: connections that never finish their request do not keep everybody else out of the tools door.
    func testUnfinishedRequestsMakeRoomForAWholeOne() async throws {
        let listener = BackendDeckCoreSecurityListener(handler: { request, _ in .init(status: 200, body: request.body) }, maximumConnections: 4)
        let port = try await listener.start(port: 0); defer { listener.stop() }
        var held: [Int32] = []; defer { for fd in held { Darwin.close(fd) } }
        for _ in 0..<12 { held.append(try connect(port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 10\r\n\r\n")) }
        let fd = try connect(port, "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 5\r\n\r\nhello"); defer { Darwin.close(fd) }
        var bytes = [UInt8](repeating: 0, count: 4_096), answer = Data()
        while case let count = Darwin.read(fd, &bytes, bytes.count), count > 0 { answer.append(contentsOf: bytes.prefix(count)) }
        let text = String(decoding: answer, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 OK"), text); XCTAssertTrue(text.hasSuffix("hello"), text)
    }

    /// A tool that runs until it is released or cancelled, and says how it ended.
    private func slowControl(running: BackendDeckCoreTestPortSecuritySignal, release: BackendDeckCoreSecurityTestBox<Bool>,
                             cancelled: BackendDeckCoreTestPortSecuritySignal) throws -> BackendDeckCoreSecurityControl {
        let tool = try BackendMCPTool(id: "projects.list", wireName: "projects_list", description: "projects",
            inputSchema: .object([.init("type", .string("object")), .init("properties", .object([]))]), tier: .read)
        let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "List projects" }, run: { _, context in
            running.signal()
            while !release.get() {
                guard !context.native.cancellation.isCancelled else { cancelled.signal(); throw CancellationError() }
                do { try await Task.sleep(nanoseconds: 2_000_000) } catch { cancelled.signal(); throw error } // cancelled while it slept
            }
            return .init(value: .object([.init("done", .bool(true))]))
        })
        return try BackendDeckCoreSecurityControl(log: .init(directory: temporary()), consent: .init(ask: { _ in false }), policies: [policy])
    }
    private func message(_ method: String, id: NativeRPCValue, params: NativeRPCValue) -> NativeRPCValue {
        .object([.init("jsonrpc", .string("2.0")), .init("id", id), .init("method", .string(method)), .init("params", params)])
    }
    private func headers(_ app: String) -> [String: String] {
        ["content-type": "application/json", "accept": "application/json, text/event-stream", "host": "127.0.0.1:40404", "user-agent": app]
    }

    // b89b774a18f9: two apps with one key both number their requests 1, 2, 3. Both are answered, and a cancel from one
    // app stops only that app's call.
    func testTwoAppsWithOneKeyKeepTheirOwnRequestNumbers() async throws {
        let running = BackendDeckCoreTestPortSecuritySignal(), cancelled = BackendDeckCoreTestPortSecuritySignal()
        let release = BackendDeckCoreSecurityTestBox<Bool>(false)
        let server = BackendDeckCoreSecurityServer(control: try slowControl(running: running, release: release, cancelled: cancelled), ownPorts: .init())
        let grant = BackendDeckCoreSecurityGrant(identity: "key:shared", attended: true, caller: { .local })
        let call = message("tools/call", id: .number(7), params: .object([.init("name", .string("projects_list"))]))
        let cancel = message("notifications/cancelled", id: .missing, params: .object([.init("requestId", .number(7))]))
        let one = headers("app-one/1"), two = headers("app-two/1")
        let first = Task { await server.serve(parsed: call, headers: one, grant: grant, cancellation: .init()) }
        await running.wait(1)
        let second = Task { await server.serve(parsed: call, headers: two, grant: grant, cancellation: .init()) }
        await running.wait(2)
        _ = await server.serve(parsed: cancel, headers: two, grant: grant, cancellation: .init())
        let stopped = try NativeRPCValue.parseJSON(await second.value.body); XCTAssertEqual(stopped["result"]["isError"], .bool(true))
        for _ in 0..<500 where cancelled.value() == 0 { try await Task.sleep(nanoseconds: 10_000_000) } // it is answered before the tool ends
        XCTAssertEqual(cancelled.value(), 1)
        // The same app on two connections: whose number 7 a cancel means cannot be known, so neither call is stopped.
        let third = Task { await server.serve(parsed: call, headers: one, grant: grant, cancellation: .init()) }
        await running.wait(3)
        _ = await server.serve(parsed: cancel, headers: one, grant: grant, cancellation: .init())
        release.set(true)
        for answer in [await first.value, await third.value] {
            XCTAssertEqual(try NativeRPCValue.parseJSON(answer.body)["result"]["structuredContent"]["done"], .bool(true))
        }
        XCTAssertEqual(cancelled.value(), 1)
    }

    // 14a2b1906f95: a call that was already answered with "still running" stops when its key is revoked; it does not
    // stop just because it was answered.
    func testRevokingAKeyStopsItsCallThatRunsInTheBackground() async throws {
        let running = BackendDeckCoreTestPortSecuritySignal(), cancelled = BackendDeckCoreTestPortSecuritySignal()
        let release = BackendDeckCoreSecurityTestBox<Bool>(false)
        let keys = BackendDeckCoreSecurityAccessKeys(directory: try temporary()), made = try await keys.create(input("Claude"))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys); await door.activate()
        let server = BackendDeckCoreSecurityServer(control: try slowControl(running: running, release: release, cancelled: cancelled), keys: door, ownPorts: .init())
        await server.setCallBudget(0.05)
        _ = try await server.start()
        var asked = headers("claude-code/2"); asked["authorization"] = "Bearer " + (made["key"].string ?? "")
        let call = message("tools/call", id: .number(1), params: .object([.init("name", .string("projects_list"))]))
        let answer = await server.respond(.init(method: "POST", path: "/mcp", headers: asked, body: try call.encodedJSON()))
        XCTAssertEqual(try NativeRPCValue.parseJSON(answer.body)["result"]["structuredContent"]["stillRunning"], .bool(true))
        await running.wait(1); XCTAssertEqual(cancelled.value(), 0)
        XCTAssertEqual(door.inFlightCount(), 1, "the call is still the key's")
        _ = try await keys.revoke(id: XCTUnwrap(made["view"]["id"].string))
        for _ in 0..<500 where cancelled.value() == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(cancelled.value(), 1); release.set(true)
        await server.stop(); await door.stop()
    }

    // 2b4a35fa48a9: the signed helper may be allowed to read the app's key in the Keychain; it opens nothing for others.
    func testTheSessionHostHelperOffersNoDecryptingCommand() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: package.appendingPathComponent("Sources/TerminalDeckSessionHostHelper/main.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("case \"clipboard:read\""))
        for word in ["\"safeStorage:", "ChromiumSafeStorageCipher", "SecItemCopyMatching"] { XCTAssertFalse(source.contains(word), word) }
    }
}
