import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Written-only owner boundaries: synthetic account keys and receipts, scratch files and
/// injected native/service ports. No test constructs a WKWebView or opens a real profile.
@Suite(.serialized)
@MainActor
final class ArrivalG68Tests {
  private static let device = "ae1ab246-b96a-4198-b28c-24d6c7d42d17"
  private static let otherDevice = "9303a2c9-cf65-4724-9c2a-a92274590bda"
  private static let subject = "79b7d90c-28c7-44d0-9eb5-6e60eb4053c8"

  private static func scratch() throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-g68-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  private static func bookmark(_ title: String = "First", parents: [String] = [], at: Int64 = 10) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .bookmark,
      identity: "https://g68.example.test/", fields: CloudValue(.object([
        .init("url", .string("https://g68.example.test/")), .init("title", .string(title)),
        .init("addedAt", .number(Double(at))), .init("icon", .null)
      ]))), revision: .init(id: UUID().uuidString.lowercased(), parents: parents,
        deviceId: device, modifiedAt: at, keyEpoch: 3))
  }
  private static func tabEntry() throws -> ArrivalEntry {
    let tab = BrowserTabRecord(id: "remote-device-tab", url: "https://g68.example.test/remote", title: "Remote", profile: "default")
    return try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .tab, identity: tab.id,
      fields: CloudValue(NativeRPCValue.parseJSON(JSONEncoder().encode(tab))), deviceId: otherDevice),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: otherDevice, modifiedAt: 10, keyEpoch: 3))
  }
  private static func attach(_ tabs: NativeBrowserTabs, root: URL, custody: ArrivalG68SealedOwner,
    authority: BackendArrivalW5Browser.Authority) async throws {
    try await tabs.arrivalB7AttachTabs(subject: subject, deviceID: device, epoch: 3,
      file: root.appendingPathComponent("tabs.json"), authority: authority,
      seal: { try await custody.save($0) }, open: { try await custody.load($0) })
  }

  /// The verified capability comes only from the real receiver: independently signed and
  /// sealed synthetic index bytes, with a synthetic service publication timestamp.
  private static func verified(_ entries: [ArrivalEntry], subject suppliedSubject: String? = nil) async throws -> ArrivalVerifiedIndex {
    let subject = suppliedSubject ?? Self.subject
    let summary = try ArrivalWholeSetProof.records(entries)
    let whole = try ArrivalWholeSetProof.branches([.init(id: "browser", summary: summary)])
    let inventory = ArrivalInventory(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes),
      root: whole.root, kinds: [.init(kind: "browser", items: try .init(summary.count),
        bytes: try .init(summary.bytes), root: summary.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero], scanComplete: true,
      kindRoots: CloudValue(.object([.init("browser", .string(summary.root))])),
      counts: CloudValue(.object([.init("browser", .string(String(entries.count)))])), bytes: try .init(summary.bytes))
    var clear = try CloudArrivalWire.encode(header)
    clear.append(10)
    for entry in entries { clear.append(try CloudArrivalWire.encode(entry)); clear.append(10) }
    let plaintext = clear
    let key = Data(repeating: 37, count: 32), signer = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
    let ciphertext = Mutex<[Int: Data]>([:])
    let builder = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "browser", storageClass: .secrets,
      keyEpoch: 3, createdBy: device, createdAt: 10, format: CloudArrivalWire.indexFormat))
    let descriptor = try await builder.sealIndex(rootKey: key,
      signer: { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) },
      read: { offset, count in
        let first = Int(offset)
        return plaintext.subdata(in: first..<min(plaintext.count, first + count))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
      emit: { part, bytes in ciphertext.withLock { $0[part.n] = bytes } })
    let hash = try CloudArrivalWire.descriptorHash(descriptor), requestID = UUID().uuidString.lowercased()
    let request = ArrivalPublishIndexRequest(requestId: requestID, scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "")
    let signed = try signer.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request))
    let answer = ArrivalIndexAnswer(requestId: requestID, generation: try .init(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: device,
      signature: CloudSecretsCrypto.encode(signed.rawRepresentation), publisherSignPublicJwk: publicKey, committedAt: 700)
    let wire = ArrivalG68IndexWire(descriptorValue: descriptor, parts: ciphertext.withLock { $0 }, key: key, publicKey: publicKey)
    return try await CloudArrivalReceiver(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire)
      .readIndex(answer, projectId: nil)
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func unavailableProfileOwnerNeverRunsImport(_ mode: String) async throws {
    let gate = NativeArrivalBrowserProfileGate(), count = ArrivalG68Counter()
    await #expect(throws: (any Error).self) {
      try await gate.withTransaction(profileID: "default", lifetime: .init()) { count.value += 1 }
    }
    #expect(count.value == 0, "\(mode) has no installed enabled owner")
  }

  @Test func wrongAccountRefusesBeforeNativeAcquisition() async throws {
    let fixture = try ArrivalG68Fixture()
    defer { fixture.clean() }
    await #expect(throws: (any Error).self) {
      try await fixture.gate.withTransaction(profileID: "default", lifetime: .init()) { 1 }
    }
    #expect(fixture.acquired == 0)
  }

  @Test func actualBookmarkAndTabWritersAreExcludedUntilRollbackFinishes() async throws {
    let fixture = try ArrivalG68Fixture(), pause = ArrivalG68Signal()
    defer { fixture.clean() }
    let original = try Self.bookmark()
    _ = try fixture.bookmarks.arrivalB7Merge(original)
    let tabs = NativeBrowserTabs(persist: false)
    try tabs.arrivalB7UseProfileGate(fixture.gate)
    _ = tabs.create(profile: "default", show: false)
    let before = tabs.list
    let work: Task<Void, Error> = Task { @MainActor in
      try await fixture.gate.withTransaction(profileID: "default", lifetime: fixture.account) {
        try fixture.gate.requireHeldTransaction()
        await pause.wait()
        // The real importer performs rollback while still owning the reservation.
        #expect(throws: (any Error).self) { try fixture.gate.requireOrdinaryAccess("default") }
        throw ArrivalBrowserHistoryFailure.verificationFailed
      }
    }
    await pause.entered()
    let bookmarkURL = try #require(URL(string: "https://g68.example.test/"))
    #expect(fixture.bookmarks.toggle(profile: "default", url: bookmarkURL, title: "First", favicon: nil) == nil)
    _ = tabs.create(profile: "default", show: false)
    tabs.close(try #require(before.selectedID))
    #expect(tabs.list == before)
    #expect(try fixture.bookmarks.arrivalB7Snapshot().map(\.title) == ["First"])
    #expect(throws: (any Error).self) { try fixture.gate.requireOrdinaryAccess("default") }
    pause.open()
    await #expect(throws: (any Error).self) { try await work.value }
    try fixture.gate.requireOrdinaryAccess("default")
    #expect(fixture.released == 1)
  }

  @Test func importUsesSameFinalOriginalPolicyAsOrdinaryWriter() async throws {
    let fixture = try ArrivalG68Fixture()
    defer { fixture.clean() }
    let old = try Self.bookmark(), incoming = try Self.bookmark("Arrived", parents: [old.versionId], at: 20)
    _ = try fixture.bookmarks.arrivalB7Merge(old)
    try await fixture.gate.withTransaction(profileID: "default", lifetime: fixture.account) {
      let receipt = try fixture.bookmarks.arrivalB7Merge(incoming)
      #expect(receipt.versionId == incoming.versionId)
    }
    #expect(fixture.expectedVersions.contains(incoming.versionId))
    #expect(try NativeBrowserBookmarksStore(file: fixture.file).arrivalB7Originals() == [old, incoming])
    #expect(fixture.acquired == 1 && fixture.released == 1)
  }

  @Test(arguments: ["choice", "mark", "original"])
  func finalPolicyChangeWhileSuspendedPreservesActualOwnerFile(_ changed: String) async throws {
    let fixture = try ArrivalG68Fixture(), pause = ArrivalG68Signal()
    defer { fixture.clean() }
    let original = try Self.bookmark(), incoming = try Self.bookmark("Incoming", parents: [original.versionId], at: 20)
    _ = try fixture.bookmarks.arrivalB7Merge(original)
    let disk = try Data(contentsOf: fixture.file)
    let work = Task { @MainActor in
      try await fixture.gate.withTransaction(profileID: "default", lifetime: fixture.account) {
        await pause.wait()
        _ = try fixture.bookmarks.arrivalB7Merge(incoming)
      }
    }
    await pause.entered()
    fixture.denial = changed
    pause.open()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(try Data(contentsOf: fixture.file) == disk)
    #expect(fixture.released == 1)
  }

  @Test(arguments: ["account", "attachment"])
  func bothAuthorityFencesAreRecheckedAtFinalBookmarkCommit(_ fence: String) async throws {
    let fixture = try ArrivalG68Fixture(), pause = ArrivalG68Signal()
    defer { fixture.clean() }
    let original = try Self.bookmark(), incoming = try Self.bookmark("Incoming", parents: [original.versionId], at: 20)
    _ = try fixture.bookmarks.arrivalB7Merge(original)
    let bytes = try Data(contentsOf: fixture.file)
    let work = Task { @MainActor in
      try await fixture.gate.withTransaction(profileID: "default", lifetime: fixture.account) {
        await pause.wait()
        _ = try fixture.bookmarks.arrivalB7Merge(incoming)
      }
    }
    await pause.entered()
    if fence == "account" { fixture.account.invalidate() } else { fixture.authority.invalidate() }
    pause.open()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(try Data(contentsOf: fixture.file) == bytes)
    #expect(fixture.released == 1)
  }

  @Test func aForeignAttachmentCannotUseTheInstalledOwner() throws {
    let fixture = try ArrivalG68Fixture()
    defer { fixture.clean() }
    let other = BackendArrivalW5Browser.Authority(lifetime: fixture.account, current: {})
    #expect(throws: (any Error).self) {
      try BackendArrivalW5Browser.$mutationAuthority.withValue(other) {
        try fixture.gate.withMutation(profileID: "default") { Issue.record("A foreign attachment reached commit") }
      }
    }
  }

  @Test func revokedServingGrantStopsTheSameOriginalRPCAtFinalWrite() throws {
    let fixture = try ArrivalG68Fixture()
    defer { fixture.clean() }
    let grant = Mutex(true)
    let rpc = NativeRPCContext(caller: .internalEngine, ownerID: "synthetic-g68-serving-call")
    let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "synthetic-current-grant", rpc: rpc,
      projects: nil, folders: nil, providers: nil, currentGrant: .init(commit: { commit in
        try grant.withLock { live in
          guard live else { throw CancellationError() }
          try commit()
        }
      }))
    let original = try Self.bookmark()
    try BackendBrowserArrivalCaller.$scope.withValue(scope) { _ = try fixture.bookmarks.arrivalB7Merge(original) }
    let bytes = try Data(contentsOf: fixture.file)
    grant.withLock { $0 = false }
    let next = try Self.bookmark("Revoked", parents: [original.versionId], at: 20)
    #expect(throws: (any Error).self) {
      try BackendBrowserArrivalCaller.$scope.withValue(scope) { _ = try fixture.bookmarks.arrivalB7Merge(next) }
    }
    #expect(try Data(contentsOf: fixture.file) == bytes)
    #expect(scope.rpc.requestID == rpc.requestID)
  }

  @Test func stopCancelsAndDrainsOnlyItsOwnNativeStage() async throws {
    let root = try Self.scratch(), gate = NativeArrivalBrowserProfileGate()
    defer { try? FileManager.default.removeItem(at: root) }
    let native = ArrivalG68Signal(), cleanup = ArrivalG68Signal(), entered = ArrivalG68Counter()
    let account = CloudArrivalWriteLifetime(), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    // Use the actual account identity, rather than a second authority's lifetime.
    let current = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    try gate.install(subject: Self.subject, authority: current, policy: { _, _ in }, acquire: { _, _ in
      .init(check: { _ in }, cancel: { native.open() }, release: { entered.value += 1; await cleanup.wait() })
    })
    let work = Task { @MainActor in
      try await gate.withTransaction(profileID: "default", lifetime: account) {
        await native.wait()
        try Task.checkCancellation()
      }
    }
    await native.entered()
    let stopped = ArrivalG68Counter()
    let stop = Task { @MainActor in try await gate.stop(); stopped.value += 1 }
    await cleanup.entered()
    #expect(stopped.value == 0 && entered.value == 1)
    cleanup.open()
    try await stop.value
    await #expect(throws: (any Error).self) { try await work.value }
    try authority.withMutation {} // Unrelated authority was not stopped.
    #expect(throws: (any Error).self) { try gate.withMutation(profileID: "default") {} }
    #expect(stopped.value == 1)
  }

  @Test func callerCancellationCancelsTheExactNativeStageAndDrainsRelease() async throws {
    let gate = NativeArrivalBrowserProfileGate(), account = CloudArrivalWriteLifetime(), stage = ArrivalG68Signal()
    let authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {}), released = ArrivalG68Counter()
    try gate.install(subject: Self.subject, authority: authority, policy: { _, _ in }, acquire: { _, _ in
      .init(check: { _ in }, cancel: { stage.open() }, release: { released.value += 1 })
    })
    let work = Task { @MainActor in
      try await gate.withTransaction(profileID: "default", lifetime: account) {
        await stage.wait()
        try Task.checkCancellation()
      }
    }
    await stage.entered()
    work.cancel()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(released.value == 1)
    try gate.requireOrdinaryAccess("default")
  }

  @Test func inheritedTaskCannotWriteAfterItsProfileReservationReturns() async throws {
    let fixture = try ArrivalG68Fixture(), stage = ArrivalG68Signal(), child = ArrivalG68Child()
    defer { fixture.clean() }
    try await fixture.gate.withTransaction(profileID: "default", lifetime: fixture.account) {
      child.task = Task { @MainActor in
        await stage.wait()
        try fixture.gate.withMutation(profileID: "default") { Issue.record("Expired reservation allowed a write") }
      }
    }
    await stage.entered()
    stage.open()
    let task = try #require(child.task)
    await #expect(throws: (any Error).self) { try await task.value }
    #expect(fixture.released == 1)
  }

  @Test func failedNativeAcquisitionReleasesTheReservationSlot() async throws {
    let gate = NativeArrivalBrowserProfileGate(), account = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    try gate.install(subject: Self.subject, authority: authority, policy: { _, _ in }, acquire: { _, _ in
      throw ArrivalReceiveFailure.ownerBusy
    })
    await #expect(throws: (any Error).self) {
      try await gate.withTransaction(profileID: "default", lifetime: account) { 1 }
    }
    try gate.requireOrdinaryAccess("default")
    try await gate.stop()
  }

  @Test func oldDetachCannotRetireANewerAccountBinding() async throws {
    let fixture = try ArrivalG68Fixture()
    defer { fixture.clean() }
    try await fixture.gate.detach(authority: fixture.authority)
    let replacement = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try fixture.gate.install(subject: "other-synthetic-account", authority: replacement,
      policy: { _, _ in }, acquire: { _, _ in .init(check: { _ in }, cancel: {}, release: {}) })
    try await fixture.gate.detach(authority: fixture.authority)
    try fixture.gate.requireAuthority(replacement)
    #expect(throws: (any Error).self) { try fixture.gate.requireAuthority(fixture.authority) }
  }

  @Test func metadataReservationIsTheActualBackendOrdinaryWriterGate() async throws {
    let root = try Self.scratch(), hold = ArrivalG68Signal()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let account = CloudArrivalWriteLifetime(), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let ownerAuthority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    let binding = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device,
      keyEpoch: 3, lifetime: account, authority: ownerAuthority, finalCheck: { _ in })
    try await profiles.arrivalBindOriginalOwner(binding)
    let nativeGate = NativeArrivalBrowserProfileGate()
    try nativeGate.install(subject: Self.subject, authority: ownerAuthority, policy: { _, _ in },
      acquire: { _, _ in .init(check: { _ in }, cancel: { hold.open() }, release: {}) })
    let work = Task {
      try await nativeGate.withTransaction(profileID: "default", lifetime: account) {
        try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: account) {
          await hold.wait()
          _ = try await profiles.rename(id: "default", name: "Imported under the owner reservation")
        }
      }
    }
    await hold.entered()
    await #expect(throws: (any Error).self) { try await profiles.rename(id: "default", name: "Racing ordinary rename") }
    hold.open()
    try await work.value
    #expect(try await profiles.state().profiles.first?.name == "Imported under the owner reservation")
    try authority.withMutation {}
    await profiles.arrivalUnbindOriginalOwner(binding: binding)
    try await profiles.close()
  }

  @Test func bookmarkFirstLocalOriginalSurvivesRemoteReplacementAndRestart() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("marks.json"), owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 3, subject: Self.subject)
    let url = try #require(URL(string: "https://g68.example.test/"))
    #expect(owner.toggle(profile: "default", url: url, title: "Local", favicon: nil) == true)
    let local = try #require(owner.arrivalB7Originals().first)
    let incoming = try Self.bookmark("Remote", parents: [local.versionId], at: local.modifiedAt + 1)
    _ = try owner.arrivalB7Merge(incoming)
    let fresh = NativeBrowserBookmarksStore(file: file)
    #expect(try fresh.arrivalB7Originals() == [local, incoming])
    #expect(try fresh.arrivalB7Snapshot().map(\.title) == ["Remote"])
  }

  @Test func bookmarkRemovalDurablyRetainsItsPreimageWithoutWaitingForDebounce() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("marks.json"), owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 3, subject: Self.subject)
    _ = owner.toggle(profile: "default", url: try #require(URL(string: "https://g68.example.test/")), title: "Local", favicon: nil)
    let original = try #require(owner.arrivalB7Originals().first)
    owner.remove(try #require(owner.all.first))
    let fresh = NativeBrowserBookmarksStore(file: file)
    #expect(try fresh.arrivalB7Snapshot().isEmpty)
    #expect(try fresh.arrivalB7Originals() == [original])
  }

  @Test func malformedLosingBookmarkNeverEntersOriginalCustody() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("marks.json"), owner = NativeBrowserBookmarksStore(file: file)
    let current = try Self.bookmark(at: 100)
    _ = try owner.arrivalB7Merge(current)
    let malformed = try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .bookmark,
      identity: "https://g68.example.test/", fields: CloudValue(.object([
        .init("url", .string("https://g68.example.test/")), .init("title", .string("Old")), .init("addedAt", .number(-1))
      ]))), revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: Self.otherDevice, modifiedAt: 1, keyEpoch: 3))
    let bytes = try Data(contentsOf: file)
    #expect(throws: (any Error).self) { try owner.arrivalB7Merge(malformed) }
    #expect(try Data(contentsOf: file) == bytes)
  }

  @Test func ordinaryBookmarkWriteDetectsAnExternalReplacement() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("marks.json"), owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Merge(Self.bookmark())
    _ = try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 3, subject: Self.subject)
    let replacement = BrowserBookmarks.encode([.init(profileID: "default", url: "https://replacement.example.test/", title: "Other writer")])
    try replacement.write(to: file, options: .atomic)
    owner.remove(try #require(owner.all.first))
    #expect(try Data(contentsOf: file) == replacement)
    #expect(owner.all.map(\.title) == ["First"])
  }

  @Test func failedAccountRebindDoesNotChangeBookmarkOriginalIdentity() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = NativeBrowserBookmarksStore(file: root.appendingPathComponent("marks.json"))
    _ = try owner.arrivalB7Merge(Self.bookmark())
    let first = try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 3, subject: Self.subject)
    #expect(throws: (any Error).self) {
      try owner.arrivalB7Capture(deviceID: Self.otherDevice, keyEpoch: 3, subject: "6337cbea-c2d4-4e9a-84e8-b23a174f3dad")
    }
    #expect(try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 3, subject: Self.subject) == first)
  }

  @Test func tabOriginalRequiresIndependentSealedOwnerReadback() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    _ = tabs.create(profile: "default", show: false)
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    await custody.corruptNextSave()
    await #expect(throws: (any Error).self) { try await tabs.arrivalB7CaptureTabs(authority: authority) }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tabs.json").path))
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test func tabCaptureCannotOverwriteAChangedReferenceFileAfterAwait() async throws {
    let root = try Self.scratch(), pause = ArrivalG68Signal(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    _ = tabs.create(profile: "default", show: false)
    let file = root.appendingPathComponent("tabs.json")
    try await tabs.arrivalB7AttachTabs(subject: Self.subject, deviceID: Self.device, epoch: 3, file: file,
      authority: authority, seal: { bytes in await pause.wait(); return try await custody.save(bytes) },
      open: { try await custody.load($0) })
    let work = Task { try await tabs.arrivalB7CaptureTabs(authority: authority) }
    await pause.entered()
    let competing: NativeRPCValue = .object([.init("subject", .string(Self.subject)), .init("entries", .array([]))])
    let bytes = try competing.encodedJSON()
    try bytes.write(to: file, options: .atomic)
    pause.open()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(try Data(contentsOf: file) == bytes)
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test func foreignDeviceRecoveryDoesNotMutateLiveTabsOrCreatePages() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    _ = tabs.create(profile: "default", show: false)
    let before = tabs.list
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let remote = try Self.tabEntry()
    _ = try await tabs.arrivalB7MergeTab(remote, authority: authority)
    #expect(tabs.list == before && tabs.tabs.allSatisfy { $0.webView == nil })
    #expect(try await tabs.arrivalB7VerifyTab(remote, authority: authority))
    #expect(try BackendArrivalBrowser.record(remote).deviceId == Self.otherDevice)
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test(arguments: ["account", "attachment"])
  func tabFinalReferenceCommitChecksBothFencesAfterSeal(_ revoked: String) async throws {
    let root = try Self.scratch(), pause = ArrivalG68Signal(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), account = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    _ = tabs.create(profile: "default", show: false)
    let file = root.appendingPathComponent("tabs.json")
    try await tabs.arrivalB7AttachTabs(subject: Self.subject, deviceID: Self.device, epoch: 3, file: file,
      authority: authority, seal: { bytes in await pause.wait(); return try await custody.save(bytes) },
      open: { try await custody.load($0) })
    let work = Task { try await tabs.arrivalB7CaptureTabs(authority: authority) }
    await pause.entered()
    if revoked == "account" { account.invalidate() } else { authority.invalidate() }
    pause.open()
    await #expect(throws: (any Error).self) { try await work.value }
    #expect(!FileManager.default.fileExists(atPath: file.path))
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test func tabAcceptedPublicationIsSealedAndSurvivesReconstruction() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let entry = try Self.tabEntry()
    _ = try await tabs.arrivalB7MergeTab(entry, authority: authority)
    let index = try await Self.verified([entry])
    try await tabs.arrivalB7AcceptTabs(index, subject: Self.subject, authority: authority)
    let bytes = try Data(contentsOf: root.appendingPathComponent("tabs.json"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("committedAt"))
    let fileValue = try NativeRPCValue.parseJSON(bytes)
    let proofValue = try #require(fileValue["entries"].elements?.first?["publication"])
    let sealedProof = try JSONDecoder().decode(BackendArrivalKeys.Sealed.self, from: proofValue.encodedJSON())
    let proof = try NativeRPCValue.parseJSON(await custody.load(sealedProof))
    #expect(proof["publications"].elements?.first?["answer"]["committedAt"].number == 700)
    await tabs.arrivalB7DetachTabs(authority: authority)
    let restored = NativeBrowserTabs(persist: false)
    try await Self.attach(restored, root: root, custody: custody, authority: authority)
    #expect(try await restored.arrivalB7VerifyTab(entry, authority: authority))
    #expect(restored.list.tabs.isEmpty)
    await restored.arrivalB7DetachTabs(authority: authority)
  }

  @Test func foreignVerifiedPublicationCannotAlterTheTabOwner() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let entry = try Self.tabEntry()
    _ = try await tabs.arrivalB7MergeTab(entry, authority: authority)
    let file = root.appendingPathComponent("tabs.json"), bytes = try Data(contentsOf: file)
    let foreign = try await Self.verified([entry], subject: "6337cbea-c2d4-4e9a-84e8-b23a174f3dad")
    await #expect(throws: (any Error).self) { try await tabs.arrivalB7AcceptTabs(foreign, subject: Self.subject, authority: authority) }
    #expect(try Data(contentsOf: file) == bytes)
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test(arguments: ["correct", "generation", "committedAt", "descriptor", "request", "original"])
  func commonPublicationAcknowledgementFollowsExactDurableTabReceipt(_ receiptCase: String) async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let entry = try Self.tabEntry()
    _ = try await tabs.arrivalB7MergeTab(entry, authority: authority)
    let index = try await Self.verified([entry]), answer = try #require(index.publication)
    let request = UUID().uuidString.lowercased()
    let receipt = ArrivalIndexPublished(requestId: receiptCase == "request" ? UUID().uuidString.lowercased() : request,
      generation: try .init(receiptCase == "generation" ? 9 : index.generation.value), parentGeneration: .zero,
      descriptorHash: receiptCase == "descriptor" ? String(repeating: "0", count: 64) : answer.descriptorHash,
      inventory: answer.inventory, sequence: try .init(4), committedAt: receiptCase == "committedAt" ? 999 : try #require(answer.committedAt))
    let acknowledged = Mutex(false), file = root.appendingPathComponent("tabs.json")
    let port = NativeBrowserTabs.ArrivalTabPublicationPort(lookup: { _ in receipt }, acknowledge: { actual, owner in
      let raw = try NativeRPCValue.parseJSON(Data(contentsOf: file))
      #expect(actual == request && owner == NativeBrowserTabs.arrivalB7PublicationOwnerID)
      #expect(!(raw["entries"].elements ?? []).allSatisfy { $0["publication"].isNullish })
      #expect(!raw["pendingPublications"][request].isNullish)
      acknowledged.withLock { $0 = true }
    })
    let expected = receiptCase == "original" ? try Self.tabEntry() : entry
    if receiptCase == "correct" {
      try await tabs.arrivalB7RecordTabPublication(requestId: request, expected: [entry], index: index,
        subject: Self.subject, publication: port, authority: authority)
      #expect(acknowledged.withLock { $0 })
    } else {
      await #expect(throws: (any Error).self) {
        try await tabs.arrivalB7RecordTabPublication(requestId: request, expected: [expected], index: index,
          subject: Self.subject, publication: port, authority: authority)
      }
      #expect(!acknowledged.withLock { $0 })
    }
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test func lostLastAcknowledgementRecoversFromTheExactSealedOwnerReceipt() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let entry = try Self.tabEntry()
    _ = try await tabs.arrivalB7MergeTab(entry, authority: authority)
    let index = try await Self.verified([entry]), publication = try #require(index.publication)
    let request = UUID().uuidString.lowercased(), calls = Mutex(0)
    let receipt = ArrivalIndexPublished(requestId: request, generation: index.generation, parentGeneration: .zero,
      descriptorHash: publication.descriptorHash, inventory: publication.inventory, sequence: try .init(4),
      committedAt: try #require(publication.committedAt))
    let lost = NativeBrowserTabs.ArrivalTabPublicationPort(lookup: { _ in receipt }, acknowledge: { _, _ in
      calls.withLock { $0 += 1 }
      throw ArrivalReceiveFailure.interrupted
    })
    await #expect(throws: (any Error).self) {
      try await tabs.arrivalB7RecordTabPublication(requestId: request, expected: [entry], index: index,
        subject: Self.subject, publication: lost, authority: authority)
    }
    let file = root.appendingPathComponent("tabs.json")
    #expect(try !NativeRPCValue.parseJSON(Data(contentsOf: file))["pendingPublications"][request].isNullish)
    await tabs.arrivalB7DetachTabs(authority: authority)
    let restarted = NativeBrowserTabs(persist: false)
    try await Self.attach(restarted, root: root, custody: custody, authority: authority)
    let completed = NativeBrowserTabs.ArrivalTabPublicationPort(lookup: { _ in nil }, acknowledge: { retry, owner in
      #expect(retry == request && owner == NativeBrowserTabs.arrivalB7PublicationOwnerID)
      calls.withLock { $0 += 1 }
    })
    try await restarted.arrivalB7RecordTabPublication(requestId: request, expected: [entry], index: index,
      subject: Self.subject, publication: completed, authority: authority)
    #expect(calls.withLock { $0 } == 2)
    #expect(try NativeRPCValue.parseJSON(Data(contentsOf: file))["pendingPublications"].isNullish)
    await restarted.arrivalB7DetachTabs(authority: authority)
  }

  @Test func absentTabOwnerRefusesBeforePublicationJournalLookup() async throws {
    let tabs = NativeBrowserTabs(persist: false), lookedUp = Mutex(0)
    let entry = try Self.tabEntry(), index = try await Self.verified([entry])
    let port = NativeBrowserTabs.ArrivalTabPublicationPort(lookup: { _ in lookedUp.withLock { $0 += 1 }; return nil },
      acknowledge: { _, _ in Issue.record("An absent owner acknowledged a receipt") })
    await #expect(throws: (any Error).self) {
      try await tabs.arrivalB7RecordTabPublication(requestId: UUID().uuidString.lowercased(), expected: [entry],
        index: index, subject: Self.subject, publication: port,
        authority: BackendArrivalW5Browser.Authority(lifetime: .init(), current: {}))
    }
    #expect(lookedUp.withLock { $0 } == 0)
  }

  @Test func tabRecoveryCannotActAsAnAIBinRestoreRoute() async throws {
    let root = try Self.scratch(), custody = ArrivalG68SealedOwner(root: try Self.scratch())
    defer { try? FileManager.default.removeItem(at: root) }
    defer { custody.clean() }
    let tabs = NativeBrowserTabs(persist: false), authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.attach(tabs, root: root, custody: custody, authority: authority)
    let original = try Self.tabEntry(), record = try BackendArrivalBrowser.record(original)
    let removed = try BackendArrivalBrowser.entry(record,
      revision: .init(id: UUID().uuidString.lowercased(), parents: [original.versionId], deviceId: Self.device, modifiedAt: 20, keyEpoch: 3),
      removed: .init(intentId: UUID().uuidString.lowercased(), by: "ai", at: 20, scope: "everywhere",
        mac: Self.device, session: "Synthetic AI session", group: UUID().uuidString.lowercased()))
    await #expect(throws: (any Error).self) { try await tabs.arrivalB7MergeTab(removed, authority: authority) }
    #expect(tabs.list.tabs.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tabs.json").path))
    await tabs.arrivalB7DetachTabs(authority: authority)
  }

  @Test(arguments: ["changed", "missing", "symlink"])
  func screenshotCustodyNeverReceivesAnUnverifiedLiveFile(_ defect: String) throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Data("synthetic-image-encoding".utf8), source = root.appendingPathComponent("saved.png")
    if defect == "changed" { try Data("different-image".utf8).write(to: source) }
    if defect == "symlink" {
      let target = root.appendingPathComponent("target.png")
      try bytes.write(to: target)
      try FileManager.default.createSymbolicLink(at: source, withDestinationURL: target)
    }
    #expect(throws: (any Error).self) { try NativeCompositionBrowser.arrivalVerifySavedShot(source: source, bytes: bytes) }
  }

  @Test func screenshotUploadReadsTheG27LockedOriginalAfterLiveFileChanges() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("saved.png"), bytes = Data("synthetic-png-capture".utf8)
    try bytes.write(to: source)
    let entry = try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .screenshot, identity: "actual-owner-shot-id",
      fields: CloudValue(.object([.init("title", .string("Saved image"))])),
      file: PortablePath(anchor: .deck, segments: ["screenshots", "saved.png"])),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: Self.device, modifiedAt: 10, keyEpoch: 3),
      content: .init(bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes)))
    let account = CloudArrivalWriteLifetime(), immutable = ArrivalG68PinnedOwner()
    let exports = NativeArrivalBrowserSourceExports(port: .init(retain: { entry, source, lifetime in
      try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source, lifetime: lifetime) { read in
        try await immutable.pin(entry, read: read)
      }
    }, read: { original, offset, maximum in try await immutable.read(original, offset: offset, maximum: maximum) }),
      lifetime: account, current: {})
    try NativeCompositionBrowser.arrivalVerifySavedShot(source: source, bytes: bytes)
    _ = try await exports.export(entry, source: source)
    try Data("later-live-image".utf8).write(to: source)
    #expect(try await exports.read(entry, offset: .zero, maximum: 1024) == bytes)
    exports.stop()
    await #expect(throws: (any Error).self) { try await exports.read(entry, offset: .zero, maximum: 1024) }
  }
}

