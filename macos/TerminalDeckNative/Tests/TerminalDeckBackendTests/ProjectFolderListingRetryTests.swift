import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec (SV2): the save of the project list failed once while an extra folder arrived. Its files came, the project
/// never listed the folder, and nothing tried again.
@Suite("Project folders: an extra folder the project list could not take is listed at a later look")
struct ProjectFolderListingRetryTests {
  @Test func theFilesGoOnAndTheListingIsTriedAtEveryLookUntilItIsDone() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let list = f.url("b/registry.json"), map = f.url("b/root-map.json"), main = try f.folder("b/listing-project")
    let registry = BackendPROJRegistry(fileURL: list)
    let project = "listing-" + UUID().uuidString.lowercased()
    _ = try await registry.save(.init(id: project, name: "Project", folders: [main.path]))
    // A map written before this change still reads.
    try Data(#"{"extra":{},"primary":{}}"#.utf8).write(to: map)
    let roots = BackendCloudProjectFolderRoots(registry: registry, folders: nil, file: map)
    _ = try await roots.roots()
    let root = UUID().uuidString.lowercased(), key = BackendCloudProjectFolderRoots.key(project: project, root: root)
    let lines = ArriveRelLines()
    CloudSyncDiagnostics.shared.setSink { lines.add($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    func said(_ part: String) -> Int { lines.all.filter { $0.contains(project) && $0.contains(part) }.count }
    func folders(_ registry: BackendPROJRegistry) async throws -> [String] {
      try await registry.projects().first { $0.id == project }?.folders ?? []
    }
    let before = try await folders(registry)
    #expect(before.count == 1)

    // The project list is busy: another writer holds its lock.
    let writer = open(list.path + ".arrival-writer.lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(writer >= 0 && flock(writer, LOCK_EX | LOCK_NB) == 0)
    let target = try #require(try await roots.resolve([key])[key], "the files have their folder")
    #expect(CloudProjectFoldersRules.realFolder(target))
    #expect(try await roots.roots()[key] == target)
    _ = try await roots.resolve([key])
    #expect(try await folders(registry) == before)
    #expect(said("could not list") == 1, "one line, not one at every look")

    // The app starts again while the list is still busy: the note is kept, no second line.
    let again = BackendCloudProjectFolderRoots(registry: registry, folders: nil, file: map)
    #expect(try await again.roots()[key] == target)
    #expect(said("could not list") == 1 && said("now lists") == 0)

    // The list is free: the next look lists it, once.
    _ = flock(writer, LOCK_UN); close(writer)
    _ = try await again.roots()
    #expect(try await folders(registry).contains(target.path))
    #expect(said("now lists") == 1)

    // He takes the folder off the project: no later look, and no later start, puts it back.
    var current = try #require(try await registry.projects().first { $0.id == project })
    current.folders.removeAll { $0 == target.path }
    _ = try await registry.save(current)
    _ = try await again.roots(); _ = try await again.resolve([key])
    _ = try await BackendCloudProjectFolderRoots(registry: registry, folders: nil, file: map).roots()
    #expect(try await folders(registry) == before)
    #expect(said("now lists") == 1)
  }
}
