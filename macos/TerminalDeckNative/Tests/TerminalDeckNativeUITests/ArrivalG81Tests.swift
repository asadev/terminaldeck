import Foundation
import CryptoKit
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Write-only checks for the native assembly. All accounts, revisions, stores and bytes are scratch.
final class ArrivalG81Tests: XCTestCase, @unchecked Sendable {
  func testAdmissionRequiresAllThreeFactsBeforeAnyOwnerIsUsed() throws {
    // Eight expanded cases cover enabled/off, paid/free and present/absent owners.
    for enabled in [false, true] {
      for entitled in [false, true] {
        for present in [false, true] {
          if enabled && entitled && present {
            XCTAssertNoThrow(try NativeArrivalB6Chats.admission(enabled: enabled, entitled: entitled, ownersAvailable: present))
          } else {
            XCTAssertThrowsError(try NativeArrivalB6Chats.admission(enabled: enabled, entitled: entitled, ownersAvailable: present))
          }
        }
      }
    }
  }

  func testSameSubjectWithAnotherAccountLifetimeIsRefused() throws {
    let account = CloudArrivalWriteLifetime()
    let authority = G81Fixture.authority(account)
    XCTAssertNoThrow(try NativeArrivalB6Chats.validate(authority, subject: G81Fixture.subject, lifetime: account))
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(authority, subject: G81Fixture.subject, lifetime: .init()))
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(authority, subject: "foreign", lifetime: account))
  }

  func testCompleteZeroIsDifferentFromMissingProviderHome() throws {
    try NativeArrivalB6Chats.validate(.init(sources: [], complete: true))
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(.init(sources: [], complete: false)))
  }

  func testAppZeroRequiresEveryRegisteredSourceIncludingKnowledge() throws {
    let ids: Set<String> = ["app", "hoot", "knowledge", "provider-knowledge", "flow"]
    try NativeArrivalB6Chats.validate(.init(sources: [], enumerated: ids, complete: true), sourceIds: ids)
    for missing in ids { // Five expanded incomplete partitions, never complete empty.
      XCTAssertThrowsError(try NativeArrivalB6Chats.validate(
        .init(sources: [], enumerated: ids.subtracting([missing]), complete: true), sourceIds: ids))
    }
  }

  func testFailedAppPartitionWithAnOtherwiseCompleteListIsNotZero() throws {
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(
      .init(sources: [], enumerated: ["app"], complete: false), sourceIds: ["app"]))
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(
      .init(sources: [], enumerated: [], complete: true), sourceIds: []))
  }

  func testBundleConstructionDoesNotReadInventoriesRowsOrManualBin() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let calls = G81Calls()
    _ = try await fixture.bundle(calls: calls)
    let seen = await calls.values
    XCTAssertTrue(seen.isEmpty)
  }

  func testBundleCapturesProviderAndAllSixAppOwnersWithOriginalBytes() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let bundle = try await fixture.bundle()
    let provider = try await BackendArrivalChats.capture(previous: [], by: G81Fixture.device,
      keyEpoch: 1, ports: bundle.chatsCapture)
    let app = try await BackendArrivalAppChats.capture(previous: [], by: G81Fixture.device,
      keyEpoch: 1, ports: bundle.appCapture)
    XCTAssertTrue(provider.complete)
    XCTAssertTrue(app.complete)
    XCTAssertEqual(provider.records.count, 1)
    XCTAssertEqual(Set(app.records.map { $0.owner.rawValue }), Set(G81Fixture.owners.map(\.rawValue)))
    XCTAssertEqual(Set(app.records.map(\.versionId)), [G81Fixture.version])
    XCTAssertTrue(app.records.allSatisfy { $0.originDeviceId == G81Fixture.device && $0.modifiedAt == 17 })
    XCTAssertEqual(provider.records.first?.rawSha256, CloudSyncBytes.hash(fixture.providerBytes))
    XCTAssertEqual(provider.records.first?.versionId, G81Fixture.version)
  }

  func testAssemblyUsesRetainedProviderArchiveAndRealHootRawHandles() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let source = try await fixture.providerSource()
    let hash = CloudSyncBytes.hash(Data(G81Fixture.subject.utf8))
    let account = fixture.root.appendingPathComponent("cloud/" + hash)
    let content = G81Content()
    let archive = try BackendCloudConversationArchive(directory: account.appendingPathComponent("archive"), content: content, subjectHash: hash)
    let chunks = try BackendCloudConversationChunks(directory: account.appendingPathComponent("chunks"), content: content, subjectHash: hash)
    let reconciler = try BackendCloudConversationReconciler(directory: account.appendingPathComponent("reconciler"), subjectHash: hash)
    let export = try CloudConversationExport(roots: [source.file.root], chunks: chunks, journal: reconciler,
      deviceID: G81Fixture.device, cut: .init(snapshotId: G81Fixture.version, at: 17, watermarks: [:]), chunkBytes: 2)
    var operations: [CloudOperation] = []
    var files: [CloudLocalBlob] = []
    while let page = try await export.next() { operations += page.operations; files += page.files }
    let staged = try await archive.prepare(operations, files: files)
    _ = try await archive.apply(operations, staged: staged, authority: G81Fixture.authority())
    let manifest = try XCTUnwrap(operations.first { $0.payload.raw["kind"].string == "file" })
    let pinned = try await archive.arrivalRawMaterial(manifestID: manifest.opId)
    let retained = try BackendArrivalChats.Source(recordId: source.recordId, homeId: source.homeId, file: source.file,
      conversationId: source.conversationId, workingDirectory: source.workingDirectory, format: source.format,
      layout: source.layout, original: pinned.arrivalOriginal(keyEpoch: 1))
    let hootBytes = try NativeRPCValue.object([.init("version", .number(1)), .init("conversationId", .string("retained-hoot")),
      .init("provider", .string("claude")), .init("events", .array([])), .init("queuedMessages", .array([]))]).encodedJSON()
    let hootFile = try fixture.write(hootBytes, "project/hoot/chat.json")
    let hoot = try BackendHootChatStore(file: hootFile, retainAllHistory: true)
    let rawHoot = try await hoot.arrivalRawMaterial()
    let hootIdentity = try BackendArrivalAppChats.Identity(recordId: "record-hoot", conversationId: rawHoot.conversationID,
      kind: .hoot, file: fixture.paths().export(hootFile.path), projectId: "registered", rootId: "main")
    let hootSource = try BackendArrivalAppChats.Source(owner: .hoot, sourceId: "hoot", relative: "hoot/chat.json",
      identity: hootIdentity, length: rawHoot.raw.length, modifiedAt: 17, original: fixture.original(hootBytes), open: { rawHoot.raw })
    let appSources = try fixture.appSources().filter { $0.owner != .hoot } + [hootSource]
    let app = BackendArrivalAppChats.Inventory(sources: appSources, enumerated: Set(G81Fixture.owners.map(G81Fixture.sourceId)), complete: true)
    let bundle = try await fixture.bundle(provider: .init(sources: [retained], complete: true), pinned: pinned.raw, app: app)
    let providerResult = try await BackendArrivalChats.capture(previous: [], by: G81Fixture.device, keyEpoch: 1, ports: bundle.chatsCapture)
    let appResult = try await BackendArrivalAppChats.capture(previous: [], by: G81Fixture.device, keyEpoch: 1, ports: bundle.appCapture)
    XCTAssertEqual(providerResult.records.first?.original?.archiveOperation, manifest)
    XCTAssertEqual(appResult.records.first { $0.owner == .hoot }?.rawSha256, CloudSyncBytes.hash(hootBytes))
    XCTAssertEqual(try rawHoot.raw.read(0, hootBytes.count), hootBytes)
    try Data("new live bytes".utf8).write(to: source.file.root.directory.appendingPathComponent(source.file.relativePath), options: .atomic)
    XCTAssertEqual(try pinned.raw.read(0, fixture.providerBytes.count), fixture.providerBytes)
  }

  func testDuplicateProviderRecordCannotReplaceAnotherRawOriginal() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let source = try await fixture.providerSource()
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(.init(sources: [source, source], complete: true)))
  }

  func testProviderWithoutAnOriginalFailsBeforeSealing() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let source = try await fixture.providerSource(original: false)
    let calls = G81Calls()
    let bundle = try await fixture.bundle(provider: .init(sources: [source], complete: true), calls: calls)
    do { _ = try await bundle.chatsCapture.inventory(); XCTFail("Missing provenance cannot become a new revision") }
    catch let error as BackendArrivalB6Unavailable { XCTAssertEqual(error, .originalRevision) }
    let values = await calls.values
    XCTAssertFalse(values.contains("store-provider"))
  }

  func testWrongLengthOriginalIsRefused() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let source = try await fixture.providerSource(lengthDelta: 1)
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(.init(sources: [source], complete: true)))
  }

  func testUnregisteredAppSourceCannotEnterACompleteCut() throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let source = try fixture.appSources().first
    let item = try XCTUnwrap(source)
    XCTAssertThrowsError(try NativeArrivalB6Chats.validate(
      .init(sources: [item], enumerated: ["another"], complete: true), sourceIds: ["another"]))
  }

  func testAStoreReceiptWithTheWrongHashCannotAcknowledgeCapture() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let calls = G81Calls()
    let bundle = try await fixture.bundle(calls: calls, wrongReceipt: true)
    let inventory = try await bundle.chatsCapture.inventory()
    let source = try XCTUnwrap(inventory.sources.first)
    let original = try XCTUnwrap(source.original)
    let raw = try bundle.chatsCapture.open(source)
    defer { raw.close() }
    do {
      _ = try await bundle.chatsCapture.store(source, original.versionId, raw, 0,
        fixture.providerBytes.count, CloudSyncBytes.hash(fixture.providerBytes))
      XCTFail("A different range receipt is not accepted")
    } catch let error as BackendArrivalChats.Failure { XCTAssertEqual(error, .ownerVerification) }
    let result = try await BackendArrivalChats.capture(previous: [], by: G81Fixture.device,
      keyEpoch: 1, ports: bundle.chatsCapture)
    XCTAssertFalse(result.complete)
    XCTAssertTrue(result.records.isEmpty)
    XCTAssertEqual(result.waiting, ["provider-original"])
    let observed = await calls.values
    XCTAssertEqual(observed.filter { $0 == "store-provider" }.count, 2)
  }

  func testAccountAndAttachmentRevocationEachBlockTheActualSettingsCommit() async throws {
    // Two expanded cases at the real scratch settings actor, not just an asynchronous precheck.
    for accountStops in [false, true] {
      let fixture = try G81Fixture()
      defer { fixture.remove() }
      let settings = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: fixture.root, writable: true))
      let before = G81Fixture.agent()
      try await settings.save(before)
      let lifetime = CloudArrivalWriteLifetime(), authority = G81Fixture.authority(lifetime)
      var after = before
      after.offset = 900
      if accountStops { lifetime.invalidate() } else { authority.stop() }
      do {
        try await settings.arrivalCompareAndSave(after, expecting: before, authority: authority)
        XCTFail("A retired writer committed")
      } catch is CancellationError {}
      let saved = try await settings.arrivalReadBack(before.id)
      XCTAssertEqual(saved, before)
    }
  }

  func testRevokedBundleDoesNotEnumerateAnOwner() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let authority = G81Fixture.authority(), calls = G81Calls()
    let bundle = try await fixture.bundle(authority: authority, calls: calls)
    authority.stop()
    do { _ = try await bundle.appCapture.inventory(); XCTFail("Retired") } catch is CancellationError {}
    do { _ = try await bundle.sessionRows(); XCTFail("Retired") } catch is CancellationError {}
    let values = await calls.values
    XCTAssertTrue(values.isEmpty)
  }

  func testOwnerInventoryChangedDuringPinningCannotFallThroughToW1() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let before = try await fixture.providerInventory(), app = try fixture.appInventory()
    try NativeArrivalB6Chats.requireUnchanged(before, before, app, app, sourceIds: app.enumerated)
    try fixture.providerBytes.write(to: fixture.root.appendingPathComponent("project/provider/archive.bin"), options: .atomic)
    let after = try await fixture.providerInventory()
    XCTAssertThrowsError(try NativeArrivalB6Chats.requireUnchanged(before, after, app, app, sourceIds: app.enumerated))
  }

  func testKnownRawFilesAreDelegatedAndUnknownProjectFilesRefuse() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let provider = try await fixture.providerInventory()
    let app = try fixture.appInventory()
    let ordinary = try fixture.write(Data("project log".utf8), "project/logs/work.log")
    let cut = try NativeArrivalB6OwnershipCut(paths: fixture.paths(), provider: provider, app: app, lifetime: .init())
    let path = try fixture.paths().export(ordinary.path)
    XCTAssertThrowsError(try cut.owns(path, node: BackendArrivalProjects.Disk.local.node(ordinary)))
    for source in app.sources {
      let file = try fixture.local(source.identity.file)
      XCTAssertTrue(try cut.owns(source.identity.file, node: BackendArrivalProjects.Disk.local.node(file)))
    }
  }

  func testUnfilteredOwnershipKeepsWithheldChatsOutOfOrdinaryFiles() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let paths = try fixture.paths()
    let chat = try fixture.write(Data("withheld app media".utf8), "project/hoot/media/kept.bin")
    let ordinary = try fixture.write(Data("ordinary".utf8), "project/notes.md")
    // A required empty root is proved by enumeration; optional roots use the owner's existing
    // parent rule. No capture/original/disposition callback is involved in the ownership cut.
    try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("session-chats"), withIntermediateDirectories: true)
    let hoot = fixture.root.appendingPathComponent("project/hoot")
    let providerKnowledge = BackendArrivalAppChats.Root(owner: .providerKnowledge,
      source: .init(sourceId: "provider-knowledge", root: fixture.root.appendingPathComponent("project/providerKnowledge"),
        include: ["**"], projection: .createOnly(transform: nil)), identify: { relative in
          let file = try paths.export(fixture.root.appendingPathComponent("project/providerKnowledge/" + relative).path)
          return .init(recordId: "provider-knowledge", conversationId: "knowledge", kind: .attachment,
            file: file, projectId: file.projectId, rootId: file.rootId)
        })
    let roots = try BackendCloudBrainAppChats.arrivalRoots(dataRoot: fixture.root, hootRoot: hoot,
      projects: [], providerKnowledge: [providerKnowledge], resolveProject: { _, _ in nil },
      identify: { _, source, relative in
        guard source == "hoot-chat" else { throw ArrivalFailure.unavailable }
        let file = try paths.export(hoot.appendingPathComponent(relative).path)
        return .init(recordId: CloudSyncBytes.hash(Data(relative.utf8)), conversationId: "withheld",
          kind: .attachment, file: file, projectId: file.projectId, rootId: file.rootId)
      })
    let source = try await fixture.providerSource()
    let scope = CloudArrivalWriteLifetime()
    let cut = try await NativeArrivalB6OwnershipCut.unfiltered(paths: paths,
      provider: [source.file.root], app: roots, containers: [], lifetime: .init(), check: { try scope.check() })
    for file in [chat, fixture.root.appendingPathComponent("project/provider/archive.bin"),
      fixture.root.appendingPathComponent("project/providerKnowledge/original.bin")] {
      XCTAssertTrue(try cut.owns(paths.export(file.path), node: BackendArrivalProjects.Disk.local.node(file)))
    }
    XCTAssertFalse(try cut.owns(paths.export(ordinary.path), node: BackendArrivalProjects.Disk.local.node(ordinary)))
    // A file created after the walk still belongs to the declared chat owner.
    let late = try fixture.write(Data("late withheld media".utf8), "project/hoot/media/late.bin")
    XCTAssertTrue(try cut.owns(paths.export(late.path), node: BackendArrivalProjects.Disk.local.node(late)))
    scope.invalidate()
    XCTAssertThrowsError(try cut.owns(paths.export(ordinary.path), node: BackendArrivalProjects.Disk.local.node(ordinary)))
    let missing = CloudConversationRoot(sourceID: "missing", profileID: "inactive", provider: .codex,
      directory: fixture.root.appendingPathComponent("absent"), relativePrefix: "sessions")
    do {
      _ = try await NativeArrivalB6OwnershipCut.unfiltered(paths: paths, provider: [missing], app: roots,
        containers: [], lifetime: .init(), check: {})
      XCTFail("An absent source cannot authorize ordinary files")
    } catch let error as ArrivalPathFailure { XCTAssertEqual(error, .unsafeParent) }
    let hash = CloudSyncBytes.hash(Data(G81Fixture.subject.utf8))
    let archive = try BackendCloudConversationArchive(directory: fixture.root.appendingPathComponent("cloud/" + hash + "/archive"),
      content: G81Content(), subjectHash: hash)
    do {
      _ = try await archive.arrivalOwnershipRoots(authority: G81Fixture.authority())
      XCTFail("An unbound production owner cannot supply complete empty ownership")
    } catch let error as BackendCloudConversationArchive.ArrivalFailure { XCTAssertEqual(error, .unavailable) }
  }

  func testNewProjectFileAfterTheCutRefusesInsteadOfGuessingOwnership() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let cut = try await NativeArrivalB6OwnershipCut(paths: fixture.paths(), provider: fixture.providerInventory(),
      app: fixture.appInventory(), lifetime: .init())
    let file = try fixture.write(Data("new".utf8), "project/new.bin")
    let path = try fixture.paths().export(file.path)
    XCTAssertThrowsError(try cut.owns(path, node: BackendArrivalProjects.Disk.local.node(file)))
  }

  func testAtomicRawFileReplacementInvalidatesOwnershipEvenWithEqualBytes() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let cut = try await NativeArrivalB6OwnershipCut(paths: fixture.paths(), provider: fixture.providerInventory(),
      app: fixture.appInventory(), lifetime: .init())
    let file = fixture.root.appendingPathComponent("project/provider/archive.bin")
    let path = try fixture.paths().export(file.path)
    try fixture.providerBytes.write(to: file, options: .atomic)
    XCTAssertThrowsError(try cut.owns(path, node: BackendArrivalProjects.Disk.local.node(file)))
  }

  func testOrdinaryProjectSymlinkIsNotFollowedOrReclassifiedAsAChat() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let link = fixture.root.appendingPathComponent("project/linked")
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "provider")
    let cut = try await NativeArrivalB6OwnershipCut(paths: fixture.paths(), provider: fixture.providerInventory(),
      app: fixture.appInventory(), lifetime: .init())
    XCTAssertFalse(try cut.owns(fixture.paths().export(link.path), node: BackendArrivalProjects.Disk.local.node(link)))
  }

  func testCancelledAccountInvalidatesAnAlreadyReturnedOwnershipClassifier() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let account = CloudArrivalWriteLifetime()
    let cut = try await NativeArrivalB6OwnershipCut(paths: fixture.paths(), provider: fixture.providerInventory(),
      app: fixture.appInventory(), lifetime: account)
    account.invalidate()
    let file = fixture.root.appendingPathComponent("project/provider/archive.bin")
    XCTAssertThrowsError(try cut.owns(fixture.paths().export(file.path), node: BackendArrivalProjects.Disk.local.node(file)))
  }

  func testAuthoritativeLedgerAliasKeepsOneRowAndItsNameAcrossRestart() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let saved = NativeRPCValue.object([.init("id", .string("stable-chat")), .init("tabKey", .string("stable-chat")),
      .init("title", .string("My retained chat")), .init("chat", .bool(true)), .init("provider", .string("codex"))])
    let file = fixture.root.appendingPathComponent("session-state.json")
    let state = try NativeStateStore(file: file, ownership: .exclusive)
    let ledger = try await BackendNativeLedger.activate(store: state)
    try await state.ledgerNote("local-process", saved: saved)
    let first = try await ledger.arrivalSessionSnapshot()
    await state.close()
    let reopened = try NativeStateStore(file: file, ownership: .exclusive)
    let secondLedger = try await BackendNativeLedger.activate(store: reopened)
    let second = try await secondLedger.arrivalSessionSnapshot()
    let remote = BackendArrivalAppChats.SessionRow(id: "stable-chat", name: "Remote name", type: .chat)
    let rows = try BackendArrivalB6SessionRows.project(saved: second, live: [], archived: [], cloud: [remote], names: [:])
    XCTAssertEqual(first, second)
    XCTAssertEqual(rows.rows.count, 1)
    XCTAssertEqual(rows.rows.first?.name, "My retained chat")
    await reopened.close()
  }

  func testObservationReceivesTargetedNativeEventsAndDoesNotReadBin() async throws {
    let registry = NativeChannelRegistry()
    let observer = try await NativeArrivalB6Chats.observation(registry: registry, authority: G81Fixture.authority())
    var iterator = observer.events.makeAsyncIterator()
    try await registry.publish(BackendSessionChats.event, arguments: [], ownerID: BackendCompositionRoot.appOwnerID)
    var kinds = Set<String>()
    for _ in 0..<3 {
      if case .sourceChanged(let kind) = await iterator.next() { kinds.insert(kind) }
    }
    XCTAssertEqual(kinds, ["chats", "app-chats", "memory"])
    XCTAssertTrue(NativeArrivalB6Chats.changedKinds("cloud:bin:changed").isEmpty)
    await observer.cancel()
  }

  func testDetachRemovesOnlyItsOwnSubscriptionAndFinishesItsStream() async throws {
    let registry = NativeChannelRegistry()
    let first = try await NativeArrivalB6Chats.observation(registry: registry, authority: G81Fixture.authority())
    let second = try await NativeArrivalB6Chats.observation(registry: registry, authority: G81Fixture.authority())
    await first.cancel()
    var stopped = first.events.makeAsyncIterator()
    let ended = await stopped.next()
    XCTAssertNil(ended)
    try await registry.publish("memory:changed", arguments: [], ownerID: BackendCompositionRoot.appOwnerID)
    var active = second.events.makeAsyncIterator()
    var kinds = Set<String>()
    for _ in 0..<3 {
      if case .sourceChanged(let kind) = await active.next() { kinds.insert(kind) }
    }
    XCTAssertEqual(kinds, ["chats", "app-chats", "memory"])
    await first.cancel()
    await second.cancel()
  }

  func testRevocationDuringObservationAcquisitionCancelsTheNewToken() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let authority = G81Fixture.authority(), calls = G81Calls()
    let bundle = try await fixture.bundle(authority: authority, calls: calls, revokeOnObserve: true)
    do { _ = try await bundle.observe(); XCTFail("Retired during subscribe") } catch is CancellationError {}
    let values = await calls.values
    XCTAssertEqual(values.filter { $0 == "cancel" }.count, 1)
  }

  func testWhatsAppCannotMoveWithoutTheRealTransactionCallback() throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let engine = fixture.reader()
    XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: engine, authority: G81Fixture.authority(),
      cloud: "stable-chat", local: "arrived", name: "Name"))
  }

  func testMoveWitnessBindsReaderAccountCloudAliasLocalAliasAndName() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let reader = fixture.reader(), other = fixture.reader(), authority = G81Fixture.authority()
    let scope = NativeArrivalB6MoveScope.Move(reader: reader, authority: authority, cloud: "stable", local: "local", name: "Kept")
    try NativeArrivalB6MoveScope.$current.withValue(scope) {
      XCTAssertNoThrow(try NativeArrivalB6MoveScope.require(reader: reader, authority: authority, cloud: "stable", local: "local", name: "Kept"))
      XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: other, authority: authority, cloud: "stable", local: "local", name: "Kept"))
      XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: reader, authority: G81Fixture.authority(), cloud: "stable", local: "local", name: "Kept"))
      XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: reader, authority: authority, cloud: "wrong", local: "local", name: "Kept"))
      XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: reader, authority: authority, cloud: "stable", local: "wrong", name: "Kept"))
      XCTAssertThrowsError(try NativeArrivalB6MoveScope.require(reader: reader, authority: authority, cloud: "stable", local: "local", name: "Changed"))
    }
  }

  func testReadingWhatsAppOriginalPreservesSendingOffsetCreatorAndKeys() async throws {
    let fixture = try G81Fixture()
    defer { fixture.remove() }
    let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: fixture.root, writable: true))
    let original = G81Fixture.agent()
    try await store.save(original)
    let ports = NativeArrivalB6Chats.whatsapp(reader: fixture.reader(settings: store), settings: store,
      authority: G81Fixture.authority())
    let merged = try await ports.merge(original, 17)
    let reopened = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: fixture.root, writable: true))
    let read = try await reopened.arrivalReadBack(original.id)
    XCTAssertEqual(merged, original)
    XCTAssertEqual(read, original)
  }
}

