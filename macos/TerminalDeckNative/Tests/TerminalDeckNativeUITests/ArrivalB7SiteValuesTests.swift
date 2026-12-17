import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

@Suite(.serialized)
final class ArrivalB7SiteValuesTests: Sendable {
  private typealias Site = NativeArrivalB7SiteValues
  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("b7-site-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private static func authority() -> BackendArrivalW5Browser.Authority { .init(lifetime: .init(), current: {}) }
  private static func blob(_ bytes: Data = Data([0, 1, 2, 253, 254, 255])) -> Site.Handle {
    .init(id: UUID(), bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes))
  }
  private static func value(_ handle: Site.Handle) -> Site.Value {
    .init(root: .reference(0), nodes: [
      .object([.init(name: "self", value: .reference(0)), .init(name: "array", value: .reference(1)),
        .init(name: "blob", value: .reference(2)), .init(name: "map", value: .reference(3)),
        .init(name: "set", value: .reference(4)), .init(name: "buffer", value: .reference(5)),
        .init(name: "typed", value: .reference(6)), .init(name: "file", value: .reference(7))]),
      .array(length: 4, elements: [.init(index: 0, value: .undefined), .init(index: 2, value: .number("NaN")),
        .init(index: 3, value: .bigint("9007199254740993123456789"))]),
      .blob(handle, mime: "application/octet-stream"),
      .map([.init(key: .reference(0), value: .number("-0"))]), .set([.string("日本語"), .null, .number("Infinity")]),
      .buffer(handle), .view(kind: "Uint8Array", buffer: 5, offset: 0, length: Int(handle.bytes)),
      .file(handle, mime: "application/octet-stream", name: "fixture.bin", modifiedAt: 41),
      .date("41"), .regexp(source: "[a-z]+", flags: "giu")])
  }
  private static func snapshot(profile: String = "default", revision: String = "source-original",
    localValue: String = "value \u{0} 🪷", handle: Site.Handle? = nil) -> Site.Snapshot {
    let handle = handle ?? blob()
    let row = Site.Row(key: .array([.number(7), .date(41), .string("typed-key"), .binary(handle)]), value: value(handle))
    return .init(profileID: profile, revision: revision, origins: [.init(origin: "https://b7.example.test:9443",
      localStorage: [.init(key: "", value: ""), .init(key: "actual-key", value: localValue)],
      databases: [.init(name: "source-db", version: 7, stores: [.init(name: "source-store", keyPath: .none,
        autoIncrement: false, nextGeneratedKey: nil,
        indexes: [.init(name: "compound", keyPath: .compound(["left", "right"]), unique: true, multiEntry: false)], rows: [row])])])],
      complete: true, unsupported: [])
  }
  private static func profiles(_ root: URL) throws -> BackendBrowserProfiles {
    try .init(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
  }

  @Test func structuredValuesSchemasAndTypedKeysRoundTripLosslessly() throws {
    let snapshot = Self.snapshot()
    try snapshot.validate()
    let bytes = try JSONEncoder().encode(snapshot)
    let decoded = try JSONDecoder().decode(Site.Snapshot.self, from: bytes)
    #expect(decoded == snapshot)
    #expect(decoded.origins[0].localStorage[1].value.contains("🪷"))
    #expect(decoded.origins[0].databases[0].stores[0].indexes[0].unique)
    #expect(decoded.origins[0].databases[0].stores[0].rows[0].value.nodes.count == 10)
  }
  @Test(arguments: [Double.infinity, -Double.infinity, -0.0, 9_007_199_254_740_991])
  func numericKeysPreserveTheirIEEE754Bits(_ number: Double) throws {
    let key = Site.Key.number(number)
    try key.validate()
    let decoded = try JSONDecoder().decode(Site.Key.self, from: JSONEncoder().encode(key))
    guard case .number(let actual) = decoded else { Issue.record("Numeric key lost its type")
    return }
    #expect(actual.bitPattern == number.bitPattern)
  }
  @Test(arguments: [Site.Key.number(.nan), .date(.infinity), .array([.date(.nan)])])
  func invalidTypedKeysAreRefused(_ key: NativeArrivalB7SiteValues.Key) {
    #expect(throws: (any Error).self) { try key.validate() }
  }
  @Test func duplicateBinaryKeysCannotHideBehindDifferentContentHandles() throws {
    let a = Self.blob(), b = Site.Handle(id: UUID(), bytes: a.bytes, sha256: a.sha256)
    #expect(try Site.Key.binary(a).identity() == Site.Key.binary(b).identity())
    #expect(try Site.Key.number(-0.0).identity() == Site.Key.number(0).identity())
    #expect(try Site.Key.number(41).identity() != Site.Key.date(41).identity())
  }
  @Test(arguments: ["names-only", "failed", "unsupported"])
  func incompleteOrUnsupportedLogicalExportsNeverValidate(_ kind: String) throws {
    let original = Self.snapshot()
    let incomplete = Site.Snapshot(profileID: original.profileID, revision: original.revision,
      origins: kind == "names-only" ? [] : original.origins,
      complete: false, unsupported: kind == "unsupported" ? ["CryptoKey"] : [])
    #expect(throws: (any Error).self) { try incomplete.validate() }
  }
  @Test(arguments: ["missing-reference", "duplicate-property", "out-of-bounds-view", "invalid-bigint"])
  func malformedStructuredGraphsAreRefused(_ kind: String) {
    let value: Site.Value
    switch kind {
    case "missing-reference": value = .init(root: .reference(1), nodes: [])
    case "duplicate-property": value = .init(root: .reference(0), nodes: [.object([.init(name: "x", value: .null), .init(name: "x", value: .undefined)])])
    case "out-of-bounds-view": value = .init(root: .reference(1), nodes: [.buffer(Self.blob()), .view(kind: "Uint8Array", buffer: 0, offset: 100, length: 1)])
    default: value = .init(root: .bigint("12.3"), nodes: [])
    }
    #expect(throws: (any Error).self) { try value.validate() }
  }
  @Test func independentLogicalComparisonKeepsDistinctUnicodeCodeUnits() throws {
    let first = Self.snapshot(localValue: "\u{00e9}")
    let second = Site.Snapshot(profileID: first.profileID, revision: first.revision,
      origins: [.init(origin: first.origins[0].origin,
        localStorage: [.init(key: "", value: ""), .init(key: "actual-key", value: "e\u{0301}")],
        databases: first.origins[0].databases)], complete: true, unsupported: [])
    #expect(try !first.sameLogicalContents(as: second))
  }
  @Test func anUnknownAutoIncrementGeneratorStaysExplicitlyUnavailable() {
    let snapshot = Site.Snapshot(profileID: "default", revision: "original", origins: [.init(origin: "https://b7.example.test",
      localStorage: [], databases: [.init(name: "db", version: 1, stores: [.init(name: "s", keyPath: .none,
        autoIncrement: true, nextGeneratedKey: nil, indexes: [], rows: [])])])], complete: true, unsupported: [])
    #expect(throws: BackendArrivalB7Failure.unavailable("indexedDB.keyGenerator")) { try snapshot.validate() }
  }
  @Test @MainActor func transactionWritesValuesAndIndependentReopenMatches() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profiles(root)
    try await profiles.open()
    let old = Self.snapshot(revision: "old", localValue: "old")
    let incoming = Self.snapshot(localValue: "actual imported contents")
    let owner = try B7LogicalSiteFixture(root: root, initial: old)
    try await Site.place(incoming, owner: owner, profiles: profiles, authority: Self.authority())
    let fresh = try B7LogicalSiteFixture(root: root)
    #expect(try await fresh.capture(profileID: "default") == incoming)
    #expect(try await fresh.capture(profileID: "default").origins[0].localStorage[1].value == "actual imported contents")
    #expect(owner.finalCommits == 1 && owner.activeStages == 0)
    #expect(owner.launches == 0 && owner.downloadStarts == 0)
    try await profiles.close()
  }
  @Test(arguments: ["names-only", "missing-schema", "missing-blob", "echo-without-write"])
  @MainActor func anIncompleteOrInputEchoWriterCannotEarnPlacement(_ failure: String) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profiles(root)
    try await profiles.open()
    let old = Self.snapshot(revision: "old", localValue: "unmodified"), incoming = Self.snapshot()
    let owner = try B7LogicalSiteFixture(root: root, initial: old)
    owner.failure = failure
    await #expect(throws: (any Error).self) {
      try await Site.place(incoming, owner: owner, profiles: profiles, authority: Self.authority())
    }
    #expect(try await owner.capture(profileID: "default") == old)
    #expect(owner.activeStages == 0)
    #expect(owner.abandons == 1)
    try await profiles.close()
  }
  @Test @MainActor func importIntoAnInactiveProfileDoesNotActivateIt() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profiles(root)
    try await profiles.open()
    let inactive = try await profiles.create(name: "Inactive fixture")
    let old = Self.snapshot(profile: inactive.id, revision: "old"), incoming = Self.snapshot(profile: inactive.id)
    let owner = try B7LogicalSiteFixture(root: root, initial: old)
    try await Site.place(incoming, owner: owner, profiles: profiles, authority: Self.authority())
    #expect(try await profiles.state().activeID == "default")
    #expect(try await owner.capture(profileID: inactive.id) == incoming)
    try await profiles.close()
  }
  @Test(arguments: ["account", "attachment", "profile"])
  @MainActor func retirementDuringSuspendedWriteCannotCommitLater(_ retirement: String) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profiles(root)
    try await profiles.open()
    let profile = try await profiles.create(name: "Retirement fixture")
    let old = Self.snapshot(profile: profile.id, revision: "old"), incoming = Self.snapshot(profile: profile.id)
    let owner = try B7LogicalSiteFixture(root: root, initial: old)
    let pause = B7SitePause()
    owner.pause = pause
    let authority = Self.authority()
    let placing = Task { try await Site.place(incoming, owner: owner, profiles: profiles, authority: authority) }
    await pause.entered()
    var deletion: Task<BackendBrowserProfileState, any Error>?
    if retirement == "account" { authority.lifetime.invalidate() }
    else if retirement == "attachment" { authority.invalidate() }
    else {
      let stream = await profiles.arrivalB7Changes()
      deletion = Task { try await profiles.delete(id: profile.id) }
      var cursor = stream.makeAsyncIterator()
      _ = await cursor.next()
    }
    await pause.resume()
    await #expect(throws: (any Error).self) { try await placing.value }
    _ = try await deletion?.value
    #expect(owner.finalCommits == 0 && owner.activeStages == 0)
    #expect(try await owner.capture(profileID: profile.id) == old)
    try await profiles.close()
  }
  @Test @MainActor func staleOwnerRevisionRefusesBeforeAnyWrite() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profiles(root)
    try await profiles.open()
    let old = Self.snapshot(revision: "old"), incoming = Self.snapshot()
    let owner = try B7LogicalSiteFixture(root: root, initial: old)
    owner.changeDuringStage = true
    await #expect(throws: (any Error).self) {
      try await Site.place(incoming, owner: owner, profiles: profiles, authority: Self.authority())
    }
    #expect(owner.finalCommits == 0 && owner.activeStages == 0)
    try await profiles.close()
  }
  @Test(arguments: [0, 1, 513, 131_073])
  func immutableContentUsesBoundedWritesAndIndependentDigestReadback(_ count: Int) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let data = Data((0..<count).map { UInt8($0 % 251) }), handle = Self.blob(Data((0..<count).map { UInt8($0 % 251) }))
    let store = NativeArrivalB7SiteContent(root: root), authority = Self.authority()
    try await store.stage(handle, authority: authority)
    var offset = 0
    while offset < data.count {
      let end = min(data.count, offset + 513)
      try await store.write(handle, offset: Int64(offset), bytes: data.subdata(in: offset..<end), authority: authority)
      offset = end
    }
    try await store.finish(handle, authority: authority)
    var actual = Data()
    while actual.count < count {
      actual += try await store.read(handle, offset: Int64(actual.count), maximum: 257)
    }
    #expect(actual == data)
    try await store.abandon(handle)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }
  @Test func aClaimedDigestIsNotEchoedAsVerification() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let content = NativeArrivalB7SiteContent(root: root), authority = Self.authority()
    let handle = Self.blob(Data("expected".utf8))
    try await content.stage(handle, authority: authority)
    try await content.write(handle, offset: 0, bytes: Data("tampered".utf8), authority: authority)
    await #expect(throws: (any Error).self) { try await content.finish(handle, authority: authority) }
    try await content.abandon(handle)
  }
  @Test(arguments: ["offset", "oversize", "truncated"])
  func invalidStagedWritesCannotFinish(_ defect: String) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let content = NativeArrivalB7SiteContent(root: root), authority = Self.authority(), handle = Self.blob()
    try await content.stage(handle, authority: authority)
    if defect == "truncated" {
      try await content.write(handle, offset: 0, bytes: Data([1]), authority: authority)
      await #expect(throws: (any Error).self) { try await content.finish(handle, authority: authority) }
    } else {
      let data = defect == "oversize" ? Data(repeating: 0, count: CloudArrivalBundle.readBufferBytes + 1) : Data([1])
      await #expect(throws: (any Error).self) { try await content.write(handle, offset: defect == "offset" ? 1 : 0, bytes: data, authority: authority) }
    }
    try await content.abandon(handle)
  }
  @Test func attachmentStopRemovesOwnedStagesAndRefusesNewWork() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let content = NativeArrivalB7SiteContent(root: root), authority = Self.authority(), handle = Self.blob()
    try await content.stage(handle, authority: authority)
    authority.invalidate()
    try await content.stop()
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    await #expect(throws: (any Error).self) { try await content.stage(Self.blob(), authority: authority) }
  }
  @Test func anAlteredImmutableHandleCannotAbandonTheOriginalStage() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let content = NativeArrivalB7SiteContent(root: root)
    let authority = Self.authority()
    let data = Data([0, 1, 2, 253, 254, 255])
    let handle = Self.blob(data)
    let altered = Site.Handle(id: handle.id, bytes: handle.bytes, sha256: String(repeating: "0", count: 64))
    try await content.stage(handle, authority: authority)
    await #expect(throws: (any Error).self) { try await content.abandon(altered) }
    try await content.write(handle, offset: 0, bytes: data, authority: authority)
    try await content.finish(handle, authority: authority)
    #expect(try await content.read(handle, offset: 0, maximum: data.count) == data)
    try await content.abandon(handle)
  }
  @Test func changingFinishedContentIsDetectedBeforeItCanBeRead() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let content = NativeArrivalB7SiteContent(root: root)
    let authority = Self.authority()
    let data = Data([0, 1, 2, 253, 254, 255])
    let handle = Self.blob(data)
    try await content.stage(handle, authority: authority)
    try await content.write(handle, offset: 0, bytes: data, authority: authority)
    try await content.finish(handle, authority: authority)
    let writer = try FileHandle(forWritingTo: root.appendingPathComponent(handle.id.uuidString.lowercased()))
    try writer.write(contentsOf: Data([1, 1, 2, 253, 254, 255]))
    try writer.synchronize()
    try writer.close()
    await #expect(throws: (any Error).self) { try await content.read(handle, offset: 0, maximum: data.count) }
    try await content.abandon(handle)
  }
  @Test @MainActor func realBridgeRefusesLogicalExportBeforeAnyWebKitOrFetchAccess() async throws {
    let calls = Mutex(0)
    let bridge = NativeBrowserDataBridge(tabs: NativeBrowserTabs(persist: false), authorizeFetch: { _, _, _ in calls.withLock { $0 += 1 } })
    await #expect(throws: BackendArrivalB7Failure.unavailable("WebKit.logicalOriginSchemaValuesAndKeyGenerator")) {
      try await bridge.arrivalB7CaptureSiteValues(profileID: "default", lifetime: .init())
    }
    #expect(calls.withLock { $0 } == 0)
  }
}