@MainActor
private final class ArrivalG68Child { var task: Task<Void, Error>? }

@MainActor
private final class ArrivalG68Counter { var value = 0 }

@MainActor
private final class ArrivalG68Signal {
  private var openValue = false
  private var reached = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var observers: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    reached = true
    for observer in observers { observer.resume() }
    observers.removeAll()
    if !openValue { await withCheckedContinuation { waiting.append($0) } }
  }
  func entered() async { if !reached { await withCheckedContinuation { observers.append($0) } } }
  func open() { openValue = true; for waiter in waiting { waiter.resume() }; waiting.removeAll() }
}

@MainActor
private final class ArrivalG68Fixture {
  let root: URL
  let file: URL
  let bookmarks: NativeBrowserBookmarksStore
  let gate = NativeArrivalBrowserProfileGate()
  let account = CloudArrivalWriteLifetime()
  let authority: BackendArrivalW5Browser.Authority
  var denial: String?
  var expectedVersions: [String] = []
  var acquired = 0
  var released = 0
  init() throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("g68-owner-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    file = root.appendingPathComponent("bookmarks.json")
    bookmarks = NativeBrowserBookmarksStore(file: file)
    authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
    try gate.install(subject: "79b7d90c-28c7-44d0-9eb5-6e60eb4053c8", authority: authority, policy: { [weak self] _, expected in
      guard let self else { throw CancellationError() }
      if self.denial != nil { throw BackendArrivalB7Failure.staleRevision }
      if let expected { self.expectedVersions.append(expected.versionId) }
    }, acquire: { [weak self] _, _ in
      guard let self else { throw CancellationError() }
      self.acquired += 1
      return .init(check: { _ in }, cancel: {}, release: { [weak self] in self?.released += 1 })
    })
    try bookmarks.arrivalB7UseProfileGate(gate)
  }
  func clean() { try? FileManager.default.removeItem(at: root) }
}

