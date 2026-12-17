import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Synthetic account keys and receipts; every filesystem effect stays below a fresh scratch root.
/// Writing-lane evidence only: these methods have not been compiled or run.
@Suite(.serialized)
@MainActor
final class ArrivalG47Tests {
  private typealias W1 = BackendArrivalW1Projects
  private typealias Restore = BackendArrivalOrdinaryFileRestore
  nonisolated private static let subject = "47474747-4747-4747-8747-474747474747"
  nonisolated private static let device = "48484848-4848-4848-8848-484848484848"
  nonisolated private static let project = "project-history"
  nonisolated private static let rootId = "49494949-4949-4949-8949-494949494949"
  nonisolated private static let stamp: Int64 = 1_800_000_000_123

  @Test func neverPlacedRawOriginalRestoresWithoutTheSourceDirectory() async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = Data("retained bytes from a computer that is off\n".utf8)
    let entry = try f.entry(bytes: bytes)
    let original = try await f.bodies.seed(entry, bytes: bytes)
    let receipt = try await f.restore(entry, original: original)
    #expect(receipt.rawSha256 == CloudSyncBytes.hash(bytes))
    #expect(try Data(contentsOf: f.destination(entry)) == bytes)
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
    #expect(await f.bodies.registered == [entry])
  }

  @Test(arguments: ["directory", "symlink"])
  func zeroBodyShapesRestoreTheirExactPortableMetadata(_ type: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(type: type, mode: type == "directory" ? 0o755 : 0o644)
    let original = try await f.bodies.seed(entry, bytes: Data())
    _ = try await f.restore(entry, original: original)
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
    if type == "directory" {
      #expect(try FileManager.default.contentsOfDirectory(atPath: f.destination(entry).path).isEmpty)
    } else {
      #expect(try FileManager.default.destinationOfSymbolicLink(atPath: f.destination(entry).path) == "target")
    }
  }

  @Test(arguments: ["json", "plist", "toml"])
  func projectedHistoryKeepsOriginalBytesAndReadsTheDestinationIndependently(_ format: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, bytes) = try f.projected(format)
    let original = try await f.bodies.seed(entry, bytes: bytes)
    _ = try await f.restore(entry, original: original)
    let written = try Data(contentsOf: f.destination(entry))
    #expect(written != bytes)
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
    #expect(try await f.bodies.read(original, offset: 0, maximum: bytes.count) == bytes)
    #expect(await f.bodies.registered == [entry])
  }

  @Test func normalizedReadbackRejectsAPathThatInputNormalizationWouldHide() async throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, bytes) = try f.projected("json")
    let original = try await f.bodies.seed(entry, bytes: bytes)
    _ = try await f.restore(entry, original: original)
    let wrong = try CloudWire.canonical(CloudValue(.object([.init("root", .string("/wrong-machine/workspace")), .init("note", .string("kept"))])))
    try f.replaceDestination(entry, bytes: wrong)
    #expect(try f.projection.normalizedHash(entry: entry, read: f.reader(wrong)) == entry.normalizedSha256)
    #expect(throws: ArrivalReceiveFailure.ownerVerification) {
      _ = try f.projection.normalizedReadbackHash(entry: entry, read: f.reader(wrong))
    }
    #expect(throws: ArrivalReceiveFailure.ownerVerification) {
      _ = try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry))
    }
  }

  @Test func rawRangesCrossBuffersWithoutAWholeFileRead() async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = Data((0..<(2 * CloudArrivalBundle.readBufferBytes + 37)).map { UInt8($0 % 251) })
    let entry = try f.entry(bytes: bytes), original = try await f.bodies.seed(entry, bytes: bytes)
    _ = try await f.restore(entry, original: original)
    #expect(try BackendArrivalProjects.Disk.local.hash(f.destination(entry)) == entry.rawSha256)
    #expect(await f.bodies.largestRead <= CloudArrivalBundle.readBufferBytes)
    #expect(await f.bodies.reads >= 3)
  }

  @Test(arguments: ["hash", "length", "class", "epoch", "source", "original"])
  func wrongOriginalNeverMutatesTheDestination(_ field: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("kept".utf8)), original = try await f.bodies.seed(entry, bytes: Data("kept".utf8))
    let wrong = ArrivalPinnedRangeStage.Original(sourceId: field == "source" ? "other-source" : original.sourceId,
      originalId: field == "original" ? UUID().uuidString.lowercased() : original.originalId,
      rawBytes: field == "length" ? original.rawBytes + 1 : original.rawBytes,
      rawSha256: field == "hash" ? String(repeating: "0", count: 64) : original.rawSha256,
      storageClass: field == "class" ? .secrets : original.storageClass, keyEpoch: field == "epoch" ? 2 : original.keyEpoch)
    await #expect(throws: (any Error).self) { _ = try await f.restore(entry, original: wrong) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    #expect(await f.bodies.registered.isEmpty)
  }

  @Test func missingBodyIsUnavailableRatherThanAnEmptySuccessfulRestore() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("absent".utf8))
    let original = f.original(entry)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.restore(entry, original: original) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
  }

  @Test func exactG61RefusesAnAbsentRetainedOwnerBeforeSourceAccess() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry()
    let stage = try f.stage()
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await Restore.restore(entry: entry, original: f.original(entry), destination: f.destination(entry),
        files: f.files, stage: stage, lifetime: f.account)
    }
    #expect(await f.bodies.reads == 0)
    #expect(!FileManager.default.fileExists(atPath: f.scratch.path))
  }

  @Test(arguments: ["account", "attachment"])
  func cancellationInsideTheActualFinalWriterPreventsRename(_ which: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("incoming".utf8))
    let placement = f.placement()
    try await f.prepare(placement, entry: entry, bytes: Data("incoming".utf8))
    f.state.withLock { $0.cancelAtCheck = which }
    await #expect(throws: CancellationError.self) { _ = try await placement.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
  }

  @Test(arguments: ["mark", "choice", "root", "expected"])
  func finalKeeperAuthorityIsRecheckedAfterPreparation(_ changed: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("incoming".utf8)), placement = f.placement()
    try await f.prepare(placement, entry: entry, bytes: Data("incoming".utf8))
    f.state.withLock { $0.blocked = changed }
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try await placement.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    #expect(try await placement.pendingHistory(allowBin: true).count == 1)
  }

  @Test func actualOrdinaryOwnerExclusionBlocksThenReleasesRestore() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("incoming".utf8)), original = try await f.bodies.seed(entry, bytes: Data("incoming".utf8))
    await f.exclusion.enterOrdinary()
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try await f.restore(entry, original: original) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    f.exclusion.left()
    _ = try await f.restore(entry, original: original)
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
  }

  @Test func noFollowParentCannotWriteThroughALink() async throws {
    let f = try Fixture(); defer { f.clean() }
    let outside = f.temp.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: f.root.appendingPathComponent("alias"), withDestinationURL: outside)
    let entry = try f.entry(bytes: Data("incoming".utf8), segments: ["alias", "leaf"])
    let original = try await f.bodies.seed(entry, bytes: Data("incoming".utf8))
    await #expect(throws: (any Error).self) { _ = try await f.restore(entry, original: original) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @Test(arguments: ["directory", "symlink"])
  func metadataShapesCannotClaimNonemptyRawBodies(_ type: String) throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(type: type, bytes: Data("not metadata".utf8))
    #expect(throws: ArrivalFailure.invalidWire) { _ = try BackendArrivalProjects.ordinaryShape(entry) }
  }

  @Test func crashAfterPreparedRetainsOriginalAndReplaysWithoutRestamping() async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = Data("incoming".utf8), entry = try f.entry(bytes: bytes), first = f.placement()
    try await f.prepare(first, entry: entry, bytes: bytes)
    f.state.withLock { $0.failRetain = true }
    await #expect(throws: ArrivalReceiveFailure.interrupted) { _ = try await first.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    f.state.withLock { $0.failRetain = false }
    let reopened = f.placement()
    let pending = try await reopened.pendingHistory(allowBin: true)
    #expect(pending.count == 1 && pending.first?.0 == entry && pending.first?.1 == f.original(entry))
    #expect(pending.first?.2 == false)
    let receipt = try await reopened.verifyAndCommit(entry: entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
  }

  @Test(arguments: ["file", "directory", "symlink"])
  func crashAfterPhysicalPlacementRecoversWithoutRetainingTheSameLoserTwice(_ type: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = type == "file" ? Data("history".utf8) : Data()
    let entry = try f.entry(type: type, bytes: bytes), first = f.placement()
    try await f.prepare(first, entry: entry, bytes: bytes)
    f.state.withLock { $0.failVerification = true }
    await #expect(throws: ArrivalReceiveFailure.interrupted) { _ = try await first.verifyAndCommit(entry: entry) }
    let retains = f.state.withLock { $0.retains }
    #expect(try f.projection.verifyPlaced(entry: entry, destination: f.destination(entry)))
    f.state.withLock { $0.failVerification = false }
    let reopened = f.placement()
    _ = try await reopened.verifyAndCommit(entry: entry)
    #expect(f.state.withLock { $0.retains } == retains)
    let pending = try await reopened.pendingHistory(allowBin: true)
    #expect(pending.first?.2 == true && pending.first?.3 == false)
  }

  @Test func receiverAbandonCannotErasePreparedHistoryOrAnotherEntry() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("kept".utf8)), placement = f.placement()
    try await f.prepare(placement, entry: entry, bytes: Data("kept".utf8))
    await #expect(throws: ArrivalReceiveFailure.journalConflict) { try await placement.abandon(entry: entry) }
    let other = try f.entry(bytes: Data("other".utf8), segments: ["other"])
    try await placement.stage(entry: other)
    try await placement.abandon(entry: other)
    #expect(try await placement.pendingHistory(allowBin: true).map { $0.0 } == [entry])
  }

  @Test func immutableHistoricalBodyCannotBeReboundToAnotherOriginalId() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(), original = f.original(entry)
    try f.history.remember(entry, original: original)
    let wrong = ArrivalPinnedRangeStage.Original(sourceId: original.sourceId, originalId: UUID().uuidString.lowercased(),
      rawBytes: original.rawBytes, rawSha256: original.rawSha256, storageClass: .brain, keyEpoch: 1)
    #expect(throws: CloudFailure.idReused) { try f.history.remember(entry, original: wrong) }
    #expect(try f.history.original(for: entry, allowBin: true) == original)
  }

  @Test func freshKeeperConnectionFindsNeverPlacedHistoryAndItsAuthenticMetadata() throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(), original = f.original(entry)
    try f.history.remember(entry, original: original)
    let reopened = try f.reopenedHistory()
    #expect(try reopened.original(for: entry, allowBin: true) == original)
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
  }

  @Test func restorationRequiresTheCurrentTombstoneAsAParent() throws {
    let f = try Fixture(); defer { f.clean() }
    let selected = try f.entry(), removed = try f.removed(selected)
    try f.history.remember(selected, original: f.original(selected))
    let wrong = try f.entry(version: UUID().uuidString.lowercased(), parents: [selected.versionId])
    #expect(throws: BackendArrivalW8Delete.Failure.changed) {
      _ = try f.history.prepare(selected: selected, entry: wrong, current: removed,
        group: UUID().uuidString.lowercased(), allowBin: true)
    }
    #expect(try f.history.pending(allowBin: true).isEmpty)
  }

  @Test func publicationReceiptAndAuthoredBodySurviveAReopenedKeeper() throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, request, receipt) = try f.preparedPublication()
    try f.history.expectPublication(entry: entry, request: request)
    try f.history.recordPublication(entry: entry, receipt: receipt)
    let reopened = try f.reopenedHistory(), row = try #require(reopened.pending(allowBin: true).first)
    #expect(row.placed && row.authored && row.publication == receipt && !row.acknowledged)
    #expect(try reopened.original(for: entry, allowBin: true).rawSha256 == entry.rawSha256)
    try reopened.acknowledged(entry: entry, receipt: receipt)
    #expect(try f.history.pending(allowBin: true).isEmpty)
  }

  @Test(arguments: ["request", "generation", "time", "descriptor"])
  func wrongPublicationCannotAcknowledgeOrDiscardTheOriginal(_ changed: String) throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, request, receipt) = try f.preparedPublication()
    try f.history.expectPublication(entry: entry, request: request)
    let wrong = ArrivalIndexPublished(requestId: changed == "request" ? UUID().uuidString.lowercased() : request.requestId,
      generation: changed == "generation" ? .zero : receipt.generation, parentGeneration: receipt.parentGeneration,
      descriptorHash: changed == "descriptor" ? String(repeating: "0", count: 64) : receipt.descriptorHash, inventory: receipt.inventory, sequence: receipt.sequence,
      committedAt: changed == "time" ? 0 : receipt.committedAt)
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { try f.history.recordPublication(entry: entry, receipt: wrong) }
    #expect(try f.history.pending(allowBin: true).first?.publication == nil)
  }

  @Test func acceptedReceiptMustPrecedeTheOwnerAcknowledgement() throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, _, receipt) = try f.preparedPublication()
    #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) { try f.history.acknowledged(entry: entry, receipt: receipt) }
    #expect(try f.history.pending(allowBin: true).count == 1)
  }

  @Test func manualOnlyRefusalPrecedesEvenOpeningMissingHistoryTables() async throws {
    let f = try Fixture(); defer { f.clean() }
    let unopened = try BackendCloudBrainFilesDatabase(path: f.temp.appendingPathComponent("no-tables.sqlite").path, engineTables: false)
    let history = Restore.History(database: unopened, keeper: f.keeper)
    let entry = try f.entry()
    #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try history.original(for: entry, allowBin: false) }
    #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try history.pending(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await f.placement().pendingHistory(allowBin: false) }
    #expect(!FileManager.default.fileExists(atPath: f.scratch.path))
  }

  @Test func trueZeroInventoryAndFailedRootRemainDifferent() throws {
    let f = try Fixture(); defer { f.clean() }
    let root = try f.registeredRoot(), ports = f.scanPorts()
    let empty = BackendArrivalProjects.scanOwned(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    #expect(empty.complete && empty.files.isEmpty)
    #expect(try empty.inventory(kind: "project-folders").count == .zero)
    try FileManager.default.removeItem(at: f.root)
    let unavailable = BackendArrivalProjects.scanOwned(root: root, ports: ports, brainEpoch: 1, secretsEpoch: 1)
    #expect(!unavailable.complete && !unavailable.failures.isEmpty)
    #expect(throws: CloudFailure.unavailable) { _ = try unavailable.inventory(kind: "project-folders") }
  }

  @Test(arguments: ["bin", "restore", "purge", "version"])
  func currentToolsRejectHistoricalArgumentsBeforeOwnerReads(_ argument: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let reads = Counter()
    let ports = W1.Tools.Ports(subject: Self.subject, scope: { _, _ in
      reads.value.withLock { $0 += 1 }
      return .init(account: Self.subject, grantRevision: "one", projects: [Self.project], accountWide: true)
    }, rows: { _, _ in reads.value.withLock { $0 += 1 }; return [] }, retry: { _, _, _ in reads.value.withLock { $0 += 1 } })
    let definitions = try W1.Tools.definitions(access: f.toolAccess(), ports: ports)
    let definition = try #require(definitions.first { $0.spec.id == "cloud.arrival.files.list" })
    let call = BackendMCPCallContext(sessionID: "synthetic", machineID: "scratch", projectRoot: f.root.path,
      attended: true, allowedTools: W1.Tools.ids, allowedTiers: [.read, .act], cancellation: BackendMCPCancellation())
    await #expect(throws: ArrivalFailure.invalidWire) {
      _ = try await definition.handler(call, .object([.init(argument, .string("requested"))]))
    }
    #expect(reads.value.withLock { $0 } == 0)
  }

  @Test(arguments: [CloudDeleteScope.cloud, .everywhere])
  func verifiedRemovalHandlesLinksWithoutFollowingTheirTargets(_ scope: CloudDeleteScope) async throws {
    let f = try Fixture(); defer { f.clean() }
    try Data("target stays".utf8).write(to: f.root.appendingPathComponent("target"))
    let entry = try f.entry(type: "symlink"), original = try await f.bodies.seed(entry, bytes: Data())
    _ = try await f.restore(entry, original: original)
    let removed = try f.removed(entry, scope: scope), verified = try await f.verified([removed])
    let receipt = try await f.placement().removeHistorical(removed: removed, original: entry, body: original, verified: verified)
    #expect(receipt.versionId == removed.versionId)
    #expect(try Data(contentsOf: f.root.appendingPathComponent("target")) == Data("target stays".utf8))
    #expect((try BackendArrivalProjects.Disk.local.children(f.root)).contains("restored") == (scope == .cloud))
  }

  @Test func nonemptyDirectoryRemovalDoesNotSweepAnUnownedChild() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(type: "directory", mode: 0o755), original = try await f.bodies.seed(entry, bytes: Data())
    _ = try await f.restore(entry, original: original)
    let child = f.destination(entry).appendingPathComponent("ordinary-new-work")
    try Data("keep".utf8).write(to: child)
    let removed = try f.removed(entry), verified = try await f.verified([removed])
    await #expect(throws: (any Error).self) {
      _ = try await f.placement().removeHistorical(removed: removed, original: entry, body: original, verified: verified)
    }
    #expect(try Data(contentsOf: child) == Data("keep".utf8))
  }

  @Test(arguments: ["file", "directory", "nested"])
  func verifiedRemovalCanRetireNeverPlacedHistoryWithoutInventingLocalBytes(_ type: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = type != "directory" ? Data("never local".utf8) : Data()
    let entry = try f.entry(type: type == "nested" ? "file" : type, bytes: bytes, segments: type == "nested" ? ["absent", "parents", "restored"] : ["restored"])
    let original = try await f.bodies.seed(entry, bytes: bytes), removed = try f.removed(entry)
    let verified = try await f.verified([removed])
    _ = try await f.placement().removeHistorical(removed: removed, original: entry, body: original, verified: verified)
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    #expect(try await f.bodies.read(original, offset: 0, maximum: bytes.count) == bytes)
  }

  @Test func foreignVerifiedAccountCannotAuthorizeRemoval() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(), removed = try f.removed(entry)
    let verified = try await f.verified([removed], subject: "50505050-5050-4050-8050-505050505050")
    await #expect(throws: BackendArrivalW8Delete.Failure.invalidHistory) {
      _ = try await f.placement().removeHistorical(removed: removed, original: entry, body: f.original(entry), verified: verified)
    }
    #expect(!FileManager.default.fileExists(atPath: f.scratch.path))
  }

  @Test(arguments: ["json", "plist", "toml"])
  func projectedFileRemovalUsesLocalReadbackAndKeepsItsRawOriginal(_ format: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let (entry, bytes) = try f.projected(format), original = try await f.bodies.seed(entry, bytes: bytes)
    _ = try await f.restore(entry, original: original)
    let removed = try f.removed(entry), verified = try await f.verified([removed])
    _ = try await f.placement().removeHistorical(removed: removed, original: entry, body: original, verified: verified)
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
    #expect(try await f.bodies.read(original, offset: 0, maximum: bytes.count) == bytes)
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func nativeFactoryRemainsInertBeforeAnAdmittedOwnerExists(_ state: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let context = try f.context(state)
    let resolves = Counter()
    let attachment = try await NativeArrivalW1ProjectsFactory.make(shared: context,
      ownersAvailable: state != "absent-owner", resolve: {
        resolves.value.withLock { $0 += 1 }
        throw ArrivalFailure.unavailable
      })
    #expect(attachment.source == nil && attachment.placement == nil && attachment.manual == nil)
    try await attachment.start()
    await attachment.stop()
    #expect(resolves.value.withLock { $0 } == 0)
    #expect(f.io.value.withLock { $0 } == 0)
    #expect(!FileManager.default.fileExists(atPath: f.scratch.path))
    await context.engine.stop()
  }

  @Test func stoppingOneAdapterDrainsOnlyItsOwnSourceSubscription() async throws {
    let f = try Fixture(); defer { f.clean() }
    let context = try f.context("active"), subscriptions = Subscriptions()
    let first = try f.adapter(context, subscriptions: subscriptions)
    let second = try f.adapter(context, subscriptions: subscriptions)
    try await first.start(); try await second.start()
    #expect(await subscriptions.count == 2)
    await first.stop(); await first.stop()
    #expect(await subscriptions.count == 1)
    #expect(await subscriptions.removals == 1)
    let current = try await second.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(current.scanComplete)
    await #expect(throws: CancellationError.self) { _ = try await first.snapshot(projectId: Self.project, kind: "project-folders") }
    await second.stop()
    let remaining = await subscriptions.count, removed = await subscriptions.removals
    #expect(remaining == 0 && removed == 2)
    await context.engine.stop()
  }

  @Test func restoreLeavesAnUnrelatedReceiveHandleAndItsOriginalUntouched() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(bytes: Data("retained".utf8)), original = try await f.bodies.seed(entry, bytes: Data("retained".utf8))
    let stage = try f.stage()
    let otherEntry = try f.entry(bytes: Data("other".utf8), segments: ["other"])
    let other = try await f.bodies.seed(otherEntry, bytes: Data("other".utf8))
    let handle = try await stage.begin(other)
    try await stage.accept(stageId: handle, offset: 0, bytes: Data("other".utf8))
    _ = try await stage.finish(stageId: handle)
    let owner = Restore.Owner(account: f.account, check: { try f.account.check(); try f.active.check() }, files: f.files,
      placement: f.placement(), content: await f.bodies.port(), stage: stage, active: f.active)
    _ = try await Restore.$owner.withValue(owner) {
      try await Restore.restore(entry: entry, original: original, destination: f.destination(entry), files: f.files, stage: stage, lifetime: f.account)
    }
    #expect(try await stage.read(stageId: handle, offset: 0, maximumBytes: 5) == Data("other".utf8))
    try await stage.abandon(stageId: handle)
    await #expect(throws: (any Error).self) { _ = try await stage.read(stageId: handle, offset: 0, maximumBytes: 1) }
    #expect(try await f.bodies.read(original, offset: 0, maximum: 8) == Data("retained".utf8))
    #expect(await f.bodies.registered == [entry])
  }

  @Test func restoringAnOldBodyAuthorsOnlyTheNewHeadAndPreservesTheSelectedOriginal() async throws {
    let f = try Fixture(); defer { f.clean() }
    let bytes = Data("historical body".utf8)
    let selected = try f.entry(bytes: bytes, author: "52525252-5252-4252-8252-525252525252")
    let original = try await f.bodies.seed(selected, bytes: bytes), tombstone = try f.removed(selected)
    try f.history.remember(selected, original: original)
    let authored = try f.entry(bytes: bytes, parents: [tombstone.versionId], changedAt: Self.stamp + 1)
    _ = try f.history.prepare(selected: selected, entry: authored, current: tombstone, group: UUID().uuidString.lowercased(), allowBin: true)
    let receipt = try await f.restore(authored, original: original)
    let handoffs = try await f.placement().pendingHistory(allowBin: true)
    let handoff = try #require(handoffs.first)
    try f.history.placed(authored, receipt: receipt, authored: handoff.1)
    #expect(handoff.0 == authored && handoff.2 && handoff.3)
    #expect(handoff.1.originalId != original.originalId)
    #expect(try f.history.original(for: selected, allowBin: true) == original)
    #expect(try f.history.pending(allowBin: true).first?.selected == selected)
    #expect(await f.bodies.registered == [authored])
    #expect(try await f.bodies.read(original, offset: 0, maximum: bytes.count) == bytes)
  }

  @Test func protectedBodiesNeverEnterTheOrdinaryPlacerOrItsPlaintextJournal() async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(storageClass: .secrets)
    await #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) { _ = try await f.restore(entry, original: f.original(entry)) }
    #expect(!FileManager.default.fileExists(atPath: f.scratch.path))
    let reads = await f.bodies.reads, registered = await f.bodies.registered
    #expect(reads == 0 && registered.isEmpty)
  }

  @Test(arguments: ["file-directory", "symlink-directory", "directory-file", "directory-symlink"])
  func historicalRestoreCanReplaceAnEmptyOwnedShape(_ change: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let types = change.split(separator: "-").map(String.init)
    let old = try f.entry(type: types[0]), oldBody = try await f.bodies.seed(old, bytes: Data())
    _ = try await f.restore(old, original: oldBody)
    let fresh = try f.entry(type: types[1]), freshBody = try await f.bodies.seed(fresh, bytes: Data())
    _ = try await f.restore(fresh, original: freshBody)
    #expect(try f.projection.verifyPlaced(entry: fresh, destination: f.destination(fresh)))
  }

  @Test(arguments: ["directory", "symlink"])
  func zeroByteOriginalStillRequiresItsAuthenticSourceIdentity(_ type: String) async throws {
    let f = try Fixture(); defer { f.clean() }
    let entry = try f.entry(type: type), original = try await f.bodies.seed(entry, bytes: Data())
    let unknown = ArrivalPinnedRangeStage.Original(sourceId: "unowned-source", originalId: original.originalId,
      rawBytes: 0, rawSha256: original.rawSha256, storageClass: .brain, keyEpoch: 1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.restore(entry, original: unknown) }
    #expect(!FileManager.default.fileExists(atPath: f.destination(entry).path))
  }

  private final class Fixture: @unchecked Sendable {
    struct State {
      var blocked: String?
      var cancelAtCheck: String?
      var failRetain = false
      var failVerification = false
      var retains = 0
    }
    let state = Mutex(State())
    let io = Counter()
    let account = CloudArrivalWriteLifetime()
    let active = CloudArrivalWriteLifetime()
    let exclusion = BackendArrivalB1FileAuthority.Exclusion()
    let temp: URL
    let root: URL
    let scratch: URL
    let keeper: BackendCloudVersionKeeper
    let database: BackendCloudBrainFilesDatabase
    let projection: W1.Projection
    let bodies: Bodies
    var history: Restore.History { .init(database: database, keeper: keeper) }
    lazy var files = BackendArrivalB1FileAuthority(locks: .init(directory: temp.appendingPathComponent("writer-locks")),
      source: { [self] id in
        guard id == "history-source" else { throw ArrivalFailure.unavailable }
        return binding()
      }, destination: { [self] entry, destination in
        let plan = try projection.destination(entry: entry)
        guard destination.path == plan.segments.reduce(plan.root, { $0.appendingPathComponent($1) }).path else { throw ArrivalReceiveFailure.unsafePath }
        return binding()
      }, repository: { _, _ in throw ArrivalFailure.unavailable })

    init() throws {
      temp = Bundle(for: ArrivalG47Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("arrival-g47-" + UUID().uuidString)
      root = temp.appendingPathComponent("registered")
      scratch = temp.appendingPathComponent("w1-files")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let anchor = try PortablePath(anchor: .project, projectId: ArrivalG47Tests.project, rootId: ArrivalG47Tests.rootId)
      let paths = try BackendArrivalPaths(anchors: [.init(identity: anchor, localPath: root.path)])
      let registered = try BackendArrivalProjects.Root(sourceId: "history-source", local: root, path: anchor)
      projection = W1.Projection(paths: paths, roots: [registered], document: Self.document)
      keeper = BackendCloudVersionKeeper(root: temp.appendingPathComponent("versions"))
      database = try BackendCloudBrainFilesDatabase(path: temp.appendingPathComponent("files.sqlite").path, engineTables: false)
      try database.exec("CREATE TABLE arrival_file_entries(record_id TEXT NOT NULL,version_id TEXT NOT NULL,body BLOB NOT NULL,PRIMARY KEY(record_id,version_id));")
      bodies = Bodies(directory: temp.appendingPathComponent("originals"))
      try history.install()
    }
    func clean() { try? FileManager.default.removeItem(at: temp) }
    func binding() -> BackendArrivalB1FileAuthority.Binding {
      .init(roots: [root], exclusion: exclusion, account: account, attachment: active, check: { [self] in
        let value = state.withLock { ($0.blocked, $0.cancelAtCheck) }
        if value.1 == "account" { account.invalidate() }
        if value.1 == "attachment" { active.invalidate() }
        guard value.0 == nil else { throw ArrivalReceiveFailure.ownerBusy }
      })
    }
    func placement() -> W1.Files {
      let authority = files
      return .init(subject: ArrivalG47Tests.subject, scratch: scratch, projection: projection,
        owner: .init(lease: { [self] entry, destination, operation in
          try authority.withPlacement(entry: entry, destination: destination, lifetime: account, operation: operation)
        }, retain: { [self] entry, url in
          let fail = state.withLock { $0.retains += 1; return $0.failRetain }
          if fail { throw ArrivalReceiveFailure.interrupted }
          if let node = try? BackendArrivalProjects.Disk.local.node(url), node.type == .file {
            let bytes = try Data(contentsOf: url)
            try keeper.keep(kind: "project", itemKey: entry.recordId, name: url.lastPathComponent, place: nil,
              at: ArrivalG47Tests.stamp, device: ArrivalG47Tests.device, content: bytes, now: ArrivalG47Tests.stamp)
          }
        }, verify: { [self] entry, url in
          if state.withLock({ $0.failVerification }) { throw ArrivalReceiveFailure.interrupted }
          return try projection.verifyPlaced(entry: entry, destination: url)
        }), lifetime: account, active: active, freeBytes: { _ in Int64.max })
    }
    func stage() throws -> ArrivalPinnedRangeStage {
      try .init(directory: temp.appendingPathComponent("receive-stage"), subject: ArrivalG47Tests.subject, unlock: Keys(), lifetime: account)
    }
    func restore(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) async throws -> ArrivalPlacementReceipt {
      let stage = try stage(), placer = placement(), files = files, account = account, active = active
      let owner = Restore.Owner(account: account, check: { try account.check(); try active.check() }, files: files,
        placement: placer, content: await bodies.port(), stage: stage, active: active)
      return try await Restore.$owner.withValue(owner) {
        try await Restore.restore(entry: entry, original: original, destination: destination(entry), files: files, stage: stage, lifetime: account)
      }
    }
    func prepare(_ placer: W1.Files, entry: ArrivalEntry, bytes: Data) async throws {
      try await placer.stage(entry: entry)
      if !bytes.isEmpty { try await placer.write(entry: entry, offset: .zero, bytes: bytes) }
      try await placer.prepareHistory(entry: entry, original: original(entry))
    }
    func entry(type: String = "file", bytes: Data = Data(), segments: [String] = ["restored"], mode: Int = 0o644,
      version: String = UUID().uuidString.lowercased(), parents: [String] = [], normalized: String? = nil, format: String? = nil,
      author: String = ArrivalG47Tests.device, changedAt: Int64 = ArrivalG47Tests.stamp, storageClass: CloudStorageClass = .brain) throws -> ArrivalEntry {
      let path = try PortablePath(anchor: .project, projectId: ArrivalG47Tests.project, rootId: ArrivalG47Tests.rootId, segments: segments)
      var payload = NativeRPCValue.object([.init("file", try NativeRPCValue.parseJSON(CloudWire.canonical(path))),
        .init("type", .string(type)), .init("mode", .number(Double(mode))), .init("mtime", .number(Double(ArrivalG47Tests.stamp)))])
      if type == "symlink" {
        let target = try PortablePath(anchor: .project, projectId: ArrivalG47Tests.project, rootId: ArrivalG47Tests.rootId, segments: ["target"])
        payload = payload.setting("linkTarget", try NativeRPCValue.parseJSON(CloudWire.canonical(target)))
      }
      if let format { payload = payload.setting("format", .string(format)) }
      return .init(kind: "project-folders", recordId: "history-file-" + segments.joined(separator: "-"), projectId: path.projectId, rootId: path.rootId,
        versionId: version, parents: parents, originDeviceId: author, modifiedAt: changedAt,
        storageClass: storageClass, keyEpoch: 1, platforms: [.macos], path: path, payloadType: "td-arrival-file-1", payload: CloudValue(payload),
        rawBytes: try ArrivalCounter(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), normalizedSha256: normalized, slices: [])
    }
    func original(_ entry: ArrivalEntry) -> ArrivalPinnedRangeStage.Original {
      .init(sourceId: "history-source", originalId: entry.versionId, rawBytes: entry.rawBytes.value,
        rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func destination(_ entry: ArrivalEntry) -> URL { (entry.path?.segments ?? []).reduce(root) { $0.appendingPathComponent($1) } }
    func reader(_ data: Data) -> @Sendable (Int64, Int) throws -> Data {
      { offset, maximum in
        guard offset >= 0, offset <= Int64(data.count) else { throw ArrivalFailure.invalidLayout }
        return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
      }
    }
    func replaceDestination(_ entry: ArrivalEntry, bytes: Data) throws {
      try bytes.write(to: destination(entry))
      let fd = try BackendArrivalProjects.openRegular(destination(entry)); defer { close(fd) }
      try W1.Files.Directory.metadata(fd, mode: 0o644, modified: ArrivalG47Tests.stamp)
      try W1.Files.Directory.sync(fd)
    }
    func projected(_ format: String) throws -> (ArrivalEntry, Data) {
      let value = CloudValue(.object([.init("root", .string("/prior-machine/workspace")), .init("note", .string("kept"))]))
      let bytes: Data
      switch format {
      case "json": bytes = try CloudWire.canonical(value)
      case "plist": bytes = try PropertyListSerialization.data(fromPropertyList: ["root": "/prior-machine/workspace", "note": "kept"], format: .xml, options: 0)
      default: bytes = Data("root = \"/prior-machine/workspace\" # preserved\nnote = \"kept\"\n".utf8)
      }
      let fields = try Self.fields(format)
      let normalized = try CloudSyncBytes.hash(CloudWire.canonical(projection.paths.fields(value, declarations: fields, normalized: true)))
      return (try entry(bytes: bytes, normalized: normalized, format: format), bytes)
    }
    nonisolated static func fields(_ format: String) throws -> [PathField] {
      let path = try PortablePath(anchor: .project, projectId: ArrivalG47Tests.project, rootId: ArrivalG47Tests.rootId, segments: ["workspace"])
      return [.init(pointer: "/root", syntax: format == "toml" ? .toml : (format == "plist" ? .plist : .json), path: path)]
    }
    nonisolated static func document(_ entry: ArrivalEntry, _ data: Data) throws -> W1.Document {
      guard let format = entry.payload.raw["format"].string else { return .raw }
      let fields = try fields(format)
      switch format {
      case "json": return .json(try JSONDecoder().decode(CloudValue.self, from: data), fields)
      case "plist":
        let object = try PropertyListSerialization.propertyList(from: data, format: nil)
        return .plist(try JSONDecoder().decode(CloudValue.self, from: JSONSerialization.data(withJSONObject: object)), fields)
      case "toml":
        // This test format owner's declared fixture grammar is parsed again for EACH readback.
        guard let text = String(data: data, encoding: .utf8), let first = text.firstIndex(of: "\""),
          let end = text[text.index(after: first)...].firstIndex(of: "\"") else { throw ArrivalPathFailure.invalidField }
        guard let note = text.split(separator: "\n").first(where: { $0.hasPrefix("note = ") }),
          let noteStart = note.firstIndex(of: "\""),
          let noteEnd = note[note.index(after: noteStart)...].firstIndex(of: "\"") else { throw ArrivalPathFailure.invalidField }
        let value = CloudValue(.object([.init("root", .string(String(text[text.index(after: first)..<end]))),
          .init("note", .string(String(note[note.index(after: noteStart)..<noteEnd])))]))
        let startByte = text[..<first].utf8.count, endByte = text[...end].utf8.count
        return .toml(value, fields, [.init(pointer: "/root", bytes: startByte..<endByte)])
      default: throw ArrivalPathFailure.invalidField
      }
    }
    func registeredRoot() throws -> BackendArrivalProjects.Root {
      try .init(sourceId: "history-source", local: root, path: PortablePath(anchor: .project, projectId: ArrivalG47Tests.project, rootId: ArrivalG47Tests.rootId))
    }
    func scanPorts() -> BackendArrivalProjects.Ports {
      .init(ownership: { _, _ in .content }, protect: { .init(storageClass: .brain, content: .file($0.local)) },
        version: { _, _, stamp in .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: ArrivalG47Tests.device, modifiedAt: stamp) },
        portableLink: { _, _ in throw ArrivalPathFailure.unknownRoot })
    }
    func removed(_ entry: ArrivalEntry, scope: CloudDeleteScope = .everywhere) throws -> ArrivalEntry {
      let actor = CloudDeleteActor(by: .person, mac: ArrivalG47Tests.device, macName: "Scratch Mac", at: ArrivalG47Tests.stamp,
        group: UUID().uuidString.lowercased())
      return try #require(BackendArrivalW8Delete.publication([entry], scope: scope, actor: actor).entries.first)
    }
    func reopenedHistory() throws -> Restore.History {
      let reopened = try BackendCloudBrainFilesDatabase(path: temp.appendingPathComponent("files.sqlite").path, engineTables: false)
      return .init(database: reopened, keeper: BackendCloudVersionKeeper(root: temp.appendingPathComponent("versions")))
    }
    func preparedPublication() throws -> (ArrivalEntry, ArrivalPublishIndexRequest, ArrivalIndexPublished) {
      let selected = try entry(), tombstone = try removed(selected)
      try history.remember(selected, original: original(selected))
      let authored = try entry(parents: [tombstone.versionId])
      _ = try history.prepare(selected: selected, entry: authored, current: tombstone, group: UUID().uuidString.lowercased(), allowBin: true)
      try history.placed(authored, receipt: .init(recordId: authored.recordId, versionId: authored.versionId, rawSha256: authored.rawSha256), authored: original(authored))
      let requestId = UUID().uuidString.lowercased()
      let inventory = try CloudArrivalAccountCatalog.inventory([authored], expectedKinds: [authored.kind], complete: true)
      let request = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: try .init(1),
        descriptorHash: CloudSyncBytes.hash(Data("synthetic-descriptor".utf8)), indexBundleIds: [UUID().uuidString.lowercased()], inventory: inventory, signature: "synthetic")
      let receipt = ArrivalIndexPublished(requestId: requestId, generation: try .init(2), parentGeneration: try .init(1),
        descriptorHash: CloudSyncBytes.hash(Data("synthetic-descriptor".utf8)), inventory: inventory, sequence: try .init(4), committedAt: ArrivalG47Tests.stamp)
      return (authored, request, receipt)
    }
    func toolAccess() -> BackendDeckToolsAppAccess {
      .init(caller: { _ in .init(kind: .session, sessionID: "synthetic") }, knownFolder: { _, _ in throw ArrivalFailure.unavailable },
        session: { _, _ in throw ArrivalFailure.unavailable }, runnableProject: { _, _ in throw ArrivalFailure.unavailable },
        rpc: { _ in throw ArrivalFailure.unavailable }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    }
    func context(_ state: String) throws -> BackendArrivalComposition.AttachmentContext {
      let base = try #require(URL(string: "https://arrival-g47.test/v1"))
      let website = try #require(URL(string: "https://arrival-g47.test/start"))
      let config = try CloudAccountConfiguration(baseURL: base, issuer: "https://arrival-g47.test/auth",
        websiteStartURL: website, storeAuthURL: website, publishableKey: "synthetic-public", deviceLabel: "Scratch Mac",
        appVersion: "fixture", environment: .fixture)
      let counter = io
      let identity = BackendCloudAccountIdentity(configuration: config, store: .init(read: {
        counter.value.withLock { $0 += 1 }; return nil
      }, write: { _ in counter.value.withLock { $0 += 1 } }, remove: { counter.value.withLock { $0 += 1 } }), http: NoHTTP(counter: counter))
      let jwk = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
      let device = CloudDeviceRegistration(deviceId: ArrivalG47Tests.device, label: "Scratch Mac", platform: .macos,
        appVersion: "fixture", signPublicJwk: jwk, wrapPublicJwk: jwk)
      let subject = CloudSubject(issuer: config.issuer, sub: ArrivalG47Tests.subject)
      let capabilities = ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
        enabled: state != "off", storageEntitled: state != "free",
        formats: state == "legacy" ? [] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: 10_000, transfersPerDevice: 8,
        transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: 4_194_304,
        storageLimitBytes: try .init(1_000_000_000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["objects.arrival-g47.test"]),
        subject: subject, auth: identity, http: NoHTTP(counter: counter))
      let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId, read: {
        counter.value.withLock { $0 += 1 }; return nil
      }, write: { _ in counter.value.withLock { $0 += 1 } })
      let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
        sessionId: "51515151-5151-4151-8151-515151515151", capabilities: capabilities, transport: transport,
        brain: { _ in counter.value.withLock { $0 += 1 }; return Data(repeating: 47, count: 32) }, local: local, approved: { true })
      let records = BackendArrivalComposition.Records(resolve: { _, _ in [] }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
      let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: temp.appendingPathComponent("engine"),
        transport: transport, unlock: unlock, records: records)
      let account = account
      return .init(subject: subject.sub, device: device, directory: temp.appendingPathComponent("engine"), capabilities: capabilities,
        transport: transport, engine: engine, lifetime: account, current: { account.isActive })
    }
    func adapter(_ context: BackendArrivalComposition.AttachmentContext, subscriptions: Subscriptions) throws -> W1.Adapter {
      let root = try registeredRoot(), inventory = try W1.Inventory(roots: [root],
        coverage: [.init(projectId: ArrivalG47Tests.project, kind: "project-folders"), .init(projectId: ArrivalG47Tests.project, kind: "rules")], projects: [ArrivalG47Tests.project])
      let authority = files, account = account
      let ports = W1.Ports(inventory: { inventory }, scan: scanPorts(), captureLease: { id, work in try authority.withCapture(sourceId: id, operation: work) },
        projection: projection, owner: .init(lease: { entry, url, work in try authority.withPlacement(entry: entry, destination: url, lifetime: account, operation: work) },
          retain: { _, _ in }, verify: { [projection] entry, url in try projection.verifyPlaced(entry: entry, destination: url) }),
        disposition: { _ in .required }, captured: { _, results in
          guard results.allSatisfy(\.complete) else { throw ArrivalReceiveFailure.incompleteScan }
        }, catalog: { _, _ in }, observe: { callback in await subscriptions.install(callback) }, event: { _ in },
        beforeLocalSession: {}, sourceFailure: { _ in }, manual: .init(), tools: { _ in [] }, action: { _, _ in false })
      return W1.Adapter(context: context, ports: ports)
    }
    func verified(_ entries: [ArrivalEntry], subject: String = ArrivalG47Tests.subject) async throws -> ArrivalVerifiedIndex {
      let signing = P256.Signing.PrivateKey(), jwk = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
      let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["project-folders"], complete: true)
      let header = try ArrivalIndexHeader(projectId: nil, generation: .init(2), parentGenerations: [.init(1)], scanComplete: true,
        kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
      var lines = try CloudArrivalWire.encode(header); lines.append(10)
      for entry in entries { lines.append(try CloudArrivalWire.encode(entry)); lines.append(10) }
      let source = lines, collected = Parts()
      let bundle = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "project-folders", storageClass: .brain,
        keyEpoch: 1, createdBy: ArrivalG47Tests.device, createdAt: ArrivalG47Tests.stamp, format: CloudArrivalWire.indexFormat))
      let descriptor = try await bundle.sealIndex(rootKey: Data(repeating: 47, count: 32), signer: {
        CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation)
      }, read: reader(source), validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { part, bytes in await collected.put(part.n, bytes) })
      let intent: ArrivalDeleteIntent?
      if let first = entries.first, first.removed != nil {
        intent = try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: BackendArrivalW8Delete.intent(first)).intent
      } else { intent = nil }
      let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: try .init(1), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor), indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", deleteIntent: intent)
      let signature = CloudSecretsCrypto.encode(try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request)).rawRepresentation)
      let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(2), descriptorHash: request.descriptorHash,
        indexBundleIds: request.indexBundleIds, inventory: inventory, createdBy: ArrivalG47Tests.device,
        signature: signature, deleteIntent: intent, publisherSignPublicJwk: jwk, committedAt: ArrivalG47Tests.stamp)
      let receiver = CloudArrivalReceiver(subject: subject, parts: Download(descriptorValue: descriptor, author: jwk, bytes: await collected.bytes),
        trust: Trust(), unlock: Keys(), placement: placement())
      return try await receiver.readIndex(answer, projectId: nil)
    }
  }

  private final class Counter: Sendable { let value = Mutex(0) }
  private struct NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    let counter: Counter
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      counter.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      counter.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable
    }
  }
  private actor Subscriptions {
    var callbacks: [UUID: @Sendable (String) -> Void] = [:]
    var removals = 0
    var count: Int { callbacks.count }
    func install(_ callback: @escaping @Sendable (String) -> Void) -> @Sendable () async -> Void {
      let id = UUID(); callbacks[id] = callback
      return { await self.remove(id) }
    }
    func remove(_ id: UUID) { if callbacks.removeValue(forKey: id) != nil { removals += 1 } }
  }
  private actor Bodies {
    let directory: URL
    var originals: [String: ArrivalPinnedRangeStage.Original] = [:]
    var registered: [ArrivalEntry] = []
    var reads = 0
    var largestRead = 0
    init(directory: URL) { self.directory = directory }
    func seed(_ entry: ArrivalEntry, bytes: Data) throws -> ArrivalPinnedRangeStage.Original {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let url = directory.appendingPathComponent(entry.versionId)
      try bytes.write(to: url)
      guard try BackendArrivalProjects.Disk.local.hash(url) == entry.rawSha256, Int64(bytes.count) == entry.rawBytes.value else {
        throw ArrivalFailure.checksumMismatch
      }
      let original = ArrivalPinnedRangeStage.Original(sourceId: "history-source", originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
      originals[original.originalId] = original
      return original
    }
    func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
      guard originals[original.originalId] == original else { throw ArrivalFailure.unavailable }
      reads += 1; largestRead = max(largestRead, maximum)
      return try W1.Files.readFile(directory.appendingPathComponent(original.originalId), offset: offset, maximum: maximum)
    }
    func port() -> Restore.Originals {
      .init(read: { try await self.read($0, offset: $1, maximum: $2) }, retain: { entry, read in
        try await self.retain(entry, read: read)
      }, registerAuthored: { try await self.register($0, original: $1) })
    }
    func retain(_ entry: ArrivalEntry, read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let url = directory.appendingPathComponent(entry.versionId)
      if let original = originals[entry.versionId] { return original }
      let fd = open(url.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
      defer { close(fd) }
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let data = try await read(offset, Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset)))
        guard !data.isEmpty else { throw ArrivalReceiveFailure.incompleteScan }
        try W1.Files.Directory.write(fd, offset: offset, bytes: data); offset += Int64(data.count)
      }
      try W1.Files.Directory.sync(fd)
      let digest = try W1.Files.Directory.digest(fd)
      guard digest.bytes == entry.rawBytes.value, digest.hash == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      let original = ArrivalPinnedRangeStage.Original(sourceId: "history-source", originalId: entry.versionId, rawBytes: digest.bytes,
        rawSha256: digest.hash, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
      originals[entry.versionId] = original
      return original
    }
    func register(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      guard originals[original.originalId] == original,
        try BackendArrivalProjects.Disk.local.hash(directory.appendingPathComponent(original.originalId)) == entry.rawSha256 else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      registered.append(entry)
    }
  }
  private actor Parts {
    var bytes: [Int: Data] = [:]
    func put(_ number: Int, _ data: Data) { bytes[number] = data }
  }
  private struct Download: ArrivalReceivePartPort {
    let descriptorValue: ArrivalDescriptor
    let author: CloudPublicJWK
    let bytes: [Int: Data]
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard descriptorValue.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(descriptorValue),
        descriptor: descriptorValue, authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard descriptor == descriptorValue, let part = bytes[partNumber] else { throw ArrivalFailure.unavailable }
      return part
    }
  }
  private struct Keys: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return Data(repeating: 47, count: 32)
    }
  }
  private struct Trust: ArrivalReceiveTrustPort {
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.unavailable }
  }
}
