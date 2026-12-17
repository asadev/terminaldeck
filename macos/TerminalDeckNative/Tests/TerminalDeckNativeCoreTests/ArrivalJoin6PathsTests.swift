import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalJoin6PathsTests {
  @Test func repositoryScanPreservesVerifiedSystemAlias() async throws {
    let name = "arrival-join6-" + UUID().uuidString.lowercased()
    let physical = URL(fileURLWithPath: "/private/tmp/" + name, isDirectory: true)
    let alias = URL(fileURLWithPath: "/tmp/" + name, isDirectory: true)
    try FileManager.default.createDirectory(at: physical.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: physical) }
    let found = try await ArrivalRepositoryNativeFiles().repositoryCandidates(in: alias)
    #expect(found.map(\.path) == [alias.path])
  }

  @Test func repositoryScanRefusesProjectControlledRootSymlink() async throws {
    let folder = URL(fileURLWithPath: "/private/tmp/arrival-join6-" + UUID().uuidString.lowercased(), isDirectory: true)
    let target = folder.appendingPathComponent("target", isDirectory: true)
    let link = folder.appendingPathComponent("link", isDirectory: true)
    try FileManager.default.createDirectory(at: target.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    await #expect(throws: (any Error).self) {
      try await ArrivalRepositoryNativeFiles().repositoryCandidates(in: link)
    }
  }

  @Test func pathProjectionKeepsTheRegisteredSystemAliasSpelling() throws {
    let name = "arrival-join6-" + UUID().uuidString.lowercased()
    let physical = URL(fileURLWithPath: "/private/tmp/" + name, isDirectory: true)
    let alias = "/tmp/" + name
    try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: physical) }
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: alias)])
    #expect(try paths.project(PortablePath(anchor: .home, segments: ["file"])) == alias + "/file")
  }

  @Test func pathProjectionStillRejectsAnOwnerRootSymlink() throws {
    let folder = URL(fileURLWithPath: "/private/tmp/arrival-join6-" + UUID().uuidString.lowercased(), isDirectory: true)
    let target = folder.appendingPathComponent("target", isDirectory: true)
    let link = folder.appendingPathComponent("link", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: link.path)])
    #expect(throws: ArrivalPathFailure.unsafeParent) {
      try paths.project(PortablePath(anchor: .home, segments: ["file"]))
    }
  }

}