private actor G81Calls {
  var values: [String] = []
  func note(_ value: String) { values.append(value) }
}

private struct G81Fixture: Sendable {
  static let subject = "g81-scratch-account"
  static let device = "81000000-0000-4000-8000-000000000001"
  static let version = "81000000-0000-4000-8000-000000000002"
  static let bundleID = "81000000-0000-4000-8000-000000000003"
  static let owners: [BackendArrivalAppChats.Owner] = [.app, .hoot, .hootKnowledge, .flow, .knowledge, .providerKnowledge]
  static func sourceId(_ owner: BackendArrivalAppChats.Owner) -> String { owner.rawValue.lowercased() }
  let root: URL
  let providerBytes = Data([0, 1, 2, 10, 255])
  init() throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g81-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
    _ = try write(providerBytes, "project/provider/archive.bin")
    for owner in Self.owners { _ = try write(Data("raw original \(owner.rawValue)".utf8), "project/\(owner.rawValue)/original.bin") }
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  @discardableResult func write(_ bytes: Data, _ relative: String) throws -> URL {
    let file = root.appendingPathComponent(relative)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file)
    return file
  }
  func paths() throws -> BackendArrivalPaths {
    try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path),
      .init(identity: PortablePath(anchor: .project, projectId: "registered", rootId: "main"), localPath: root.appendingPathComponent("project").path)],
      inspect: { _ in .missing }, entries: { _ in [] })
  }
  func local(_ path: PortablePath) throws -> URL { URL(fileURLWithPath: try paths().project(path)) }
  static func authority(_ lifetime: CloudArrivalWriteLifetime = .init()) -> BackendArrivalW4AI.Authority {
    .init(subject: subject, deviceId: device, lifetime: lifetime, check: {})
  }
  func original(_ bytes: Data, lengthDelta: Int64 = 0) throws -> BackendArrivalChats.Original {
    try .init(versionId: Self.version, parents: [], originDeviceId: Self.device, modifiedAt: 17,
      keyEpoch: 1, rawSha256: CloudSyncBytes.hash(bytes), byteLength: Int64(bytes.count) + lengthDelta)
  }
  func providerSource(original include: Bool = true, lengthDelta: Int64 = 0) async throws -> BackendArrivalChats.Source {
    let enumeration = try CloudConversationEnumerator(roots: [.init(sourceID: "retained-home", profileID: "inactive-profile",
      provider: .codex, directory: root.appendingPathComponent("project/provider"), relativePrefix: "sessions")])
    let file = try await enumeration.next()
    return try .init(recordId: "provider-original", homeId: "account-login", file: XCTUnwrap(file),
      conversationId: "retained-conversation", workingDirectory: PortablePath(anchor: .project, projectId: "registered", rootId: "main"),
      format: .opaque, layout: "sessions/archive.bin", original: include ? original(providerBytes, lengthDelta: lengthDelta) : nil)
  }
  func providerInventory() async throws -> BackendArrivalChats.Inventory {
    .init(sources: [try await providerSource()], complete: true)
  }
  func appSources() throws -> [BackendArrivalAppChats.Source] {
    try Self.owners.map { owner in
      let relative = owner.rawValue + "/original.bin"
      let bytes = Data("raw original \(owner.rawValue)".utf8)
      let path = try PortablePath(anchor: .project, projectId: "registered", rootId: "main", segments: [owner.rawValue, "original.bin"])
      let identity = BackendArrivalAppChats.Identity(recordId: "record-" + owner.rawValue,
        conversationId: "conversation-" + owner.rawValue, kind: .attachment, file: path, projectId: "registered", rootId: "main")
      return try .init(owner: owner, sourceId: Self.sourceId(owner), relative: relative, identity: identity,
        length: Int64(bytes.count), modifiedAt: 17, original: original(bytes), open: {
          try BackendArrivalAppChats.openRaw(root: root.appendingPathComponent("project"), relative: relative)
        })
    }
  }
  func appInventory() throws -> BackendArrivalAppChats.Inventory {
    try .init(sources: appSources(), enumerated: Set(Self.owners.map(Self.sourceId)), complete: true)
  }
  func bundle(provider supplied: BackendArrivalChats.Inventory? = nil, authority: BackendArrivalW4AI.Authority = G81Fixture.authority(),
    calls: G81Calls = .init(), wrongReceipt: Bool = false, revokeOnObserve: Bool = false,
    pinned: BackendArrivalChats.Raw? = nil, app suppliedApp: BackendArrivalAppChats.Inventory? = nil) async throws -> BackendArrivalB6ChatPorts {
    let provider: BackendArrivalChats.Inventory
    if let supplied { provider = supplied }
    else { provider = try await providerInventory() }
    let app = try suppliedApp ?? appInventory(), paths = try self.paths()
    let capture = BackendArrivalChats.CapturePorts(paths: paths, inventory: { await calls.note("provider"); return provider },
      disposition: { _ in .active }, open: { source in try pinned ?? BackendArrivalChats.open(source) }, store: { _, _, raw, offset, count, hash in
        await calls.note("store-provider")
        let bytes = try raw.read(offset, count)
        guard CloudSyncBytes.hash(bytes) == hash else { throw ArrivalFailure.checksumMismatch }
        return try Self.slice(count, hash: wrongReceipt ? String(repeating: "0", count: 64) : hash)
      })
    let appCapture = BackendArrivalAppChats.CapturePorts(paths: paths, sourceIds: app.enumerated,
      inventory: { await calls.note("app"); return app }, disposition: { _ in .active },
      store: { _, _, raw, offset, count, hash in
        guard CloudSyncBytes.hash(try raw.read(offset, count)) == hash else { throw ArrivalFailure.checksumMismatch }
        return try Self.slice(count, hash: hash)
      })
    let providerPlace = BackendArrivalChats.PlacePorts(paths: paths, disposition: { _ in .required },
      target: { _ in throw ArrivalFailure.unavailable }, raw: { _ in throw ArrivalFailure.unavailable },
      retain: { _ in throw ArrivalFailure.unavailable }, commit: { _ in throw ArrivalFailure.unavailable },
      readBack: { _ in throw ArrivalFailure.unavailable })
    let appPlace = BackendArrivalAppChats.PlacePorts(paths: paths, disposition: { _ in .required },
      raw: { _ in throw ArrivalFailure.unavailable }, retain: { _ in throw ArrivalFailure.unavailable },
      target: { _ in throw ArrivalFailure.unavailable }, commit: { _ in throw ArrivalFailure.unavailable },
      readBack: { _ in throw ArrivalFailure.unavailable })
    return NativeArrivalB6Chats.assemble(authority: authority, chatsCapture: capture, chatsPlace: providerPlace,
      appCapture: appCapture, appPlace: appPlace, sessionRows: { await calls.note("rows"); return [] },
      whatsApp: .init(merge: { record, _ in record }, sessionArrived: { _, _, _ in throw ArrivalFailure.unavailable },
        readBack: { _ in throw ArrivalFailure.unavailable }), withSessionMove: { _, _ in throw ArrivalFailure.unavailable },
      observe: {
        if revokeOnObserve { authority.stop() }
        return .init(events: AsyncStream { $0.finish() }, cancel: { await calls.note("cancel") })
      }, manual: .init(owners: { await calls.note("bin"); return [:] }))
  }
  static func slice(_ count: Int, hash: String) throws -> ArrivalSlice {
    .init(bundleId: bundleID, partNumber: 1, offset: try .init(0), length: try .init(Int64(count)), sha256: hash)
  }
  static func agent() -> WhatsAppAgentRecord {
    var record = WhatsAppAgentRecord(id: "wa-g81", name: "Scratch agent", receiver: .session(id: "before", name: "Kept"),
      readerID: "source-device", creator: "scratch-person", offset: 81, addedAt: 17, sending: false)
    record.cloudSessionID = "stable-chat"
    record.keyID = "scratch-fingerprint"
    return record
  }
  func reader(settings: BackendWhatsAppSettingsStore? = nil) -> BackendWhatsAppAgents {
    BackendWhatsAppAgents(transport: G81Transport(), settings: settings ?? BackendWhatsAppSettingsStore(
      store: BackendAppSettingsStore(userData: root, writable: true)), keys: WhatsAppKeysInMemory(),
      presence: G81Presence(), receivers: G81Receivers())
  }
}

