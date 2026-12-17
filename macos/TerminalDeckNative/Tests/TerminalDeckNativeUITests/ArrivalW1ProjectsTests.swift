import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Written synthetic checks for the joint proof. No fixture reaches a real account or owner.
@Suite(.serialized)
@MainActor
final class ArrivalW1ProjectsTests {
  private typealias W1 = BackendArrivalW1Projects
  nonisolated private static let subject = "88888888-8888-4888-8888-888888888888"
  nonisolated private static let version = "77777777-7777-4777-8777-777777777777"
  nonisolated private static let project = "synthetic-project"
  nonisolated private static let rootID = "synthetic-root"

  @Test func runtimeClassConformsToOnlyItsFrozenFactory() {
    let runtime = NSClassFromString("TDArrivalW1ProjectsFactory")
    #expect(runtime as? any NativeArrivalProjectsFactory.Type != nil)
    #expect(runtime as? any NativeArrivalCodeFactory.Type == nil)
  }

  @Test func activeFactoryAttachesExactKindsAndUsesTheSharedRoutes() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let contribution = try await NativeArrivalW1ProjectsFactory.make(shared: rig.context, ownersAvailable: true, resolve: { rig.ports })
    #expect(contribution.id == "w1")
    #expect(contribution.sourceKinds == W1.kinds)
    #expect(contribution.placementKinds == W1.kinds)
    #expect(contribution.removal == nil)
    try await rig.context.engine.attach(contribution)
    try await rig.context.engine.startAttachments()
    let snapshot = try await rig.context.engine.routes.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(snapshot.scanComplete)
    #expect(try await rows(snapshot).count == 1)
    #expect(rig.probe.state.withLock { $0.observers } == 1)
    await rig.context.engine.stop()
    #expect(rig.probe.state.withLock { $0.detaches } == 1)
  }

  @Test func offServiceNeverResolvesOwnersOrCreatesStaging() async throws {
    let rig = try await Rig.make(enabled: false)
    defer { rig.clean() }
    let before = try FileManager.default.contentsOfDirectory(atPath: rig.folder.path)
    let result = try await NativeArrivalW1ProjectsFactory.make(shared: rig.context, ownersAvailable: true, resolve: {
      rig.probe.state.withLock { $0.resolutions += 1 }
      return rig.ports
    })
    #expect(result.source == nil)
    #expect(result.placement == nil)
    #expect(rig.probe.state.withLock { $0.resolutions } == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.folder.path) == before)
    #expect(rig.probe.state.withLock { $0.network } == 0)
  }

  @Test func absentOwnersAndAnUnboundResolverDoNoWork() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let empty = try await NativeArrivalW1ProjectsFactory.make(shared: rig.context, ownersAvailable: false, resolve: {
      Issue.record("An absent owner was resolved")
      return rig.ports
    })
    #expect(empty.sourceKinds.isEmpty)
    let unbound = try await NativeArrivalW1ProjectsFactory.make(shared: rig.context, ownersAvailable: true, resolve: nil)
    #expect(unbound.source == nil)
    #expect(unbound.manual == nil)
    try await rig.context.engine.attach(unbound)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await rig.context.engine.inventory(kind: "project-folders", projectId: Self.project) }
  }

  @Test(arguments: ["project-folders", "rules", "cloud-folder", "artifacts"])
  func eachDeclaredKindHasAnExplicitCompleteSource(_ kind: String) async throws {
    let rig = try await Rig.make(kind: kind)
    defer { rig.clean() }
    let snapshot = try await rig.adapter.snapshot(projectId: Self.project, kind: kind)
    #expect(snapshot.scanComplete)
    let captured = try await rows(snapshot)
    #expect(captured.count == 1)
    #expect(captured.first?.kind == kind)
    #expect(rig.probe.state.withLock { $0.captureCalls } == 1)
  }

  @Test func explicitZeroCoverageDiffersFromAnUnregisteredPartition() async throws {
    let rig = try await Rig.make(seed: false)
    defer { rig.clean() }
    let empty = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(empty.scanComplete)
    #expect(try await rows(empty).isEmpty)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await rig.adapter.snapshot(projectId: "unregistered", kind: "project-folders")
    }
  }

  @Test func missingRootCannotClaimAnEmptyCompleteInventory() async throws {
    let rig = try await Rig.make(seed: false)
    defer { rig.clean() }
    try FileManager.default.removeItem(at: rig.source)
    let snapshot = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(!snapshot.scanComplete)
    #expect(try await rows(snapshot).isEmpty)
  }

  @Test func unreadableRootAndFailedRegistryNeverAcknowledgeCompletion() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    rig.probe.state.withLock { $0.failScan = true }
    let failed = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(!failed.scanComplete)
    rig.probe.state.withLock { $0.failInventory = true }
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    }
  }

  @Test func projectLogsAndOpaqueAssetsAreNotDroppedByExtension() async throws {
    let rig = try await Rig.make(seed: false)
    defer { rig.clean() }
    try FileManager.default.createDirectory(at: rig.source.appendingPathComponent("logs"), withIntermediateDirectories: true)
    try Data("project-owned history".utf8).write(to: rig.source.appendingPathComponent("logs/work.log"))
    try Data([0, 255, 7]).write(to: rig.source.appendingPathComponent("image.bin"))
    let captured = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(captured.contains { $0.path?.segments == ["logs", "work.log"] })
    #expect(captured.contains { $0.path?.segments == ["image.bin"] })
  }

  @Test func codeAndKeysKeepTheirSpecificOwnersAndAreNotCountedTwice() async throws {
    let rig = try await Rig.make(seed: false)
    defer { rig.clean() }
    try FileManager.default.createDirectory(at: rig.source.appendingPathComponent("code"), withIntermediateDirectories: true)
    try Data("source".utf8).write(to: rig.source.appendingPathComponent("code/file.swift"))
    try Data("synthetic-secret".utf8).write(to: rig.source.appendingPathComponent(".env"))
    let captured = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(captured.isEmpty)
    #expect(rig.probe.state.withLock { $0.delegated } == 1)
    #expect(rig.probe.state.withLock { $0.keys } == 1)
  }

  @Test func stableRevisionOwnerReplaysTheSameVersionAndParents() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let first = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    let second = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(first == second)
    #expect(first.first?.parents.isEmpty == true)
    #expect(rig.probe.state.withLock { $0.versions.count } == 1)
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff])
  func localDispositionPreventsBothCaptureAndPlacement(_ disposition: ArrivalLocalDisposition) async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    rig.probe.state.withLock { $0.disposition = disposition }
    let snapshot = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(snapshot.scanComplete)
    #expect(try await rows(snapshot).isEmpty)
    let entry = try rig.entry()
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { try await rig.adapter.stage(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.context.directory.appendingPathComponent("w1-files").path))
  }

  @Test func boundedReadUsesTheCapturedBytesAndRejectsAChangedFile() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let captured = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    let entry = try #require(captured.first)
    #expect(try await rig.adapter.read(entry: entry, offset: .zero, maximumBytes: 2) == Data("so".utf8))
    try Data("changed after capture".utf8).write(to: rig.source.appendingPathComponent("work.txt"))
    await #expect(throws: (any Error).self) { _ = try await rig.adapter.read(entry: entry, offset: .zero, maximumBytes: 2) }
  }

  @Test func rawFilePlacementIsAtomicAndRetainsThePreviousVersion() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    let destination = rig.destination.appendingPathComponent("arrived.txt")
    try Data("old work".utf8).write(to: destination)
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    #expect(try Data(contentsOf: destination) == Data("old work".utf8))
    let receipt = try await rig.adapter.verifyAndCommit(entry: entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(try Data(contentsOf: destination) == Data("incoming".utf8))
    #expect(rig.probe.state.withLock { $0.kept } == [Data("old work".utf8)])
  }

  @Test func badHashNeverReplacesExistingWorkOrCallsTheKeeper() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let destination = rig.destination.appendingPathComponent("arrived.txt")
    try Data("keep me".utf8).write(to: destination)
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("tampered".utf8))
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(try Data(contentsOf: destination) == Data("keep me".utf8))
    #expect(rig.probe.state.withLock { $0.kept.isEmpty })
  }

  @Test func accountSwitchAtActualWriterLeaseCancelsBeforeMutation() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    rig.probe.state.withLock { $0.switchAtLease = true }
    await #expect(throws: CancellationError.self) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.destination.appendingPathComponent("arrived.txt").path))
    #expect(rig.probe.state.withLock { $0.kept.isEmpty })
  }

  @Test func revisionWriterLeaseAlsoRechecksAccountSwitch() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    rig.probe.state.withLock { $0.switchAtCaptureLease = true }
    await #expect(throws: CancellationError.self) {
      _ = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    }
    #expect(rig.probe.state.withLock { $0.versions.isEmpty })
  }

  @Test func busyEditOrSessionLeaseCannotStageOrOverwriteAFile() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    rig.probe.state.withLock { $0.busy = true }
    let entry = try rig.entry()
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { try await rig.adapter.stage(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.context.directory.appendingPathComponent("w1-files").path))
  }

  @Test func successfulReceiptReplayDoesNotRetainOrReplaceAgain() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    let first = try await rig.adapter.verifyAndCommit(entry: entry)
    let second = try await rig.adapter.verifyAndCommit(entry: entry)
    #expect(first == second)
    #expect(rig.probe.state.withLock { $0.retains } == 1)
  }

  @Test func actualOwnerReadbackFailureCannotReturnAReceipt() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    rig.probe.state.withLock { $0.verify = false }
    await #expect(throws: ArrivalReceiveFailure.ownerVerification) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
  }

  @Test func parentSymlinkCannotEscapeTheMappedProject() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let outside = rig.folder.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: rig.destination.appendingPathComponent("link"), withDestinationURL: outside)
    let entry = try rig.entry(segments: ["link", "arrived.txt"])
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    await #expect(throws: ArrivalReceiveFailure.unsafePath) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @Test func diskShortageHasNoPlacementReceipt() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let files = W1.Files(subject: Self.subject, scratch: rig.folder.appendingPathComponent("short-disk"), projection: rig.ports.projection,
      owner: rig.ports.owner, lifetime: rig.context.lifetime, active: CloudArrivalWriteLifetime(), freeBytes: { _ in 0 })
    let entry = try rig.entry()
    await #expect(throws: ArrivalReceiveFailure.diskShortage(neededBytes: 8)) { try await files.stage(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.destination.appendingPathComponent("arrived.txt").path))
  }

  @Test func typedJSONProjectionChangesOnlyDeclaredPathFields() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let portable = try PortablePath(anchor: .project, projectId: Self.project, rootId: Self.rootID, segments: ["notes"])
    let prose = "Keep /donor/notes as this explanation's example"
    let data = try CloudWire.canonical(CloudValue(.object([.init("cwd", .string("/donor/notes")), .init("prose", .string(prose))])))
    let field = PathField(pointer: "/cwd", syntax: .json, path: portable)
    let projection = try W1.Projection(paths: rig.ports.projection.paths, roots: [rig.root]) { _, bytes in
      .json(try CloudWire.decode(CloudValue.self, from: bytes), [field])
    }
    let normalized = try CloudSyncBytes.hash(CloudWire.canonical(projection.paths.fields(CloudWire.decode(CloudValue.self, from: data), declarations: [field], normalized: true)))
    let entry = try rig.entry(bytes: data, normalized: normalized)
    var output = Data()
    try projection.project(entry: entry, original: reader(data), write: { offset, bytes in
      #expect(offset == 0)
      output = bytes
    })
    let value = try CloudWire.decode(CloudValue.self, from: output)
    #expect(value.raw["cwd"].string == rig.destination.appendingPathComponent("notes").path)
    #expect(value.raw["prose"].string == prose)
    #expect(try projection.normalizedHash(entry: entry, read: reader(output)) == normalized)
  }

  @Test func longestAnchorAndLegacyAliasesRemainLocalAndArgumentsAreQuoted() throws {
    let home = try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: "/synthetic/home")
    let project = try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .project, projectId: Self.project, rootId: Self.rootID),
      localPath: "/synthetic/home/projects/one", legacyAliases: ["/donor/one"])
    let paths = try BackendArrivalPaths(anchors: [home, project], inspect: { _ in .ordinary }, entries: { _ in [] }, tool: { _ in "/synthetic/bin/tool" })
    let exported = try paths.export("/synthetic/home/projects/one/a b")
    #expect(exported.anchor == .project)
    #expect(exported.segments == ["a b"])
    #expect(try paths.export("/donor/one/a b", legacy: true) == exported)
    #expect(throws: ArrivalPathFailure.unknownRoot) { _ = try paths.export("/donor/one/a b") }
    #expect(try BackendArrivalPaths.quoteArgument("a'b", syntax: .posixArgv) == "'a'\"'\"'b'")
    #expect(try paths.project(exported) == "/synthetic/home/projects/one/a b")
  }

  @Test func unregisteredPersonalPathsCannotBecomePlacementTargets() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let foreign = try PortablePath(anchor: .home, segments: ["personal", "file"])
    let entry = try rig.entry(path: foreign)
    #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) { _ = try rig.ports.projection.destination(entry: entry) }
  }

  @Test func portableLinkCannotEscapeItsDeclaredAnchor() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let link = try PortablePath(anchor: .project, projectId: Self.project, rootId: Self.rootID, segments: ["link"])
    let target = try PortablePath(anchor: .home, segments: ["private"])
    guard case .retained(_, let reason, _) = try rig.ports.projection.paths.relativeLink(from: link, to: target) else {
      Issue.record("Cross-anchor symlink was accepted")
      return
    }
    #expect(reason == .escapingLink)
  }

  @Test func stopDetachesExactlyOnceAndRejectsLateSourceAndWriterWork() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    try await rig.adapter.start()
    try await rig.adapter.start()
    let late = rig.probe.state.withLock { $0.changed }
    await rig.adapter.stop()
    await rig.adapter.stop()
    late?("project-folders")
    await #expect(throws: CancellationError.self) { try await rig.adapter.start() }
    await #expect(throws: CancellationError.self) { _ = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders") }
    let entry = try rig.entry()
    await #expect(throws: CancellationError.self) { try await rig.adapter.stage(entry: entry) }
    #expect(rig.probe.state.withLock { $0.observers } == 1)
    #expect(rig.probe.state.withLock { $0.detaches } == 1)
  }

  @Test func eventAndScopedRetryReachExistingOwnerPorts() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    try await rig.adapter.event("socket-reconnected")
    try await rig.adapter.beforeLocalSession()
    #expect(rig.probe.state.withLock { $0.barriers } == 1)
    #expect(try await rig.adapter.action(.retry(kind: "rules", projectId: Self.project), nil))
    #expect(try await rig.adapter.action(.providerSignIn(provider: "synthetic"), nil) == false)
    #expect(rig.probe.state.withLock { $0.events } == ["socket-reconnected"])
    #expect(rig.probe.state.withLock { $0.actions } == 1)
  }

  @Test func manualKeeperAccessIsSeparateFromToolDefinitions() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let contribution = rig.adapter.attachment
    let manual = try #require(contribution.manual)
    _ = try await manual.contents()
    _ = try await manual.open("synthetic", "kept-version")
    try await manual.useVersion("synthetic", "kept-version")
    let definitions = try await contribution.tools(rig.access)
    #expect(Set(definitions.map(\.id)) == W1.Tools.ids)
    #expect(rig.probe.state.withLock { $0.manual } == ["contents", "open", "use"])
  }

  @Test func toolsRefuseBinArgumentsBeforeReadingAnyOwner() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let definitions = try await rig.adapter.tools(rig.access)
    let list = try #require(definitions.first { $0.id == "cloud.arrival.files.list" })
    await #expect(throws: (any Error).self) {
      _ = try await list.handler(rig.caller, .object([.init("bin", .bool(true))]))
    }
    #expect(rig.probe.state.withLock { $0.toolReads } == 0)
    #expect(rig.probe.state.withLock { $0.manual.isEmpty })
  }

  @Test func toolScopeIsResolvedBeforeReadAndRecheckedAfterApproval() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let definitions = try await rig.adapter.tools(rig.access)
    let list = try #require(definitions.first { $0.id == "cloud.arrival.files.list" })
    let args = NativeRPCValue.object([.init("project", .string(Self.project))])
    _ = try await list.handler(rig.caller, args)
    #expect(rig.probe.state.withLock { $0.toolReads } == 1)
    rig.probe.state.withLock { $0.regrantOnApproval = true }
    await #expect(throws: CancellationError.self) { _ = try await list.handler(rig.caller, args) }
    #expect(rig.probe.state.withLock { $0.toolReads } == 1)
    #expect(rig.probe.state.withLock { $0.manual.isEmpty })
  }

  @Test func abandonmentOnlyRemovesThisAccountsStaging() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    let destination = rig.destination.appendingPathComponent("arrived.txt")
    try Data("keep".utf8).write(to: destination)
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    try await rig.adapter.abandon(entry: entry)
    #expect(try Data(contentsOf: destination) == Data("keep".utf8))
    let staging = rig.context.directory.appendingPathComponent("w1-files")
    #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
  }

  @Test func knownCloudEntrySurvivesLocalHandDeletionWithoutRemovalIntent() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let known = try rig.entry(segments: ["work.txt"])
    let (_, index) = try await verified(rig, entries: [known])
    try await rig.adapter.catalog(index, nil)
    try FileManager.default.removeItem(at: rig.source.appendingPathComponent("work.txt"))
    let current = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(current == [known])
    #expect(current.first?.removed == nil)
  }

  @Test func durableLocalMarkKeepsTheKnownCatalogEntryWithoutReupload() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let known = try rig.entry()
    let (_, index) = try await verified(rig, entries: [known])
    try await rig.adapter.catalog(index, nil)
    rig.probe.state.withLock { $0.disposition = .notOnThisDevice }
    let current = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(current == [known])
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await rig.adapter.read(entry: known, offset: .zero, maximumBytes: 1) }
  }

  @Test func verifiedCatalogReachesOwnerBeforeAndAfterPlacement() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry(bytes: Data())
    let (receiver, index) = try await verified(rig, entries: [entry])
    try await rig.adapter.catalog(index, nil)
    let result = try await receiver.receive(index)
    #expect(result.receipts.count == 1)
    try await rig.adapter.catalog(index, result)
    #expect(rig.probe.state.withLock { $0.catalogResults } == [false, true])
  }

  @Test func incompleteVerifiedCatalogNeverReachesTheWriter() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let (_, index) = try await verified(rig, entries: [], complete: false)
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) { try await rig.adapter.catalog(index, nil) }
    #expect(rig.probe.state.withLock { $0.catalogResults.isEmpty })
  }

  @Test func retainedToolDefinitionCannotRunAfterAccountDetach() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let definitions = try await rig.adapter.tools(rig.access)
    let definition = try #require(definitions.first)
    await rig.adapter.stop()
    await #expect(throws: CancellationError.self) {
      _ = try await definition.handler(rig.caller, .object([.init("project", .string(Self.project))]))
    }
    #expect(rig.probe.state.withLock { $0.toolReads } == 0)
  }

  @Test func alreadyStagedBytesCannotCommitAfterStop() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    await rig.adapter.stop()
    await #expect(throws: CancellationError.self) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.destination.appendingPathComponent("arrived.txt").path))
  }

  @Test(arguments: ["directory", "symlink"])
  func metadataPlacementUsesTheWriterLeaseAndPortableLink(_ type: String) async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let target = try PortablePath(anchor: .project, projectId: Self.project, rootId: Self.rootID, segments: ["target"])
    let entry = try rig.entry(segments: ["node"], bytes: Data(), type: type, linkTarget: type == "symlink" ? target : nil)
    try await rig.adapter.stage(entry: entry)
    _ = try await rig.adapter.verifyAndCommit(entry: entry)
    let url = rig.destination.appendingPathComponent("node")
    if type == "symlink" { #expect(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == "target") }
    else { #expect(try BackendArrivalProjects.Disk.local.node(url).type == .directory) }
  }

  @Test func leaseThatDoesNotExecuteCannotAcknowledgeAWrite() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    let refusing = W1.Owner(lease: { entry, _, _ in
      .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }, retain: { _, _ in }, verify: { _, _ in true })
    let files = W1.Files(subject: Self.subject, scratch: rig.folder.appendingPathComponent("unused"), projection: rig.ports.projection,
      owner: refusing, lifetime: rig.context.lifetime, active: CloudArrivalWriteLifetime())
    await #expect(throws: ArrivalReceiveFailure.ownerVerification) { try await files.stage(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("unused").path))
  }

  @Test func explicitEmptyRootListSuppliesZeroProofWithoutInventingARoot() async throws {
    let rig = try await Rig.make(seed: false, zeroRoots: true)
    defer { rig.clean() }
    let snapshot = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    #expect(snapshot.scanComplete)
    #expect(try await rows(snapshot).isEmpty)
    #expect(rig.probe.state.withLock { $0.versions.isEmpty })
    #expect(rig.probe.state.withLock { $0.captureCalls } == 1)
  }

  @Test func commonProofRejectsAnIncompleteScan() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    try await rig.context.engine.attach(rig.adapter.attachment)
    rig.probe.state.withLock { $0.failScan = true }
    await #expect(throws: ArrivalReceiveFailure.incompleteScan) {
      _ = try await rig.context.engine.inventory(kind: "project-folders", projectId: Self.project)
    }
  }

  @Test func missingMappedDriveIsNeverRecreatedByAFileCommit() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    try FileManager.default.removeItem(at: rig.destination)
    await #expect(throws: (any Error).self) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.destination.path))
  }

  @Test func snapshotStreamStopsYieldingAfterDetach() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let snapshot = try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders")
    await rig.adapter.stop()
    await #expect(throws: CancellationError.self) { _ = try await rows(snapshot) }
  }

  @Test func mappingChangeInsideWriterLeaseRefusesTheOldDestination() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let first = try rig.ports.projection.paths
    let moved = rig.folder.appendingPathComponent("new-mapping")
    let second = try BackendArrivalPaths(anchors: [.init(identity: rig.root.path, localPath: moved.path)],
      inspect: { _ in .ordinary }, entries: { _ in [] })
    let slot = MappingSlot(.init(paths: first, roots: [rig.root]))
    let projection = W1.Projection(resolve: { slot.value.withLock { $0 } }, document: { _, _ in .raw })
    let owner = W1.Owner(lease: { _, _, operation in
      slot.value.withLock { $0 = .init(paths: second, roots: [rig.root]) }
      return try operation()
    }, retain: { _, _ in Issue.record("A changed mapping reached the keeper") }, verify: { _, _ in true })
    let files = W1.Files(subject: Self.subject, scratch: rig.folder.appendingPathComponent("changed-map-staging"), projection: projection,
      owner: owner, lifetime: rig.context.lifetime, active: CloudArrivalWriteLifetime())
    let entry = try rig.entry()
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { try await files.stage(entry: entry) }
    #expect(!FileManager.default.fileExists(atPath: rig.folder.appendingPathComponent("changed-map-staging").path))
    #expect(!FileManager.default.fileExists(atPath: moved.path))
  }

  @Test func placementPreservesTheSourceModificationStamp() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    _ = try await rig.adapter.verifyAndCommit(entry: entry)
    #expect(try BackendArrivalProjects.Disk.local.node(rig.destination.appendingPathComponent("arrived.txt")).modifiedAt == 100)
  }

  @Test func onlyTheAdaptersExactPrivateStagingNamespaceIsExcluded() async throws {
    let rig = try await Rig.make(seed: false)
    defer { rig.clean() }
    try Data("private-stage".utf8).write(to: rig.source.appendingPathComponent(".td-arrival-w1-" + String(repeating: "a", count: 64)))
    try Data("project-owned".utf8).write(to: rig.source.appendingPathComponent(".td-arrival-w1-not-a-hash"))
    let captured = try await rows(try await rig.adapter.snapshot(projectId: Self.project, kind: "project-folders"))
    #expect(captured.count == 1)
    #expect(captured.first?.path?.segments == [".td-arrival-w1-not-a-hash"])
  }

  @Test func recoveryIOFailureCannotFallThroughToAnotherOverwrite() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    let entry = try rig.entry()
    try await rig.adapter.stage(entry: entry)
    try await rig.adapter.write(entry: entry, offset: .zero, bytes: Data("incoming".utf8))
    rig.probe.state.withLock { $0.verify = false }
    await #expect(throws: ArrivalReceiveFailure.ownerVerification) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    let destination = rig.destination.appendingPathComponent("arrived.txt")
    let outside = rig.folder.appendingPathComponent("outside-file")
    try Data("outside-work".utf8).write(to: outside)
    try FileManager.default.removeItem(at: destination)
    try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
    rig.probe.state.withLock { $0.verify = true }
    await #expect(throws: (any Error).self) { _ = try await rig.adapter.verifyAndCommit(entry: entry) }
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path) == outside.path)
    #expect(try Data(contentsOf: outside) == Data("outside-work".utf8))
    #expect(rig.probe.state.withLock { $0.retains } == 1)
  }

  @Test func sourceObservationFailureReachesTheAvailabilityOwner() async throws {
    let rig = try await Rig.make()
    defer { rig.clean() }
    try await rig.adapter.start()
    rig.probe.state.withLock { $0.currentFailure = true }
    let emit = try #require(rig.probe.state.withLock { $0.changed })
    emit("rules")
    await rig.probe.failure.wait()
    #expect(rig.probe.state.withLock { $0.failures } == ["source-events-unavailable"])
    await rig.adapter.stop()
  }

  private func rows(_ snapshot: ArrivalSourceSnapshot) async throws -> [ArrivalEntry] {
    var answer: [ArrivalEntry] = []
    for try await entry in snapshot.entries { answer.append(entry) }
    return answer
  }
  private func reader(_ data: Data) -> ArrivalPlacementProjectionPort.Read {
    { offset, maximum in
      guard offset >= 0, offset < data.count else { return Data() }
      let lower = Int(offset)
      return data.subdata(in: lower..<min(data.count, lower + maximum))
    }
  }

  /// Produces a genuinely verified synthetic index through the frozen codec/receiver boundary.
  private func verified(_ rig: Rig, entries: [ArrivalEntry], complete: Bool = true) async throws
    -> (CloudArrivalReceiver, ArrivalVerifiedIndex) {
    let signing = P256.Signing.PrivateKey()
    let author = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let rootKey = Data(repeating: 3, count: 32)
    let totals = try ArrivalWholeSetProof.records(entries)
    let branches = try W1.kinds.sorted().map { kind in
      ArrivalInventoryLeaf(id: kind, summary: try ArrivalWholeSetProof.records(entries.filter { $0.kind == kind }))
    }
    let inventory = try ArrivalInventory(complete: complete, items: ArrivalCounter(totals.count), bytes: ArrivalCounter(totals.bytes),
      root: ArrivalWholeSetProof.branches(branches).root, kinds: branches.map {
        try .init(kind: $0.id, items: ArrivalCounter($0.summary.count), bytes: ArrivalCounter($0.summary.bytes), root: $0.summary.root)
      })
    let header = try ArrivalIndexHeader(projectId: Self.project, generation: ArrivalCounter(1), parentGenerations: [.zero],
      scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: ArrivalCounter(totals.bytes))
    let lines = [try CloudArrivalWire.encode(header)] + (try entries.sorted {
      [$0.kind, $0.recordId, $0.versionId].lexicographicallyPrecedes([$1.kind, $1.recordId, $1.versionId])
    }.map { try CloudArrivalWire.encode($0) })
    let encoded = lines.reduce(into: Data()) { $0.append($1)
    $0.append(10) }
    let sink = IndexSink()
    let bundle = CloudArrivalBundle(context: .init(subject: Self.subject, projectId: Self.project, kind: "project-folders",
      storageClass: .brain, keyEpoch: 1, createdBy: rig.context.device.deviceId, createdAt: 100, format: CloudArrivalWire.indexFormat))
    let descriptor = try await bundle.sealIndex(rootKey: rootKey,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
        let start = Int(offset)
        return start < encoded.count ? encoded.subdata(in: start..<min(start + maximum, encoded.count)) : Data()
      }, emit: { part, bytes in await sink.put(part.n, bytes) })
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let requestId = UUID().uuidString.lowercased()
    let unsigned = ArrivalPublishIndexRequest(requestId: requestId, scope: "project", projectId: Self.project,
      parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "")
    let signature = try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: unsigned))
    let answer = try ArrivalIndexAnswer(requestId: requestId, generation: ArrivalCounter(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: rig.context.device.deviceId,
      signature: CloudSecretsCrypto.encode(signature.rawRepresentation), publisherSignPublicJwk: author)
    let parts = StoredIndex(descriptorValue: descriptor, author: author, data: await sink.parts)
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts, trust: OfflineTrust(), unlock: SyntheticRoot(), placement: rig.adapter)
    return (receiver, try await receiver.readIndex(answer, projectId: Self.project))
  }
  private actor IndexSink {
    var parts: [Int: Data] = [:]
    func put(_ number: Int, _ data: Data) { parts[number] = data }
  }
  private struct StoredIndex: ArrivalReceivePartPort {
    let descriptorValue: ArrivalDescriptor
    let author: CloudPublicJWK
    let data: [Int: Data]
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard bundleId == descriptorValue.bundleId else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(descriptorValue),
        descriptor: descriptorValue, authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard descriptor == descriptorValue, let data = data[partNumber] else { throw ArrivalFailure.unavailable }
      return data
    }
  }
  private struct OfflineTrust: ArrivalReceiveTrustPort {
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.unavailable }
  }
  private struct SyntheticRoot: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return Data(repeating: 3, count: 32)
    }
  }

  private final class Probe: Sendable {
    struct State: Sendable {
      var current = true
      var currentFailure = false
      var failScan = false
      var failInventory = false
      var switchAtLease = false
      var switchAtCaptureLease = false
      var busy = false
      var verify = true
      var disposition = ArrivalLocalDisposition.required
      var versions: [String: BackendArrivalProjects.Version] = [:]
      var fingerprints: [String: String] = [:]
      var observers = 0
      var detaches = 0
      var resolutions = 0
      var network = 0
      var captureCalls = 0
      var catalogResults: [Bool] = []
      var delegated = 0
      var keys = 0
      var retains = 0
      var kept: [Data] = []
      var changed: (@Sendable (String) -> Void)?
      var events: [String] = []
      var actions = 0
      var barriers = 0
      var failures: [String] = []
      var manual: [String] = []
      var toolReads = 0
      var grant = "grant-1"
      var regrantOnApproval = false
    }
    let state = Mutex(State())
    let failure = FailureSignal()
  }

  private actor FailureSignal {
    private var received = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if received { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func mark() {
      received = true
      for waiter in waiters { waiter.resume() }
      waiters.removeAll()
    }
  }

  private final class MappingSlot: Sendable {
    let value: Mutex<W1.Projection.Mapping>
    init(_ value: W1.Projection.Mapping) { self.value = Mutex(value) }
  }

  private struct Rig: Sendable {
    let folder: URL
    let source: URL
    let destination: URL
    let root: BackendArrivalProjects.Root
    let context: BackendArrivalComposition.AttachmentContext
    let ports: W1.Ports
    let adapter: W1.Adapter
    let probe: Probe

    func clean() { try? FileManager.default.removeItem(at: folder) }
    func entry(segments: [String] = ["arrived.txt"], bytes: Data = Data("incoming".utf8),
      normalized: String? = nil, path: PortablePath? = nil, type: String = "file", linkTarget: PortablePath? = nil) throws -> ArrivalEntry {
      let portable = try path ?? PortablePath(anchor: .project, projectId: ArrivalW1ProjectsTests.project,
        rootId: ArrivalW1ProjectsTests.rootID, segments: segments)
      var payload = NativeRPCValue.object([
        .init("file", try NativeRPCValue.parseJSON(CloudWire.canonical(portable))), .init("type", .string(type)), .init("mode", .number(420))
      ])
      if let linkTarget { payload = payload.setting("linkTarget", try NativeRPCValue.parseJSON(CloudWire.canonical(linkTarget))) }
      return .init(kind: "project-folders", recordId: "synthetic-file", projectId: portable.projectId, rootId: portable.rootId,
        versionId: ArrivalW1ProjectsTests.version, parents: [], originDeviceId: context.device.deviceId,
        modifiedAt: 100, storageClass: .brain, keyEpoch: 1, platforms: [.macos], path: portable,
        payloadType: "td-arrival-file-1", payload: CloudValue(payload), rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), normalizedSha256: normalized, slices: [])
    }
    var caller: BackendMCPCallContext {
      .init(sessionID: "synthetic-session", machineID: "synthetic-machine", projectRoot: destination.path, attended: true,
        allowedTools: W1.Tools.ids, allowedTiers: [.read, .act], cancellation: BackendMCPCancellation())
    }
    var access: BackendDeckToolsAppAccess {
      let probe = probe
      return .init(caller: { _ in .init(kind: .session, sessionID: "synthetic-session") }, knownFolder: { _, _ in throw ArrivalFailure.unavailable },
        session: { _, _ in throw ArrivalFailure.unavailable }, runnableProject: { _, _ in throw ArrivalFailure.unavailable },
        rpc: { _ in throw ArrivalFailure.unavailable }, authorize: { _, _, _, _, _, _ in
          probe.state.withLock { if $0.regrantOnApproval { $0.grant = "grant-2" } }
        }, record: { _, _, _, _ in })
    }

    static func make(enabled: Bool = true, kind: String = "project-folders", seed: Bool = true, zeroRoots: Bool = false) async throws -> Rig {
      let probe = Probe()
      let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("arrival-w1-" + UUID().uuidString.lowercased(), isDirectory: true)
      let source = folder.appendingPathComponent("registered-project", isDirectory: true)
      let destination = folder.appendingPathComponent("mapped-project", isDirectory: true)
      try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
      if seed { try Data("source".utf8).write(to: source.appendingPathComponent(kind == "rules" ? "AGENTS.md" : "work.txt")) }
      let configuration = try CloudAccountConfiguration(baseURL: URL(string: "https://w1.test/v1")!, issuer: "https://issuer.test/auth/v1",
        websiteStartURL: URL(string: "https://w1.test/start")!, storeAuthURL: URL(string: "https://issuer.test/auth/v1")!,
        publishableKey: "synthetic-public", deviceLabel: "Synthetic Mac", appVersion: "synthetic", environment: .fixture)
      let saved = Saved()
      let identity = BackendCloudAccountIdentity(configuration: configuration,
        store: .init(read: { saved.value.withLock { $0 } }, write: { value in saved.value.withLock { $0 = value } }, remove: { saved.value.withLock { $0 = nil } }),
        http: NoHTTP(probe: probe))
      let now = Int64(Date().timeIntervalSince1970)
      let claims = CloudValue(.object([.init("iss", .string(configuration.issuer)), .init("sub", .string(ArrivalW1ProjectsTests.subject)),
        .init("role", .string("authenticated")), .init("aud", .string("authenticated")), .init("iat", .number(Double(now))),
        .init("exp", .number(Double(now + 3600))), .init("session_id", .string("99999999-9999-4999-8999-999999999999"))]))
      let token = "fixture." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".fixture"
      let session = CloudAuthSession(accessToken: token, refreshToken: "synthetic-refresh", expiresAt: (now + 3600) * 1000,
        user: .init(id: ArrivalW1ProjectsTests.subject, displayName: "Synthetic"), capabilities: .closed)
      try await identity.install(session)
      let device = try await identity.deviceRegistration()
      let subject = CloudSubject(issuer: configuration.issuer, sub: ArrivalW1ProjectsTests.subject)
      let capabilities = ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
        enabled: enabled, storageEntitled: true, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try .init(1_000_000), maxParts: 10, transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2,
        controlBodyBytes: 32_768, storageLimitBytes: try .init(10_000_000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      let endpoint = try CloudSyncEndpoint(base: configuration.baseURL, environment: .test, objectHosts: ["w1.test"])
      let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: NoHTTP(probe: probe))
      let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId, read: { nil }, write: { _ in })
      let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
        sessionId: "99999999-9999-4999-8999-999999999999", capabilities: capabilities, transport: transport,
        brain: { _ in Data(repeating: 3, count: 32) }, local: local, approved: { true })
      let records = BackendArrivalComposition.Records(resolve: { _, _ in [] }, current: { probe.state.withLock { $0.current } },
        keyEpoch: { 1 }, disposition: { _ in .required })
      let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: folder.appendingPathComponent("account"),
        transport: transport, unlock: unlock, records: records)
      let lifetime = CloudArrivalWriteLifetime()
      let context = BackendArrivalComposition.AttachmentContext(subject: subject.sub, device: device, directory: folder.appendingPathComponent("account"),
        capabilities: capabilities, transport: transport, engine: engine, lifetime: lifetime, current: {
        try probe.state.withLock {
          if $0.currentFailure { throw ArrivalFailure.unavailable }
          return $0.current
        }
      })
      let path = try PortablePath(anchor: .project, projectId: ArrivalW1ProjectsTests.project, rootId: ArrivalW1ProjectsTests.rootID)
      let root = try BackendArrivalProjects.Root(sourceId: "synthetic-registered-root", local: source, path: path, kind: kind)
      // A disk stand-in keeps Foundation's local /var alias spelling out of source ownership facts.
      let disk = BackendArrivalProjects.Disk(node: { try BackendArrivalProjects.Disk.local.node($0.resolvingSymlinksInPath()) },
        children: { url in
          guard !probe.state.withLock({ $0.failScan }) else { throw ArrivalFailure.unavailable }
          return try FileManager.default.contentsOfDirectory(atPath: url.path)
        }, hash: { try BackendArrivalProjects.Disk.local.hash($0.resolvingSymlinksInPath()) },
        link: BackendArrivalProjects.Disk.local.link, verifyRoot: { _ in })
      let scan = BackendArrivalProjects.Ports(disk: disk, ownership: { path, _ in
        if path.segments.first == "code" { return .code }
        return BackendArrivalProjects.knownSecret(path.segments) ? .key : .content
      }, protect: { candidate in
        .init(storageClass: candidate.kind == "keys" ? .secrets : .brain, content: .file(candidate.local.resolvingSymlinksInPath()))
      }, version: { record, fingerprint, stamp in
        probe.state.withLock { state in
          if state.fingerprints[record] == fingerprint, let version = state.versions[record] { return version }
          let version = BackendArrivalProjects.Version(id: UUID().uuidString.lowercased(), parents: state.versions[record].map { [$0.id] } ?? [],
            deviceId: device.deviceId, modifiedAt: stamp)
          state.fingerprints[record] = fingerprint
          state.versions[record] = version
          return version
        }
      }, portableLink: { _, _ in throw ArrivalPathFailure.invalidPath }, disposition: { _ in probe.state.withLock { $0.disposition } })
      let paths = try BackendArrivalPaths(anchors: [.init(identity: path, localPath: destination.path),
        .init(identity: PortablePath(anchor: .home), localPath: folder.path)], inspect: { _ in .ordinary }, entries: { _ in [] })
      let projection = W1.Projection(paths: paths, roots: [root], document: { _, _ in .raw })
      let owner = W1.Owner(lease: { _, _, operation in
        if probe.state.withLock({ $0.switchAtLease }) { lifetime.invalidate() }
        guard !probe.state.withLock({ $0.busy }) else { throw ArrivalReceiveFailure.ownerBusy }
        return try operation()
      }, retain: { _, url in
        probe.state.withLock { state in
          state.retains += 1
          if let data = try? Data(contentsOf: url) { state.kept.append(data) }
        }
      }, verify: { _, _ in probe.state.withLock { $0.verify } })
      let tools = W1.Tools.Ports(subject: subject.sub, scope: { _, _ in .init(account: subject.sub, grantRevision: probe.state.withLock { $0.grant },
        projects: [ArrivalW1ProjectsTests.project], accountWide: false) }, rows: { _, kind in
          probe.state.withLock { $0.toolReads += 1 }
          return [.init(projectId: ArrivalW1ProjectsTests.project, kind: kind ?? "project-folders", name: "Synthetic file", state: "waiting")]
        }, retry: { _, _, _ in probe.state.withLock { $0.actions += 1 } })
      let inventory = try W1.Inventory(roots: zeroRoots ? [] : [root], coverage: [.init(projectId: ArrivalW1ProjectsTests.project, kind: kind)], projects: [ArrivalW1ProjectsTests.project])
      let ports = W1.Ports(inventory: {
        guard !probe.state.withLock({ $0.failInventory }) else { throw ArrivalFailure.unavailable }
        return inventory
      }, scan: scan, captureLease: { _, operation in
        if probe.state.withLock({ $0.switchAtCaptureLease }) { lifetime.invalidate() }
        try operation()
      }, projection: projection, owner: owner, disposition: { _ in probe.state.withLock { $0.disposition } },
        captured: { _, results in probe.state.withLock { state in
          state.captureCalls += 1
          state.delegated = results.reduce(0) { $0 + $1.delegated.count }
          state.keys = results.flatMap(\.files).filter { $0.entry.kind == "keys" }.count
        } }, catalog: { _, result in probe.state.withLock { $0.catalogResults.append(result != nil) } }, observe: { changed in
          probe.state.withLock { $0.observers += 1
          $0.changed = changed }
          return { probe.state.withLock { $0.detaches += 1
          $0.changed = nil } }
        }, event: { type in probe.state.withLock { $0.events.append(type) } },
        beforeLocalSession: { probe.state.withLock { $0.barriers += 1 } },
        sourceFailure: { code in
          probe.state.withLock { $0.failures.append(code) }
          await probe.failure.mark()
        }, manual: .init(
          contents: { probe.state.withLock { $0.manual.append("contents") }
          return [] },
          open: { _, _ in probe.state.withLock { $0.manual.append("open") }
          return Data("kept".utf8) },
          useVersion: { _, _ in probe.state.withLock { $0.manual.append("use") } }),
        tools: { access in try W1.Tools.definitions(access: access, ports: tools) },
        action: { _, _ in probe.state.withLock { $0.actions += 1 }
        return true })
      return Rig(folder: folder, source: source, destination: destination, root: root, context: context,
        ports: ports, adapter: W1.Adapter(context: context, ports: ports), probe: probe)
    }
  }

  private final class Saved: Sendable { let value = Mutex<String?>(nil) }

  private struct NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    let probe: Probe
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      probe.state.withLock { $0.network += 1 }
      throw ArrivalFailure.unavailable
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      probe.state.withLock { $0.network += 1 }
      throw ArrivalFailure.unavailable
    }
  }
}
