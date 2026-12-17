import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@Suite(.serialized)
@MainActor
final class ArrivalB1FileAuthorityTests {
  @Test func constructionDoesNotOpenItsLockDirectory() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    _ = BackendArrivalB1FileAuthority.Locks(directory: path)
    #expect(!FileManager.default.fileExists(atPath: path.path))
  }

  @Test func missingSourceRefusesBeforeCreatingLocks() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let authority = BackendArrivalB1FileAuthority(locks: rig.locks, source: { _ in throw ArrivalFailure.unavailable },
      destination: { _, _ in throw ArrivalFailure.unavailable }, repository: { _, _ in throw ArrivalFailure.unavailable })
    #expect(throws: ArrivalFailure.unavailable) { try authority.withCapture(sourceId: "missing") {} }
    #expect(!FileManager.default.fileExists(atPath: rig.locks.directory.path))
  }

  @Test func ordinaryEditAndArrivalRenameShareTheActualFolderGate() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let ready = AsyncStream<Void>.makeStream(), release = Barrier()
    let edit = Task {
      try await rig.owner.withArrivalFileEdit {
        try Data("ordinary edit".utf8).write(to: rig.file, options: .atomic)
        ready.continuation.yield(())
        await release.wait()
      }
    }
    for await _ in ready.stream { break }
    let authority = rig.authority()
    let entry = try rig.entry("arrival")
    #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      try authority.withPlacement(entry: entry, destination: rig.file, lifetime: rig.account) {
        try Data("arrival".utf8).write(to: rig.file, options: .atomic)
        return rig.receipt(entry)
      }
    }
    let after = try Data(contentsOf: rig.file)
    #expect(after == Data("ordinary edit".utf8))
    await release.open()
    try await edit.value
  }

  @Test(arguments: [false, true]) func activeRootReservationExcludesBothOverlapDirections(descendant: Bool) throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let child = rig.folder.appendingPathComponent("child", isDirectory: true)
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    let session = try rig.locks.reserve([descendant ? child : rig.folder], arrival: false)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) {
      _ = try rig.locks.reserve([descendant ? rig.folder : child], arrival: true)
    }
    withExtendedLifetime(session) {}
  }

  @Test func unrelatedSessionDoesNotBlockAnotherRoot() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let other = rig.temp.appendingPathComponent("unrelated", isDirectory: true)
    let session = try rig.locks.reserve([other], arrival: false)
    let arrival = try rig.locks.reserve([rig.folder], arrival: true)
    withExtendedLifetime((session, arrival)) {}
  }

  @Test func multiRootLockOrderIsIndependentOfInputOrder() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let a = rig.folder.appendingPathComponent("a"), b = rig.folder.appendingPathComponent("b")
    let first: [String]
    do { let lease = try rig.locks.reserve([a, b], arrival: true); first = lease.orderedKeys }
    let second = try rig.locks.reserve([b, a], arrival: true)
    #expect(first == second.orderedKeys)
    #expect(first == first.sorted())
  }

  @Test func releasingReservationReleasesEveryRoot() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let a = rig.folder.appendingPathComponent("a"), b = rig.folder.appendingPathComponent("b")
    do { _ = try rig.locks.reserve([a, b], arrival: true) }
    let writer = try rig.locks.reserve([b], arrival: false)
    withExtendedLifetime(writer) {}
  }

  @Test func symlinkAliasesUseTheSameOSReservation() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let alias = rig.temp.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: rig.folder)
    let session = try rig.locks.reserve([alias], arrival: false)
    #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try rig.locks.reserve([rig.file], arrival: true) }
    withExtendedLifetime(session) {}
  }

  @Test func accountCancellationAfterOwnerAcquisitionPreventsPublish() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let authority = rig.authority(check: { rig.account.invalidate() })
    let entry = try rig.entry("arrival")
    #expect(throws: CancellationError.self) {
      try authority.withPlacement(entry: entry, destination: rig.file, lifetime: rig.account) {
        try Data("arrival".utf8).write(to: rig.file)
        return rig.receipt(entry)
      }
    }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func attachmentCancellationAfterAcquisitionPreventsPublish() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let authority = rig.authority(check: { rig.attachment.invalidate() })
    let entry = try rig.entry("arrival")
    #expect(throws: CancellationError.self) {
      try authority.withPlacement(entry: entry, destination: rig.file, lifetime: rig.account) {
        try Data("arrival".utf8).write(to: rig.file)
        return rig.receipt(entry)
      }
    }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func aDifferentAccountLifetimeCannotBorrowTheBinding() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("arrival")
    #expect(throws: ArrivalFailure.identityMismatch) {
      try rig.authority().withPlacement(entry: entry, destination: rig.file, lifetime: CloudArrivalWriteLifetime()) { rig.receipt(entry) }
    }
  }

  @Test func nestedFinalScopesDoNotReacquireTheSameLifetime() throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let result = try BackendArrivalB1FileAuthority.withMutation(account: account, attachment: attachment) {
      try BackendArrivalB1FileAuthority.withMutation(account: account, attachment: attachment) { 42 }
    }
    #expect(result == 42)
  }

  @Test func taskLocalPresenceAloneDoesNotBypassRevocation() throws {
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    #expect(throws: CancellationError.self) {
      try CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try BackendArrivalB1FileAuthority.withMutation(account: lifetime) {}
      }
    }
  }

  @Test func keeperFailureLeavesTheOldFileUntouched() async throws {
    let rig = try Fixture(brokenKeeper: true)
    defer { rig.remove() }
    let entry = try rig.entry("arrival"), files = try await rig.files()
    try await files.stage(entry: entry)
    try await files.write(entry: entry, offset: .zero, bytes: Data("arrival".utf8))
    await #expect(throws: Error.self) { try await files.verifyAndCommit(entry: entry) }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func realKeeperRetainsOldBytesBeforeTheFileRename() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("arrival"), files = try await rig.files()
    try await files.stage(entry: entry)
    try await files.write(entry: entry, offset: .zero, bytes: Data("arrival".utf8))
    let receipt = try await files.verifyAndCommit(entry: entry)
    #expect(receipt.rawSha256 == entry.rawSha256)
    let kept = BackendCloudVersionKeeper(root: rig.versions)
    let old = CloudSyncBytes.hash(Data("original".utf8))
    #expect(kept.content(kind: rig.owner.profile.keeperKind, sha256: old) == Data("original".utf8))
    #expect(try Data(contentsOf: rig.file) == Data("arrival".utf8))
  }

  @Test func independentReadbackDetectsChangedBytes() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let custody = try await rig.owner.arrivalFileCustody(), entry = try rig.entry("original")
    #expect(try custody.verify(entry, destination: rig.file))
    try Data("corruption".utf8).write(to: rig.file)
    #expect(try !custody.verify(entry, destination: rig.file))
  }

  @Test func ordinaryStoreWriteUsesTheSameKeeperAndReadback() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let old = CloudSyncBytes.hash(Data("original".utf8))
    try await rig.owner.storeWrite("note.txt", bytes: Data("edited".utf8), modified: nil, expecting: old)
    let kept = BackendCloudVersionKeeper(root: rig.versions)
    #expect(kept.content(kind: rig.owner.profile.keeperKind, sha256: old) == Data("original".utf8))
    #expect(try Data(contentsOf: rig.file) == Data("edited".utf8))
  }

  @Test func failedExpectedRevisionPreservesOrdinaryBytes() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    await #expect(throws: CloudFailure.versionChanged) {
      try await rig.owner.storeWrite("note.txt", bytes: Data("edited".utf8), modified: nil, expecting: String(repeating: "0", count: 64))
    }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func originalRevisionReplaysFromTheActualKeeper() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let custody = try await rig.owner.arrivalFileCustody(), fingerprint = CloudSyncBytes.hash(Data("fingerprint".utf8))
    let first = try custody.version(record: "file-original", fingerprint: fingerprint, stamp: 1234, place: "note.txt")
    let again = try custody.version(record: "file-original", fingerprint: fingerprint, stamp: 9999, place: "note.txt")
    #expect(first.id == again.id)
    #expect(first.parents == again.parents)
    #expect(again.modifiedAt == 1234)
  }

  @Test func oldStopCannotRemoveANewerGraphProjection() throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let bindings = BackendArrivalB1FileBindings(), old = UUID(), fresh = UUID()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [rig.folder], exclusion: rig.owner.arrivalExclusion, check: {})
    for id in [old, fresh] {
      bindings.install(.init(id: id, sources: ["folder": binding], destination: { _, _ in binding }, repository: { _, _ in binding }))
    }
    bindings.remove(old)
    #expect(try bindings.source("folder").roots == [rig.folder])
    bindings.remove(fresh)
    #expect(throws: ArrivalFailure.unavailable) { _ = try bindings.source("folder") }
  }

  @Test func actualFileDeletePersistsThePendingIntentAndKeepsOldBytes() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("original")
    let lease = try await rig.bindDeleteOwner(entry)
    guard let item = try await rig.owner.arrivalW8Item(entry) else { Issue.record("The actual owner did not route its file"); return }
    let actor = CloudDeleteActor(by: .ai, mac: Fixture.device, macName: "Synthetic Mac", session: "synthetic-ai-session", agent: "Synthetic agent", at: 2_000_000_000_001, group: UUID().uuidString.lowercased())
    let answer = try await rig.owner.arrivalW8Perform(.delete([item], [entry], .everywhere, actor), lease: lease)
    guard case .group(let group) = answer else { Issue.record("Missing actual removal group"); return }
    #expect(group.session == "synthetic-ai-session")
    #expect(!FileManager.default.fileExists(atPath: rig.file.path))
    let kept = BackendCloudVersionKeeper(root: rig.versions)
    #expect(kept.content(kind: rig.owner.profile.keeperKind, sha256: entry.rawSha256) == Data("original".utf8))
    guard case .pending(let pending) = try await rig.owner.arrivalW8Perform(.pending, lease: lease) else { Issue.record("Missing pending owner journal"); return }
    #expect(pending.count == 1)
    #expect(pending.first?.intent.session == "synthetic-ai-session")
  }

  @Test func cloudOnlyDeleteKeepsBytesAndUsesTheActualLocalOnlyMark() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("original"), lease = try await rig.bindDeleteOwner(entry)
    guard let item = try await rig.owner.arrivalW8Item(entry) else { Issue.record("Missing file route"); return }
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Synthetic Mac", at: 2_000_000_000_001, group: UUID().uuidString.lowercased())
    _ = try await rig.owner.arrivalW8Perform(.delete([item], [entry], .cloud, actor), lease: lease)
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
    let mark = try await rig.owner.arrivalW8Mark(entry, lease: lease)
    #expect(mark?.mark == .onlyOnThisMac)
  }

  @Test func cancelledW8AttachmentCannotDeleteActualBytes() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("original"), lease = try await rig.bindDeleteOwner(entry)
    guard let item = try await rig.owner.arrivalW8Item(entry) else { Issue.record("Missing file route"); return }
    rig.attachment.invalidate()
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Synthetic Mac", at: 2_000_000_000_001, group: UUID().uuidString.lowercased())
    await #expect(throws: CancellationError.self) { try await rig.owner.arrivalW8Perform(.delete([item], [entry], .everywhere, actor), lease: lease) }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func differentW8AccountCannotBorrowTheRealFileOwner() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("original")
    _ = try await rig.bindDeleteOwner(entry)
    let foreign = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
    await #expect(throws: ArrivalFailure.identityMismatch) { try await rig.owner.arrivalW8Perform(.pending, lease: foreign) }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func legacyUnverifiedRemovalCannotStartARetentionClock() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let entry = try rig.entry("original"), lease = try await rig.bindDeleteOwner(entry)
    let intent = CloudDeleteIntent(place: "note.txt", scope: .everywhere, by: .person, mac: Fixture.device, at: 2_000_000_000_001, group: UUID().uuidString.lowercased())
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { try await rig.owner.arrivalW8Perform(.remove(entry, intent), lease: lease) }
    #expect(try Data(contentsOf: rig.file) == Data("original".utf8))
  }

  @Test func directoryMetadataIsVerifiedAfterItsChildPlacement() async throws {
    let rig = try Fixture()
    defer { rig.remove() }
    let files = try await rig.files()
    let directory = try rig.entryAt(["sub"], type: "directory", text: "", mode: 0o750)
    let child = try rig.entryAt(["sub", "child.txt"], type: "file", text: "child", mode: 0o600)
    try await files.stage(entry: directory)
    _ = try await files.verifyAndCommit(entry: directory)
    try await files.stage(entry: child)
    try await files.write(entry: child, offset: .zero, bytes: Data("child".utf8))
    _ = try await files.verifyAndCommit(entry: child)
    try await files.finalizeDirectory(directory)
    let node = try BackendArrivalProjects.Disk.local.node(rig.folder.appendingPathComponent("sub"))
    #expect(node.modifiedAt == 2_000_000_000_000)
    #expect(node.mode == 0o750)
  }

  private actor Barrier {
    var released = false
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { if !released { await withCheckedContinuation { continuation = $0 } } }
    func open() { released = true; continuation?.resume(); continuation = nil }
  }

  private final class Fixture: @unchecked Sendable {
    let temp: URL, folder: URL, file: URL, versions: URL
    let owner: BackendCloudFolder
    let locks: BackendArrivalB1FileAuthority.Locks
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    static let subject = "90000000-0000-4000-8000-000000000001"
    static let device = "90000000-0000-4000-8000-000000000002"
    init(brokenKeeper: Bool = false) throws {
      temp = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b1-" + UUID().uuidString, isDirectory: true)
      folder = temp.appendingPathComponent("files", isDirectory: true)
      file = folder.appendingPathComponent("note.txt")
      versions = temp.appendingPathComponent("versions", isDirectory: true)
      locks = .init(directory: temp.appendingPathComponent("locks", isDirectory: true))
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try Data("original".utf8).write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date(timeIntervalSince1970: 2_000_000_000)], ofItemAtPath: file.path)
      if brokenKeeper { try Data("not a directory".utf8).write(to: versions) }
      owner = try BackendCloudFolder(deviceId: Self.device, folder: folder,
        stateRoot: temp.appendingPathComponent("state"), versionsRoot: versions, everyMacUnderstands: { true }, arrivalLocks: locks)
    }
    func remove() { try? FileManager.default.removeItem(at: temp) }
    func authority(check: @escaping @Sendable () throws -> Void = {}) -> BackendArrivalB1FileAuthority {
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [folder], exclusion: owner.arrivalExclusion,
        account: account, attachment: attachment, check: check)
      return .init(locks: locks, source: { _ in binding }, destination: { _, _ in binding }, repository: { _, _ in binding })
    }
    func entry(_ text: String) throws -> ArrivalEntry {
      let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["note.txt"])
      let payload = try NativeRPCValue.parseJSON(CloudWire.canonical(path))
      return try ArrivalEntry(kind: "project-folders", recordId: "file-note", projectId: "project", rootId: "root",
        versionId: "90000000-0000-4000-8000-000000000003", parents: [], originDeviceId: Self.device, modifiedAt: 2_000_000_000_000,
        storageClass: .brain, keyEpoch: 1, platforms: [.macos], path: path, payloadType: "td-arrival-file-1",
        payload: CloudValue(.object([.init("file", payload), .init("type", .string("file")), .init("mode", .number(384)),
          .init("mtime", .number(2_000_000_000_000))])), rawBytes: ArrivalCounter(Int64(text.utf8.count)),
        rawSha256: CloudSyncBytes.hash(Data(text.utf8)), slices: [])
    }
    func entryAt(_ segments: [String], type: String, text: String, mode: Int) throws -> ArrivalEntry {
      let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: segments)
      let encoded = try NativeRPCValue.parseJSON(CloudWire.canonical(path))
      return try ArrivalEntry(kind: "project-folders", recordId: "file-" + segments.joined(separator: "-"), projectId: "project", rootId: "root",
        versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: Self.device, modifiedAt: 2_000_000_000_000,
        storageClass: .brain, keyEpoch: 1, platforms: [.macos], path: path, payloadType: "td-arrival-file-1",
        payload: CloudValue(.object([.init("file", encoded), .init("type", .string(type)), .init("mode", .number(Double(mode))),
          .init("mtime", .number(2_000_000_000_000))])), rawBytes: ArrivalCounter(Int64(text.utf8.count)), rawSha256: CloudSyncBytes.hash(Data(text.utf8)), slices: [])
    }
    func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
    func bindDeleteOwner(_ entry: ArrivalEntry) async throws -> BackendArrivalW8Delete.Lease {
      let custody = try await owner.arrivalFileCustody()
      let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(entry.payload) + Data(entry.rawSha256.utf8))
      try custody.adopt(entry, fingerprint: fingerprint, place: "note.txt")
      let root = folder
      let access = BackendArrivalB1FileAuthority.OwnerAccess(id: UUID(), account: account,
        generation: CloudArrivalWriteLifetime(), kinds: ["project-folders"], check: {}, target: { _ in
          .init(root: root, segments: ["note.txt"], mode: 0o600)
        }, choice: { _ in true })
      try await owner.arrivalBindFiles(access)
      return .init(account: account, attachment: attachment)
    }
    func files() async throws -> BackendArrivalW1Projects.Files {
      let custody = try await owner.arrivalFileCustody(), authority = authority()
      let root = try BackendArrivalProjects.Root(sourceId: "project/project/root", local: folder,
        path: PortablePath(anchor: .project, projectId: "project", rootId: "root"))
      let paths = try BackendArrivalPaths(anchors: [.init(identity: root.path, localPath: folder.path)])
      let projection = BackendArrivalW1Projects.Projection(paths: paths, roots: [root], document: { _, _ in .raw })
      let owner = BackendArrivalW1Projects.Owner(lease: { [account] entry, destination, work in
        try authority.withPlacement(entry: entry, destination: destination, lifetime: account, operation: work)
      }, retain: { try custody.retain(entry: $0, destination: $1) }, verify: { try custody.verify($0, destination: $1) })
      return .init(subject: Self.subject, scratch: temp.appendingPathComponent("staging"), projection: projection, owner: owner,
        lifetime: account, active: attachment, freeBytes: { _ in Int64.max })
    }
  }
}