private struct G81Presence: WhatsAppPresencePort {
  func thisComputer() async -> WhatsAppComputer { .init(id: "g81-device", name: "Scratch Mac") }
  func lastSeen(_ computerID: String) async -> Date? { nil }
  func name(_ computerID: String) async -> String? { nil }
}
private struct G81Transport: WhatsAppTransport {
  func check(key: String) async -> WhatsAppKeyCheck { .unreachable }
  func poll(key: String, offset: Int64?, timeout: Int) async -> WhatsAppPoll { .nothing }
  func markRead(key: String, messageID: String, typing: Bool) async -> WhatsAppSent { .sent }
  func send(key: String, to: String, text: String) async -> WhatsAppSent { .sent }
  func media(key: String, id: String, limit: Int) async -> WhatsAppMedia? { nil }
}
private struct G81Receivers: WhatsAppReceiverPort {
  func target(for receiver: WhatsAppReceiver, conversationName: String, agentID: String) async throws -> WhatsAppTarget? { nil }
  func say(_ target: WhatsAppTarget, text: String, attachments: [WhatsAppAttachment]) async throws { throw ArrivalFailure.unavailable }
  func turn(_ target: WhatsAppTarget) async -> WhatsAppTurn? { nil }
  func approve(_ target: WhatsAppTarget, approvalID: String, allow: Bool) async throws -> Bool { false }
  func type(_ target: WhatsAppTarget, text: String) async throws { throw ArrivalFailure.unavailable }
  func screen(_ target: WhatsAppTarget) async -> String? { nil }
  func isOpen(_ target: WhatsAppTarget) async -> Bool { false }
  func isToolSession(_ target: WhatsAppTarget, _ sessionID: String) async -> Bool { false }
}

