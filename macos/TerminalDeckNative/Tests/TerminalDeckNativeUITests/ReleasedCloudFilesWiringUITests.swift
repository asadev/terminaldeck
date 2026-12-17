import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

@MainActor
struct ReleasedCloudFilesWiringUITests {
  @Test func existingProjectSettingsKeepTravellingUntilTheReleasedSealedOwnerCanActuallyUseThem() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-released-settings-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("project/.claude"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("project/.claude/settings.json")
    try Data("{\"model\":\"one\"}".utf8).write(to: file)
    let boot = try BackendCloudBootFiles(deviceId: UUID().uuidString.lowercased(), stateRoot: root.appendingPathComponent("state"))
    let subject = UUID().uuidString
    await NativeCloudAISettings.attachBoot(boot, subjectHash: subject)
    try await boot.setPlaces([.init(kind: .project, identity: "project", root: root.appendingPathComponent("project"), chosen: true)])
    let first = try await boot.localChange(after: nil)
    #expect(first != nil, "The existing project-settings route still captures while saved passwords are unavailable.")
    var cursor = first?.cursor
    while let next = try await boot.localChange(after: cursor) { cursor = next.cursor }
    await NativeCloudAISettings.setAvailable(true, subjectHash: subject)
    try Data("{\"model\":\"two\"}".utf8).write(to: file)
    try await boot.refresh()
    #expect(try await boot.localChange(after: cursor) == nil)
    await NativeCloudAISettings.setAvailable(false, subjectHash: subject)
    try Data("{\"model\":\"three\"}".utf8).write(to: file)
    try await boot.refresh()
    #expect(try await boot.localChange(after: cursor) != nil)
    NativeCloudAISettings.detachBoot(boot)
  }
}
