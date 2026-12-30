import CoreGraphics
import Foundation
import ImageIO
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec, "Pictures never arrive": a connected agent (a key) and a session on another computer get the picture of
/// devices.screenshot and browser.screenshot in the answer; a session on this Mac keeps the path alone.
final class BackendDeckCoreAnswerPictureTests: XCTestCase {
    private let headers = ["content-type": "application/json", "accept": "application/json, text/event-stream", "host": "127.0.0.1:40404"]
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("answer-picture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }; return root
    }
    /// A PNG of this size: one colour, or noise (the hardest picture to make small).
    private func png(_ width: Int, _ height: Int, noise: Bool = false, clear: Bool = false, in root: URL) throws -> URL {
        var seed: UInt32 = 7
        var bytes = [UInt8](repeating: clear ? 0 : 255, count: width * height * 4)
        if noise {
            for at in bytes.indices { seed = seed &* 1_664_525 &+ 1_013_904_223; bytes[at] = at % 4 == 3 ? 255 : UInt8(truncatingIfNeeded: seed >> 24) }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData)), space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try XCTUnwrap(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        let file = root.appendingPathComponent(UUID().uuidString + ".png")
        let out = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(out, image, nil); XCTAssertTrue(CGImageDestinationFinalize(out)); return file
    }
    private func size(_ data: Data) throws -> (width: Int, height: Int, type: String) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil)), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height, (CGImageSourceGetType(source) as String?) ?? "")
    }
    private func shot(_ path: String, _ width: Int, _ height: Int) -> NativeRPCValue {
        .object([.init("path", .string(path)), .init("width", .number(Double(width))), .init("height", .number(Double(height)))])
    }
    private func control(_ id: String, answers value: NativeRPCValue, log: BackendDeckCoreSecurityActionLog) throws -> BackendDeckCoreSecurityControl {
        let tool = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture",
            inputSchema: .object([.init("type", .string("object")), .init("properties", .object([]))]), tier: .read)
        let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Fixture" }, run: { _, _ in .init(value: value, summary: value) })
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [tool] })
        return try .init(log: log, consent: .init(ask: { _ in false }), policies: [policy] + describe.policies)
    }
    private func body(_ name: String, _ arguments: NativeRPCValue = .object([])) -> NativeRPCValue {
        .object([.init("jsonrpc", .string("2.0")), .init("id", .number(1)), .init("method", .string("tools/call")),
                 .init("params", .object([.init("name", .string(name)), .init("arguments", arguments)]))])
    }
    private func answer(_ id: String, value: NativeRPCValue, caller: BackendDeckCoreSecurityCaller) async throws -> NativeRPCValue {
        let server = BackendDeckCoreSecurityServer(control: try control(id, answers: value, log: .init(directory: folder())), ownPorts: .init())
        let grant = BackendDeckCoreSecurityGrant(attended: true, caller: { caller })
        let reply = await server.serve(parsed: body(id.replacingOccurrences(of: ".", with: "_")), headers: headers, grant: grant, cancellation: .init())
        XCTAssertEqual(reply.status, 200); return try NativeRPCValue.parseJSON(reply.body)["result"]
    }

    func testAKeyThroughTheRelayGetsThePictureDirectlyAndThroughTheRunnerAndTheLogDoesNot() async throws {
        let root = try folder(), file = try png(1_206, 2_622, in: root)
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("remote"))
        let made = try await keys.create(.object([.init("name", .string("Fixture agent")), .init("level", .string("full")), .init("askFirst", .bool(false))]), agentDoor: true)
        _ = try await keys.setInternet(.bool(true))
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys); await door.activate()
        let log = BackendDeckCoreSecurityActionLog(directory: root.appendingPathComponent("log"))
        let server = BackendDeckCoreSecurityServer(control: try control("devices.screenshot", answers: shot(file.path, 1_206, 2_622), log: log), keys: door, ownPorts: .init())
        let calls = [body("devices_screenshot"), body("tools_run", .object([.init("name", .string("devices_screenshot")), .init("arguments", .object([]))]))]
        for call in calls {
            let reply = await server.answerRelay(authorization: nil, pathKey: made["key"].string, userAgent: "Fixture", protocolVersion: nil,
                body: try call.encodedJSON(), cancellation: .init())
            XCTAssertEqual(reply.status, 200); XCTAssertLessThan(reply.body.count, 1_048_576)
            let result = try NativeRPCValue.parseJSON(reply.body)["result"], blocks = result["content"].elements ?? []
            XCTAssertNotEqual(result["isError"], .bool(true)); XCTAssertEqual(blocks.map { $0["type"].string }, ["text", "image"])
            XCTAssertEqual(blocks.last?["mimeType"], .string("image/jpeg"))
            let jpeg = try XCTUnwrap(Data(base64Encoded: blocks.last?["data"].string ?? "")), sent = try size(jpeg), facts = result["structuredContent"]
            XCTAssertEqual(sent.type, "public.jpeg"); XCTAssertEqual(sent.height, 1_280); XCTAssertEqual(Double(sent.width), 589, accuracy: 1)
            XCTAssertEqual(facts["path"], .string(file.path)); XCTAssertEqual(facts["width"], .number(1_206)); XCTAssertEqual(facts["height"], .number(2_622))
            XCTAssertEqual(facts["pictureSent"]["width"], .number(Double(sent.width))); XCTAssertEqual(facts["pictureSent"]["height"], .number(1_280))
            XCTAssertTrue(facts["note"].string?.contains("made smaller from 1206 x 2622") == true)
            XCTAssertTrue(blocks.first?["text"].string?.contains("made smaller from 1206 x 2622") == true)
        }
        let rows = await log.tail()
        XCTAssertEqual(rows.count, 2)
        for row in rows { XCTAssertEqual(row["tool"], .string("devices.screenshot")); XCTAssertLessThan(row.compact.utf8.count, 4_096); XCTAssertFalse(row.compact.contains("image/jpeg")) }
        await door.stop()
    }
    func testASessionOnThisMacAndHootKeepTodaysAnswerAndASessionElsewhereGetsThePicture() async throws {
        let file = try png(300, 200, in: folder()), value = shot(file.path, 300, 200)
        let here: [BackendDeckCoreSecurityCaller] = [.local, .init(kind: .session, tiers: [.read], sessionID: "s1"), .init(kind: .session, tiers: [.read], sessionID: "s1", machineID: "")]
        for id in BackendDeckCoreAnswerPicture.tools {
            for caller in here {
                let result = try await answer(id, value: value, caller: caller)
                XCTAssertEqual(result["content"].elements?.count, 1); XCTAssertEqual(result["structuredContent"], value)
            }
            let far = try await answer(id, value: value, caller: .init(kind: .session, tiers: [.read], sessionID: "s1", machineID: "server-1"))
            XCTAssertEqual(far["content"].elements?.count, 2)
            // A small screen is sent at its own size, and nothing claims it was made smaller.
            let sent = try size(XCTUnwrap(Data(base64Encoded: far["content"].elements?.last?["data"].string ?? "")))
            XCTAssertEqual(sent.width, 300); XCTAssertEqual(sent.height, 200)
            XCTAssertEqual(far["structuredContent"]["pictureSent"], .missing); XCTAssertFalse(far["structuredContent"]["note"].string?.contains("smaller") == true)
        }
        let other = try await answer("devices.tree", value: value, caller: .init(kind: .key, tiers: [.read]))
        XCTAssertEqual(other["content"].elements?.count, 1); XCTAssertEqual(other["structuredContent"], value)
    }
    func testNoiseStaysUnderTheLimitAndSeeThroughBecomesWhite() throws {
        let root = try folder(), hard = try XCTUnwrap(BackendDeckCoreAnswerPicture.read(png(1_600, 1_600, noise: true, in: root).path))
        XCTAssertLessThanOrEqual(hard.jpeg.count, BackendDeckCoreAnswerPicture.maximumBytes)
        XCTAssertLessThanOrEqual(max(hard.width, hard.height), BackendDeckCoreAnswerPicture.longestSide)
        let clear = try XCTUnwrap(BackendDeckCoreAnswerPicture.read(png(16, 16, clear: true, in: root).path))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(clear.jpeg as CFData, nil)), image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let first = try XCTUnwrap(image.dataProvider?.data as Data?).first
        XCTAssertGreaterThan(first ?? 0, 250)
    }
    func testAMissingFileAndAPDFSayThatNoPictureCameAndStillGiveThePath() async throws {
        let caller = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read]), gone = try folder().appendingPathComponent("gone.png").path
        let missing = try await answer("browser.screenshot", value: shot(gone, 10, 10), caller: caller)
        XCTAssertNotEqual(missing["isError"], .bool(true)); XCTAssertEqual(missing["content"].elements?.count, 1)
        XCTAssertEqual(missing["structuredContent"]["path"], .string(gone))
        XCTAssertTrue(missing["structuredContent"]["note"].string?.contains("could not be put into this answer") == true)
        let pdf = try await answer("browser.screenshot", value: shot(gone, 10, 10).setting("format", .string("pdf")), caller: caller)
        XCTAssertEqual(pdf["content"].elements?.count, 1); XCTAssertTrue(pdf["structuredContent"]["note"].string?.contains("leave format out") == true)
    }
}