/// Native logical operation fixture: stage and commit are real temporary owner files. Readback
/// decodes bytes independently. The production bridge supplies no substitute for this fixture.
@MainActor
private final class B7LogicalSiteFixture: NativeArrivalB7SiteValues.Owner {
  typealias Site = NativeArrivalB7SiteValues
  let root: URL
  private struct Stage { let incoming: Site.Snapshot
  let prior: Site.Snapshot
  let file: URL }
  private var stages: [UUID: Stage] = [:]
  var failure: String?
  var changeDuringStage = false
  var pause: B7SitePause?
  private(set) var finalCommits = 0
  private(set) var abandons = 0
  let launches = 0
  let downloadStarts = 0
  var activeStages: Int { stages.count }
  private var currentFile: URL { root.appendingPathComponent("logical-owner.json") }
  init(root: URL, initial: Site.Snapshot? = nil) throws {
    self.root = root
    if let initial { try NativeArrivalB7OwnerFile.write(JSONEncoder().encode(initial), to: currentFile) }
  }
  func capture(profileID: String) async throws -> Site.Snapshot {
    guard let bytes = try NativeArrivalB7OwnerFile.read(currentFile) else { throw BackendArrivalB7Failure.damagedOwner }
    let actual = try JSONDecoder().decode(Site.Snapshot.self, from: bytes)
    guard actual.profileID == profileID else { throw BackendArrivalB7Failure.invalidContent }
    return actual
  }
  func stage(_ snapshot: Site.Snapshot, expectedRevision: String) async throws -> UUID {
    let prior = try await capture(profileID: snapshot.profileID)
    guard !changeDuringStage, prior.revision == expectedRevision else { throw BackendArrivalB7Failure.staleRevision }
    let id = UUID(), file = root.appendingPathComponent(id.uuidString + ".stage")
    stages[id] = Stage(incoming: snapshot, prior: prior, file: file)
    return id
  }
  func write(_ stage: UUID, authority: BackendArrivalW5Browser.Authority, admission: BackendArrivalB7ProfileAdmission) async throws {
    guard let value = stages[stage] else { throw BackendArrivalB7Failure.invalidContent }
    if let pause { await pause.suspend() }
    if failure == "echo-without-write" { return }
    var snapshot = value.incoming
    if let failure {
      let source = snapshot.origins[0]
      var databases = source.databases
      if failure == "missing-schema" { databases = [] }
      if failure == "missing-blob" {
        let database = databases[0], store = database.stores[0], row = store.rows[0]
        let nodes = row.value.nodes.map { node -> Site.Node in
          if case .blob = node { return .object([]) }
          return node
        }
        let newStore = Site.Store(name: store.name, keyPath: store.keyPath, autoIncrement: store.autoIncrement,
          nextGeneratedKey: store.nextGeneratedKey, indexes: store.indexes,
          rows: [.init(key: row.key, value: .init(root: row.value.root, nodes: nodes))])
        databases = [.init(name: database.name, version: database.version, stores: [newStore])]
      }
      let changed = Site.Origin(origin: source.origin,
        localStorage: failure == "names-only" ? [] : source.localStorage, databases: databases)
      snapshot = .init(profileID: snapshot.profileID, revision: snapshot.revision, origins: [changed], complete: true, unsupported: [])
    }
    try admission.withMutation { try NativeArrivalB7OwnerFile.write(JSONEncoder().encode(snapshot), to: value.file) }
  }
  func readback(_ stage: UUID) async throws -> Site.Snapshot {
    guard let value = stages[stage] else { throw BackendArrivalB7Failure.invalidContent }
    if failure == "echo-without-write" { return value.incoming }
    guard let bytes = try NativeArrivalB7OwnerFile.read(value.file) else { throw BackendArrivalB7Failure.damagedOwner }
    return try JSONDecoder().decode(Site.Snapshot.self, from: bytes)
  }
  func finish(_ stage: UUID, authority: BackendArrivalW5Browser.Authority, admission: BackendArrivalB7ProfileAdmission) throws {
    guard let value = stages[stage] else { throw BackendArrivalB7Failure.invalidContent }
    if failure == "echo-without-write" { return }
    guard let bytes = try NativeArrivalB7OwnerFile.read(value.file) else { throw BackendArrivalB7Failure.damagedOwner }
    try admission.withMutation {
      try NativeArrivalB7OwnerFile.write(bytes, to: currentFile)
      finalCommits += 1
    }
  }
  func complete(_ stage: UUID) async throws {
    guard let value = stages.removeValue(forKey: stage) else { throw BackendArrivalB7Failure.invalidContent }
    if FileManager.default.fileExists(atPath: value.file.path) { try FileManager.default.removeItem(at: value.file) }
  }
  func abandon(_ stage: UUID) async throws {
    guard let value = stages.removeValue(forKey: stage) else { return }
    try NativeArrivalB7OwnerFile.write(JSONEncoder().encode(value.prior), to: currentFile)
    if FileManager.default.fileExists(atPath: value.file.path) { try FileManager.default.removeItem(at: value.file) }
    abandons += 1
  }
}

private actor B7SitePause {
  private var waiter: CheckedContinuation<Void, Never>?
  private var notice: CheckedContinuation<Void, Never>?
  private var started = false
  func suspend() async {
    started = true
    notice?.resume()
    notice = nil
    await withCheckedContinuation { waiter = $0 }
  }
  func entered() async { if !started { await withCheckedContinuation { notice = $0 } } }
  func resume() { waiter?.resume()
  waiter = nil }
}
