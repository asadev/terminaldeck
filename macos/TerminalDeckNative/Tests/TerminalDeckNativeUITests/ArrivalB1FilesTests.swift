import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@Suite(.serialized)
@MainActor
final class ArrivalB1FilesTests {
  @Test(arguments: ["build", "dist", "out", ".lock", "work.lock", "logs", "history.log"])
  func projectOwnedGeneratedLookingContentTravels(name: String) async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write(name, text: "project content")
    let result = try await rig.scan()
    #expect(result.complete)
    #expect(result.files.contains { $0.entry.path?.segments == [name] })
    #expect(result.exclusions.isEmpty)
  }

  @Test func anActualSystemOwnerCanExcludeItsOwnOutput() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("build/cache.bin", text: "owned by the synthetic build owner")
    let result = try await rig.scan(ownership: { path, _ in path.segments.first == "build" ? .madeHere("build-system") : .content })
    #expect(result.complete)
    #expect(result.files.isEmpty)
    #expect(result.exclusions.count == 1)
    #expect(result.exclusions.first?.category == "build-system")
  }

  @Test func codeKeysAndChatsStayDisjointFromProjectFiles() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    for name in ["repository", "private.key", "raw-chat", "ordinary.txt"] { try rig.write(name, text: name) }
    let result = try await rig.scan(ownership: { path, _ in
      switch path.segments.last {
      case "repository": return .code
      case "private.key": return .delegatedKey
      case "raw-chat": return .chat
      default: return .content
      }
    })
    #expect(result.complete)
    #expect(result.delegated.count == 3)
    #expect(result.files.count == 1)
    #expect(result.files.first?.entry.path?.segments == ["ordinary.txt"])
  }

  @Test func missingRootIsFailedCoverage() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try FileManager.default.removeItem(at: rig.folder)
    let result = try await rig.scan()
    #expect(!result.complete)
    #expect(result.failures.contains("root_unverified"))
  }

  @Test func unreadableDirectoryIsNeverVerifiedEmpty() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    let result = try await rig.scan(unreadable: true)
    #expect(!result.complete)
    #expect(result.files.isEmpty)
    #expect(throws: CloudFailure.unavailable) { _ = try result.inventory(kind: "project-folders") }
  }

  @Test func emptyRealRootHasExplicitCompleteZero() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    let result = try await rig.scan()
    #expect(result.complete)
    let inventory = try result.inventory(kind: "project-folders")
    #expect(inventory.count.value == 0)
  }

  @Test func unknownOwnershipMakesCoverageIncomplete() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("work.txt", text: "work")
    let result = try await rig.scan(ownership: { _, _ in throw ArrivalFailure.unavailable })
    #expect(!result.complete)
    #expect(result.files.isEmpty)
  }

  @Test func aMarkedFileIsNotRecaptured() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("work.txt", text: "work")
    try await rig.owner.withArrivalFileEdit { owner in
      try owner.deleteState().putMark(.init(place: "work.txt", mark: .notOnThisMac, at: 123))
    }
    let result = try await rig.scan()
    #expect(result.complete)
    #expect(result.files.isEmpty)
    let mark = try await rig.owner.localMark(path: "work.txt")
    #expect(mark == .notOnThisMac)
  }

  @Test func localOnlyMarkSurvivesNewRemoteContent() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("work.txt", text: "work")
    try await rig.owner.withArrivalFileEdit { owner in
      try owner.deleteState().putMark(.init(place: "work.txt", mark: .onlyOnThisMac, at: 123))
    }
    let custody = try await rig.owner.arrivalFileCustody()
    #expect(try custody.disposition(place: "work.txt") == .onlyOnThisDevice)
    #expect(try custody.disposition(place: "work.txt") == .onlyOnThisDevice)
  }

  @Test func handMissingKnownFileGetsADurableLocalMark() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("work.txt", text: "work")
    _ = try await rig.scan()
    try FileManager.default.removeItem(at: rig.folder.appendingPathComponent("work.txt"))
    let custody = try await rig.owner.arrivalFileCustody()
    let answer = try custody.disposition(place: "work.txt", destination: rig.folder.appendingPathComponent("work.txt"), registeredRoot: rig.folder)
    #expect(answer == .notOnThisDevice)
    let again = try await rig.owner.arrivalFileCustody()
    #expect(try again.disposition(place: "work.txt") == .notOnThisDevice)
  }

  @Test func missingWholeRootDoesNotMintItemMarks() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("work.txt", text: "work")
    _ = try await rig.scan()
    try FileManager.default.removeItem(at: rig.folder)
    let custody = try await rig.owner.arrivalFileCustody()
    #expect(throws: Error.self) {
      _ = try custody.disposition(place: "work.txt", destination: rig.folder.appendingPathComponent("work.txt"), registeredRoot: rig.folder)
    }
    #expect(try custody.disposition(place: "work.txt") == .required)
  }

  @Test func freshDeviceChoicesStartOnAndDoNotCopyOldMarks() throws {
    let first = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let second = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
    #expect(NativeCloudSyncChoices.isOn(.projects, dataRoot: first))
    #expect(NativeCloudSyncChoices.isOn(.instructionFiles, dataRoot: second))
    #expect(!FileManager.default.fileExists(atPath: first.path))
    #expect(!FileManager.default.fileExists(atPath: second.path))
  }

  @Test func damagedRegistryDoesNotBecomeAnEmptyProjectList() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    let file = rig.temp.appendingPathComponent("projects.json")
    try Data("{damaged".utf8).write(to: file)
    let registry = BackendPROJRegistry(fileURL: file, writable: false)
    await #expect(throws: Error.self) { try await registry.arrivalW1RegisteredRoots(lifetime: CloudArrivalWriteLifetime()) }
  }

  @Test func absentRegistryHasOnlyTheVerifiedIndependentPlaceholder() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    let registry = BackendPROJRegistry(fileURL: rig.temp.appendingPathComponent("new-projects.json"), writable: false)
    let inventory = try await NativeArrivalW1ProjectsOwners.inventory(registry: registry, additionalRoots: [],
      coverage: [.init(projectId: nil, kind: "project-folders"), .init(projectId: nil, kind: "rules")], lifetime: CloudArrivalWriteLifetime())
    #expect(inventory.projects.isEmpty)
    #expect(inventory.roots.isEmpty)
    #expect(inventory.coverage.contains(.init(projectId: nil, kind: "project-folders")))
  }

  @Test func changedMappingRevisionRefusesExportAndProjection() throws {
    let revision = Mutex(1)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: "/synthetic/home")],
      inspect: { _ in .ordinary }, entries: { _ in [] }, validateCurrent: {
        guard revision.withLock({ $0 }) == 1 else { throw CloudFailure.versionChanged }
      })
    let path = try paths.export("/synthetic/home/work.txt")
    revision.withLock { $0 = 2 }
    #expect(throws: CloudFailure.versionChanged) { _ = try paths.project(path) }
    #expect(throws: CloudFailure.versionChanged) { _ = try paths.export("/synthetic/home/work.txt") }
  }

  @Test func mappingChangeMidScanMakesTheScanIncomplete() async throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try rig.write("first.txt", text: "first")
    try rig.write("second.txt", text: "second")
    let reads = Mutex(0)
    let result = try await rig.scan(ownership: { _, _ in
      let changed = reads.withLock { value in value += 1; return value > 1 }
      if changed { throw CloudFailure.versionChanged }
      return .content
    })
    #expect(!result.complete)
  }

  @Test func longestRegisteredRootWinsPortableExport() throws {
    let outer = try PortablePath(anchor: .project, projectId: "outer", rootId: "outer-root")
    let inner = try PortablePath(anchor: .project, projectId: "inner", rootId: "inner-root")
    let paths = try BackendArrivalPaths(anchors: [.init(identity: outer, localPath: "/fixture/project"),
      .init(identity: inner, localPath: "/fixture/project/nested")], inspect: { _ in .ordinary }, entries: { _ in [] })
    let path = try paths.export("/fixture/project/nested/notes.txt")
    #expect(path.projectId == "inner")
    #expect(path.segments == ["notes.txt"])
  }

  @Test func pathWithSpacesIsOneQuotedHookArgument() throws {
    let value = "/fixture/Terminal Deck/hook/hook-endpoint.conf"
    #expect(try BackendArrivalPaths.quoteArgument(value, syntax: .posixArgv) == "'" + value + "'")
  }

  @Test func unknownExternalRootCannotBecomeAProject() throws {
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: "/fixture/home")])
    #expect(throws: ArrivalPathFailure.unknownRoot) { _ = try paths.export("/unregistered/personal/file") }
  }

  @Test func oldHostWithoutTheOptionalExclusionCapabilityIsUnavailable() {
    #expect(throws: NativeArrivalB1Files.Missing.hostedFileAuthority) { try NativeArrivalB1Files.requireHostedFileAuthority(.object([])) }
  }

  @Test func explicitHostExclusionCapabilityIsAccepted() throws {
    try NativeArrivalB1Files.requireHostedFileAuthority(.object([.init("arrivalFileWriterLocks", .bool(true))]))
  }

  @Test func unactivatedRegistrationCannotConstructAParallelOwner() async throws {
    let running = NativeCloudBrainRegistration.Running()
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await running.arrivalBindingOwners(subjectHash: String(repeating: "a", count: 64), lifetime: CloudArrivalWriteLifetime())
    }
  }

  @Test func missingRetainedPathOwnerDoesNotCreateAPathStore() throws {
    let subject = CloudSubject(issuer: "https://b1.invalid", sub: "90000000-0000-4000-8000-000000000010")
    #expect(throws: ArrivalFailure.unavailable) {
      _ = try BackendCloudBrainPaths.arrivalRetained(subject: subject, deviceId: "90000000-0000-4000-8000-000000000011")
    }
  }

  @Test func damagedLocalChoicesAreUnavailableRatherThanAllOn() throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    let file = NativeCloudSyncChoices.file(dataRoot: rig.temp)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("broken choices".utf8).write(to: file)
    #expect(throws: Error.self) { _ = try NativeArrivalB1Files.currentChoices(rig.temp) }
  }

  @Test func actualOffChoiceIsReadWithoutChangingTheCloudCatalog() throws {
    let rig = try ScanFixture()
    defer { rig.remove() }
    try CloudSyncChoices(off: [.projects]).save(NativeCloudSyncChoices.file(dataRoot: rig.temp))
    let choices = try NativeArrivalB1Files.currentChoices(rig.temp)
    #expect(!choices.isOn(.projects))
    #expect(choices.isOn(.instructionFiles))
  }

  private final class ScanFixture: @unchecked Sendable {
    let temp: URL, folder: URL
    let owner: BackendCloudFolder
    static let device = "90000000-0000-4000-8000-000000000020"
    init() throws {
      temp = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b1-scan-" + UUID().uuidString, isDirectory: true)
      folder = temp.appendingPathComponent("registered", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      owner = try BackendCloudFolder(deviceId: Self.device, folder: folder,
        stateRoot: temp.appendingPathComponent("state"), versionsRoot: temp.appendingPathComponent("versions"), everyMacUnderstands: { true },
        arrivalLocks: .init(directory: temp.appendingPathComponent("locks")))
    }
    func remove() { try? FileManager.default.removeItem(at: temp) }
    func write(_ relative: String, text: String) throws {
      let file = folder.appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    func scan(unreadable: Bool = false,
      ownership: @escaping @Sendable (PortablePath, BackendArrivalProjects.Node) throws -> BackendArrivalProjects.Ownership = { _, _ in .content }) async throws -> BackendArrivalProjects.Result {
      let root = try BackendArrivalProjects.Root(sourceId: "project/fixture/root", local: folder,
        path: PortablePath(anchor: .project, projectId: "fixture", rootId: "root"))
      let custody = try await owner.arrivalFileCustody(), disk = BackendArrivalProjects.Disk.local
      let sourceDisk = BackendArrivalProjects.Disk(node: disk.node, children: { url in
        if unreadable { throw ArrivalFailure.unavailable }
        return try disk.children(url)
      }, hash: disk.hash, link: disk.link, verifyRoot: disk.verifyRoot)
      let recordPlaces = Mutex<[String: String]>([:])
      let ports = BackendArrivalProjects.Ports(disk: sourceDisk, ownership: ownership, protect: { .init(storageClass: .brain, content: .file($0.local)) },
        version: { record, fingerprint, stamp in
          guard let place = recordPlaces.withLock({ $0[record] }) else { throw ArrivalFailure.unavailable }
          return try custody.version(record: record, fingerprint: fingerprint, stamp: stamp, place: place)
        }, portableLink: { _, _ in throw ArrivalPathFailure.unsafeParent }, disposition: { candidate in
          let place = candidate.path.segments.joined(separator: "/")
          recordPlaces.withLock { $0[candidate.recordId] = place }
          return try custody.disposition(place: place)
        })
      return try owner.arrivalExclusion.withExclusive {
        BackendArrivalProjects.scanOwned(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
      }
    }
  }
}
