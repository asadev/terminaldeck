import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Written only. All accounts, keys, network answers and owner paths in this suite are synthetic.
@Suite("ArrivalG14Tests", .serialized, .timeLimit(.minutes(2)))
struct ArrivalG14Tests {
  private typealias G = BackendArrivalVerifiedChildRepository

  @Test func signedCurrentChildrenCloseTheTransitiveReservationCut() async throws {
    let f = try await Scenario.make(depth: 3)
    defer { f.remove() }
    let plan = try await f.plan()
    #expect(plan.nodes.count == 3)
    #expect(plan.links.count == 2)
    #expect(Set(plan.roots) == Set(f.captures.map(\.facts.path)))
    #expect(plan.nodes.values.allSatisfy { $0.entry.versionId == $0.capture.facts.snapshotId })
    #expect(await f.content.retainedCount() == 3)
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
  }

  @Test(arguments: ChildMismatch.allCases)
  private func childMustMatchTheSignedParentAndCurrentObject(_ mismatch: ChildMismatch) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    var entries = f.entries
    switch mismatch {
    case .absent: entries.removeLast()
    case .differentVersion:
      let replacement = try await f.replacingChild(head: String(repeating: "e", count: 40))
      entries[1] = replacement
    case .wrongPath:
      entries[1] = try await f.replacingChild(path: try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["elsewhere"]))
    case .removed:
      // A different current repository cannot stand in for the descriptor's repo id.
      entries.removeLast()
      entries.append(try await f.replacingChild(repoId: "unrelated"))
    }
    await #expect(throws: (any Error).self) {
      let index = try await f.cloud.index(entries)
      _ = try await f.plan(index: index)
    }
    #expect(await f.content.keptCount() == 0)
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
  }

  @Test func gitmodulesURLAloneCannotSupplyAChild() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let urlBytes = try #require(f.payloads[f.captures[0].facts.worktrees[0].files[0].recordId])
    #expect(String(decoding: urlBytes, as: UTF8.self).contains("https://wrong.invalid/"))
    let onlyParent = try await f.cloud.index([f.entries[0]])
    await #expect(throws: G.Failure.missingChild) { _ = try await f.plan(index: onlyParent) }
    #expect(await f.cloud.cloneCount() == 0)
  }

  @Test(arguments: MemberMismatch.allCases)
  private func signedInnerMembersCannotBeSubstituted(_ mismatch: MemberMismatch) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let childFile = try #require(f.captures[1].files.first)
    let slice = try #require(childFile.slices.first)
    var members = try await f.cloud.members()
    switch mismatch {
    case .absent: members.removeAll { $0.bundleId == slice.bundleId }
    case .hash:
      members = members.map { $0.bundleId == slice.bundleId ? .init(bundleId: $0.bundleId, descriptorHash: String(repeating: "0", count: 64)) : $0 }
    case .signature: try await f.cloud.breakSignature(slice.bundleId)
    }
    await #expect(throws: (any Error).self) {
      let index = try await f.cloud.index(f.entries, members: members)
      _ = try await f.plan(index: index)
    }
    #expect(await f.content.keptCount() == 0)
  }

  @Test func theSameBundleNameWithDifferentCiphertextNeverSuppliesAFile() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let plan = try await f.plan()
    let node = try #require(plan.nodes[f.entries[1].recordId])
    let file = try #require(node.capture.files.first)
    let slice = try #require(file.slices.first)
    try await f.cloud.breakCiphertext(slice.bundleId)
    await #expect(throws: (any Error).self) { _ = try await f.read(node, file, 0, 128, plan: plan) }
  }

  @Test func aDifferentAccountFailsBeforeRangeOrHistoryAccess() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    await #expect(throws: ArrivalFailure.invalidSignature) {
      let other = try await f.cloud.index(f.entries, subject: UUID().uuidString.lowercased())
      _ = try await f.plan(index: other)
    }
    #expect(await f.content.retainedCount() == 0)
    #expect(await f.content.keptCount() == 0)
  }

  @Test func incompleteScanDoesNotBecomeEmptyOrRestorable() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let index = try await f.cloud.index(f.entries, complete: false)
    #expect(!index.scanComplete)
    await #expect(throws: G.Failure.notCurrent) { _ = try await f.plan(index: index) }
    #expect(await f.content.retainedCount() == 0)
  }

  @Test(arguments: OriginalMismatch.allCases)
  private func wrongRangeOriginalCannotBeAdmitted(_ mismatch: OriginalMismatch) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let entry = f.entries[0]
    let original = ArrivalPinnedRangeStage.Original(sourceId: mismatch == .record ? "another-record" : entry.recordId,
      originalId: mismatch == .version ? UUID().uuidString.lowercased() : entry.versionId,
      rawBytes: mismatch == .length ? entry.rawBytes.value + 1 : entry.rawBytes.value,
      rawSha256: mismatch == .hash ? String(repeating: "0", count: 64) : entry.rawSha256,
      storageClass: mismatch == .storageClass ? .brain : entry.storageClass,
      keyEpoch: mismatch == .epoch ? entry.keyEpoch + 1 : entry.keyEpoch)
    #expect(throws: G.Failure.changed) { try G.validate(original, entry: entry) }
  }

  @Test func actualRootReservationPrecedesChildWorkAndReleasesAfterward() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let result = try await driver.restore()
    #expect(result.destinations.count == 2)
    #expect(driver.events.values.contains("reserved"))
    let reserved = try #require(driver.events.values.firstIndex(of: "reserved"))
    let git = try #require(driver.events.values.firstIndex(of: "git"))
    #expect(reserved < git)
    try driver.locks.withWriter(at: f.destination.appendingPathComponent("child")) {}
    #expect(await f.content.keptCount() == 2)
  }

  @Test func childrenCommitAndReadBackBeforeTheParentUnderOneLifetime() async throws {
    let f = try await Scenario.make(depth: 3)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let result = try await driver.restore()
    let commits = driver.events.values.filter { $0.hasPrefix("published:") }
    let child = try #require(commits.firstIndex(of: "published:repo-2"))
    let middle = try #require(commits.firstIndex(of: "published:repo-1"))
    let parent = try #require(commits.firstIndex(of: "published:repo-0"))
    #expect(child < middle && middle < parent)
    #expect(result.fileReceipts.count == f.captures.flatMap(\.facts.worktrees).flatMap(\.files).count)
    #expect(result.destinations.contains { $0.path == f.destination.appendingPathComponent("child/child").path })
    #expect(try Data(contentsOf: f.destination.appendingPathComponent("child/child/kept.txt")) == Data("retained repo-2\n".utf8))
    #expect(driver.events.values.filter { $0 == "offer" }.count == 1)
  }

  @Test(arguments: [CloudArrivalGitRestoreJournal.Phase.initialized, .imported, .restored, .verified, .publishing])
  private func interruptedChildStagingResumesWithoutCreditingTheParent(_ phase: CloudArrivalGitRestoreJournal.Phase) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    driver.controls.withLock { $0.interrupt = phase }
    await #expect(throws: CancellationError.self) { _ = try await driver.restore() }
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
    #expect(!driver.events.values.contains("offer"))
    driver.controls.withLock { $0.interrupt = nil }
    let result = try await driver.restore()
    #expect(result.snapshotId == f.entries[0].versionId)
    #expect(try Data(contentsOf: f.destination.appendingPathComponent("child/kept.txt")) == Data("retained repo-1\n".utf8))
  }

  @Test func childJournalCanResumeAfterTheParentRename() async throws {
    let f = try await Scenario.make(depth: 3)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    driver.controls.withLock { $0.interruptParentAfterRename = true }
    await #expect(throws: CancellationError.self) { _ = try await driver.restore() }
    #expect(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("child/child/.git/HEAD").path))
    driver.controls.withLock { $0.interruptParentAfterRename = false }
    let result = try await driver.restore()
    #expect(result.destinations.first == f.destination)
    #expect(driver.events.values.filter { $0 == "offer" }.count == 1)
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination.deletingLastPathComponent().path).filter { $0.hasPrefix("repo-from-") }.isEmpty)
  }

  @Test(arguments: [false, true])
  private func accountAndAttachmentRevocationAtFinalCommitNeverOffer(_ attachment: Bool) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    driver.controls.withLock { $0.revokeParent = attachment ? .attachment : .account }
    await #expect(throws: (any Error).self) { _ = try await driver.restore() }
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
    #expect(!driver.events.values.contains("offer"))
  }

  @Test func changedParentAtTheLastCommitRefusesTheWholeReceipt() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    driver.controls.withLock { $0.changeCatalogAtParent = true }
    await #expect(throws: (any Error).self) { _ = try await driver.restore() }
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
    #expect(!driver.events.values.contains("offer"))
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff])
  private func nestedFileMarksTravelThroughTheSameReadbackAndReceipt(_ mark: ArrivalLocalDisposition) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let path = try #require(f.captures[1].facts.worktrees[0].files.first { $0.path.segments.last == "marked.txt" }?.path)
    driver.controls.withLock { $0.marks[path] = mark }
    let result = try await driver.restore()
    let receipt = try #require(result.fileReceipts.first { $0.path == path })
    #expect(receipt.disposition == mark && receipt.arrivedBytes == 0 && receipt.excludedBytes > 0)
    #expect(!FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("child/marked.txt").path))
    #expect(result.fileReceipts.contains { $0.path.segments.last == "kept.txt" && $0.arrivedBytes > 0 })
  }

  @Test func changingANestedMarkAfterVerificationPreventsParentPublication() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let file = try #require(f.captures[1].facts.worktrees[0].files.first)
    driver.controls.withLock { $0.changeMarkAtParent = file.path }
    await #expect(throws: (any Error).self) { _ = try await driver.restore() }
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
    #expect(!driver.events.values.contains("offer"))
  }

  @Test func aMarkedChildIsAnExplicitAbsenceAndIsNeverDownloaded() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    f.state.withLock { $0.marks[f.captures[1].facts.path] = .notOnThisDevice }
    let plan = try await f.plan()
    #expect(plan.nodes.count == 1)
    #expect(plan.roots.contains(f.captures[1].facts.path))
    #expect(await f.content.retainedCount() == 1)
    #expect(throws: G.Failure.wrongChild) { _ = try plan.child(f.captures[0].facts.submodules[0], parent: f.entries[0].recordId) }
  }

  @Test func keeperFailurePrecedesEveryMaterialization() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    await f.content.failKeeping()
    await #expect(throws: (any Error).self) { _ = try await driver.restore() }
    #expect(!driver.events.values.contains("git"))
    #expect(!FileManager.default.fileExists(atPath: f.destination.path))
  }

  @Test func causalLoserIsRetainedFromRealBytesBeforeAnyParentCommit() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let path = try #require(f.captures[1].facts.worktrees[0].files.first { $0.path.segments.last == "kept.txt" }?.path)
    try FileManager.default.createDirectory(at: f.destination.appendingPathComponent("child"), withIntermediateDirectories: true)
    try Data("existing local work\n".utf8).write(to: f.destination.appendingPathComponent("child/kept.txt"))
    driver.controls.withLock { $0.competitor = path }
    let result = try await driver.restore()
    let kept = try #require(driver.events.values.firstIndex(of: "loser"))
    let parent = try #require(driver.events.values.firstIndex(of: "published:repo-0"))
    #expect(kept < parent)
    #expect(result.workingConflicts.contains { $0.path == path })
    #expect(try Data(contentsOf: driver.loserFile) == Data("retained repo-1\n".utf8))
  }

  @Test func unknownOriginalAuthorIsUnavailableBeforePublishingAConcurrentChild() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let path = try #require(f.captures[1].facts.worktrees[0].files.first { $0.path.segments.last == "kept.txt" }?.path)
    try FileManager.default.createDirectory(at: f.destination.appendingPathComponent("child"), withIntermediateDirectories: true)
    try Data("existing work\n".utf8).write(to: f.destination.appendingPathComponent("child/kept.txt"))
    driver.controls.withLock { $0.competitor = path; $0.missingProvenance = true }
    await #expect(throws: G.Failure.unavailable) { _ = try await driver.restore() }
    #expect(!driver.events.values.contains("published:repo-0"))
    #expect(!driver.events.values.contains("loser"))
    #expect(!driver.events.values.contains("offer"))
  }

  @Test func aRetainedGenerationCannotAuthorizeThisCurrentPlan() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let plan = try await f.plan()
    let newer = try await f.cloud.index(f.entries, generation: 2)
    #expect(throws: G.Failure.notCurrent) { try plan.require(index: newer, entry: f.entries[1]) }
  }

  @Test func changedCachedOriginalIsRehashedInsteadOfEchoingItsFingerprint() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    await f.content.corruptNextRead()
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await f.plan() }
    #expect(await f.content.keptCount() == 0)
  }

  @Test func duplicateChildAuthorityIsRejectedRatherThanMaterializedTwice() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let duplicated = try f.parentWithDuplicateChild()
    let entry = try await f.cloud.entry(duplicated)
    let index = try await f.cloud.index([entry, f.entries[1]])
    await #expect(throws: (any Error).self) { _ = try await f.plan(index: index, parent: entry, capture: duplicated) }
  }

  @Test func aChildMayBeASignedLinkedWorktreeInsteadOfThePrimaryTree() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let alternate = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["outside"])
    let child = try f.childWithExtraTree(alternate, makePrimary: true)
    let entry = try await f.cloud.entry(child)
    let index = try await f.cloud.index([f.entries[0], entry])
    let plan = try await f.plan(index: index)
    let driver = try await Driver.make(f, plan: plan)
    let result = try await driver.restore()
    #expect(result.destinations.contains { $0.path == f.destination.appendingPathComponent("child").path })
    let outside = f.destination.deletingLastPathComponent().appendingPathComponent("outside")
    let link = try String(contentsOf: outside.appendingPathComponent(".git"), encoding: .utf8)
    #expect(link.contains(f.destination.appendingPathComponent("child/.git/worktrees/td-1").path))
    let aliases = try driver.ledger.arrivalAliases()
    #expect(aliases.contains { $0.identity == "extra-tree" && $0.aliases.contains { $0.path == alternate } })
  }

  @Test func twoSignedChildPathsSharingARepositoryRestoreOnceWithoutDuplicateBytes() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let other = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["repo", "other"])
    let child = try f.childWithExtraTree(other, makePrimary: false)
    let parent = try f.parentWithAdditionalChild(other)
    let parentEntry = try await f.cloud.entry(parent)
    let childEntry = try await f.cloud.entry(child)
    let index = try await f.cloud.index([parentEntry, childEntry])
    let plan = try await f.plan(index: index, parent: parentEntry, capture: parent)
    #expect(plan.nodes.count == 2 && plan.links.count == 2)
    let driver = try await Driver.make(f, plan: plan)
    let result = try await driver.restore()
    #expect(result.destinations.count == 3)
    #expect(Set(result.fileReceipts.map(\.path)).count == result.fileReceipts.count)
    #expect(result.fileReceipts.count == parent.facts.worktrees.flatMap(\.files).count + child.facts.worktrees.flatMap(\.files).count)
    #expect(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("other/.git").path))
  }

  @Test(arguments: [0, 1, 2, 3, 4])
  private func aForgedChildReceiptNeverCountsAsArrived(_ mismatch: Int) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let driver = try await Driver.make(f)
    let restored = try await driver.restore()
    let entry = f.entries[1]
    let destination = f.destination.appendingPathComponent("child")
    let own = restored.fileReceipts.filter { G.within($0.path, f.captures[1].facts.path) }
    let correct = ArrivalGitRestoreResult(snapshotId: entry.versionId, destinations: [destination], conflicts: [], inertLinks: [],
      usedSibling: false, retainedFiles: [], workingConflicts: [], fileReceipts: own)
    try G.validateResult(correct, entry: entry, plan: driver.plan, destination: destination, disposition: { _ in .required })
    var receipts = own
    if mismatch == 2, let first = receipts.first {
      receipts[0] = .init(path: first.path, disposition: .required, bytes: first.arrivedBytes + 1)
    }
    if mismatch == 3 { receipts.removeLast() }
    if mismatch == 4 { receipts.append(.init(path: f.captures[0].facts.worktrees[0].files[0].path, disposition: .required, bytes: 1)) }
    let forged = ArrivalGitRestoreResult(snapshotId: mismatch == 0 ? UUID().uuidString.lowercased() : entry.versionId,
      destinations: mismatch == 1 ? [f.destination] : [destination], conflicts: [], inertLinks: [], usedSibling: false,
      retainedFiles: [], workingConflicts: [], fileReceipts: receipts)
    #expect(throws: G.Failure.wrongChild) {
      try G.validateResult(forged, entry: entry, plan: driver.plan, destination: destination, disposition: { _ in .required })
    }
  }

  @Test func pathRemappingHasAnExactComponentBoundary() throws {
    let original = URL(fileURLWithPath: "/scratch/parent")
    let final = URL(fileURLWithPath: "/scratch/restored")
    #expect(try G.remap(URL(fileURLWithPath: "/scratch/parent/child/.git"), from: original, to: final).path == "/scratch/restored/child/.git")
    #expect(try G.remap(URL(fileURLWithPath: "/scratch/parent-other/child"), from: original, to: final).path == "/scratch/parent-other/child")
    let remote = try #require(URL(string: "https://wrong.invalid/child"))
    #expect(throws: (any Error).self) { _ = try G.relativeSuffix(remote, in: original) }
  }

  @Test(arguments: [0, 1, 2, 3])
  private func offLegacyFreeAndAbsentOwnersAreInert(_ mode: Int) async throws {
    let f = try await Scenario.make(depth: 1)
    defer { f.remove() }
    let r = try RuntimeFixture(f, inventory: .zero)
    let attachment = BackendArrivalW2Code.make(services: r.services(enabled: mode == 3), owners: mode == 3 ? nil : r.owners())
    try await attachment.start()
    try await attachment.event("hello")
    await attachment.stop()
    #expect(attachment.source == nil && attachment.placement == nil && attachment.manual == nil)
    #expect(r.events.values.isEmpty)
  }

  @Test(arguments: [InventoryMode.zero, .incomplete, .failed])
  private func realInventoryDistinguishesTrueZeroFromFailures(_ mode: InventoryMode) async throws {
    let f = try await Scenario.make(depth: 1)
    defer { f.remove() }
    let r = try RuntimeFixture(f, inventory: mode)
    let runtime = BackendArrivalW2Code.Runtime(services: r.services(), owners: r.owners())
    try await runtime.start()
    if mode == .zero {
      let snapshot = try await runtime.snapshot(projectId: nil, kind: "code")
      #expect(snapshot.scanComplete)
      var entries = 0
      for try await _ in snapshot.entries { entries += 1 }
      #expect(entries == 0)
    } else {
      await #expect(throws: (any Error).self) { _ = try await runtime.snapshot(projectId: nil, kind: "code") }
    }
    await runtime.stop()
  }

  @Test func exactObservationDrainsOnceAndOldStopCannotCancelANewerAttachment() async throws {
    let f = try await Scenario.make(depth: 1)
    defer { f.remove() }
    let r = try RuntimeFixture(f, inventory: .zero)
    let old = BackendArrivalW2Code.Runtime(services: r.services(), owners: r.owners())
    let next = BackendArrivalW2Code.Runtime(services: r.services(), owners: r.owners())
    try await old.start()
    try await next.start()
    await old.stop()
    await old.stop()
    #expect(r.events.values.filter { $0 == "subscribe" }.count == 2)
    #expect(r.events.values.filter { $0 == "cancel" }.count == 1)
    _ = try await next.snapshot(projectId: nil, kind: "code")
    await next.stop()
    #expect(r.events.values.filter { $0 == "cancel" }.count == 2)
  }

  @Test(arguments: [false, true])
  private func suspendedDescriptorReadDrainsAfterEitherLifetimeIsRevoked(_ revokeAttachment: Bool) async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let index = try await f.cloud.index(f.entries)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let gate = Pause()
    let parts = PausedParts(base: f.cloud, gate: gate)
    let operation = Task {
      try await G.prepare(entry: f.entries[0], capture: f.captures[0], index: index, subject: Scenario.subject,
        content: f.content.ports(), parts: parts, root: { _ in Scenario.root },
        check: { try account.check(); try attachment.check(); try Task.checkCancellation() },
        disposition: { _ in .required }, fileDisposition: { _ in .required })
    }
    await gate.waitUntilEntered()
    if revokeAttachment { attachment.invalidate() } else { account.invalidate() }
    await gate.release()
    await #expect(throws: (any Error).self) { _ = try await operation.value }
    #expect(await gate.activeCount() == 0)
    #expect(await f.content.retainedCount() == 0)
    _ = try await f.cloud.descriptor(bundleId: try #require(f.entries[1].slices.first).bundleId)
  }

  @Test func cancelledPreflightStageDrainsWithoutStoppingTheSharedContentOwner() async throws {
    let f = try await Scenario.make(depth: 2)
    defer { f.remove() }
    let index = try await f.cloud.index(f.entries)
    let gate = Pause()
    let actual = f.content.ports()
    let ports = G.Content(retain: { entry, read in
      await gate.pause()
      try Task.checkCancellation()
      return try await actual.retain(entry, read)
    }, read: actual.read, keep: actual.keep)
    let operation = Task {
      try await G.prepare(entry: f.entries[0], capture: f.captures[0], index: index, subject: Scenario.subject,
        content: ports, parts: f.cloud, root: { _ in Scenario.root }, check: { try Task.checkCancellation() },
        disposition: { _ in .required }, fileDisposition: { _ in .required })
    }
    await gate.waitUntilEntered()
    operation.cancel()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await operation.value }
    #expect(await gate.activeCount() == 0)
    #expect(await f.content.retainedCount() == 0)
    _ = try await f.plan()
    #expect(await f.content.retainedCount() == 2)
  }

  @Test func toolConstructionNeverReachesThePersonOnlyBin() async throws {
    let f = try await Scenario.make(depth: 1)
    defer { f.remove() }
    let r = try RuntimeFixture(f, inventory: .zero)
    let attachment = BackendArrivalW2Code.make(services: r.services(), owners: r.owners())
    let tools = try await attachment.tools(r.access())
    #expect(Set(tools.map(\.id)) == BackendArrivalCodeTools.allIDs)
    #expect(!tools.contains { $0.id.localizedCaseInsensitiveContains("bin") })
    #expect(!r.events.values.contains("manual"))
    await attachment.stop()
  }

  private enum ChildMismatch: CaseIterable, Sendable { case absent, differentVersion, wrongPath, removed }
  private enum MemberMismatch: CaseIterable, Sendable { case absent, hash, signature }
  private enum OriginalMismatch: CaseIterable, Sendable { case record, version, length, hash, storageClass, epoch }
  private enum InventoryMode: Sendable { case zero, incomplete, failed }

  private struct State: Sendable {
    var marks: [PortablePath: ArrivalLocalDisposition] = [:]
    var current = true
  }

  private final class Events: Sendable {
    private let storage = Mutex<[String]>([])
    var values: [String] { storage.withLock { $0 } }
    func add(_ event: String) { storage.withLock { $0.append(event) } }
  }

  private struct Scenario: Sendable {
    let folder: URL
    let destination: URL
    let cloud: Cloud
    let content: ScratchContent
    let captures: [ArrivalGitCaptureResult]
    let entries: [ArrivalEntry]
    let payloads: [String: Data]
    let state: StateBox
    static let subject = "31295627-a318-4581-9b6c-7b65ed808d11"
    static let author = "a41fb7d8-0d48-48a5-b2cd-ae182635c886"
    static let root = Data(repeating: 79, count: 32)

    static func make(depth: Int) async throws -> Scenario {
      let folder = Bundle(for: ArrivalG60Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g14-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let project = folder.appendingPathComponent("project")
      let cache = folder.appendingPathComponent("ranges")
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
      let cloud = Cloud()
      var captures: [ArrivalGitCaptureResult] = []
      var payloads: [String: Data] = [:]
      for n in (0..<depth).reversed() {
        let id = "repo-" + String(n)
        let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["repo"] + Array(repeating: "child", count: n))
        let source = folder.appendingPathComponent("source-" + String(n))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        _ = try process(source, ["init", "--quiet", "--template=", "-b", "main"])
        let names: [String]
        var children: [CloudArrivalRepositoryFacts.Submodule] = []
        if let child = captures.first {
          names = [".gitmodules"]
          let data = Data(("[submodule \"child\"]\n path = child\n url = https://wrong.invalid/untrusted-" + id + ".git\n").utf8)
          try data.write(to: source.appendingPathComponent(".gitmodules"))
          children = [.init(path: child.facts.path, repoId: child.facts.repoId, oid: try #require(child.facts.head.oid))]
          _ = try process(source, ["update-index", "--add", "--cacheinfo", "160000," + (try #require(child.facts.head.oid)) + ",child"])
        } else {
          names = ["kept.txt", "marked.txt"]
          for name in names { try Data(("retained " + id + "\n").utf8).write(to: source.appendingPathComponent(name)) }
        }
        _ = try process(source, ["add", "--"] + names)
        _ = try process(source, ["commit", "--quiet", "-m", "Synthetic snapshot"])
        let head = String(decoding: try process(source, ["rev-parse", "HEAD"]), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let pack = try process(source, ["pack-objects", "--all", "--stdout"])
        var files: [ArrivalGitCaptureFile] = []
        let history = try await cloud.file(id: "pack-" + id, role: .history, bytes: pack)
        files.append(history)
        payloads[history.entryId] = pack
        var working: [CloudArrivalRepositoryFacts.WorkingFile] = []
        var index: [CloudArrivalRepositoryFacts.IndexEntry] = []
        for name in names {
          let url = source.appendingPathComponent(name)
          let bytes = try Data(contentsOf: url)
          let fact = try #require(await ArrivalRepositoryNativeFiles().fact(at: url))
          let portable = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: path.segments + [name])
          let file = try await cloud.file(id: "work-" + id + "-" + name, role: .workingFile, bytes: bytes)
          files.append(file)
          payloads[file.entryId] = bytes
          working.append(.init(recordId: file.entryId, path: portable, sha256: fact.sha256, bytes: fact.bytes,
            mode: fact.mode, modifiedNanoseconds: fact.modifiedNanoseconds, symlinkTarget: nil, tracked: true, staged: false, unstaged: false))
          index.append(.init(path: name, mode: "100644", oid: fact.blobSHA1, stage: 0, flags: 0))
        }
        if let child = children.first { index.append(.init(path: "child", mode: "160000", oid: child.oid, stage: 0, flags: 0)) }
        let tip = CloudArrivalRepositoryFacts.Head(ref: "refs/heads/main", oid: head)
        let tree = CloudArrivalRepositoryFacts.Worktree(worktreeId: "tree-" + id, path: path, head: tip, branch: "main",
          localRefs: [], indexEntries: index, workingFiles: working.map(\.recordId), deletedPaths: [], files: working, indexSha256: nil)
        let facts = CloudArrivalRepositoryFacts(repoId: id, projectId: "project", rootId: "root", path: path,
          objectFormat: "sha1", remotes: [], refs: [.init(name: "refs/heads/main", oid: head, symbolicTarget: nil)],
          head: tip, stashes: [], worktrees: [tree], submodules: children, lfs: [],
          historyObjects: history.slices.map { .init(bundleId: $0.bundleId, prerequisites: history.prerequisites,
            sha256: history.sha256, full: history.full) },
          requiredObjectIds: [head], snapshotId: UUID().uuidString.lowercased(), parents: [], sourceStable: true)
        captures.insert(.init(facts: facts, files: files), at: 0)
      }
      var entries: [ArrivalEntry] = []
      for capture in captures { entries.append(try await cloud.entry(capture)) }
      return .init(folder: folder, destination: project.appendingPathComponent("repo"), cloud: cloud,
        content: ScratchContent(directory: cache), captures: captures, entries: entries, payloads: payloads, state: StateBox())
    }
    func remove() { try? FileManager.default.removeItem(at: folder) }
    func check() throws {
      try Task.checkCancellation()
      guard state.withLock({ $0.current }) else { throw G.Failure.changed }
    }
    func disposition(_ path: PortablePath) -> ArrivalLocalDisposition { state.withLock { $0.marks[path] ?? .required } }
    func plan(index supplied: ArrivalVerifiedIndex? = nil, parent: ArrivalEntry? = nil,
      capture: ArrivalGitCaptureResult? = nil) async throws -> G.Plan {
      let index: ArrivalVerifiedIndex
      if let supplied { index = supplied } else { index = try await cloud.index(entries) }
      return try await G.prepare(entry: parent ?? entries[0], capture: capture ?? captures[0], index: index,
        subject: Self.subject, content: content.ports(), parts: cloud, root: { _ in Self.root },
        check: { try check() }, disposition: { entry in try check(); return entry.path.map(disposition) ?? .required },
        fileDisposition: { path in try check(); return disposition(path) })
    }
    func read(_ node: G.Node, _ file: ArrivalGitCaptureFile, _ offset: Int64, _ maximum: Int, plan: G.Plan) async throws -> Data {
      try await BackendArrivalW2Code.read(file: file, offset: offset, maximum: maximum,
        account: Self.subject, projectId: "project", epoch: node.entry.keyEpoch, members: plan.index.members ?? [],
        parts: cloud, root: { _ in Self.root }, check: { try check() })
    }
    func replacingChild(head: String? = nil, path: PortablePath? = nil, repoId: String? = nil) async throws -> ArrivalEntry {
      let prior = captures[1]
      let f = prior.facts
      let target = path ?? f.path
      let tip = CloudArrivalRepositoryFacts.Head(ref: f.head.ref, oid: head ?? f.head.oid)
      let t = f.worktrees[0]
      let tree = CloudArrivalRepositoryFacts.Worktree(worktreeId: t.worktreeId, path: target, head: tip, branch: t.branch,
        localRefs: t.localRefs, indexEntries: t.indexEntries, workingFiles: t.workingFiles, deletedPaths: t.deletedPaths, files: t.files, indexSha256: t.indexSha256)
      let facts = CloudArrivalRepositoryFacts(repoId: repoId ?? f.repoId, projectId: f.projectId, rootId: f.rootId, path: target,
        objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: tip, stashes: f.stashes, worktrees: [tree],
        submodules: f.submodules, lfs: f.lfs, historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds,
        snapshotId: UUID().uuidString.lowercased(), parents: [f.snapshotId], sourceStable: true)
      return try await cloud.entry(.init(facts: facts, files: prior.files))
    }
    func parentWithDuplicateChild() throws -> ArrivalGitCaptureResult {
      let c = captures[0], f = c.facts
      let facts = CloudArrivalRepositoryFacts(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: f.path,
        objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: f.head, stashes: f.stashes, worktrees: f.worktrees,
        submodules: f.submodules + f.submodules, lfs: f.lfs, historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds,
        snapshotId: UUID().uuidString.lowercased(), parents: [f.snapshotId], sourceStable: true)
      return .init(facts: facts, files: c.files)
    }
    func childWithExtraTree(_ path: PortablePath, makePrimary: Bool) throws -> ArrivalGitCaptureResult {
      let c = captures[1], f = c.facts
      let extra = CloudArrivalRepositoryFacts.Worktree(worktreeId: "extra-tree", path: path, head: f.head, branch: "main",
        localRefs: [], indexEntries: [], workingFiles: [], deletedPaths: [], files: [], indexSha256: nil)
      let facts = CloudArrivalRepositoryFacts(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: makePrimary ? path : f.path,
        objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: f.head, stashes: f.stashes,
        worktrees: makePrimary ? [extra] + f.worktrees : f.worktrees + [extra], submodules: f.submodules, lfs: f.lfs,
        historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds,
        snapshotId: UUID().uuidString.lowercased(), parents: [f.snapshotId], sourceStable: true)
      return .init(facts: facts, files: c.files)
    }
    func parentWithAdditionalChild(_ path: PortablePath) throws -> ArrivalGitCaptureResult {
      let c = captures[0], f = c.facts, t = f.worktrees[0]
      let child = try #require(f.submodules.first)
      let index = t.indexEntries + [.init(path: "other", mode: "160000", oid: child.oid, stage: 0, flags: 0)]
      let tree = CloudArrivalRepositoryFacts.Worktree(worktreeId: t.worktreeId, path: t.path, head: t.head, branch: t.branch,
        localRefs: t.localRefs, indexEntries: index, workingFiles: t.workingFiles, deletedPaths: t.deletedPaths, files: t.files, indexSha256: t.indexSha256)
      let facts = CloudArrivalRepositoryFacts(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId, path: f.path,
        objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: f.head, stashes: f.stashes, worktrees: [tree],
        submodules: f.submodules + [.init(path: path, repoId: child.repoId, oid: child.oid)], lfs: f.lfs,
        historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds,
        snapshotId: UUID().uuidString.lowercased(), parents: [f.snapshotId], sourceStable: true)
      return .init(facts: facts, files: c.files)
    }
    static func process(_ root: URL, _ arguments: [String]) throws -> Data {
      let command = Process()
      command.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      command.currentDirectoryURL = root
      command.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + arguments
      command.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_AUTHOR_NAME": "Fixture", "GIT_COMMITTER_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@invalid", "GIT_COMMITTER_EMAIL": "fixture@invalid", "GIT_TERMINAL_PROMPT": "0"]
      let output = Pipe()
      command.standardOutput = output
      command.standardError = FileHandle.nullDevice
      command.standardInput = FileHandle.nullDevice
      try command.run()
      let data = try output.fileHandleForReading.readToEnd() ?? Data()
      command.waitUntilExit()
      guard command.terminationStatus == 0 else { throw ArrivalRepositoryFailure.invalidMetadata }
      return data
    }
  }

  private actor Cloud: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalSenderPort {
    private let signing = P256.Signing.PrivateKey()
    private var objects: [String: ArrivalSealedBundle] = [:]
    private var clones = 0
    func cloneCount() -> Int { clones }
    func clone() { clones += 1 }
    func key() throws -> CloudPublicJWK { try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation) }
    func sign(_ bytes: Data) throws -> String { CloudSecretsCrypto.encode(try signing.signature(for: bytes).rawRepresentation) }
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .secrets, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return Scenario.root
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK {
      guard deviceId == Scenario.author else { throw ArrivalFailure.identityMismatch }
      return try key()
    }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      let bundle = try #require(objects[bundleId])
      return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: try key())
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard partNumber == 1, let object = objects[descriptor.bundleId] else { throw ArrivalFailure.unavailable }
      return object.ciphertext
    }
    func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) throws -> ArrivalBundleReceipt { throw ArrivalFailure.unavailable }
    func resume(bundleId: String) throws -> ArrivalBundleReceipt { throw ArrivalFailure.unavailable }
    func members(_ entries: [ArrivalEntry]? = nil) throws -> [ArrivalIndexMember] {
      var selected: Set<String>?
      if let entries {
        var ids = Set(entries.flatMap(\.slices).map(\.bundleId))
        for entry in entries where entry.removed == nil {
          var body = Data()
          for slice in entry.slices {
            guard let object = objects[slice.bundleId] else { throw ArrivalFailure.unavailable }
            body.append(try CloudArrivalBundle.open(object.ciphertext, descriptor: object.descriptor,
              subject: Scenario.subject, rootKey: Scenario.root, authorKey: key()).payload)
          }
          let capture = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: body)
          ids.formUnion(capture.files.flatMap(\.slices).map(\.bundleId))
        }
        selected = ids
      }
      return try objects.values.filter {
        $0.descriptor.format == CloudArrivalWire.bundleFormat && (selected?.contains($0.descriptor.bundleId) ?? true)
      }.map { .init(bundleId: $0.descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash($0.descriptor)) }
    }
    func breakCiphertext(_ id: String) throws {
      let previous = try #require(objects[id])
      objects[id] = .init(descriptor: previous.descriptor, ciphertext: Data(repeating: 0, count: previous.ciphertext.count))
    }
    func breakSignature(_ id: String) throws {
      let previous = try #require(objects[id])
      let d = previous.descriptor
      let descriptor = ArrivalDescriptor(v: d.v, format: d.format, bundleId: d.bundleId, projectId: d.projectId, kind: d.kind,
        storageClass: d.storageClass, keyEpoch: d.keyEpoch, createdBy: d.createdBy, createdAt: d.createdAt,
        plainBytes: d.plainBytes, cipherBytes: d.cipherBytes, parts: d.parts, manifestSha256: d.manifestSha256,
        signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)))
      objects[id] = .init(descriptor: descriptor, ciphertext: previous.ciphertext)
    }
    func file(id: String, role: ArrivalGitCaptureFile.Role, bytes: Data, version: String? = nil) async throws -> ArrivalGitCaptureFile {
      let version = version ?? UUID().uuidString.lowercased()
      let slice = ArrivalManifestSlice(entryId: id, versionId: version, fileOffset: .zero,
        partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
      let bundle = try await CloudArrivalBundle(context: .init(subject: Scenario.subject, projectId: "project", kind: "code",
        storageClass: .secrets, keyEpoch: 1, createdBy: Scenario.author, createdAt: 1))
        .seal(manifest: [slice], rootKey: Scenario.root, signer: { try await self.sign($0) }, read: Self.reader(bytes))
      objects[bundle.descriptor.bundleId] = bundle
      return .init(entryId: id, versionId: version, role: role, bytes: try .init(Int64(bytes.count)),
        sha256: slice.sha256, prerequisites: [], full: true, storageClass: .secrets,
        slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero, length: slice.length, sha256: slice.sha256)])
    }
    func entry(_ capture: ArrivalGitCaptureResult) async throws -> ArrivalEntry {
      let bytes = try BackendArrivalW2Code.manifest(capture)
      let facts = capture.facts
      let id = BackendArrivalW2Code.recordId(repoId: facts.repoId)
      let outer = try await file(id: id, role: .history, bytes: bytes, version: facts.snapshotId)
      return .init(kind: "code", recordId: id, projectId: facts.projectId, rootId: facts.rootId,
        versionId: facts.snapshotId, parents: facts.parents, originDeviceId: Scenario.author, modifiedAt: 1,
        storageClass: .secrets, keyEpoch: 1, platforms: [.macos], path: facts.path,
        payloadType: BackendArrivalW2Code.payloadType, payload: CloudValue(.object([.init("repoId", .string(facts.repoId))])),
        rawBytes: outer.bytes, rawSha256: outer.sha256, slices: outer.slices)
    }
    func index(_ entries: [ArrivalEntry], members supplied: [ArrivalIndexMember]? = nil,
      complete: Bool = true, subject: String = Scenario.subject, generation: Int64 = 1) async throws -> ArrivalVerifiedIndex {
      let records = try ArrivalWholeSetProof.records(entries)
      let kindLeaves = try Set(entries.map(\.kind)).sorted().map { kind in
        ArrivalInventoryLeaf(id: kind, summary: try ArrivalWholeSetProof.records(entries.filter { $0.kind == kind }))
      }
      let root = try ArrivalWholeSetProof.branches(kindLeaves)
      let inventory = ArrivalInventory(complete: complete, items: try .init(records.count), bytes: try .init(records.bytes), root: root.root,
        kinds: try kindLeaves.map { .init(kind: $0.id, items: try .init($0.summary.count), bytes: try .init($0.summary.bytes), root: $0.summary.root) })
      let counter = try ArrivalCounter(generation)
      let header = ArrivalIndexHeader(projectId: "project", generation: counter, parentGenerations: [try .init(generation - 1)],
        scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: try .init(records.bytes))
      var lines = try CloudArrivalWire.encode(header) + Data([10])
      for entry in entries.sorted(by: { $0.recordId < $1.recordId }) {
        lines.append(try CloudArrivalWire.encode(entry))
        lines.append(10)
      }
      let output = Bytes()
      let descriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: "project", kind: "code",
        storageClass: .secrets, keyEpoch: 1, createdBy: Scenario.author, createdAt: 1, format: CloudArrivalWire.indexFormat))
        .sealIndex(rootKey: Scenario.root, signer: { try await self.sign($0) }, read: Self.reader(lines),
          emit: { _, bytes in await output.append(bytes) })
      objects[descriptor.bundleId] = .init(descriptor: descriptor, ciphertext: await output.value())
      let members = try supplied ?? self.members(entries)
      let requestId = UUID().uuidString.lowercased()
      let hash = try CloudArrivalWire.descriptorHash(descriptor)
      let unsigned = ArrivalPublishIndexRequest(requestId: requestId, scope: "project", projectId: "project",
        parentGeneration: try .init(generation - 1), descriptorHash: hash, indexBundleIds: [descriptor.bundleId],
        inventory: inventory, signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)), members: members)
      let signature = try sign(CloudArrivalWire.indexSignatureMessage(subject: subject, request: unsigned))
      let answer = ArrivalIndexAnswer(requestId: requestId, generation: counter, descriptorHash: hash,
        indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: Scenario.author, signature: signature,
        members: members, publisherSignPublicJwk: try key(), committedAt: 1)
      let receiver = CloudArrivalReceiver(subject: subject, parts: self, trust: self, unlock: self, placement: NoPlacement())
      return try await receiver.readIndex(answer, projectId: "project")
    }
    nonisolated static func reader(_ data: Data) -> CloudArrivalBundle.Read {
      { offset, maximum in
        guard offset >= 0, offset <= Int64(data.count), maximum > 0 else { throw ArrivalFailure.invalidLayout }
        return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
      }
    }
  }

  private actor Pause {
    private var waiting: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private var active = 0
    private var open = false
    func pause() async {
      active += 1
      entered?.resume()
      entered = nil
      if !open { await withCheckedContinuation { waiting = $0 } }
      active -= 1
    }
    func waitUntilEntered() async {
      if active > 0 { return }
      await withCheckedContinuation { entered = $0 }
    }
    func release() { open = true; waiting?.resume(); waiting = nil }
    func activeCount() -> Int { active }
  }
  private struct PausedParts: ArrivalReceivePartPort {
    let base: Cloud
    let gate: Pause
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      await gate.pause()
      try Task.checkCancellation()
      return try await base.descriptor(bundleId: bundleId)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      try await base.download(descriptor: descriptor, partNumber: partNumber)
    }
  }

  private actor Bytes {
    private var bytes = Data()
    func append(_ data: Data) { bytes.append(data) }
    func value() -> Data { bytes }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) throws { throw ArrivalFailure.unavailable }
  }

  private actor ScratchContent {
    let directory: URL
    private var retained: [String: ArrivalPinnedRangeStage.Original] = [:]
    private var kept = Set<String>()
    private var failKeep = false
    private var corruptRead = false
    init(directory: URL) { self.directory = directory }
    func retainedCount() -> Int { retained.count }
    func keptCount() -> Int { kept.count }
    func failKeeping() { failKeep = true }
    func corruptNextRead() { corruptRead = true }
    nonisolated func ports() -> G.Content {
      .init(retain: { try await self.retain($0, read: $1) },
        read: { try await self.read($0, offset: $1, maximum: $2) }, keep: { try await self.keep($0, $1) })
    }
    private func location(_ entryId: String, _ version: String) -> URL {
      directory.appendingPathComponent(CloudSecretsCrypto.hash(Data((entryId + "\0" + version).utf8)))
    }
    func retain(_ entry: ArrivalEntry, read: CloudArrivalBundle.Read) async throws -> ArrivalPinnedRangeStage.Original {
      let url = location(entry.recordId, entry.versionId)
      var data = Data()
      while Int64(data.count) < entry.rawBytes.value {
        let block = try await read(Int64(data.count), min(1024, Int(entry.rawBytes.value - Int64(data.count))))
        guard !block.isEmpty else { throw ArrivalFailure.invalidLayout }
        data.append(block)
      }
      guard Int64(data.count) == entry.rawBytes.value, CloudSecretsCrypto.hash(data) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      try data.write(to: url, options: .atomic)
      guard CloudSecretsCrypto.hash(try Data(contentsOf: url)) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      let original = ArrivalPinnedRangeStage.Original(sourceId: entry.recordId, originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
      retained[entry.recordId + ":" + entry.versionId] = original
      return original
    }
    func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
      guard retained[original.sourceId + ":" + original.originalId] == original else { throw ArrivalFailure.unavailable }
      let data = try Data(contentsOf: location(original.sourceId, original.originalId))
      var block = data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
      if corruptRead, !block.isEmpty { block[0] ^= 1; corruptRead = false }
      return block
    }
    func keep(_ entry: ArrivalEntry, _ material: ArrivalPinnedRangeStage.Original) throws {
      guard !failKeep else { throw ArrivalFailure.unavailable }
      try G.validate(material, entry: entry)
      guard retained[entry.recordId + ":" + entry.versionId] == material else { throw ArrivalFailure.unavailable }
      let receipt = directory.appendingPathComponent("kept-" + CloudSecretsCrypto.hash(Data(entry.recordId.utf8)))
      try Data(entry.versionId.utf8).write(to: receipt, options: .atomic)
      guard try Data(contentsOf: receipt) == Data(entry.versionId.utf8) else { throw ArrivalFailure.checksumMismatch }
      kept.insert(entry.recordId)
    }
  }

  private final class StateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state = State()
    func withLock<T>(_ operation: (inout State) throws -> T) rethrows -> T { try lock.withLock { try operation(&state) } }
  }

  private struct Controls: Sendable {
    enum Revocation: Sendable { case account, attachment }
    var interrupt: CloudArrivalGitRestoreJournal.Phase?
    var interruptParentAfterRename = false
    var revokeParent: Revocation?
    var changeCatalogAtParent = false
    var changeMarkAtParent: PortablePath?
    var marks: [PortablePath: ArrivalLocalDisposition] = [:]
    var competitor: PortablePath?
    var missingProvenance = false
  }
  private final class ControlBox: @unchecked Sendable {
    private let lock = NSLock()
    private var controls = Controls()
    func withLock<T>(_ operation: (inout Controls) throws -> T) rethrows -> T { try lock.withLock { try operation(&controls) } }
  }

  private struct Driver: Sendable {
    let fixture: Scenario
    let plan: G.Plan
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let catalog: CloudArrivalWriteLifetime
    let controls: ControlBox
    let events: Events
    let locks: BackendArrivalB1FileAuthority.Locks
    let ledger: BackendCodeBackupLedger
    let registry: BackendPROJRegistry
    let projectOwner: BackendCloudLeanProjects
    let projectAdapter: CloudBrainRecordAdapter
    let journal: CloudArrivalGitRestoreJournal
    var loserFile: URL { fixture.folder.appendingPathComponent("kept-loser") }
    static func make(_ fixture: Scenario, plan supplied: G.Plan? = nil) async throws -> Driver {
      let journal = fixture.folder.appendingPathComponent("restore")
      try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
      let plan: G.Plan
      if let supplied { plan = supplied } else { plan = try await fixture.plan() }
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let registry = BackendPROJRegistry(fileURL: fixture.folder.appendingPathComponent("projects.json"))
      _ = try await registry.save(.init(id: "project", name: "Scratch project", folders: [fixture.destination.deletingLastPathComponent().path]))
      let hash = CloudSyncBytes.hash(Data(Scenario.subject.utf8))
      let recordAccount = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: Scenario.author)
      let store = try CloudBrainAgentsStore(directory: fixture.folder.appendingPathComponent("cloud/" + hash + "/a2"), account: recordAccount, clock: .service { 1 })
      let owner = BackendCloudLeanProjects(registry: registry, deleteStateRoot: fixture.folder.appendingPathComponent("registry-marks"))
      let adapter = try owner.adapter(store: store, account: recordAccount,
        origins: CloudBrainRecordOrigins(cloudFolder: fixture.folder.appendingPathComponent("cloud"), account: hash))
      owner.configureDeleteRule(gate: { true }, macNames: { _ in "Scratch computer" }, serviceTime: { 1 })
      let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
      let scope = BackendArrivalB8OwnerScope(subject: Scenario.subject, device: Scenario.author, epoch: 1,
        directory: fixture.folder.appendingPathComponent("cloud/" + hash + "/arrival"), fence: fence, required: { _ in true })
      try await registry.arrivalB8Bind(scope)
      _ = try await registry.arrivalB8Capture(device: Scenario.author, epoch: 1, fence: fence)
      return .init(fixture: fixture, plan: plan, account: account,
        attachment: attachment, catalog: CloudArrivalWriteLifetime(), controls: ControlBox(), events: Events(),
        locks: .init(directory: fixture.folder.appendingPathComponent("locks")),
        ledger: BackendCodeBackupLedger(file: fixture.folder.appendingPathComponent("ledger.json")),
        registry: registry, projectOwner: owner, projectAdapter: adapter, journal: .init(directory: journal))
    }
    var authority: BackendArrivalW2Code.Authority { .init(account: account, attachment: attachment) }
    func check() throws { try authority.check(); try catalog.check(); try fixture.check() }
    func project(_ path: PortablePath) throws -> URL {
      try path.validate()
      guard path.anchor == .project, path.projectId == "project", path.rootId == "root" else { throw ArrivalPathFailure.unknownRoot }
      return path.segments.reduce(fixture.destination.deletingLastPathComponent()) { $0.appendingPathComponent($1) }
    }
    func ports(_ node: G.Node, inChild: Bool = false) -> ArrivalGitRestorePorts {
      .init(git: ReservedGit(base: ArrivalGitRestoreNativeGit(scratch: journal.directory), driver: self),
        read: { file, offset, maximum in
          try check()
          return try await fixture.read(node, file, offset, maximum, plan: plan)
        }, project: { try project($0) }, cloneObjects: { _, _, _ in await fixture.cloud.clone(); throw ArrivalFailure.unavailable },
        normalizedTime: { stamp, _ in stamp }, localVersion: { path in
          guard controls.withLock({ $0.competitor == path }) else { return nil }
          return .init(modifiedNanoseconds: Int64.max, originDeviceId: Scenario.author, versionId: "b11162ea-e9ce-4a7b-baf3-4a4351519bb6")
        }, retainConflict: { conflict in
          try check()
          let losing = try Data(contentsOf: conflict.incomingWins ? conflict.existing : conflict.arriving)
          _ = try Data(contentsOf: conflict.incomingWins ? conflict.arriving : conflict.existing)
          try losing.write(to: loserFile, options: .atomic)
          #expect(try Data(contentsOf: loserFile) == losing)
          events.add("loser")
        }, offer: { _ in try check(); events.add("offer") }, checkpoint: { phase in
          if inChild && controls.withLock({ $0.interrupt == phase }) { throw CancellationError() }
          if !inChild && phase == .verified {
            let choice = controls.withLock { $0 }
            if choice.changeCatalogAtParent { catalog.invalidate() }
            if let mark = choice.changeMarkAtParent { controls.withLock { $0.marks[mark] = .notOnThisDevice } }
            if let revoke = choice.revokeParent {
              switch revoke { case .account: account.invalidate(); case .attachment: attachment.invalidate() }
            }
          }
          if !inChild && phase == .publishing && controls.withLock({ $0.interruptParentAfterRename }) { throw CancellationError() }
        }, verifiedSubmodule: { request in
          try check()
          let child = try plan.child(request.child, parent: node.entry.recordId)
          return try await materialize(child, request: request)
        }, verifiedSubmoduleReadback: { request in
          try check()
          return try await G.childReadback(request, parent: node.entry.recordId, plan: plan, ports: ports(node))
        }, incomingVersion: { _, working, file in
          guard !controls.withLock({ $0.missingProvenance }) else { throw G.Failure.unavailable }
          return .init(modifiedNanoseconds: working.modifiedNanoseconds, originDeviceId: Scenario.author, versionId: file.versionId)
        })
    }
    func materialize(_ node: G.Node, request: ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreResult {
      try await G.materialize(node, request: request, plan: plan, ports: ports(node, inChild: true), journal: journal,
        authorName: { _ in "Fixture computer" }, check: { try check() },
        childRead: { node, file, offset, maximum in try await fixture.read(node, file, offset, maximum, plan: plan) },
        nested: { nested in
          let child = try plan.child(nested.child, parent: node.entry.recordId)
          return try await materialize(child, request: nested)
        })
    }
    func restore() async throws -> ArrivalGitRestoreResult {
      let node = try #require(plan.nodes[plan.parent])
      let gate = BackendArrivalB1FileAuthority.Exclusion()
      let files = BackendArrivalB1FileAuthority(locks: locks, source: { _ in throw ArrivalFailure.unavailable },
        destination: { _, _ in throw ArrivalFailure.unavailable }, repository: { _, paths in
          #expect(Set(paths) == Set(plan.roots))
          return .init(roots: try paths.map(project), exclusion: gate, account: account, attachment: attachment,
            registry: registry, projectIds: ["project"], expectedRootRevision: try registry.arrivalB1RootRevision(), check: { try check() })
        })
      return try await files.withRepository(key: .init(projectId: "project", rootId: "root", repoId: node.capture.facts.repoId), roots: plan.roots, authority: authority) {
        events.add("reserved")
        let commit = ArrivalGitRestoreAuthority(disposition: { path in
          try check()
          return controls.withLock { $0.marks[path] ?? fixture.disposition(path) }
        }, commit: { operation in try authority.withMutation { try BackendArrivalB1FileAuthority.withMutation(account: catalog, operation: operation) } }, published: { facts, destinations in
          try check()
          #expect(destinations.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
          try ledger.arrivalRememberRestore(facts, destinations: destinations)
          events.add("published:" + facts.repoId)
        })
        return try await ArrivalGitRestoreAuthority.$current.withValue(commit) {
          try await CloudArrivalWriteLifetime.$current.withValue(account) {
            try await G.retain(plan, content: fixture.content.ports(), authority: authority, check: { try check() })
            return try await CloudArrivalGitRestore.restore(node.capture, account: Scenario.subject, deviceId: Scenario.author,
              deviceName: "Fixture computer", journal: journal, ports: ports(node))
          }
        }
      }
    }
  }

  private struct ReservedGit: ArrivalGitRestoreGitPort {
    let base: any ArrivalGitRestoreGitPort
    let driver: Driver
    func checkReservation() throws {
      try driver.check()
      #expect(throws: (any Error).self) { try driver.locks.withWriter(at: driver.fixture.destination.appendingPathComponent("child")) {} }
      driver.events.add("git")
    }
    func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult {
      try checkReservation()
      return try await base.run(at: root, gitDirectory: gitDirectory, arguments: arguments, input: input)
    }
    func importPack(at root: URL, pack: URL) async throws { try checkReservation(); try await base.importPack(at: root, pack: pack) }
    func exportObjects(at root: URL, roots: [String], output: URL) async throws { try checkReservation(); try await base.exportObjects(at: root, roots: roots, output: output) }
  }

  private struct RuntimeFixture: Sendable {
    let fixture: Scenario
    let inventory: InventoryMode
    let events = Events()
    let lifetime = CloudArrivalWriteLifetime()
    let directory: URL
    init(_ fixture: Scenario, inventory: InventoryMode) throws {
      self.fixture = fixture
      self.inventory = inventory
      directory = fixture.folder.appendingPathComponent("runtime-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func services(enabled: Bool = true) -> BackendArrivalW2Code.Services {
      .init(enabled: enabled, account: .init(subject: Scenario.subject, deviceId: Scenario.author, deviceName: "Fixture computer"),
        directory: directory, lifetime: lifetime, check: { try lifetime.check() }, epoch: { 1 }, root: { _ in Scenario.root },
        signer: { try await fixture.cloud.sign($0) }, journal: .init(directory: directory.appendingPathComponent("journal")),
        sender: fixture.cloud, parts: fixture.cloud, publish: { _ in events.add("publish"); throw ArrivalFailure.unavailable },
        sourceChanged: { events.add("source") })
    }
    func owners() -> BackendArrivalW2Code.Owners {
      .init(inventory: {
        events.add("inventory")
        switch inventory {
        case .zero: return .init(roots: [], complete: true)
        case .incomplete: return .init(roots: [], complete: false)
        case .failed: throw ArrivalFailure.unavailable
        }
      }, exportPath: { _ in throw ArrivalFailure.unavailable }, projectPath: { _ in throw ArrivalFailure.unavailable },
        identity: { _ in throw ArrivalFailure.unavailable }, credentialRef: { _ in throw ArrivalFailure.unavailable },
        remoteReachable: { _, _ in throw ArrivalFailure.unavailable }, incrementalBase: { _ in throw ArrivalFailure.unavailable },
        disposition: { _ in .required }, preserveFiles: { _, _, _ in throw ArrivalFailure.unavailable },
        writer: { _, _, _, _ in throw ArrivalFailure.unavailable }, cloneObjects: { _, _, _ in throw ArrivalFailure.unavailable },
        submodule: { _, _ in throw ArrivalFailure.unavailable }, normalizedTime: { _, _ in throw ArrivalFailure.unavailable },
        localVersion: { _ in throw ArrivalFailure.unavailable }, retainConflict: { _ in throw ArrivalFailure.unavailable },
        offer: { _ in throw ArrivalFailure.unavailable }, authorName: { _ in throw ArrivalFailure.unavailable }, changes: {
          events.add("subscribe")
          let stream = AsyncStream<Void>.makeStream()
          return .init(events: stream.stream, cancel: { stream.continuation.finish(); events.add("cancel") })
        }, grantRevision: { _ in "synthetic-grant" }, progress: { _ in events.add("progress") },
        manual: .init(owners: { events.add("manual"); throw ArrivalFailure.unavailable },
          contents: { events.add("manual"); throw ArrivalFailure.unavailable },
          open: { _, _ in events.add("manual"); throw ArrivalFailure.unavailable },
          useVersion: { _, _ in events.add("manual"); throw ArrivalFailure.unavailable }))
    }
    func access() -> BackendDeckToolsAppAccess {
      .init(caller: { _ in throw ArrivalFailure.unavailable }, knownFolder: { _, _ in throw ArrivalFailure.unavailable },
        session: { _, _ in throw ArrivalFailure.unavailable }, runnableProject: { _, _ in throw ArrivalFailure.unavailable },
        rpc: { _ in throw ArrivalFailure.unavailable }, authorize: { _, _, _, _, _, _ in throw ArrivalFailure.unavailable },
        record: { _, _, _, _ in events.add("audit") })
    }
  }
}
