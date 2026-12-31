import XCTest
@testable import TerminalDeckBackend

/// 31 Dec: the doors named the app 1.0.0 to every assistant.
final class AppVersionToldTests: XCTestCase {
    func testTheBundlesOwnVersionComesFirst() {
        XCTAssertEqual(BackendAppVersion.read(bundle: "0.23.8", executable: nil), "0.23.8")
        XCTAssertEqual(BackendAppVersion.read(bundle: nil, executable: nil), "unknown")
        XCTAssertNotEqual(BackendAppVersion.current, "1.0.0")
    }
    func testAHelperInsideTheAppSaysTheAppsVersion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AppVersion-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Some App.app/Contents"), helpers = contents.appendingPathComponent("Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let facts = try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": "0.42.1"], format: .xml, options: 0)
        try facts.write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertEqual(BackendAppVersion.read(bundle: "", executable: helpers.appendingPathComponent("host")), "0.42.1")
        XCTAssertEqual(BackendAppVersion.read(bundle: nil, executable: root.appendingPathComponent("host")), "unknown")
    }
}
