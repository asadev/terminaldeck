import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written fixtures only. Real scratch browser actors, their actual saved keeper, synthetic
/// account keys and receiver-verified synthetic publications. No Keychain, WebKit, account,
/// network, provider, installed app, UI, host, session or process is opened by this suite.
@Suite(.serialized)
final class ArrivalG26Tests: Sendable {
  private static let subject = "88a872a8-827f-4301-afbd-dc35ec62428d"
  private static let device = "d5c0df61-ae27-497f-981a-cbf0a7426b38"
  private static let otherSubject = "8809ab32-e6f6-43e3-a838-bef67ace8c0e"
  private static let secondProfile = "204738ba-d21c-4899-8b8d-08ab67001428"
  private static let key = SymmetricKey(data: Data(repeating: 0x63, count: 32))

  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-g26-" + UUID().uuidString.lowercased(), isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private static var cipher: BackendBrowserPasswordsCipher {
    .init(available: { true }, decrypt: { blob in
      let data = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: key)
      guard let text = String(data: data, encoding: .utf8) else { throw CloudFailure.invalidRequest }
      return text
    }, encrypt: { text, _ in
      guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw CloudFailure.secretsLocked }
      return combined
    })
  }
  private static var host: BackendBrowserPasswordsHost {
    .init(tab: { _ in nil }, fill: { _, _, _ in throw ArrivalFailure.unavailable },
      copy: { _ in throw ArrivalFailure.unavailable }, reveal: { _ in throw ArrivalFailure.unavailable })
  }
  private struct Fixture: Sendable {
    let root: URL
    let profiles: BackendBrowserProfiles
    let passwords: BackendBrowserPasswords
    let keeper: BackendProjectSecretFilesSavedDeleteOwner
    let binding: BackendBrowserArrivalBinding
  }
  private static func make(root: URL? = nil, active: Bool = true, cookies: Bool = true,
    finalCheck: @escaping @Sendable ([ArrivalEntry]) throws -> Void = { _ in },
    beforeProfile: @escaping @Sendable (String) async throws -> Void = { _ in },
    clearing: @escaping @Sendable (String) async throws -> Void = { _ in },
    passwordHost: BackendBrowserPasswordsHost? = nil) async throws -> Fixture {
    let root = try root ?? scratch()
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: clearing)
    try await profiles.open()
    let passwords = try BackendBrowserPasswords(dataRoot: root, cipher: cipher, host: passwordHost ?? host,
      requireWriter: {}, requireProfile: { try await beforeProfile($0); try await profiles.requireProfile($0) })
    try await passwords.open(upgradeLegacy: false)
    let domain = BackendCloudBrowserPasswordsDomain(profiles: profiles, passwords: passwords)
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let binding = try BackendBrowserArrivalBinding(subject: subject, deviceID: device, keyEpoch: 2,
      lifetime: lifetime, authority: authority, finalCheck: finalCheck)
    let keeper = domain.deleteRuleStore(stateRoot: root.appendingPathComponent("account"), gate: { true },
      removeCompared: { try await passwords.arrivalRemoveCompared($0, lifetime: lifetime) },
      serviceClock: { 90_000 }, now: { 80_000 })
    if active {
      await keeper.use(keys: .init(epoch: 2, sharedKey: key, local: key))
      try await keeper.arrivalBind(lifetime)
      try await keeper.arrivalConfigure(deviceId: device)
      try await profiles.arrivalBindOriginalOwner(binding)
      try await passwords.arrivalBindOriginalOwner(binding, keeper: keeper)
      let metadataCipher = try await passwords.arrivalOriginalsCipher(lifetime: lifetime)
      try await profiles.arrivalBindCookieOriginals(cipher: metadataCipher, lifetime: lifetime)
      if cookies {
        _ = try await profiles.arrivalWithProfileReservation(profileID: "default", lifetime: lifetime) {
          try await profiles.arrivalCaptureCookies(profileID: "default", cookies: [], complete: true, lifetime: lifetime)
        }
      }
    }
    return .init(root: root, profiles: profiles, passwords: passwords, keeper: keeper, binding: binding)
  }
  private static func login(_ index: Int = 0, password: String = "synthetic-value", at: Double = 41) -> BackendCloudBrowserPassword {
    .init(profileId: "default", origin: "https://fixture-\(index).example.test", username: "fixture-\(index)", password: password, updatedAt: at)
  }
  private static func entry(_ value: BackendCloudBrowserPassword, parents: [String] = [], version: String = UUID().uuidString.lowercased()) throws -> ArrivalEntry {
    let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, value.identity, .browserPassword, value)
    return try BackendArrivalBrowserPasswords.entry(record, versionId: version, parents: parents,
      originDeviceId: device, modifiedAt: Int64(value.updatedAt), keyEpoch: 2)
  }
  private static func save(_ value: BackendCloudBrowserPassword, fixture: Fixture, parents: [String] = []) async throws -> ArrivalEntry {
    let original = try entry(value, parents: parents)
    _ = try await BackendArrivalW5Browser.$importedEntry.withValue(original) { try await fixture.passwords.cloudMerge(value) }
    return original
  }
  private static func collect(_ stream: AsyncThrowingStream<ArrivalEntry, Error>) async throws -> [ArrivalEntry] {
    var result: [ArrivalEntry] = []
    for try await row in stream { result.append(row) }
    return result
  }
  private static func cookie(value: String = "synthetic-cookie", profile: String = "default") -> CloudBrowserCookie {
    .init(profileId: profile, domain: "fixture.example.test", path: "/", name: "fixture", value: value,
      hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
  }
  private static func cookieEntry(_ value: CloudBrowserCookie, parents: [String] = []) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: value.profileId, recordType: .cookie, identity: value.identity,
      fields: CloudValue(NativeRPCValue.parseJSON(JSONEncoder().encode(value)))),
      revision: .init(id: UUID().uuidString.lowercased(), parents: parents, deviceId: device, modifiedAt: 43, keyEpoch: 2))
  }

  @Test func profileRevisionsAndParentsSurviveOwnerReopen() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await Self.collect(f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    _ = try await f.profiles.rename(id: "default", name: "Changed")
    let reopened = try await Self.make(root: f.root)
    let second = try await Self.collect(reopened.profiles.arrivalOriginalEntries(lifetime: reopened.binding.lifetime))
    let old = try #require(first.first { $0.payload.raw["recordType"].string == "profile" })
    let replacement = try #require(second.first { $0.recordId == old.recordId && $0.versionId != old.versionId })
    #expect(second.contains(old))
    #expect(replacement.parents.contains(old.versionId))
    #expect(replacement.originDeviceId == Self.device)
    #expect(try await reopened.profiles.arrivalB7Verify(old))
  }
  @Test func cookieValuesOriginalParentsAndPartitionCutSurviveReopen() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
      try await f.profiles.arrivalCaptureCookies(profileID: "default", cookies: [Self.cookie()], complete: true, lifetime: f.binding.lifetime)
    }
    let old = try #require(first.first)
    let newer = try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
      try await f.profiles.arrivalCaptureCookies(profileID: "default", cookies: [Self.cookie(value: "replacement")], complete: true, lifetime: f.binding.lifetime)
    }
    let next = try #require(newer.first { $0.versionId != old.versionId })
    #expect(next.parents.contains(old.versionId))
    let bytes = try Data(contentsOf: f.root.appendingPathComponent("browser-cookie-originals.bin"))
    #expect(bytes.range(of: Data("synthetic-cookie".utf8)) == nil)
    let reopened = try await Self.make(root: f.root, cookies: false)
    let entries = try await Self.collect(reopened.profiles.arrivalOriginalEntries(lifetime: reopened.binding.lifetime))
    #expect(entries.contains(old) && entries.contains(next))
    #expect(old.modifiedAt == 0)
  }
  @Test func passwordsKeepAuthenticOriginalsAndLosersAcrossReopen() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let old = try await Self.save(Self.login(), fixture: f)
    let next = try await Self.save(Self.login(password: "changed", at: 42), fixture: f, parents: [old.versionId])
    let reopened = try await Self.make(root: f.root)
    let originals = try await Self.collect(reopened.passwords.arrivalOriginalEntries(lifetime: reopened.binding.lifetime))
    #expect(originals.contains(old) && originals.contains(next))
    #expect(try await reopened.passwords.arrivalB7VerifyOriginal(old))
    #expect(try await reopened.passwords.arrivalB7VerifyOriginal(next))
  }
  @Test(arguments: [1_000, 9_000])
  func passwordMetadataUsesActualEncryptedOwnerPastLegacyEnvelopeSize(_ count: Int) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("browser-logins.bin")
    try BackendBrowserMetadataFile.write(file, cipher: Self.cipher, finalCheck: {}) { writer in
      try writer.append("passwords", Data())
      for index in 0..<count { try writer.append("login", JSONEncoder().encode(Self.login(index, password: String(repeating: "s", count: 1_024)))) }
    }
    let f = try await Self.make(root: root)
    let originals = try await Self.collect(f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    #expect(originals.count == count)
    let last = Self.login(count - 1, password: String(repeating: "s", count: 1_024))
    #expect(originals.contains { $0.recordId == last.identity })
    if count == 9_000 {
      let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
      #expect((size?.int64Value ?? 0) > 8 * 1_024 * 1_024)
    }
  }
  @Test(arguments: ["profile", "bookmark"])
  func originalCodecStreamsLargeMetadataPartitionsWithoutWholeEnvelopeParser(_ kind: String) throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("metadata")
    let count = 70_000
    try BackendBrowserMetadataFile.write(file, finalCheck: {}) { writer in
      try writer.append("originals.subject", Data(Self.subject.utf8))
      for index in 0..<count {
        let id = UUID().uuidString.lowercased()
        let type: BackendArrivalBrowser.RecordType = kind == "profile" ? .profile : .bookmark
        let record = BackendArrivalBrowser.Record(profileId: "default", recordType: type, identity: id,
          fields: CloudValue(.object([.init("originalMetadata", .string(String(repeating: "m", count: 1_024))), .init("position", .number(Double(index)))])))
        var ledger = BackendArrivalB7Originals()
        try ledger.bind(subject: Self.subject)
        _ = try ledger.admit(record, deviceID: Self.device, keyEpoch: 2, modifiedAt: 1)
        try writer.append("originals.record", JSONEncoder().encode(ledger))
      }
    }
    var read = BackendBrowserOriginalCatalog()
    try BackendBrowserMetadataFile.read(file) { type, data in
      let recognized = try read.read(type: type, data: data, prefix: "originals")
      #expect(recognized)
    }
    #expect(read.all.count == count)
    #expect(read.all.contains { $0.payload.raw["fields"]["position"].number == Double(count - 1) })
    // This tests the shared actual-owner codec. Native bookmark writer integration is a separate
    // g68 obligation; it is deliberately not represented as a proven native bookmark export.
  }
  @Test func manyProfileRowsOpenThroughTheActualOwnerWithoutTruncation() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let count = 12_000
    try BackendBrowserMetadataFile.write(root.appendingPathComponent("browser-profiles.json"), finalCheck: {}) { writer in
      try writer.append("profiles", Data("default".utf8))
      let first = BackendBrowserProfile(id: "default", name: "Default", createdAt: 0, avatar: "")
      try writer.append("profile", first.wireValue.encodedJSON())
      for index in 1..<count {
        let profile = BackendBrowserProfile(id: UUID().uuidString.lowercased(), name: "Profile \(index)", createdAt: Double(index), avatar: "")
        try writer.append("profile", profile.wireValue.encodedJSON())
      }
    }
    let owner = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await owner.open()
    let state = try await owner.state()
    #expect(state.profiles.count == count)
    #expect(state.profiles.last?.name == "Profile \(count - 1)")
  }
  @Test func realSavedKeeperReceivesAcceptedOriginalAndParentsBeforeRemoval() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let old = try await Self.save(Self.login(), fixture: f)
    let current = try await Self.save(Self.login(password: "changed", at: 42), fixture: f, parents: [old.versionId])
    let index = try await Self.verified([current])
    try await f.passwords.arrivalAcceptOriginalCatalog(index, subject: Self.subject)
    let receipt = try await f.keeper.arrivalPublication(current.versionId)
    #expect(receipt == index.publication)
    let reopened = try await Self.make(root: f.root)
    #expect(try await reopened.keeper.arrivalPublication(current.versionId) == index.publication)
    let actor = CloudDeleteActor(by: .ai, mac: Self.device, macName: "Fixture Mac", session: "Fixture session", agent: nil,
      at: 50, group: UUID().uuidString.lowercased())
    let deletion = try BackendArrivalW8Delete.publication([current], scope: .everywhere, actor: actor)
    let removed = try #require(deletion.entries.first)
    let removalIndex = try await Self.verified(deletion.entries, generation: 2, intent: deletion.intent)
    try await reopened.passwords.arrivalRemoveVerifiedPassword(removed, index: removalIndex, lifetime: reopened.binding.lifetime)
    #expect(try await reopened.passwords.summaries(profileID: "default").isEmpty)
    // No Bin method is invoked. Accepted service time is inspected through the keeper's
    // publication port, and actual compared removal through its ordinary password store.
    #expect(try await reopened.keeper.arrivalPublication(current.versionId) != nil)
  }
  @Test(arguments: ["mark", "choice", "cas", "account"])
  func ordinaryMutationRechecksFinalOwnerGuardAndKeepsTheSameKeeper(_ reason: String) async throws {
    let policy = ArrivalG26Policy()
    let armed = ArrivalG26Flag()
    let barrier = ArrivalG26Barrier()
    let f = try await Self.make(finalCheck: { _ in try policy.check() }, beforeProfile: { _ in
      if armed.isSet { await barrier.pause() }
    })
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let before = try Data(contentsOf: f.passwords.file)
    armed.set(true)
    let mutation = Task { try await f.passwords.forget(profileID: "default", origin: Self.login().origin, username: Self.login().username) }
    await barrier.entered()
    policy.refuse(reason)
    await barrier.release()
    await #expect(throws: (any Error).self) { try await mutation.value }
    #expect(try Data(contentsOf: f.passwords.file) == before)
    armed.set(false)
    policy.allow()
    try await f.passwords.arrivalBindOriginalOwner(f.binding, keeper: f.keeper)
    #expect(try await f.passwords.summaries(profileID: "default").count == 1)
  }
  @Test(arguments: ["account", "attachment"])
  func cancellationAtFinalEncryptedCommitPreservesPriorBytes(_ fence: String) async throws {
    let barrier = ArrivalG26Barrier()
    let armed = ArrivalG26Flag()
    let f = try await Self.make(beforeProfile: { _ in if armed.isSet { await barrier.pause() } })
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let before = try Data(contentsOf: f.passwords.file)
    armed.set(true)
    let mutation = Task { try await f.passwords.forget(profileID: "default", origin: Self.login().origin, username: Self.login().username) }
    await barrier.entered()
    if fence == "account" { f.binding.lifetime.invalidate() } else { f.binding.authority.invalidate() }
    await barrier.release()
    await #expect(throws: (any Error).self) { try await mutation.value }
    #expect(try Data(contentsOf: f.passwords.file) == before)
  }
  @Test func profileReservationExcludesOrdinaryWritesAcrossAwaitAndReleasesExactly() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let barrier = ArrivalG26Barrier()
    let operation = Task {
      try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
        await barrier.pause()
      }
    }
    await barrier.entered()
    await #expect(throws: (any Error).self) { try await f.profiles.rename(id: "default", name: "raced") }
    await #expect(throws: (any Error).self) { try await f.profiles.remember(profileID: "default", url: "https://raced.example.test") }
    await barrier.release()
    try await operation.value
    _ = try await f.profiles.rename(id: "default", name: "After release")
    #expect(try await f.profiles.state().profiles.first?.name == "After release")
  }
  @Test func cookiePendingSurvivesRestartAndCannotClaimCompleteOrCommitWrongReadback() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let incoming = try Self.cookieEntry(Self.cookie())
    try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
      let revision = try await f.profiles.arrivalCookiePartitionRevision(profileID: "default", lifetime: f.binding.lifetime)
      try await f.profiles.arrivalPrepareCookieImport(incoming, expectedPartition: revision, lifetime: f.binding.lifetime)
    }
    let reopened = try await Self.make(root: f.root, cookies: false)
    #expect(try await reopened.profiles.arrivalPendingCookieImports(lifetime: reopened.binding.lifetime).count == 1)
    await #expect(throws: (any Error).self) { try await reopened.profiles.arrivalOriginalEntries(lifetime: reopened.binding.lifetime) }
    await #expect(throws: (any Error).self) {
      try await reopened.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: reopened.binding.lifetime) {
        try await reopened.profiles.arrivalCommitCookieImport(incoming, readback: [], lifetime: reopened.binding.lifetime)
      }
    }
    try await reopened.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: reopened.binding.lifetime) {
      try await reopened.profiles.arrivalRollbackCookieImport(profileID: "default", readback: [], lifetime: reopened.binding.lifetime)
    }
    #expect(try await reopened.profiles.arrivalPendingCookieImports(lifetime: reopened.binding.lifetime).isEmpty)
  }
  @Test func cookieCommitRequiresWholePartitionReadbackAndPreservesOtherValues() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let incoming = try Self.cookieEntry(Self.cookie())
    let receipt = try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
      let revision = try await f.profiles.arrivalCookiePartitionRevision(profileID: "default", lifetime: f.binding.lifetime)
      try await f.profiles.arrivalPrepareCookieImport(incoming, expectedPartition: revision, lifetime: f.binding.lifetime)
      return try await f.profiles.arrivalCommitCookieImport(incoming, readback: [Self.cookie()], lifetime: f.binding.lifetime)
    }
    #expect(receipt.versionId == incoming.versionId && receipt.rawSha256 == incoming.rawSha256)
    let reopened = try await Self.make(root: f.root, cookies: false)
    let entries = try await Self.collect(reopened.profiles.arrivalOriginalEntries(lifetime: reopened.binding.lifetime))
    #expect(entries.contains(incoming))
  }
  @Test func incompleteCookiePartitionCannotBecomeAZeroOrOverwriteItsPriorCut() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let file = f.root.appendingPathComponent("browser-cookie-originals.bin")
    let before = try Data(contentsOf: file)
    await #expect(throws: (any Error).self) {
      try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
        try await f.profiles.arrivalCaptureCookies(profileID: "default", cookies: [], complete: false, lifetime: f.binding.lifetime)
      }
    }
    #expect(try Data(contentsOf: file) == before)
  }
  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func unactivatedOwnersNeverSupplyAnEmptyCompleteStream(_ mode: String) async throws {
    // These modes have the same decided boundary here: activation was not granted. The fixture
    // does not impersonate capability discovery or claim to test the native service switch.
    let f = try await Self.make(active: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    await #expect(throws: (any Error).self) { try await f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime) }
    await #expect(throws: (any Error).self) { try await f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime) }
    #expect(!FileManager.default.fileExists(atPath: f.passwords.file.path))
    #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("browser-cookie-originals.bin").path))
    #expect(!mode.isEmpty)
  }
  @Test func activePasswordTrueZeroIsDifferentFromFailedUnreadableOwner() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    #expect(try await Self.collect(f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime)).isEmpty)
    let broken = f.root.appendingPathComponent("broken", isDirectory: true)
    try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 40).write(to: broken.appendingPathComponent("browser-logins.bin"))
    await #expect(throws: (any Error).self) { try await Self.make(root: broken) }
  }
  @Test(arguments: ["truncate", "append", "reorder", "ciphertext", "splice"])
  func damagedEncryptedSequencesNeverOpenAsComplete(_ defect: String) async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let file = f.passwords.file
    var bytes = try Data(contentsOf: file)
    if defect == "truncate" { bytes.removeLast(5) }
    else if defect == "append" { bytes.append(0x20) }
    else if defect == "ciphertext" { bytes[BackendBrowserMetadataFile.magic.count + 20] ^= 1 }
    else {
      let frames = try Self.frames(bytes)
      let first = try #require(frames.first)
      let second = try #require(frames.dropFirst().first)
      if defect == "reorder" { bytes.replaceSubrange(first.lowerBound..<second.upperBound, with: Data(bytes[second]) + Data(bytes[first])) }
      else {
        let other = f.root.appendingPathComponent("other")
        try BackendBrowserMetadataFile.write(other, cipher: Self.cipher, finalCheck: {}) { writer in
          try writer.append("passwords", Data())
          try writer.append("login", JSONEncoder().encode(Self.login(7)))
        }
        let donor = try Data(contentsOf: other)
        let donorFrames = try Self.frames(donor)
        bytes.replaceSubrange(second, with: donor[try #require(donorFrames.dropFirst().first)])
      }
    }
    try bytes.write(to: file)
    let owner = try BackendBrowserPasswords(dataRoot: f.root, cipher: Self.cipher, host: Self.host, requireWriter: {}, requireProfile: { _ in })
    try await owner.open(upgradeLegacy: false)
    #expect(try await owner.storeState()["fault"].string != "none")
    await #expect(throws: (any Error).self) { try await owner.arrivalB7Originals() }
    #expect(try Data(contentsOf: file) == bytes)
  }
  @Test func failedFinalCheckAndStaleFileCASLeavePreviousCutIntact() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("owner")
    try BackendBrowserMetadataFile.write(file, finalCheck: {}) { try $0.append("value", Data("old".utf8)) }
    let before = try Data(contentsOf: file)
    #expect(throws: (any Error).self) {
      try BackendBrowserMetadataFile.write(file, finalCheck: { throw CancellationError() }) { try $0.append("value", Data("new".utf8)) }
    }
    #expect(try Data(contentsOf: file) == before)
    #expect(throws: (any Error).self) {
      try BackendBrowserMetadataFile.write(file, expected: .some("wrong-original"), finalCheck: {}) { try $0.append("value", Data("new".utf8)) }
    }
    #expect(try Data(contentsOf: file) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["owner"])
  }
  @Test func replacedDiskFileIsRefusedByTheActualPasswordWriter() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let foreign = f.root.appendingPathComponent("foreign")
    try BackendBrowserMetadataFile.write(foreign, cipher: Self.cipher, finalCheck: {}) { writer in
      try writer.append("passwords", Data())
      try writer.append("login", JSONEncoder().encode(Self.login(8)))
    }
    let bytes = try Data(contentsOf: foreign)
    try bytes.write(to: f.passwords.file)
    await #expect(throws: (any Error).self) { try await f.passwords.forgetAll() }
    #expect(try Data(contentsOf: f.passwords.file) == bytes)
  }
  @Test func wrongAccountOriginalAndReceiptAreRejectedBeforeRemoval() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let original = try await Self.save(Self.login(), fixture: f)
    let wrong = try await Self.verified([original], subject: Self.otherSubject)
    await #expect(throws: (any Error).self) { try await f.passwords.arrivalAcceptOriginalCatalog(wrong, subject: Self.subject) }
    let changed = try Self.entry(Self.login(password: "different"), version: original.versionId)
    let mismatched = try await Self.verified([changed])
    await #expect(throws: (any Error).self) { try await f.passwords.arrivalAcceptOriginalCatalog(mismatched, subject: Self.subject) }
    #expect(try await f.passwords.summaries(profileID: "default").count == 1)
  }
  @Test func cookieImportRefusesWrongPartitionAndWrongAccountLifetime() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let entry = try Self.cookieEntry(Self.cookie())
    await #expect(throws: (any Error).self) {
      try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) {
        try await f.profiles.arrivalPrepareCookieImport(entry, expectedPartition: UUID().uuidString.lowercased(), lifetime: f.binding.lifetime)
      }
    }
    await #expect(throws: (any Error).self) { try await f.profiles.arrivalOriginalEntries(lifetime: CloudArrivalWriteLifetime()) }
    #expect(try await f.profiles.arrivalPendingCookieImports(lifetime: f.binding.lifetime).isEmpty)
  }
  @Test func aStreamStopsOnOnlyItsOwnAttachmentAndPreservesTheAccount() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let stream = try await f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime)
    f.binding.authority.invalidate()
    var iterator = stream.makeAsyncIterator()
    await #expect(throws: (any Error).self) { try await iterator.next() }
    #expect(f.binding.lifetime.isActive)
  }
  @Test func staleStopCannotDetachANewerBindingAndOriginalsStayPrivate() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let unrelated = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 2,
      lifetime: f.binding.lifetime, authority: .init(lifetime: f.binding.lifetime, current: {}), finalCheck: { _ in })
    await f.passwords.arrivalUnbindOriginalOwner(binding: unrelated)
    #expect(try await Self.collect(f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime)).count == 1)
    let state = try await f.passwords.storeState()
    #expect(!state.compact.contains("synthetic-value"))
  }
  @Test func ordinaryForgetRetainsEncryptedOriginalsButNeverOffersThemAsCurrentOrBin() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let original = try await Self.save(Self.login(), fixture: f)
    _ = try await f.passwords.forgetAll()
    let retained = try await f.passwords.arrivalB7Originals()
    #expect(retained.contains(original))
    #expect(try await Self.collect(f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime)).isEmpty)
    // There is no new tool/ManualAccess/Bin supplier in this backend feature. Internal retained
    // bytes are deliberately not returned by the current-source route above.
  }
  @Test func cookieBindingCannotReadAnotherAccountsCiphertext() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let owner = try BackendBrowserProfiles(dataRoot: f.root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await owner.open()
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let binding = try BackendBrowserArrivalBinding(subject: Self.otherSubject, deviceID: Self.device, keyEpoch: 2,
      lifetime: lifetime, authority: authority, finalCheck: { _ in })
    // The existing profile original binding is already account-owned, so refusal occurs even
    // before an attempt to decode the other account's encrypted cookie file.
    await #expect(throws: (any Error).self) { try await owner.arrivalBindOriginalOwner(binding) }
  }
  @Test func aMissingCookiePartitionIsUnavailableRatherThanACompleteEmptyProfile() async throws {
    let f = try await Self.make(cookies: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    await #expect(throws: (any Error).self) { try await f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime) }
  }
  @Test func actorHistoryWritesUseTheSameReservationAndRetainOriginalOnRetitle() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await f.profiles.remember(profileID: "default", url: "https://history.example.test", title: "first", at: 41)
    let old = try await Self.collect(f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    try await f.profiles.retitle(profileID: "default", url: "https://history.example.test", title: "next")
    let reopened = try await Self.make(root: f.root)
    let all = try await Self.collect(reopened.profiles.arrivalOriginalEntries(lifetime: reopened.binding.lifetime))
    let original = try #require(old.first { $0.payload.raw["recordType"].string == "history" })
    #expect(all.contains(original))
    #expect(all.contains { $0.recordId == original.recordId && $0.parents.contains(original.versionId) })
  }

  @Test func legacyHistoryPastItsOldEnvelopeLimitIsReadByTheActualOwner() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("browser-history.json")
    #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
    let handle = try FileHandle(forWritingTo: file)
    let count = 34_000
    try handle.write(contentsOf: Data("{\"version\":1,\"entries\":[".utf8))
    for index in 0..<count {
      if index > 0 { try handle.write(contentsOf: Data([44])) }
      let visit = BrowserVisit(profileID: "default", url: "https://history.example.test/\(index)/" + String(repeating: "x", count: 2_000), title: "retained", visitedAt: Double(index), visits: 1)
      try handle.write(contentsOf: BackendBrowserProfiles.visitValue(visit).encodedJSON())
    }
    try handle.write(contentsOf: Data("]}".utf8)); try handle.synchronize(); try handle.close()
    let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
    #expect((size?.int64Value ?? 0) > 64 * 1_024 * 1_024)
    let owner = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await owner.open()
    let visits = try await owner.arrivalB7History(profileID: "default")
    #expect(visits.count == count && visits.contains { $0.visitedAt == Double(count - 1) })
  }
  @Test func legacyPasswordMigrationKeepsOrderedDigestAndValuesBeyondEightMiB() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let count = 9_000
    let rows: [NativeRPCValue] = try (0..<count).map { index in
      try NativeRPCValue.parseJSON(JSONEncoder().encode(Self.login(index, password: String(repeating: "s", count: 1_024))))
    }
    let array = NativeRPCValue.array(rows)
    let digest = CloudSyncBytes.hash(Data(array.compact.utf8))
    let raw = NativeRPCValue.object([.init("version", .number(2)), .init("entries", array), .init("digest", .string(digest))])
    let encrypted = try Self.cipher.encrypt(raw.compact, false)
    try Data(encrypted.base64EncodedString().utf8).write(to: root.appendingPathComponent("browser-logins.bin"))
    let f = try await Self.make(root: root)
    #expect(try BackendBrowserMetadataFile.isStream(f.passwords.file))
    #expect(try await f.passwords.summaries(profileID: "default").count == count)
    #expect(try await f.passwords.storeState()["fault"].string == "none")
  }
  @Test(arguments: ["missing", "zero", "incomplete"])
  func delegatedEvidenceDistinguishesActualZeroFromUnavailableOwnership(_ state: String) async throws {
    let f = try await Self.make(active: state != "missing", cookies: state != "incomplete")
    defer { try? FileManager.default.removeItem(at: f.root) }
    let facts = state == "incomplete"
      ? try await f.profiles.arrivalOriginalEvidence(lifetime: f.binding.lifetime)
      : try await f.passwords.arrivalOriginalEvidence(lifetime: f.binding.lifetime)
    let fact = try #require(facts.first)
    if state == "zero" {
      guard case .complete(let items, let bytes, let root) = fact.coverage else { Issue.record("a readable empty owner must attest zero"); return }
      #expect(items == 0 && bytes == 0)
      #expect(root == (try ArrivalWholeSetProof.records([])).root)
    } else {
      guard case .failed(let code) = fact.coverage else { Issue.record("missing ownership was mislabeled complete"); return }
      #expect(code == "browser-original-owner-unavailable")
    }
  }
  @Test func restrictedSourceCallRefusesBeforeAnyOwnerRead() async throws {
    let calls = ArrivalG26Counter()
    let f = try await Self.make(finalCheck: { _ in calls.increment() })
    defer { try? FileManager.default.removeItem(at: f.root) }
    calls.reset()
    let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "synthetic-existing-grant",
      rpc: .init(caller: .internalEngine, ownerID: "fixture"), projects: ["registered-project"], folders: nil, providers: nil)
    await #expect(throws: (any Error).self) {
      try await BackendBrowserArrivalCaller.$scope.withValue(scope) {
        try await f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime)
      }
    }
    #expect(calls.count == 0)
  }
  @Test func detachDrainsItsSuspendedPasswordMutationAndKeepsSharedAccountAlive() async throws {
    let armed = ArrivalG26Flag()
    let barrier = ArrivalG26Barrier()
    let f = try await Self.make(beforeProfile: { _ in if armed.isSet { await barrier.pause() } })
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let before = try Data(contentsOf: f.passwords.file)
    armed.set(true)
    let write = Task { try await f.passwords.forget(profileID: "default", origin: Self.login().origin, username: Self.login().username) }
    await barrier.entered()
    f.binding.authority.invalidate()
    let detach = Task { await f.passwords.arrivalUnbindOriginalOwner(binding: f.binding) }
    await barrier.release()
    await #expect(throws: (any Error).self) { try await write.value }
    await detach.value
    #expect(f.binding.lifetime.isActive)
    #expect(try Data(contentsOf: f.passwords.file) == before)
    await #expect(throws: (any Error).self) { try await f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime) }
  }

  @Test func useVersionCommitsThroughTheRealSavedKeeperAndAuthorsOneDescendant() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await Self.save(Self.login(), fixture: f)
    let second = try await Self.save(Self.login(password: "new-value", at: 42), fixture: f, parents: [first.versionId])
    let restored = try await BackendArrivalW5Browser.$mutationAuthority.withValue(f.binding.authority) {
      try await f.keeper.arrivalBrowserUseVersion(first, expecting: second, passwords: f.passwords,
        modifiedAt: 60_000, lifetime: f.binding.lifetime)
    }
    #expect(restored.versionId != first.versionId && restored.versionId != second.versionId)
    #expect(restored.parents == [second.versionId] && restored.modifiedAt == 60_000)
    #expect(restored.payload == first.payload)
    let originals = try await Self.collect(f.passwords.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    #expect(originals.count == 3 && originals.contains(restored))
    let head = try #require(try await f.keeper.arrivalKnown().first)
    #expect(head.identity.versionId == restored.versionId && head.identity.parents == [second.versionId])
    let reopened = try await Self.make(root: f.root)
    #expect(try await reopened.passwords.arrivalB7VerifyOriginal(restored))
    #expect(try await reopened.passwords.arrivalB7Originals().count == 3)
  }
  @Test func useVersionRefusesAStaleHeadWithoutChangingCurrentPasswordBytes() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let first = try await Self.save(Self.login(), fixture: f)
    _ = try await Self.save(Self.login(password: "newer", at: 42), fixture: f, parents: [first.versionId])
    let before = try Data(contentsOf: f.passwords.file)
    await #expect(throws: (any Error).self) {
      try await BackendArrivalW5Browser.$mutationAuthority.withValue(f.binding.authority) {
        try await f.keeper.arrivalBrowserUseVersion(first, expecting: first, passwords: f.passwords,
          modifiedAt: 60_000, lifetime: f.binding.lifetime)
      }
    }
    #expect(try Data(contentsOf: f.passwords.file) == before)
  }

  @Test func retiringProfileRevokesAndDrainsTheActualBackendReservationBeforeWebsiteRemoval() async throws {
    let cleared = ArrivalG26Flag()
    let f = try await Self.make(clearing: { _ in cleared.set(true) })
    defer { try? FileManager.default.removeItem(at: f.root) }
    let profile = try await f.profiles.create(name: "Retiring fixture")
    let barrier = ArrivalG26Barrier()
    let operation = Task {
      try await f.profiles.arrivalWithProfileReservation(profileID: profile.id, lifetime: f.binding.lifetime) {
        await barrier.pause()
      }
    }
    await barrier.entered()
    let changes = await f.profiles.arrivalB7Changes()
    var iterator = changes.makeAsyncIterator()
    let deletion = Task { try await f.profiles.delete(id: profile.id) }
    _ = await iterator.next()
    #expect(try await f.profiles.state().retiringIDs.contains(profile.id))
    #expect(!cleared.isSet)
    await barrier.release()
    await #expect(throws: (any Error).self) { try await operation.value }
    _ = try await deletion.value
    #expect(cleared.isSet)
    #expect(try await f.profiles.state().profiles.allSatisfy { $0.id != profile.id })
  }

  @Test func aChildTaskCannotInheritAnAlreadyReleasedMutationLock() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    _ = try await Self.save(Self.login(), fixture: f)
    let before = try Data(contentsOf: f.passwords.file)
    let barrier = ArrivalG26Barrier()
    let child = try f.binding.withMutation(entries: []) {
      Task {
        await barrier.pause()
        return try await f.passwords.forgetAll()
      }
    }
    await barrier.entered()
    f.binding.authority.invalidate()
    await barrier.release()
    await #expect(throws: (any Error).self) { try await child.value }
    #expect(try Data(contentsOf: f.passwords.file) == before)
    #expect(f.binding.lifetime.isActive)
  }
  @Test func retiredCookiePartitionsRemainRetainedButNeverReenterCurrentSource() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let profile = try await f.profiles.create(name: "Cookie fixture")
    _ = try await f.profiles.arrivalWithProfileReservation(profileID: profile.id, lifetime: f.binding.lifetime) {
      try await f.profiles.arrivalCaptureCookies(profileID: profile.id, cookies: [Self.cookie(profile: profile.id)],
        complete: true, lifetime: f.binding.lifetime)
    }
    let before = try await Self.collect(f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    #expect(before.contains { $0.payload.raw["profileId"].string == profile.id })
    let file = f.root.appendingPathComponent("browser-cookie-originals.bin")
    let retained = try Data(contentsOf: file)
    _ = try await f.profiles.delete(id: profile.id)
    let after = try await Self.collect(f.profiles.arrivalOriginalEntries(lifetime: f.binding.lifetime))
    #expect(after.allSatisfy { $0.payload.raw["profileId"].string != profile.id })
    #expect(try Data(contentsOf: file) == retained)
  }
  @Test func aFailedSecondEnvelopeKeepsTheFirstDurableOriginalIdentity() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let visit = BrowserVisit(profileID: "default", url: "https://history.example.test/", title: "original", visitedAt: 41, visits: 1)
    try NativeRPCValue.object([.init("entries", .array([BackendBrowserProfiles.visitValue(visit)]))]).encodedJSON()
      .write(to: root.appendingPathComponent("browser-history.json"))
    let owner = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await owner.open()
    let refuseHistory = ArrivalG26Flag(); refuseHistory.set(true)
    let lifetime = CloudArrivalWriteLifetime()
    let binding = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 2,
      lifetime: lifetime, authority: .init(lifetime: lifetime, current: {}), finalCheck: { entries in
        if refuseHistory.isSet && entries.contains(where: { $0.payload.raw["recordType"].string == "history" }) { throw CancellationError() }
      })
    await #expect(throws: (any Error).self) { try await owner.arrivalBindOriginalOwner(binding) }
    let admitted = try await owner.arrivalB7OriginalEntries(history: false)
    let reopened = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await reopened.open()
    #expect(try await reopened.arrivalB7OriginalEntries(history: false) == admitted)
    #expect(admitted.count == 1)
    refuseHistory.set(false)
    _ = try await owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 2, subject: Self.subject)
    #expect(try await owner.arrivalB7OriginalEntries(history: false) == admitted)
  }
  @Test func legacyExplicitClearStillClearsAnUnreadableUnadmittedVault() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("browser-logins.bin")
    try Data(repeating: 0x41, count: 40).write(to: file)
    let f = try await Self.make(root: root, active: false)
    let result = try await f.passwords.forgetAll()
    #expect(result.ok && result.message == "Cleared.")
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }
  @Test func aProfileReservationDoesNotBlockUnrelatedProfileMetadataEdits() async throws {
    let f = try await Self.make()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let other = try await f.profiles.create(name: "Other")
    let barrier = ArrivalG26Barrier()
    let operation = Task {
      try await f.profiles.arrivalWithProfileReservation(profileID: "default", lifetime: f.binding.lifetime) { await barrier.pause() }
    }
    await barrier.entered()
    _ = try await f.profiles.rename(id: other.id, name: "Allowed while default is reserved")
    await barrier.release()
    try await operation.value
    #expect(try await f.profiles.state().profiles.first(where: { $0.id == other.id })?.name == "Allowed while default is reserved")
  }

  @Test(arguments: ["same-record", "other-record"])
  func aPendingOfferComparesItsOwnPasswordWithoutBlockingUnrelatedChanges(_ race: String) async throws {
    let tab = BackendBrowserPasswordTab(tabID: "fixture-tab", profileID: "default", committedURL: Self.login().origin + "/signin",
      documentID: "fixture-document", isolated: false, agentHolding: false, documentFromAgent: false, hasSignInForm: true)
    let host = BackendBrowserPasswordsHost(tab: { _ in tab }, fill: { _, _, _ in false },
      copy: { _ in throw ArrivalFailure.unavailable }, reveal: { _ in throw ArrivalFailure.unavailable })
    let f = try await Self.make(passwordHost: host)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let offer = try #require(try await f.passwords.offerFromPage(tabID: tab.tabID, documentID: tab.documentID,
      username: Self.login().username, password: "offered-value"))
    _ = try await Self.save(Self.login(race == "same-record" ? 0 : 1, password: "newer-value"), fixture: f)
    let before = try Data(contentsOf: f.passwords.file)
    let outcome = try await f.passwords.answer(keep: true, expectedOffer: offer.id)
    #expect(outcome.ok == (race == "other-record"))
    if race == "same-record" { #expect(try Data(contentsOf: f.passwords.file) == before) }
    else { #expect(try await f.passwords.summaries(profileID: "default").count == 2) }
  }

  @Test func browserAdmissionReusesTheOriginalAlreadyAdmittedByItsActualB3Keeper() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let passwords = try BackendBrowserPasswords(dataRoot: root, cipher: Self.cipher, host: Self.host,
      requireWriter: {}, requireProfile: { try await profiles.requireProfile($0) })
    try await passwords.open(upgradeLegacy: false)
    _ = try await passwords.cloudMerge(Self.login())
    let domain = BackendCloudBrowserPasswordsDomain(profiles: profiles, passwords: passwords)
    let lifetime = CloudArrivalWriteLifetime()
    let keeper = domain.deleteRuleStore(stateRoot: root.appendingPathComponent("account"), gate: { true },
      removeCompared: { try await passwords.arrivalRemoveCompared($0, lifetime: lifetime) }, serviceClock: { 90_000 }, now: { 80_000 })
    await keeper.use(keys: .init(epoch: 2, sharedKey: Self.key, local: Self.key))
    try await keeper.arrivalBind(lifetime)
    let logical = try #require(try await keeper.arrivalCapture(deviceId: Self.device, epoch: 2,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", BackendCloudBrowserPasswordsDomain.source])).first)
    let binding = try BackendBrowserArrivalBinding(subject: Self.subject, deviceID: Self.device, keyEpoch: 2,
      lifetime: lifetime, authority: .init(lifetime: lifetime, current: {}), finalCheck: { _ in })
    try await profiles.arrivalBindOriginalOwner(binding)
    try await passwords.arrivalBindOriginalOwner(binding, keeper: keeper)
    let originals = try await passwords.arrivalB7Originals()
    #expect(originals.count == 1)
    let adopted = try #require(originals.first)
    #expect(adopted.versionId == logical.identity.versionId && adopted.parents == logical.identity.parents)
    #expect(adopted.modifiedAt == logical.identity.modifiedAt && adopted.originDeviceId == logical.identity.originDeviceId)
    let replay = try await passwords.arrivalB7Capture(profiles: ["default"], deviceID: Self.device, keyEpoch: 2, subject: Self.subject)
    #expect(replay == originals)
  }

  private static func frames(_ data: Data) throws -> [Range<Int>] {
    var cursor = BackendBrowserMetadataFile.magic.count
    var result: [Range<Int>] = []
    while cursor < data.count {
      guard cursor + 8 <= data.count else { throw CloudFailure.invalidRequest }
      let length = data[cursor..<(cursor + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
      guard length <= UInt64(data.count - cursor - 8) else { throw CloudFailure.invalidRequest }
      let end = cursor + 8 + Int(length)
      result.append(cursor..<end); cursor = end
    }
    return result
  }
  private static func verified(_ entries: [ArrivalEntry], subject: String = ArrivalG26Tests.subject,
    generation: Int64 = 1, intent: ArrivalDeleteIntent? = nil) async throws -> ArrivalVerifiedIndex {
    let kind = try #require(entries.first?.kind)
    #expect(entries.allSatisfy { $0.kind == kind })
    let summary = try ArrivalWholeSetProof.records(entries.filter { $0.removed == nil })
    let branches = try ArrivalWholeSetProof.branches([.init(id: kind, summary: summary)])
    let inventory = ArrivalInventory(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes), root: branches.root,
      kinds: [.init(kind: kind, items: try .init(summary.count), bytes: try .init(summary.bytes), root: summary.root)])
    let counter = try ArrivalCounter(generation)
    let header = ArrivalIndexHeader(projectId: nil, generation: counter, parentGenerations: [try .init(generation - 1)], scanComplete: true,
      kindRoots: CloudValue(.object([.init(kind, .string(summary.root))])), counts: CloudValue(.object([.init(kind, .string(String(summary.count)))])), bytes: try .init(summary.bytes))
    var bytes = try CloudArrivalWire.encode(header) + Data([10])
    for entry in entries { bytes.append(try CloudArrivalWire.encode(entry)); bytes.append(10) }
    let body = bytes
    let signing = P256.Signing.PrivateKey()
    let author = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let root = Data(repeating: 0x72, count: 32)
    let parts = ArrivalG26Parts()
    let bundle = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: kind, storageClass: .secrets,
      keyEpoch: 2, createdBy: device, createdAt: 50, format: CloudArrivalWire.indexFormat))
    let descriptor = try await bundle.sealIndex(rootKey: root,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
        let start = Int(offset)
        return body.subdata(in: start..<min(body.count, start + maximum))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { number, data in parts.put(number.n, data) })
    let descriptorHash = try CloudArrivalWire.descriptorHash(descriptor)
    let requestID = UUID().uuidString.lowercased()
    let request = ArrivalPublishIndexRequest(requestId: requestID, scope: "account", projectId: nil,
      parentGeneration: try .init(generation - 1), descriptorHash: descriptorHash, indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", deleteIntent: intent)
    let signature = CloudSecretsCrypto.encode(try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request)).rawRepresentation)
    let answer = ArrivalIndexAnswer(requestId: requestID, generation: counter, descriptorHash: descriptorHash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: device, signature: signature, deleteIntent: intent,
      publisherSignPublicJwk: author, committedAt: 60_000 + generation)
    let wire = ArrivalG26Wire(descriptor: descriptor, parts: parts.snapshot, root: root, author: author)
    return try await CloudArrivalReceiver(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire).readIndex(answer, projectId: nil)
  }
}

