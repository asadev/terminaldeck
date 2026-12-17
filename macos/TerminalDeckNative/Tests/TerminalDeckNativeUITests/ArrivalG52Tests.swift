import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Write-only owner/adapter checks. All directories, keys, accounts and HTTP ports are synthetic.
@Suite(.serialized)
@MainActor
final class ArrivalG52Tests {
  private typealias Evidence = BackendArrivalDelegatedEvidence
  nonisolated private static let device = "10000000-0000-4000-8000-000000000001"
  nonisolated private static let subject = "20000000-0000-4000-8000-000000000002"
  nonisolated private static let kinds = ["memory", "seats", "rules", "projects", "project-folders", "code", "keys",
    "ai-settings", "ai-programs", "chats", "app-chats", "settings", "tasks", "cloud-folder", "artifacts",
    "browser", "browser-logins", "servers", "devices", "background", "app-history"]

  @Test(arguments: kinds)
  func allTwentyOneKindsAcceptMeasuredOwnerCuts(_ kind: String) throws {
    let entry = try Self.entry(kind: kind, record: "original", bytes: Data("retained original".utf8))
    let fact = try Self.fact("registered-owner", kind: kind, entries: [entry])
    try Evidence.validate([fact], expectedPartitions: [fact.partition])
    #expect(Set(Self.kinds) == BackendArrivalCatalogRuntime.contentKinds)
    #expect(Self.kinds.count == 21)
    let proof = try ArrivalWholeSetProof.records([entry])
    #expect(fact.coverage == .complete(items: 1, bytes: 17, root: proof.root))
  }

