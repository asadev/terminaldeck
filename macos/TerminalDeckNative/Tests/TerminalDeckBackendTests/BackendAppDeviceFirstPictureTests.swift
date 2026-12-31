import CoreGraphics
import Foundation
import ImageIO
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckBackend

/// A simulator is "started" when its screen shows (31 Dec 2026).
final class BackendAppDeviceFirstPictureTests: XCTestCase, @unchecked Sendable {
    /// Answers simctl; the pictures are taken in turn, nil being "no display".
    private actor Simctl: BackendAppSessionCommandExecuting {
        private var pictures: [Data?]
        private let booted: Bool
        private(set) var calls: [String] = []
        init(_ pictures: [Data?], booted: Bool = false) { self.pictures = pictures; self.booted = booted }
        func run(_ command: String, arguments: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int, maximumBytes: Int) -> BackendAppSessionCommandResult {
            calls.append(arguments[1])
            if arguments[1] == "boot", booted { return .init(stderr: "Unable to boot device in current state: Booted", exitCode: 149) }
            if arguments[1] == "io" {
                guard let picture = pictures.count > 1 ? pictures.removeFirst() : pictures[0] else {
                    return .init(stderr: "Device does not have a 'default' display port", exitCode: 1)
                }
                try? picture.write(to: URL(fileURLWithPath: arguments.last ?? ""))
            }
            return .init(exitCode: 0)
        }
        func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) {}
    }
    private func picture(home: Bool) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 300, height: 650, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 300, height: 650))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        if home { for row in 0..<6 { for column in 0..<4 { context.fill(CGRect(x: 20 + column * 70, y: 60 + row * 90, width: 50, height: 50)) } } }
        else { context.fill(CGRect(x: 125, y: 300, width: 50, height: 60)) }
        let data = NSMutableData(), target = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return data as Data
    }
    private func boot(_ simctl: Simctl) async -> NativeRPCValue {
        await BackendAppDevicePlatform(environment: [:], home: "/fixture", executor: simctl).boot("ios:" + UUID().uuidString)
    }

    func testStartedIsAnsweredWhenTheStartPictureIsGone() async throws {
        let simctl = Simctl([try picture(home: false), try picture(home: true)]), answer = await boot(simctl), calls = await simctl.calls
        XCTAssertEqual(answer["ok"].bool, true); XCTAssertEqual(answer["screen"].bool, true)
        XCTAssertEqual(calls, ["boot", "bootstatus", "io", "io"])
        XCTAssertNil(BackendDeckDeviceStart.note(answer))
        XCTAssertEqual(BackendDeckDeviceStart.note(answer.setting("screen", .bool(false))), BackendDeckDeviceStart.screenLater)
    }
    func testOneWithoutAScreenIsStartedOnceMore() async throws {
        let simctl = Simctl([nil, try picture(home: true)]), answer = await boot(simctl), calls = await simctl.calls
        XCTAssertEqual(answer["ok"].bool, true)
        XCTAssertEqual(calls, ["boot", "bootstatus", "io", "shutdown", "boot", "bootstatus", "io"])
    }
    func testTwiceWithoutAScreenIsNotLeftRunning() async {
        let simctl = Simctl([nil]), answer = await boot(simctl), calls = await simctl.calls
        XCTAssertEqual(answer["ok"].bool, false); XCTAssertTrue(answer["message"].string?.contains("without a screen") == true)
        XCTAssertEqual(calls.last, "shutdown"); XCTAssertEqual(calls.filter { $0 == "boot" }.count, 2)
    }
    func testOneSomebodyElseStartedIsNeverShutDown() async {
        let simctl = Simctl([nil], booted: true), answer = await boot(simctl), calls = await simctl.calls
        XCTAssertEqual(answer["ok"].bool, false); XCTAssertFalse(calls.contains("shutdown"))
    }
    func testTheListNeverCallsOneWithoutAScreenRunning() async throws {
        let on = BackendAppDeviceDiskSimulator(udid: UUID().uuidString, name: "iPhone", runtime: "", state: "ready")
        let off = BackendAppDeviceDiskSimulator(udid: UUID().uuidString, name: "Off", runtime: "", state: "shutdown")
        let simctl = Simctl([nil, try picture(home: true)]), screens = BackendAppDeviceScreens()
        let platform = BackendAppDevicePlatform(environment: [:], home: "/fixture", executor: simctl)
        let first = await screens.checked([on, off], platform: platform)
        XCTAssertEqual(first.map(\.state), ["offline", "shutdown"])
        let row = BackendAppDeviceInventoryParsing.diskEntry(first[0]), told = BackendDeckToolsMachinesDeviceRules.deviceRow(row)
        XCTAssertEqual(told["state"].string, "not answering"); XCTAssertEqual(told["usable"].bool, false)
        XCTAssertEqual(told["canShutDown"].bool, true); XCTAssertEqual(told["note"].string, BackendAppDeviceScreens.note)
        // Its screen came: running, and it is not looked at again in this start.
        for _ in 0..<2 { let next = await screens.checked([on, off], platform: platform); XCTAssertEqual(next.map(\.state), ["ready", "shutdown"]) }
        let calls = await simctl.calls
        XCTAssertEqual(calls, ["io", "bootstatus", "io"], "never shut down or started")
        // Shut down and started again: looked at anew.
        _ = await screens.checked([off], platform: platform); _ = await screens.checked([on], platform: platform)
        let after = await simctl.calls
        XCTAssertEqual(after.count, 4)
    }
}
