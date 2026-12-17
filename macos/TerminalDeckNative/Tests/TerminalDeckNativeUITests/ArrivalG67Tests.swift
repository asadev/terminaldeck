import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written fixtures only. All roots, accounts, keys, receipts and range suppliers are synthetic.
@Suite(.serialized)
final class ArrivalG67Tests: Sendable {
  typealias Originals = BackendArrivalBrowserDownloadOriginals
  private static let device = "e9ee2a4e-4ebf-44b3-a50c-054942257942"
  private static let subject = "b65b96bf-80e5-4ae7-a5b0-f5217222f631"
  private static let context = NativeRPCContext(caller: .nativeApp, ownerID: "g67-owner")
  private static let tab = BackendBrowserDownloadBinding(tabID: "fixture-tab", profileID: "default",
    origin: URL(string: "https://g67.example.test/file"))

  private struct Fixture: Sendable {
    let root: URL
    let owner: BackendBrowserDownloads
    let account: CloudArrivalWriteLifetime
    let authority: BackendArrivalW5Browser.Authority
    let binding: Originals.OwnerBinding
    let pins: Pins
    let actions: ActionLog
  }

  private static func directory() throws -> URL {
    let candidate = FileManager.default.temporaryDirectory.path
    guard let actual = realpath(candidate, nil) else { throw ArrivalReceiveFailure.diskIO }
    let parent = String(cString: actual); free(actual)
    let root = URL(fileURLWithPath: parent).appendingPathComponent("arrival-g67-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private static func fixture(root existing: URL? = nil, active: Bool = true, delivered: Bool = false,
    retain: (@Sendable (ArrivalEntry, URL, CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original)? = nil,
    mutation: @escaping Originals.OwnerMutation = { _, work in try work() },
    check: @escaping @Sendable (ArrivalEntry?) throws -> Void = { _ in }) async throws -> Fixture {
    let root: URL
    if let existing { root = existing } else { root = try directory() }
    let actions = ActionLog()
    let owner = try BackendBrowserDownloads(dataRoot: root, defaultFolder: root.appendingPathComponent("Downloads"),
      applicationName: "Fixture", dependencies: .init(authorize: { _, _ in }, open: { _ in
        actions.append("open"); return .init(ok: true)
      }, reveal: { _ in actions.append("reveal"); return .init(ok: true) }, chooseFolder: { _ in
        actions.append("choose"); return ""
      }, deliver: { _ in actions.append("network"); return delivered ? .delivered(path: "/remote/receipt.txt") : .failed(message: "fixture") }))
    try await owner.restore(context: context)
    let account = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    let pins = Pins(root: root.appendingPathComponent("protected-range-fixture"))
    let files = BackendArrivalB1FileAuthority(locks: .init(directory: root.appendingPathComponent("writer-locks")),
      source: { _ in throw ArrivalFailure.unavailable }, destination: { _, _ in throw ArrivalFailure.unavailable },
      repository: { _, _ in throw ArrivalFailure.unavailable })
    let port = Originals.ContentPort(retain: retain ?? { entry, source, lifetime in
      try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source, lifetime: lifetime) { read in
        try await pins.pin(entry, read: read)
      }
    }, read: { try await pins.read($0, offset: $1, maximum: $2) })
    let binding = Originals.OwnerBinding(subject: subject, deviceID: device, keyEpoch: 2, roots: [root],
      authority: authority, files: files, port: port, withOwnerMutation: mutation, check: check)
    if active { try await owner.arrivalAttachOwner(binding) }
    return .init(root: root, owner: owner, account: account, authority: authority, binding: binding,
      pins: pins, actions: actions)
  }

  private static func download(_ fixture: Fixture, data: Data = Data("download-original".utf8)) async throws -> BackendBrowserDownloads.TransportTicket {
    let ticket = try await fixture.owner.begin(context: context, binding: tab, suggested: "receipt.txt",
      source: URL(string: "https://g67.example.test/receipt"), expected: Int64(data.count), cancel: {})
    try data.write(to: ticket.stagingURL)
    try await fixture.owner.finish(ticket)
    return ticket
  }

  private static func entry(data: Data, type: BackendArrivalBrowser.RecordType = .download,
    identity: String = "download-owner-id", version: String = UUID().uuidString.lowercased(),
    parents: [String] = [], at: Int64 = 51, file: Bool = true, note: String = "") throws -> ArrivalEntry {
    let row = BackendBrowserDownloadRow(id: identity, name: "record.txt", url: "https://g67.example.test/",
      bytes: Int64(data.count), received: Int64(data.count), state: .delivering, path: "/source/only/file",
      onMachine: "old-machine", onMachineName: "Source", message: "source message", startedAt: 51,
      digest: "sha256:" + CloudSyncBytes.hash(data), binding: tab)
    let route: Originals.SaveRoute = type == .download ? .download : .screenshot
    let fields = CloudValue(.object([.init("download", row.wireValue), .init("saveRoute", .string(route.rawValue)),
      .init("note", .string(note)), .init("downloadTask", .string("never execute")), .init("outgoingQueue", .array([.string("never send")]))]))
    return try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: type, identity: identity,
      fields: fields, file: file ? PortablePath(anchor: .deck, segments: ["browser-files", identity, version, "record.txt"]) : nil),
      revision: .init(id: version, parents: parents, deviceId: device, modifiedAt: at, keyEpoch: 2),
      content: file ? .init(bytes: Int64(data.count), sha256: CloudSyncBytes.hash(data)) : nil)
  }

  private static func original(_ entry: ArrivalEntry, source: String = "synthetic-source") -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: source, originalId: "owner-original-" + entry.versionId, rawBytes: entry.rawBytes.value,
      rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
  }

  private static func manifest(_ entry: ArrivalEntry, destination: URL) throws -> Originals.Manifest {
    let record = try BackendArrivalBrowser.record(entry)
    return .init(id: record.identity, revision: entry.versionId, route: record.recordType == .download ? .download : .screenshot,
      profileID: record.profileId, fields: record.fields, modifiedAt: entry.modifiedAt, historicalProvenanceUnknown: false,
      localPath: destination.path, identity: nil, entry: entry, original: original(entry), inert: true, pending: true, accepted: nil)
  }

  private static func prepared(_ fixture: Fixture, entry: ArrivalEntry, data: Data, target: URL,
    read: BackendArrivalBrowserFileCustody.Read? = nil) async throws -> BackendArrivalBrowserFileCustody.Prepared {
    let before = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: fixture.root))
    return try await Originals.prepareReceived(entry: entry, destination: target, root: fixture.root, binding: fixture.binding,
      expected: before, snapshot: before, manifest: manifest(entry, destination: target), read: read ?? { offset, maximum in
        let start = Int(offset); return data.subdata(in: start..<min(data.count, start + maximum))
      })
  }

  private static func readback(_ entry: ArrivalEntry, target: URL) throws -> ArrivalPlacementReceipt {
    let file = try BackendBrowserDownloadsStorage.readableFile(target).receipt
    let observed = try file.digest()
    guard observed == "sha256:" + entry.rawSha256, file.size == entry.rawBytes.value else { throw ArrivalReceiveFailure.ownerVerification }
    return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: String(observed.dropFirst(7)))
  }

  private static func verified(_ entry: ArrivalEntry) async throws -> ArrivalVerifiedIndex {
    let proof = try ArrivalWholeSetProof.records([entry])
    let root = try ArrivalWholeSetProof.branches([.init(id: "browser", summary: proof)]).root
    let inventory = ArrivalInventory(complete: true, items: try ArrivalCounter(proof.count), bytes: try ArrivalCounter(proof.bytes),
      root: root, kinds: [.init(kind: "browser", items: try ArrivalCounter(proof.count), bytes: try ArrivalCounter(proof.bytes), root: proof.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: try ArrivalCounter(1), parentGenerations: [.zero], scanComplete: true,
      kindRoots: CloudValue(.object([.init("browser", .string(proof.root))])),
      counts: CloudValue(.object([.init("browser", .string(String(proof.count)))])), bytes: try ArrivalCounter(proof.bytes))
    let catalog = try CloudArrivalWire.encode(header) + Data([10]) + CloudArrivalWire.encode(entry) + Data([10])
    let signer = P256.Signing.PrivateKey()
    let jwk = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
    let unlockKey = Data(repeating: 0x65, count: 32)
    let sealed = Locked<Data?>(nil)
    let packer = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "browser", storageClass: .secrets,
      keyEpoch: 2, createdBy: device, createdAt: 100, format: CloudArrivalWire.indexFormat))
    let descriptor = try await packer.sealIndex(rootKey: unlockKey,
      signer: { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) },
      read: { offset, count in
        let start = Int(offset); return catalog.subdata(in: start..<min(catalog.count, start + count))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, bytes in sealed.withLock { $0 = bytes } })
    let hash = try CloudArrivalWire.descriptorHash(descriptor), requestID = UUID().uuidString.lowercased()
    let request = ArrivalPublishIndexRequest(requestId: requestID, scope: "account", projectId: nil, parentGeneration: .zero,
      descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "")
    let signed = try signer.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request))
    let answer = ArrivalIndexAnswer(requestId: requestID, generation: try ArrivalCounter(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: device, signature: CloudSecretsCrypto.encode(signed.rawRepresentation),
      publisherSignPublicJwk: jwk, committedAt: 12_345)
    let wire = SignedWire(descriptor: descriptor, encrypted: try #require(sealed.withLock { $0 }), key: unlockKey, author: jwk)
    let receiver = CloudArrivalReceiver(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire)
    return try await receiver.readIndex(answer, projectId: nil)
  }

  @Test func acceptedPublicationAndOriginalIdentitySurviveRestartAndRetirement() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let entry = try #require(try await f.owner.arrivalOriginalEntries(lifetime: f.account).first)
    let index = try await Self.verified(entry)
    try await f.owner.arrivalAccept(index, subject: Self.subject)
    try await f.owner.arrivalRetireProfile("default")
    let reopened = try await Self.fixture(root: f.root)
    let after = try await reopened.owner.arrivalOriginalEntries(lifetime: reopened.account)
    #expect(after == [entry])
    let manifest = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first)
    #expect(manifest.entry?.versionId == entry.versionId && manifest.entry?.parents == entry.parents)
    #expect(manifest.accepted == index.publication && manifest.accepted?.committedAt == 12_345)
    #expect(try await reopened.owner.arrivalRead(entry, offset: .zero, maximum: 100) == Data("download-original".utf8))
  }

  @Test func publicationForWrongAccountCannotChangeOwnerMetadata() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let entry = try #require(try await f.owner.arrivalOriginalEntries(lifetime: f.account).first)
    let index = try await Self.verified(entry)
    let before = try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json"))
    await #expect(throws: (any Error).self) { try await f.owner.arrivalAccept(index, subject: "wrong-account") }
    #expect(try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json")) == before)
  }

  @Test func allowBinFalseRefusesBeforeDownloadsOrHistoryAccess() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let calls = Locked(0)
    let coordinator = BackendArrivalW8Delete(subject: Self.subject, deviceId: Self.device, lifetime: f.account,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { calls.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
        manuals: { calls.withLock { $0 += 1 }; _ = try await f.owner.arrivalB7OriginalEntries(); return [] },
        history: { _, _ in calls.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
        publish: { _, _ in throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Fixture" }))
    await #expect(throws: (any Error).self) { try await coordinator.contents(allowBin: false) }
    await #expect(throws: (any Error).self) { try await coordinator.open("download-owner-id", version: nil, allowBin: false) }
    await #expect(throws: (any Error).self) { try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    #expect(calls.withLock { $0 } == 0)
    #expect(await f.pins.calls == 0)
  }

  @Test func downloadCompletionPinsBytesAndFullMetadataBeforeInventory() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    let cut = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    let value = try #require(cut.first { (try? BackendArrivalBrowser.record($0).identity) == ticket.id })
    let record = try BackendArrivalBrowser.record(value)
    #expect(record.fields.raw["download"]["url"].string == "https://g67.example.test/receipt")
    #expect(record.fields.raw["download"]["binding"]["tabID"].string == Self.tab.tabID)
    #expect(record.fields.raw["saveRoute"].string == "download")
    let disk = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root))
    #expect(disk.manifests.count == 1 && disk.manifests[0].identity != nil && disk.manifests[0].original != nil)
    #expect(await f.pins.calls == 1)
  }

  @Test(arguments: Originals.SaveRoute.allCases.filter { $0 != .download })
  func everyScreenshotSaveRouteAuthorsAnOriginal(_ route: Originals.SaveRoute) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let path = f.root.appendingPathComponent(route.rawValue + (route == .pdfScreenshot ? ".pdf" : ".png"))
    let bytes = Data(("capture-fixture-" + route.rawValue).utf8)
    let saved = try await f.owner.arrivalSaveScreenshot(bytes: bytes, destination: path, binding: Self.tab, route: route,
      fields: CloudValue(.object([.init("crop", .string("original geometry"))])), modifiedAt: 77, context: Self.context)
    let id = saved.id
    #expect(try Data(contentsOf: saved.url) == bytes)
    let cut = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    let value = try #require(cut.first { (try? BackendArrivalBrowser.record($0).identity) == id })
    #expect(try BackendArrivalBrowser.record(value).recordType == .screenshot)
    #expect(try BackendArrivalBrowser.record(value).fields.raw["crop"].string == "original geometry")
    #expect(value.rawSha256 == CloudSyncBytes.hash(bytes) && value.modifiedAt == 77)
    #expect(await f.pins.calls == 1)
  }

  @Test func adoptingAnAlreadySavedScreenshotUsesTheSameOriginalOwner() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let file = f.root.appendingPathComponent("existing-capture.png")
    let bytes = Data("existing-capture".utf8); try bytes.write(to: file)
    let id = try await f.owner.arrivalSavedScreenshot(source: file, binding: Self.tab, route: .screenshot,
      fields: CloudValue(.object([])), modifiedAt: 10, context: Self.context)
    let cut = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    let matches = try cut.count == 1 && BackendArrivalBrowser.record(cut[0]).identity == id
    #expect(matches)
    #expect(await f.pins.calls == 1)
  }

  @Test func localPublicationJournalRecoversWithoutRemintingOrRestartingTransport() async throws {
    let f = try await Self.fixture(active: false); defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    var saved = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root))
    let revision = try #require(saved.manifests.first?.revision)
    saved.manifests[0].pending = true
    try BackendBrowserDownloadsStorage.writeSnapshot(saved, root: f.root)
    let reopened = try await Self.fixture(root: f.root)
    let cut = try await reopened.owner.arrivalOriginalEntries(lifetime: reopened.account)
    #expect(cut.count == 1 && cut[0].versionId == revision)
    #expect(try await reopened.owner.row(ticket.id, context: Self.context).state == .done)
    #expect(reopened.actions.isEmpty)
  }

  @Test(arguments: ["account", "attachment"])
  func anInventoryStreamCannotYieldAfterItsAuthorityStops(_ fence: String) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let one = try Self.entry(data: Data("one".utf8)), two = try Self.entry(data: Data("two".utf8), identity: "two")
    let stream = Originals.stream([one, two]) { try await f.authority.check() }
    var cursor = stream.makeAsyncIterator()
    #expect(try await cursor.next() == one)
    if fence == "account" { f.account.invalidate() } else { f.authority.invalidate() }
    await #expect(throws: (any Error).self) { try await cursor.next() }
  }

  @Test func remoteDeliveryCannotDiscardAnUnpinnedOriginal() async throws {
    let f = try await Self.fixture(active: false, delivered: true); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await f.owner.setDestination(.init(machineId: "fixture-remote", machineName: "Remote"), context: Self.context)
    let changes = try await f.owner.updates(context: Self.context)
    let ticket = try await Self.download(f)
    var delivered = false
    for try await view in changes {
      if view.items.contains(where: { $0.id == ticket.id && $0.onMachine == "fixture-remote" }) { delivered = true; break }
    }
    #expect(delivered)
    #expect(try Data(contentsOf: ticket.plannedURL) == Data("download-original".utf8))
    try await f.owner.arrivalAttachOwner(f.binding)
    #expect(try await f.owner.arrivalOriginalEntries(lifetime: f.account).count == 1)
    #expect(await f.pins.calls == 1)
  }

  @Test func changedLedgerCutRefusesBeforeReceivedFilePublication() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("received".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("cut.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    var next = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root))
    next.retiredProfiles.insert("default")
    try BackendBrowserDownloadsStorage.writeSnapshot(next, root: f.root)
    #expect(throws: (any Error).self) { try prepared.commit { try Self.readback(entry, target: target) } }
    try await prepared.abandon()
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root) == next)
  }

  @Test func abandoningOnePrivateStageDoesNotDrainAnother() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let firstData = Data("one".utf8), secondData = Data("two".utf8)
    let one = try Self.entry(data: firstData, identity: "one"), two = try Self.entry(data: secondData, identity: "two")
    let firstTarget = f.root.appendingPathComponent("one"), secondTarget = f.root.appendingPathComponent("two")
    let first = try await Self.prepared(f, entry: one, data: firstData, target: firstTarget)
    let second = try await Self.prepared(f, entry: two, data: secondData, target: secondTarget)
    try await first.abandon()
    let receipt = try second.commit { try Self.readback(two, target: secondTarget) }
    try second.accept(receipt)
    #expect(!FileManager.default.fileExists(atPath: firstTarget.path))
    #expect(try Data(contentsOf: secondTarget) == secondData)
  }

  @Test(arguments: ["account", "attachment"])
  func suspendedRangePreparationDrainsOnlyItsAnonymousFileOnRevocation(_ fence: String) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let gate = RangeGate(), data = Data("paused".utf8), entry = try Self.entry(data: data), target = f.root.appendingPathComponent("paused")
    let preparing = Task {
      try await Self.prepared(f, entry: entry, data: data, target: target, read: { _, _ in await gate.pause(); return data })
    }
    await gate.entered()
    if fence == "account" { f.account.invalidate() } else { f.authority.invalidate() }
    await gate.resume()
    await #expect(throws: (any Error).self) { try await preparing.value }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.root.path).allSatisfy { !$0.hasPrefix(".td-received-") })
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.isEmpty == true)
  }

  @Test func largePinnedExportSurvivesLiveAndDestinationMutation() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data((0..<(CloudArrivalBundle.readBufferBytes * 9 + 83)).map { UInt8($0 % 251) })
    let ticket = try await Self.download(f, data: bytes)
    let entry = try #require(try await f.owner.arrivalOriginalEntries(lifetime: f.account).first)
    try Data("edited visible file".utf8).write(to: ticket.plannedURL)
    try Data("unrelated receive staging".utf8).write(to: f.root.appendingPathComponent("destination-stage"))
    var actual = Data(), offset: Int64 = 0
    while offset < entry.rawBytes.value {
      let next = try await f.owner.arrivalRead(entry, offset: ArrivalCounter(offset), maximum: Int.max)
      #expect(next.count <= CloudArrivalBundle.readBufferBytes)
      actual.append(next); offset += Int64(next.count)
    }
    #expect(actual == bytes)
  }

  @Test func restartReusesOriginalAndPinnedHandleEvenAfterSourceDisappears() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    let before = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    try FileManager.default.removeItem(at: ticket.plannedURL)
    let reopened = try await Self.fixture(root: f.root)
    let after = try await reopened.owner.arrivalOriginalEntries(lifetime: reopened.account)
    #expect(before == after)
    let entry = try #require(after.first)
    #expect(try await reopened.owner.arrivalRead(entry, offset: .zero, maximum: 1024) == Data("download-original".utf8))
    #expect(await reopened.pins.calls == 0)
  }

  @Test func profileRetirementPreservesCurrentOriginalsAcrossRestart() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let before = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    try await f.owner.arrivalRetireProfile("default")
    let reopened = try await Self.fixture(root: f.root)
    #expect(try await reopened.owner.arrivalOriginalEntries(lifetime: reopened.account) == before)
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.retiredProfiles == ["default"])
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func missingActivationIsUnavailableAndDoesNotConstructContent(_ scenario: String) async throws {
    let f = try await Self.fixture(active: false); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    await #expect(throws: (any Error).self) { try await f.owner.arrivalOriginalEntries(lifetime: f.account) }
    #expect(await f.pins.calls == 0, "\(scenario) has no activated range owner")
    #expect(f.actions.isEmpty)
  }

  @Test func activeReadableEmptyOwnerIsTrueZero() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    #expect(try await f.owner.arrivalOriginalEntries(lifetime: f.account).isEmpty)
    #expect(await f.pins.calls == 0)
  }

  @Test func aMissingOwnerRootIsUnavailableAndIsNotCreatedAsAnEmptySource() async throws {
    let root = try Self.directory(); defer { try? FileManager.default.removeItem(at: root) }
    let missing = root.appendingPathComponent("missing-owner")
    let owner = try BackendBrowserDownloads(dataRoot: missing, defaultFolder: root.appendingPathComponent("Downloads"),
      applicationName: "Fixture", dependencies: .init(authorize: { _, _ in }, open: { _ in .init(ok: true) },
        reveal: { _ in .init(ok: true) }, chooseFolder: { _ in "" }))
    try await owner.restore(context: Self.context)
    await #expect(throws: (any Error).self) { try await owner.arrivalB7OriginalEntries() }
    #expect(!FileManager.default.fileExists(atPath: missing.path))
    #expect(try await owner.view(context: Self.context).persistenceMessage.isEmpty == false)
  }

  @Test(arguments: ["corrupt", "truncated", "duplicate-row", "bad-footer"])
  func damagedLedgerNeverBecomesZeroOrGetsOverwritten(_ defect: String) async throws {
    let root = try Self.directory(); defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("browser-downloads.json")
    if defect == "corrupt" { try Data("not-json".utf8).write(to: path) }
    else {
      var snapshot = BackendBrowserDownloadsStorage.Snapshot()
      let row = BackendBrowserDownloadRow(id: "duplicate", name: "item", url: "", bytes: 0, received: 0, state: .cancelled,
        path: "", onMachine: "", onMachineName: "", message: "", startedAt: 1, digest: "", binding: Self.tab)
      if defect == "duplicate-row" {
        snapshot.rows = [row]
        try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
        let saved = try String(contentsOf: path, encoding: .utf8).split(separator: "\n").map(String.init)
        let bodies = Array(saved.dropLast()) + [saved[1]]
        let prefix = Data((bodies.joined(separator: "\n") + "\n").utf8)
        let footer: NativeRPCValue = .object([.init("type", .string("end")), .init("lines", .string(String(bodies.count))),
          .init("sha256", .string(CloudSyncBytes.hash(prefix)))])
        try (prefix + footer.encodedJSON() + Data([10])).write(to: path)
      } else {
        try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
        var bytes = try Data(contentsOf: path)
        if defect == "truncated" { bytes.removeLast(11) }
        else { bytes[bytes.startIndex + 15] ^= 1 }
        try bytes.write(to: path)
      }
    }
    let before = try Data(contentsOf: path)
    let f = try await Self.fixture(root: root, active: false)
    await #expect(throws: (any Error).self) { try await f.owner.arrivalB7OriginalEntries() }
    #expect(try Data(contentsOf: path) == before)
  }

  @Test func ledgerStreamsBeyondOldEnvelopeAndDisplayLimits() throws {
    let root = try Self.directory(); defer { try? FileManager.default.removeItem(at: root) }
    var snapshot = BackendBrowserDownloadsStorage.Snapshot()
    snapshot.rows = (0..<1_101).map { id in
      .init(id: "row-\(id)", name: String(repeating: "x", count: 4_500), url: "", bytes: 0, received: 0,
        state: .cancelled, path: "", onMachine: "", onMachineName: "", message: "", startedAt: 1, digest: "", binding: Self.tab)
    }
    try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
    let disk = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: root))
    #expect(disk.rows == snapshot.rows)
    let size = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("browser-downloads.json").path)[.size] as? NSNumber
    #expect((size?.int64Value ?? 0) > 4 * 1024 * 1024)
  }

  @Test func metadataOriginalsStreamBeyondTheOldEnvelopeWithoutASecondAggregate() throws {
    let root = try Self.directory(); defer { try? FileManager.default.removeItem(at: root) }
    var snapshot = BackendBrowserDownloadsStorage.Snapshot()
    snapshot.subject = Self.subject
    snapshot.metadataOriginals = try (0..<1_101).map { index in
      .init(entry: try Self.entry(data: Data(), identity: "metadata-\(index)", file: false,
        note: String(repeating: "m", count: 4_200)), accepted: nil)
    }
    try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
    let reopened = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: root))
    #expect(reopened.metadataOriginals == snapshot.metadataOriginals)
    #expect(reopened.legacyOriginals.isNullish)
    let info = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("browser-downloads.json").path)
    #expect(((info[.size] as? NSNumber)?.int64Value ?? 0) > 4 * 1024 * 1024)
  }

  @Test func finalNativeOwnerLeaseEnclosesFileReadbackAndMetadataCommit() async throws {
    let held = Locked(false)
    let f = try await Self.fixture(mutation: { _, work in
      held.withLock { $0 = true }; defer { held.withLock { $0 = false } }
      try work()
    })
    defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("leased".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("leased")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    let receipt = try prepared.commit {
      #expect(held.withLock { $0 })
      #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == true)
      return try Self.readback(entry, target: target)
    }
    #expect(!held.withLock { $0 })
    try prepared.accept(receipt)
    #expect(!held.withLock { $0 })
  }

  @Test func compactLegacyLedgerMigratesWithoutInventingHistoricalProvenance() async throws {
    let root = try Self.directory(); defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("old.txt"); try Data("legacy".utf8).write(to: file)
    let row = BackendBrowserDownloadRow(id: "existing-owner-id", name: "old.txt", url: "https://g67.example.test/old",
      bytes: 6, received: 6, state: .done, path: file.path, onMachine: "", onMachineName: "", message: "", startedAt: 9,
      digest: "", binding: Self.tab)
    let raw: NativeRPCValue = .object([.init("destination", BackendBrowserDownloadDestination().wireValue), .init("items", .array([row.wireValue]))])
    try raw.encodedJSON().write(to: root.appendingPathComponent("browser-downloads.json"))
    let f = try await Self.fixture(root: root)
    let entries = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    let value = try #require(entries.first)
    #expect(try BackendArrivalBrowser.record(value).fields.raw["historicalProvenanceUnknown"].bool == true)
    #expect(try await f.owner.arrivalOriginalEntries(lifetime: f.account) == entries)
  }

  @Test func missingLegacyFileRefusesCompleteInventory() async throws {
    let f = try await Self.fixture(active: false); defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    try FileManager.default.removeItem(at: ticket.plannedURL)
    try await f.owner.arrivalAttachOwner(f.binding)
    await #expect(throws: (any Error).self) { try await f.owner.arrivalOriginalEntries(lifetime: f.account) }
  }

  @Test func displayClearRetainsOriginalsAndCancelledAttemptMetadata() async throws {
    let f = try await Self.fixture(active: false); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let unfinished = try await f.owner.begin(context: Self.context, binding: Self.tab, suggested: "cancelled.txt", source: nil, expected: 8, cancel: {})
    await f.owner.fail(unfinished, message: "cancelled", cancelled: true)
    _ = try await f.owner.clear(context: Self.context)
    try await f.owner.arrivalAttachOwner(f.binding)
    let cut = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    #expect(cut.count == 2)
    #expect(try await f.owner.view(context: Self.context).items.isEmpty)
    #expect(cut.contains { (try? BackendArrivalBrowser.record($0).file) == nil })
  }

  @Test func inertMetadataImportNeverInvokesNetworkOpenOrDelivery() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let incoming = try Self.entry(data: Data(), file: false)
    let receipt = try await f.owner.arrivalMergeMetadata(incoming, context: Self.context)
    #expect(receipt.versionId == incoming.versionId)
    let row = try await f.owner.row("download-owner-id", context: Self.context)
    #expect(row.state == .failed && row.path.isEmpty && row.onMachine.isEmpty)
    #expect(f.actions.isEmpty)
    let reopened = try await Self.fixture(root: f.root)
    #expect(try await reopened.owner.arrivalOriginalEntries(lifetime: reopened.account) == [incoming])
  }

  @Test func metadataAncestryWinsBeforeClockAndKeepsOriginalParent() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let parent = try Self.entry(data: Data(), at: 9_999, file: false)
    let child = try Self.entry(data: Data(), parents: [parent.versionId], at: 1, file: false)
    _ = try await f.owner.arrivalMergeMetadata(parent, context: Self.context)
    _ = try await f.owner.arrivalMergeMetadata(child, context: Self.context)
    let cut = try await f.owner.arrivalB7OriginalEntries()
    #expect(Set(cut.map(\.versionId)) == Set([parent.versionId, child.versionId]))
    #expect(try CloudArrivalCompatibility.resolve(cut).current == child)
  }

  @Test func preparedFileCommitAndAcceptAreInertAndIndependentlyReadBack() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data(repeating: 0x39, count: CloudArrivalBundle.readBufferBytes * 3 + 41)
    let entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("received.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    let receipt = try prepared.commit { try Self.readback(entry, target: target) }
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == true)
    try prepared.accept(receipt)
    #expect(try Data(contentsOf: target) == bytes)
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == false)
    #expect(f.actions.isEmpty)
  }

  @Test(arguments: ["account", "attachment"])
  func revocationBetweenPrepareAndFinalCommitWritesNothing(_ fence: String) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("protected received bytes".utf8), target = f.root.appendingPathComponent("cancelled.txt")
    let entry = try Self.entry(data: bytes)
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    let before = try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json"))
    if fence == "account" { f.account.invalidate() } else { f.authority.invalidate() }
    #expect(throws: (any Error).self) { try prepared.commit { try Self.readback(entry, target: target) } }
    try await prepared.abandon()
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json")) == before)
  }

  @Test func finalGrantOrMarkChangeRefusesAfterSuccessfulPreparation() async throws {
    let granted = Locked(true)
    let f = try await Self.fixture(check: { _ in if !granted.withLock({ $0 }) { throw ArrivalBrowserHistoryFailure.localCopySuppressed } })
    defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("data".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("grant.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    granted.withLock { $0 = false }
    #expect(throws: (any Error).self) { try prepared.commit { try Self.readback(entry, target: target) } }
    try await prepared.abandon()
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }

  @Test func wrongReceiptLeavesPendingOriginalAndDoesNotAccept() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("original".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("receipt.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    let receipt = try prepared.commit { try Self.readback(entry, target: target) }
    let wrong = ArrivalPlacementReceipt(recordId: receipt.recordId, versionId: UUID().uuidString.lowercased(), rawSha256: receipt.rawSha256)
    #expect(throws: (any Error).self) { try prepared.accept(wrong) }
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == true)
    #expect(try Data(contentsOf: target) == bytes)
    try prepared.accept(receipt)
  }

  @Test(arguments: ["hash", "length", "class", "epoch", "source", "original"])
  func wrongImmutableRangeIdentityRefuses(_ field: String) throws {
    let entry = try Self.entry(data: Data("original".utf8)), good = Self.original(entry)
    let bad = ArrivalPinnedRangeStage.Original(sourceId: field == "source" ? "" : good.sourceId,
      originalId: field == "original" ? "" : good.originalId,
      rawBytes: field == "length" ? good.rawBytes + 1 : good.rawBytes,
      rawSha256: field == "hash" ? String(repeating: "0", count: 64) : good.rawSha256,
      storageClass: field == "class" ? .brain : good.storageClass, keyEpoch: field == "epoch" ? good.keyEpoch + 1 : good.keyEpoch)
    #expect(throws: (any Error).self) { try Originals.validate(bad, entry: entry) }
  }

  @Test func wrongAccountCannotBindExistingOriginalLedger() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let before = try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json"))
    let other = Originals.OwnerBinding(subject: "another-account", deviceID: Self.device, keyEpoch: 2,
      roots: [f.root], authority: f.authority, files: f.binding.files, port: f.binding.port,
      withOwnerMutation: { _, work in try work() }, check: { _ in })
    await #expect(throws: (any Error).self) { try await f.owner.arrivalAttachOwner(other) }
    #expect(try Data(contentsOf: f.root.appendingPathComponent("browser-downloads.json")) == before)
  }

  @Test func crashAfterFileBeforeReadbackIsReplayableAndNotComplete() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("durable original".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("crash.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    #expect(throws: (any Error).self) { try prepared.commit { throw ArrivalReceiveFailure.interrupted } }
    let disk = try #require(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root))
    #expect(disk.manifests.first?.pending == true && disk.manifests.first?.entry == entry)
    #expect(try Data(contentsOf: target) == bytes)
    let restarted = try await Self.fixture(root: f.root)
    await #expect(throws: (any Error).self) { try await restarted.owner.arrivalOriginalEntries(lifetime: restarted.account) }
    let replay = try await Self.prepared(restarted, entry: entry, data: bytes, target: target)
    let receipt = try replay.commit { try Self.readback(entry, target: target) }
    try replay.accept(receipt)
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == false)
  }

  @Test func failedIndependentReadbackCannotReturnAReceipt() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("correct".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("readback.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    #expect(throws: (any Error).self) {
      try prepared.commit {
        try Data("changed".utf8).write(to: target)
        return try Self.readback(entry, target: target)
      }
    }
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.pending == true)
  }

  @Test func preparedImportNeverOverwritesAnUnrelatedFile() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("received".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("person.txt")
    let existing = Data("person-owned".utf8); try existing.write(to: target)
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    #expect(throws: (any Error).self) { try prepared.commit { try Self.readback(entry, target: target) } }
    #expect(try Data(contentsOf: target) == existing)
  }

  @Test(arguments: ["empty", "oversized", "corrupt"])
  func incompleteReceiveRangesAreNotACompleteOriginal(_ mode: String) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let bytes = Data("expected".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("bad-range.txt")
    await #expect(throws: (any Error).self) {
      try await Self.prepared(f, entry: entry, data: bytes, target: target, read: { _, maximum in
        switch mode {
        case "empty": return Data()
        case "oversized": return Data(repeating: 3, count: maximum + 1)
        default: return Data(repeating: 4, count: maximum)
        }
      })
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.isEmpty == true)
  }

  @Test func abandoningPrivatePreparationDoesNotReleaseCurrentCustody() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let original = try #require(try await f.owner.arrivalOriginalEntries(lifetime: f.account).first)
    let bytes = Data("uncommitted".utf8), entry = try Self.entry(data: bytes), target = f.root.appendingPathComponent("abandon.txt")
    let prepared = try await Self.prepared(f, entry: entry, data: bytes, target: target)
    try await prepared.abandon(); try await prepared.abandon()
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try await f.owner.arrivalRead(original, offset: .zero, maximum: 100) == Data("download-original".utf8))
    #expect(await f.pins.calls == 1)
  }

  @Test func stopCancelsAndDrainsItsOriginalPinWithoutDeletingTheOriginal() async throws {
    let gate = CancellationGate()
    let f = try await Self.fixture(active: false, retain: { _, _, _ in try await gate.pause(); throw CancellationError() })
    defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    try await f.owner.arrivalAttachOwner(f.binding)
    let source = Task { try await f.owner.arrivalOriginalEntries(lifetime: f.account) }
    await gate.entered()
    let stopping = Task { await f.owner.arrivalDetach(f.authority) }
    await gate.cancelled()
    await stopping.value
    await #expect(throws: (any Error).self) { try await source.value }
    #expect(try Data(contentsOf: ticket.plannedURL) == Data("download-original".utf8))
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.original == nil)
  }

  @Test func stopDetachesOnlyItsExactAuthorityAndKeepsPinnedBytes() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.download(f)
    let expected = try await f.owner.arrivalOriginalEntries(lifetime: f.account)
    let old = BackendArrivalW5Browser.Authority(lifetime: CloudArrivalWriteLifetime(), current: {})
    await f.owner.arrivalDetach(old)
    #expect(try await f.owner.arrivalOriginalEntries(lifetime: f.account) == expected)
    await f.owner.arrivalDetach(f.authority)
    await #expect(throws: (any Error).self) { try await f.owner.arrivalOriginalEntries(lifetime: f.account) }
    #expect(try BackendBrowserDownloadsStorage.readSnapshot(root: f.root)?.manifests.first?.original != nil)
  }

  @Test(arguments: ["wrong-version", "wrong-hash", "missing"])
  func unpinnedOrForeignReadNeverFallsBackToLiveFile(_ problem: String) async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let ticket = try await Self.download(f)
    let good = try #require(try await f.owner.arrivalOriginalEntries(lifetime: f.account).first)
    let wrong = try Self.entry(data: Data(problem.utf8), identity: problem == "missing" ? "foreign" : ticket.id)
    await #expect(throws: (any Error).self) { try await f.owner.arrivalRead(wrong, offset: .zero, maximum: 20) }
    #expect(try await f.owner.arrivalRead(good, offset: ArrivalCounter(good.rawBytes.value), maximum: 1).isEmpty)
  }

  @Test func sourceAPIsRefuseUnverifiedRetainedMaterial() async throws {
    let f = try await Self.fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
    let entry = try Self.entry(data: Data("current".utf8))
    var bad = try Self.manifest(entry, destination: f.root.appendingPathComponent("not-bin"))
    bad.pending = false
    // A current source cannot accept a missing independent local identity as a retained/Bin entry.
    #expect(throws: (any Error).self) { try bad.validate() }
    #expect(await f.pins.calls == 0)
    #expect(f.actions.isEmpty)
  }
}