private final class ArrivalG26Policy: Sendable {
  private let refusal = Mutex<String?>(nil)
  func refuse(_ reason: String) { refusal.withLock { $0 = reason } }
  func allow() { refusal.withLock { $0 = nil } }
  func check() throws { if refusal.withLock({ $0 != nil }) { throw BackendArrivalB7Failure.staleRevision } }
}

private actor ArrivalG26Barrier {
  private var inside = false
  private var arrival: [CheckedContinuation<Void, Never>] = []
  private var resume: CheckedContinuation<Void, Never>?
  func pause() async {
    inside = true
    for waiter in arrival { waiter.resume() }
    arrival.removeAll()
    await withCheckedContinuation { resume = $0 }
  }
  func entered() async {
    if inside { return }
    await withCheckedContinuation { arrival.append($0) }
  }
  func release() { resume?.resume(); resume = nil }
}

private struct ArrivalG26Wire: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
  let descriptor: ArrivalDescriptor
  let parts: [Int: Data]
  let root: Data
  let author: CloudPublicJWK
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptor.bundleId else { throw ArrivalFailure.unavailable }
    return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      descriptor: descriptor, authorSignPublicJwk: author)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    guard descriptor == self.descriptor, let bytes = parts[partNumber] else { throw ArrivalFailure.unavailable }; return bytes
  }
  func authorKey(deviceId: String) async throws -> CloudPublicJWK { author }
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 2 else { throw ArrivalFailure.unavailable }; return root
  }
  func stage(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
  func abandon(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
}

private final class ArrivalG26Flag: Sendable {
  private let value = Mutex(false)
  var isSet: Bool { value.withLock { $0 } }
  func set(_ newValue: Bool) { value.withLock { $0 = newValue } }
}
private final class ArrivalG26Counter: Sendable {
  private let value = Mutex(0)
  var count: Int { value.withLock { $0 } }
  func increment() { value.withLock { $0 += 1 } }
  func reset() { value.withLock { $0 = 0 } }
}
private final class ArrivalG26Parts: Sendable {
  private let value = Mutex<[Int: Data]>([:])
  var snapshot: [Int: Data] { value.withLock { $0 } }
  func put(_ index: Int, _ bytes: Data) { value.withLock { $0[index] = bytes } }
}
