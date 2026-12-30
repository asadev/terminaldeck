import XCTest
@testable import TerminalDeckNativeCore

final class TranscriptListingScopeTests: XCTestCase {
    func testListingAndNewestRetainProjectAndSymlinkBoundaries() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/part53-test-scratch/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config"), project = root.appendingPathComponent("project").path
        let directory = config.appendingPathComponent("projects/" + NativeTranscriptPaths.encodeProjectPath(project))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let allowed = directory.appendingPathComponent("allowed.jsonl")
        try Data("{}\n".utf8).write(to: allowed)
        let outside = root.appendingPathComponent("outside.jsonl")
        try Data("{}\n".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("escape.jsonl"), withDestinationURL: outside)
        let scope = NativeTranscriptScope(configDirectory: config.path, projectFolders: [project])
        XCTAssertEqual(try NativeTranscriptPaths.listTranscripts(directory.path, scope: scope).map(\.sessionID), ["allowed"])
        XCTAssertEqual(try NativeTranscriptPaths.newest(project, scope: scope)?.path, NativeTranscriptPaths.canonical(allowed.path))
        let denied = NativeTranscriptScope(configDirectory: config.path, projectFolders: [])
        XCTAssertTrue(try NativeTranscriptPaths.listTranscripts(directory.path, scope: denied).isEmpty)
        XCTAssertThrowsError(try NativeTranscriptPaths.assertTranscript(outside.path, scope: scope))
    }

    /// A guest's fenced session can swap its own history folder for a link to the owner's. The Mac must not follow it.
    func testADeviceStoreLinkedToTheOwnersHistoryIsNoStore() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/device-store-test-scratch/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default, project = root.appendingPathComponent("project").path
        let encoded = NativeTranscriptPaths.encodeProjectPath(project)
        let owner = root.appendingPathComponent("owner/.claude/projects"), home = root.appendingPathComponent("remote/device-home/guest")
        let config = home.appendingPathComponent(".claude"), store = config.appendingPathComponent("projects")
        for (folder, name) in [(owner, "owners"), (store, "guests")] {
            try files.createDirectory(at: folder.appendingPathComponent(encoded), withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: folder.appendingPathComponent(encoded + "/" + name + ".jsonl"))
        }
        let scope = NativeTranscriptScope(configDirectory: config.path, projectFolders: [project])
        XCTAssertEqual(try NativeTranscriptPaths.newest(project, scope: scope)?.sessionID, "guests")

        func refused(_ what: String) throws {
            XCTAssertNil(try NativeTranscriptPaths.newest(project, scope: scope), what)
            XCTAssertTrue(try NativeTranscriptPaths.approvedRoots(scope).isEmpty, what)
            XCTAssertThrowsError(try NativeTranscriptPaths.assertTranscript(owner.appendingPathComponent(encoded + "/owners.jsonl").path, scope: scope), what)
        }
        try files.removeItem(at: store)
        try files.createSymbolicLink(at: store, withDestinationURL: owner)
        try refused("projects is a link")
        try files.removeItem(at: config)
        try files.createSymbolicLink(at: config, withDestinationURL: owner.deletingLastPathComponent())
        try refused(".claude is a link")
        try files.removeItem(at: home)
        try files.createSymbolicLink(at: home, withDestinationURL: root.appendingPathComponent("owner"))
        try refused("the whole home is a link")
    }
}
