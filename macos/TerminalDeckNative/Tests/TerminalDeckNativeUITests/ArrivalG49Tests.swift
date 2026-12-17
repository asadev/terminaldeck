import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written only. All filesystem and crypto owners below use disposable paths
/// and synthetic keys. No provider, app instance, account or Keychain is opened.
final class ArrivalG49Tests: XCTestCase, @unchecked Sendable {
  private typealias Settings = BackendArrivalAISettings
  private typealias Keeper = BackendArrivalSettingsKeeper

  private struct Cipher: BackendAccountVaultCipher {
    let key = SymmetricKey(data: Data(repeating: 0x39, count: 32))
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data {
      guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw CloudFailure.unavailable }
      return combined
    }
    func decrypt(_ blob: Data) throws -> String {
      String(decoding: try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: key), as: UTF8.self)
    }
  }

  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return Data(repeating: storageClass == .secrets ? 0x67 : 0x42, count: 32)
    }
  }

  private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func add(_ event: String) { lock.withLock { events.append(event) } }
    var values: [String] { lock.withLock { events } }
  }

  private actor IndexParts: ArrivalReceivePartPort {
    let author: CloudPublicJWK
    private var header: ArrivalDescriptor?
    private var parts: [Int: Data] = [:]
    init(author: CloudPublicJWK) { self.author = author }
    func accept(_ part: ArrivalPart, bytes: Data) { parts[part.n] = bytes }
    func finish(_ descriptor: ArrivalDescriptor) { header = descriptor }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let header, header.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(header),
        descriptor: header, authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard descriptor == header, let bytes = parts[partNumber] else { throw ArrivalFailure.unavailable }
      return bytes
    }
  }

  private struct IndexTrust: ArrivalReceiveTrustPort {
    let device: String
    let key: CloudPublicJWK
    func authorKey(deviceId: String) async throws -> CloudPublicJWK {
      guard deviceId == device else { throw ArrivalFailure.identityMismatch }
      return key
    }
  }

  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
  }

  private func publication(entries: [ArrivalEntry], subject: String, device: String,
    committedAt: Int64? = 100) async throws -> ArrivalVerifiedIndex {
    let key = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
    let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["ai-settings"], complete: true)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero], scanComplete: true,
      kindRoots: .init(.object([])), counts: .init(.object([])), bytes: inventory.bytes)
    var lines = [try CloudArrivalWire.encode(header)]
    for entry in CloudArrivalAccountCatalog.ordered(entries) { lines.append(try CloudArrivalWire.encode(entry)) }
    let encoded = lines.reduce(into: Data()) { $0.append($1); $0.append(10) }
    let parts = IndexParts(author: publicKey)
    let signer: CloudSyncSigner = { bytes in CloudSecretsCrypto.encode(try key.signature(for: bytes).rawRepresentation) }
    let bundle = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "ai-settings", storageClass: .brain,
      keyEpoch: 1, createdBy: device, createdAt: 7, format: CloudArrivalWire.indexFormat))
    let rootKey = try await Unlock().rootKey(storageClass: .brain, keyEpoch: 1)
    let descriptor = try await bundle.sealIndex(rootKey: rootKey, signer: signer,
      read: { offset, count in
        guard offset < encoded.count else { return Data() }
        return encoded.subdata(in: Int(offset)..<min(encoded.count, Int(offset) + count))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
      emit: { part, bytes in await parts.accept(part, bytes: bytes) })
    await parts.finish(descriptor)
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "unsigned")
    let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: subject, request: request))
    let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(1), descriptorHash: request.descriptorHash,
      indexBundleIds: request.indexBundleIds, inventory: inventory, createdBy: device, signature: signature,
      publisherSignPublicJwk: publicKey, committedAt: committedAt)
    let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: IndexTrust(device: device, key: publicKey),
      unlock: Unlock(), placement: NoPlacement())
    return try await receiver.readAccountCatalog(answer)
  }

  private struct Fixture: Sendable {
    let root: URL
    let home: URL
    let target: URL
    let paths: BackendArrivalPaths
    let account: CloudArrivalWriteLifetime
    let authority: BackendArrivalW4AI.Authority
    let settings: BackendAGSStore
    let gate: BackendArrivalB1FileAuthority.Exclusion
    let files: BackendArrivalB1FileAuthority
    let sourceId = "settings-fixture"

    init() throws {
      let root = Bundle(for: ArrivalG49Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG49-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
      let home = root.appendingPathComponent("home", isDirectory: true)
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: home.path)])
      let target = home.appendingPathComponent("settings.json")
      let account = CloudArrivalWriteLifetime()
      let authority = BackendArrivalW4AI.Authority(subject: UUID().uuidString.lowercased(), deviceId: UUID().uuidString.lowercased(),
        lifetime: account, check: {})
      let gate = BackendArrivalB1FileAuthority.Exclusion()
      let binding = BackendArrivalB1FileAuthority.Binding(roots: [home], exclusion: gate, account: account, attachment: CloudArrivalWriteLifetime(),
        resolveDestination: { entry in
          guard entry.kind == "ai-settings", let path = entry.path, try paths.project(path) == target.path else { throw ArrivalFailure.identityMismatch }
          return target
        }, validateEntry: { entry in
          guard let entry else { return }
          guard entry.kind == "ai-settings", let path = entry.path, try paths.project(path) == target.path else { throw ArrivalFailure.identityMismatch }
        }, check: { try authority.checkSynchronous() })
      self.root = root; self.home = home; self.target = target; self.paths = paths
      self.account = account; self.authority = authority; self.gate = gate
      self.settings = BackendAGSStore(persistence: try .init(directory: root.appendingPathComponent("owner"), ownership: .exclusive), cipher: Cipher())
      self.files = BackendArrivalB1FileAuthority(locks: .init(directory: root.appendingPathComponent("locks")),
        source: { id in
          guard id == "settings-fixture" else { throw ArrivalFailure.unavailable }
          return binding
        }, destination: { entry, file in
          guard entry.recordId == "settings-fixture", file == target else { throw ArrivalFailure.identityMismatch }
          return binding
        }, repository: { _, _ in throw ArrivalFailure.unavailable })
      try self.files.registerArrivalOwner(sourceId: sourceId, binding: binding)
    }

    func reopen() throws -> BackendAGSStore {
      BackendAGSStore(persistence: try .init(directory: root.appendingPathComponent("owner"), ownership: .exclusive), cipher: Cipher())
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
    func record(_ bytes: Data = Data("{\"model\":\"chosen\",\"permissions\":\"ask\"}".utf8),
      asset: Bool = false, previous: [Settings.Record] = []) async throws -> Settings.Record {
      let source = Settings.Source(id: sourceId, provider: "codex", profileId: "inactive-profile",
        file: try paths.export(target.path), format: asset ? .asset : .json, role: asset ? .asset : .settings)
      let snapshot = try await Settings.capture(previous: previous, by: authority.deviceId, at: 7,
        ports: .init(inventory: { .init(sources: [source], complete: true) }, read: { _ in bytes },
          disposition: { _ in .active }, lock: { "fixture-seal-" + CloudSecretsCrypto.hash($0.bytes) },
          asset: { _ in .init(secretRef: "asset-fixture", rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes)) }, paths: paths))
      return try XCTUnwrap(snapshot.records.first)
    }
    func entry(_ record: Settings.Record, parents: [String] = [], modifiedAt: Int64 = 7) throws -> ArrivalEntry {
      let bytes = try CloudWire.canonical(record)
      return .init(kind: "ai-settings", recordId: record.recordId, projectId: nil, rootId: nil,
        versionId: UUID().uuidString.lowercased(), parents: parents, originDeviceId: authority.deviceId, modifiedAt: modifiedAt,
        storageClass: .brain, keyEpoch: 1, platforms: [.macos], path: record.files.first,
        payloadType: "ai-settings-2", payload: try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count),
        rawBytes: try ArrivalCounter(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes),
        normalizedSha256: record.normalizedSha256, slices: [])
    }
    func remember(_ original: Settings.OwnedOriginal, store: BackendAGSStore? = nil) async throws {
      let owner = store ?? settings
      let revision = try await owner.currentRevision()
      try await owner.arrivalRememberOriginal(original, subject: authority.subject, authority: authority, expectedRevision: revision)
    }
    func content(_ entry: ArrivalEntry) -> ArrivalPinnedRangeStage.Original {
      .init(sourceId: sourceId, originalId: entry.versionId, rawBytes: entry.rawBytes.value,
        rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func current(_ original: Settings.OwnedOriginal, bytes: Data, publication: ArrivalVerifiedIndex? = nil) -> Keeper.Current {
      .init(original: original, pinned: .init(sourceId: sourceId, originalId: original.entry.versionId,
        rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .brain, keyEpoch: 1),
        name: "Codex settings", place: "Inactive profile", publication: publication)
    }
    func access(_ inventory: Keeper.Inventory,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    ) throws -> Keeper.Access {
      try .init(settings: settings, subject: authority.subject, lifetime: account, authority: authority, inventory: { inventory }, read: read)
    }
    func stage(_ original: ArrivalPinnedRangeStage.Original, bytes: Data,
      name: String = "ranges") async throws -> (ArrivalPinnedRangeStage, String) {
      let stage = try ArrivalPinnedRangeStage(directory: root.appendingPathComponent(name), subject: authority.subject,
        unlock: Unlock(), lifetime: account)
      let id = try await stage.begin(original)
      var offset = 0
      while offset < bytes.count {
        let end = min(bytes.count, offset + CloudArrivalBundle.readBufferBytes)
        try await stage.accept(stageId: id, offset: Int64(offset), bytes: bytes.subdata(in: offset..<end))
        offset = end
      }
      let accepted = try await stage.finish(stageId: id)
      XCTAssertEqual(accepted, original)
      return (stage, id)
    }
  }

  private func refused<T>(_ operation: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await operation(); XCTFail("Expected refusal", file: file, line: line) }
    catch { }
  }

  func testFirstAdmissionPersistsAuthenticFieldIdentityAcrossReopen() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(original)
    let reopened = try f.reopen(); try await reopened.start()
    let back = try await reopened.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
    XCTAssertEqual(back, original)
    XCTAssertEqual(back?.fieldOriginals?["/model"]?.versionId, entry.versionId)
    XCTAssertEqual(back?.fieldOriginals?["/permissions"]?.originDeviceId, entry.originDeviceId)
    let raw = try Data(contentsOf: f.root.appendingPathComponent("owner/ags-settings.json"))
    XCTAssertFalse(String(decoding: raw, as: UTF8.self).contains("chosen"))
  }

  func testImportedPerFieldParentsAndAuthorsSurviveReopenWithoutReauthoring() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), parent = UUID().uuidString.lowercased(), fieldParent = UUID().uuidString.lowercased()
    let entry = try f.entry(record, parents: [parent])
    var fields: [String: Settings.FieldOriginal] = [:]
    for (pointer, field) in record.fields {
      fields[pointer] = .init(versionId: UUID().uuidString.lowercased(), parents: [fieldParent], originDeviceId: UUID().uuidString.lowercased(),
        modifiedAt: 2, fieldSHA256: CloudSecretsCrypto.hash(try CloudWire.canonical(field)))
    }
    let original = try Settings.OwnedOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, fieldOriginals: fields)
    try await f.remember(original)
    let reopened = try f.reopen(); try await reopened.start()
    let back = try await reopened.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
    XCTAssertEqual(back?.fieldOriginals, fields)
    XCTAssertEqual(back?.entry.parents, [parent])
    XCTAssertEqual(back?.fieldOriginals?["/model"]?.parents, [fieldParent])
  }

  func testLegacyUnknownFieldProvenanceRemainsUnknown() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record)
    let legacy = try Settings.OwnedOriginal(record: record, entry: entry, diskSHA256: record.rawSha256)
    let bytes = try JSONEncoder().encode(legacy)
    let reopened = try JSONDecoder().decode(Settings.OwnedOriginal.self, from: bytes)
    let child = try f.entry(record, parents: [entry.versionId], modifiedAt: 1)
    let derived = try Settings.localOriginal(record: record, entry: child, diskSHA256: record.rawSha256, previous: reopened)
    XCTAssertNil(derived.fieldOriginals)
    XCTAssertEqual(derived.entry.modifiedAt, 1)
  }

  func testChangedFieldUsesAuthoredDescendantWhileUnchangedFieldKeepsItsOriginal() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let a = try await f.record(), first = try f.entry(a)
    let original = try Settings.localOriginal(record: a, entry: first, diskSHA256: a.rawSha256, previous: nil)
    let b = try await f.record(Data("{\"model\":\"next\",\"permissions\":\"ask\"}".utf8), previous: [a])
    let child = try f.entry(b, parents: [first.versionId], modifiedAt: 1)
    let replacement = try Settings.localOriginal(record: b, entry: child, diskSHA256: b.rawSha256, previous: original)
    XCTAssertEqual(replacement.fieldOriginals?["/permissions"], original.fieldOriginals?["/permissions"])
    XCTAssertEqual(replacement.fieldOriginals?["/model"]?.versionId, child.versionId)
    XCTAssertEqual(replacement.fieldOriginals?["/model"]?.parents, [first.versionId])
    XCTAssertEqual(replacement.fieldOriginals?["/model"]?.modifiedAt, 1)
  }

  func testUnrelatedEntryCannotClaimKnownLocalFieldAncestry() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record)
    let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    XCTAssertThrowsError(try Settings.localOriginal(record: record, entry: f.entry(record), diskSHA256: record.rawSha256, previous: original))
  }

  func testDecodedFieldAssociationCannotNameDifferentFieldBytes() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record)
    let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    var fields = try XCTUnwrap(json["fieldOriginals"] as? [String: [String: Any]])
    fields["/model"]?["fieldSHA256"] = String(repeating: "0", count: 64)
    json["fieldOriginals"] = fields
    let invalid = try JSONSerialization.data(withJSONObject: json)
    XCTAssertThrowsError(try JSONDecoder().decode(Settings.OwnedOriginal.self, from: invalid))
  }

  func testOriginalReplayIsIdempotentAndAnotherOriginalCannotOverwriteIt() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(original)
    let revision = try await f.settings.currentRevision()
    try await f.remember(original)
    let after = try await f.settings.currentRevision()
    XCTAssertEqual(after, revision)
    let different = try Settings.localOriginal(record: record, entry: f.entry(record), diskSHA256: record.rawSha256, previous: nil)
    await refused { try await f.remember(different) }
    let retained = try await f.settings.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
    XCTAssertEqual(retained, original)
  }

  func testTrueZeroInventoryAndIncompleteInventoryAreDifferent() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let events = Events()
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data = { _, _, _ in
      events.add("unexpected range"); throw ArrivalFailure.unavailable
    }
    let zero = Keeper.manual(try f.access(.init(current: [], complete: true), read: read))
    let rows = try await zero.contents()
    XCTAssertTrue(rows.isEmpty)
    let failed = Keeper.manual(try f.access(.init(current: [], complete: false), read: read))
    await refused { try await failed.contents() }
    XCTAssertTrue(events.values.isEmpty)
  }

  func testCurrentManualReadUsesRealPinnedRangesAndReturnsOnlyPortableProjection() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(owned)
    let bytes = try CloudWire.canonical(record), current = f.current(owned, bytes: try CloudWire.canonical(record))
    let (stage, id) = try await f.stage(current.pinned, bytes: bytes)
    let access = try f.access(.init(current: [current], complete: true), read: { _, offset, count in
      try await stage.read(stageId: id, offset: offset, maximumBytes: count)
    })
    let manual = Keeper.manual(access), rows = try await manual.contents()
    let row = try XCTUnwrap(rows.first)
    let opened = try await manual.open(row.id, nil)
    XCTAssertEqual(opened, record.document)
    XCTAssertTrue(row.canOpen)
    XCTAssertEqual(row.standing, .notSent)
    XCTAssertFalse(row.canRemove)
    XCTAssertFalse(row.canPutBack)
    let owners = try await manual.owners()
    XCTAssertTrue(owners.isEmpty)
    await stage.drain()
  }

  func testWrongAccountInventoryRefusesBeforeOpeningRanges() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(owned)
    let current = f.current(owned, bytes: try CloudWire.canonical(record)), events = Events()
    await refused {
      let access = try Keeper.Access(settings: f.settings, subject: UUID().uuidString.lowercased(), lifetime: f.account, authority: f.authority,
        inventory: { .init(current: [current], complete: true) }, read: { _, _, _ in events.add("read"); return Data() })
      return try await Keeper.manual(access).contents()
    }
    XCTAssertTrue(events.values.isEmpty)
  }

  func testCurrentReadRefusesCorruptedRangesInsteadOfEchoingDescriptorHash() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(owned)
    let bytes = try CloudWire.canonical(record), current = f.current(owned, bytes: bytes)
    let access = try f.access(.init(current: [current], complete: true), read: { _, offset, count in
      Data(repeating: 0x2e, count: min(count, bytes.count - Int(offset)))
    })
    let manual = Keeper.manual(access), rows = try await manual.contents()
    let row = try XCTUnwrap(rows.first)
    await refused { try await manual.open(row.id, nil) }
  }

  func testAssetReferenceAndPinnedOriginalPersistInsideEncryptedAGS() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let bytes = Data([0, 0xff, 3, 6]), record = try await f.record(bytes, asset: true), entry = try f.entry(record)
    let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let association = Settings.AssetOriginal(reference: "asset-fixture", pinned: pinned)
    let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256,
      previous: nil, assetOriginal: association)
    try await f.remember(original)
    let reopened = try f.reopen(); try await reopened.start()
    let back = try await reopened.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
    XCTAssertEqual(back?.assetOriginal, association)
    let wrong = Settings.AssetOriginal(reference: "another-asset", pinned: pinned)
    XCTAssertThrowsError(try Settings.OwnedOriginal(record: record, entry: entry,
      diskSHA256: record.rawSha256, assetOriginal: wrong))
  }

  func testAssetStreamsFromRealPinnedStageAndDestinationIsIndependentlyReadBack() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    // More than one range, with binary bytes and a non-aligned tail.
    let bytes = Data(repeating: 0x9b, count: CloudArrivalBundle.readBufferBytes * 2 + 19)
    let record = try await f.record(bytes, asset: true), entry = try f.entry(record)
    let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let (stage, id) = try await f.stage(pinned, bytes: bytes)
    let events = Events()
    let placement = Settings.AssetPlacement(record: record, destination: f.target.path, secretRef: "asset-fixture",
      expectedRevision: nil, mode: 0o600)
    let receipt = try await Keeper.placeAsset(placement, entry: entry, original: pinned, files: f.files,
      sourceId: f.sourceId, authority: f.authority, paths: f.paths, retainReplaced: { events.add("unexpected replacement") },
      read: { _, offset, count in
        XCTAssertLessThanOrEqual(count, CloudArrivalBundle.readBufferBytes)
        events.add("range")
        return try await stage.read(stageId: id, offset: offset, maximumBytes: count)
      })
    XCTAssertEqual(events.values, ["range", "range", "range"])
    XCTAssertEqual(receipt.rawBytes, Int64(bytes.count))
    XCTAssertEqual(receipt.rawSha256, CloudSecretsCrypto.hash(try Data(contentsOf: f.target)))
    XCTAssertEqual(receipt.mode, 0o600)
    try Data("outside edit".utf8).write(to: f.target)
    let observed = try Keeper.readAsset(placement, paths: f.paths, withCapture: { id, work in
      try f.files.withCapture(sourceId: id, operation: work)
    })
    XCTAssertNotEqual(observed.rawSha256, pinned.rawSha256)
    await stage.drain()
  }

  func testFailedAssetStagePreservesCurrentAndRetainedOriginal() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let old = Data("existing asset".utf8), next = Data("replacement asset".utf8)
    try old.write(to: f.target)
    let record = try await f.record(next, asset: true), entry = try f.entry(record)
    let oldPin = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(old.count), rawSha256: CloudSecretsCrypto.hash(old), storageClass: .secrets, keyEpoch: 1)
    let (kept, keptID) = try await f.stage(oldPin, bytes: old, name: "retained")
    let nextPin = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(next.count), rawSha256: CloudSecretsCrypto.hash(next), storageClass: .secrets, keyEpoch: 1)
    let events = Events()
    let placement = Settings.AssetPlacement(record: record, destination: f.target.path, secretRef: "asset-fixture",
      expectedRevision: CloudSecretsCrypto.hash(old), mode: 0o600)
    await refused {
      try await Keeper.placeAsset(placement, entry: entry, original: nextPin, files: f.files, sourceId: f.sourceId,
        authority: f.authority, paths: f.paths, retainReplaced: {
          let recovery = try await kept.read(stageId: keptID, offset: 0, maximumBytes: old.count)
          guard recovery == old else { throw ArrivalFailure.checksumMismatch }
          events.add("retained")
        }, read: { _, _, count in events.add("read"); return Data(repeating: 0x00, count: count) })
    }
    XCTAssertEqual(try Data(contentsOf: f.target), old)
    XCTAssertEqual(events.values, ["retained", "read"])
    let recovery = try await kept.read(stageId: keptID, offset: 0, maximumBytes: old.count)
    XCTAssertEqual(recovery, old)
    let files = try FileManager.default.contentsOfDirectory(atPath: f.home.path)
    XCTAssertFalse(files.contains(where: { $0.hasPrefix(".arrival-settings-") }))
    await kept.drain()
  }

  func testFailedRetentionPreventsAnyAssetSourceReadOrReplacement() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let old = Data("keep me".utf8), next = Data("new".utf8)
    try old.write(to: f.target)
    let record = try await f.record(next, asset: true), entry = try f.entry(record), events = Events()
    let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(next.count), rawSha256: CloudSecretsCrypto.hash(next), storageClass: .secrets, keyEpoch: 1)
    let placement = Settings.AssetPlacement(record: record, destination: f.target.path, secretRef: "asset-fixture",
      expectedRevision: CloudSecretsCrypto.hash(old), mode: 0o600)
    await refused {
      try await Keeper.placeAsset(placement, entry: entry, original: pinned, files: f.files, sourceId: f.sourceId,
        authority: f.authority, paths: f.paths, retainReplaced: { throw ArrivalFailure.unavailable },
        read: { _, _, _ in events.add("read"); return next })
    }
    XCTAssertEqual(try Data(contentsOf: f.target), old)
    XCTAssertTrue(events.values.isEmpty)
  }

  func testEveryFinalAttachmentAndAccountFenceRefusesAssetCommitAfterLastRange() async throws {
    // Three expanded cases: the account, W4 attachment, and S15 attachment.
    for cancelled in ["account", "settings attachment", "keys attachment"] {
      let f = try Fixture(); defer { try? f.remove() }
      let keysAttachment = CloudArrivalWriteLifetime()
      let next = Data("new asset".utf8), record = try await f.record(next, asset: true), entry = try f.entry(record)
      let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
        rawBytes: Int64(next.count), rawSha256: CloudSecretsCrypto.hash(next), storageClass: .secrets, keyEpoch: 1)
      let placement = Settings.AssetPlacement(record: record, destination: f.target.path, secretRef: "asset-fixture",
        expectedRevision: nil, mode: 0o600)
      await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.account, attachment: keysAttachment)) {
        await refused {
          try await Keeper.placeAsset(placement, entry: entry, original: pinned, files: f.files, sourceId: f.sourceId,
            authority: f.authority, paths: f.paths, retainReplaced: { }, read: { _, _, _ in
              switch cancelled {
              case "account": f.account.invalidate()
              case "settings attachment": f.authority.stop()
              default: keysAttachment.invalidate()
              }
              return next
            })
        }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path), cancelled)
      let names = try FileManager.default.contentsOfDirectory(atPath: f.home.path)
      XCTAssertFalse(names.contains(where: { $0.hasPrefix(".arrival-settings-") }), cancelled)
    }
  }

  func testWrongKeyAccountRefusesBeforeAssetRetentionAndRead() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let next = Data("asset".utf8), record = try await f.record(next, asset: true), entry = try f.entry(record)
    let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(next.count), rawSha256: CloudSecretsCrypto.hash(next), storageClass: .secrets, keyEpoch: 1)
    let placement = Settings.AssetPlacement(record: record, destination: f.target.path, secretRef: "asset-fixture",
      expectedRevision: nil, mode: 0o600), events = Events()
    await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())) {
      await refused {
        try await Keeper.placeAsset(placement, entry: entry, original: pinned, files: f.files, sourceId: f.sourceId,
          authority: f.authority, paths: f.paths, retainReplaced: { events.add("retained") },
          read: { _, _, _ in events.add("read"); return next })
      }
    }
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path))
  }

  func testReservedFileMutationRejectsWrongTargetAndExpectedBytes() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let bytes = Data("{\"model\":\"before\"}".utf8)
    try bytes.write(to: f.target)
    let record = try await f.record(bytes), entry = try f.entry(record), events = Events()
    try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
      destination: f.target, expected: bytes, paths: f.paths, authority: f.authority) {
      XCTAssertThrowsError(try Settings.withCurrentFileMutation(at: f.home.appendingPathComponent("other"), expected: bytes) {
        events.add("wrong target")
      })
      XCTAssertThrowsError(try Settings.withCurrentFileMutation(at: f.target, expected: nil) { events.add("wrong revision") })
    }
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertEqual(try Data(contentsOf: f.target), bytes)
  }

  func testOrdinaryWriterExcludesSettingsReservationAndReleaseDrainsIt() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record), events = Events()
    await f.gate.enterOrdinary()
    await refused {
      try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
        destination: f.target, expected: nil, paths: f.paths, authority: f.authority) { events.add("unexpected") }
    }
    f.gate.left()
    try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
      destination: f.target, expected: nil, paths: f.paths, authority: f.authority) {
      try Settings.withCurrentFileMutation(at: f.target, expected: nil) { try Data("created".utf8).write(to: f.target) }
    }
    await f.gate.enterOrdinary()
    f.gate.left()
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertEqual(try Data(contentsOf: f.target), Data("created".utf8))
  }

  func testHookCommitReachesSameAGSFileAndPendingTransaction() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let old = Data("{\"model\":\"before\",\"permissions\":\"ask\"}".utf8)
    try old.write(to: f.target)
    let record = try await f.record(old), oldEntry = try f.entry(record)
    let admitted = try Settings.localOriginal(record: record, entry: oldEntry, diskSHA256: CloudSecretsCrypto.hash(old), previous: nil)
    try await f.remember(admitted)
    let next = Data("{\"model\":\"after\",\"permissions\":\"ask\"}".utf8)
    let nextRecord = try await f.record(next, previous: [record]), nextEntry = try f.entry(nextRecord, parents: [oldEntry.versionId])
    let placement = Settings.Placement(record: nextRecord, destination: f.target.path, bytes: next,
      mode: 0o600, expectedRevision: CloudSecretsCrypto.hash(old)), events = Events()
    let rawOriginal = try XCTUnwrap(nextRecord.original)
    let material = BackendArrivalKeys.Sealed(reference: rawOriginal.reference, rawBytes: Int64(next.count), rawSha256: CloudSecretsCrypto.hash(next))
    try await f.settings.arrivalAcceptMetadata(entry: nextEntry, material: [rawOriginal.reference: material], projection: nil, authority: f.authority)
    try await BackendAISetupKeeper.arrivalCommit(placement, expected: old, entry: nextEntry, settings: f.settings,
      files: f.files, sourceId: f.sourceId, paths: f.paths, authority: f.authority, retain: { original in
        XCTAssertEqual(original, admitted)
        events.add("retained before write")
        XCTAssertEqual(try Data(contentsOf: f.target), old)
      })
    XCTAssertEqual(events.values, ["retained before write"])
    XCTAssertEqual(try Data(contentsOf: f.target), next)
    let reopened = try f.reopen(); try await reopened.start()
    let back = try await reopened.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
    XCTAssertEqual(back?.entry, nextEntry)
    XCTAssertEqual(back?.diskSHA256, CloudSecretsCrypto.hash(next))
  }

  func testSettingsFileCASRefusesOutsideEditMadeDuringReservedPreparation() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let old = Data("before".utf8); try old.write(to: f.target)
    let record = try await f.record(), entry = try f.entry(record), events = Events()
    try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
      destination: f.target, expected: old, paths: f.paths, authority: f.authority) {
      try Data("Finder edit".utf8).write(to: f.target)
      XCTAssertThrowsError(try Settings.withCurrentFileMutation(at: f.target, expected: old) { events.add("write") })
    }
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertEqual(try Data(contentsOf: f.target), Data("Finder edit".utf8))
  }

  func testLegacyFileCallbackMustInvokeExactlyOnceAndCanReturnOptionalNil() throws {
    let authority = BackendArrivalW4AI.Authority(subject: UUID().uuidString.lowercased(), deviceId: UUID().uuidString.lowercased(),
      lifetime: CloudArrivalWriteLifetime(), check: {})
    let file = URL(fileURLWithPath: "/synthetic/no-file-access"), events = Events()
    try BackendArrivalW4AI.$mutationAuthority.withValue(authority) {
      try Settings.$fileMutation.withValue({ _, _, _ in }) {
        XCTAssertThrowsError(try Settings.withCurrentFileMutation(at: file, expected: nil) { events.add("write") })
      }
      try Settings.$fileMutation.withValue({ _, _, work in try work(); try work() }) {
        XCTAssertThrowsError(try Settings.withCurrentFileMutation(at: file, expected: nil) { events.add("write") })
      }
      let answer: Int? = try Settings.$fileMutation.withValue({ _, _, work in try work() }) {
        try Settings.withCurrentFileMutation(at: file, expected: nil) { nil as Int? }
      }
      XCTAssertNil(answer)
    }
    XCTAssertEqual(events.values, ["write"])
  }

  func testStoppedManualAccessDoesNotEnumerateOrReadOwner() async throws {
    // Both the account and this settings attachment must remain current.
    for cancelled in ["account", "attachment"] {
      let f = try Fixture(); defer { try? f.remove() }
      let events = Events()
      let access = try Keeper.Access(settings: f.settings, subject: f.authority.subject, lifetime: f.account, authority: f.authority,
        inventory: { events.add("inventory"); return .init(current: [], complete: true) },
        read: { _, _, _ in events.add("range"); return Data() })
      if cancelled == "account" { f.account.invalidate() } else { f.authority.stop() }
      await refused { try await Keeper.manual(access).contents() }
      XCTAssertTrue(events.values.isEmpty, cancelled)
    }
  }

  func testStageDrainDoesNotStopAnotherStageOrAnAGSSubscription() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let bytes = Data("retained asset".utf8)
    let pinned = ArrivalPinnedRangeStage.Original(sourceId: "protected-assets", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let (one, first) = try await f.stage(pinned, bytes: bytes, name: "one")
    let (two, second) = try await f.stage(pinned, bytes: bytes, name: "two")
    let subscription = await f.settings.arrivalObservation()
    await one.drain()
    await refused { try await one.read(stageId: first, offset: 0, maximumBytes: bytes.count) }
    let other = try await two.read(stageId: second, offset: 0, maximumBytes: bytes.count)
    XCTAssertEqual(other, bytes)
    await subscription.cancel()
    var iterator = subscription.events.makeAsyncIterator()
    let ended = await iterator.next()
    XCTAssertNil(ended)
    await two.drain()
  }

  func testMissingCustodySupplierIsInertBeforeOpeningAnUnstartedAGSStore() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    await refused { try await Keeper.access(settings: f.settings, lifetime: f.account) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("owner").path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path))
  }

  func testWrongAccountGrantRefusesBeforeSourceReservationOrFileRead() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record), events = Events()
    let grant = BackendArrivalB10Scope(subject: UUID().uuidString.lowercased(), revision: "original-grant",
      rpc: .init(caller: .page, ownerID: "scoped-fixture"), projects: nil, folders: [f.home.path], providers: ["codex"])
    await refused {
      try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
        destination: f.target, expected: nil, paths: f.paths, authority: f.authority, grant: grant) { events.add("write") }
    }
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("locks").path))
  }

  func testLegacyScopeSnapshotCannotCreateAFinalGrantCapability() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    let record = try await f.record(), entry = try f.entry(record), events = Events()
    let grant = BackendArrivalB10Scope(subject: f.authority.subject, revision: "unissued-snapshot",
      rpc: .init(caller: .page, ownerID: "scoped-fixture"), projects: nil, folders: [f.home.path], providers: ["codex"])
    await refused {
      try await Settings.withReservedFileMutation(files: f.files, sourceId: f.sourceId, entry: entry,
        destination: f.target, expected: nil, paths: f.paths, authority: f.authority, grant: grant) { events.add("write") }
    }
    XCTAssertTrue(events.values.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.target.path))
  }

  func testAdmissionCancellationDoesNotPersistAnOriginalForEitherLifetime() async throws {
    // Two expanded cases, both using the actual encrypted AGS writer.
    for cancelled in ["account", "attachment"] {
      let f = try Fixture(); defer { try? f.remove() }
      try await f.settings.start()
      let record = try await f.record(), entry = try f.entry(record)
      let original = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
      if cancelled == "account" { f.account.invalidate() } else { f.authority.stop() }
      await refused { try await f.remember(original) }
      let persisted = try await f.settings.arrivalOriginal(subject: f.authority.subject, recordID: record.recordId)
      XCTAssertNil(persisted)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("owner/ags-settings.json").path))
    }
  }

  func testSignedCurrentMembershipIsRequiredBeforeManualRowClaimsCloudPresence() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
    try await f.remember(owned)
    let verified = try await publication(entries: [entry], subject: f.authority.subject, device: f.authority.deviceId)
    let current = f.current(owned, bytes: try CloudWire.canonical(record), publication: verified)
    let access = try f.access(.init(current: [current], complete: true), read: { _, _, _ in throw ArrivalFailure.unavailable })
    let rows = try await Keeper.manual(access).contents()
    XCTAssertEqual(rows.first?.standing, .inCloud)
  }

  func testWrongPublicationAccountOriginalAndServiceTimeRefuseBeforeOwnerRangeRead() async throws {
    // Four expanded cases, each a real receiver-verified synthetic signed index.
    for wrong in ["account", "original", "missing committedAt", "zero committedAt"] {
      let f = try Fixture(); defer { try? f.remove() }
      try await f.settings.start()
      let record = try await f.record(), entry = try f.entry(record)
      let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256, previous: nil, contentOriginal: f.content(entry))
      try await f.remember(owned)
      let publishedEntry = try (wrong == "original" ? f.entry(record) : entry)
      let verified = try await publication(entries: [publishedEntry],
        subject: wrong == "account" ? UUID().uuidString.lowercased() : f.authority.subject, device: f.authority.deviceId,
        committedAt: wrong == "missing committedAt" ? nil : wrong == "zero committedAt" ? 0 : 100)
      let current = f.current(owned, bytes: try CloudWire.canonical(record), publication: verified), events = Events()
      let access = try f.access(.init(current: [current], complete: true), read: { _, _, _ in events.add("range"); return Data() })
      await refused { try await Keeper.manual(access).contents() }
      XCTAssertTrue(events.values.isEmpty, wrong)
    }
  }
  func testCurrentReadRejectsAnotherPinnedIdentityEvenWhenItsBytesMatch() async throws {
    let f = try Fixture(); defer { try? f.remove() }
    try await f.settings.start()
    let record = try await f.record(), entry = try f.entry(record)
    let owned = try Settings.localOriginal(record: record, entry: entry, diskSHA256: record.rawSha256,
      previous: nil, contentOriginal: f.content(entry))
    try await f.remember(owned)
    let foreign = ArrivalPinnedRangeStage.Original(sourceId: "other-owner", originalId: UUID().uuidString.lowercased(),
      rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    let current = Keeper.Current(original: owned, pinned: foreign, name: "Codex settings"), events = Events()
    let access = try f.access(.init(current: [current], complete: true), read: { _, _, _ in events.add("range"); return Data() })
    await refused { try await Keeper.manual(access).contents() }
    XCTAssertTrue(events.values.isEmpty)
  }

}
