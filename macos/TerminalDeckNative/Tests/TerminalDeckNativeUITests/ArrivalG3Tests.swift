import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Synthetic owner stores only. These methods are written, not executed.
@Suite(.serialized)
@MainActor
final class ArrivalG3Tests {
  private typealias Settings = BackendArrivalAISettings
  private typealias AI = BackendArrivalW4AI
  private let subject = "39000000-0000-4000-8000-000000000001"
  private let device = "39000000-0000-4000-8000-000000000002"

  private struct Scratch {
    let root: URL
    let home: URL
    let data: URL
    let state: NativeStateStore
    let profiles: BackendAccountProfileStore
    let paths: BackendArrivalPaths
    static func make(environment: [String: String] = [:], ownership: NativeStateStore.Ownership = .exclusive) throws -> Self {
      let root = Bundle(for: ArrivalG3Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG3-" + UUID().uuidString,
        isDirectory: true).resolvingSymlinksInPath()
      let home = root.appendingPathComponent("home", isDirectory: true)
      let data = root.appendingPathComponent("owner", isDirectory: true)
      for directory in [home, data] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
      for provider in ["claude", "codex", "gemini", "agents"] {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("." + provider), withIntermediateDirectories: true)
      }
      let config = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home,
        appName: "ArrivalG3Fixture", appID: "arrivalg3", helperExecutable: root.appendingPathComponent("absent-helper"),
        inheritedEnvironment: environment)
      let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: ownership)
      let profiles = try BackendAccountProfileStore(configuration: config, stateStore: state)
      let paths = try BackendArrivalPaths(anchors: [
        .init(identity: PortablePath(anchor: .home), localPath: home.path),
        .init(identity: PortablePath(anchor: .deck), localPath: data.path)
      ])
      return Self(root: root, home: home, data: data, state: state, profiles: profiles, paths: paths)
    }
    func write(_ relative: String, bytes: Data, below base: URL? = nil) throws {
      let target = (base ?? home).appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: target)
    }
    func close() async throws {
      await profiles.close(); await state.close()
      try FileManager.default.removeItem(at: root)
    }
  }

  private struct Cipher: BackendAccountVaultCipher {
    let key = SymmetricKey(data: Data(repeating: 0x39, count: 32))
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data {
      guard let sealed = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw CloudFailure.unavailable }
      return sealed
    }
    func decrypt(_ blob: Data) throws -> String {
      let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: blob), using: key)
      guard let string = String(data: bytes, encoding: .utf8) else { throw CloudFailure.checksumMismatch }
      return string
    }
  }
  private actor Materials {
    var bytes: [String: Data] = [:]
    func lock(_ input: Settings.SecretInput) throws -> String {
      guard CloudSyncBytes.hash(input.bytes) == input.sha256 else { throw CloudFailure.checksumMismatch }
      let ref = "synthetic-" + input.sha256
      bytes[ref] = input.bytes
      return ref
    }
    func descriptors(_ record: Settings.Record) throws -> [String: BackendArrivalKeys.Sealed] {
      var result: [String: BackendArrivalKeys.Sealed] = [:]
      for ref in record.secretRefs {
        guard let data = bytes[ref] else { throw CloudFailure.unavailable }
        result[ref] = .init(reference: ref, rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data))
      }
      return result
    }
    func asset(_ data: Data) -> Settings.Asset {
      let ref = "synthetic-" + CloudSyncBytes.hash(data)
      bytes[ref] = data
      return .init(secretRef: ref, rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data))
    }
  }
  private func authority(lifetime: CloudArrivalWriteLifetime = .init()) -> AI.Authority {
    .init(subject: subject, deviceId: device, lifetime: lifetime, check: {})
  }
  private func settings(_ rig: Scratch) throws -> BackendAGSStore {
    BackendAGSStore(persistence: try .init(directory: rig.data, ownership: .exclusive), cipher: Cipher())
  }
  private func record(_ rig: Scratch, _ raw: Data = Data("{\"model\":\"one\",\"mode\":\"safe\"}".utf8),
    materials: Materials, previous: [Settings.Record] = [], at: Int64 = 100, asset: Bool = false) async throws -> Settings.Record {
    let source = Settings.Source(id: "file/home/codex/fixture/config", provider: "codex", profileId: "fixture",
      file: try PortablePath(anchor: .home, segments: [".codex"] + (asset ? ["skills", "image.bin"] : ["config.json"])),
      format: asset ? .asset : .json, role: asset ? .asset : .settings)
    let result = try await Settings.capture(previous: previous, by: device, at: at,
      ports: .init(inventory: { .init(sources: [source], complete: true) }, read: { _ in raw },
        disposition: { _ in .active }, lock: { try await materials.lock($0) },
        asset: { _ in await materials.asset(raw) }, paths: rig.paths))
    return try #require(result.records.first)
  }
  private func original(_ record: Settings.Record, version: String = UUID().uuidString.lowercased(),
    parents: [String] = []) throws -> Settings.OwnedOriginal {
    let entry = try BackendAGSCodec.arrivalSettingsEntry(record, versionId: version,
      parents: parents, deviceId: device, keyEpoch: 1, at: 100)
    return try .init(record: record, entry: entry, diskSHA256: record.rawSha256)
  }
  private func admit(_ original: Settings.OwnedOriginal, to store: BackendAGSStore,
    materials: Materials, authority: AI.Authority? = nil, imported: Bool = false) async throws {
    let material = try await materials.descriptors(original.record)
    let revision = try await store.currentRevision()
    try await store.arrivalAdmit(original, material: material, subject: subject,
      authority: authority ?? self.authority(), expectedRevision: revision, imported: imported)
  }
  private func inventory(_ rig: Scratch) async throws -> BackendArrivalAIProfileRoots.Inventory {
    let cut = try await rig.profiles.arrivalRoots()
    return try BackendArrivalAIProfileRoots.inventory(cut: cut, projects: [], paths: rig.paths, declarations: { _, _ in [] })
  }

  @Test func readableEmptyApprovedHomesAreExplicitZero() async throws {
    let rig = try Scratch.make()
    let found = try await inventory(rig)
    #expect(found.complete)
    #expect(found.settings.sources.isEmpty)
    #expect(found.evidence.count == 4)
    #expect(found.evidence.allSatisfy { $0.coverage == .complete(items: 0, bytes: 0) })
    try await rig.close()
  }

  @Test(arguments: ["claude", "codex", "gemini"])
  func inactiveProfilesKeepAllApprovedAssets(provider: String) async throws {
    let rig = try Scratch.make()
    let profile: BackendAccountProfile
    if provider == "gemini" {
      let id = "api-key-" + String(repeating: "a", count: 24)
      profile = try await rig.profiles.create(name: id, provider: provider,
        configDir: rig.data.appendingPathComponent("account-logins/" + id).path, vaultManaged: false)
    } else { profile = try await rig.profiles.create(name: "Unused " + provider, provider: provider, vaultManaged: false) }
    let directory = URL(fileURLWithPath: profile.configDir)
    let patterns = try BackendArrivalAIProfileRoots.approvedIncludes(provider: provider)
    for pattern in patterns {
      let relative = pattern.replacingOccurrences(of: "**", with: "deep/payload.bin").replacingOccurrences(of: "*", with: "project")
      let data = relative.hasSuffix(".json") ? Data("{}".utf8) : relative.hasSuffix(".toml") ? Data("model = 'fixture'".utf8) : Data([0, 1, 2, 255])
      try rig.write(relative, bytes: data, below: directory)
    }
    let found = try await inventory(rig)
    #expect(found.complete)
    let own = found.settings.sources.filter { $0.profileId == profile.id }
    #expect(own.count == patterns.count)
    #expect(own.allSatisfy { $0.scope == .profile })
    #expect(own.contains { $0.format == .asset })
    #expect(!(try await rig.profiles.snapshot()).levels.app.values.contains(profile.id))
    try await rig.close()
  }

  @Test func redirectedSystemAndConventionalDefaultAreBothInventoried() async throws {
    let directory = Bundle(for: ArrivalG3Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG3-redirect-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let rig = try Scratch.make(environment: ["CODEX_HOME": directory.path])
    try rig.write("AGENTS.md", bytes: Data("default rules".utf8), below: rig.home.appendingPathComponent(".codex"))
    try rig.write("AGENTS.md", bytes: Data("redirected rules".utf8), below: directory)
    // An external approved owner root requires an actual portable anchor, not a
    // path-derived identity or fallback into the ordinary home anchor.
    let cut = try await rig.profiles.arrivalRoots()
    #expect(cut.homes.filter { $0.provider == "codex" }.count == 2)
    #expect(throws: (any Error).self) {
      _ = try BackendArrivalAIProfileRoots.inventory(cut: cut, projects: [], paths: rig.paths, declarations: { _, _ in [] })
    }
    try await rig.close(); try FileManager.default.removeItem(at: directory)
  }

  @Test func profileHomeDoesNotPromoteAuthChatsOrArbitraryFiles() async throws {
    let rig = try Scratch.make()
    for relative in [".codex/auth.json", ".codex/sessions/raw.jsonl", ".claude/history.jsonl", ".gemini/personal.txt"] {
      try rig.write(relative, bytes: Data("unowned".utf8))
    }
    let found = try await inventory(rig)
    #expect(found.complete); #expect(found.settings.sources.isEmpty)
    try await rig.close()
  }

  @Test func missingRootIsFailedAndCannotReplaceKnownCloudHead() async throws {
    let rig = try Scratch.make()
    try FileManager.default.removeItem(at: rig.home.appendingPathComponent(".codex"))
    let found = try await inventory(rig)
    #expect(!found.complete); #expect(!found.settings.complete)
    #expect(found.evidence.contains { $0.coverage == .failed })
    let materials = Materials()
    let retained = try await record(rig, materials: materials)
    await #expect(throws: (any Error).self) {
      _ = try await Settings.capture(previous: [retained], by: self.device, at: 200,
        ports: .init(inventory: { found.settings }, read: { _ in throw CloudFailure.unavailable },
          disposition: { _ in .active }, lock: { _ in throw CloudFailure.unavailable },
          asset: { _ in throw CloudFailure.unavailable }, paths: rig.paths))
    }
    try await rig.close()
  }

  @Test func linkedRootIsFailedRatherThanAnEmptyAlias() async throws {
    let rig = try Scratch.make()
    let path = rig.home.appendingPathComponent(".gemini")
    try FileManager.default.removeItem(at: path)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: rig.home.appendingPathComponent(".codex"))
    let found = try await inventory(rig)
    #expect(!found.complete)
    try await rig.close()
  }

  @Test func unknownProviderNeverAttestsCompleteZero() throws {
    #expect(throws: Settings.Failure.incompleteInventory) { _ = try BackendArrivalAIProfileRoots.approvedIncludes(provider: "unregistered") }
  }

  @Test func corruptProfilesDoNotBecomeAnExhaustiveEmptyList() async throws {
    let rig = try Scratch.make()
    try Data("{broken".utf8).write(to: rig.data.appendingPathComponent("profiles.json"))
    await #expect(throws: (any Error).self) { _ = try await rig.profiles.arrivalRoots() }
    try await rig.close()
  }

  @Test func readOnlyProfileFacadeCannotClaimWriterReservation() async throws {
    let rig = try Scratch.make(ownership: .readOnly)
    await #expect(throws: (any Error).self) { _ = try await rig.profiles.arrivalRoots() }
    try await rig.close()
  }

  @Test func ordinaryRenameInvalidatesPreparedFinalWrite() async throws {
    let rig = try Scratch.make()
    let profile = try await rig.profiles.create(name: "Before", provider: "codex", vaultManaged: false)
    let cut = try await rig.profiles.arrivalRoots()
    _ = try await rig.profiles.rename(id: profile.id, name: "After")
    var wrote = false
    #expect(throws: CloudFailure.versionChanged) { try cut.withCurrent { wrote = true } }
    #expect(!wrote)
    try await rig.close()
  }

  @Test func metadataRemovalInvalidatesPreparedRootsBeforeReuse() async throws {
    let rig = try Scratch.make()
    let profile = try await rig.profiles.create(name: "Removed", provider: "claude", vaultManaged: false)
    let cut = try await rig.profiles.arrivalRoots()
    _ = try await rig.profiles.removeMetadata(id: profile.id)
    #expect(throws: CloudFailure.versionChanged) { try cut.check() }
    try await rig.close()
  }

  @Test func externalProfileEditInvalidatesCutWithoutAStoreNotification() async throws {
    let rig = try Scratch.make()
    let cut = try await rig.profiles.arrivalRoots()
    try Data("{\"version\":1,\"profiles\":[]}".utf8).write(to: rig.data.appendingPathComponent("profiles.json"))
    #expect(throws: CloudFailure.versionChanged) { try cut.withCurrent {} }
    try await rig.close()
  }

  @Test func closedProfileOwnerCannotCommitPreparedCut() async throws {
    let rig = try Scratch.make()
    let cut = try await rig.profiles.arrivalRoots()
    await rig.profiles.close()
    #expect(throws: (any Error).self) { try cut.withCurrent {} }
    await rig.state.close(); try FileManager.default.removeItem(at: rig.root)
  }

  @Test func firstAdmissionReopenPreservesPerFieldOriginalsAndMaterial() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, Data("{\"model\":\"one\",\"apiKey\":\"synthetic-only\"}".utf8), materials: materials)
    let original = try original(captured)
    try await admit(original, to: store, materials: materials)
    let before = try await store.arrivalAssociations(subject: subject, recordID: captured.recordId)
    let reopened = try settings(rig); try await reopened.start()
    let after = try await reopened.arrivalAssociations(subject: subject, recordID: captured.recordId)
    #expect(before != nil); #expect(after == before)
    #expect(after?.fields["/model"]?.entryVersion == original.entry.versionId)
    #expect(Set(after?.material.keys.map { $0 } ?? []) == Set(captured.secretRefs))
    let stored = try Data(contentsOf: rig.data.appendingPathComponent("ags-settings.json"))
    #expect(!String(decoding: stored, as: UTF8.self).contains("synthetic-only"))
    try await rig.close()
  }

  @Test func unchangedFieldsKeepOriginalWhileChangedFieldDescends() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let first = try await record(rig, materials: materials)
    let initial = try original(first)
    try await admit(initial, to: store, materials: materials)
    let before = try #require(try await store.arrivalAssociations(subject: subject, recordID: first.recordId))
    let changed = try await record(rig, Data("{\"model\":\"two\",\"mode\":\"safe\"}".utf8), materials: materials, previous: [first], at: 1)
    let next = try original(changed, parents: [initial.entry.versionId])
    try await admit(next, to: store, materials: materials)
    let after = try #require(try await store.arrivalAssociations(subject: subject, recordID: first.recordId))
    #expect(before.fields["/mode"] == after.fields["/mode"])
    #expect(after.fields["/model"]?.parents == [initial.entry.versionId])
    #expect(after.fields["/model"]?.value.changedAt == 101)
    let retained = try store.arrivalRetainedOriginal(subject: subject, recordID: first.recordId, versionID: initial.entry.versionId)
    #expect(retained == initial)
    let retainedFields = try store.arrivalRetainedAssociations(subject: subject, recordID: first.recordId, versionID: initial.entry.versionId)
    #expect(retainedFields == before)
    try await rig.close()
  }

  @Test func accountDetachReopenRetainsAssetReferenceAndOriginal() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, Data([0, 255, 0, 1]), materials: materials, asset: true)
    let initial = try original(captured)
    let oldAuthority = authority()
    try await admit(initial, to: store, materials: materials, authority: oldAuthority)
    oldAuthority.stop()
    await store.cloudDetach()
    let reopened = try settings(rig); try await reopened.start()
    let associations = try #require(try await reopened.arrivalAssociations(subject: subject, recordID: captured.recordId))
    #expect(associations.material.count == 1)
    #expect(associations.fields[""]?.materialReferences == captured.secretRefs)
    #expect(associations.entry == initial.entry)
    try await rig.close()
  }

  @Test func sameBytesDoNotMintAnotherOriginalOnRescan() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials)
    let descriptors = try await materials.descriptors(captured), auth = authority()
    let first = try await store.arrivalSettingsEntry(captured, diskSHA256: captured.rawSha256,
      material: descriptors, authority: auth, keyEpoch: 1, at: 100)
    let second = try await store.arrivalSettingsEntry(captured, diskSHA256: captured.rawSha256,
      material: descriptors, authority: auth, keyEpoch: 1, at: 900)
    #expect(first == second)
    try await rig.close()
  }

  @Test func importedEntryKeepsAuthenticAuthorParentsAndStamp() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials)
    let initial = try original(captured, parents: [UUID().uuidString.lowercased()])
    try await admit(initial, to: store, materials: materials, imported: true)
    let reopened = try settings(rig); try await reopened.start()
    let saved = try #require(try await reopened.arrivalAssociations(subject: subject, recordID: captured.recordId))
    #expect(saved.entry == initial.entry)
    #expect(saved.provenance == "imported-original")
    #expect(saved.fields.values.allSatisfy { $0.originalId == initial.entry.versionId })
    try await rig.close()
  }

  @Test func changedSiblingWithoutAncestryDoesNotReplaceOriginal() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials)
    let first = try original(captured); try await admit(first, to: store, materials: materials)
    let sibling = try original(captured)
    await #expect(throws: CloudFailure.versionChanged) { try await self.admit(sibling, to: store, materials: materials) }
    #expect(try await store.arrivalOriginal(subject: subject, recordID: captured.recordId) == first)
    try await rig.close()
  }

  @Test func wrongAccountCannotAdmitOriginalMetadata() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    let other = AI.Authority(subject: UUID().uuidString.lowercased(), deviceId: device, lifetime: .init(), check: {})
    await #expect(throws: (any Error).self) { try await self.admit(entry, to: store, materials: materials, authority: other) }
    #expect(try await store.arrivalEntries(subject: subject).isEmpty)
    try await rig.close()
  }

  @Test func missingSealedFieldAssociationCannotBeAdmitted() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    let revision = try await store.currentRevision()
    await #expect(throws: (any Error).self) {
      try await store.arrivalAdmit(entry, material: [:], subject: self.subject, authority: self.authority(), expectedRevision: revision, imported: false)
    }
    #expect(try await store.arrivalEntries(subject: subject).isEmpty)
    try await rig.close()
  }

  @Test func staleAGSCutRefusesAdmissionAfterOrdinarySettingsEdit() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    let old = try await store.currentRevision()
    try await store.saveDefaults(AGSDefaults(), expectedRevision: old)
    let next = try original(captured, parents: [entry.entry.versionId])
    let refs = try await materials.descriptors(captured)
    await #expect(throws: (any Error).self) {
      try await store.arrivalAdmit(next, material: refs, subject: self.subject, authority: self.authority(), expectedRevision: old, imported: true)
    }
    try await rig.close()
  }

  @Test(arguments: [false, true])
  func accountAndAttachmentCancellationRefuseFinalMetadataCommit(cancelAccount: Bool) async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    let lifetime = CloudArrivalWriteLifetime(), auth = authority()
    let selected = cancelAccount ? authority(lifetime: lifetime) : auth
    if cancelAccount { lifetime.invalidate() } else { auth.stop() }
    await #expect(throws: CancellationError.self) { try await self.admit(entry, to: store, materials: materials, authority: selected) }
    let reopened = try settings(rig); try await reopened.start()
    #expect(try await reopened.arrivalEntries(subject: subject).isEmpty)
    try await rig.close()
  }

  @Test func wrongEntryBodyCannotMasqueradeAsAnAcceptedReceipt() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let captured = try await record(rig, materials: materials)
    let original = try original(captured).entry
    let wrong = ArrivalEntry(kind: original.kind, recordId: original.recordId, projectId: original.projectId,
      rootId: original.rootId, versionId: original.versionId, parents: original.parents, originDeviceId: original.originDeviceId,
      modifiedAt: original.modifiedAt, storageClass: original.storageClass, keyEpoch: original.keyEpoch,
      platforms: original.platforms, path: original.path, payloadType: original.payloadType, payload: original.payload,
      rawBytes: original.rawBytes, rawSha256: String(repeating: "0", count: 64), normalizedSha256: original.normalizedSha256, slices: [])
    #expect(throws: CloudFailure.checksumMismatch) { _ = try BackendAGSCodec.arrivalSettingsRecord(wrong) }
    try await rig.close()
  }

  @Test func preparedAssetBlocksCaptureAcrossProcessReopen() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, Data([1, 2]), materials: materials, asset: true), entry = try original(captured)
    try await store.arrivalPrepareAsset(entry, expectedSHA256: nil, authority: authority())
    let reopened = try settings(rig); try await reopened.start()
    await #expect(throws: Settings.Failure.settingsNotReady) { _ = try await reopened.arrivalEntries(subject: self.subject) }
    await #expect(throws: Settings.Failure.settingsNotReady) {
      try await reopened.arrivalPrepareAsset(entry, expectedSHA256: nil, authority: self.authority())
    }
    try await rig.close()
  }

  @Test func independentAssetReadbackRejectsAnInputEcho() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, Data([1, 2]), materials: materials, asset: true), entry = try original(captured)
    let auth = authority(), refs = try await materials.descriptors(captured)
    try await store.arrivalPrepareAsset(entry, expectedSHA256: nil, authority: auth)
    await #expect(throws: CloudFailure.checksumMismatch) {
      try await store.arrivalCommitAsset(entry, material: refs, authority: auth,
        withCommit: { try auth.lifetime.withMutation($0) }, publish: {
          .init(rawBytes: captured.rawBytes, rawSha256: String(repeating: "f", count: 64), mode: 0o600)
        })
    }
    await #expect(throws: Settings.Failure.settingsNotReady) { _ = try await store.arrivalEntries(subject: self.subject) }
    try await rig.close()
  }

  @Test func acceptedAssetCommitUsesFinalOwnerReservationAndPersistsAssociations() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let bytes = Data([0, 3, 255, 4])
    let captured = try await record(rig, bytes, materials: materials, asset: true), entry = try original(captured)
    let auth = authority(), refs = try await materials.descriptors(captured)
    let destination = rig.data.appendingPathComponent("scratch-asset")
    try await store.arrivalPrepareAsset(entry, expectedSHA256: nil, authority: auth)
    try await store.arrivalCommitAsset(entry, material: refs, authority: auth,
      withCommit: { operation in try auth.lifetime.withMutation(operation) }, publish: {
        try bytes.write(to: destination)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        let file = try NativeArrivalSharedAIOwners.RangeFile(destination)
        return .init(rawBytes: file.length, rawSha256: try file.digest(), mode: file.mode)
      })
    let reopened = try settings(rig); try await reopened.start()
    #expect(try await reopened.arrivalOriginal(subject: subject, recordID: captured.recordId) == entry)
    #expect(try await reopened.arrivalAssociations(subject: subject, recordID: captured.recordId)?.material == refs)
    try await rig.close()
  }

  @Test func boundedRangeReaderDetectsSamePathReplacement() async throws {
    let rig = try Scratch.make()
    let file = rig.data.appendingPathComponent("range.bin")
    try Data(repeating: 3, count: 200_000).write(to: file)
    let pinned = try NativeArrivalSharedAIOwners.RangeFile(file)
    #expect(try pinned.read(offset: 65_536, maximum: 8_192).count == 8_192)
    try Data(repeating: 4, count: 200_000).write(to: file, options: .atomic)
    #expect(throws: (any Error).self) { _ = try pinned.read(offset: 0, maximum: 1) }
    try await rig.close()
  }

  @Test(arguments: [-1, 4, Int64.max])
  func boundedRangesRejectInvalidOffsets(offset: Int64) throws {
    #expect(throws: (any Error).self) { _ = try NativeArrivalSharedAIOwners.RangeFile.range(Data([1, 2, 3]), offset: offset, maximum: 1) }
  }

  @Test func rangeDigestIsComputedFromPhysicalBytesInBoundedReads() async throws {
    let rig = try Scratch.make()
    let data = Data((0..<200_000).map { UInt8($0 % 251) }), url = rig.data.appendingPathComponent("stream.bin")
    try data.write(to: url)
    let pinned = try NativeArrivalSharedAIOwners.RangeFile(url)
    #expect(try pinned.digest() == CloudSyncBytes.hash(data))
    #expect(try pinned.read(offset: Int64(data.count), maximum: 64).isEmpty)
    try await rig.close()
  }

  @Test func sealedRetainedMetadataIsBoundToItsAccount() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    try store.arrivalRetainOriginal(entry, subject: subject, authority: authority())
    let other = "39000000-0000-4000-8000-000000000099"
    let prefix = "ags-arrival-"
    let sourceName = prefix + CloudSyncBytes.hash(Data((subject + "\0" + captured.recordId + "\0" + entry.entry.versionId).utf8)) + ".json"
    let otherName = prefix + CloudSyncBytes.hash(Data((other + "\0" + captured.recordId + "\0" + entry.entry.versionId).utf8)) + ".json"
    try FileManager.default.copyItem(at: rig.data.appendingPathComponent(sourceName), to: rig.data.appendingPathComponent(otherName))
    #expect(throws: (any Error).self) {
      _ = try store.arrivalRetainedOriginal(subject: other, recordID: captured.recordId, versionID: entry.entry.versionId)
    }
    try await rig.close()
  }

  @Test func closingAttachmentWaitsForItsExactWorkAndRefusesNewOperations() async throws {
    let drain = NativeArrivalSharedAIOwners.OperationDrain()
    try drain.enter()
    let completed = Flag()
    let stopped = Task { await drain.closeAndDrain(); completed.set() }
    await Task.yield()
    #expect(!completed.value)
    drain.leave()
    await stopped.value
    #expect(completed.value)
    #expect(throws: CancellationError.self) { try drain.enter() }
    await drain.closeAndDrain()
  }

  @Test func concurrentStopWaitersDrainWithoutAffectingAnotherAttachment() async throws {
    let own = NativeArrivalSharedAIOwners.OperationDrain()
    let other = NativeArrivalSharedAIOwners.OperationDrain()
    try own.enter(); try other.enter()
    let first = Task { await own.closeAndDrain() }
    let second = Task { await own.closeAndDrain() }
    own.leave()
    await first.value; await second.value
    try other.enter(); other.leave(); other.leave()
    await other.closeAndDrain()
  }

  @Test(arguments: ["contents", "history", "open", "putBack"])
  func aiCannotReachSettingsManualOrBinOwners(operation: String) async throws {
    let accessed = Flag()
    let manual = BackendArrivalComposition.ManualAccess(owners: { accessed.set(); return [:] },
      contents: { accessed.set(); return [] }, open: { _, _ in accessed.set(); return nil },
      useVersion: { _, _ in accessed.set() })
    let owner = BackendArrivalW8Delete(subject: subject, deviceId: device, lifetime: .init(), ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
      owners: { accessed.set(); return [:] }, manuals: { accessed.set(); return [manual] },
      history: { _, _ in accessed.set(); throw CloudFailure.unavailable },
      publish: { _, _ in accessed.set(); throw CloudFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Synthetic" }))
    switch operation {
    case "contents":
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.contents(allowBin: false) }
    case "history":
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.retainedGroups(projectId: nil, allowBin: false) }
    case "open":
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.open("ai-settings", version: nil, allowBin: false) }
    case "putBack":
      await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.putBack("synthetic", projectId: nil, allowBin: false) }
    default: Issue.record("Unrecognized test operation")
    }
    #expect(!accessed.value)
    await owner.stop()
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool { lock.withLock { stored } }
    func set() { lock.withLock { stored = true } }
  }


  @Test(arguments: [false, true])
  func revocationAtFinalCommitLeavesNoDurableAdmission(cancelAccount: Bool) async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), original = try original(captured)
    let refs = try await materials.descriptors(captured)
    let lifetime = CloudArrivalWriteLifetime(), auth = authority(lifetime: lifetime), entered = Flag()
    let revision = try await store.currentRevision()
    await #expect(throws: CancellationError.self) {
      try await store.arrivalAdmit(original, material: refs, subject: self.subject, authority: auth,
        expectedRevision: revision, imported: false, finalCommit: { operation in
          entered.set()
          if cancelAccount { lifetime.invalidate() } else { auth.stop() }
          try operation()
        })
    }
    #expect(entered.value)
    let reopened = try settings(rig); try await reopened.start()
    #expect(try await reopened.arrivalEntries(subject: subject).isEmpty)
    try await rig.close()
  }

  @Test func settingsSubscriptionCancellationRemovesOnlyItsOwnStream() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let first = await store.arrivalObservation(), second = await store.arrivalObservation()
    var one = first.events.makeAsyncIterator(), two = second.events.makeAsyncIterator()
    let captured = try await record(rig, materials: materials), original = try original(captured)
    try await admit(original, to: store, materials: materials)
    if case .sourceChanged("ai-settings")? = await one.next() {} else { Issue.record("Lost AGS admission event") }
    if case .sourceChanged("ai-settings")? = await two.next() {} else { Issue.record("Lost second AGS admission event") }
    await first.cancel()
    #expect(await one.next() == nil)
    let revision = try await store.currentRevision()
    try await store.saveDefaults(AGSDefaults(), expectedRevision: revision)
    if case .sourceChanged("ai-settings")? = await two.next() {} else { Issue.record("Cancelled another subscription") }
    await second.cancel()
    #expect(await two.next() == nil)
    try await rig.close()
  }

  @Test(arguments: [0, 1, 2])
  func offFreeAndAbsentOwnersDoNotResolveProviders(mode: Int) async throws {
    let rig = try Scratch.make()
    let touched = Flag()
    let context = try makeContext(rig, enabled: mode != 0, entitled: mode == 2, touched: touched)
    let before = try FileManager.default.contentsOfDirectory(atPath: rig.root.path)
    await #expect(throws: NativeArrivalSharedAIOwners.Unavailable.inactive) {
      _ = try await NativeArrivalSharedAIOwners.roots(context)
    }
    #expect(!touched.value)
    #expect(try FileManager.default.contentsOfDirectory(atPath: rig.root.path) == before)
    await context.shared.engine.stop()
    try await rig.close()
  }

  private struct NoNetwork: ArrivalHTTPPort, BackendCloudAccountHTTP {
    let touched: Flag
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      touched.set(); throw CloudFailure.unavailable
    }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      touched.set(); throw CloudFailure.unavailable
    }
  }
  private func makeContext(_ rig: Scratch, enabled: Bool, entitled: Bool, touched: Flag) throws -> NativeArrivalWaveContext {
    let base = try #require(URL(string: "https://arrivalg3.test/v1"))
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://arrivalg3.test/auth/v1",
      websiteStartURL: try #require(URL(string: "https://arrivalg3.test/start")),
      storeAuthURL: try #require(URL(string: "https://arrivalg3.test/auth/v1")), publishableKey: "synthetic-public",
      deviceLabel: "Synthetic", appVersion: "test", environment: .fixture)
    let network = NoNetwork(touched: touched)
    let identity = BackendCloudAccountIdentity(configuration: configuration, store: .init(
      read: { touched.set(); throw CloudFailure.unavailable }, write: { _ in touched.set(); throw CloudFailure.unavailable },
      remove: { touched.set(); throw CloudFailure.unavailable }), http: network)
    let key = P256.Signing.PrivateKey().publicKey.x963Representation
    let jwk = CloudPublicJWK(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(key[1..<33])),
      y: BackendCloudAccountIdentity.base64(Data(key[33..<65])))
    let device = CloudDeviceRegistration(deviceId: self.device, label: "Synthetic", platform: .macos,
      appVersion: "test", signPublicJwk: jwk, wrapPublicJwk: jwk)
    let caps = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: "td-arrival-2",
      enabled: enabled, storageEntitled: entitled, formats: ["td-bundle-2", "td-index-2"], maxPartBytes: .init(65_536),
      maxParts: 10, transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2,
      controlBodyBytes: 4096, storageLimitBytes: .init(100_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: configuration.issuer, sub: self.subject)
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["arrivalg3.test"]),
      subject: subject, auth: identity, http: network)
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: "synthetic-session", capabilities: caps, transport: transport,
      brain: { _ in touched.set(); throw CloudFailure.unavailable }, local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
        read: { touched.set(); throw CloudFailure.unavailable }, write: { _ in touched.set(); throw CloudFailure.unavailable }),
      approved: { touched.set(); throw CloudFailure.unavailable })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in touched.set(); throw CloudFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let directory = rig.data.appendingPathComponent("inert-arrival")
    let engine = try BackendArrivalComposition.Engine(subject: self.subject, directory: directory, transport: transport,
      unlock: unlock, records: records)
    return .init(shared: .init(subject: self.subject, device: device, directory: directory, capabilities: caps,
      transport: transport, engine: engine, lifetime: .init(), current: { touched.set(); return true }), identity: identity,
      configuration: configuration, dataRoot: rig.data, recordOwners: nil, secretOwners: nil, owners: nil)
  }


  @Test func unreadableApprovedHomeCannotPublishACompleteEmptyCut() async throws {
    let rig = try Scratch.make()
    let directory = rig.home.appendingPathComponent(".claude")
    #expect(chmod(directory.path, 0) == 0)
    let found = try await inventory(rig)
    #expect(chmod(directory.path, 0o700) == 0)
    #expect(!found.complete)
    #expect(found.evidence.contains { $0.coverage == .failed })
    try await rig.close()
  }

  @Test func internalSkillLinkIsNotSilentlyDroppedFromCompleteCoverage() async throws {
    let rig = try Scratch.make()
    let root = rig.home.appendingPathComponent(".codex")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("owned"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("skills"), withDestinationURL: root.appendingPathComponent("owned"))
    let found = try await inventory(rig)
    #expect(!found.complete)
    try await rig.close()
  }

  @Test func realProfileReservationExcludesOrdinaryRootEditsUntilRelease() async throws {
    let rig = try Scratch.make()
    let profile = try await rig.profiles.create(name: "Before reservation", provider: "codex", vaultManaged: false)
    let cut = try await rig.profiles.arrivalRoots()
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [URL(fileURLWithPath: profile.configDir)],
      exclusion: cut.exclusion, account: account, attachment: attachment, check: { try cut.check() })
    let files = BackendArrivalB1FileAuthority(locks: .init(directory: rig.root.appendingPathComponent("locks")),
      source: { _ in binding }, destination: { _, _ in binding }, repository: { _, _ in binding })
    try files.registerArrivalOwner(sourceId: "profile-owner", binding: binding)
    let reservation = try await files.reserveArrivalOwner(sourceId: "profile-owner", entry: nil, lifetime: account)
    await #expect(throws: (any Error).self) { _ = try await rig.profiles.rename(id: profile.id, name: "Cannot cross") }
    #expect(try await rig.profiles.find(profile.id)?.name == "Before reservation")
    try reservation.withCommit { try cut.check() }
    await reservation.release()
    _ = try await rig.profiles.rename(id: profile.id, name: "After release")
    #expect(throws: CloudFailure.versionChanged) { try cut.withCurrent {} }
    try await rig.close()
  }

  @Test func projectionAssociationsRemainEncryptedAndBoundAcrossReopen() async throws {
    let rig = try Scratch.make(), materials = Materials()
    let store = try settings(rig); try await store.start()
    let captured = try await record(rig, materials: materials), entry = try original(captured)
    let descriptors = try await materials.descriptors(captured)
    let projected = BackendAGSArrivalDocument(entryVersion: entry.entry.versionId, ordinary: captured.document,
      protectedFields: descriptors)
    let revision = try await store.currentRevision()
    try await store.arrivalAdmit(entry, material: descriptors, subject: subject, authority: authority(),
      expectedRevision: revision, imported: true, document: projected)
    let reopened = try settings(rig); try await reopened.start()
    #expect(try await reopened.arrivalDocument(subject: subject, recordID: captured.recordId) == projected)
    let other = BackendAGSArrivalDocument(entryVersion: UUID().uuidString.lowercased(), ordinary: Data(), protectedFields: [:])
    let current = try await reopened.currentRevision()
    await #expect(throws: (any Error).self) {
      try await reopened.arrivalAdmit(entry, material: descriptors, subject: self.subject, authority: self.authority(),
        expectedRevision: current, imported: true, document: other)
    }
    try await rig.close()
  }

  @Test func boundedReaderRejectsSymlinkAncestorEvenWithAnOrdinaryLeaf() async throws {
    let rig = try Scratch.make()
    try rig.write("physical/file.bin", bytes: Data([1, 2]))
    try FileManager.default.createSymbolicLink(at: rig.home.appendingPathComponent("alias"), withDestinationURL: rig.home.appendingPathComponent("physical"))
    #expect(throws: (any Error).self) { _ = try NativeArrivalSharedAIOwners.RangeFile(rig.home.appendingPathComponent("alias/file.bin")) }
    try await rig.close()
  }

}
