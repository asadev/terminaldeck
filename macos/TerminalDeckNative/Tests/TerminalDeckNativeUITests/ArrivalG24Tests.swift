import Foundation
import Testing
import WebKit
@testable import TerminalDeckNative
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
@Suite(.serialized)
final class ArrivalG24Tests {
  fileprivate typealias Import = NativeArrivalWebKitImport
  fileprivate typealias Site = NativeArrivalB7SiteValues
  fileprivate static let site = "https://arrival-g24.example.test:9443"
  fileprivate static let profile = "default"
  fileprivate static let subject = "a2400000-0000-4000-8000-000000000001"
  fileprivate static let priorID = "34825a96-403a-4a0f-8590-ebc6ab6d46bf"
  fileprivate static let incomingID = "ea067aa0-b116-433d-9c22-edf6db625870"
  fileprivate static let device = "1d680b7d-801d-4016-8716-14cf0c29b1e6"

  fileprivate static func frames(local: String = "arrived", binary: Site.Handle? = nil,
    content: Data = Data([0, 255, 13, 10, 128, 42])) -> [Site.Frame] {
    let handle = binary ?? .init(id: UUID(), bytes: Int64(content.count), sha256: CloudSyncBytes.hash(content))
    let row = Site.Row(key: .array([.date(1700), .binary(handle), .string("typed")]),
      value: .init(root: .reference(0), nodes: [
        .object([.init(name: "self", value: .reference(0)), .init(name: "shared", value: .reference(1)),
          .init(name: "same", value: .reference(1)), .init(name: "buffer", value: .reference(2)),
          .init(name: "view", value: .reference(3)), .init(name: "map", value: .reference(4)),
          .init(name: "set", value: .reference(5))]),
        .array(length: 4, elements: [.init(index: 1, value: .undefined), .init(index: 3, value: .number("-0"))]),
        .buffer(handle), .view(kind: "Uint8Array", buffer: 2, offset: 1, length: 3),
        .map([.init(key: .reference(0), value: .reference(1))]),
        .set([.reference(0), .bigint("12345678901234567890"), .number("NaN")])]))
    return [.origin(site), .localStorage(origin: site, key: "token", value: local),
      .database(origin: site, name: "values", version: 7),
      .store(origin: site, database: "values", name: "typed", keyPath: .none, autoIncrement: false, nextGeneratedKey: nil),
      .index(origin: site, database: "values", store: "typed",
        value: .init(name: "compound", keyPath: .compound(["a", "b"]), unique: false, multiEntry: false)),
      .row(origin: site, database: "values", store: "typed", value: row),
      .store(origin: site, database: "values", name: "generator", keyPath: .string("nested.id"),
        autoIncrement: true, nextGeneratedKey: 101),
      .content(handle: handle, offset: 0, bytes: content), .endContent(handle), .endOrigin(site), .complete]
  }

  fileprivate static func stream(_ frames: [Site.Frame], profile: String = profile,
    revision: String = incomingID) -> Site.Stream {
    .init(profileID: profile, revision: revision, frames: AsyncThrowingStream { continuation in
      for frame in frames { continuation.yield(frame) }
      continuation.finish()
    })
  }

  private actor Collector {
    var bytes = Data()
    func append(_ part: Data) { bytes.append(part) }
    func value() -> Data { bytes }
  }

  fileprivate static func encode(_ frames: [Site.Frame], revision: String) async throws -> Data {
    let collected = Collector()
    try await Site.encode(stream(frames, revision: revision)) { part in await collected.append(part) }
    return await collected.value()
  }

  fileprivate static func decoded(_ bytes: Data, revision: String) -> Site.Stream {
    .init(profileID: profile, revision: revision, frames: Site.decode(profileID: profile, revision: revision) { offset, maximum in
      guard offset >= 0, offset <= bytes.count, maximum > 0 else { throw FixtureFailure.range }
      let end = Int(offset) + min(maximum, bytes.count - Int(offset))
      return bytes.subdata(in: Int(offset)..<end)
    })
  }

