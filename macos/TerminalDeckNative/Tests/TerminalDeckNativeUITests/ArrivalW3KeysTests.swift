import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Synthetic owner integration only. No native security runner, live keychain, account,
/// provider configuration, service, installed app or session is reached by these fixtures.
@Suite("ArrivalW3KeysTests", .serialized)
struct ArrivalW3KeysTests {
  private typealias W3 = BackendArrivalW3Keys
  private typealias Keys = BackendArrivalKeys
  private typealias Signing = BackendArrivalSigning
  private typealias Profiles = BackendArrivalProvisioning
  private static let device = "10000000-0000-4000-8000-000000000001"
  private static let version = "20000000-0000-4000-8000-000000000001"
  private static let parent = "20000000-0000-4000-8000-000000000000"

  private static func identity(_ id: String, suffix: String = "1") -> Keys.Identity {
    .init(recordId: id, versionId: "20000000-0000-4000-8000-" + String(repeating: "0", count: 12 - suffix.count) + suffix,
      parents: [parent], originDeviceId: device, modifiedAt: 123)
  }
  private static func sealed(_ data: Data, _ reference: String) -> Keys.Sealed {
    .init(reference: reference, rawBytes: Int64(data.count), rawSha256: Keys.Disk.hash(data))
  }
  private static func mapped(_ root: URL) throws -> BackendArrivalPaths {
    try .init(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: root.appendingPathComponent("Home").path),
      .init(identity: PortablePath(anchor: .deck), localPath: root.appendingPathComponent("App").path),
      .init(identity: PortablePath(anchor: .project, projectId: "project", rootId: "root"),
        localPath: root.appendingPathComponent("Project").path)
    ], inspect: { _ in .missing }, entries: { _ in [] })
  }

  private actor LogicalMemory: CloudSecretsLogicalStore {
    nonisolated let sourceId = "api"
    nonisolated let inventoryRow = "I13"
    nonisolated let domain = CloudSecretsDomain.apiKey
    var rows: [String: CloudSecretRecord] = [:]
    func capture() -> [CloudSecretRecord] { Array(rows.values) }
    func validate(_ record: CloudSecretRecord) throws {
      guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw W3.Failure.invalidPackage }
    }
    func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
      try CloudArrivalWriteLifetime.withCurrentMutation {
        if let prior = rows[record.recordId] { return prior == record ? .alreadyPresent : .keptBoth }
        rows[record.recordId] = record
        return .applied
      }
    }
    func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { rows[record.recordId] == record }
  }

  private actor Rig {
    let root: URL
    let paths: BackendArrivalPaths
    let loose: Keys.Record
    let signing: Signing.Record
    let profile: Profiles.Record
    let logical: W3.Logical
    let certificate = Data("synthetic certificate facts".utf8)
    let archive = Data("synthetic identity and chain".utf8)
    let archivePassword = Data("synthetic import password".utf8)
    let fileBytes = Data("synthetic static credential".utf8)
    let profileBytes = Data([0x30, 0x82, 0x00, 0x01, 0xa0, 0xff])
    let localKey = SymmetricKey(data: Data(repeating: 0x6a, count: 32))
    let logicalMemory = LogicalMemory()
    var active = true
    var nextCheckFailure = false
    var groups: Set<String> = ["file"]
    var known: [W3.Value] = []
    var state = Keys.LocalState.required
    var failDiscovery = false
    var incompleteDiscovery = false
    var conflict = false
    var failImport = false
    var hideIdentity = false
    var hideCertificate = false
    var existingKeychain = false
    var imported = false
    var failDiscard = false
    var failRetain = false
    var switchAtWriter = false
    var switchAtRetain = false
    var invalidateAtCommit = false
    var scopeRevision = "grant-1"
    var opens = 0
    var writes = 0
    var writerEntries = 0
    var detaches = 0
    var registrations = 0
    var unsubscriptions = 0
    var changes = 0
    var unlocks = 0
    var manualReads = 0
    var material: [String: Data] = [:]
    var kept: [Data] = []
    var events: [String] = []
    var commands: [Signing.SecurityCommand] = []
    var modes: [UInt16] = []
    var passwordRequests: [Bool] = []
    var staging: [String: Data] = [:]
    var changeContinuation: AsyncStream<Void>.Continuation?
    var changeWaiter: CheckedContinuation<Void, Never>?
    var unsubscribeWaiter: CheckedContinuation<Void, Never>?

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-" + UUID().uuidString)
      paths = try ArrivalW3KeysTests.mapped(root)
      let file = try PortablePath(anchor: .home, segments: [".ssh", "id_ed25519"])
      loose = Keys.Record(identity: ArrivalW3KeysTests.identity("loose-key"),
        location: .init(file: file), sealed: ArrivalW3KeysTests.sealed(fileBytes, "file-seal"), keyEpoch: 2)
      signing = try Signing.Record(identity: ArrivalW3KeysTests.identity("signing-key", suffix: "2"),
        file: PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["keys", "signing.p12"]),
        kind: .signingIdentity, sealed: ArrivalW3KeysTests.sealed(archive, "identity-seal"),
        password: ArrivalW3KeysTests.sealed(archivePassword, "password-seal"),
        certificateSha256: Keys.Disk.hash(certificate),
        certificateSha1: Insecure.SHA1.hash(data: certificate).map { String(format: "%02x", $0) }.joined(), keyEpoch: 2)
      profile = try Profiles.Record(key: Keys.Record(identity: ArrivalW3KeysTests.identity("profile-key", suffix: "3"),
        location: .init(file: PortablePath(anchor: .home, segments: ["Library", "MobileDevice", "Provisioning Profiles", "a.mobileprovision"]), category: .profile),
        sealed: ArrivalW3KeysTests.sealed(profileBytes, "profile-seal"), keyEpoch: 2))
      logical = try W3.Logical(record: CloudSecretRecord(sourceId: "api", recordId: "logical-api", domain: "api-key",
        payload: CloudValue(.object([.init("key", .string("synthetic logical credential"))]))),
        identity: ArrivalW3KeysTests.identity("logical-key", suffix: "4"), keyEpoch: 2,
        file: PortablePath(anchor: .deck, segments: ["Secrets", "api", "synthetic-record"]))
      material = ["file-seal": fileBytes, "identity-seal": archive,
        "password-seal": archivePassword, "profile-seal": profileBytes]
    }
    func cleanup() throws {
      if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }
    func configure(groups: Set<String>? = nil, state: Keys.LocalState? = nil,
      known: [W3.Value]? = nil, failDiscovery: Bool? = nil, incomplete: Bool? = nil,
      conflict: Bool? = nil, failImport: Bool? = nil, hideIdentity: Bool? = nil,
      hideCertificate: Bool? = nil, existing: Bool? = nil, failDiscard: Bool? = nil,
      failRetain: Bool? = nil, switchAtWriter: Bool? = nil, switchAtRetain: Bool? = nil,
      invalidateAtCommit: Bool? = nil) {
      if let groups { self.groups = groups }
      if let state { self.state = state }
      if let known { self.known = known }
      if let failDiscovery { self.failDiscovery = failDiscovery }
      if let incomplete { incompleteDiscovery = incomplete }
      if let conflict { self.conflict = conflict }
      if let failImport { self.failImport = failImport }
      if let hideIdentity { self.hideIdentity = hideIdentity }
      if let hideCertificate { self.hideCertificate = hideCertificate }
      if let existing { existingKeychain = existing }
      if let failDiscard { self.failDiscard = failDiscard }
      if let failRetain { self.failRetain = failRetain }
      if let switchAtWriter { self.switchAtWriter = switchAtWriter }
      if let switchAtRetain { self.switchAtRetain = switchAtRetain }
      if let invalidateAtCommit { self.invalidateAtCommit = invalidateAtCommit }
    }
    func failNextCheck() { nextCheckFailure = true }
    func check() throws {
      guard active else { throw CancellationError() }
      if nextCheckFailure { nextCheckFailure = false; throw W3.Failure.changed }
    }
    func unlock() throws -> Int { try check(); unlocks += 1; return 2 }
    func detach() { detaches += 1; changeContinuation?.finish(); changeContinuation = nil }
    func subscribe() -> AsyncStream<Void> {
      registrations += 1
      let pair = AsyncStream<Void>.makeStream()
      changeContinuation = pair.continuation
      return pair.stream
    }
    func unsubscribe() {
      unsubscriptions += 1
      unsubscribeWaiter?.resume()
      unsubscribeWaiter = nil
      changeContinuation?.finish()
      changeContinuation = nil
    }
    func waitForUnsubscribe() async {
      if unsubscriptions > 0 { return }
      await withCheckedContinuation { unsubscribeWaiter = $0 }
    }
    func changed() {
      changes += 1
      changeWaiter?.resume()
      changeWaiter = nil
    }
    func sendChange() { changeContinuation?.yield(()) }
    func waitForChange() async {
      if changes > 0 { return }
      await withCheckedContinuation { changeWaiter = $0 }
    }
    func switchAccount() { active = false }
    func changeGrant() { scopeRevision = "grant-2" }
    func scope() -> W3.ToolScope { .init(revision: scopeRevision, records: ["loose-key", "logical-key"]) }
    func discover() throws -> Keys.Discovery {
      if failDiscovery { throw W3.Failure.ownerUnavailable }
      return .init(locations: groups.contains("file") ? [loose.location] : [],
        waiting: incompleteDiscovery ? [.init(file: loose.location.file, reason: .unreadable)] : [], excluded: 0)
    }
    func entryDisposition() -> ArrivalLocalDisposition {
      switch state {
      case .required: .required
      case .notOnThisDevice: .notOnThisDevice
      case .onlyOnThisDevice: .onlyOnThisDevice
      case .syncOff: .syncOff
      }
    }
    func admission() -> Keys.Admission {
      switch state {
      case .required: .active
      case .notOnThisDevice, .syncOff: .keepPublished
      case .onlyOnThisDevice: .withheld
      }
    }
    func seal(_ location: Keys.Location) throws -> Keys.Sealed {
      if location.category == .profile { return profile.key.sealed }
      return loose.sealed
    }
    func original(_ location: Keys.Location) -> Keys.Identity {
      location.category == .profile ? profile.key.identity : loose.identity
    }
    func open(_ sealed: Keys.Sealed) throws -> Data {
      opens += 1
      guard let bytes = material[sealed.reference] else { throw CloudFailure.secretsLocked }
      return bytes
    }
    func retain(_ package: W3.Package) throws {
      try package.validate()
      if failRetain { throw CloudFailure.unavailable }
      try CloudArrivalWriteLifetime.withCurrentMutation {
        let box = try AES.GCM.seal(CloudWire.canonical(package), using: localKey)
        guard let bytes = box.combined else { throw W3.Failure.invalidPackage }
        kept.append(bytes)
        events.append("retain-package")
        for item in package.materials { material[item.sealed.reference] = item.bytes }
      }
      if switchAtRetain { active = false }
    }
    func writer(_ operation: @Sendable () async throws -> Signing.Placement) async throws -> Signing.Placement {
      writerEntries += 1
      events.append("writer")
      if switchAtWriter { active = false }
      return try await operation()
    }
    func commitFile(_ record: Keys.Record, path: String) throws -> Keys.Outcome {
      guard path == (try paths.project(record.location.file)), !kept.isEmpty else { throw W3.Failure.invalidPackage }
      if invalidateAtCommit { CloudArrivalWriteLifetime.current?.invalidate() }
      return try CloudArrivalWriteLifetime.withCurrentMutation {
        events.append("commit-file")
        if conflict { return .keptVersion }
        writes += 1
        return .applied
      }
    }
    func commitProfile(_ record: Profiles.Record, bytes: Data, path: String) throws -> Keys.Outcome {
      guard bytes == profileBytes, path == (try paths.project(record.key.location.file)) else { throw W3.Failure.invalidPackage }
      return try CloudArrivalWriteLifetime.withCurrentMutation {
        events.append("commit-profile")
        writes += 1
        return .applied
      }
    }
    func managedPassword(_ create: Bool) -> String {
      passwordRequests.append(create)
      return "synthetic-managed-password-reference"
    }
    func createIsolated(_ path: String, reference: String) throws {
      guard path.hasSuffix("/Signing/arrival-signing.keychain-db"),
        reference == "synthetic-managed-password-reference" else { throw W3.Failure.invalidPackage }
      try CloudArrivalWriteLifetime.withCurrentMutation { existingKeychain = true; events.append("isolated-keychain") }
    }
    func secure(_ path: String, permissions: UInt16) throws {
      guard path.hasPrefix(root.appendingPathComponent("App").path + "/") else { throw W3.Failure.invalidPackage }
      try CloudArrivalWriteLifetime.withCurrentMutation { modes.append(permissions) }
    }
    func stageArchive(_ bytes: Data) throws -> Signing.StagedFile {
      guard bytes == archive else { throw W3.Failure.invalidPackage }
      let handle = UUID().uuidString
      staging[handle] = bytes
      return try .init(file: PortablePath(anchor: .deck, segments: ["Signing", "Staging", handle + ".p12"]), handle: handle)
    }
    func discard(_ file: Signing.StagedFile) throws {
      events.append("discard")
      if failDiscard { throw W3.Failure.ownerUnavailable }
      staging.removeValue(forKey: file.handle)
    }
    func security(_ command: Signing.SecurityCommand) throws -> Signing.SecurityResult {
      commands.append(command)
      let literals = command.arguments.compactMap { item -> String? in
        if case .literal(let value) = item { return value }; return nil
      }
      guard let verb = literals.first,
        ["unlock-keychain", "find-certificate", "find-identity", "import"].contains(verb),
        literals.contains(where: { $0.hasSuffix("/Signing/arrival-signing.keychain-db") }) else {
        throw W3.Failure.invalidPackage
      }
      if verb == "import" {
        if failImport { return .init(status: 51) }
        guard staging.values.contains(archive) else { throw W3.Failure.invalidPackage }
        try CloudArrivalWriteLifetime.withCurrentMutation { imported = true; writes += 1 }
      }
      if verb == "find-certificate" {
        if !imported || hideCertificate { return .init(status: 44) }
        return .init(status: 0, output: Data(("-----BEGIN CERTIFICATE-----\n" + certificate.base64EncodedString() + "\n-----END CERTIFICATE-----\n").utf8))
      }
      if verb == "find-identity" {
        return .init(status: 0, output: Data((hideIdentity ? "0 valid identities found\n" : "1) " + signing.certificateSha1 + " fixture\n").utf8))
      }
      return .init(status: 0)
    }
    func signingDiscovery() -> Signing.Discovery {
      .init(candidates: groups.contains("signing") ? [signing.candidate] : [])
    }
    func exportIdentity() -> Signing.Exported {
      .init(bytes: archive, certificateDER: certificate, password: archivePassword)
    }
    func sealSigning(_ bytes: Data) throws -> Keys.Sealed {
      if bytes == archive { return signing.sealed }
      guard bytes == archivePassword, let password = signing.password else { throw W3.Failure.invalidPackage }
      return password
    }
    func profileDiscovery() -> Profiles.Discovery {
      .init(files: groups.contains("profile") ? [profile.key.location.file] : [])
    }
    func logicalCapture() -> [W3.Logical] { groups.contains("logical") ? [logical] : [] }
    func importPasswordReference(_ sealed: Keys.Sealed) throws -> String {
      guard try open(sealed) == archivePassword else { throw W3.Failure.invalidPackage }
      return "synthetic-import-password-reference"
    }
    func bindings() async throws -> W3.Bindings {
      let capture = Keys.CapturePorts(disposition: { _ in await self.admission() },
        seal: { try await self.seal($0) }, identity: { location, _ in await self.original(location) })
      let loosePlace = Keys.PlacePorts(paths: paths, disposition: { _ in await self.state },
        retain: { _ in }, commit: { try await self.commitFile($0, path: $1) })
      let signingCapture = Signing.CapturePorts(discover: { await self.signingDiscovery() },
        disposition: { _ in await self.admission() }, export: { _ in await self.exportIdentity() },
        seal: { try await self.sealSigning($0) }, identity: { _, _ in self.signing.identity })
      let signingPlace = Signing.PlacePorts(paths: paths, disposition: { _ in await self.state },
        retain: { _ in }, withWriter: { try await self.writer($0) },
        exists: { _ in await self.existingKeychain }, managedPassword: { await self.managedPassword($0) },
        createIsolated: { try await self.createIsolated($0, reference: $1) }, open: { try await self.open($0) },
        materializePassword: { try await self.importPasswordReference($0) }, secure: { try await self.secure($0, permissions: $1) },
        stage: { try await self.stageArchive($0) }, discard: { try await self.discard($0) },
        security: { try await self.security($0) })
      let profileCapture = Profiles.CapturePorts(discover: { await self.profileDiscovery() }, keys: capture)
      let profilePlace = Profiles.PlacePorts(paths: paths, disposition: { _ in await self.state },
        withWriter: { try await self.writer($0) }, retain: { _ in }, open: { try await self.open($0) },
        commit: { try await self.commitProfile($0, bytes: $1, path: $2) })
      let saved = BackendProjectSecretFilesSavedDeleteOwner(store: logicalMemory,
        stateRoot: root.appendingPathComponent("Logical"), gate: { true }, name: { _ in "Synthetic API key" }, remove: { _ in true })
      await saved.use(keys: .init(epoch: 2, sharedKey: localKey, local: localKey))
      let logicalOwner = W3.LogicalOwner(owner: .init(saved: saved), capture: { await self.logicalCapture() }, disposition: { _ in await self.state }, withWriter: { try await self.writer($0) })
      return .init(loose: .init(discover: { try await self.discover() }, capture: capture,
        place: loosePlace, withWriter: { try await self.writer($0) }),
        signing: .init(capture: signingCapture, place: signingPlace),
        provisioning: .init(capture: profileCapture, place: profilePlace), logical: [logicalOwner],
        known: { await self.known }, open: { try await self.open($0) }, retain: { try await self.retain($0) },
        disposition: { _ in await self.state }, entryDisposition: { _ in await self.entryDisposition() }, catalog: { _, _ in },
        changes: { .init(events: await self.subscribe(), stop: { await self.unsubscribe() }) }, detach: { await self.detach() },
        manual: .init(contents: { await self.readManual() }), toolScope: { _, _ in await self.scope() },
        toolRetry: { _, scope in
          guard await self.scope() == scope else { throw CancellationError() }
          await self.changed()
        })
    }
    func readManual() -> [BackendCloudContents.Item] { manualReads += 1; return [] }
    func keeperPlaintexts() throws -> [Data] {
      try kept.map { try AES.GCM.open(AES.GCM.SealedBox(combined: $0), using: localKey) }
    }
    func counts() -> (writes: Int, opens: Int, writers: Int, kept: Int, detaches: Int, changes: Int, manual: Int) {
      (writes, opens, writerEntries, kept.count, detaches, changes, manualReads)
    }
    func access(changeGrant: Bool = false) -> BackendDeckToolsAppAccess {
      .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "synthetic" },
        session: { _, _ in .object([]) }, runnableProject: { _, _ in "project" },
        rpc: { _ in throw W3.Failure.unsupported }, authorize: { _, _, _, _, _, _ in
          if changeGrant { await self.changeGrant() }
        }, record: { _, _, _, _ in })
    }
  }

  private func session(_ rig: Rig, lifetime: CloudArrivalWriteLifetime = .init()) async throws -> W3.Session {
    let bindings = try await rig.bindings()
    return W3.Session(bindings: bindings, lifetime: lifetime,
      check: { try await rig.check() }, unlock: { try await rig.unlock() }, changed: { await rig.changed() })
  }
  private func rows(_ owner: W3.Session, project: String? = nil) async throws -> (Bool, [ArrivalEntry]) {
    let snapshot = try await owner.snapshot(projectId: project, kind: "keys")
    var rows: [ArrivalEntry] = []
    for try await row in snapshot.entries { rows.append(row) }
    return (snapshot.scanComplete, rows)
  }
  private func body(_ owner: W3.Session, entry: ArrivalEntry) async throws -> Data {
    var bytes = Data()
    while Int64(bytes.count) < entry.rawBytes.value {
      let part = try await owner.read(entry: entry, offset: ArrivalCounter(Int64(bytes.count)), maximumBytes: 17)
      #expect(!part.isEmpty && part.count <= 17)
      bytes.append(part)
    }
    return bytes
  }
  private func transfer(_ owner: W3.Session, entry: ArrivalEntry, data: Data? = nil) async throws -> ArrivalPlacementReceipt {
    let bytes: Data
    if let data { bytes = data }
    else { bytes = try await body(owner, entry: entry) }
    try await owner.stage(entry: entry)
    try await owner.write(entry: entry, offset: .zero, bytes: bytes)
    return try await owner.verifyAndCommit(entry: entry)
  }

  @Test @MainActor func fixedRuntimeFactoryConformsToTheKeysSeam() {
    #expect(NSClassFromString("TDArrivalW3KeysFactory") as? any NativeArrivalKeysFactory.Type != nil)
    #expect(NativeArrivalWave.factories(discover: { $0 == "TDArrivalW3KeysFactory" ? NSClassFromString($0) : nil }).count == 1)
  }

  @Test @MainActor func disabledServiceDoesNotResolveOrTouchOwners() async throws {
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: false, entitled: true, ownersAvailable: true,
      resolve: { Issue.record("off service resolved owners"); return nil }, lifetime: .init(),
      check: { Issue.record("off service checked owners") }, unlock: { Issue.record("off service unlocked"); return 0 }, changed: {})
    #expect(attachment.source == nil && attachment.placement == nil && attachment.manual == nil)
  }

  @Test @MainActor func storageRefusalDoesNotResolveOrUnlock() async throws {
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: true, entitled: false, ownersAvailable: true,
      resolve: { Issue.record("not entitled resolved owners"); return nil }, lifetime: .init(),
      check: { Issue.record("not entitled checked owners") }, unlock: { Issue.record("not entitled unlocked"); return 0 }, changed: {})
    #expect(attachment.sourceKinds.isEmpty)
  }

  @Test @MainActor func absentOwnersHaveNoEffects() async throws {
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: true, entitled: true, ownersAvailable: false,
      resolve: { Issue.record("missing owners resolved"); return nil }, lifetime: .init(),
      check: { Issue.record("missing owners checked") }, unlock: { return 0 }, changed: {})
    #expect(attachment.placementKinds.isEmpty)
  }

  @Test @MainActor func absentHandoverIsInert() async throws {
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: true, entitled: true, ownersAvailable: true,
      resolve: { nil }, lifetime: .init(), check: {}, unlock: { Issue.record("absent handover unlocked"); return 0 }, changed: {})
    #expect(attachment.id == "w3" && attachment.sourceKinds.isEmpty)
  }

  @Test @MainActor func activeFactoryBindsTheOwnedPortsWithoutStartingIO() async throws {
    let rig = try Rig()
    let bindings = try await rig.bindings()
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: true, entitled: true, ownersAvailable: true,
      resolve: { bindings }, lifetime: .init(), check: { try await rig.check() }, unlock: { try await rig.unlock() }, changed: { await rig.changed() })
    #expect(attachment.id == "w3" && attachment.sourceKinds == ["keys"] && attachment.placementKinds == ["keys"])
    #expect(attachment.source != nil && attachment.placement != nil && attachment.manual != nil)
    #expect(await rig.registrations == 0)
    #expect(await rig.unlocks == 0)
    await attachment.stop()
    try await rig.cleanup()
  }

  @Test func sourceUsesSecretsAndHonorsBoundedReads() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let (complete, entries) = try await rows(owner)
    let entry = try #require(entries.first)
    let bytes = try await body(owner, entry: entry)
    #expect(complete && entries.count == 1 && entry.storageClass == .secrets)
    #expect(Keys.Disk.hash(bytes) == entry.rawSha256)
    #expect(entry.originDeviceId == Self.device && entry.parents == [Self.parent])
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func loosePlacementRetainsEncryptedOriginalBeforeWriterCommit() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    let receipt = try await transfer(owner, entry: entry)
    #expect(receipt.rawSha256 == entry.rawSha256)
    #expect(await rig.events == ["writer", "retain-package", "commit-file"])
    let clear = try await rig.keeperPlaintexts()
    let encrypted = await rig.kept
    #expect(clear.count == 1 && encrypted.count == 1 && clear != encrypted)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func signingRoundTripUsesOnlyTheIsolatedKeychain() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["signing"])
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner, project: "project").1.first)
    _ = try await transfer(owner, entry: entry)
    let commands = await rig.commands
    let verbs = commands.compactMap { command -> String? in
      guard let argument = command.arguments.first, case .literal(let value) = argument else { return nil }
      return value
    }
    #expect(verbs == ["unlock-keychain", "find-certificate", "import", "find-certificate", "find-identity"])
    #expect(await rig.modes == [0o700, 0o600])
    #expect(await rig.staging.isEmpty)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func provisioningRoundTripUsesExactSignedBytes() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["profile"])
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    _ = try await transfer(owner, entry: entry)
    #expect(await rig.events.contains("commit-profile"))
    let packages = try await rig.keeperPlaintexts().map { try JSONDecoder().decode(W3.Package.self, from: $0) }
    #expect(packages.first?.materials.first?.bytes == rig.profileBytes)
    #expect(entry.platforms.contains(.web) && entry.platforms.contains(.windows))
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func logicalCredentialsStayOutOfCatalogueMetadata() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["logical"])
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    let metadata = String(decoding: try CloudWire.canonical(entry.payload), as: UTF8.self)
    #expect(!metadata.contains("synthetic logical credential"))
    _ = try await transfer(owner, entry: entry)
    #expect(await rig.logicalMemory.rows.count == 1)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func failedRootScanPreservesKnownCloudRecordsWithoutDeleteIntent() async throws {
    let rig = try Rig()
    await rig.configure(known: [.file(rig.loose)], failDiscovery: true)
    let owner = try await session(rig)
    let (complete, entries) = try await rows(owner)
    #expect(!complete && entries.map(\.recordId) == ["loose-key"])
    #expect(entries.allSatisfy { $0.removed == nil })
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func partialScanCannotClaimACompleteSnapshot() async throws {
    let rig = try Rig()
    await rig.configure(incomplete: true)
    let owner = try await session(rig)
    #expect(try await rows(owner).0 == false)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func shorterSuccessfulListDoesNotRetireKnownKeys() async throws {
    let rig = try Rig()
    await rig.configure(groups: [], known: [.file(rig.loose)])
    let owner = try await session(rig)
    let (complete, entries) = try await rows(owner)
    #expect(complete && entries.map(\.recordId) == ["loose-key"])
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func handDeleteDispositionPreventsPlacement() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(state: .notOnThisDevice)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    let counts = await rig.counts()
    #expect(counts.writes == 0 && counts.kept == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func cloudOnlyCopiesAreNotOverwrittenOrUploadedAsNewValues() async throws {
    let rig = try Rig()
    await rig.configure(state: .onlyOnThisDevice)
    let owner = try await session(rig)
    #expect(try await rows(owner).1.isEmpty)
    #expect(await rig.opens == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func syncOffDoesNotBecomeDeletionOrARequiredPlacement() async throws {
    let rig = try Rig()
    await rig.configure(state: .syncOff, known: [.file(rig.loose)])
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    #expect(try await owner.disposition(entry) == .syncOff)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    #expect(await rig.writes == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func accountSwitchAtActualWriterAcquisitionCancelsTheOldWrite() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(switchAtWriter: true)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    let counts = await rig.counts()
    #expect(counts.writers == 1 && counts.writes == 0 && counts.kept == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func accountSwitchAfterRetentionStillPreventsActivation() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(switchAtRetain: true)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    let counts = await rig.counts()
    #expect(counts.kept == 1 && counts.writes == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func sameLifetimeIsCheckedInsideTheSynchronousActualWriter() async throws {
    let rig = try Rig()
    let lifetime = CloudArrivalWriteLifetime()
    let owner = try await session(rig, lifetime: lifetime)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(invalidateAtCommit: true)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    #expect(await rig.writes == 0)
    #expect(throws: CancellationError.self) { try lifetime.check() }
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func stopClearsSourcesAndStagingAndDetachesExactlyOnce() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    try await owner.stage(entry: entry)
    await owner.stop()
    await owner.stop()
    await #expect(throws: CancellationError.self) { _ = try await owner.read(entry: entry, offset: .zero, maximumBytes: 1) }
    await #expect(throws: CancellationError.self) { _ = try await owner.verifyAndCommit(entry: entry) }
    #expect(await rig.detaches == 1)
    try await rig.cleanup()
  }

  @Test func ownerEventsUseOneCancellableSubscription() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    try await owner.start()
    try await owner.start()
    await rig.sendChange()
    await rig.waitForChange()
    #expect(await rig.registrations == 1)
    #expect(await rig.changes == 1)
    await rig.failNextCheck()
    await rig.sendChange()
    await rig.waitForUnsubscribe()
    let access = await rig.access()
    let tool = try #require(try await owner.tools(access: access).first { $0.id.hasSuffix("status") })
    let failed = try await tool.handler(toolContext(tool), .object([]))
    #expect(failed.structuredContent?["observationNeedsRetry"].bool == true)
    try await owner.event("reconnected")
    #expect(await rig.registrations == 2)
    await owner.stop()
    await rig.sendChange()
    #expect(await rig.detaches == 1)
    #expect(await rig.unsubscriptions == 2)
    try await rig.cleanup()
  }

  @Test func signingImportFailureCleansItsExclusiveStagingObject() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["signing"], failImport: true)
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner, project: "project").1.first)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    #expect(await rig.staging.isEmpty)
    #expect(await rig.events.contains("discard"))
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func existingManagedKeychainReusesItsPersistentPasswordReference() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["signing"], existing: true)
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner, project: "project").1.first)
    _ = try await transfer(owner, entry: entry)
    #expect(await rig.passwordRequests == [false])
    #expect(await !rig.events.contains("isolated-keychain"))
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func independentIdentityVerificationCannotBeReplacedByCertificatePresence() async throws {
    let rig = try Rig()
    await rig.configure(groups: ["signing"], hideIdentity: true)
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner, project: "project").1.first)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    #expect(await rig.kept.count == 1)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func keeperFailureCannotActivateAKey() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(failRetain: true)
    await #expect(throws: (any Error).self) { _ = try await transfer(owner, entry: entry) }
    #expect(await rig.writes == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func retainedConflictDoesNotProduceAFalsePlacementReceipt() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    await rig.configure(conflict: true)
    await #expect(throws: ArrivalReceiveFailure.ownerVerification) { _ = try await transfer(owner, entry: entry) }
    let counts = await rig.counts()
    #expect(counts.kept == 1 && counts.writes == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func materialIntegrityIsCheckedBeforeAnyWriterRuns() async throws {
    let rig = try Rig()
    let bad = W3.Package(value: .file(rig.loose), materials: [.init(sealed: rig.loose.sealed, bytes: Data("changed".utf8))])
    #expect(throws: ArrivalFailure.checksumMismatch) { try bad.validate() }
    #expect(await rig.writerEntries == 0)
    try await rig.cleanup()
  }

  @Test func receivedRawHashMismatchCannotReachTheKeeper() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    var bytes = try await body(owner, entry: entry)
    bytes[bytes.startIndex] ^= 1
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await transfer(owner, entry: entry, data: bytes) }
    #expect(await rig.kept.isEmpty)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func nonSequentialWritesAreRefused() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let entry = try #require(try await rows(owner).1.first)
    try await owner.stage(entry: entry)
    await #expect(throws: ArrivalFailure.invalidLayout) { try await owner.write(entry: entry, offset: ArrivalCounter(1), bytes: Data([1])) }
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func toolsHaveNoBinHistoryOrSecretBodyOperation() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let access = await rig.access()
    let tools = try await owner.tools(access: access)
    #expect(Set(tools.map(\.id)) == ["cloud.arrival.keys.status", "cloud.arrival.keys.retry"])
    #expect(await rig.manualReads == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func staleManualAccessCannotReadAfterDetach() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let manual = try #require(await owner.attachment().manual)
    await owner.stop()
    await #expect(throws: CancellationError.self) { _ = try await manual.contents() }
    #expect(await rig.manualReads == 0)
    try await rig.cleanup()
  }

  @Test func knownCredentialRootsDoNotScanUnrelatedHomeFolders() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-roots-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Home/.ssh"), withIntermediateDirectories: true)
    defer {
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record(error) }
    }
    try Data("synthetic credential".utf8).write(to: root.appendingPathComponent("Home/.ssh/id_ed25519"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Home/Personal"), withIntermediateDirectories: true)
    try Data("unrelated".utf8).write(to: root.appendingPathComponent("Home/Personal/secret.key"))
    let paths = try Self.mapped(root)
    let discovery = try W3.discovery(roots: [root.appendingPathComponent("Home/.ssh").path],
      ports: .init(paths: paths, excluded: { _ in false }))
    #expect(discovery.complete && discovery.locations.map { $0.file.template }.count == 1)
    #expect(discovery.locations.first?.file.segments == [".ssh", "id_ed25519"])
  }

  @Test func safeStaticCredentialsAreDistinctFromRotatingMachineAuthentication() throws {
    let safe = try PortablePath(anchor: .home, segments: [".aws", "credentials"])
    let rotating = try PortablePath(anchor: .home, segments: [".codex", "auth.json"])
    #expect(!Keys.excludedAuthentication(safe))
    #expect(Keys.excludedAuthentication(rotating))
  }

  @Test func sshDeclarationsProjectIdentityReferencesThroughTheCommonPathOwner() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-ssh-" + UUID().uuidString)
    let paths = try Self.mapped(root)
    let source = Data("Host build\n  HostName example.invalid\n  IdentityFile ~/.ssh/id_ed25519\n".utf8)
    let parsed = try BackendArrivalSSH.capture(source, paths: paths, relativeTo: root.appendingPathComponent("Home/.ssh").path)
    let result = try BackendArrivalSSH.merge(existing: Data(), incoming: parsed, paths: paths,
      relativeTo: root.appendingPathComponent("Home/.ssh").path)
    let unsafeBytes = Data("Host unsafe\n  ProxyCommand synthetic-inline-secret\n".utf8)
    let unsafe = try BackendArrivalSSH.capture(unsafeBytes, paths: paths, relativeTo: root.appendingPathComponent("Home/.ssh").path)
    let record = try Keys.Record(identity: Self.identity("ssh-metadata"),
      location: .init(file: PortablePath(anchor: .home, segments: [".ssh", "config"]), category: .sshHost, format: .ssh),
      sealed: Self.sealed(unsafeBytes, "ssh-original"), keyEpoch: 2, ssh: unsafe)
    let metadata = try W3.Value.file(record).metadata()
    #expect(!String(decoding: try CloudWire.canonical(metadata), as: UTF8.self).contains("synthetic-inline-secret"))
    #expect(parsed.references.first?.segments == [".ssh", "id_ed25519"])
    #expect(String(decoding: result.bytes, as: UTF8.self).contains(root.appendingPathComponent("Home/.ssh/id_ed25519").path))
  }

  @Test func provisioningIncludesBothConventionalRootsAlongsideConfiguredRoots() throws {
    let conventional = try Profiles.conventionalRoots()
    let configured = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["Signing", "Profiles"])
    let roots = conventional + [configured]
    #expect(roots.count == 3)
    #expect(roots[0].segments == ["Library", "MobileDevice", "Provisioning Profiles"])
    #expect(roots[1].segments == ["Library", "Developer", "Xcode", "UserData", "Provisioning Profiles"])
    #expect(roots[2] == configured)
  }

  private func toolContext(_ tool: BackendDeckToolsDefinition, cancelled: Bool = false) -> BackendMCPCallContext {
    let cancellation = BackendMCPCancellation()
    if cancelled { cancellation.cancel() }
    return .init(sessionID: "synthetic-session", machineID: "synthetic-machine", projectRoot: nil,
      attended: true, allowedTools: [tool.id], allowedTiers: [.read, .act], cancellation: cancellation)
  }

  @Test func toolReadUsesItsGrantAndNeverCallsManualAccess() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    _ = try await rows(owner)
    let access = await rig.access()
    let tools = try await owner.tools(access: access)
    let tool = try #require(tools.first { $0.id.hasSuffix("status") })
    let result = try await tool.handler(toolContext(tool), .object([]))
    #expect(result.structuredContent?["knownItems"].number == 1)
    #expect(await rig.manualReads == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func toolActionRechecksScopeAfterCentralApproval() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let access = await rig.access(changeGrant: true)
    let tool = try #require(try await owner.tools(access: access).first { $0.id.hasSuffix("retry") })
    await #expect(throws: CancellationError.self) {
      _ = try await tool.handler(toolContext(tool), .object([]))
    }
    #expect(await rig.changes == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func cancelledToolCannotReadAnySecretOrManualOwner() async throws {
    let rig = try Rig()
    let owner = try await session(rig)
    let access = await rig.access()
    let tool = try #require(try await owner.tools(access: access).first)
    await #expect(throws: (any Error).self) {
      _ = try await tool.handler(toolContext(tool, cancelled: true), .object([]))
    }
    let counts = await rig.counts()
    #expect(counts.opens == 0 && counts.manual == 0)
    await owner.stop()
    try await rig.cleanup()
  }

  @Test func nativeLooseWriterUsesPrivateModesInATemporaryKnownRoot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-disk-" + UUID().uuidString)
    defer {
      do { if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) } }
      catch { Issue.record(error) }
    }
    let paths = try Self.mapped(root)
    let bytes = Data("synthetic standalone key".utf8)
    let record = try Keys.Record(identity: Self.identity("temporary-key"),
      location: .init(file: PortablePath(anchor: .home, segments: ["credentials", "private.key"])),
      sealed: Self.sealed(bytes, "synthetic-disk-seal"), keyEpoch: 2)
    let lifetime = CloudArrivalWriteLifetime()
    let outcome = try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try await W3.commitLoose(record, paths: paths, open: { _ in bytes })
    }
    let target = try paths.project(record.location.file)
    let attributes = try FileManager.default.attributesOfItem(atPath: target)
    let directory = try FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: target).deletingLastPathComponent().path)
    #expect(outcome == .applied)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect((directory[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    #expect(try Keys.Disk.read(target) == bytes)
  }

  @Test func provisioningDiscoveryCombinesConventionalAndConfiguredMetadataRoots() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-profile-" + UUID().uuidString)
    let paths = try Self.mapped(root)
    let configured = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["Signing"])
    let conventional = try Profiles.conventionalRoots()
    let roots = conventional + [configured]
    let localRoots = try Set(roots.map { try paths.project($0) })
    let discovery = try W3.provisioningDiscovery(paths: paths, configured: [configured], excluded: { _ in false },
      node: { path in localRoots.contains(path) ? .directory : .file }, children: { _ in ["signed.mobileprovision"] })
    #expect(discovery.waiting.isEmpty && discovery.files.count == 3)
    #expect(discovery.files.contains { $0.anchor == .project })
  }

  @Test func signingRemovalKeepsCloudScopeAndAttributionInsideItsWriter() async throws {
    let rig = try Rig()
    let record = rig.signing
    let intent = CloudDeleteIntent(place: record.identity.recordId, scope: .cloud, by: .person,
      mac: Self.device, at: 125, group: "30000000-0000-4000-8000-000000000001")
    let removal = try BackendArrivalRecords.sealedRemoval(intent, kind: "keys")
    let raw = Signing.RemovalPorts<Signing.Record>(place: { $0.identity.recordId },
      withWriter: { try await rig.writer($0) }, retain: { value, incoming in
        #expect(incoming == removal)
        let package = W3.Package(value: .signing(value), materials: [
          .init(sealed: value.sealed, bytes: rig.archive),
          .init(sealed: try #require(value.password), bytes: rig.archivePassword)
        ])
        try await rig.retain(package)
      }, apply: { _, incoming in
        #expect(incoming.scope == "cloud" && incoming.by == "person" && incoming.group == intent.group)
        return .suppressed
      }, verify: { _, incoming, outcome in incoming == removal && outcome == .suppressed })
    let ports = W3.removalPorts(raw, lifetime: .init(), check: { try await rig.check() })
    let result = await Signing.placeRemoval(record, removal: removal, ports: ports)
    #expect(result.outcome == .suppressed)
    #expect(await rig.writes == 0)
    try await rig.cleanup()
  }

  @Test func signingRemovalAccountSwitchCannotMutateThePreviousAccount() async throws {
    let rig = try Rig()
    let record = rig.signing
    await rig.configure(switchAtWriter: true)
    let intent = CloudDeleteIntent(place: record.identity.recordId, scope: .everywhere, by: .ai,
      mac: Self.device, session: "synthetic-session", agent: "Synthetic agent", at: 125,
      group: "30000000-0000-4000-8000-000000000002")
    let raw = Signing.RemovalPorts<Signing.Record>(place: { $0.identity.recordId },
      withWriter: { try await rig.writer($0) }, retain: { _, _ in Issue.record("retained after account switch") },
      apply: { _, _ in Issue.record("applied after account switch"); return .applied }, verify: { _, _, _ in true })
    let removal = try BackendArrivalRecords.sealedRemoval(intent, kind: "keys")
    let result = await Signing.placeRemoval(record, removal: removal,
      ports: W3.removalPorts(raw, lifetime: .init(), check: { try await rig.check() }))
    #expect(result.outcome == .waiting)
    #expect(await rig.writes == 0)
    try await rig.cleanup()
  }


  @Test @MainActor func factoryDetachesAResolvedOwnerIfTheAccountChangesDuringHandover() async throws {
    let rig = try Rig()
    let bindings = try await rig.bindings()
    await #expect(throws: CancellationError.self) {
      _ = try await NativeArrivalW3KeysFactory.make(enabled: true, entitled: true, ownersAvailable: true,
        resolve: { await rig.switchAccount(); return bindings }, lifetime: .init(), check: { try await rig.check() },
        unlock: { try await rig.unlock() }, changed: { await rig.changed() })
    }
    #expect(await rig.detaches == 1)
    #expect(await rig.unlocks == 0)
    try await rig.cleanup()
  }

  @Test func discoveryNeverSealsLiveKeychainsAsLooseFiles() async throws {
    let rig = try Rig()
    let value = try Keys.Record(identity: Self.identity("live-keychain"),
      location: .init(file: PortablePath(anchor: .home, segments: ["Library", "Keychains", "login.keychain-db"]), format: .managedKeychain),
      sealed: Self.sealed(Data("synthetic live database".utf8), "live-db"), keyEpoch: 2)
    #expect(throws: W3.Failure.unsupported) { try W3.Value.file(value).validate() }
    #expect(await rig.opens == 0)
    try await rig.cleanup()
  }

  @Test func configuredMissingProvisioningRootIsIncompleteWithoutDeletingKnownProfiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w3-missing-" + UUID().uuidString)
    let paths = try Self.mapped(root)
    let configured = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["Profiles"])
    let discovery = try W3.provisioningDiscovery(paths: paths, configured: [configured], excluded: { _ in false },
      node: { _ in .missing }, children: { _ in Issue.record("listed a missing profile root"); return [] })
    #expect(discovery.files.isEmpty && discovery.waiting.count == 1)
    #expect(discovery.waiting.first?.file == configured)
  }

}