/// Synthetic account crypto only; archive, raw pinning, Hoot and filesystem owners above are real.
private actor G81Content: CloudContentPort {
  private let key = SymmetricKey(data: Data(repeating: 0x81, count: 32))
  func state(storageClass: CloudStorageClass) -> CloudContentState { .init(available: true, epoch: 1, reason: nil) }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
    codec: CloudContentCodec) throws -> CloudContentEnvelope {
    let box = try AES.GCM.seal(bytes, using: key, authenticating: Data(blobId.utf8))
    return .init(v: 1, suite: "g81-scratch-aes", storageClass: storageClass, purpose: purpose, epoch: epoch,
      blobId: blobId, codec: .identity, plainBytes: Int64(bytes.count), nonce: Data(box.nonce).base64EncodedString(),
      ciphertext: box.ciphertext.base64EncodedString(), tag: box.tag.base64EncodedString())
  }
  func open(_ envelope: CloudContentEnvelope) throws -> Data {
    guard envelope.suite == "g81-scratch-aes", let nonce = Data(base64Encoded: envelope.nonce),
      let ciphertext = Data(base64Encoded: envelope.ciphertext), let tag = Data(base64Encoded: envelope.tag) else {
      throw CloudFailure.checksumMismatch
    }
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
    let bytes = try AES.GCM.open(box, using: key, authenticating: Data(envelope.blobId.utf8))
    guard Int64(bytes.count) == envelope.plainBytes else { throw CloudFailure.checksumMismatch }
    return bytes
  }
}
