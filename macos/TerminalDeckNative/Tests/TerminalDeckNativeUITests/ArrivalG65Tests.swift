import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

@Suite("ArrivalG65Tests")
@MainActor
final class ArrivalG65Tests {
  typealias Chats = BackendArrivalAppChats

  @Test(arguments: [Chats.Owner.app, .hoot, .flow, .knowledge, .providerKnowledge, .hootKnowledge])
  func rawOwnersPlaceWithoutStartingOrEnqueuing(_ owner: Chats.Owner) async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let kind: Chats.Kind = owner == .app ? .draft : owner == .hoot ? .hoot : .spec
    let json = Data(#"{"events":[],"running":true,"queuedMessages":["unsent"],"text":"keep"}"#.utf8)
    let record = try await fixture.record(id: "original", owner: owner, kind: kind,
      relative: owner == .knowledge ? "source/note.md" : "item.json", bytes: json)
    let result = try await Chats.place(record, ports: fixture.ports())
    guard case .verified(_, let archived) = result else { Issue.record("No verified placement"); return }
    #expect(archived == record.archiveOnly)
    let placed = try fixture.output(record)
    if record.archiveOnly { #expect(placed == json) }
    if owner == .hoot {
      let value = try NativeRPCValue.parseJSON(placed)
      #expect(value["running"].isNullish)
      #expect(value["queuedMessages"].isNullish)
      #expect(value["text"].string == "keep")
    }
    #expect(fixture.events == ["retain", "commit", "verify", "readBack"])
    #expect(try fixture.kept(record) == json)
  }

  @Test func linkedMediaIsReopenedAndVerifiedBeforeReceipt() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let media = try await fixture.record(id: "media", owner: .app, kind: .attachment,
      relative: "picture.bin", bytes: Data([0, 1, 255, 0, 90]))
    let chat = try await fixture.record(id: "chat", links: ["media", "provider"], bytes: Data(#"{"events":[]}"#.utf8))
    fixture.linkRecords = [media]
    _ = try await Chats.place(media, ports: fixture.ports())
    fixture.clearEvents()
    _ = try await Chats.place(chat, ports: fixture.ports())
    #expect(fixture.events == ["retain", "commit", "verify", "readBack"])
    #expect(try fixture.output(media) == Data([0, 1, 255, 0, 90]))
    #expect(try fixture.persistedIdentity(chat) == chat.identity)
  }

  @Test func corruptLinkedFileRefusesAValidMainFileReceipt() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let media = try await fixture.record(id: "media", kind: .attachment, relative: "media.bin", bytes: Data([1, 2]))
    let chat = try await fixture.record(id: "chat", links: ["media"], bytes: Data(#"{"events":[]}"#.utf8))
    _ = try await Chats.place(media, ports: fixture.ports())
    fixture.linkRecords = [media]
    try Data([2, 1]).write(to: fixture.outputURL(media), options: .atomic)
    await #expect(throws: (any Error).self) { _ = try await Chats.place(chat, ports: fixture.ports()) }
    #expect(fixture.events.last == "readBack")
  }

  @Test func changedDurableLinkIdentityRefusesReceipt() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    _ = try await Chats.place(record, ports: fixture.ports())
    let alien = Chats.Identity(recordId: "alien", conversationId: "conversation", kind: .chat, file: record.identity.file)
    try JSONEncoder().encode(alien).write(to: fixture.identityURL(record), options: .atomic)
    #expect(throws: (any Error).self) { _ = try fixture.readBack(fixture.plan(record)) }
  }

  @Test func failedLinkInventoryIsDifferentFromTrueZero() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    try Chats.LinkInventory(files: [], nonFileIds: [], complete: true).validate(for: record)
    #expect(throws: Chats.Failure.incompleteLinks) {
      try Chats.LinkInventory(files: [], nonFileIds: [], complete: false).validate(for: record)
    }
    let linked = try await fixture.record(id: "other", links: ["unknown"], bytes: Data(#"{"events":[]}"#.utf8))
    #expect(throws: Chats.Failure.incompleteLinks) {
      try Chats.LinkInventory(files: [], nonFileIds: [], complete: true).validate(for: linked)
    }
  }

  @Test func duplicateMediaIdentitiesCannotHideAMissingLink() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let media = try await fixture.record(id: "media", kind: .attachment, relative: "media.bin", bytes: Data([0]))
    let chat = try await fixture.record(id: "chat", links: ["media"], bytes: Data(#"{"events":[]}"#.utf8))
    #expect(throws: Chats.Failure.incompleteLinks) {
      try Chats.LinkInventory(files: [media, media], nonFileIds: [], complete: true).validate(for: chat)
    }
  }

  @Test func distinctDraftIDsCannotClaimTheSameFile() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let first = try await fixture.record(id: "draft-one", kind: .draft, relative: "draft.json", bytes: Data("one".utf8))
    let second = try await fixture.record(id: "draft-two", kind: .draft, relative: "draft.json", bytes: Data("two".utf8))
    let linked = fixture.copy(first, identity: .init(recordId: first.identity.recordId, conversationId: "conversation",
      kind: .draft, file: first.identity.file, links: [second.identity.recordId]))
    #expect(throws: Chats.Failure.ownerConflict) {
      try Chats.LinkInventory(files: [second], nonFileIds: [], complete: true).validate(for: linked)
    }
  }

  @Test func sessionIdentityCannotAlsoStandForAFileLink() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let media = try await fixture.record(id: "media", kind: .attachment, relative: "media.bin", bytes: Data([0]))
    let chat = try await fixture.record(id: "chat", links: ["media"], bytes: Data(#"{"events":[]}"#.utf8))
    #expect(throws: Chats.Failure.incompleteLinks) {
      try Chats.LinkInventory(files: [media], nonFileIds: ["media"], complete: true).validate(for: chat)
    }
  }

  @Test func importedOriginalUsesExactRawCustodyAndProvenance() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data(#"{"running":true,"queuedMessages":["unsent"],"events":[]}"#.utf8)
    let record = try await fixture.record(id: "chat", bytes: bytes)
    let custody = Admission()
    try await Chats.admitImported(record, current: nil, raw: fixture.pin(record), descends: { _, _ in
      throw Chats.Failure.staleOriginal
    }, retain: { try custody.retain($0, raw: $1) })
    #expect(custody.entry == (try record.entry()))
    #expect(custody.bytes == bytes)
    #expect(custody.entry?.originDeviceId == record.originDeviceId)
    #expect(custody.entry?.modifiedAt == record.modifiedAt)
    #expect(custody.entry?.parents == record.parents)
  }

  @Test func staleParentsCannotBeAdmittedByANewerClock() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let current = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let stale = fixture.copy(current, version: "30000000-0000-4000-8000-000000000003", stamp: 999_999)
    let custody = Admission()
    await #expect(throws: Chats.Failure.staleOriginal) {
      try await Chats.admitImported(stale, current: current, raw: fixture.pin(current),
        descends: { child, ancestor in child == current.versionId && ancestor == stale.versionId },
        retain: { try custody.retain($0, raw: $1) })
    }
    #expect(custody.entry == nil)
  }

  @Test func transitiveAncestryWinsOverAnOlderClock() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let current = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let parent = "40000000-0000-4000-8000-000000000004"
    let descendant = fixture.copy(current, version: "30000000-0000-4000-8000-000000000003", parents: [parent], stamp: 0)
    let custody = Admission()
    try await Chats.admitImported(descendant, current: current, raw: fixture.pin(current), descends: { child, ancestor in
      child == descendant.versionId && ancestor == current.versionId
    }, retain: { try custody.retain($0, raw: $1) })
    #expect(custody.entry?.versionId == descendant.versionId)
    #expect(custody.entry?.parents == [parent])
    #expect(custody.entry?.modifiedAt == 0)
  }

  @Test func reusedOriginalIDWithChangedMetadataRefusesCustody() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let current = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let changed = fixture.copy(current, stamp: current.modifiedAt + 1)
    let custody = Admission()
    await #expect(throws: Chats.Failure.staleOriginal) {
      try await Chats.admitImported(changed, current: current, raw: fixture.pin(current), descends: { _, _ in true },
        retain: { try custody.retain($0, raw: $1) })
    }
    #expect(custody.entry == nil)
  }

  @Test func replacedSourceDescriptorRefusesKeeperAdmission() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let pin = try fixture.pin(record)
    try Data(#"{"events":["changed"]}"#.utf8).write(to: fixture.sourceURL(record), options: .atomic)
    let custody = Admission()
    await #expect(throws: (any Error).self) {
      try await Chats.admitImported(record, current: nil, raw: pin, descends: { _, _ in true },
        retain: { try custody.retain($0, raw: $1) })
    }
    #expect(custody.entry == nil)
  }

  @Test(arguments: ["record", "version", "raw", "normalized"])
  func wrongPlacementReceiptNeverVerifies(_ field: String) async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let receipt = ArrivalPlacementReceipt(recordId: field == "record" ? "alien" : record.identity.recordId,
      versionId: field == "version" ? UUID().uuidString.lowercased() : record.versionId,
      rawSha256: field == "raw" ? String(repeating: "0", count: 64) : record.rawSha256,
      normalizedSha256: field == "normalized" ? String(repeating: "0", count: 64) : record.normalizedSha256)
    #expect(throws: Chats.Failure.ownerVerification) { try NativeArrivalAppChatOwners.validate(receipt, entry: record.entry()) }
  }

  @Test(arguments: [false, true])
  func finalWriterRejectsAccountAndAttachmentCancellation(_ attachment: Bool) async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    fixture.beforeCommit = {
      if attachment { fixture.authority.stop() } else { fixture.lifetime.invalidate() }
    }
    await #expect(throws: (any Error).self) { _ = try await Chats.place(record, ports: fixture.ports()) }
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL(record).path))
    #expect(!fixture.events.contains("verify"))
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff])
  func localMarksAndChoicesRefuseBeforeRawAccess(_ disposition: ArrivalLocalDisposition) async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let result = try await Chats.place(record, ports: fixture.ports(disposition: disposition))
    guard case .intentionallyAbsent(let mark) = result else { Issue.record("Local choice ignored"); return }
    #expect(mark == disposition)
    #expect(fixture.events.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL(record).path))
  }

  @Test(arguments: [0, 1, 2, 3])
  func offLegacyFreeAndAbsentOwnersStayInert(_ scenario: Int) async throws {
    let calls = Counter()
    await #expect(throws: (any Error).self) {
      let _: Int = try await NativeArrivalAppChatOwners.admitted(enabled: scenario > 1,
        entitled: scenario != 2, hasOwners: scenario != 3) {
        calls.increment()
        return 1
      }
    }
    #expect(calls.value == 0)
  }

  @Test func activeAdmissionCallsTheSuppliedOwnerExactlyOnce() async throws {
    let calls = Counter()
    let value = try await NativeArrivalAppChatOwners.admitted(enabled: true, entitled: true, hasOwners: true) {
      calls.increment()
      return "actual-owner"
    }
    #expect(value == "actual-owner")
    #expect(calls.value == 1)
  }

  @Test func preparedRenameRecoveryStillReopensTheOwner() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let plan = try fixture.plan(record)
    let placement = CloudArrivalPlacement(subject: Fixture.subject, projection: plan.projection,
      owner: DiskOwner(fixture: fixture, plan: plan), checkpoint: { checkpoint in
        if case .renamed = checkpoint { throw Injected.crash }
      })
    await #expect(throws: Injected.crash) { _ = try await Chats.atomicPlace(plan, using: placement) }
    #expect(FileManager.default.fileExists(atPath: fixture.outputURL(record).path))
    let recovered = CloudArrivalPlacement(subject: Fixture.subject, projection: plan.projection,
      owner: DiskOwner(fixture: fixture, plan: plan))
    let recoveredReceipt = try await recovered.recover(entry: plan.entry)
    let receipt = try #require(recoveredReceipt)
    try NativeArrivalAppChatOwners.validate(receipt, entry: plan.entry)
    _ = try fixture.readBack(plan)
    #expect(fixture.events.suffix(2) == ["verify", "readBack"])
  }

  @Test func independentReadbackRejectsAFileReplacedAfterRename() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", kind: .attachment, relative: "media.bin", bytes: Data([3, 4, 5]))
    _ = try await Chats.place(record, ports: fixture.ports())
    try Data([3, 4, 6]).write(to: fixture.outputURL(record), options: .atomic)
    #expect(throws: (any Error).self) { _ = try fixture.readBack(fixture.plan(record)) }
  }

  @Test(arguments: ["subject", "device", "generation"])
  func accountSwitchCannotBorrowThePreviousOwner(_ mismatch: String) throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    #expect(throws: NativeArrivalAppChatOwners.Missing.wrongAccount) {
      try NativeArrivalAppChatOwners.requireAccount(fixture.authority,
        subject: mismatch == "subject" ? "60000000-0000-4000-8000-000000000006" : Fixture.subject,
        deviceId: mismatch == "device" ? "60000000-0000-4000-8000-000000000006" : Fixture.device,
        lifetime: mismatch == "generation" ? CloudArrivalWriteLifetime() : fixture.lifetime)
    }
  }

  @Test func liveSourceRegistrationRejectsASecondOwner() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let files = BackendArrivalB1FileAuthority(locks: .init(directory: fixture.root.appendingPathComponent("locks")),
      source: { _ in throw ArrivalFailure.unavailable }, destination: { _, _ in throw ArrivalFailure.unavailable },
      repository: { _, _ in throw ArrivalFailure.unavailable })
    let attachment = CloudArrivalWriteLifetime()
    let first = BackendArrivalB1FileAuthority.Binding(roots: [fixture.root], exclusion: .init(),
      account: fixture.lifetime, attachment: attachment, check: {})
    let second = BackendArrivalB1FileAuthority.Binding(roots: [fixture.root], exclusion: .init(),
      account: fixture.lifetime, attachment: attachment, check: {})
    try files.registerArrivalOwner(sourceId: "g65-source", binding: first)
    try files.registerArrivalOwner(sourceId: "g65-source", binding: first)
    #expect(throws: (any Error).self) { try files.registerArrivalOwner(sourceId: "g65-source", binding: second) }
  }

  @Test func importedRecordCannotBorrowAnotherSourceOwner() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let original = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let other = try await fixture.record(id: "chat", owner: .hoot, bytes: Data(#"{"events":[]}"#.utf8))
    let custody = Admission()
    await #expect(throws: Chats.Failure.ownerConflict) {
      try await Chats.admitImported(other, current: original, raw: fixture.pin(other), descends: { _, _ in true },
        retain: { try custody.retain($0, raw: $1) })
    }
    #expect(custody.entry == nil)
  }

  @Test func readbackCannotNormalizeARevivedQueueIntoSuccess() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let bytes = Data(#"{"running":true,"queuedMessages":["never send"],"events":[]}"#.utf8)
    let record = try await fixture.record(id: "chat", bytes: bytes)
    _ = try await Chats.place(record, ports: fixture.ports())
    try bytes.write(to: fixture.outputURL(record), options: .atomic)
    #expect(throws: Chats.Failure.ownerVerification) { _ = try fixture.readBack(fixture.plan(record)) }
  }

  @Test func wrongPersistedOriginalRefusesReceiptEvenWithMatchingBytes() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    _ = try await Chats.place(record, ports: fixture.ports())
    let changed = fixture.copy(record, version: "70000000-0000-4000-8000-000000000007")
    try JSONEncoder().encode(changed.entry()).write(to: fixture.entryURL(record), options: .atomic)
    #expect(throws: Chats.Failure.ownerVerification) { _ = try fixture.readBack(fixture.plan(record)) }
  }

  @Test func captureRejectsTwoDraftIdentitiesForOneOwnedFile() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let record = try await fixture.record(id: "draft", kind: .draft, relative: "draft.json", bytes: Data("unsent".utf8))
    let pin = try fixture.pin(record)
    let sources = ["draft-one", "draft-two"].map { id in
      Chats.Source(owner: .app, sourceId: "g65-source", relative: record.relative,
        identity: .init(recordId: id, conversationId: "conversation", kind: .draft, file: record.identity.file),
        length: pin.length, modifiedAt: 1, open: { pin })
    }
    let stores = Counter()
    await #expect(throws: Chats.Failure.invalidRecord) {
      _ = try await Chats.capture(previous: [], by: Fixture.device, keyEpoch: 1, ports: .init(paths: fixture.paths,
        sourceIds: ["g65-source"], inventory: { .init(sources: sources, enumerated: ["g65-source"], complete: true) },
        disposition: { _ in .active }, store: { _, _, _, _, _, _ in
          stores.increment()
          throw Chats.Failure.invalidRecord
        }))
    }
    #expect(stores.value == 0)
  }

  @Test func concurrentRawBranchIsRetainedWithoutPromotingItsClock() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let current = try await fixture.record(id: "chat", bytes: Data(#"{"events":[]}"#.utf8))
    let branch = fixture.copy(current, version: "70000000-0000-4000-8000-000000000007", stamp: 0)
    let custody = Admission()
    try await Chats.admitImported(branch, current: current, raw: fixture.pin(current), descends: { _, _ in false },
      retain: { try custody.retain($0, raw: $1) })
    #expect(custody.entry == (try branch.entry()))
    #expect(!FileManager.default.fileExists(atPath: fixture.outputURL(branch).path))
  }

  @Test func transitiveMediaLinksAreRequiredAndCyclesDoNotDropFiles() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let chat = try await fixture.record(id: "chat", links: ["attachment"], bytes: Data(#"{"events":[]}"#.utf8))
    let attachment = try await fixture.record(id: "attachment", kind: .attachment, relative: "attachment.bin",
      links: ["media", "chat"], bytes: Data([1, 2]))
    let media = try await fixture.record(id: "media", kind: .attachment, relative: "media.bin", bytes: Data([3, 4]))
    #expect(throws: Chats.Failure.incompleteLinks) {
      try Chats.LinkInventory(files: [attachment], nonFileIds: [], complete: true).validate(for: chat)
    }
    for record in [media, attachment, chat] {
      let plan = try fixture.plan(record)
      _ = try await Chats.atomicPlace(plan, using: CloudArrivalPlacement(subject: Fixture.subject,
        projection: plan.projection, owner: DiskOwner(fixture: fixture, plan: plan)))
    }
    let plan = try fixture.plan(chat)
    let inventory = Chats.LinkInventory(files: [attachment, media], nonFileIds: [], complete: true)
    _ = try Chats.verifiedReadBack(plan, inventory: inventory, reopened: fixture.reopen(chat),
      links: [fixture.reopen(attachment), fixture.reopen(media)], paths: fixture.paths)
    try Data([4, 3]).write(to: fixture.outputURL(media), options: .atomic)
    #expect(throws: Chats.Failure.ownerVerification) {
      _ = try Chats.verifiedReadBack(plan, inventory: inventory, reopened: fixture.reopen(chat),
        links: [fixture.reopen(attachment), fixture.reopen(media)], paths: fixture.paths)
    }
  }

  private enum Injected: Error { case crash }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
  }

  private final class Admission: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (ArrivalEntry, Data)?
    var entry: ArrivalEntry? { lock.withLock { stored?.0 } }
    var bytes: Data? { lock.withLock { stored?.1 } }
    func retain(_ entry: ArrivalEntry, raw: Chats.Raw) throws {
      var bytes = Data()
      var offset: Int64 = 0
      while offset < raw.length {
        let part = try raw.read(offset, min(3, Int(raw.length - offset)))
        guard !part.isEmpty else { throw Chats.Failure.ownerVerification }
        bytes.append(part)
        offset += Int64(part.count)
      }
      lock.withLock { stored = (entry, bytes) }
    }
  }

  private final class Fixture: @unchecked Sendable {
    static let subject = "10000000-0000-4000-8000-000000000001"
    static let device = "20000000-0000-4000-8000-000000000002"
    let root: URL
    let paths: BackendArrivalPaths
    let lifetime = CloudArrivalWriteLifetime()
    let authority: BackendArrivalW4AI.Authority
    private let lock = NSLock()
    private var log: [String] = []
    var beforeCommit: (@Sendable () -> Void)?
    var linkRecords: [Chats.Record] = []
    var events: [String] { lock.withLock { log } }
    func event(_ value: String) { lock.withLock { log.append(value) } }
    func clearEvents() { lock.withLock { log.removeAll() } }
    init() throws {
      root = Bundle(for: ArrivalG65Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g65-" + UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: root.appendingPathComponent("Project"), withIntermediateDirectories: true)
      paths = try .init(anchors: [
        .init(identity: PortablePath(anchor: .deck), localPath: root.path),
        .init(identity: PortablePath(anchor: .project, projectId: "project", rootId: "root"), localPath: root.appendingPathComponent("Project").path)
      ])
      authority = .init(subject: Self.subject, deviceId: Self.device, lifetime: lifetime, check: {})
    }
    func remove() {
      beforeCommit = nil
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record("Scratch cleanup failed") }
    }
    func sourceURL(_ record: Chats.Record) -> URL { root.appendingPathComponent("source/" + record.relative) }
    func outputURL(_ record: Chats.Record) -> URL {
      if record.owner == .knowledge {
        return root.appendingPathComponent("knowledge")
          .appendingPathComponent(BackendKnowledgeFormat.projectKey(root.appendingPathComponent("Project").path))
          .appendingPathComponent((record.relative as NSString).lastPathComponent)
      }
      return root.appendingPathComponent((record.archiveOnly ? "archive/" : "placed/") + record.identity.recordId)
    }
    func identityURL(_ record: Chats.Record) -> URL { root.appendingPathComponent("identities/" + record.identity.recordId + ".json") }
    func entryURL(_ record: Chats.Record) -> URL { root.appendingPathComponent("identities/" + record.identity.recordId + "-entry.json") }
    func output(_ record: Chats.Record) throws -> Data { try Data(contentsOf: outputURL(record)) }
    func kept(_ record: Chats.Record) throws -> Data { try Data(contentsOf: root.appendingPathComponent("kept/" + record.versionId)) }
    func persistedIdentity(_ record: Chats.Record) throws -> Chats.Identity {
      try JSONDecoder().decode(Chats.Identity.self, from: Data(contentsOf: identityURL(record)))
    }
    func pin(_ record: Chats.Record) throws -> Chats.Raw {
      try Chats.openRaw(root: root.appendingPathComponent("source"), relative: record.relative)
    }
    func target(_ record: Chats.Record) throws -> Chats.Target {
      .init(root: try PortablePath(anchor: .deck), destination: try paths.export(outputURL(record).path),
        revision: record.versionId, active: false, inertArchive: record.archiveOnly,
        knowledgeRoot: record.owner == .knowledge ? try PortablePath(anchor: .deck, segments: ["knowledge"]) : nil)
    }
    func record(id: String, owner: Chats.Owner = .app, kind: Chats.Kind = .chat,
      relative: String = "chat.json", links: [String] = [], bytes: Data) async throws -> Chats.Record {
      let directory = root.appendingPathComponent("source"), file = directory.appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: file, options: .atomic)
      let raw = try Chats.openRaw(root: directory, relative: relative)
      let identity = Chats.Identity(recordId: id, conversationId: "conversation", kind: kind,
        file: try PortablePath(anchor: .deck, segments: ["source"] + relative.split(separator: "/").map(String.init)),
        projectId: owner == .knowledge ? "project" : nil, rootId: owner == .knowledge ? "root" : nil, links: links)
      let source = Chats.Source(owner: owner, sourceId: "g65-source", relative: relative, identity: identity,
        length: raw.length, modifiedAt: 1, open: { raw })
      let captured = try await Chats.capture(previous: [], by: Self.device, keyEpoch: 1,
        ports: .init(paths: paths, sourceIds: [source.sourceId], inventory: {
          .init(sources: [source], enumerated: [source.sourceId], complete: true)
        }, disposition: { _ in .active }, store: { _, _, raw, offset, count, hash in
          let part = try raw.read(offset, count)
          guard part.count == count, CloudSyncBytes.hash(part) == hash else { throw Chats.Failure.ownerVerification }
          return .init(bundleId: "50000000-0000-4000-8000-000000000005", partNumber: 1,
            offset: try .init(0), length: try .init(Int64(count)), sha256: hash)
        }))
      guard captured.complete, let result = captured.records.first else { throw Chats.Failure.incompleteInventory }
      return result
    }
    func copy(_ value: Chats.Record, version: String? = nil, parents: [String]? = nil,
      stamp: Int64? = nil, identity: Chats.Identity? = nil) -> Chats.Record {
      let version = version ?? value.versionId
      let ranges = value.ranges.map {
        Chats.Range(offset: $0.offset, length: $0.length, sha256: $0.sha256, slice: $0.slice, sourceVersionId: version)
      }
      return .init(owner: value.owner, sourceId: value.sourceId, relative: value.relative, identity: identity ?? value.identity,
        rawBytes: value.rawBytes, rawSha256: value.rawSha256, normalizedSha256: value.normalizedSha256,
        ranges: ranges, versionId: version, parents: parents ?? value.parents, originDeviceId: value.originDeviceId,
        modifiedAt: stamp ?? value.modifiedAt, keyEpoch: value.keyEpoch)
    }
    func raw(_ record: Chats.Record) throws -> Chats.ReceivePorts {
      let raw = try pin(record)
      return .init(read: raw.read, write: { _, _ in throw Chats.Failure.changedSource },
        fetch: { _ in throw Chats.Failure.invalidRange })
    }
    func plan(_ record: Chats.Record) throws -> Chats.Placement {
      let target = try target(record)
      return .init(record: record, entry: try record.entry(), target: target, raw: try raw(record),
        projection: .init(record: record, target: target, paths: paths))
    }
    func readBack(_ plan: Chats.Placement) throws -> Chats.ReadBack {
      event("readBack")
      let linked = linkRecords.filter { plan.record.identity.links.contains($0.identity.recordId) }
      let nonFiles = Set(plan.record.identity.links).subtracting(linked.map { $0.identity.recordId })
      // Only the registered provider identity is a non-file; unknown links stay incomplete.
      let inventory = Chats.LinkInventory(files: linked, nonFileIds: nonFiles.intersection(["provider"]), complete: true)
      return try Chats.verifiedReadBack(plan, inventory: inventory,
        reopened: reopen(plan.record), links: linked.map(reopen), paths: paths)
    }
    func reopen(_ record: Chats.Record) throws -> Chats.Reopened {
      let url = outputURL(record)
      return .init(record: record, target: try target(record), identity: try persistedIdentity(record),
        original: try JSONDecoder().decode(ArrivalEntry.self, from: Data(contentsOf: entryURL(record))),
        raw: try Chats.openRaw(root: url.deletingLastPathComponent(), relative: url.lastPathComponent))
    }
    func ports(disposition: ArrivalLocalDisposition = .required) -> Chats.PlacePorts {
      .init(paths: paths, disposition: { _ in disposition }, raw: { try self.raw($0) }, retain: { record in
        self.event("retain")
        let path = self.root.appendingPathComponent("kept/" + record.versionId)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contentsOf: self.sourceURL(record)).write(to: path, options: .atomic)
      }, target: { try self.target($0) }, commit: { plan in
        self.event("commit")
        self.beforeCommit?()
        let placement = CloudArrivalPlacement(subject: Self.subject, projection: plan.projection,
          owner: DiskOwner(fixture: self, plan: plan))
        let receipt = try await Chats.atomicPlace(plan, using: placement)
        try NativeArrivalAppChatOwners.validate(receipt, entry: plan.entry)
      }, readBack: { try self.readBack($0) })
    }
  }

  private struct DiskOwner: ArrivalPlacementOwnerPort {
    let fixture: Fixture
    let plan: Chats.Placement
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      let locks = BackendArrivalB1FileAuthority.Locks(directory: fixture.root.appendingPathComponent("locks"))
      return try locks.withWriter(at: destination) {
        try fixture.authority.withMutation {
          guard entry == plan.entry, destination.standardizedFileURL == fixture.outputURL(plan.record).standardizedFileURL else {
            throw Chats.Failure.ownerConflict
          }
          return try operation()
        }
      }
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      fixture.event("verify")
      let raw = try Chats.openRaw(root: destination.deletingLastPathComponent(), relative: destination.lastPathComponent)
      guard try plan.projection.normalizedHash(entry: entry, read: raw.read) == plan.record.normalizedSha256,
        try raw.unchanged() else { return false }
      let path = fixture.identityURL(plan.record)
      try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(plan.record.identity).write(to: path, options: .atomic)
      try JSONEncoder().encode(plan.entry).write(to: fixture.entryURL(plan.record), options: .atomic)
      return true
    }
  }
}