  fileprivate static func original(_ bytes: Data, revision: String) -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: "arrival-g24-synthetic-profile", originalId: revision, rawBytes: Int64(bytes.count),
      rawSha256: CloudSyncBytes.hash(bytes), storageClass: .secrets, keyEpoch: 1)
  }

  fileprivate static func entry(_ bytes: Data, revision: String = incomingID,
    removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: profile, recordType: .siteData,
      identity: "website-data", fields: CloudValue(.object([])),
      file: PortablePath(anchor: .deck, segments: ["browser", "site-values"])),
      revision: .init(id: revision, parents: [priorID], deviceId: device, modifiedAt: 12, keyEpoch: 1),
      content: .init(bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes)), removed: removed)
  }

  private static func fixture(_ body: @MainActor (Fixture) async throws -> Void) async throws {
    let fixture = try await Fixture()
    do {
      try await body(fixture)
      await fixture.stage.drain()
      try FileManager.default.removeItem(at: fixture.root)
    } catch {
      await fixture.stage.drain()
      try FileManager.default.removeItem(at: fixture.root)
      throw error
    }
  }

  @Test func fullSchemaTypedGraphAndExactGeneratorSurviveProtectedStageAndFreshReadback() async throws {
    try await Self.fixture { fixture in
      let receipt = try await fixture.place()
      #expect(receipt.versionId == Self.incomingID)
      let bytes = try Data(contentsOf: fixture.current)
      #expect(bytes == fixture.incoming)
      let independent = try await Import.inspect(Self.decoded(bytes, revision: Self.incomingID))
      #expect(independent.origins == [Self.site])
      #expect(independent.localValues == 1 && independent.databases == 1)
      #expect(independent.stores == 2 && independent.indexes == 1 && independent.rows == 1)
      #expect(fixture.events == ["acquire", "retain", "prepare", "replace", "reopen", "commit", "release", "drain"])
      #expect(!FileManager.default.fileExists(atPath: fixture.pending.path))
    }
  }

  @Test(arguments: ["profile", "account", "head", "account-cancel", "attachment-cancel"])
  func changesAtActualFinalMutationRefuseReceiptAndRestorePrior(_ change: String) async throws {
    try await Self.fixture { fixture in
      fixture.changeAtCommit = change
      await #expect(throws: (any Error).self) { try await fixture.place() }
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
      #expect(fixture.events.contains("rollback") && fixture.events.contains("reopen-prior"))
      #expect(fixture.commits == 0)
      #expect(fixture.events.last == "drain")
    }
  }

  @Test(arguments: ["wrong-value", "empty", "throw", "wrong-profile", "wrong-revision"])
  func independentReadbackFailureCannotEchoItsWayToReceipt(_ failure: String) async throws {
    try await Self.fixture { fixture in
      fixture.readbackFailure = failure
      await #expect(throws: (any Error).self) { try await fixture.place() }
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
      #expect(!fixture.events.contains("commit"))
      #expect(fixture.events.contains("rollback"))
    }
  }

  @Test(arguments: ["throw", "wrong-prior"])
  func rollbackFailureRemainsFailedAndRetainsPendingRecoveryMaterial(_ failure: String) async throws {
    try await Self.fixture { fixture in
      fixture.readbackFailure = "throw"
      fixture.rollbackFailure = failure
      await #expect(throws: Import.Failure.rollbackFailed) { try await fixture.place() }
      #expect(FileManager.default.fileExists(atPath: fixture.pending.path))
      #expect(FileManager.default.fileExists(atPath: fixture.backup.path))
      #expect(!fixture.events.contains("release"))
    }
  }

  @Test func failedPlacementBeforeNativeMutationDoesNotInvokeRollback() async throws {
    try await Self.fixture { fixture in
      fixture.retainFailure = true
      await #expect(throws: FixtureFailure.retain) { try await fixture.place() }
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
      #expect(!fixture.events.contains("prepare") && !fixture.events.contains("rollback"))
      #expect(fixture.events.last == "drain")
    }
  }

  @Test(arguments: ["record", "version", "raw", "normalized"])
  func wrongOwnerReceiptDoesNotEscapeAndRollsBack(_ field: String) async throws {
    try await Self.fixture { fixture in
      fixture.wrongReceipt = field
      await #expect(throws: Import.Failure.invalidReceipt) { try await fixture.place() }
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
      #expect(fixture.events.contains("reopen-prior"))
    }
  }

  @Test func sameProfileUnsupportedArchiveIsRefusedBeforeWriterAndNeverBecomesLogicalSubset() async throws {
    try await Self.fixture { fixture in
      let payload = Site.Payload.sealedProfileArchive(profileID: Self.profile,
        revision: Self.incomingID, original: Self.original(fixture.incoming, revision: Self.incomingID))
      await #expect(throws: Import.NotCarried(site: nil, reason: .archiveUnsupported)) {
        try await fixture.place(payload)
      }
      #expect(fixture.events.isEmpty)
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
    }
  }

  @Test func archiveCannotBeRetargetedToAnotherProfile() async throws {
    try await Self.fixture { fixture in
      let payload = Site.Payload.sealedProfileArchive(profileID: UUID().uuidString.lowercased(),
        revision: Self.incomingID, original: Self.original(fixture.incoming, revision: Self.incomingID))
      await #expect(throws: Import.Failure.wrongBinding) { try await fixture.place(payload) }
      #expect(fixture.events.isEmpty)
    }
  }

  @Test func missingActivatedOwnerRefusesBeforeReadingProfileOrStages() async throws {
    try await Self.fixture { fixture in
      await #expect(throws: Import.Failure.ownerUnavailable) {
        try await Import.place(.logical(Self.decoded(fixture.incoming, revision: Self.incomingID)),
          profileID: Self.profile, bridge: fixture.bridge, stage: fixture.stage, authority: fixture.authority)
      }
      #expect(fixture.events.isEmpty)
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
    }
  }

  @Test func anotherAttachmentCannotBorrowTheBinding() async throws {
    try await Self.fixture { fixture in
      let other = BackendArrivalW5Browser.Authority(lifetime: fixture.authority.lifetime, current: {})
      await #expect(throws: Import.Failure.wrongBinding) {
        try await Import.$binding.withValue(fixture.binding()) {
          try await Import.place(.logical(Self.decoded(fixture.incoming, revision: Self.incomingID)),
            profileID: Self.profile, bridge: fixture.bridge, stage: fixture.stage, authority: other)
        }
      }
      #expect(fixture.events.isEmpty)
    }
  }

  @Test func anotherAccountTaskLocalCannotUseTheWriter() async throws {
    try await Self.fixture { fixture in
      await #expect(throws: Import.Failure.wrongBinding) {
        try await CloudArrivalWriteLifetime.$current.withValue(CloudArrivalWriteLifetime()) {
          try await fixture.place()
        }
      }
      #expect(fixture.events.isEmpty)
    }
  }

  @Test func aRemovedEntryCannotReachOwnerHistoryThroughThisImportDoor() async throws {
    try await Self.fixture { fixture in
      let removed = ArrivalRemoval(intentId: UUID().uuidString.lowercased(), by: "person", at: 12,
        scope: "everywhere", mac: Self.device, group: UUID().uuidString.lowercased())
      let entry = try Self.entry(fixture.incoming, removed: removed)
      await #expect(throws: (any Error).self) { try await fixture.place(entry: entry) }
      #expect(fixture.events.isEmpty)
      #expect(try Data(contentsOf: fixture.current) == fixture.previous)
    }
  }

  @Test(arguments: ["source", "original", "length", "hash", "class", "epoch"])
  func originalDescriptorMismatchNeverStartsWriter(_ changed: String) async throws {
    try await Self.fixture { fixture in
      let good = Self.original(fixture.incoming, revision: Self.incomingID)
      let original = ArrivalPinnedRangeStage.Original(sourceId: changed == "source" ? "" : good.sourceId,
        originalId: changed == "original" ? UUID().uuidString.lowercased() : good.originalId,
        rawBytes: changed == "length" ? good.rawBytes + 1 : good.rawBytes,
        rawSha256: changed == "hash" ? String(repeating: "0", count: 64) : good.rawSha256,
        storageClass: changed == "class" ? .brain : .secrets, keyEpoch: changed == "epoch" ? 2 : 1)
      await #expect(throws: Import.Failure.wrongOriginal) { try await fixture.place(original: original) }
      #expect(fixture.events.isEmpty)
    }
  }

  @Test func streamThrowIsNotZeroAndCannotEraseOldData() async throws {
    try await Self.fixture { fixture in
      let stream = Site.Stream(profileID: Self.profile, revision: Self.incomingID,
        frames: AsyncThrowingStream { $0.finish(throwing: FixtureFailure.source) })
      await #expect(throws: (any Error).self) { try await fixture.place(.logical(stream)) }
      #expect(!fixture.events.contains("retain"))
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
    }
  }

  @Test func completeZeroHasAnExplicitTerminalFrameAndIsDistinctFromFailedInventory() async throws {
    let summary = try await Import.inspect(Self.stream([.complete]))
    #expect(summary.origins.isEmpty && summary.rows == 0 && summary.stores == 0)
    await #expect(throws: Import.NotCarried(site: nil, reason: .incompleteStream)) {
      try await Import.inspect(Self.stream([]))
    }
  }

  @Test(arguments: ["missing-end", "missing-complete", "after-complete", "cross-origin", "duplicate-origin", "orphan-store", "duplicate-local"])
  func structuralStreamFailuresRemainIncomplete(_ failure: String) async throws {
    var frames: [Site.Frame]
    switch failure {
    case "missing-end": frames = [.origin(Self.site), .complete]
    case "missing-complete": frames = [.origin(Self.site), .endOrigin(Self.site)]
    case "after-complete": frames = [.complete, .origin(Self.site)]
    case "cross-origin": frames = [.origin(Self.site), .localStorage(origin: "https://other.example.test", key: "k", value: "v")]
    case "duplicate-origin": frames = [.origin(Self.site), .endOrigin(Self.site), .origin(Self.site)]
    case "orphan-store": frames = [.origin(Self.site), .store(origin: Self.site, database: "missing", name: "s", keyPath: .none, autoIncrement: false, nextGeneratedKey: nil)]
    default: frames = [.origin(Self.site), .localStorage(origin: Self.site, key: "k", value: "a"), .localStorage(origin: Self.site, key: "k", value: "b")]
    }
    await #expect(throws: (any Error).self) { try await Import.inspect(Self.stream(frames)) }
  }

  @Test(arguments: [Double.nan, 0, -1, 1.5, 9_007_199_254_740_994, Double.infinity])
  func unprovenOrInvalidGeneratorsCannotBeGuessedFromRows(_ next: Double) async throws {
    let frames: [Site.Frame] = [.origin(Self.site), .database(origin: Self.site, name: "db", version: 1),
      .store(origin: Self.site, database: "db", name: "s", keyPath: .none,
        autoIncrement: true, nextGeneratedKey: next), .endOrigin(Self.site), .complete]
    await #expect(throws: Import.NotCarried(site: Self.site, reason: .unsupportedGenerator)) {
      try await Import.inspect(Self.stream(frames))
    }
  }

  @Test(arguments: ["blob", "file"])
  func probeFailuresNameTheSiteAndNeverValidateAsComplete(_ kind: String) async throws {
    let h = Site.Handle(id: UUID(), bytes: 1, sha256: CloudSyncBytes.hash(Data([1])))
    let node: Site.Node = kind == "blob" ? .blob(h, mime: "application/octet-stream")
      : .file(h, mime: "application/octet-stream", name: "synthetic.bin", modifiedAt: 1)
    let frames: [Site.Frame] = [.origin(Self.site), .database(origin: Self.site, name: "db", version: 1),
      .store(origin: Self.site, database: "db", name: "s", keyPath: .none, autoIncrement: false, nextGeneratedKey: nil),
      .row(origin: Self.site, database: "db", store: "s", value: .init(key: .number(1), value: .init(root: .reference(0), nodes: [node]))),
      .endOrigin(Self.site), .complete]
    let reason: Import.Reason = kind == "blob" ? .blobNotSupported : .fileNotSupported
    await #expect(throws: Import.NotCarried(site: Self.site, reason: reason)) {
      try await Import.inspect(Self.stream(frames))
    }
  }

  @Test func freshBinaryHandleIDsDoNotInvalidateAnIndependentCapture() async throws {
    let a = try await Import.inspect(Self.stream(Self.frames()))
    let b = try await Import.inspect(Self.stream(Self.frames()))
    #expect(a == b)
  }

  @Test(arguments: ["local", "binary", "generator", "schema"])
  func readbackFingerprintIncludesContentAndHiddenState(_ change: String) async throws {
    let baseline = try await Import.inspect(Self.stream(Self.frames()))
    let content = Data([0, 255, 13, 10, 128, change == "binary" ? 43 : 42])
    var frames = Self.frames(local: change == "local" ? "different" : "arrived",
      content: content)
    if change == "generator" {
      frames[6] = .store(origin: Self.site, database: "values", name: "generator", keyPath: .string("nested.id"), autoIncrement: true, nextGeneratedKey: 102)
    }
    if change == "schema" { frames[2] = .database(origin: Self.site, name: "values", version: 8) }
    let changed = try await Import.inspect(Self.stream(frames))
    #expect(changed != baseline)
    #expect(changed.siteDigests[Self.site] != baseline.siteDigests[Self.site])
  }

  @Test func canceledCallerWaitsForExactRollbackAndReservationDrain() async throws {
    try await Self.fixture { fixture in
      fixture.cancelDuringReplace = true
      let task = Task { @MainActor in try await fixture.place() }
      await #expect(throws: (any Error).self) { try await task.value }
      let actual = try Data(contentsOf: fixture.current)
      #expect(actual == fixture.previous)
      #expect(fixture.events.suffix(4) == ["rollback", "reopen-prior", "release", "drain"])
    }
  }

  @Test func wrongImportedOriginalTaskLocalRefusesBeforeNativeMutation() async throws {
    try await Self.fixture { fixture in
      let other = try Self.entry(fixture.incoming, revision: UUID().uuidString.lowercased())
      await #expect(throws: Import.Failure.wrongOriginal) {
        try await BackendArrivalW5Browser.$importedEntry.withValue(other) { try await fixture.place() }
      }
      #expect(fixture.events.isEmpty)
    }
  }

  @Test func failedPendingReservationKeepsReopenablePriorBytes() async throws {
    try await Self.fixture { fixture in
      fixture.readbackFailure = "throw"
      fixture.rollbackFailure = "throw"
      await #expect(throws: Import.Failure.rollbackFailed) { try await fixture.place() }
      // Reopen the real scratch files without the fixture's remembered input or stream.
      let prior = try Data(contentsOf: fixture.backup)
      let reopened = try await Import.inspect(Self.decoded(prior, revision: Self.priorID))
      #expect(reopened.localValues == 1)
      #expect(CloudSyncBytes.hash(prior) == CloudSyncBytes.hash(fixture.previous))
      #expect(try String(contentsOf: fixture.pending, encoding: .utf8).contains(Self.priorID))
    }
  }

  @Test func nativeSyntheticOriginNeverRequestsAnOutsidePageAndReopensLocalStorage() async throws {
    let store = WKWebsiteDataStore.nonPersistent()
    let page = try Import.Page(store: store, origin: Self.site)
    defer { page.close() }
    try await page.load()
    try await page.installSchema([])
    try await page.local(key: "portable", value: "kept\u{0} العربية")
    page.close()
    let reader = G24ReadPage(store: store, origin: Self.site)
    defer { reader.close() }
    try await reader.load()
    let value = try await reader.read("return localStorage.getItem('portable')")
    #expect(value.string == "kept\u{0} العربية")
    #expect(!store.isPersistent && store.identifier == nil)
    #expect(reader.view.window == nil)
  }

  @Test func nativeSchemaRowsIndexesAndDeletedHighGeneratorAreIndependentlyRead() async throws {
    let store = WKWebsiteDataStore.nonPersistent()
    let page = try Import.Page(store: store, origin: Self.site)
    defer { page.close() }
    try await page.load()
    let schema: [Site.Database] = [.init(name: "db", version: 7, stores: [
      .init(name: "s", keyPath: .string("nested.id"), autoIncrement: true, nextGeneratedKey: 101,
        indexes: [.init(name: "label", keyPath: .string("label"), unique: true, multiEntry: false)], rows: [])])]
    try await page.installSchema(schema)
    let row = Site.Row(key: .number(1), value: .init(root: .reference(0), nodes: [
      .object([.init(name: "nested", value: .reference(1)), .init(name: "label", value: .string("one"))]),
      .object([.init(name: "id", value: .number("1"))])]))
    try await page.row(database: "db", store: "s", row: row) { _, _, _ in throw FixtureFailure.range }
    try await page.generators(schema)
    page.close()
    let reader = G24ReadPage(store: store, origin: Self.site)
    defer { reader.close() }
    try await reader.load()
    let readback = try await reader.read(#"""
    const db = await new Promise((ok,fail)=>{const r=indexedDB.open('db');r.onsuccess=()=>ok(r.result);r.onerror=()=>fail(new Error('open'));});
    try {
      const t=db.transaction('s','readwrite'),s=t.objectStore('s'),r=s.index('label').get('one');
      const shape=[s.keyPath,s.index('label').unique];
      const found=await new Promise((ok,fail)=>{r.onsuccess=()=>ok(r.result);r.onerror=()=>fail(new Error('index'));});
      const n=s.add({nested:{},label:'probe'}),next=await new Promise((ok,fail)=>{n.onsuccess=()=>ok(n.result);n.onerror=()=>fail(new Error('generator'));});
      const done=new Promise(ok=>t.onabort=()=>ok());t.abort();await done;
      return [db.version,found.nested.id,next,...shape];
    } finally {db.close();}
    """#)
    #expect(readback == .array([.number(7), .number(1), .number(101), .string("nested.id"), .bool(true)]))
  }

  @Test(arguments: ["number", "date", "binary", "compound"])
  func nativeTypedKeysAndCyclicBinaryGraphsReachASeparateReader(_ kind: String) async throws {
    let store = WKWebsiteDataStore.nonPersistent()
    let page = try Import.Page(store: store, origin: Self.site)
    defer { page.close() }
    try await page.load()
    try await page.installSchema([.init(name: "graph", version: 2, stores: [
      .init(name: "s", keyPath: .none, autoIncrement: false, nextGeneratedKey: nil, indexes: [], rows: [])])])
    let bytes = Data([0, 255, 13, 10, 128, 42])
    let h = Site.Handle(id: UUID(), bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes))
    let shape = try #require(Self.frames(binary: h).compactMap { frame -> Site.Row? in
      if case .row(_, _, _, let row) = frame { return row }
      return nil
    }.first)
    let key: Site.Key
    switch kind {
    case "number": key = .number(-12)
    case "date": key = .date(1700)
    case "binary": key = .binary(h)
    default: key = .array([.date(1700), .binary(h), .string("typed")])
    }
    try await page.row(database: "graph", store: "s", row: .init(key: key, value: shape.value)) { handle, offset, maximum in
      guard handle == h, offset >= 0, offset <= bytes.count, maximum > 0 else { throw FixtureFailure.range }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
    page.close()
    let reader = G24ReadPage(store: store, origin: Self.site)
    defer { reader.close() }
    try await reader.load()
    let result = try await reader.read(#"""
    const db=await new Promise((ok,fail)=>{const r=indexedDB.open('graph');r.onsuccess=()=>ok(r.result);r.onerror=()=>fail(new Error('open'));});
    try {
      const t=db.transaction('s'),s=t.objectStore('s'),r=s.openCursor();
      const cursor=await new Promise((ok,fail)=>{r.onsuccess=()=>ok(r.result);r.onerror=()=>fail(new Error('cursor'));});
      const v=cursor.value,k=cursor.key;
      return [v.self===v,v.shared===v.same,v.shared.length===4,!(0 in v.shared),1 in v.shared,
        v.shared[1]===undefined,Object.is(v.shared[3],-0),v.view.buffer===v.buffer,v.view.byteOffset===1,
        JSON.stringify(Array.from(new Uint8Array(v.buffer)))==='[0,255,13,10,128,42]',
        v.map.get(v)===v.shared,v.set.has(v),v.set.has(12345678901234567890n),v.set.has(NaN),
        typeof k==='number' ? k===-12 : k instanceof Date ? k.getTime()===1700 :
          k instanceof ArrayBuffer ? new Uint8Array(k)[1]===255 :
          Array.isArray(k)&&k[0].getTime()===1700&&new Uint8Array(k[1])[1]===255&&k[2]==='typed'];
    } finally {db.close();}
    """#)
    #expect(result == .array(Array(repeating: .bool(true), count: 15)))
  }

  fileprivate enum FixtureFailure: Error { case range, retain, source, replace, readback, rollback, changed }
}

/// Scratch-only projection of a writer. Every readback opens the actual file again, every
/// pending/prior file is written before replacement, and commit shares its edit reservation.
/// This is never installed as a production supplier or used against an existing profile.
@MainActor
private final class G24ScratchOwner: NativeArrivalWebKitImport.Owner {
  typealias Import = NativeArrivalWebKitImport
  typealias Site = NativeArrivalB7SiteValues
  typealias T = ArrivalG24Tests
  let root: URL
  let incoming: Data
  let previous: Data
  var current: URL { root.appendingPathComponent("current") }
  var pending: URL { root.appendingPathComponent("pending") }
  var backup: URL { root.appendingPathComponent("prior") }
  let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
  let bridge = NativeBrowserDataBridge(tabs: NativeBrowserTabs(persist: false), authorizeFetch: { _, _, _ in
    throw T.FixtureFailure.source
  })
  let stage: ArrivalPinnedRangeStage
  var events: [String] = []
  var commits = 0
  var changeAtCommit = ""
  var readbackFailure = ""
  var rollbackFailure = ""
  var wrongReceipt = ""
  var retainFailure = false
  var cancelDuringReplace = false
  private var held = false
  private var reserved: UUID?
  private var expectedHead = T.priorID
  private var actualProfile = T.profile
  private var actualAccount = T.subject

  init() async throws {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-g24-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    root = directory
    incoming = try await T.encode(T.frames(), revision: T.incomingID)
    previous = try await T.encode(T.frames(local: "before import"), revision: T.priorID)
    stage = try ArrivalPinnedRangeStage(directory: directory.appendingPathComponent("stages", isDirectory: true),
      subject: T.subject, unlock: G24Unlock(), lifetime: authority.lifetime)
    try previous.write(to: directory.appendingPathComponent("current"), options: .atomic)
  }

  func binding(entry: ArrivalEntry? = nil, original: ArrivalPinnedRangeStage.Original? = nil) throws -> Import.Binding {
    .init(bridge: bridge, authority: authority, entry: try entry ?? T.entry(incoming),
      original: original ?? T.original(incoming, revision: T.incomingID), expectedRevision: T.priorID,
      owner: self, transaction: { operation in
        guard !self.held else { throw T.FixtureFailure.changed }
        self.held = true
        self.events.append("acquire")
        defer { self.held = false; self.events.append("drain") }
        return try await operation()
      })
  }
  func place(_ payload: Site.Payload? = nil, entry: ArrivalEntry? = nil,
    original: ArrivalPinnedRangeStage.Original? = nil) async throws -> ArrivalPlacementReceipt {
    try await Import.$binding.withValue(binding(entry: entry, original: original)) {
      try await Import.place(payload ?? .logical(T.decoded(incoming, revision: T.incomingID)),
        profileID: T.profile, bridge: bridge, stage: stage, authority: authority)
    }
  }

  func retainPrevious(profileID: String, expectedRevision: String) async throws -> Import.Previous {
    events.append("retain")
    guard !retainFailure else { throw T.FixtureFailure.retain }
    guard held, actualProfile == profileID, expectedHead == expectedRevision else { throw T.FixtureFailure.changed }
    let bytes = try Data(contentsOf: current)
    return .init(original: T.original(bytes, revision: expectedRevision), stream: T.decoded(bytes, revision: expectedRevision))
  }

  func prepare(incoming: Import.Verified, previous: Import.Verified,
    authority: BackendArrivalW5Browser.Authority) async throws -> UUID {
    guard held, reserved == nil else { throw T.FixtureFailure.changed }
    let bytes = try await encoded(previous.stream())
    try bytes.write(to: backup, options: .atomic)
    let token = UUID()
    try authority.withMutation {
      guard expectedHead == previous.revision else { throw T.FixtureFailure.changed }
      try Data((token.uuidString + "\n" + previous.revision).utf8).write(to: pending, options: .atomic)
      reserved = token
      events.append("prepare")
    }
    return token
  }

  func replace(_ reservation: UUID, incoming: Import.Verified,
    authority: BackendArrivalW5Browser.Authority) async throws {
    guard held, reserved == reservation else { throw T.FixtureFailure.changed }
    let bytes = try await encoded(incoming.stream())
    try authority.withMutation { try bytes.write(to: current, options: .atomic) }
    events.append("replace")
    if cancelDuringReplace { withUnsafeCurrentTask { $0?.cancel() }; throw CancellationError() }
  }

  func reopen(_ reservation: UUID) async throws -> Site.Stream {
    guard held, reserved == reservation else { throw T.FixtureFailure.changed }
    events.append("reopen")
    switch readbackFailure {
    case "throw": throw T.FixtureFailure.readback
    case "empty": return T.stream([.complete])
    case "wrong-value": return T.stream(T.frames(local: "wrong"))
    case "wrong-profile": return T.stream(T.frames(), profile: UUID().uuidString.lowercased())
    case "wrong-revision": return T.stream(T.frames(), revision: T.priorID)
    default: return T.decoded(try Data(contentsOf: current), revision: T.incomingID)
    }
  }

  func commit(_ reservation: UUID, entry: ArrivalEntry, expectedRevision: String,
    authority: BackendArrivalW5Browser.Authority) throws -> ArrivalPlacementReceipt {
    events.append("commit")
    switch changeAtCommit {
    case "account": actualAccount = "replacement-account"
    case "profile": actualProfile = UUID().uuidString.lowercased()
    case "head": expectedHead = UUID().uuidString.lowercased()
    case "account-cancel": authority.lifetime.invalidate()
    case "attachment-cancel": authority.invalidate()
    default: break
    }
    return try authority.withMutation {
      guard held, reserved == reservation, actualAccount == T.subject, actualProfile == T.profile,
        expectedHead == expectedRevision else { throw T.FixtureFailure.changed }
      commits += 1
      return .init(recordId: wrongReceipt == "record" ? "different-record" : entry.recordId,
        versionId: wrongReceipt == "version" ? T.priorID : entry.versionId,
        rawSha256: wrongReceipt == "raw" ? String(repeating: "0", count: 64) : entry.rawSha256,
        normalizedSha256: wrongReceipt == "normalized" ? String(repeating: "a", count: 64) : entry.normalizedSha256)
    }
  }

  func rollback(_ reservation: UUID, previous: Import.Verified) async throws {
    guard held, reserved == reservation else { throw T.FixtureFailure.changed }
    events.append("rollback")
    if rollbackFailure == "throw" { throw T.FixtureFailure.rollback }
    let bytes = rollbackFailure == "wrong-prior" ? incoming : try Data(contentsOf: backup)
    try bytes.write(to: current, options: .atomic)
  }

  func reopenPrevious(_ reservation: UUID) async throws -> Site.Stream {
    guard held, reserved == reservation else { throw T.FixtureFailure.changed }
    events.append("reopen-prior")
    return T.decoded(try Data(contentsOf: current), revision: T.priorID)
  }

  func release(_ reservation: UUID) async throws {
    guard held, reserved == reservation else { throw T.FixtureFailure.changed }
    events.append("release")
    try FileManager.default.removeItem(at: pending)
    // Only scratch cleanup. Production Owner keeps retained versions in its existing keeper.
    try FileManager.default.removeItem(at: backup)
    reserved = nil
  }

  private func encoded(_ stream: Site.Stream) async throws -> Data {
    let bytes = G24Bytes()
    try await Site.encode(stream) { await bytes.append($0) }
    return await bytes.value()
  }
}

private typealias Fixture = G24ScratchOwner

private actor G24Bytes {
  private var bytes = Data()
  func append(_ part: Data) { bytes.append(part) }
  func value() -> Data { bytes }
}

private struct G24Unlock: ArrivalUnlockPort {
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 1 else { throw ArrivalG24Tests.FixtureFailure.range }
    return Data(repeating: 37, count: 32)
  }
}

/// Independent native reader: a new WKWebView and fixed test expressions, never the writer's
/// captured JS objects. The synthetic request cannot hit a real server and has no page script.
@MainActor
private final class G24ReadPage: NSObject, WKNavigationDelegate {
  let view: WKWebView
  private let origin: String
  private var loaded: CheckedContinuation<Void, any Error>?
  init(store: WKWebsiteDataStore, origin: String) {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = store
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    view = WKWebView(frame: .zero, configuration: configuration)
    self.origin = origin
    super.init()
    view.navigationDelegate = self
  }
  func load() async throws {
    guard let url = URL(string: origin + "/") else { throw ArrivalG24Tests.FixtureFailure.range }
    try await withCheckedThrowingContinuation { continuation in
      loaded = continuation
      view.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<!doctype html><title></title>")
    }
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    let continuation = loaded; loaded = nil; continuation?.resume()
  }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
    let continuation = loaded; loaded = nil; continuation?.resume(throwing: error)
  }
  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
    let continuation = loaded; loaded = nil; continuation?.resume(throwing: error)
  }
  func read(_ script: String) async throws -> NativeRPCValue {
    let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
    return try NativeRPCValue.fromFoundation(value ?? NSNull())
  }
  func close() {
    let continuation = loaded; loaded = nil; continuation?.resume(throwing: CancellationError())
    view.stopLoading(); view.navigationDelegate = nil
  }
}