  @Test func explicitZeroAndFailedRemainDifferentValues() throws {
    let zero = try Self.fact("empty-owner", kind: "code", entries: [])
    let failed = Evidence.Fact(sourceId: "failed-owner", kind: "code", projectId: "p", coverage: .failed(code: "not_activated"))
    try Evidence.validate([zero, failed], expectedSourceIds: ["empty-owner", "failed-owner"])
    #expect(zero.coverage != failed.coverage)
    #expect(throws: ArrivalFailure.unavailable) {
      try Evidence.validate([zero], expectedSourceIds: ["empty-owner", "failed-owner"])
    }
  }

  @Test func sameOwnerMayHaveDisjointKindAndProjectPartitions() throws {
    let facts = try [Self.fact("owner", kind: "memory", project: nil, entries: []),
      Self.fact("owner", kind: "memory", project: "p", entries: []),
      Self.fact("owner", kind: "rules", project: "p", entries: [])]
    try Evidence.validate(facts, expectedPartitions: Set(facts.map(\.partition)))
  }

  @Test(arguments: [false, true])
  func duplicatePartitionCannotBeCountedEvenWhenAnswersAgree(_ contradict: Bool) throws {
    let first = try Self.fact("owner", kind: "code", entries: [])
    let second = contradict ? Evidence.Fact(sourceId: "owner", kind: "code", projectId: "p", coverage: .failed(code: "failed")) : first
    #expect(throws: ArrivalFailure.invalidWire) { try Evidence.validate([first, second], expectedSourceIds: ["owner"]) }
  }

  @Test func sourcePresenceCannotHideMissingRegisteredPartition() throws {
    let present = try Self.fact("owner", kind: "code", entries: [])
    let missing = Evidence.Partition(sourceId: "owner", kind: "chats", projectId: "p")
    #expect(throws: ArrivalFailure.unavailable) {
      try Evidence.validate([present], expectedPartitions: [present.partition, missing])
    }
  }

  @Test(arguments: ["negative_items", "negative_bytes", "zero_with_bytes", "bad_hash", "upper_hash",
    "unknown_kind", "bad_project", "empty_source", "control_source", "raw_error", "empty_error", "unregistered"])
  func malformedOrUnregisteredEvidenceIsRefused(_ mutation: String) throws {
    let zero = try ArrivalWholeSetProof.records([]).root
    var source = "owner", kind = "code", project: String? = "p"
    var coverage: Evidence.Coverage = .complete(items: 0, bytes: 0, root: zero)
    switch mutation {
    case "negative_items": coverage = .complete(items: -1, bytes: 0, root: zero)
    case "negative_bytes": coverage = .complete(items: 1, bytes: -1, root: zero)
    case "zero_with_bytes": coverage = .complete(items: 0, bytes: 1, root: zero)
    case "bad_hash": coverage = .complete(items: 0, bytes: 0, root: "not-a-digest")
    case "upper_hash": coverage = .complete(items: 0, bytes: 0, root: zero.uppercased())
    case "unknown_kind": kind = "bin"
    case "bad_project": project = "../outside"
    case "empty_source": source = ""
    case "control_source": source = "owner\nvalue"
    case "raw_error": coverage = .failed(code: "/private/synthetic/error")
    case "empty_error": coverage = .failed(code: "")
    case "unregistered": source = "other-owner"
    default: Issue.record("Unknown fixture mutation")
    }
    let fact = Evidence.Fact(sourceId: source, kind: kind, projectId: project, coverage: coverage)
    #expect(throws: (any Error).self) { try Evidence.validate([fact], expectedSourceIds: ["owner"]) }
  }

  @Test(arguments: ["items", "bytes"])
  func disjointTotalsRefuseInt64Overflow(_ counter: String) throws {
    let root = try ArrivalWholeSetProof.records([]).root
    let first = Evidence.Fact(sourceId: "first", kind: "code", projectId: "p",
      coverage: .complete(items: counter == "items" ? Int64.max : 1, bytes: counter == "bytes" ? Int64.max : 0, root: root))
    let second = Evidence.Fact(sourceId: "second", kind: "chats", projectId: "p", coverage: .complete(items: 1, bytes: 1, root: root))
    #expect(throws: ArrivalFailure.invalidLayout) { try Evidence.validate([first, second], expectedSourceIds: ["first", "second"]) }
  }

  @Test func countersAboveJSONSafeIntegerKeepExactInt64Values() throws {
    let root = try ArrivalWholeSetProof.records([]).root
    let fact = Evidence.Fact(sourceId: "owner", kind: "chats", projectId: "p",
      coverage: .complete(items: 9_007_199_254_740_993, bytes: 9_007_199_254_740_995, root: root))
    try Evidence.validate([fact], expectedSourceIds: ["owner"])
    #expect(fact.coverage == .complete(items: 9_007_199_254_740_993, bytes: 9_007_199_254_740_995, root: root))
  }

  @Test func actualW1InventoryAndCaptureProduceDisjointImmutableFacts() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("work".utf8))
    try owner.write("AGENTS.md", Data("rules".utf8))
    let captured = try owner.scan()
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [captured], delegations: [], ownerFacts: [])
    let ordinary = try #require(facts.first { $0.kind == "project-folders" })
    let rules = try #require(facts.first { $0.kind == "rules" })
    #expect(ordinary.sourceId == owner.root.sourceId)
    #expect(ordinary.coverage == .complete(items: 1, bytes: 4,
      root: try ArrivalWholeSetProof.records(captured.files.filter { $0.entry.kind == "project-folders" }.map(\.entry)).root))
    #expect(rules.coverage == .complete(items: 1, bytes: 5,
      root: try ArrivalWholeSetProof.records(captured.files.filter { $0.entry.kind == "rules" }.map(\.entry)).root))
    try owner.write("work.txt", Data("changed work".utf8))
    let later = try Evidence.projectFacts(inventory: owner.inventory(), results: [owner.scan()], delegations: [], ownerFacts: [])
    #expect(ordinary != later.first { $0.kind == "project-folders" })
    #expect(facts.first { $0.kind == "project-folders" } == ordinary)
  }

  @Test func completeZeroComesFromAnActualReadableEmptyRoot() throws {
    let owner = try Scratch()
    defer { owner.close() }
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [owner.scan()], delegations: [], ownerFacts: [])
    #expect(facts.count == 3)
    for fact in facts { #expect(fact.coverage == .complete(items: 0, bytes: 0, root: try ArrivalWholeSetProof.records([]).root)) }
  }

  @Test func failedRootIsNotZeroAndPreservesKnownCloudOriginals() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("saved".utf8))
    let known = try owner.scan().files.map(\.entry)
    try FileManager.default.removeItem(at: owner.root.local)
    let failed = try owner.scan()
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [failed], delegations: [], ownerFacts: [])
    #expect(!failed.complete)
    #expect(facts.allSatisfy { $0.coverage == .failed(code: "scan_incomplete") })
    let union = try CloudArrivalAccountCatalog.union(known: known, observed: failed.files.map(\.entry), intent: nil, deviceId: Self.device)
    #expect(union == known)
    #expect(union.allSatisfy { $0.removed == nil })
  }

  @Test func absentResultCannotBecomeSuccessfulEmptyRegisteredSource() throws {
    let owner = try Scratch()
    defer { owner.close() }
    #expect(throws: ArrivalFailure.unavailable) {
      _ = try Evidence.projectFacts(inventory: owner.inventory(), results: [], delegations: [], ownerFacts: [])
    }
  }

  @Test func partialFailureDoesNotAcknowledgeCapturedPrefix() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("good.txt", Data("good".utf8))
    try owner.write("unknown.txt", Data("unclassified".utf8))
    let scan = try owner.scan(reject: "unknown.txt")
    #expect(!scan.complete)
    #expect(!scan.files.isEmpty)
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [scan], delegations: [], ownerFacts: [])
    #expect(facts.allSatisfy { $0.coverage == .failed(code: "scan_incomplete") })
  }

  @Test func rootlessZeroRequiresActualExplicitInventoryCoverage() throws {
    let zero = try Self.fact("registered-cloud-folder", kind: "cloud-folder", project: nil, entries: [])
    let inventory = try BackendArrivalW1Projects.Inventory(roots: [], coverage: [.init(projectId: nil, kind: "cloud-folder")], projects: [])
    #expect(try Evidence.projectFacts(inventory: inventory, results: [], delegations: [], ownerFacts: [], emptyFacts: [zero]) == [zero])
    #expect(throws: ArrivalFailure.unavailable) {
      _ = try Evidence.projectFacts(inventory: inventory, results: [], delegations: [], ownerFacts: [])
    }
    let unknown = try BackendArrivalW1Projects.Inventory(roots: [], coverage: [], projects: [])
    #expect(throws: ArrivalFailure.invalidWire) {
      _ = try Evidence.projectFacts(inventory: unknown, results: [], delegations: [], ownerFacts: [], emptyFacts: [zero])
    }
  }

  @Test func delegatedRawAndCodeCountOriginalsRatherThanEnvelopeBytes() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("ordinary.txt", Data("file".utf8))
    try owner.write("repository/one", Data(repeating: 11, count: 4096))
    try owner.write("transcripts/two", Data(repeating: 22, count: 8192))
    let result = try owner.scan(delegated: ["repository": .code, "transcripts": .chat])
    let code = try Self.fact("retained-repository", kind: "code", entries: [Self.entry(kind: "code", record: "code-original", bytes: Data(repeating: 11, count: 4096))])
    let raw = try Self.fact("retained-raw", kind: "chats", entries: [Self.entry(kind: "chats", record: "raw-original", bytes: Data(repeating: 22, count: 8192))])
    let links = result.delegated.map { path in Evidence.Delegation(sourceId: owner.root.sourceId, path: path,
      targets: [path.segments.first == "repository" ? code.partition : raw.partition]) }
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [result], delegations: links, ownerFacts: [code, raw])
    #expect(facts.contains(code) && facts.contains(raw))
    let counts = facts.reduce(into: (items: Int64(0), bytes: Int64(0))) { sum, fact in
      if case .complete(let items, let bytes, _) = fact.coverage { sum.items += items; sum.bytes += bytes }
    }
    #expect(counts.items == 3)
    #expect(counts.bytes == 12_292)
  }

  @Test func repeatedDelegationReferencesCountTargetPartitionOnce() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("repo-a/file", Data([1]))
    try owner.write("repo-b/file", Data([2]))
    let result = try owner.scan(delegated: ["repo-a": .code, "repo-b": .code])
    let target = try Self.fact("one-code-owner", kind: "code", entries: [Self.entry(kind: "code", record: "one", bytes: Data([1])), Self.entry(kind: "code", record: "two", bytes: Data([2]))])
    let links = result.delegated.map { Evidence.Delegation(sourceId: owner.root.sourceId, path: $0, targets: [target.partition]) }
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [result], delegations: links, ownerFacts: [target])
    #expect(facts.filter { $0.kind == "code" } == [target])
  }

  @Test(arguments: ["missing_path", "unknown_target", "duplicate_path", "wrong_project", "unreferenced_owner"])
  func delegationClosureCannotBeGuessedOrPartiallyAcknowledged(_ mutation: String) throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("repo/file", Data([1]))
    let result = try owner.scan(delegated: ["repo": .code])
    let path = try #require(result.delegated.first)
    let target = try Self.fact("code-owner", kind: "code", project: mutation == "wrong_project" ? "other" : "p", entries: [])
    var facts = [target]
    let link = Evidence.Delegation(sourceId: owner.root.sourceId, path: path, targets: [target.partition])
    var links = [link]
    if mutation == "missing_path" { links = [] }
    if mutation == "unknown_target" { facts = [] }
    if mutation == "duplicate_path" { links.append(link) }
    if mutation == "unreferenced_owner" { facts.append(try Self.fact("unrelated", kind: "chats", entries: [])) }
    #expect(throws: (any Error).self) {
      _ = try Evidence.projectFacts(inventory: owner.inventory(), results: [result], delegations: links, ownerFacts: facts)
    }
  }

  @Test func twoRootsCannotRecountSameLogicalFileWithDifferentOriginalIds() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("one file".utf8))
    let other = try BackendArrivalProjects.Root(sourceId: "second-source", local: owner.root.local, path: owner.root.path)
    let inventory = try BackendArrivalW1Projects.Inventory(roots: [owner.root, other], coverage: owner.inventory().coverage, projects: ["p"])
    let first = try owner.scan(), second = try owner.scan(rootOverride: other)
    #expect(first.files.first?.entry.recordId != second.files.first?.entry.recordId)
    #expect(throws: ArrivalFailure.invalidWire) {
      _ = try Evidence.projectFacts(inventory: inventory, results: [first, second], delegations: [], ownerFacts: [])
    }
  }

  @Test func delegatedRegisteredRootMustActuallyCoverHandedOverPath() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("repo/file", Data([1]))
    let local = owner.base.appendingPathComponent("unrelated-root")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let other = try BackendArrivalProjects.Root(sourceId: "unrelated-source", local: local,
      path: .init(anchor: .project, projectId: "p", rootId: "root", segments: ["unrelated"]))
    let inventory = try BackendArrivalW1Projects.Inventory(roots: [owner.root, other], coverage: owner.inventory().coverage, projects: ["p"])
    let first = try owner.scan(delegated: ["repo": .code]), second = try owner.scan(rootOverride: other)
    let path = try #require(first.delegated.first)
    let target = Evidence.Partition(sourceId: other.sourceId, kind: "project-folders", projectId: "p")
    #expect(throws: ArrivalFailure.invalidWire) {
      _ = try Evidence.projectFacts(inventory: inventory, results: [first, second],
        delegations: [.init(sourceId: owner.root.sourceId, path: path, targets: [target])], ownerFacts: [])
    }
  }

  @Test func cyclicDelegationCannotCloseEvenWhenEveryTargetFactExists() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("next/file", Data([1]))
    let local = owner.base.appendingPathComponent("second-root")
    try FileManager.default.createDirectory(at: local.appendingPathComponent("next"), withIntermediateDirectories: true)
    try Data([2]).write(to: local.appendingPathComponent("next/file"))
    let other = try BackendArrivalProjects.Root(sourceId: "second-source", local: local, path: owner.root.path)
    let inventory = try BackendArrivalW1Projects.Inventory(roots: [owner.root, other], coverage: owner.inventory().coverage, projects: ["p"])
    let first = try owner.scan(delegated: ["next": .code]), second = try owner.scan(delegated: ["next": .code], rootOverride: other)
    let firstPath = try #require(first.delegated.first), secondPath = try #require(second.delegated.first)
    let links = [Evidence.Delegation(sourceId: owner.root.sourceId, path: firstPath,
      targets: [.init(sourceId: other.sourceId, kind: "project-folders", projectId: "p")]),
      Evidence.Delegation(sourceId: other.sourceId, path: secondPath,
        targets: [.init(sourceId: owner.root.sourceId, kind: "project-folders", projectId: "p")])]
    #expect(throws: ArrivalFailure.invalidWire) {
      _ = try Evidence.projectFacts(inventory: inventory, results: [first, second], delegations: links, ownerFacts: [])
    }
  }

  @Test func parentZeroBootstrapRequiresEveryActualOwnerFact() async throws {
    let facts = try Self.kinds.map { try Self.fact("owner/" + $0, kind: $0, project: nil, entries: []) }
    let expected = Set(facts.map(\.partition))
    try Evidence.validate(facts, expectedPartitions: expected)
    let inventory = ArrivalE1CatalogueInventory(ports: .init(check: {}, kinds: { Set(Self.kinds) }, projects: { [] },
      snapshot: { kind, project in
        guard project == nil, let fact = facts.first(where: { $0.kind == kind }),
          case .complete(items: 0, bytes: 0, root: _) = fact.coverage else { throw ArrivalFailure.unavailable }
        return .init(scanComplete: true, entries: AsyncThrowingStream { $0.finish() })
      }, disposition: { _ in .required }))
    #expect(try await inventory.scan())
    let cut = try await inventory.captured()
    #expect(cut.coverage.count == 21)
    #expect(cut.inventory.complete)
    #expect(cut.inventory.items == .zero && cut.inventory.bytes == .zero)
    let entries = try await inventory.bootstrap([], deviceId: Self.device, pack: { $0 })
    #expect(entries.isEmpty)
    #expect(throws: ArrivalFailure.unavailable) { try Evidence.validate(Array(facts.dropLast()), expectedPartitions: expected) }
  }

  @Test func durableCaptureReplaysAuthenticVersionsAndParents() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("first".utf8))
    let first = try #require(owner.scan().files.first).entry
    let replay = try #require(owner.scan().files.first).entry
    #expect(replay == first)
    try owner.write("work.txt", Data("second, larger".utf8))
    let second = try #require(owner.scan().files.first).entry
    #expect(second.versionId != first.versionId)
    #expect(second.parents == [first.versionId])
    #expect(second.originDeviceId == first.originDeviceId)
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [owner.scan()], delegations: [], ownerFacts: [])
    let proof = try ArrivalWholeSetProof.records([second])
    #expect(facts.contains { fact in
      fact.kind == "project-folders" && fact.coverage == .complete(items: 1, bytes: second.rawBytes.value, root: proof.root)
    })
  }

  @Test(arguments: ["not_here", "only_here", "sync_off"])
  func intentionalAbsenceNeverAuthorizesKnownHeadDeletion(_ state: String) throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("retained".utf8))
    let known = try owner.scan().files.map(\.entry)
    if state != "sync_off" { try owner.mark("work.txt", onlyHere: state == "only_here") }
    let result = try owner.scan(syncOff: state == "sync_off")
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [result], delegations: [], ownerFacts: [])
    try Evidence.validate(facts, expectedSourceIds: [owner.root.sourceId])
    #expect(result.files.isEmpty)
    #expect(try CloudArrivalAccountCatalog.union(known: known, observed: [], intent: nil, deviceId: Self.device) == known)
  }

  @Test func evidenceCannotAcknowledgeWrongOriginalOrReceipt() throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("retained".utf8))
    let original = try #require(owner.scan().files.first).entry
    let facts = try Evidence.projectFacts(inventory: owner.inventory(), results: [owner.scan()], delegations: [], ownerFacts: [])
    try Evidence.validate(facts, expectedSourceIds: [owner.root.sourceId])
    let intent = CloudDeleteIntent(place: "work.txt", scope: .everywhere, by: .person, mac: Self.device,
      at: 1000, group: "30000000-0000-4000-8000-000000000003")
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [original], intent: intent)
    let receipt = ArrivalIndexPublished(requestId: "40000000-0000-4000-8000-000000000004", generation: try .init(1),
      parentGeneration: .zero, descriptorHash: CloudSyncBytes.hash(Data("synthetic-index".utf8)),
      inventory: try CloudArrivalAccountCatalog.inventory(pending.entries, expectedKinds: [original.kind], complete: true),
      sequence: try .init(1), committedAt: 1000)
    // A well-shaped receipt plus complete source facts is still no authenticated publication context.
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
    }
    let captured = try #require(owner.scan().files.first)
    try owner.write("work.txt", Data("different original".utf8))
    #expect(throws: (any Error).self) { try BackendArrivalProjects.verify(captured) }
    #expect(try owner.custody.manualEntry(original.recordId) == nil)
  }

  @Test func attachmentCopyRetainsOwnerAndAllExistingAuthorityPorts() async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let calls = Calls()
    let read: @Sendable () async throws -> [Evidence.Fact] = { try owner.evidence() }
    var original = BackendArrivalComposition.Attachment(id: "owner", sourceKinds: ["project-folders"],
      placementKinds: ["project-folders"], payloadTypes: ["td-arrival-file-1"], projectIds: { ["p"] }, source: owner,
      placement: owner, disposition: { _ in .syncOff }, removal: { entry in
        calls.value.withLock { $0.append("removal") }
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
      }, start: { calls.value.withLock { $0.append("start") } }, event: { _ in calls.value.withLock { $0.append("event") } },
      beforeLocalSession: { calls.value.withLock { $0.append("launch") } }, action: { _, _ in calls.value.withLock { $0.append("action") }; return true },
      manual: .init(contents: { calls.value.withLock { $0.append("manual") }; return [] }),
      tools: { _ in calls.value.withLock { $0.append("tools") }; return [] }, stop: { calls.value.withLock { $0.append("stop") } })
    original.progress = { calls.value.withLock { $0.append("progress") } }
    let copy = original.withArrivalEvidence(read)
    #expect(original.arrivalEvidence == nil)
    #expect(copy.id == original.id && copy.sourceKinds == original.sourceKinds && copy.placementKinds == original.placementKinds)
    #expect(copy.payloadTypes == original.payloadTypes)
    #expect((copy.source as? Scratch) === owner && (copy.placement as? Scratch) === owner)
    #expect(try await copy.projectIds() == ["p"])
    try await copy.start()
    try await copy.event("event")
    try await copy.beforeLocalSession()
    try await copy.progress?()
    #expect(try await copy.action(.retry(kind: "project-folders", projectId: "p"), nil))
    let entry = try Self.entry(kind: "project-folders", record: "entry", bytes: Data())
    #expect(try await copy.disposition(entry) == .syncOff)
    _ = try await copy.removal?(entry)
    _ = try await copy.tools(Self.noAccess())
    _ = try await copy.manual?.contents()
    await copy.stop()
    #expect(calls.value.withLock { $0 } == ["start", "event", "launch", "progress", "action", "removal", "tools", "manual", "stop"])
    let expected = try owner.evidence()
    #expect(try await copy.arrivalEvidence?() == expected)
  }

  @Test func replacingReaderDoesNotMutateOriginalAttachment() async throws {
    let first = try Self.fact("first", kind: "code", entries: [])
    let second = try Self.fact("second", kind: "code", entries: [])
    let original = BackendArrivalComposition.Attachment(id: "test").withArrivalEvidence { [first] }
    let replacement = original.withArrivalEvidence { [second] }
    #expect(try await original.arrivalEvidence?() == [first])
    #expect(try await replacement.arrivalEvidence?() == [second])
  }

  @Test func routesReadActualAttachedOwnerWithoutRescanningItsSource() async throws {
    let owner = try Scratch()
    defer { owner.close() }
    try owner.write("work.txt", Data("value".utf8))
    let captured = try owner.evidence()
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "w1", sourceKinds: ["project-folders"], source: owner).withArrivalEvidence { captured })
    #expect(try await routes.arrivalEvidence(expectedSourceIds: [owner.root.sourceId]) == captured)
    #expect(owner.snapshotReads.withLock { $0 } == 0)
    await routes.stop()
    await records.stop()
  }

  @Test func routesRequireEveryRegisteredPartitionFromPresentOwner() async throws {
    let fact = try Self.fact("owner", kind: "code", entries: [])
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "owner").withArrivalEvidence { [fact] })
    let missing = Evidence.Partition(sourceId: "owner", kind: "chats", projectId: "p")
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await routes.arrivalEvidence(expectedPartitions: [fact.partition, missing])
    }
    await routes.stop()
    await records.stop()
  }

  @Test func activeSourceWithoutEvidenceCannotBecomeEmptyComplete() async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "old-source", sourceKinds: ["project-folders"], source: owner))
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await routes.arrivalEvidence(expectedSourceIds: [owner.root.sourceId]) }
    await routes.stop()
    await records.stop()
  }

  @Test func crossAttachmentPartitionCollisionIsRefused() async throws {
    let fact = try Self.fact("same-owner", kind: "code", entries: [])
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "one").withArrivalEvidence { [fact] })
    try await routes.attach(.init(id: "two").withArrivalEvidence { [fact] })
    await #expect(throws: ArrivalFailure.invalidWire) { _ = try await routes.arrivalEvidence(expectedSourceIds: ["same-owner"]) }
    await routes.stop()
    await records.stop()
  }

  @Test(arguments: ["off", "free", "legacy", "absent_owner"])
  func nativeGateIsInertAndDoesNotResolveEvidenceOwners(_ mode: String) async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let context = try Self.context(directory: owner.base, enabled: mode != "off", entitled: mode != "free", legacy: mode == "legacy")
    let resolutions = Counter()
    let before = try FileManager.default.contentsOfDirectory(atPath: owner.base.path)
    let attachment = try await NativeArrivalW1ProjectsFactory.make(shared: context, ownersAvailable: mode != "absent_owner", resolve: {
      resolutions.value.withLock { $0 += 1 }
      throw ArrivalFailure.unavailable
    })
    #expect(attachment.arrivalEvidence == nil && attachment.source == nil && attachment.manual == nil)
    #expect(resolutions.value.withLock { $0 } == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: owner.base.path) == before)
    await context.engine.stop()
  }

  @Test(arguments: ["account", "attachment"])
  func finalOwnerCutRejectsRevocationAfterAsyncWait(_ revoked: String) async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let gate = Gate()
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "owner").withArrivalEvidence {
      await gate.pause()
      return try owner.evidence()
    })
    let request = Task { try await routes.arrivalEvidence(expectedSourceIds: [owner.root.sourceId]) }
    await gate.entered()
    if revoked == "account" { owner.account.invalidate() } else { owner.attachment.invalidate() }
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await request.value }
    await routes.stop()
    await records.stop()
  }

  @Test func wrongCurrentAccountIsRefusedBeforeAnyEvidenceRead() async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let active = try Self.context(directory: owner.base, enabled: true, entitled: true, legacy: false)
    let wrong = BackendArrivalComposition.AttachmentContext(subject: active.subject, device: active.device,
      directory: active.directory, capabilities: active.capabilities, transport: active.transport,
      engine: active.engine, lifetime: active.lifetime, current: { false })
    let reads = Counter()
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "owner").withArrivalEvidence {
      try await wrong.check()
      reads.value.withLock { $0 += 1 }
      return try owner.evidence()
    })
    await #expect(throws: CancellationError.self) { _ = try await routes.arrivalEvidence(expectedSourceIds: [owner.root.sourceId]) }
    #expect(reads.value.withLock { $0 } == 0)
    await routes.stop()
    await records.stop()
    await active.engine.stop()
  }

  @Test func stopDuringReadCannotReturnEvidenceFromRetiredAttachment() async throws {
    let gate = Gate(), records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    let fact = try Self.fact("owner", kind: "code", entries: [])
    try await routes.attach(.init(id: "owner", stop: { await gate.release() }).withArrivalEvidence {
      await gate.pause()
      return [fact]
    })
    let request = Task { try await routes.arrivalEvidence(expectedSourceIds: ["owner"]) }
    await gate.entered()
    await routes.stop()
    await #expect(throws: CancellationError.self) { _ = try await request.value }
    await records.stop()
  }

  @Test func lateOwnerChangesInvalidateSuspendedRegistryCut() async throws {
    let gate = Gate(), records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    let fact = try Self.fact("owner", kind: "code", entries: [])
    try await routes.attach(.init(id: "one").withArrivalEvidence { await gate.pause(); return [fact] })
    let request = Task { try await routes.arrivalEvidence(expectedSourceIds: ["owner"]) }
    await gate.entered()
    try await routes.attach(.init(id: "late-owner"))
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await request.value }
    await routes.stop()
    await records.stop()
  }

  @Test func cancelledCallerDoesNotPublishCompletedOwnerRead() async throws {
    let gate = Gate(), records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    let fact = try Self.fact("owner", kind: "code", entries: [])
    try await routes.attach(.init(id: "one").withArrivalEvidence { await gate.pause(); return [fact] })
    let request = Task { try await routes.arrivalEvidence(expectedSourceIds: ["owner"]) }
    await gate.entered()
    request.cancel()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await request.value }
    await routes.stop()
    await records.stop()
  }

  @Test func evidenceAndToolsCannotReachPersonOnlyBinPorts() async throws {
    let calls = Counter()
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    let fact = try Self.fact("owner", kind: "code", entries: [])
    let person = BackendArrivalComposition.ManualAccess(owners: { calls.value.withLock { $0 += 1 }; return [:] },
      contents: { calls.value.withLock { $0 += 1 }; return [] }, open: { _, _ in calls.value.withLock { $0 += 1 }; return nil },
      useVersion: { _, _ in calls.value.withLock { $0 += 1 } })
    try await routes.attach(.init(id: "owner", manual: person).withArrivalEvidence { [fact] })
    #expect(try await routes.arrivalEvidence(expectedSourceIds: ["owner"]) == [fact])
    #expect(try await routes.toolDefinitions(access: Self.noAccess()).isEmpty)
    #expect(calls.value.withLock { $0 } == 0)
    await routes.stop()
    await records.stop()
  }

  @Test func evidenceCopyKeepsExactSubscriptionAndStageDrainWithOriginalOwner() async throws {
    let owner = try Scratch()
    defer { owner.close() }
    let records = Self.records()
    let routes = BackendArrivalComposition.Routes(records: records)
    let contribution = BackendArrivalComposition.Attachment(id: "owner", sourceKinds: ["project-folders"],
      placementKinds: ["project-folders"], source: owner, placement: owner,
      start: { try owner.subscribe() }, stop: { owner.drain() }).withArrivalEvidence { try owner.evidence() }
    try await routes.attach(contribution)
    try await routes.start()
    let entry = try Self.entry(kind: "project-folders", record: "stage", bytes: Data())
    try await routes.stage(entry: entry)
    #expect(FileManager.default.fileExists(atPath: owner.stageURL.path))
    _ = try await routes.arrivalEvidence(expectedSourceIds: [owner.root.sourceId])
    #expect(owner.lifecycle.withLock { $0.subscriptions } == 1)
    await routes.stop()
    await routes.stop()
    #expect(!FileManager.default.fileExists(atPath: owner.stageURL.path))
    #expect(owner.lifecycle.withLock { $0.drains } == 1)
    #expect(owner.lifecycle.withLock { $0.subscriptions } == 0)
    await records.stop()
  }

  nonisolated private static func entry(kind: String, record: String, project: String? = "p", bytes: Data) throws -> ArrivalEntry {
    .init(kind: kind, recordId: record, projectId: project, rootId: nil,
      versionId: "50000000-0000-4000-8000-000000000005", parents: [], originDeviceId: device,
      modifiedAt: 1000, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "synthetic-original-1",
      payload: CloudValue(.object([])), rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
  }

  nonisolated private static func fact(_ source: String, kind: String, project: String? = "p", entries: [ArrivalEntry]) throws -> Evidence.Fact {
    let proof = try ArrivalWholeSetProof.records(entries)
    return .init(sourceId: source, kind: kind, projectId: project,
      coverage: .complete(items: proof.count, bytes: proof.bytes, root: proof.root))
  }

  nonisolated private static func records() -> BackendArrivalComposition.Records {
    .init(resolve: { _, _ in throw ArrivalFailure.unavailable }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
  }

  nonisolated private static func noAccess() -> BackendDeckToolsAppAccess {
    .init(caller: { _ in throw ArrivalFailure.unavailable }, knownFolder: { _, _ in throw ArrivalFailure.unavailable },
      session: { _, _ in throw ArrivalFailure.unavailable }, runnableProject: { _, _ in throw ArrivalFailure.unavailable },
      rpc: { _ in throw ArrivalFailure.unavailable }, authorize: { _, _, _, _, _, _ in throw ArrivalFailure.unavailable },
      record: { _, _, _, _ in throw ArrivalFailure.unavailable })
  }

  private final class Counter: Sendable { let value = Mutex(0) }
  private final class Calls: Sendable { let value = Mutex<[String]>([]) }

  private struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse { throw ArrivalFailure.unavailable }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw ArrivalFailure.unavailable }
  }

  private static func context(directory: URL, enabled: Bool, entitled: Bool, legacy: Bool) throws -> BackendArrivalComposition.AttachmentContext {
    let base = try #require(URL(string: "https://g52.test/v1"))
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://g52.test/auth/v1",
      websiteStartURL: #require(URL(string: "https://g52.test/start")), storeAuthURL: #require(URL(string: "https://g52.test/auth/v1")),
      publishableKey: "synthetic-public", deviceLabel: "Scratch", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable }, remove: { throw ArrivalFailure.unavailable }), http: NoHTTP())
    let subject = CloudSubject(issuer: configuration.issuer, sub: Self.subject)
    let bytes = P256.Signing.PrivateKey().publicKey.x963Representation
    let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(bytes[1..<33])),
      y: BackendCloudAccountIdentity.base64(Data(bytes[33..<65])))
    let device = CloudDeviceRegistration(deviceId: Self.device, label: "Scratch", platform: .macos, appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    let caps = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: legacy ? [] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: .init(1024), maxParts: 10, transfersPerDevice: 1, transfersPerAccount: 1, openUploadsPerDevice: 1,
      controlBodyBytes: 4096, storageLimitBytes: .init(10000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g52.test"]),
      subject: subject, auth: identity, http: NoHTTP())
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: "synthetic-session", capabilities: caps, transport: transport, brain: { _ in throw ArrivalFailure.unavailable },
      local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId, read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable }),
      approved: { throw ArrivalFailure.unavailable })
    let engine = try BackendArrivalComposition.Engine(subject: Self.subject, directory: directory.appendingPathComponent("engine"),
      transport: transport, unlock: unlock, records: records())
    return .init(subject: Self.subject, device: device, directory: directory.appendingPathComponent("engine"), capabilities: caps,
      transport: transport, engine: engine, lifetime: .init(), current: { true })
  }

  private actor Gate {
    private var arrived = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?
    func pause() async {
      await withCheckedContinuation { continuation in
        blocked = continuation
        arrived = true
        waiter?.resume()
        waiter = nil
      }
    }
    func entered() async {
      if arrived { return }
      await withCheckedContinuation { waiter = $0 }
    }
    func release() { blocked?.resume(); blocked = nil }
  }

  /// Real file scan and durable file-custody/mark/version stores; only process/service ports are absent.
  private final class Scratch: @unchecked Sendable, ArrivalSourcePort, ArrivalPlacementPort {
    let base: URL
    let root: BackendArrivalProjects.Root
    let database: BackendCloudBrainFilesDatabase
    let keeper: BackendCloudVersionKeeper
    let custody: BackendArrivalB1FileAuthority.Custody
    let marks: CloudDeleteState
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let exclusion = BackendArrivalB1FileAuthority.Exclusion()
    let snapshotReads = Mutex(0)
    struct Lifecycle { var subscriptions = 0; var drains = 0; var stopped = false }
    let lifecycle = Mutex(Lifecycle())
    var stageURL: URL { base.appendingPathComponent("owned-stage") }

    init() throws {
      base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g52-" + UUID().uuidString)
      let source = base.appendingPathComponent("registered-project")
      try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
      root = try .init(sourceId: "registered-project/source-one", local: source,
        path: .init(anchor: .project, projectId: "p", rootId: "root"))
      database = try .init(path: base.appendingPathComponent("owner.sqlite").path)
      marks = try .init(files: database, arrivalScope: "g52-synthetic")
      keeper = .init(root: base.appendingPathComponent("versions"))
      custody = try .init(keeper: keeper, database: database, marks: marks, kind: "project-folders",
        device: ArrivalG52Tests.device, now: { 1000 }, locks: .init(directory: base.appendingPathComponent("locks")), routeKind: "project-folders")
    }
    func close() {
      account.invalidate()
      attachment.invalidate()
      database.close()
      do { try keeper.database().close(); try FileManager.default.removeItem(at: base) }
      catch { Issue.record("Scratch cleanup failed") }
    }
    func write(_ name: String, _ data: Data) throws {
      let url = root.local.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url)
    }
    func inventory() throws -> BackendArrivalW1Projects.Inventory {
      try .init(roots: [root], coverage: [.init(projectId: "p", kind: "project-folders"), .init(projectId: "p", kind: "rules")], projects: ["p"])
    }
    func scan(delegated: [String: BackendArrivalProjects.Ownership] = [:], reject: String? = nil, syncOff: Bool = false,
      rootOverride: BackendArrivalProjects.Root? = nil) throws -> BackendArrivalProjects.Result {
      try exclusion.withExclusive {
        try BackendArrivalB1FileAuthority.withMutation(account: account, attachment: attachment) {
          BackendArrivalProjects.scanOwned(root: rootOverride ?? root, ports: .init(ownership: { path, _ in
            if path.segments.last == reject { throw ArrivalFailure.unavailable }
            return path.segments.first.flatMap { delegated[$0] } ?? .content
          }, protect: { candidate in .init(storageClass: .brain, content: .file(candidate.local)) },
            version: { [self] record, fingerprint, stamp in
              try custody.version(record: record, fingerprint: fingerprint, stamp: stamp, place: record)
            }, portableLink: { _, _ in throw ArrivalFailure.unavailable }, disposition: { [self] candidate in
              if syncOff { return .syncOff }
              return try custody.disposition(place: candidate.local.lastPathComponent)
            }), brainEpoch: 1, secretsEpoch: 1)
        }
      }
    }
    func evidence() throws -> [Evidence.Fact] {
      let result = try scan()
      return try exclusion.withExclusive {
        try BackendArrivalB1FileAuthority.withMutation(account: account, attachment: attachment) {
          try Evidence.projectFacts(inventory: inventory(), results: [result], delegations: [], ownerFacts: [])
        }
      }
    }
    func mark(_ place: String, onlyHere: Bool) throws {
      try marks.putMark(.init(place: place, mark: onlyHere ? .onlyOnThisMac : .notOnThisMac, at: 1000))
    }
    func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      snapshotReads.withLock { $0 += 1 }
      let entries = try scan().files.filter { $0.entry.kind == kind && $0.entry.projectId == projectId }.map(\.entry)
      return .init(scanComplete: true, entries: AsyncThrowingStream { continuation in
        for entry in entries { continuation.yield(entry) }
        continuation.finish()
      })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data { throw ArrivalFailure.unavailable }
    func subscribe() throws {
      try account.check()
      lifecycle.withLock { $0.subscriptions += 1 }
    }
    func stage(entry: ArrivalEntry) async throws { try Data().write(to: stageURL) }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) async throws { try FileManager.default.removeItem(at: stageURL) }
    func drain() {
      let owned = lifecycle.withLock { state in
        guard !state.stopped else { return false }
        state.stopped = true
        state.drains += 1
        state.subscriptions = 0
        return true
      }
      guard owned else { return }
      attachment.invalidate()
      if FileManager.default.fileExists(atPath: stageURL.path) {
        do { try FileManager.default.removeItem(at: stageURL) }
        catch { Issue.record("Owned stage failed to drain") }
      }
    }
  }
}