private actor Pins {
  let root: URL
  private(set) var calls = 0
  init(root: URL) { self.root = root }
  func pin(_ entry: ArrivalEntry, read: BackendArrivalBrowserFileCustody.Read) async throws -> ArrivalPinnedRangeStage.Original {
    calls += 1
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent(entry.versionId)
    guard FileManager.default.createFile(atPath: path.path, contents: nil) else { throw ArrivalReceiveFailure.diskIO }
    let handle = try FileHandle(forWritingTo: path); defer { try? handle.close() }
    var offset: Int64 = 0, hash = SHA256()
    while offset < entry.rawBytes.value {
      let bytes = try await read(offset, CloudArrivalBundle.readBufferBytes)
      guard !bytes.isEmpty else { throw ArrivalReceiveFailure.ownerVerification }
      hash.update(data: bytes); try handle.write(contentsOf: bytes); offset += Int64(bytes.count)
    }
    try handle.synchronize()
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard offset == entry.rawBytes.value, digest == entry.rawSha256 else { throw ArrivalReceiveFailure.ownerVerification }
    return .init(sourceId: "g67-fixture-custody", originalId: entry.versionId, rawBytes: offset,
      rawSha256: digest, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
  }
  func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
    let file = try FileHandle(forReadingFrom: root.appendingPathComponent(original.originalId))
    defer { try? file.close() }
    try file.seek(toOffset: UInt64(offset))
    return try file.read(upToCount: maximum) ?? Data()
  }
}


