import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct ReleasedProjectFoldersArrivalTests {
  @Test func projectFoldersArriveAfterCleanMacSignInIncludingOtherRootsLooseFilesHiddenFoldersAndLinks() async throws {
    let clock = CloudLeanFixture.Clock()
    let a = try await ProjectFoldersTests.side(CloudLeanFixture.deviceA, clock: clock)
    let b = try await ProjectFoldersTests.side(CloudLeanFixture.deviceB, clock: clock)
    defer { ProjectFoldersTests.cleanup(a, b) }
    let f = try CloudFolderFixture(); defer { f.close() }
    let first = a.home.appendingPathComponent("Work/Project")
    let external = a.mac.root.appendingPathComponent("external-drive/Project")
    for root in [first, external] {
      try FileManager.default.createDirectory(at: root.appendingPathComponent(".private-notes"), withIntermediateDirectories: true)
      try Data((root == first ? "first" : "second").utf8).write(to: root.appendingPathComponent("root.txt"))
      try Data([0, 255, 1]).write(to: root.appendingPathComponent(".private-notes/image.bin"))
      try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("latest").path, withDestinationPath: "root.txt")
      try FileManager.default.createDirectory(at: root.appendingPathComponent(".claude/skills/root-skill"), withIntermediateDirectories: true)
      try Data((root == first ? "first rules" : "second rules").utf8).write(to: root.appendingPathComponent(".claude/skills/root-skill/SKILL.md"))
    }
    _ = try await a.registry.save(PROJProject(id: "deck", name: "Deck", folders: [first.path, external.path]))
    let startedA = try await CloudLeanFixture.start(a.adapters, on: a.mac)
    _ = try await CloudLeanFixture.start(b.adapters, on: b.mac)
    #expect(try await b.registry.projects().allSatisfy { $0.id != "deck" })
    try await CloudLeanFixture.deliver(startedA.sent, from: a.mac.device, to: b.adapter)
    let rootsA = BackendCloudProjectFolderRoots(registry: a.registry, folders: a.folders, file: a.mac.root.appendingPathComponent("roots.json"))
    let rootsB = BackendCloudProjectFolderRoots(registry: b.registry, folders: b.folders, file: b.mac.root.appendingPathComponent("roots.json"))
    let mappedA = try await rootsA.roots()
    let ownerA = try BackendCloudFolder(deviceId: f.deviceA, folder: f.base.appendingPathComponent("a/unused"),
      stateRoot: f.base.appendingPathComponent("a/state"), kind: .projectFolders, roots: .init(many: mappedA),
      everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
    let ownerB = try BackendCloudFolder(deviceId: f.deviceB, folder: f.base.appendingPathComponent("b/unused"),
      stateRoot: f.base.appendingPathComponent("b/state"), kind: .projectFolders, roots: .init(many: try await rootsB.roots()),
      everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
    await ownerB.setRootsResolver { try await rootsB.resolve($0) }
    let bootFixture = try CloudBootFilesFixture(); defer { bootFixture.close() }
    let bootA = try await bootFixture.mac("a", device: f.deviceA,
      places: BackendCloudProjectFolderRoots.bootPlaces(projects: try await a.registry.projects(), roots: mappedA))
    let bootB = try await bootFixture.mac("b", device: f.deviceB,
      places: BackendCloudProjectFolderRoots.bootPlaces(projects: try await b.registry.projects(), roots: try await rootsB.roots()))
    await bootB.setAutoAccept(true)
    await bootB.setProjectResolver { project, root in
      let key = BackendCloudProjectFolderRoots.key(project: project, root: root)
      guard let destination = try await rootsB.resolve([key])[key] else { return nil }
      return .init(kind: .project, identity: root, root: destination, chosen: true, projectID: project, rootID: root)
    }
    try await CloudBootFilesFixture.apply(bootB, try await CloudBootFilesFixture.snapshot(bootA).operations, device: f.deviceA)
    try await ownerA.markCloudRead(); try await ownerB.markCloudRead()
    try await f.settle(ownerA)
    var cursor: String?
    let sent = try await f.send(ownerA, device: f.deviceA, to: ownerB, cursor: &cursor)
    #expect(!sent.isEmpty && sent.allSatisfy { $0.domain == "project-folders" })
    let mappedB = try await rootsB.roots()
    #expect(mappedA.count == 2 && mappedB.count == 2)
    for (key, source) in mappedA {
      let target = try #require(mappedB[key])
      #expect(try Data(contentsOf: target.appendingPathComponent("root.txt")) == Data(contentsOf: source.appendingPathComponent("root.txt")))
      #expect(try Data(contentsOf: target.appendingPathComponent(".private-notes/image.bin")) == Data([0, 255, 1]))
      #expect(try Data(contentsOf: target.appendingPathComponent(".claude/skills/root-skill/SKILL.md")) == Data(contentsOf: source.appendingPathComponent(".claude/skills/root-skill/SKILL.md")))
      #expect(try FileManager.default.destinationOfSymbolicLink(atPath: target.appendingPathComponent("latest").path) == "root.txt")
      #expect(try Data(contentsOf: target.appendingPathComponent("latest")) == Data(contentsOf: target.appendingPathComponent("root.txt")))
    }
    #expect(try await b.project("deck")?.folders.count == 2)
    try await f.settle(ownerB)
    #expect(try await CloudFolderFixture.journal(ownerB).isEmpty)
    // Losing a complete root is never a removal, nor permission to remake it.
    let extra = try #require(mappedB.first { $0.key.count == 55 })
    try FileManager.default.removeItem(at: extra.value)
    _ = try await rootsB.resolve([extra.key])
    #expect(!FileManager.default.fileExists(atPath: extra.value.path))
  }

  @Test func projectLinkMetadataNeverFollowsAnOutsideTargetAndLiteralMetadataBytesStayFiles() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = ProjectFoldersTravelTests.Two(f: f)
    let literal = Data("TD-CLOUD-NODE\0".utf8) + Data([1, 2, 3])
    try t.write("a", "loose.bin", literal)
    try t.write("a", ".hidden/note.md", Data("hidden".utf8))
    try FileManager.default.createSymbolicLink(atPath: t.project("a").appendingPathComponent("outside").path, withDestinationPath: "/etc/passwd")
    let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
    try await f.settle(a)
    var cursor: String?
    _ = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
    #expect(t.data("b", "loose.bin") == literal)
    #expect(t.data("b", ".hidden/note.md") == Data("hidden".utf8))
    #expect(!FileManager.default.fileExists(atPath: t.project("b").appendingPathComponent("outside").path))
  }

  @Test func aLinkIsReplacedAndRemovedAsANodeWithoutTouchingItsTarget() throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let root = f.base.appendingPathComponent("root")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("one".utf8).write(to: root.appendingPathComponent("one"))
    try Data("two".utf8).write(to: root.appendingPathComponent("two"))
    let key = CloudProjectFoldersRules.key(projectId: "p"), roots = CloudFolderRoots(many: [CloudProjectFoldersRules.key(projectId: "p"): root])
    try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "one")
    guard case .file(let original) = CloudFolderDisk.read(roots, CloudProjectFoldersRules.linkPath(key: key, relative: "link")) else { Issue.record("missing link original"); return }
    let target = try PortablePath(anchor: .project, projectId: key, rootId: "primary", segments: ["two"])
    let replacement = try CloudWire.canonical(target)
    try CloudFolderDisk.write(roots, CloudProjectFoldersRules.linkPath(key: key, relative: "link"), bytes: replacement, expecting: CloudSecretsCrypto.hash(original))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("link").path) == "two")
    try CloudFolderDisk.remove(roots, CloudProjectFoldersRules.linkPath(key: key, relative: "link"), expecting: CloudSecretsCrypto.hash(replacement))
    #expect(try Data(contentsOf: root.appendingPathComponent("one")) == Data("one".utf8))
    #expect(try Data(contentsOf: root.appendingPathComponent("two")) == Data("two".utf8))
  }
}
