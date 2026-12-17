import CryptoKit
import Foundation
import Testing
import Synchronization
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalG6Tests {
  private typealias Partition = ArrivalE1CatalogueInventory.Partition
  private typealias Fact = BackendArrivalDelegatedEvidence.Fact
  private static let subject = "60000000-0000-4000-8000-000000000001"
  private static let device = "60000000-0000-4000-8000-000000000002"
  private static let root = Data(repeating: 61, count: 32)

  private static func entry(_ id: String = "original", kind: String = "memory", project: String? = nil,
    storage: CloudStorageClass = .brain, version: String = UUID().uuidString.lowercased()) throws -> ArrivalEntry {
    let value = CloudValue(.object([.init("value", .string(id))]))
    let bytes = try CloudArrivalWire.encode(value)
    return .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: version,
      parents: [], originDeviceId: device, modifiedAt: 37, storageClass: storage, keyEpoch: 1,
      platforms: [.macos], payloadType: "record", payload: value,
      rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
  }
  private static func inventory(_ entries: [ArrivalEntry], projects: Set<String> = []) throws -> ArrivalInventory {
    try ArrivalE1CatalogueInventory.inventory(entries, expectedKinds: BackendArrivalCatalogRuntime.contentKinds,
      projects: projects, preserving: nil)
  }
  private static func header(_ inventory: ArrivalInventory) throws -> ArrivalIndexHeader {
    .init(projectId: nil, generation: try .init(1), parentGenerations: [.zero], scanComplete: inventory.complete,
      kindRoots: CloudValue(.object(inventory.kinds.map { .init($0.kind, .string($0.root)) })),
      counts: CloudValue(.object(inventory.kinds.map { .init($0.kind, .string(String($0.items.value))) })), bytes: inventory.bytes)
  }

  private actor Gate {
    private var arrived = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func block() async {
      arrived = true
      arrival?.resume(); arrival = nil
      await withCheckedContinuation { release = $0 }
    }
    func wait() async {
      if !arrived { await withCheckedContinuation { arrival = $0 } }
    }
    func open() { release?.resume(); release = nil }
  }

  /// These are injected source ports. Production still obtains its facts from registered owners;
  /// this fixture has no provider, Keychain, installed app or live service dependency.
  private actor Owner {
    var kinds = BackendArrivalCatalogRuntime.contentKinds
    var projects: [String]? = []
    var rows: [Partition: [ArrivalEntry]] = [:]
    var failed = Set<String>(), missing = Set<String>(), incomplete = Set<String>(), lateFailure = Set<String>()
    var disposition: ArrivalLocalDisposition = .required
    var account = true, attachment = true
    var snapshots: [Partition] = []
    var evidenceReads = 0
    var replacementFacts: [Fact]?
    var wrongRoot: String?
    var revokeOnSecondEvidence: String?
    var changedProjectsOnSecondEvidence = false
    var gate: Gate?
    var blockedKind = "memory"

    func add(_ entry: ArrivalEntry) { rows[.init(kind: entry.kind, projectId: entry.projectId), default: []].append(entry) }
    func setProjects(_ projects: [String]?) { self.projects = projects }
    func fail(_ kind: String) { failed.insert(kind) }
    func omit(_ kind: String) { missing.insert(kind) }
    func partial(_ kind: String) { incomplete.insert(kind) }
    func late(_ kind: String) { lateFailure.insert(kind) }
    func setDisposition(_ value: ArrivalLocalDisposition) { disposition = value }
    func setFacts(_ facts: [Fact]) { replacementFacts = facts }
    func falsifyRoot(_ kind: String) { wrongRoot = kind }
    func revoke(_ which: String) { if which == "account" { account = false } else { attachment = false } }
    func revokeAtFinalEvidence(_ which: String) { revokeOnSecondEvidence = which }
    func changeProjectsAtFinalEvidence() { changedProjectsOnSecondEvidence = true }
    func block(_ gate: Gate, kind: String = "memory") { self.gate = gate; blockedKind = kind }
    func check() throws {
      try Task.checkCancellation()
      guard account && attachment else { throw CancellationError() }
    }
    func expected() -> Set<String> { Set(BackendArrivalCatalogRuntime.contentKinds.map { "source-" + $0 }) }
    func facts() throws -> [Fact] {
      if let replacementFacts { return replacementFacts }
      let scopes: [String?] = [nil] + (projects ?? []).map(Optional.some)
      return try BackendArrivalCatalogRuntime.contentKinds.sorted().flatMap { kind in
        try scopes.compactMap { project -> Fact? in
          if missing.contains(kind) { return nil }
          if failed.contains(kind) { return .init(sourceId: "source-" + kind, kind: kind, projectId: project, coverage: .failed(code: "unavailable")) }
          let proof = try ArrivalWholeSetProof.records((rows[.init(kind: kind, projectId: project)] ?? []).filter { $0.removed == nil })
          return .init(sourceId: "source-" + kind, kind: kind, projectId: project,
            coverage: .complete(items: proof.count, bytes: proof.bytes,
              root: wrongRoot == kind ? String(repeating: "a", count: 64) : proof.root))
        }
      }
    }
    func evidence() throws -> ArrivalE1CatalogueInventory.Evidence {
      evidenceReads += 1
      let value = try ArrivalE1CatalogueInventory.Evidence(facts: facts(), expectedSourceIds: expected())
      if evidenceReads == 2 {
        if let revokeOnSecondEvidence { revoke(revokeOnSecondEvidence) }
        if changedProjectsOnSecondEvidence { projects = ["late-project"] }
      }
      return value
    }
    func snapshot(_ kind: String, _ project: String?) async -> ArrivalSourceSnapshot {
      snapshots.append(.init(kind: kind, projectId: project))
      if kind == blockedKind, let gate { self.gate = nil; await gate.block() }
      let values = rows[.init(kind: kind, projectId: project)] ?? []
      let late = lateFailure.contains(kind)
      return .init(scanComplete: !incomplete.contains(kind), entries: AsyncThrowingStream { continuation in
        for value in values { continuation.yield(value) }
        if late { continuation.finish(throwing: ArrivalFailure.unavailable) } else { continuation.finish() }
      })
    }
    nonisolated func ports() -> ArrivalE1CatalogueInventory.Ports {
      .init(check: { try await self.check() }, kinds: { await self.kinds }, projects: { await self.projects },
        snapshot: { await self.snapshot($0, $1) }, disposition: { _ in await self.disposition })
    }
  }
  private static func catalogue(_ owner: Owner) async throws -> ArrivalE1CatalogueInventory {
    let inventory = ArrivalE1CatalogueInventory(ports: owner.ports(), requireEvidence: true)
    try await inventory.bindArrivalEvidence { try await owner.evidence() }
    return inventory
  }

  @Test func parentZeroUsesAllTwentyOneActualPartitionStreams() async throws {
    let owner = Owner(), row = try Self.entry()
    await owner.add(row)
    let catalogue = try await Self.catalogue(owner)
    #expect(try await catalogue.scan())
    let cut = try await catalogue.captured()
    #expect(cut.complete && cut.inventory.complete)
    #expect(cut.entries == [row])
    #expect(cut.coverage.count == 21)
    #expect(await owner.snapshots.count == 21)
    #expect(cut.evidence?.expectedSourceIds.count == 21)
    let packed = try await catalogue.bootstrap([], deviceId: Self.device, pack: { $0 })
    #expect(packed == [row])
    #expect(try await catalogue.publicationInventory(packed,
      expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: nil) == cut.inventory)
  }

  @Test(arguments: BackendArrivalCatalogRuntime.contentKinds.sorted())
  func everyMissingRealKindRefusesParentZero(kind: String) async throws {
    let owner = Owner()
    await owner.omit(kind)
    let catalogue = try await Self.catalogue(owner)
    await #expect(throws: (any Error).self) { _ = try await catalogue.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
    #expect(await owner.snapshots.isEmpty)
  }

  @Test func trueZeroRequiresTheWholeRegisteredProjectClosure() async throws {
    let owner = Owner()
    await owner.setProjects(["registered"])
    let catalogue = try await Self.catalogue(owner)
    #expect(try await catalogue.scan())
    let cut = try await catalogue.captured()
    #expect(cut.inventory.items == .zero && cut.inventory.bytes == .zero)
    #expect(cut.coverage.count == 42 && cut.inventory.leaves?.count == 42)
    #expect(cut.evidence?.facts.count == 42)
  }

  @Test func noEvidenceBindingIsUnavailableBeforeAnySourceRead() async throws {
    let owner = Owner()
    let catalogue = ArrivalE1CatalogueInventory(ports: owner.ports(), requireEvidence: true)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await catalogue.scan() }
    #expect(await owner.snapshots.isEmpty)
  }

  @Test func failedProtectedOwnerDoesNotScanItOrManufactureFullCompletion() async throws {
    let owner = Owner(), ordinary = try Self.entry()
    await owner.add(ordinary); await owner.fail("keys")
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    let cut = try await catalogue.capturedIncludingFailures()
    #expect(!cut.complete && !cut.inventory.complete)
    #expect(cut.entries == [ordinary])
    #expect(cut.failed == [.init(kind: "keys", projectId: nil)])
    #expect(await !owner.snapshots.contains(.init(kind: "keys", projectId: nil)))
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.bootstrap([], deviceId: Self.device, pack: { $0 }) }
  }

  @Test func failedDelegatedRootPreservesKnownHeadWhileOrdinaryCanAdvance() async throws {
    let owner = Owner(), protected = try Self.entry("protected", kind: "keys", storage: .secrets)
    let ordinary = try Self.entry("new-ordinary")
    await owner.fail("keys"); await owner.add(ordinary)
    let catalogue = try await Self.catalogue(owner), known = try Self.inventory([protected])
    let current = try await catalogue.publicationInventory([ordinary, protected],
      expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    #expect(current.leaves?.first { $0.kind == "keys" } == known.leaves?.first { $0.kind == "keys" })
    #expect(current.items.value == 2)
    #expect(current.kinds.first { $0.kind == "memory" }?.items.value == 1)
  }

  @Test func aFailedOwnerCannotRemoveItsKnownOriginalEvenWithASmallerList() async throws {
    let owner = Owner(), protected = try Self.entry("protected", kind: "keys", storage: .secrets)
    await owner.fail("keys")
    let catalogue = try await Self.catalogue(owner), known = try Self.inventory([protected])
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await catalogue.publicationInventory([], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    }
  }

  @Test func aFailedOwnerCannotSubstituteADifferentOriginalWithTheSameByteCount() async throws {
    let owner = Owner(), first = try Self.entry("a", kind: "keys", storage: .secrets)
    let second = try Self.entry("b", kind: "keys", storage: .secrets)
    await owner.fail("keys")
    let catalogue = try await Self.catalogue(owner), known = try Self.inventory([first])
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await catalogue.publicationInventory([second], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    }
  }

  @Test func explicitZeroAddsOnlyAuthenticatedClosedNewPartitionsAndNeverDeletesKnownData() async throws {
    let owner = Owner(), protected = try Self.entry("known", kind: "keys", storage: .secrets)
    await owner.setProjects(["registered"])
    let catalogue = try await Self.catalogue(owner), known = try Self.inventory([protected])
    let current = try await catalogue.publicationInventory([protected],
      expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    #expect(current.items.value == 1)
    #expect(current.leaves?.count == 42)
    #expect(current.leaves?.first { $0.kind == "keys" && $0.projectId == nil } == known.leaves?.first { $0.kind == "keys" })
    #expect(current.leaves?.first { $0.kind == "keys" && $0.projectId == "registered" }?.items == .zero)
  }

  @Test func completeZeroWithAManufacturedRootIsRefused() async throws {
    let owner = Owner(); await owner.falsifyRoot("keys")
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    #expect(try await catalogue.capturedIncludingFailures().failed.contains(.init(kind: "keys", projectId: nil)))
    let known = try Self.inventory([])
    await #expect(throws: ArrivalFailure.checksumMismatch) {
      _ = try await catalogue.publicationInventory([], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    }
  }

  @Test func completeFactMustMatchTheStreamOriginalRatherThanJustItsCounts() async throws {
    let owner = Owner(), expected = try Self.entry("expected"), actual = try Self.entry("tampered")
    #expect(expected.rawBytes == actual.rawBytes)
    let proof = try ArrivalWholeSetProof.records([expected])
    var facts = try await owner.facts()
    facts.removeAll { $0.kind == "memory" }
    facts.append(.init(sourceId: "source-memory", kind: "memory", projectId: nil,
      coverage: .complete(items: proof.count, bytes: proof.bytes, root: proof.root)))
    await owner.add(actual); await owner.setFacts(facts)
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    #expect(try await catalogue.capturedIncludingFailures().entries.isEmpty)
  }

  @Test func incompleteSnapshotCannotBePromotedByACompleteFact() async throws {
    let owner = Owner(); await owner.partial("memory")
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
  }

  @Test func lateStreamFailureDiscardsItsYieldedRowsButKeepsIndependentSuccessfulRows() async throws {
    let owner = Owner(), ordinary = try Self.entry(), late = try Self.entry("late", kind: "keys", storage: .secrets)
    await owner.add(ordinary); await owner.add(late); await owner.late("keys")
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    let cut = try await catalogue.capturedIncludingFailures()
    #expect(cut.entries == [ordinary])
    #expect(cut.failed.contains(.init(kind: "keys", projectId: nil)))
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice])
  func intentionalAbsenceNeverBecomesACompleteZero(disposition: ArrivalLocalDisposition) async throws {
    let owner = Owner(); await owner.add(try Self.entry()); await owner.setDisposition(disposition)
    let catalogue = try await Self.catalogue(owner)
    #expect(try await !catalogue.scan())
    let cut = try await catalogue.capturedIncludingFailures()
    #expect(!cut.inventory.complete && cut.entries.isEmpty)
  }

  @Test func duplicateDelegatedPartitionCannotSatisfyTheClosureTwice() async throws {
    let owner = Owner(), proof = try ArrivalWholeSetProof.records([])
    var facts = try await owner.facts()
    facts.append(.init(sourceId: "source-memory", kind: "memory", projectId: nil,
      coverage: .complete(items: 0, bytes: 0, root: proof.root)))
    await owner.setFacts(facts)
    let catalogue = try await Self.catalogue(owner)
    await #expect(throws: (any Error).self) { _ = try await catalogue.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
  }

  @Test func unregisteredProjectEvidenceCannotAddZeroPartitions() async throws {
    let owner = Owner(), proof = try ArrivalWholeSetProof.records([])
    var facts = try await owner.facts()
    facts.append(.init(sourceId: "source-memory", kind: "memory", projectId: "unregistered",
      coverage: .complete(items: 0, bytes: 0, root: proof.root)))
    await owner.setFacts(facts)
    let catalogue = try await Self.catalogue(owner), known = try Self.inventory([])
    await #expect(throws: (any Error).self) {
      _ = try await catalogue.publicationInventory([], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: known)
    }
  }

  @Test(arguments: ["account", "attachment"])
  func eitherLifetimeRevokedAtFinalEvidencePreventsTheCapturedCommit(which: String) async throws {
    let owner = Owner(); await owner.revokeAtFinalEvidence(which)
    let catalogue = try await Self.catalogue(owner)
    await #expect(throws: CancellationError.self) { _ = try await catalogue.scan() }
    await #expect(throws: CancellationError.self) { _ = try await catalogue.capturedIncludingFailures() }
  }

  @Test func aChangedRegisteredClosureAfterTheLastSnapshotIsNotCommitted() async throws {
    let owner = Owner(); await owner.changeProjectsAtFinalEvidence()
    let catalogue = try await Self.catalogue(owner)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.scan() }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
  }

  @Test func stopDrainsOnlyTheInFlightInventoryAndRejectsItsLateResult() async throws {
    let owner = Owner(), gate = Gate()
    await owner.block(gate)
    let catalogue = try await Self.catalogue(owner)
    let scan = Task { try await catalogue.scan() }
    await gate.wait()
    let stop = Task { await catalogue.stop() }
    await owner.revoke("attachment")
    await gate.open()
    await #expect(throws: CancellationError.self) { _ = try await scan.value }
    await stop.value
    await #expect(throws: CancellationError.self) { _ = try await catalogue.scan() }
    // An unrelated owner stays usable; stop did not invalidate an account-wide singleton.
    #expect(try await Self.catalogue(Owner()).scan())
  }

  @Test func rebindingDuringASuspendedScanInvalidatesTheOldCut() async throws {
    let owner = Owner(), gate = Gate()
    await owner.block(gate)
    let catalogue = try await Self.catalogue(owner)
    let scan = Task { try await catalogue.scan() }
    await gate.wait()
    try await catalogue.bindArrivalEvidence { try await owner.evidence() }
    await gate.open()
    await #expect(throws: CancellationError.self) { _ = try await scan.value }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
    #expect(try await catalogue.scan())
  }

  @Test func aPackerCannotDropOrRewriteACapturedOriginal() async throws {
    let owner = Owner(); await owner.add(try Self.entry())
    let catalogue = try await Self.catalogue(owner)
    #expect(try await catalogue.scan())
    await #expect(throws: ArrivalFailure.checksumMismatch) {
      _ = try await catalogue.bootstrap([], deviceId: Self.device, pack: { _ in [try Self.entry("replacement")] })
    }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await catalogue.publicationInventory([], expectedKinds: BackendArrivalCatalogRuntime.contentKinds, preserving: nil)
    }
  }

  @Test func bootstrapRetainsImportedOriginalMetadataExactly() async throws {
    let owner = Owner(), row = try Self.entry("imported")
    await owner.add(row)
    let catalogue = try await Self.catalogue(owner)
    #expect(try await catalogue.scan())
    let rows = try await catalogue.bootstrap([], deviceId: Self.device, pack: { $0 })
    #expect(rows == [row])
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await catalogue.bootstrap([], deviceId: Self.device, pack: { $0 })
    }
  }

  private actor Accesses {
    var evidence = 0, forbidden = 0
    func read(_ facts: [Fact]) -> [Fact] { evidence += 1; return facts }
    func deny() throws { forbidden += 1; throw ArrivalFailure.unavailable }
  }

  @Test func evidenceIntakeUsesTheAttachmentClosureAndCannotReachTheManualBinOrTools() async throws {
    let accesses = Accesses(), proof = try ArrivalWholeSetProof.records([])
    let facts = [Fact(sourceId: "source-memory", kind: "memory", projectId: nil,
      coverage: .complete(items: 0, bytes: 0, root: proof.root))]
    let attachment = BackendArrivalComposition.Attachment(id: "owner", start: { try await accesses.deny() },
      manual: .init(owners: { try await accesses.deny(); return [:] }, contents: { try await accesses.deny(); return [] }),
      tools: { _ in try await accesses.deny(); return [] })
      .withArrivalEvidence { await accesses.read(facts) }
    let captured = try await ArrivalE1CatalogueInventory.Evidence.capture([attachment], expectedSourceIds: ["source-memory"])
    #expect(captured.facts.count == 1)
    let reads = await accesses.evidence, forbidden = await accesses.forbidden
    #expect(reads == 1 && forbidden == 0)
  }

  @Test func absentOwnerEvidenceIsUnavailableAndNeverRunsItsStartOrManualPorts() async throws {
    let accesses = Accesses()
    let attachment = BackendArrivalComposition.Attachment(id: "unactivated", sourceKinds: ["memory"], start: { try await accesses.deny() },
      manual: .init(contents: { try await accesses.deny(); return [] }))
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await ArrivalE1CatalogueInventory.Evidence.capture([attachment], expectedSourceIds: ["source-memory"])
    }
    let reads = await accesses.evidence, forbidden = await accesses.forbidden
    #expect(reads == 0 && forbidden == 0)
  }

  @Test func ordinarySelectionPreservesTheActualEntriesAndHasNoProtectedDependency() throws {
    let row = try Self.entry(), inventory = try Self.inventory([row])
    let selection = try BackendArrivalCatalogRuntime.select([row], inventory: inventory, known: nil)
    #expect(selection.ordinaryEntries == [row])
    #expect(selection.protectedReferenceEntries.isEmpty && selection.retainedMembers.isEmpty)
  }

  @Test func anInlineProtectedOriginalCannotBeRedactedOrDowngradedIntoABrainIndex() throws {
    let ordinary = try Self.entry(), protected = try Self.entry("synthetic-sensitive-value", kind: "keys", storage: .secrets)
    let inventory = try Self.inventory([ordinary, protected])
    #expect(throws: ArrivalFailure.unavailable) {
      _ = try BackendArrivalCatalogRuntime.select([ordinary, protected], inventory: inventory, known: nil)
    }
    #expect(protected.payload.raw["value"].string == "synthetic-sensitive-value")
    #expect(protected.storageClass == .secrets)
  }

  @Test func retainedOpaqueMemberIdsAndHashesSurviveWithoutOpeningTheirObjects() throws {
    let first = ArrivalIndexMember(bundleId: "60000000-0000-4000-8000-000000000003", descriptorHash: String(repeating: "a", count: 64))
    let second = ArrivalIndexMember(bundleId: "60000000-0000-4000-8000-000000000004", descriptorHash: String(repeating: "b", count: 64))
    #expect(try BackendArrivalCatalogRuntime.unionMembers([second], [first, second]) == [first, second])
  }

  @Test func conflictingOpaqueMemberHashesAreNeverReplacedByTheNewestValue() throws {
    let id = "60000000-0000-4000-8000-000000000003"
    #expect(throws: ArrivalFailure.checksumMismatch) {
      _ = try BackendArrivalCatalogRuntime.unionMembers([.init(bundleId: id, descriptorHash: String(repeating: "a", count: 64))],
        [.init(bundleId: id, descriptorHash: String(repeating: "b", count: 64))])
    }
  }

  @Test func codecBridgeStreamsTheHeaderAndOriginalsAcrossTinyPullBoundaries() async throws {
    let row = try Self.entry(), inventory = try Self.inventory([row])
    let stream = BackendArrivalCatalogRuntime.Lines()
    try await stream.start(header: Self.header(inventory),
      selection: BackendArrivalCatalogRuntime.select([row], inventory: inventory, known: nil))
    var bytes = Data(), offset: Int64 = 0
    do {
      while true {
        let part = try await stream.read(offset: offset, maximum: 7)
        #expect(part.count <= 7)
        if part.isEmpty { break }
        bytes.append(part); offset += Int64(part.count)
      }
      await stream.stop()
    } catch { await stream.stop(); throw error }
    let first = try #require(bytes.firstIndex(of: 10))
    let header = try CloudArrivalWire.decode(ArrivalIndexHeader.self, from: bytes.prefix(upTo: first))
    #expect(header.bytes == inventory.bytes && header.generation.value == 1)
    let body = Data(bytes.suffix(from: bytes.index(after: first)))
    let decoded = try await ArrivalCatalogClassCodec.decode(read: { offset, maximum in
      body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum))
    })
    #expect(decoded.ordinaryEntries == [row] && decoded.protectedReferenceEntries.isEmpty)
  }

  @Test func stoppingABlockedCodecProducerDrainsItWithoutReadingTheCatalogue() async throws {
    let stream = BackendArrivalCatalogRuntime.Lines(), inventory = try Self.inventory([])
    try await stream.start(header: Self.header(inventory),
      selection: BackendArrivalCatalogRuntime.select([], inventory: inventory, known: nil))
    await stream.stop()
    await #expect(throws: (any Error).self) { _ = try await stream.read(offset: 0, maximum: 1) }
    await stream.stop()
  }

  @Test func aNonsequentialPullCannotReplayOrSkipCatalogBytes() async throws {
    let stream = BackendArrivalCatalogRuntime.Lines(), inventory = try Self.inventory([])
    try await stream.start(header: Self.header(inventory),
      selection: BackendArrivalCatalogRuntime.select([], inventory: inventory, known: nil))
    await #expect(throws: ArrivalFailure.invalidLayout) { _ = try await stream.read(offset: 1, maximum: 7) }
    await stream.stop()
  }

  private actor Bundles: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    var descriptors: [ArrivalDescriptor] = []
    var parts: [String: [Int: Data]] = [:]
    let key: CloudPublicJWK
    init(_ key: CloudPublicJWK) { self.key = key }
    func stage(_ id: String, _ part: ArrivalPart, _ bytes: Data) { parts[id, default: [:]][part.n] = bytes }
    func append(_ descriptor: ArrivalDescriptor) { descriptors.append(descriptor) }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let value = descriptors.first(where: { $0.bundleId == bundleId }) else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(value),
        descriptor: value, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard let bytes = parts[descriptor.bundleId]?[partNumber] else { throw ArrivalFailure.unavailable }; return bytes
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  private struct LockedProtected: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalG6Tests.root
    }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalReceiveFailure.unsupportedPlacement }
    func abandon(entry: ArrivalEntry) {}
  }

  private struct SealedFixture: Sendable {
    let answer: ArrivalIndexAnswer
    let bundles: Bundles
    let sign: CloudSyncSigner
    let publicKey: CloudPublicJWK
  }
  private static func sealedFixture(_ row: ArrivalEntry) async throws -> SealedFixture {
    let inventory = try Self.inventory([row]), signer = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
    let bundles = Bundles(publicKey), stream = BackendArrivalCatalogRuntime.Lines()
    let sign: CloudSyncSigner = { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) }
    try await stream.start(header: Self.header(inventory),
      selection: BackendArrivalCatalogRuntime.select([row], inventory: inventory, known: nil))
    do {
      try await CloudArrivalBundle.sealIndexObjects(context: .init(subject: Self.subject, projectId: nil,
        kind: "catalog", storageClass: .brain, keyEpoch: 1, createdBy: Self.device, createdAt: 37,
        format: CloudArrivalWire.indexFormat), rootKey: Self.root, signer: sign,
        read: { try await stream.read(offset: $0, maximum: $1) },
        validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emitPart: { await bundles.stage($0, $1, $2) }, emitDescriptor: { await bundles.append($0) })
      await stream.stop()
    } catch { await stream.stop(); throw error }
    let descriptor = try #require(await bundles.descriptors.first)
    #expect(await bundles.descriptors.allSatisfy { $0.storageClass == .brain })
    let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", members: [])
    let signature = try await sign(CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: draft))
    let answer = ArrivalIndexAnswer(requestId: draft.requestId, generation: try .init(1),
      descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
      inventory: inventory, createdBy: Self.device, signature: signature,
      members: [], publisherSignPublicJwk: publicKey, committedAt: 37)
    return .init(answer: answer, bundles: bundles, sign: sign, publicKey: publicKey)
  }
  @Test func ordinaryCatalogUsesRealSealingAndReceiverVerificationWithProtectedRootLocked() async throws {
    let row = try Self.entry(), fixture = try await Self.sealedFixture(row)
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: fixture.bundles, trust: fixture.bundles,
      unlock: LockedProtected(), placement: NoPlacement())
    let verified = try await receiver.readAccountCatalog(fixture.answer)
    #expect(verified.isForAccount(Self.subject) && verified.entries == [row])
    #expect(verified.inventory == fixture.answer.inventory)
    let cut = try await receiver.readCatalogClassCut(fixture.answer)
    #expect(cut.ordinaryEntries == [row] && cut.protectedPartitions.isEmpty)
  }

  @Test func aClassCutSignedForAnotherAccountCannotBecomeKnownHeadEvidence() async throws {
    let fixture = try await Self.sealedFixture(Self.entry())
    let receiver = CloudArrivalReceiver(subject: "60000000-0000-4000-8000-000000000099",
      parts: fixture.bundles, trust: fixture.bundles, unlock: LockedProtected(), placement: NoPlacement())
    await #expect(throws: (any Error).self) { _ = try await receiver.readCatalogClassCut(fixture.answer) }
  }

  @Test func aChangedSignedInventoryCannotBeAcceptedAsAnOrdinaryCut() async throws {
    let fixture = try await Self.sealedFixture(Self.entry()), answer = fixture.answer
    let changed = ArrivalIndexAnswer(requestId: answer.requestId, generation: answer.generation,
      descriptorHash: answer.descriptorHash, indexBundleIds: answer.indexBundleIds, inventory: try Self.inventory([]),
      createdBy: answer.createdBy, signature: answer.signature, members: answer.members,
      publisherSignPublicJwk: answer.publisherSignPublicJwk, committedAt: answer.committedAt)
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: fixture.bundles, trust: fixture.bundles,
      unlock: LockedProtected(), placement: NoPlacement())
    await #expect(throws: (any Error).self) { _ = try await receiver.readCatalogClassCut(changed) }
  }

  private static func publisherFixture(_ owner: Owner, _ catalogue: ArrivalE1CatalogueInventory,
    _ sealed: SealedFixture, journal: BackendArrivalPublicationJournal,
    revoke: String? = nil) throws -> BackendArrivalCatalogPublisher {
    var ports = BackendArrivalCatalogPublisher.Ports(current: { try await owner.check(); return true },
      read: { nil }, exhaustive: { try await catalogue.scan() }, seal: { entries, inventory, _, _ in
        _ = try BackendArrivalCatalogRuntime.select(entries, inventory: inventory, known: nil)
        let expectedHash = try Self.entry().rawSha256
        guard entries.count == 1, entries.first?.rawSha256 == expectedHash,
          inventory == sealed.answer.inventory else { throw ArrivalFailure.checksumMismatch }
        if let revoke { await owner.revoke(revoke) }
        return .init(descriptorHash: sealed.answer.descriptorHash,
          indexBundleIds: sealed.answer.indexBundleIds, members: sealed.answer.members ?? [])
      }, sign: sealed.sign, publish: { request in
        try CloudSecretsCrypto.verify(request.signature,
          bytes: CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: request), key: sealed.publicKey)
        return try .init(requestId: request.requestId, generation: .init(1), parentGeneration: .zero,
          descriptorHash: String(repeating: "f", count: 64), inventory: request.inventory,
          sequence: .init(1), committedAt: 37)
      })
    ports.e1Bootstrap = { try await catalogue.bootstrap($0, deviceId: Self.device, pack: { $0 }) }
    ports.e1Inventory = { try await catalogue.publicationInventory($0, expectedKinds: $1, preserving: $2) }
    return try .init(subject: subject, deviceId: device, expectedKinds: BackendArrivalCatalogRuntime.contentKinds,
      ports: ports, journal: journal.port())
  }

  @Test func wrongReceiptForTheNewOrdinaryCatalogLeavesItsExactDurableRequestPending() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = Owner(), row = try Self.entry()
    await owner.add(row)
    let catalogue = try await Self.catalogue(owner), sealed = try await Self.sealedFixture(row)
    let journal = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: .init())
    let publisher = try Self.publisherFixture(owner, catalogue, sealed, journal: journal)
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await publisher.publish([row]) }
    let stored = try await journal.load()
    let pending = try #require(stored)
    #expect(pending.request.indexBundleIds == sealed.answer.indexBundleIds)
    #expect(pending.request.inventory == sealed.answer.inventory)
    await publisher.stop(); await catalogue.stop(); await journal.close()
  }

  @Test(arguments: ["account", "attachment"])
  func finalPublisherCommitCannotFollowEitherRevokedLifetime(which: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = Owner(), row = try Self.entry()
    await owner.add(row)
    let catalogue = try await Self.catalogue(owner), sealed = try await Self.sealedFixture(row)
    let journal = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: .init())
    let publisher = try Self.publisherFixture(owner, catalogue, sealed, journal: journal, revoke: which)
    await #expect(throws: CancellationError.self) { _ = try await publisher.publish([row]) }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("catalog-publication.json").path))
    await publisher.stop(); await catalogue.stop(); await journal.close()
  }

  @Test func publicationJournalRetainsExactCiphertextReferencesAcrossAFreshOwner() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let lifetime = CloudArrivalWriteLifetime(), inventory = try Self.inventory([])
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: String(repeating: "a", count: 64),
      indexBundleIds: ["60000000-0000-4000-8000-000000000003"], inventory: inventory,
      signature: CloudSecretsCrypto.encode(Data(repeating: 1, count: 64)), members: [])
    let first = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: lifetime)
    let pending = BackendArrivalCatalogPublisher.Pending(subject: Self.subject, observationHash: String(repeating: "b", count: 64), request: request)
    try await first.save(pending); await first.close()
    let second = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: lifetime)
    #expect(try await second.load() == pending)
    await second.close()
  }

  @Test func revokedPublicationLifetimeCannotClearDurablePendingState() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let lifetime = CloudArrivalWriteLifetime(), inventory = try Self.inventory([])
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: String(repeating: "a", count: 64),
      indexBundleIds: ["60000000-0000-4000-8000-000000000003"], inventory: inventory,
      signature: CloudSecretsCrypto.encode(Data(repeating: 1, count: 64)), members: [])
    let journal = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: lifetime)
    try await journal.save(.init(subject: Self.subject, observationHash: String(repeating: "b", count: 64), request: request))
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) { try await journal.clear(request.requestId) }
    await journal.close()
    let recovered = BackendArrivalPublicationJournal(directory: directory, subject: Self.subject, lifetime: .init())
    #expect(try await recovered.load()?.request == request)
    await recovered.close()
  }
  private final class Probes: Sendable {
    private let count = Mutex(0)
    var calls: Int { count.withLock { $0 } }
    func forbidden<T>() throws -> T {
      count.withLock { $0 += 1 }
      throw ArrivalFailure.unavailable
    }
  }
  private struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    let probes: Probes
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse { try probes.forbidden() }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { try probes.forbidden() }
  }
  private struct NoKeys: CloudSecretsLocalKeyPort {
    let probes: Probes
    func read() throws -> CloudSecretsLocalKey? { try probes.forbidden() }
    func saveVerified(_ key: CloudSecretsLocalKey) throws { try probes.forbidden() as Void }
    func archive(_ key: CloudSecretsLocalKey) throws { try probes.forbidden() as Void }
    func archived(epoch: Int) throws -> CloudSecretsLocalKey? { try probes.forbidden() }
    func seenCloudEpoch() throws -> Int? { try probes.forbidden() }
    func saveSeenCloudEpoch(_ epoch: Int) throws { try probes.forbidden() as Void }
  }
  private static func attachmentFixture(_ mode: String, directory: URL, probes: Probes) throws
    -> (BackendArrivalComposition.AttachmentContext, BackendCloudAccountIdentity) {
    let base = try #require(URL(string: "https://g6.test/v1"))
    let start = try #require(URL(string: "https://g6.test/start"))
    let storeURL = try #require(URL(string: "https://g6.test/auth/v1"))
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://g6.test/auth/v1",
      websiteStartURL: start, storeAuthURL: storeURL, publishableKey: "synthetic", deviceLabel: "Fixture",
      appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { try probes.forbidden() }, write: { _ in try probes.forbidden() as Void },
        remove: { try probes.forbidden() as Void }), http: NoHTTP(probes: probes))
    let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let device = CloudDeviceRegistration(deviceId: Self.device, label: "Fixture", platform: .macos,
      appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    let capabilities = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: mode != "off", storageEntitled: mode != "free",
      formats: mode == "legacy" ? [] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: CloudArrivalWire.maximumParts,
      transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
      controlBodyBytes: CloudArrivalWire.maximumControlBytes, storageLimitBytes: .init(1_000_000),
      storedBytes: .zero, reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: configuration.issuer, sub: Self.subject)
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g6.test"]),
      subject: subject, auth: identity, http: NoHTTP(probes: probes))
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: "fixture", capabilities: capabilities, transport: transport,
      brain: { _ in try probes.forbidden() }, local: NoKeys(probes: probes), approved: { try probes.forbidden() })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in try probes.forbidden() },
      current: { true }, keyEpoch: { try probes.forbidden() }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: directory,
      transport: transport, unlock: unlock, records: records)
    return (.init(subject: subject.sub, device: device, directory: directory, capabilities: capabilities,
      transport: transport, engine: engine, lifetime: .init(), current: { true }), identity)
  }

  @Test(arguments: ["off", "legacy", "free"])
  func factoryAdmissionRefusesBeforeAnyIdentityKeySourceOrServiceIO(mode: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let probes = Probes(), fixture = try Self.attachmentFixture(mode, directory: directory, probes: probes)
    await #expect(throws: (any Error).self) { _ = try await BackendArrivalCatalogRuntime.attach(fixture.0, identity: fixture.1) }
    #expect(probes.calls == 0)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    await fixture.0.engine.stop()
  }

  @Test func activeFactoryAttachesOnePublisherWithoutWakingAbsentSourceOwners() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g6-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let probes = Probes(), fixture = try Self.attachmentFixture("active", directory: directory, probes: probes)
    let runtime = try await BackendArrivalCatalogRuntime.attach(fixture.0, identity: fixture.1)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await runtime.mayBootstrap() }
    #expect(probes.calls == 0)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
    await runtime.stop()
    await #expect(throws: CancellationError.self) { _ = try await runtime.mayBootstrap() }
    await fixture.0.engine.stop()
  }

  @Test func cancelledCallerDrainsItsScanAndCannotLeaveAnOldBootstrapCapability() async throws {
    let owner = Owner(), gate = Gate()
    await owner.block(gate)
    let catalogue = try await Self.catalogue(owner)
    let task = Task { try await catalogue.scan() }
    await gate.wait()
    task.cancel()
    await gate.open()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { _ = try await catalogue.captured() }
    await catalogue.stop()
  }

  @Test func largeRegisteredClosureIsFingerprintedWithoutAWholeControlEnvelope() async throws {
    let owner = Owner()
    await owner.setProjects((0..<2500).map { "registered-" + String($0) })
    let catalogue = try await Self.catalogue(owner)
    #expect(try await catalogue.scan())
    let cut = try await catalogue.captured()
    #expect(cut.complete && cut.coverage.count == 21 * 2501)
    #expect(cut.evidence?.facts.count == 21 * 2501)
    await catalogue.stop()
  }

}