private final class ActionLog: Sendable {
  private let events = Locked<[String]>([])
  func append(_ event: String) { events.withLock { $0.append(event) } }
  var isEmpty: Bool { events.withLock { $0.isEmpty } }
}


private struct SignedWire: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
  let descriptor: ArrivalDescriptor
  let encrypted: Data
  let key: Data
  let author: CloudPublicJWK
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptor.bundleId else { throw ArrivalReceiveFailure.unknownIndex }
    return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      descriptor: descriptor, authorSignPublicJwk: author)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    guard descriptor == self.descriptor, partNumber == 1 else { throw ArrivalReceiveFailure.unknownIndex }
    return encrypted
  }
  func authorKey(deviceId: String) async throws -> CloudPublicJWK { author }
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 2 else { throw ArrivalFailure.unavailable }
    return key
  }
  func stage(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
  func abandon(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
}


private actor RangeGate {
  private var paused = false
  private var enter: CheckedContinuation<Void, Never>?
  private var release: CheckedContinuation<Void, Never>?
  func pause() async {
    paused = true; enter?.resume(); enter = nil
    await withCheckedContinuation { release = $0 }
  }
  func entered() async {
    if paused { return }
    await withCheckedContinuation { enter = $0 }
  }
  func resume() { release?.resume(); release = nil }
}


private final class Locked<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value
  init(_ value: Value) { self.value = value }
  func withLock<Result>(_ work: (inout Value) throws -> Result) rethrows -> Result {
    try lock.withLock { try work(&value) }
  }
}


private actor CancellationGate {
  private var started = false
  private var stopped = false
  private var startedWaiter: CheckedContinuation<Void, Never>?
  private var stoppedWaiter: CheckedContinuation<Void, Never>?
  private var operation: CheckedContinuation<Void, Error>?
  func pause() async throws {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        operation = continuation; started = true; startedWaiter?.resume(); startedWaiter = nil
        if stopped { operation?.resume(throwing: CancellationError()); operation = nil }
      }
    } onCancel: { Task { await self.cancel() } }
  }
  private func cancel() {
    stopped = true; operation?.resume(throwing: CancellationError()); operation = nil
    stoppedWaiter?.resume(); stoppedWaiter = nil
  }
  func entered() async { if !started { await withCheckedContinuation { startedWaiter = $0 } } }
  func cancelled() async { if !stopped { await withCheckedContinuation { stoppedWaiter = $0 } } }
}
