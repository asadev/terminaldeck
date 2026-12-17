import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written against the real scrape actor. All files, keys, accounts and delivery receipts are
/// synthetic; the range and crypto doubles are injected ports, never production suppliers.
@Suite(.serialized)
final class ArrivalG28Tests: Sendable {
  private static let subject = "574b8d12-ad54-42a3-9553-3011bb9a35b6"
  private static let device = "c1e40f5d-2864-4b87-aa8c-7bddcd5471aa"
  private static let project = "registered-project"

  private struct Harness: Sendable {
    let root: URL
    let store: BackendBrowserScrapingStore
    let lifetime: CloudArrivalWriteLifetime
    let authority: BackendArrivalW5Browser.Authority
    let binding: BackendBrowserScrapingStore.ArrivalBinding
    let secrets: Secrets
    let ranges: Ranges
    let owner: BackendArrivalB7HistoryOwner
    let gate: Gate
    let state: State
  }
  private final class State: Sendable {
    let finalAllowed = Mutex(true)
    let delivered = Mutex(true)
    let reads = Mutex<[String?]>([])
  }
  private final class Flag: Sendable { let value = Mutex(false) }
  private actor Gate {
    private var pause = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var entered = false
    private var observers: [CheckedContinuation<Void, Never>] = []
    func arm() { pause = true; entered = false }
    func pass() async {
      guard pause else { return }
      pause = false
      entered = true
      for observer in observers { observer.resume() }
      observers.removeAll()
      await withCheckedContinuation { waiting = $0 }
    }
    func reached() async {
      if entered { return }
      await withCheckedContinuation { observers.append($0) }
    }
    func release() { waiting?.resume(); waiting = nil }
  }
  private actor Secrets {
    let directory: URL
    let key = SymmetricKey(size: .bits256)
    let gate: Gate
    private(set) var opens = 0
    init(root: URL, gate: Gate) throws {
      directory = root.appendingPathComponent("synthetic-custody")
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      self.gate = gate
    }
    func seal(_ data: Data) async throws -> BackendArrivalKeys.Sealed {
      await gate.pass()
      let id = UUID().uuidString.lowercased()
      let encrypted = try AES.GCM.seal(data, using: key)
      guard let bytes = encrypted.combined else { throw ArrivalFailure.checksumMismatch }
      let file = directory.appendingPathComponent(id)
      try bytes.write(to: file, options: .withoutOverwriting)
      let handle = try FileHandle(forWritingTo: file)
      try handle.synchronize(); try handle.close()
      return .init(reference: id, rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data))
    }
    func open(_ value: BackendArrivalKeys.Sealed) throws -> Data {
      opens += 1
      guard UUID(uuidString: value.reference) != nil else { throw ArrivalFailure.invalidWire }
      let ciphertext = try Data(contentsOf: directory.appendingPathComponent(value.reference))
      let data = try AES.GCM.open(AES.GCM.SealedBox(combined: ciphertext), using: key)
      guard data.count == value.rawBytes, CloudSyncBytes.hash(data) == value.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      return data
    }
  }
  private actor Ranges {
    private var originals: [String: Data] = [:]
    private var files: [String: (id: String, version: String, hash: String)] = [:]
    private var fileOriginals: [String: ArrivalPinnedRangeStage.Original] = [:]
    private(set) var authored: [ArrivalEntry] = []
    private var corrupt = false
    private var readGate: Gate?
    func pauseNextRead(_ gate: Gate) { readGate = gate }
    func corruptReads() { corrupt = true }
    func retained(_ entry: ArrivalEntry, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
      var data = Data(), offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let part = try await read(offset, 4096)
        guard !part.isEmpty, Int64(part.count) <= entry.rawBytes.value - offset else { throw ArrivalFailure.checksumMismatch }
        data.append(part); offset += Int64(part.count)
      }
      guard CloudSyncBytes.hash(data) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      let original = ArrivalPinnedRangeStage.Original(sourceId: "synthetic-registered-file-owner", originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
      originals[original.originalId] = data
      return original
    }
    func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) async throws -> Data {
      if let gate = readGate { readGate = nil; await gate.pass() }
      guard let data = originals[original.originalId], offset >= 0, offset <= Int64(data.count), maximum > 0 else {
        throw ArrivalFailure.unavailable
      }
      if corrupt, !data.isEmpty { return Data([0]) }
      return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
    }
    func register(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      guard originals[original.originalId].map(CloudSyncBytes.hash) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      authored.append(entry)
    }
    func link(_ url: URL, project: String?) async throws -> BackendBrowserScrapingStore.ArrivalFile {
      let data = try Data(contentsOf: url)
      let hash = CloudSyncBytes.hash(data)
      let existing = files[url.path]
      let id = existing?.id ?? UUID().uuidString.lowercased()
      let version = existing?.hash == hash ? existing?.version ?? UUID().uuidString.lowercased() : UUID().uuidString.lowercased()
      files[url.path] = (id, version, hash)
      let path = try PortablePath(anchor: .deck, segments: ["synthetic-files", id])
      let entry = ArrivalEntry(kind: "files", recordId: id, projectId: project, rootId: path.rootId,
        versionId: version, parents: existing.map { $0.version == version ? [] : [$0.version] } ?? [],
        originDeviceId: ArrivalG28Tests.device, modifiedAt: 21, storageClass: .secrets, keyEpoch: 2,
        platforms: [.macos], path: path, payloadType: "td-arrival-file-1", payload: CloudValue(.object([])),
        rawBytes: try ArrivalCounter(Int64(data.count)), rawSha256: hash, slices: [])
      let original = try await retained(entry) { offset, maximum in
        data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
      }
      // Reopen actual scratch bytes before issuing this synthetic file-owner receipt.
      guard CloudSyncBytes.hash(try Data(contentsOf: url)) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      fileOriginals[entry.recordId + "#" + entry.versionId] = original
      return try .init(entry: entry, original: original, receipt: .init(recordId: id, versionId: version, rawSha256: hash))
    }
    func delivered(_ file: BackendBrowserScrapingStore.ArrivalFile) -> Bool {
      fileOriginals[file.entry.recordId + "#" + file.entry.versionId] == file.original
    }
    nonisolated func ports() -> BackendBrowserScrapingStore.ArrivalContent {
      .init(retain: { try await self.retained($0, read: $1) },
        read: { try await self.read($0, offset: $1, maximum: $2) },
        register: { try await self.register($0, original: $1) })
    }
  }

  private static func make(root passedRoot: URL? = nil, secrets passedSecrets: Secrets? = nil,
    ranges passedRanges: Ranges? = nil, subject: String = ArrivalG28Tests.subject,
    partitions: [String?] = [ArrivalG28Tests.project],
    check: @escaping @Sendable () async throws -> Void = {}) async throws -> Harness {
    let root = passedRoot ?? Bundle(for: ArrivalG28Tests.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("arrival-g28-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = BackendBrowserScrapingStore(dataRoot: root, changed: { _ in })
    let lifetime = CloudArrivalWriteLifetime(), gate = Gate()
    let secrets = try passedSecrets ?? Secrets(root: root, gate: gate)
    let ranges = passedRanges ?? Ranges()
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: check)
    let state = State()
    let binding = BackendBrowserScrapingStore.ArrivalBinding(subject: subject, deviceID: device, keyEpoch: 2,
      authority: authority, seal: { try await secrets.seal($0) }, open: { try await secrets.open($0) },
      partitions: { scope in
        if let projects = scope?.projects { return partitions.filter { $0.map(projects.contains) == true } }
        return partitions
      }, project: { _, _ in partitions.first ?? nil }, link: { try await ranges.link($0, project: $1) },
      delivered: { file in
        guard state.delivered.withLock({ $0 }) else { return false }
        return await ranges.delivered(file)
      }, finalCheck: { entry, _ in
        guard state.finalAllowed.withLock({ $0 }) else { throw CancellationError() }
        if let entry { state.reads.withLock { $0.append(entry.projectId) } }
      }, computerName: { _ in "Synthetic computer" })
    _ = try await store.arrivalBind(binding)
    let owner = try await store.arrivalHistory(ranges: ranges.ports(), lifetime: lifetime)
    return .init(root: root, store: store, lifetime: lifetime, authority: authority, binding: binding,
      secrets: secrets, ranges: ranges, owner: owner, gate: gate, state: state)
  }
  private static func append(_ harness: Harness, run: String = "original-run", at: Double = 41, title: String = "First") async throws {
    try await harness.store.appendRun(run, profile: "default", file: "coverage.jsonl", value: .object([
      .init("at", .number(at)), .init("title", .string(title)), .init("running", .bool(true)), .init("enqueue", .bool(true)),
      .init("url", .string("https://scrape.example.test/")), .init("captured", .number(3))]))
  }
  private static func adapter(_ owner: BackendArrivalB7HistoryOwner) -> BackendArrivalHistory {
    .init(ports: .init(inventory: owner.inventory, authorize: {}, disposition: { _ in .required }, isPublished: { _ in true },
      filesVerified: owner.filesVerified, mergeRetaining: owner.mergeRetaining, verify: owner.verify, removal: owner.removal))
  }
  private static func scope(projects: Set<String>? = [ArrivalG28Tests.project], folders: [String]? = nil,
    providers: Set<String>? = nil, subject: String = ArrivalG28Tests.subject) -> BackendArrivalB10Scope {
    .init(subject: subject, revision: "original-grant-revision", rpc: .init(caller: .internalEngine, ownerID: "synthetic-session"),
      projects: projects, folders: folders, providers: providers)
  }
  private static func item(_ entry: ArrivalEntry) -> CloudDeleteItem {
    .init(id: entry.recordId, kind: BackendBrowserScrapingStore.arrivalKeeperRoute,
      name: entry.payload.raw["value"]["event"]["title"].string ?? "Scrape history", place: entry.recordId)
  }
  private static func actor(group: String = UUID().uuidString.lowercased()) -> CloudDeleteActor {
    .init(by: .ai, mac: device, macName: "Synthetic computer", session: "Original session", at: 85, group: group)
  }

  @Test func emptyReadableActualRootIsExplicitCompleteZero() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let inventory = try await h.owner.inventory()
    #expect(inventory.entries.isEmpty)
    #expect(inventory.coverage == [.init(category: .scrape, items: 0, complete: true)])
    let facts = try await h.store.arrivalEvidence(lifetime: h.lifetime)
    #expect(facts.count == 1)
    if case .complete(let items, let bytes, _) = facts[0].coverage { #expect(items == 0 && bytes == 0) }
    else { Issue.record("Readable empty source was not an explicit zero") }
  }
  @Test(arguments: ["missing", "regular-file", "symlink", "unreadable"])
  func damagedRootNeverBecomesCompleteZero(_ kind: String) async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try FileManager.default.removeItem(at: h.root)
    switch kind {
    case "regular-file": try Data([1]).write(to: h.root)
    case "symlink": try FileManager.default.createSymbolicLink(at: h.root, withDestinationURL: h.root.deletingLastPathComponent())
    case "unreadable":
      try FileManager.default.createDirectory(at: h.root, withIntermediateDirectories: true)
      try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: h.root.path)
    default: break
    }
    defer { if kind == "unreadable" { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: h.root.path) } }
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test func nonemptyRunKeepsOriginalRunRevisionFileIdentityAndReceipt() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let first = try #require(try await h.owner.inventory().entries.first)
    try await Self.append(h, at: 52, title: "Second")
    let inventory = try await h.owner.inventory()
    #expect(inventory.entries.count == 2)
    #expect(inventory.entries.contains(first))
    let newest = try #require(inventory.entries.last)
    #expect(newest.parents == [first.versionId])
    #expect(newest.originDeviceId == Self.device && newest.modifiedAt == 52)
    let record = try BackendArrivalHistory.record(first)
    #expect(record.value.raw["runID"].string == "original-run")
    #expect(record.files.count == 1)
    let link = try #require(record.value.raw["links"].elements?.first)
    #expect(link["entry"]["recordId"].string == record.files.first)
    #expect(link["receiptRecord"].string == record.files.first)
    #expect(try await h.owner.filesVerified(record))
  }
  @Test func concurrentRealRunWritersDoNotLoseEitherOriginal() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    async let first: Void = Self.append(h, at: 41, title: "One")
    async let second: Void = Self.append(h, at: 42, title: "Two")
    _ = try await (first, second)
    let entries = try await h.owner.inventory().entries
    #expect(entries.count == 2)
    #expect(Set(try entries.map { try BackendArrivalHistory.record($0).value.raw["event"]["title"].string }) == Set(["One", "Two"]))
    #expect(try await h.store.readRun("original-run", profile: "default", file: "coverage.jsonl").count == 2)
  }
  @Test func originalIDsAndReceiptsSurviveStoreReopen() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try await h.owner.inventory().entries
    await h.store.arrivalDetach(h.binding.id)
    let next = try await Self.make(root: h.root, secrets: h.secrets, ranges: h.ranges)
    #expect(try await next.owner.inventory().entries == original)
  }
  @Test func filenamesCannotInventAHistoryOwner() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let path = h.root.appendingPathComponent("scrape/runs/looks-like-an-original")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    try Data("default\n".utf8).write(to: path.appendingPathComponent("profile"))
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
    #expect(await h.ranges.authored.isEmpty)
  }
  @Test func unparseableOrExtraSourceFileRefusesTheWholeCut() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    try Data("unassigned retained bytes".utf8).write(to: h.root.appendingPathComponent("scrape/runs/original-run/extra.bin"))
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test func currentAdmissionDoesNotInventLostLegacyRevisions() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let run = h.root.appendingPathComponent("scrape/runs/original-run")
    try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
    try Data("default\n".utf8).write(to: run.appendingPathComponent("profile"))
    try Data("{\"at\":10,\"title\":\"Legacy value without an author or revision\"}\n".utf8)
      .write(to: run.appendingPathComponent("coverage.jsonl"))
    try await Self.append(h)
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
    let admitted = await h.ranges.authored
    #expect(admitted.count == 1)
    #expect(admitted[0].modifiedAt == 41)
    #expect(admitted[0].payload.raw["value"]["priorOriginalsKnown"].bool == false)
  }
  @Test func failedDelegatedFactIsDifferentFromExplicitZero() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try FileManager.default.removeItem(at: h.root)
    let facts = try await h.store.arrivalEvidence(lifetime: h.lifetime)
    #expect(facts.count == 1)
    if case .failed(let code) = facts[0].coverage { #expect(!code.isEmpty) }
    else { Issue.record("Missing root was reported as complete") }
  }
  @Test func missingLinkedReceiptIsIncompleteRatherThanZero() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    h.state.delivered.withLock { $0 = false }
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test(arguments: ["record", "version", "hash", "normalized", "original-length", "original-class", "original-epoch"])
  func wrongFileReceiptOrOriginalCannotBeAdmitted(_ field: String) async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let file = h.root.appendingPathComponent("synthetic-file")
    try Data("original".utf8).write(to: file)
    let link = try await h.ranges.link(file, project: Self.project)
    let receipt = ArrivalPlacementReceipt(recordId: field == "record" ? "foreign-record" : link.entry.recordId,
      versionId: field == "version" ? UUID().uuidString.lowercased() : link.entry.versionId,
      rawSha256: field == "hash" ? String(repeating: "0", count: 64) : link.entry.rawSha256,
      normalizedSha256: field == "normalized" ? String(repeating: "1", count: 64) : nil)
    let original = ArrivalPinnedRangeStage.Original(sourceId: link.original.sourceId, originalId: link.original.originalId,
      rawBytes: field == "original-length" ? 1 : link.original.rawBytes, rawSha256: link.original.rawSha256,
      storageClass: field == "original-class" ? .brain : link.original.storageClass,
      keyEpoch: field == "original-epoch" ? 99 : link.original.keyEpoch)
    #expect(throws: (any Error).self) { try BackendBrowserScrapingStore.ArrivalFile(entry: link.entry, original: original, receipt: receipt) }
  }
  @Test func aForeignOriginalHandleCannotBorrowAnotherFilesReceipt() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try #require(try await h.owner.inventory().entries.first)
    let record = try BackendArrivalHistory.record(original)
    var value = record.value.raw
    var links = try #require(value["links"].elements)
    let foreign = links[0]["original"].setting("originalId", .string(UUID().uuidString.lowercased()))
    links[0] = links[0].setting("original", foreign)
    value = value.setting("links", .array(links))
    let candidate = try BackendArrivalHistory.entry(.init(category: .scrape, id: record.id, projectId: record.projectId,
      value: CloudValue(value), files: record.files), revision: .init(id: UUID().uuidString.lowercased(), parents: [original.versionId],
        deviceId: Self.device, modifiedAt: 42, keyEpoch: 2))
    await #expect(throws: (any Error).self) { try await Self.adapter(h.owner).place(candidate) }
    #expect(try await h.owner.inventory().entries == [original])
  }
  @Test func independentRangeReadbackDetectsChangedFileBytes() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    await h.ranges.corruptReads()
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test func missingSourceNeverCreatesTravellingRemovalIntent() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try await h.owner.inventory().entries
    try FileManager.default.removeItem(at: h.root.appendingPathComponent("scrape/runs/original-run/coverage.jsonl"))
    #expect(try await h.owner.inventory().entries == original)
    let answer = try await h.store.arrivalW8Perform(.pending, lease: h.authority.keeperLease)
    guard case .pending(let pending) = answer else { Issue.record("Wrong keeper answer"); return }
    #expect(pending.isEmpty)
  }
  @Test func inertMergeKeepsSignedOriginalAndNeverStartsCapture() async throws {
    let source = try await Self.make(); defer { try? FileManager.default.removeItem(at: source.root) }
    try await Self.append(source)
    let entry = try #require(try await source.owner.inventory().entries.first)
    let target = try await Self.make(ranges: source.ranges); defer { try? FileManager.default.removeItem(at: target.root) }
    let receipt = try await Self.adapter(target.owner).place(entry)
    #expect(receipt.versionId == entry.versionId && receipt.rawSha256 == entry.rawSha256)
    #expect(try await Self.adapter(target.owner).verify(entry))
    let value = try #require(try await target.store.arrivalManual(allowBin: true).open(entry.recordId, nil))
    let opened = try NativeRPCValue.parseJSON(value)
    #expect(opened["original"]["value"]["event"]["running"].bool == true)
    #expect(opened["readable"]["event"]["running"].isNullish)
    #expect(!FileManager.default.fileExists(atPath: target.root.appendingPathComponent("browser-captures").path))
    #expect(try await target.owner.inventory().entries == [entry])
  }
  @Test func mergeRetainsLoserAndAncestryBeatsLargerClock() async throws {
    let source = try await Self.make(); defer { try? FileManager.default.removeItem(at: source.root) }
    try await Self.append(source, at: 900)
    let parent = try #require(try await source.owner.inventory().entries.first)
    try await Self.append(source, at: 41, title: "Descendant")
    let child = try #require(try await source.owner.inventory().entries.last)
    let target = try await Self.make(ranges: source.ranges); defer { try? FileManager.default.removeItem(at: target.root) }
    _ = try await Self.adapter(target.owner).place(child)
    _ = try await Self.adapter(target.owner).place(parent)
    let rows = try await target.owner.inventory().entries
    #expect(Set(rows.map(\.versionId)) == Set([parent.versionId, child.versionId]))
    let shown = try #require(try await target.store.arrivalManual(allowBin: true).open(child.recordId, nil))
    #expect(try NativeRPCValue.parseJSON(shown)["original"]["value"]["event"]["title"].string == "Descendant")
  }
  @Test func sameOriginalIDWithChangedPayloadIsRejected() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let entry = try #require(try await h.owner.inventory().entries.first)
    let old = try BackendArrivalHistory.record(entry)
    let forged = try BackendArrivalHistory.entry(.init(category: .scrape, id: old.id, projectId: old.projectId,
      value: CloudValue(old.value.raw.setting("runID", .string("a-different-run"))), files: old.files),
      revision: .init(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId,
        modifiedAt: entry.modifiedAt, keyEpoch: entry.keyEpoch))
    await #expect(throws: (any Error).self) { try await Self.adapter(h.owner).place(forged) }
    #expect(try await h.owner.inventory().entries == [entry])
  }
  @Test func differentAccountCannotReadTheExistingOwnerEnvelope() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    await h.store.arrivalDetach(h.binding.id)
    let other = try await Self.make(root: h.root, secrets: h.secrets, ranges: h.ranges,
      subject: "5b987675-fbd6-4092-b286-a9219cc5cafe")
    await #expect(throws: (any Error).self) { try await other.owner.inventory() }
  }
  @Test(arguments: ["account", "attachment", "grant", "task"])
  func suspendedMutationChecksAuthorityAtItsFinalWriterCommit(_ authority: String) async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    await h.gate.arm()
    let pending = Task { try await Self.append(h) }
    await h.gate.reached()
    switch authority {
    case "account": h.lifetime.invalidate()
    case "attachment": h.authority.invalidate()
    case "grant": h.state.finalAllowed.withLock { $0 = false }
    default: pending.cancel()
    }
    await h.gate.release()
    await #expect(throws: (any Error).self) { try await pending.value }
    #expect(!FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/arrival/project-" + CloudSyncBytes.hash(Data(Self.project.utf8)) + ".json").path))
  }
  @Test func detachDrainsSuspendedStagesAndOnlyItsObservations() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let changes = try await h.owner.changes()
    #expect(await h.store.arrivalObservationCount() == 1)
    await h.gate.arm()
    let pending = Task { try await Self.append(h) }
    await h.gate.reached()
    let drained = Flag()
    let stop = Task { await h.store.arrivalDetach(h.binding.id); drained.value.withLock { $0 = true } }
    // Await the stream's explicit cancellation signal instead of sleeping/polling for detach.
    var iterator = changes.makeAsyncIterator()
    await #expect(throws: (any Error).self) { _ = try await iterator.next() }
    #expect(!drained.value.withLock { $0 })
    await h.gate.release()
    _ = await pending.result
    await stop.value
    #expect(drained.value.withLock { $0 })
    #expect(await h.store.arrivalObservationCount() == 0)
  }
  @Test func oldDetachCannotRetireANewerBinding() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let oldManual = try await h.store.arrivalManual(allowBin: true)
    let oldOwners = try await oldManual.owners()
    await h.store.arrivalDetach(h.binding.id)
    let newBinding = BackendBrowserScrapingStore.ArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 2,
      authority: h.authority, seal: { try await h.secrets.seal($0) }, open: { try await h.secrets.open($0) },
      partitions: { _ in [Self.project] }, project: { _, _ in Self.project }, link: { try await h.ranges.link($0, project: $1) },
      delivered: { await h.ranges.delivered($0) }, finalCheck: { _, _ in }, computerName: { _ in "Synthetic computer" })
    _ = try await h.store.arrivalBind(newBinding)
    let current = try await h.store.arrivalHistory(ranges: h.ranges.ports(), lifetime: h.lifetime)
    await h.store.arrivalDetach(h.binding.id)
    #expect(try await current.inventory().entries.isEmpty)
    let opens = await h.secrets.opens
    await #expect(throws: (any Error).self) { try await oldManual.contents() }
    await #expect(throws: (any Error).self) { try await oldManual.open("any-old-id", nil) }
    #expect(await h.secrets.opens == opens)
    let oldKeeper = try #require(oldOwners[BackendBrowserScrapingStore.arrivalKeeperRoute])
    #expect(await oldKeeper.canDeleteEverywhere() == false)
  }
  @Test func aLateHistoryFactoryCannotReplaceTheNewAttachmentContent() async throws {
    let admission = Gate()
    let h = try await Self.make(check: { await admission.pass() })
    defer { try? FileManager.default.removeItem(at: h.root) }
    await admission.arm()
    let oldFactory = Task { try await h.store.arrivalHistory(ranges: h.ranges.ports(), lifetime: h.lifetime) }
    await admission.reached()
    await h.store.arrivalDetach(h.binding.id)
    let freshRanges = Ranges()
    let binding = BackendBrowserScrapingStore.ArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 2,
      authority: h.authority, seal: { try await h.secrets.seal($0) }, open: { try await h.secrets.open($0) },
      partitions: { _ in [Self.project] }, project: { _, _ in Self.project },
      link: { try await freshRanges.link($0, project: $1) }, delivered: { await freshRanges.delivered($0) },
      finalCheck: { _, _ in }, computerName: { _ in "Synthetic computer" })
    _ = try await h.store.arrivalBind(binding)
    let current = try await h.store.arrivalHistory(ranges: freshRanges.ports(), lifetime: h.lifetime)
    await admission.release()
    await #expect(throws: (any Error).self) { try await oldFactory.value }
    try await Self.append(h)
    #expect(await freshRanges.authored.count == 1)
    #expect(try await current.inventory().entries.count == 1)
  }
  @Test func scopedFileReadRechecksTheOriginalGrantAfterSuspension() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let entry = try #require(try await h.owner.inventory().entries.first)
    let record = try BackendArrivalHistory.record(entry)
    let selected = try h.owner.arrivalScoped(Self.scope())
    let gate = Gate()
    await gate.arm()
    await h.ranges.pauseNextRead(gate)
    let pending = Task { try await selected.filesVerified(record) }
    await gate.reached()
    h.state.finalAllowed.withLock { $0 = false }
    await gate.release()
    await #expect(throws: (any Error).self) { try await pending.value }
  }
  @Test func scopedReadRequiresKnownCompletePartitionBeforeEnumeration() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let selected = try h.owner.arrivalScoped(Self.scope())
    await #expect(throws: (any Error).self) { try await selected.inventory() }
    _ = try await h.owner.inventory()
    #expect(try await selected.inventory().entries.isEmpty)
    try await Self.append(h)
    await #expect(throws: (any Error).self) { try await selected.inventory() }
    let complete = try await h.owner.inventory()
    #expect(try await selected.inventory().entries == complete.entries)
  }
  @Test(arguments: ["folder", "provider", "account"])
  func unsupportedOrForeignScopeRefusesBeforeOwnerRead(_ scope: String) async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let opens = await h.secrets.opens
    let selected = scope == "folder" ? Self.scope(folders: ["/synthetic/project/subfolder"]) :
      scope == "provider" ? Self.scope(providers: ["codex"]) :
      Self.scope(subject: "5b987675-fbd6-4092-b286-a9219cc5cafe")
    #expect(throws: (any Error).self) { try h.owner.arrivalScoped(selected) }
    #expect(await h.secrets.opens == opens)
  }
  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func constructionWithoutActivationDoesNoArrivalIO(_ mode: String) async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g28-inert-" + mode + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = BackendBrowserScrapingStore(dataRoot: root, changed: { _ in })
    #expect(!FileManager.default.fileExists(atPath: root.path))
    await #expect(throws: (any Error).self) { try await store.arrivalHistory(ranges: Ranges().ports(), lifetime: CloudArrivalWriteLifetime()) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
  }
  @Test func legacyLocalWriterStillWorksWithoutCryptoOrAccountActivation() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g28-legacy-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = BackendBrowserScrapingStore(dataRoot: root, changed: { _ in })
    try await store.appendRun("local-run", profile: "default", file: "coverage.jsonl", value: .object([.init("at", .number(1))]))
    #expect(try await store.readRun("local-run", profile: "default", file: "coverage.jsonl").count == 1)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("scrape/arrival").path))
    await #expect(throws: (any Error).self) { try await store.arrivalB7HistoryInventory() }
  }
  @Test func actualWriterChangesReachAndThenDrainTheOwnedSubscription() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let stream = try await h.owner.changes()
    try await Self.append(h)
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == BackendArrivalHistory.kind)
    await h.store.arrivalDetach(h.binding.id)
    await #expect(throws: (any Error).self) { _ = try await iterator.next() }
    #expect(await h.store.arrivalObservationCount() == 0)
  }
  @Test func failedFileAdmissionStillNotifiesTheCommonSourceObserver() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let stream = try await h.owner.changes()
    h.state.delivered.withLock { $0 = false }
    await #expect(throws: (any Error).self) { try await Self.append(h) }
    var iterator = stream.makeAsyncIterator()
    #expect(try await iterator.next() == BackendArrivalHistory.kind)
    let facts = try await h.store.arrivalEvidence(lifetime: h.lifetime)
    let fact = try #require(facts.first)
    if case .failed = fact.coverage {} else { Issue.record("Unadmitted bytes became complete") }
    await h.store.arrivalDetach(h.binding.id)
  }
  @Test func activeLegacyClearCannotRelabelAnUnattributedActionAsAHandDelete() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await h.store.appendRun("ledger-run", profile: "default", file: "ledger.jsonl", value: .object([.init("at", .number(41))]))
    let original = try #require(try await h.owner.inventory().entries.first)
    await #expect(throws: (any Error).self) { try await h.store.clearLedgers("default") }
    await #expect(throws: (any Error).self) { try await h.store.clearCapture("default") }
    #expect(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/runs/ledger-run/ledger.jsonl").path))
    #expect(try await h.owner.inventory().entries == [original])
    guard case .marks(let marks) = try await h.store.arrivalW8Perform(.notHere, lease: h.authority.keeperLease),
      case .pending(let pending) = try await h.store.arrivalW8Perform(.pending, lease: h.authority.keeperLease) else {
      Issue.record("Wrong keeper answer"); return
    }
    #expect(marks.isEmpty && pending.isEmpty)
  }
  @Test func exactEverywhereDeleteKeepsOnlySelectedRawRunAndGroupReceipts() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    try await Self.append(h, run: "unrelated-run", at: 42)
    let entries = try await h.owner.inventory().entries
    let selected = try #require(entries.first { (try? BackendArrivalHistory.record($0).value.raw["runID"].string) == "original-run" })
    let actor = Self.actor()
    _ = try await h.store.arrivalW8Perform(.delete([Self.item(selected)], [selected], .everywhere, actor), lease: h.authority.keeperLease)
    #expect(!FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/runs/original-run/coverage.jsonl").path))
    #expect(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/runs/unrelated-run/coverage.jsonl").path))
    #expect(try await h.owner.inventory().entries.count == 1)
    let answer = try await h.store.arrivalW8Perform(.pending, lease: h.authority.keeperLease)
    guard case .pending(let pending) = answer else { Issue.record("Wrong keeper answer"); return }
    #expect(pending.count == 1 && pending[0].intent.group == actor.group)
    #expect(pending[0].publicationReceipt == nil)
    #expect(try await h.store.arrivalManual(allowBin: true).open(selected.recordId, selected.versionId) != nil)
  }
  @Test func oneItemDeleteCapturesEveryRetainedOriginalRevision() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    try await Self.append(h, at: 42, title: "Second")
    let originals = try await h.owner.inventory().entries
    let newest = try #require(originals.last)
    _ = try await h.store.arrivalW8Perform(.delete([Self.item(newest)], originals, .everywhere, Self.actor()), lease: h.authority.keeperLease)
    guard case .pending(let pending) = try await h.store.arrivalW8Perform(.pending, lease: h.authority.keeperLease) else {
      Issue.record("Wrong keeper answer"); return
    }
    #expect(pending.count == 1 && pending[0].entries.count == 2)
    #expect(try await h.owner.inventory().entries.isEmpty)
    let manual = try await h.store.arrivalManual(allowBin: true)
    for original in originals { #expect(try await manual.open(original.recordId, original.versionId) != nil) }
  }
  @Test func delayedOriginalCannotResurrectAnEverywhereRemoval() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try #require(try await h.owner.inventory().entries.first)
    _ = try await h.store.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, Self.actor()), lease: h.authority.keeperLease)
    await #expect(throws: (any Error).self) { try await Self.adapter(h.owner).place(original) }
    #expect(try await h.owner.inventory().entries.isEmpty)
  }
  @Test func capturedS14TupleRemovesInertlyAndRetainsExactManualOriginal() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try #require(try await h.owner.inventory().entries.first)
    let prepared = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: Self.actor())
    let tombstone = prepared.entries[0]
    let answer = try await h.store.arrivalW8Perform(.removeVerified(tombstone, BackendArrivalW8Delete.intent(tombstone),
      ArrivalCounter(7), 1000), lease: h.authority.keeperLease)
    guard case .receipt(let receipt) = answer else { Issue.record("No owner receipt"); return }
    #expect(receipt.recordId == tombstone.recordId && receipt.versionId == tombstone.versionId)
    #expect(try await h.owner.inventory().entries.isEmpty)
    #expect(try await h.store.arrivalManual(allowBin: true).open(original.recordId, original.versionId) != nil)
    #expect(!FileManager.default.fileExists(atPath: h.root.appendingPathComponent("browser-captures").path))
  }
  @Test func removingOneBlockRewritesItsDerivedLogWithoutRemovingOtherBlocks() async throws {
    let first = try await Self.make(); defer { try? FileManager.default.removeItem(at: first.root) }
    _ = try await first.store.recordBlock(profile: "default", evidence: .object([.init("httpStatus", .number(403))]), png: nil, note: "First observation")
    let removed = try #require(try await first.owner.inventory().entries.first)
    await first.store.arrivalDetach(first.binding.id)
    let next = try await Self.make(root: first.root, secrets: first.secrets, ranges: first.ranges)
    _ = try await next.store.recordBlock(profile: "default", evidence: .object([.init("httpStatus", .number(429))]), png: nil, note: "Second observation")
    _ = try await next.store.arrivalW8Perform(.delete([Self.item(removed)], [removed], .everywhere, Self.actor()), lease: next.authority.keeperLease)
    let display = try await next.store.blocks("default", limit: 200, since: 0)["blocks"].elements ?? []
    #expect(display.count == 1 && display[0]["note"].string == "Second observation")
    #expect(try await next.owner.inventory().entries.count == 1)
    #expect(try await next.store.arrivalManual(allowBin: true).open(removed.recordId, removed.versionId) != nil)
  }
  @Test func repeatedDeleteRepairsExactlyTheOriginalPendingAction() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let selected = try #require(try await h.owner.inventory().entries.first)
    let action = BackendArrivalW8Delete.OwnerAction.delete([Self.item(selected)], [selected], .everywhere, Self.actor())
    _ = try await h.store.arrivalW8Perform(action, lease: h.authority.keeperLease)
    _ = try await h.store.arrivalW8Perform(action, lease: h.authority.keeperLease)
    guard case .pending(let pending) = try await h.store.arrivalW8Perform(.pending, lease: h.authority.keeperLease) else {
      Issue.record("Wrong keeper answer"); return
    }
    #expect(pending.count == 1)
  }
  @Test func cloudDeleteKeepsDeviceBytesAndOnlyOnThisComputerMark() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let selected = try #require(try await h.owner.inventory().entries.first)
    _ = try await h.store.arrivalW8Perform(.delete([Self.item(selected)], [selected], .cloud, Self.actor()), lease: h.authority.keeperLease)
    #expect(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/runs/original-run/coverage.jsonl").path))
    #expect(try await h.store.arrivalW8Mark(selected, lease: h.authority.keeperLease)?.mark == .onlyOnThisMac)
    #expect(try await h.owner.inventory().entries.isEmpty)
  }
  @Test func wrongExpectedOriginalAndFinalCallerLeaseCannotDeleteAnything() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let selected = try #require(try await h.owner.inventory().entries.first)
    let revoked = BackendArrivalW8Delete.Lease(account: h.lifetime, attachment: CloudArrivalWriteLifetime(), allowed: { _ in false })
    await #expect(throws: (any Error).self) {
      try await h.store.arrivalW8Perform(.delete([Self.item(selected)], [selected], .everywhere, Self.actor()), lease: revoked)
    }
    #expect(try await h.owner.inventory().entries == [selected])
    try await Self.append(h, at: 42, title: "New head")
    await #expect(throws: (any Error).self) {
      try await h.store.arrivalW8Perform(.delete([Self.item(selected)], [selected], .everywhere, Self.actor()), lease: h.authority.keeperLease)
    }
    #expect(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("scrape/runs/original-run/coverage.jsonl").path))
  }
  @Test func unsignedRemovalAndAcknowledgementCannotStartRetention() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let selected = try #require(try await h.owner.inventory().entries.first)
    let prepared = try BackendArrivalW8Delete.publication([selected], scope: .everywhere, actor: Self.actor())
    await #expect(throws: (any Error).self) { try await h.store.arrivalW8Perform(.remove(prepared.entries[0], BackendArrivalW8Delete.intent(prepared.entries[0])), lease: h.authority.keeperLease) }
    #expect(try await h.owner.inventory().entries == [selected])
    let pending = BackendArrivalW8Delete.PendingPublication(entries: prepared.entries, intent: prepared.intent)
    let inventory = try CloudArrivalAccountCatalog.inventory(prepared.entries, expectedKinds: [BackendArrivalHistory.kind], complete: true)
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try ArrivalCounter(1), parentGeneration: .zero,
      descriptorHash: String(repeating: "1", count: 64), inventory: inventory, sequence: try ArrivalCounter(1), committedAt: 1000)
    await #expect(throws: (any Error).self) { try await h.store.arrivalW8Perform(.published(pending, receipt), lease: h.authority.keeperLease) }
  }
  @Test func manualPutBackAuthorsFreshRevisionWithoutStartingScraping() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try #require(try await h.owner.inventory().entries.first)
    let actor = Self.actor()
    _ = try await h.store.arrivalW8Perform(.delete([Self.item(original)], [original], .everywhere, actor), lease: h.authority.keeperLease)
    let prepared = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: actor)
    _ = try await h.store.arrivalW8Perform(.putBack(actor.group), lease: h.authority.keeperLease)
    let restored = try #require(try await h.owner.inventory().entries.first)
    #expect(restored.versionId != original.versionId)
    #expect(restored.parents.contains(prepared.entries[0].versionId))
    #expect(try BackendArrivalHistory.record(restored) == BackendArrivalHistory.record(original))
    #expect(!FileManager.default.fileExists(atPath: h.root.appendingPathComponent("browser-captures").path))
  }
  @Test func putBackUsesTheRetainedWinningHeadRatherThanImportOrder() async throws {
    let source = try await Self.make(); defer { try? FileManager.default.removeItem(at: source.root) }
    try await Self.append(source, at: 900, title: "Ancestor")
    let parent = try #require(try await source.owner.inventory().entries.first)
    try await Self.append(source, at: 41, title: "Winning descendant")
    let child = try #require(try await source.owner.inventory().entries.last)
    let target = try await Self.make(ranges: source.ranges); defer { try? FileManager.default.removeItem(at: target.root) }
    _ = try await Self.adapter(target.owner).place(child)
    _ = try await Self.adapter(target.owner).place(parent)
    let originals = try await target.owner.inventory().entries
    let actor = Self.actor()
    _ = try await target.store.arrivalW8Perform(.delete([Self.item(child)], originals, .everywhere, actor), lease: target.authority.keeperLease)
    _ = try await target.store.arrivalW8Perform(.putBack(actor.group), lease: target.authority.keeperLease)
    let restored = try #require(try await target.owner.inventory().entries.first)
    #expect(try BackendArrivalHistory.record(restored) == BackendArrivalHistory.record(child))
    #expect(try BackendArrivalHistory.record(restored) != BackendArrivalHistory.record(parent))
  }
  @Test func exactManualPurgeKeepsOtherGroupMembersAndUnrelatedCurrentHistory() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h, run: "first")
    try await Self.append(h, run: "second")
    try await Self.append(h, run: "current")
    let entries = try await h.owner.inventory().entries
    let first = try #require(entries.first { $0.payload.raw["value"]["runID"].string == "first" })
    let second = try #require(entries.first { $0.payload.raw["value"]["runID"].string == "second" })
    let prepared = try BackendArrivalW8Delete.publication([first, second], scope: .everywhere, actor: Self.actor())
    for tombstone in prepared.entries {
      _ = try await h.store.arrivalW8Perform(.removeVerified(tombstone, BackendArrivalW8Delete.intent(tombstone),
        ArrivalCounter(7), 1000), lease: h.authority.keeperLease)
    }
    _ = try await h.store.arrivalW8Perform(.purge([Self.item(first)]), lease: h.authority.keeperLease)
    let manual = try await h.store.arrivalManual(allowBin: true)
    #expect(try await manual.open(first.recordId, first.versionId) == nil)
    #expect(try await manual.open(second.recordId, second.versionId) != nil)
    #expect(try await h.owner.inventory().entries.count == 1)
  }
  @Test func manualVersionCreatesFreshInertRevisionAndRetainsBothOriginals() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let original = try #require(try await h.owner.inventory().entries.first)
    try await Self.append(h, at: 42, title: "Second")
    let manual = try await h.store.arrivalManual(allowBin: true)
    try await manual.useVersion(original.recordId, original.versionId)
    let entries = try await h.owner.inventory().entries
    #expect(entries.count == 3)
    #expect(entries.contains(original))
    let fresh = try #require(entries.last)
    #expect(fresh.versionId != original.versionId)
    #expect(try BackendArrivalHistory.record(fresh) == BackendArrivalHistory.record(original))
    #expect(fresh.parents.contains(original.versionId))
  }
  @Test func binIsRefusedBeforeAnyOwnerOrHistoryReadForAITools() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let opens = await h.secrets.opens
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { try await h.store.arrivalManual(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { try await h.store.binGroups() }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { try await h.store.putBackGroup(UUID().uuidString.lowercased()) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { try await h.store.deleteForGood([]) }
    #expect(await h.secrets.opens == opens)
  }
  @Test func corruptedSealedOwnerIsAReadFailureNeverAnEmptySource() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    try await Self.append(h)
    let file = h.root.appendingPathComponent("scrape/arrival/project-" + CloudSyncBytes.hash(Data(Self.project.utf8)) + ".json")
    let pointer = try JSONDecoder().decode(BackendArrivalKeys.Sealed.self, from: Data(contentsOf: file))
    try Data([0, 1, 2]).write(to: h.root.appendingPathComponent("synthetic-custody/" + pointer.reference))
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test func symlinkAtOwnerPointerCannotRedirectACommit() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    _ = try await h.owner.inventory()
    let file = h.root.appendingPathComponent("scrape/arrival/project-" + CloudSyncBytes.hash(Data(Self.project.utf8)) + ".json")
    let outside = h.root.appendingPathComponent("untouched")
    try Data("keeper sentinel".utf8).write(to: outside)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
    await #expect(throws: (any Error).self) { try await Self.append(h) }
    #expect(try String(contentsOf: outside, encoding: .utf8) == "keeper sentinel")
  }
  @Test func activeCaptureCannotMasqueradeAsCompleteHistory() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    _ = try await h.store.startCapture(profile: "default", runID: "capture-run", pageURL: "https://scrape.example.test/",
      bounds: .init(), bodyKinds: [], visibility: "explicit-fetch")
    await #expect(throws: (any Error).self) { try await h.owner.inventory() }
  }
  @Test func stoppedCaptureRetainsEveryBodyAndImportsWithoutStartingOne() async throws {
    let h = try await Self.make(); defer { try? FileManager.default.removeItem(at: h.root) }
    let capture = try await h.store.startCapture(profile: "default", runID: "capture-run", pageURL: "https://scrape.example.test/",
      bounds: .init(), bodyKinds: ["fetch"], visibility: "explicit-fetch")
    let url = try #require(URL(string: "https://scrape.example.test/body"))
    try await h.store.record(capture, response: .init(url: url, kind: "fetch",
      status: 200, body: Data("original-body".utf8), source: "synthetic-owner"))
    _ = try await h.store.stopCapture(capture, pageURL: "https://scrape.example.test/", title: "Original capture")
    let rows = try await h.owner.inventory().entries
    #expect(rows.count == 2)
    #expect(try rows.map { try BackendArrivalHistory.record($0).files.count }.reduce(0, +) == 5)
    for row in rows { #expect(try await h.owner.filesVerified(BackendArrivalHistory.record(row))) }
  }
  @Test(arguments: [201, 257])
  func cappedBlockDisplayDoesNotDefineCompleteOwnerInventory(_ count: Int) async throws {
    let initial = try await Self.make(); defer { try? FileManager.default.removeItem(at: initial.root) }
    var current = initial
    for index in 0..<count {
      if index > 0 {
        await current.store.arrivalDetach(current.binding.id)
        current = try await Self.make(root: initial.root, secrets: initial.secrets, ranges: initial.ranges)
      }
      _ = try await current.store.recordBlock(profile: "default", evidence: .object([.init("httpStatus", .number(403))]), png: nil, note: "No synthetic picture")
    }
    #expect(try await current.store.blocks("default", limit: 200, since: 0)["blocks"].elements?.count == 200)
    #expect(try await current.owner.inventory().entries.count == count)
  }
}