private actor ArrivalG68SealedOwner {
  nonisolated let root: URL
  private let key = SymmetricKey(data: Data(repeating: 71, count: 32))
  private var corrupt = false
  init(root: URL) { self.root = root }
  nonisolated func clean() { try? FileManager.default.removeItem(at: root) }
  func corruptNextSave() { corrupt = true }
  func save(_ bytes: Data) throws -> BackendArrivalKeys.Sealed {
    let id = UUID().uuidString.lowercased(), encrypted = try AES.GCM.seal(bytes, using: key)
    var disk = try #require(encrypted.combined)
    if corrupt { disk[disk.startIndex] ^= 1; corrupt = false }
    try disk.write(to: root.appendingPathComponent(id), options: .atomic)
    return .init(reference: id, rawBytes: Int64(bytes.count), rawSha256: CloudSyncBytes.hash(bytes))
  }
  func load(_ material: BackendArrivalKeys.Sealed) throws -> Data {
    guard UUID(uuidString: material.reference) != nil else { throw CloudFailure.invalidRequest }
    let disk = try Data(contentsOf: root.appendingPathComponent(material.reference))
    return try AES.GCM.open(AES.GCM.SealedBox(combined: disk), using: key)
  }
}

private actor ArrivalG68PinnedOwner {
  private var original: ArrivalPinnedRangeStage.Original?
  private var bytes = Data()
  func pin(_ entry: ArrivalEntry, read: BackendArrivalBrowserFileCustody.Read) async throws -> ArrivalPinnedRangeStage.Original {
    var received = Data(), offset: Int64 = 0
    while offset < entry.rawBytes.value {
      let piece = try await read(offset, 4096)
      guard !piece.isEmpty else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      received.append(piece); offset += Int64(piece.count)
    }
    guard CloudSyncBytes.hash(received) == entry.rawSha256 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    let value = ArrivalPinnedRangeStage.Original(sourceId: "g68-scratch-file-owner", originalId: UUID().uuidString.lowercased(),
      rawBytes: Int64(received.count), rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    original = value; bytes = received; return value
  }
  func read(_ candidate: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
    guard candidate == original, offset >= 0, offset <= Int64(bytes.count) else { throw ArrivalFailure.unavailable }
    let start = Int(offset)
    return bytes.subdata(in: start..<min(bytes.count, start + maximum))
  }
}


private struct ArrivalG68IndexWire: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
  let descriptorValue: ArrivalDescriptor
  let parts: [Int: Data]
  let key: Data
  let publicKey: CloudPublicJWK
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptorValue.bundleId else { throw ArrivalReceiveFailure.unknownIndex }
    return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(descriptorValue),
      descriptor: descriptorValue, authorSignPublicJwk: publicKey)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    guard descriptor == descriptorValue, let bytes = parts[partNumber] else { throw ArrivalReceiveFailure.unknownIndex }
    return bytes
  }
  func authorKey(deviceId: String) async throws -> CloudPublicJWK { publicKey }
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 3 else { throw CloudFailure.secretsLocked }
    return key
  }
  func stage(entry: ArrivalEntry) async throws { throw ArrivalReceiveFailure.unsupportedPlacement }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalReceiveFailure.unsupportedPlacement }
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalReceiveFailure.unsupportedPlacement }
  func abandon(entry: ArrivalEntry) async throws { throw ArrivalReceiveFailure.unsupportedPlacement }
}
