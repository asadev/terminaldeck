import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Scratch profile journals and the real encrypted range stage. Native callbacks are scripted;
/// no person's WebKit store, account, app, Keychain, browser window or service is opened.
@Suite(.serialized)
@MainActor
final class ArrivalBrowserSupplierTests {
  private static let subject = "cfb05d69-0131-49af-a65b-de3518a1188e"
  private static let device = "d119bcec-2d28-4b5e-9ad1-8bc4fa17468f"
  private enum Failure: Error, Equatable { case nativeWrite, unexpectedPage }

  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("browser-supplier-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private func authority() -> BackendArrivalW5Browser.Authority {
    .init(lifetime: .init(), current: {})
  }
  private func cookie(_ name: String, _ value: String) -> CloudBrowserCookie {
    .init(profileId: "default", domain: "supplier.example.test", path: "/", name: name, value: value,
      hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
  }
  private func entry(_ cookie: CloudBrowserCookie, parent: ArrivalEntry) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: cookie.profileId, recordType: .cookie, identity: cookie.identity,
      fields: CloudValue(try NativeRPCValue.parseJSON(JSONEncoder().encode(cookie)))),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [parent.versionId], deviceId: Self.device,
        modifiedAt: parent.modifiedAt + 1, keyEpoch: 1))
  }
  private var cipher: BackendBrowserPasswordsCipher {
    let key = SymmetricKey(data: Data(repeating: 83, count: 32))
    return .init(available: { true }, decrypt: { data in
      let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key)
      guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.nativeWrite }
      return text
    }, encrypt: { text, _ in
      guard let sealed = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw Failure.nativeWrite }
      return sealed
    })
  }

  @Test func profileReservationExcludesRealBridgeAndTabWritersUntilRelease() async throws {
    let tabs = NativeBrowserTabs(persist: false)
    let bridge = NativeBrowserDataBridge(tabs: tabs, authorizeFetch: { _, _, _ in throw Failure.unexpectedPage })
    let gate = NativeArrivalBrowserProfileGate(), authority = authority()
    let migration = NativeBrowserCookieMigration(), root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    try tabs.arrivalB7UseProfileGate(gate)
    try gate.install(subject: Self.subject, authority: authority, policy: { _, _ in }, acquire: { profile, lifetime in
      let token = try await migration.arrivalReserve(dataRoot: root)
      let partition = try await bridge.arrivalAcquireDataReservation(profileID: profile, lifetime: lifetime)
      return .init(check: { _ in }, cancel: {}, release: {
        bridge.arrivalReleaseDataReservation(partition)
        migration.arrivalRelease(dataRoot: root, token: token)
      })
    })
    try await gate.withTransaction(profileID: "default", lifetime: authority.lifetime) {
      let count = tabs.tabs.count
      let ordinary = Task.detached { @MainActor in tabs.create(show: false).id }
      _ = await ordinary.value
      #expect(tabs.tabs.count == count)
      await #expect(throws: (any Error).self) {
        _ = try await bridge.handle("browser-data:cookies:set", ["partition": BackendBrowserProfile.partition(for: "default")])
      }
      #expect(throws: ArrivalReceiveFailure.ownerBusy) { try gate.requireOrdinaryAccess("default") }
      let retry = await migration.run(dataRoot: root, retry: true)
      #expect(!retry.complete && !retry.errors.isEmpty)
    }
    try gate.requireOrdinaryAccess("default")
    _ = tabs.create(show: false)
    #expect(tabs.tabs.count == 1)
    await bridge.shutdown()
    authority.invalidate()
    try await gate.detach(authority: authority)
    try gate.requireOrdinaryAccess("default")
    #expect(throws: CancellationError.self) { try authority.withMutation {} }
  }

  @MainActor private final class NativeCookies {
    var rows: [CloudBrowserCookie]
    var failAfterWrite = false
    var rollbacks = 0
    init(_ rows: [CloudBrowserCookie]) { self.rows = rows }
    var port: NativeArrivalBrowserCookies.Native {
      .init(read: { self.rows }, put: { incoming in
        self.rows.removeAll { $0.identity == incoming.identity }
        self.rows.append(incoming)
        if self.failAfterWrite { throw Failure.nativeWrite }
      }, replace: { previous in self.rows = previous; self.rollbacks += 1 })
    }
  }

  @Test func cookieAdapterCommitsIndependentPartitionAndRollsBackARealPreparedWrite() async throws {
    let root = try scratch(), authority = authority()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let binding = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 1,
      lifetime: authority.lifetime, authority: authority, finalCheck: { _ in })
    try await profiles.arrivalBindOriginalOwner(binding)
    try await profiles.arrivalBindCookieOriginals(cipher: cipher, lifetime: authority.lifetime)
    let native = NativeCookies([cookie("one", "prior"), cookie("unrelated", "keep")])
    let port = native.port
    let first = try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
      try await NativeArrivalBrowserCookies.capture("default", profiles: profiles, authority: authority, native: port, check: {})
    }
    let cookieFile = root.appendingPathComponent("browser-cookie-originals.bin")
    let beforeRepeatedScan = try Data(contentsOf: cookieFile)
    _ = try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
      try await NativeArrivalBrowserCookies.capture("default", profiles: profiles, authority: authority, native: port, check: {})
    }
    #expect(try Data(contentsOf: cookieFile) == beforeRepeatedScan)
    let matching = try first.filter { try NativeArrivalBrowserCookies.cookie($0).name == "one" }
    let prior = try #require(matching.first)
    let incoming = try entry(cookie("one", "arrived"), parent: prior)
    let receipt = try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
      try await NativeArrivalBrowserCookies.place(incoming, profiles: profiles, authority: authority, native: port, check: {})
    }
    #expect(receipt.versionId == incoming.versionId)
    #expect(native.rows.contains(cookie("unrelated", "keep")))
    native.failAfterWrite = true
    let failed = try entry(cookie("one", "must-roll-back"), parent: incoming)
    await #expect(throws: Failure.nativeWrite) {
      try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
        try await NativeArrivalBrowserCookies.place(failed, profiles: profiles, authority: authority, native: port, check: {})
      }
    }
    #expect(native.rows.contains(cookie("one", "arrived")) && native.rollbacks == 1)
    #expect(try await profiles.arrivalPendingCookieImports(lifetime: authority.lifetime).isEmpty)
    let afterRollback = native.rows
    let falselyPlaced = try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
      try await profiles.arrivalVerifyCookieOriginal(failed, readback: afterRollback, lifetime: authority.lifetime)
    }
    #expect(!falselyPlaced)
    // Stop between native mutation and durable commit. Only the real pending journal can
    // identify which partition to restore when a new owner opens after that interruption.
    native.failAfterWrite = false
    let interrupted = try entry(cookie("one", "interrupted"), parent: incoming)
    try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: authority.lifetime) {
      let revision = try await profiles.arrivalCookiePartitionRevision(profileID: "default", lifetime: authority.lifetime)
      try await profiles.arrivalPrepareCookieImport(interrupted, expectedPartition: revision, lifetime: authority.lifetime)
      try await port.put(NativeArrivalBrowserCookies.cookie(interrupted))
    }
    #expect(native.rows.contains(cookie("one", "interrupted")))
    try await profiles.close()
    // Independently reopen the encrypted original journal, rather than inspecting the old actor.
    let resumed = self.authority()
    let resumedBinding = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 1,
      lifetime: resumed.lifetime, authority: resumed, finalCheck: { _ in })
    let reopened = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await reopened.open()
    try await reopened.arrivalBindOriginalOwner(resumedBinding)
    try await reopened.arrivalBindCookieOriginals(cipher: cipher, lifetime: resumed.lifetime)
    _ = try await reopened.arrivalWithProfileReservation(profileID: "default", lifetime: resumed.lifetime) {
      try await NativeArrivalBrowserCookies.capture("default", profiles: reopened, authority: resumed, native: port, check: {})
    }
    #expect(native.rows.contains(cookie("one", "arrived")) && native.rollbacks == 2)
    let actual = native.rows
    let verified = try await reopened.arrivalWithProfileReservation(profileID: "default", lifetime: resumed.lifetime) {
      try await reopened.arrivalVerifyCookieOriginal(incoming, readback: actual, lifetime: resumed.lifetime)
    }
    #expect(verified)
    #expect(try await reopened.arrivalPendingCookieImports(lifetime: resumed.lifetime).isEmpty)
    try await reopened.close()
  }

  @Test func nativeSiteDomainsCannotMasqueradeAsAnExhaustiveOriginOriginal() async throws {
    typealias Export = NativeArrivalWebKitExport
    let inventory = Export.nativeInventory(unresolvedSites: ["inactive.example.test", "inactive.example.test"])
    #expect(!inventory.exhaustive && inventory.origins.isEmpty && inventory.unresolvedSites == ["inactive.example.test"])
    let reader = Export.Reader(profileID: "default", revision: UUID().uuidString.lowercased(), inventory: inventory,
      check: {}, page: { _ in throw Failure.unexpectedPage }, retainBinary: { _, _ in throw Failure.unexpectedPage }, report: { _ in })
    await #expect(throws: Export.Incomplete.self) {
      while try await reader.next() != nil { }
    }
    let empty = Export.nativeInventory(unresolvedSites: [])
    #expect(empty.exhaustive && empty.origins.isEmpty)
  }

  @Test func acceptedBrowserHandoffKeepsTheRealStageAndRejectsPartialOrRetiredContent() async throws {
    let root = try scratch(), authority = authority()
    defer { try? FileManager.default.removeItem(at: root) }
    let stage = try ArrivalPinnedRangeStage(directory: root, subject: Self.subject, unlock: SupplierUnlock(), lifetime: authority.lifetime)
    let bytes = Data(repeating: 73, count: 4097)
    let entry = try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .siteData,
      identity: "logical-profile", fields: .init(.object([])), file: PortablePath(anchor: .deck, segments: ["browser", "profile-values"])),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: Self.device, modifiedAt: 1, keyEpoch: 1),
      content: .init(bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes)))
    let handoff = try await NativeArrivalBrowserReceivedContent.begin(entry, stage: stage, authority: authority)
    try await handoff.write(offset: .zero, bytes: bytes.prefix(2048))
    await #expect(throws: BackendArrivalW5Browser.Failure.incompleteContent) { try await handoff.accepted() }
    try await handoff.write(offset: ArrivalCounter(2048), bytes: bytes.dropFirst(2048))
    let actual = try await handoff.accepted()
    #expect(try await stage.begin(actual) == handoff.stageID)
    #expect(try await stage.read(stageId: handoff.stageID, offset: 0, maximumBytes: bytes.count) == bytes)
    #expect(try await stage.read(stageId: handoff.stageID, offset: Int64(bytes.count), maximumBytes: 1).isEmpty)
    let content = try BackendArrivalOriginalContent(directory: root.appendingPathComponent("references"),
      subject: Self.subject, stage: stage, unlock: SupplierUnlock(), lifetime: authority.lifetime,
      current: {}, disposition: { _ in .required }, changed: { _ in })
    let retained = try await content.retain(entry: entry) { offset, maximum in
      try await stage.read(stageId: handoff.stageID, offset: offset, maximumBytes: maximum)
    }
    let reopenedOriginal = try await content.original(for: entry)
    #expect(retained == actual && reopenedOriginal == actual)
    #expect(try await content.read(retained, offset: 0, maximumBytes: bytes.count) == bytes)
    let foreign = try BackendArrivalBrowser.entry(BackendArrivalBrowser.record(entry),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [entry.versionId], deviceId: Self.device,
        modifiedAt: 2, keyEpoch: 1), content: .init(bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes)))
    #expect(try await content.original(for: foreign) == nil)
    await content.stop()
    authority.invalidate()
    await #expect(throws: CancellationError.self) { try await handoff.accepted() }
  }
}

private struct SupplierUnlock: ArrivalUnlockPort {
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 1 else { throw CloudFailure.secretsLocked }
    return Data(repeating: 39, count: 32)
  }
}
