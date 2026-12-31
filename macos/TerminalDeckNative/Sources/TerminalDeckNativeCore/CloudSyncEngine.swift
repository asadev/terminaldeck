import Foundation
import CryptoKit

private struct CloudSyncJournal: Codable {
  let id: String
  let seq: CloudSequence
  let digest: String
  let origin: CloudImportOrigin
  let prepared: [CloudPreparedImport]
  let domains: [String]
}

private struct CloudSyncManifestDomain: Codable {
  let domain: String
  let records: Int
  let children: [CloudBlobRef]
  let digest: String
}
private struct CloudSyncManifestCoverage: Codable {
  let sourceId: String
  let complete: Bool
  let items: Int
  let bytes: Int64
  let blockedReasons: [String]
  let cutoff: String?
  /// Intentional exclusions (contract CloudCoverage.exclusions); absent in older manifests.
  let exclusions: [String]?
}
private struct CloudSyncManifest: Codable {
  let v: Int
  let throughSeq: CloudSequence
  let createdAt: Int64
  let sourceSnapshotId: String
  let domains: [CloudSyncManifestDomain]
  let pathMaps: [CloudValue]
  let sourceCoverage: [CloudSyncManifestCoverage]
  let counts: CloudCounts
}

/// All domain data moves through registered adapters. No process, session, provider home or legacy DB access.
public actor CloudSyncEngine: CloudOutboxPort {
  private let store: CloudSyncStore
  private let transport: any CloudTransportPort
  private let objects: any CloudSyncObjectIO
  private let content: any CloudContentPort
  private let budget: CloudSyncBudget
  private let subject: String
  private var deviceId: String
  private let epoch: Int
  private let signer: CloudSyncDeviceSigner
  /// False for a signer fixed at creation: such an engine refuses an in-place re-registration.
  private let signerFollowsRegistration: Bool
  /// How an incoming pack's signer is judged. There is NO fallback: the app can only build `.list`.
  private enum Trust: Sendable {
    /// This Mac's own stored trusted list (lane A's wiring). The engine checks every signature itself, under the
    /// key that list supplies; never under a key from the service, never by a field inside the pack.
    case list(any CloudDeviceTrustPort)
    #if DEBUG
    /// Test seam, reachable only through the internal initialisers: a closure stands in for the list. It exists
    /// in debug builds only (the tests are compiled that way); a release build has no such case and no such code.
    case seam(CloudSyncSignatureVerifier)
    #endif
  }
  private let trust: Trust
  /// LEAN FIRST VERSION SWITCH (cloud-lean-v1.md item 5), ON: no Mac publishes, fetches or imports a first upload
  /// (checkpoint). Every Mac sends its baseline as ordinary signed packs and a new Mac reads the feed from
  /// position 1. The first-upload machinery below is switched off for this version, not deleted.
  public static let noFirstUploadInThisVersion = true
  /// True only where a test of the switched-off first-upload machinery asks for it (internal test seam).
  private let firstUpload: Bool
  private let maximumPackBytes: Int
  private let fault: CloudSyncFault
  private let brainDomains: Set<String>
  private let secretsDomains: Set<String>
  private let secretsContent: (any CloudContentPort)?
  private var adapters: [String: any CloudDomainAdapter] = [:]
  private var projectHeadsReadPending = true
  private var projectHeadsPublishNeeded = true
  private var projectHeadsUnavailable = false
  private var discoveringProjectHeads = false
  private var lastProjectHeadsGeneration: String?
  /// fix9 C00/C74: a publication the network or a busy service stopped waits its back-off (2 min doubling to 6 h), then goes on
  /// from there. s69: a whole round is followed by the next one after `CloudProjectHeadsRound.gap`, kept in the store.
  private var projectHeadsPublishRetryAt: Int64 = 0
  private var projectHeadsPublishAttempts = 0
  /// s69: the round under way: how far it came (nil: from the start) and what it did so far.
  private var projectHeadsRound: (after: String?, files: Int, sent: Int, notWhole: Int, refused: Int, refusal: String, since: Int64)?
  private var projectHeadsPortion = CloudProjectHeadsRound.portion
  /// s69: a Mac that has everything asks for the list once an hour, not at every change of his (30 KB each time).
  private var projectHeadsQuietUntil: Int64 = 0
  static let projectHeadsQuiet: Int64 = 60 * 60_000
  /// Another computer's list is on its way, or this one's upload ran out of time: the same portion again after the back-off.
  static let projectHeadsLater: Set<String> = ["publication_busy", "stage_expired", "incomplete_project_heads"]
  /// 31 Dec: refusals that pass by themselves (another computer's list is ahead of this Mac for a moment, the plan is not
  /// known yet): tried again after the back-off, three times. Before, the refused files waited for the round of 8 hours later.
  static let projectHeadsPassing: Set<String> = ["baseline_changed", "storage_required"]
  /// s69: the count of the packs that may go, kept while this Mac's own work goes first: it goes on where it stopped.
  private struct SpaceRound {
    let through: UInt64
    let since: Int64
    var after: String?
    var count = CloudSyncStore.SpaceCount()
    /// The positions left to look at, once every file was counted.
    var positions: ArraySlice<UInt64>?
    var names: [UInt64] = []
  }
  private var spaceRound: SpaceRound?
  /// The app: are project folders switched off on this Mac by a setting? Never "not started yet" or "could not start".
  private var projectFoldersSwitchedOff: @Sendable () -> Bool = { false }
  public func setProjectFoldersSwitchedOff(_ answer: @escaping @Sendable () -> Bool) { projectFoldersSwitchedOff = answer }
  /// s69: why one of the two lists could not go up, said once for each reason until it goes up.
  private var listsNotUp: Set<String> = []
  private func sayListNotUp(_ list: String, _ line: String) {
    if listsNotUp.insert(list + "\n" + line).inserted { CloudSyncDiagnostics.shared.info(line) }
  }
  /// Since when this Mac was not level each time one of the lists was due (`levelForLists`).
  private var listsNotLevelSince: Int64?
  private func listWentUp(_ list: String) { listsNotUp = listsNotUp.filter { !$0.hasPrefix(list + "\n") } }
  /// fix9 C01: a catalogue generation whose pass failed is not read again before its back-off (or Sync now).
  private var projectHeadsReadFailure: (generation: String, retryAt: Int64, attempts: Int)?
  /// fix9 C02: a catalogue whose discovery yielded to this Mac's own work, continued by the next turn.
  private var projectHeadsCatalogue: (generation: String, through: CloudSequence, items: [CloudProjectFileHead])?
  /// fix9 C03: per-pack catch-up back-offs are cleared at launch and by Sync now.
  private var kindWaitingStampsClearPending = true
  /// Domains whose adapter is never part of a first saved copy (`CloudDomainWithoutSetup`: boot files).
  private var withoutSetup: Set<String> = []
  private var busy = false
  /// MAC-NEXT-5 (13 Nov, two real Macs): steps that must not be refused while another step runs (the scheduler's own
  /// fetch/send and a first copy) wait here for the engine instead of failing "busy" and being dropped.
  private var busyWaiters: [CheckedContinuation<Void, Never>] = []
  private func endBusy() {
    busy = false
    finishWithdrawals()
    let waiting = busyWaiters; busyWaiters = []
    for waiter in waiting { waiter.resume() }
  }
  private func waitUntilFree() async throws {
    guard busy else { return }
    // Busy is quiet; one line only when one wait lasts over 30 s.
    let watchdog = Task {
      try? await Task.sleep(for: .seconds(30))
      if !Task.isCancelled { CloudSyncDiagnostics.shared.info("waiting: another Cloud step on this Mac is still running after 30 s" + self.heldNote()) }
    }
    defer { watchdog.cancel() }
    while busy { await withCheckedContinuation { busyWaiters.append($0) } }
    try Task.checkCancellation()
  }
  /// X4 (13 Nov): no record waits silently. Every waiting line says how many of this Mac's records are not sent yet
  /// and, when some are parked, how many and why ("40 records held all day" were the MacBook's own first copy,
  /// prepared at 06:21 and sent only at 13:21 behind earlier builds' silent stops and then the whole download).
  func heldNote() -> String {
    let queued = (try? store.queuedCount()) ?? 0
    let parked = (try? store.rows("SELECT count(*),max(p.reason) FROM parked_sends p JOIN outbox o ON o.opId=p.opId WHERE o.state='parked'"))?.first
    let parkedCount = parked.flatMap { Int(String(decoding: $0[0], as: UTF8.self)) } ?? 0
    var parts: [String] = []
    if queued > 0 { parts.append("\(queued) records of this Mac wait to go up") }
    if parkedCount > 0, let reason = parked.map({ String(decoding: $0[1], as: UTF8.self) }) { parts.append("\(parkedCount) are held: " + reason) }
    return parts.isEmpty ? "" : " (" + parts.joined(separator: "; ") + ")"
  }
  /// Back-off of the local retry timer (2 s doubling to 60 s), reset by a step that succeeds.
  private var localRetryStreak = 0
  /// One `cloud sync:` line per state change (never per pack); the key of the last one written.
  private var lastStateKey = ""
  private func stateLine(_ key: String, _ text: String) {
    guard key != lastStateKey else { return }
    lastStateKey = key
    CloudSyncDiagnostics.shared.info(text)
  }
  private var pump: Task<Void, Never>?
  private var automatic = false
  private var sendRequested = false
  private var pullRequested = false
  private var sendTask: Task<Void, Never>?
  private var retryTask: Task<Void, Never>?

  /// A signer fixed to `deviceId`. It never signs for another registration; re-register by creating a new engine.
  /// `trust` is this Mac's own stored trusted list. A pack is applied only if its signature checks under a key
  /// that list holds; there is no initialiser the app can reach without it, and none that takes a first upload.
  public init(store: CloudSyncStore, transport: any CloudTransportPort, objects: any CloudSyncObjectIO,
              content: any CloudContentPort, budget: CloudSyncBudget, subject: String, deviceId: String, epoch: Int, brainDomains: Set<String>, secretsDomains: Set<String> = [], secretsContent: (any CloudContentPort)? = nil,
              signer: @escaping CloudSyncSigner, trust: any CloudDeviceTrustPort,
              maximumPackBytes: Int = CloudWire.maximumPlainChunkBytes, staging: CloudSyncStaging = CloudSyncStaging(), fault: @escaping CloudSyncFault = { _ in }) throws {
    let bound = deviceId
    try self.init(store: store, transport: transport, objects: objects, content: content, budget: budget, subject: subject, deviceId: deviceId,
      epoch: epoch, brainDomains: brainDomains, secretsDomains: secretsDomains, secretsContent: secretsContent,
      signer: { device, payload in
        guard device == bound else { throw CloudFailure.unsafeConfiguration }
        return try await signer(payload)
      }, follows: false, trust: .list(trust), firstUpload: !CloudSyncEngine.noFirstUploadInThisVersion, maximumPackBytes: maximumPackBytes, staging: staging, fault: fault)
  }
  /// A signer that resolves the key of whichever registration the engine currently signs for. `trust` as above.
  public init(store: CloudSyncStore, transport: any CloudTransportPort, objects: any CloudSyncObjectIO,
              content: any CloudContentPort, budget: CloudSyncBudget, subject: String, deviceId: String, epoch: Int, brainDomains: Set<String>, secretsDomains: Set<String> = [], secretsContent: (any CloudContentPort)? = nil,
              deviceSigner: @escaping CloudSyncDeviceSigner, trust: any CloudDeviceTrustPort,
              maximumPackBytes: Int = CloudWire.maximumPlainChunkBytes, staging: CloudSyncStaging = CloudSyncStaging(), fault: @escaping CloudSyncFault = { _ in }) throws {
    try self.init(store: store, transport: transport, objects: objects, content: content, budget: budget, subject: subject, deviceId: deviceId,
      epoch: epoch, brainDomains: brainDomains, secretsDomains: secretsDomains, secretsContent: secretsContent,
      signer: deviceSigner, follows: true, trust: .list(trust), firstUpload: !CloudSyncEngine.noFirstUploadInThisVersion, maximumPackBytes: maximumPackBytes, staging: staging, fault: fault)
  }
  #if DEBUG
  /// TEST SEAM, debug builds only. Internal, so the app and the backend module cannot reach it, and absent from a
  /// release build, so nothing inside this module can ship a call to it: a closure stands in for the trusted
  /// list (returning means "trusted and verified", throwing stops the pull as it did before device trust), and
  /// the switched-off first upload can be asked for. Only the test target uses it.
  init(store: CloudSyncStore, transport: any CloudTransportPort, objects: any CloudSyncObjectIO,
       content: any CloudContentPort, budget: CloudSyncBudget, subject: String, deviceId: String, epoch: Int, brainDomains: Set<String>, secretsDomains: Set<String> = [], secretsContent: (any CloudContentPort)? = nil,
       signer: @escaping CloudSyncSigner, verifySignature: @escaping CloudSyncSignatureVerifier,
       firstUpload: Bool = !CloudSyncEngine.noFirstUploadInThisVersion,
       maximumPackBytes: Int = CloudWire.maximumPlainChunkBytes, staging: CloudSyncStaging = CloudSyncStaging(), fault: @escaping CloudSyncFault = { _ in }) throws {
    let bound = deviceId
    try self.init(store: store, transport: transport, objects: objects, content: content, budget: budget, subject: subject, deviceId: deviceId,
      epoch: epoch, brainDomains: brainDomains, secretsDomains: secretsDomains, secretsContent: secretsContent,
      signer: { device, payload in
        guard device == bound else { throw CloudFailure.unsafeConfiguration }
        return try await signer(payload)
      }, follows: false, trust: .seam(verifySignature), firstUpload: firstUpload, maximumPackBytes: maximumPackBytes, staging: staging, fault: fault)
  }
  /// TEST SEAM, as above, with a signer that follows the registration.
  init(store: CloudSyncStore, transport: any CloudTransportPort, objects: any CloudSyncObjectIO,
       content: any CloudContentPort, budget: CloudSyncBudget, subject: String, deviceId: String, epoch: Int, brainDomains: Set<String>, secretsDomains: Set<String> = [], secretsContent: (any CloudContentPort)? = nil,
       deviceSigner: @escaping CloudSyncDeviceSigner, verifySignature: @escaping CloudSyncSignatureVerifier,
       firstUpload: Bool = !CloudSyncEngine.noFirstUploadInThisVersion,
       maximumPackBytes: Int = CloudWire.maximumPlainChunkBytes, staging: CloudSyncStaging = CloudSyncStaging(), fault: @escaping CloudSyncFault = { _ in }) throws {
    try self.init(store: store, transport: transport, objects: objects, content: content, budget: budget, subject: subject, deviceId: deviceId,
      epoch: epoch, brainDomains: brainDomains, secretsDomains: secretsDomains, secretsContent: secretsContent,
      signer: deviceSigner, follows: true, trust: .seam(verifySignature), firstUpload: firstUpload, maximumPackBytes: maximumPackBytes, staging: staging, fault: fault)
  }
  #endif
  private init(store: CloudSyncStore, transport: any CloudTransportPort, objects: any CloudSyncObjectIO,
               content: any CloudContentPort, budget: CloudSyncBudget, subject: String, deviceId: String, epoch: Int, brainDomains: Set<String>, secretsDomains: Set<String>, secretsContent: (any CloudContentPort)?,
               signer: @escaping CloudSyncDeviceSigner, follows: Bool, trust: Trust, firstUpload: Bool,
               maximumPackBytes: Int, staging: CloudSyncStaging, fault: @escaping CloudSyncFault) throws {
    _ = try CloudSyncBytes.uuid(subject)
    // An unsigned first upload never meets the trusted list: that combination cannot be built.
    if case .list = trust, firstUpload { throw CloudFailure.unsafeConfiguration }
    guard store.subject.sub == subject else { throw CloudFailure.unsafeConfiguration }
    try CloudSyncBytes.transportID(deviceId)
    // No memory domains is allowed: saved passwords alone, or nothing switched on yet (see pullSavedPasswordsOnly).
    guard epoch > 0, brainDomains.isDisjoint(with: secretsDomains), secretsDomains.isEmpty || secretsContent != nil, (1...CloudWire.maximumPlainChunkBytes).contains(maximumPackBytes) else { throw CloudFailure.invalidRequest }
    self.store = store; self.transport = transport; self.objects = objects; self.content = content; self.budget = budget
    self.subject = subject; self.deviceId = deviceId; self.epoch = epoch; self.signer = signer; self.signerFollowsRegistration = follows
    self.trust = trust; self.firstUpload = firstUpload; self.fault = fault; self.brainDomains = brainDomains
    self.secretsDomains = secretsDomains; self.secretsContent = secretsContent
    self.maximumPackBytes = maximumPackBytes
    self.staging = staging
    try store.bindDevice(deviceId)
    // Launch reconciliation: sealed bytes left by a crash are kept only while something unfinished needs them.
    try store.reconcileStaging(keep: [])
    try store.stripSettledSegments()
    try Self.dropFinishedSetupNotes(store)
  }
  private let staging: CloudSyncStaging
  /// Inventory objects of the publication in progress, kept locally until this Mac imported its own inventory.
  private var keepBytes: Set<String> = []
  /// After each applied pack or inventory page: its handoff copies and downloaded sealed bytes go, so a long
  /// restore never accumulates them.
  private func releaseAfterApply() throws {
    store.removeHandoffs()
    try store.dropReceiptedBytes(except: keepBytes)
  }
  /// After an operation: handoffs removed, received bytes dropped, settled packs stripped, settled records'
  /// content released (item B).
  private func releaseSettled() throws {
    store.removeHandoffs()
    try store.dropReceiptedBytes(except: keepBytes)
    try store.stripSettledSegments()
    try store.stubSettledRecords()
    // 0.23.4 (fault 4a): once, the project-folder pieces an earlier build left with their content after the Cloud
    // acknowledged them. Never stops a fetch or a send: a failure is said once and tried again after the next step.
    do { try store.releaseAcknowledgedBacklog() } catch { _ = CloudSyncDiagnostics.shared.report("space: releasing sent project-folder pieces", error) }
  }
  /// A finished setup's staging rows (the cut and any verified-inventory staging) are no longer needed.
  private func dropSetupStaging(_ cut: String) throws {
    try store.dropStaging(cut)
    for row in try store.rows("SELECT DISTINCT snapshotId FROM snapshot_records WHERE snapshotId>=? AND snapshotId<?", [Data(("verified:" + cut + ":").utf8), Data(("verified:" + cut + ";").utf8)]) {
      try store.dropStaging(String(decoding: row[0], as: UTF8.self))
    }
  }
  /// An own record whose sealed file bytes were already dropped (the cloud has them): this Mac produced it, its
  /// adapter holds it, so it is not handed to the adapter again (that would mean downloading the file back).
  private func ownWithDroppedFile(_ op: CloudOperation) throws -> Bool {
    guard try !store.rows("SELECT opId FROM outbox WHERE opId=?", [Data(op.opId.utf8)]).isEmpty else { return false }
    // Round 6 S7c: only the SAME record is this Mac's own. A record reusing the id with other content is not
    // skipped here; it goes through the identity check and is parked as a conflict.
    do { try store.checkIdentity([op]) }
    catch let failure as CloudFailure where failure == .idReused || failure == .invalidRequest { return false }
    let ids = Set(try CloudSyncSealedFile.references(in: [op]).map(\.blobId) + store.fileReferences(for: [op.opId]).map(\.blobId))
    for id in ids {
      if try !store.rows("SELECT blobId FROM objects WHERE blobId=? AND length(bytes)=0", [Data(id.utf8)]).isEmpty { return true }
    }
    return false
  }
  private var placementReaders: [String: (id: UUID, read: CloudReleasedProgress.Read)] = [:]
  // async like the port's requirement: a sync method here lost to the port's async no-op default in every
  // async caller, so no owner was ever bound (27 Nov).
  public func bindPlacementProgress(owner: String, read: CloudReleasedProgress.Read?) async {
    placementReaders[owner] = read.map { (UUID(), $0) }
  }
  public func placementProgress() async -> [CloudReleasedProgress.Measurement] {
    var measurements: [CloudReleasedProgress.Measurement] = []
    for owner in placementReaders.keys.sorted() {
      guard let reader = placementReaders[owner] else { continue }
      // One unreadable owner must not hide the other kinds. Absence stays unknown.
      if let rows = try? await reader.read(), placementReaders[owner]?.id == reader.id { measurements += rows }
    }
    // 28 Nov (arrive-fix-progress): every other registered owner already tells this engine its own count (the
    // store's count, or the capture count it reports) as its local inventory. Those kinds are read from it here,
    // so no kind is left saying "Still coming" without numbers. A bound owner's own reading wins for its kind.
    let owned = Set(measurements.map(\.kind))
    if let rows = try? registeredOwnerPlacement(), !rows.isEmpty { measurements += rows.filter { !owned.contains($0.kind) } }
    return measurements
  }
  /// Here = what the owner says is on this Mac. Still coming = records it was handed but could not place yet (parked),
  /// files its setup records name that are not here yet, and code that waits for its project. A kind whose owner has
  /// not registered on this Mac counts only what the account's inventory says exists ("at least"), never "here".
  /// Owners' upload gaps (too large to send, a locked key on another Mac) are not arrival and do not hold a row.
  /// Reads stored coverage only: no owner is asked to capture (a Keychain read) from this view.
  private func registeredOwnerPlacement() throws -> [CloudReleasedProgress.Measurement] {
    var here: [CloudReleasedProgress.Kind: Int64] = [:], coming: [CloudReleasedProgress.Kind: Int64] = [:]
    var waiting: [CloudReleasedProgress.Kind: Int64] = [:], local: Set<CloudReleasedProgress.Kind> = []
    let parked = try parkedBySource(), missing = try missingSetupFiles()
    var listed = Set<String>(), codeNote: String?
    for (key, value) in try store.prefixed("coverage-local:") {
      guard let source = try? JSONDecoder().decode(CloudSourceInventory.self, from: value) else { continue }
      listed.insert(String(key.dropFirst("coverage-local:".count)))
      // The code owner's whole-kind source: it is registered here (nothing waiting means "Nothing to bring").
      if source.sourceId == "code-backup" && source.domain == "backup" {
        local.insert(.code); here[.code, default: 0] += 0; codeNote = source.exclusions.first
      }
      guard let kind = CloudReleasedProgress.kind(sourceId: source.sourceId, domain: source.domain) else { continue }
      local.insert(kind)
      var pending = Int64(parked[source.sourceId]?.count ?? 0)
      if kind == .code {
        // One source per project: placed or still waiting for its project folder (BackendCloudCodeBackup).
        // The owner's word decides: its parked record is the same one project (counted once), and once the owner has
        // placed it the parked copy only waits for the engine's next retry.
        let waits = source.blockedReasons.contains("Code is waiting for recovery on this Mac.")
        pending = waits ? 1 : 0
        if !waits { here[kind, default: 0] += 1 }
      } else {
        here[kind, default: 0] += Int64(max(0, source.items))
      }
      coming[kind, default: 0] += pending
      waiting[kind, default: 0] += Int64(missing[source.sourceId] ?? 0)
    }
    for (key, value) in try store.prefixed("coverage-published:") {
      let sourceId = String(key.dropFirst("coverage-published:".count))
      guard !listed.contains(sourceId), let published = try? JSONDecoder().decode(CloudCoverage.self, from: value),
        let domain: String = try store.value("coverage-domain:" + sourceId),
        let kind = CloudReleasedProgress.kind(sourceId: sourceId, domain: domain), !local.contains(kind) else { continue }
      here[kind, default: 0] += 0
      waiting[kind, default: 0] += Int64(max(0, kind == .code ? 1 : published.items))
    }
    return try Set(here.keys).sorted { $0.rawValue < $1.rawValue }.map { kind in
      let arriving = coming[kind] ?? 0, left = waiting[kind] ?? 0
      return try .init(kind: kind, here: here[kind] ?? 0, coming: arriving, waiting: left,
        complete: local.contains(kind) && arriving == 0 && left == 0, note: kind == .code ? codeNote : nil)
    }
  }

  /// Kinds whose owner stopped; taken off as soon as no step runs (a step under way keeps the owners it started with).
  private var withdrawing: Set<String> = []
  public func withdraw(domains: Set<String>) async {
    withdrawing.formUnion(domains.filter { adapters[$0] != nil })
    if !busy { finishWithdrawals() }
  }
  private func finishWithdrawals() {
    guard !withdrawing.isEmpty else { return }
    for domain in withdrawing { adapters[domain] = nil; withoutSetup.remove(domain); busyOwners.remove(domain); passedOver.remove(domain) }
    withdrawing = []
    rescheduleWake()
  }
  /// Kinds that take nothing for now (`hold`): a pack of theirs waits as for a kind this Mac does not know.
  private var held: Set<String> = []
  public func hold(domains: Set<String>) async {
    guard !held.isSuperset(of: domains) else { return }
    held.formUnion(domains)
    // Nothing would ever let an owner of a held kind through: it is told, and asks again.
    for (id, wait) in firstReads.waits where !wait.domains.isDisjoint(with: domains) { endFirstRead(id, CloudFailure.unavailable) }
    rescheduleWake()
  }
  public func takeAgain(domains: Set<String>) async {
    if domains.contains("project-folders") { projectHeadsReadPending = true; lastProjectHeadsGeneration = nil; projectHeadsQuietUntil = 0 }
    guard !held.isDisjoint(with: domains) else { return }
    held.subtract(domains)
    pullRequested = true
    scheduleSend()
    rescheduleWake()
  }
  public func register(adapter: any CloudDomainAdapter) async throws {
    let sources = try await adapter.sourceInventory()
    guard sources.allSatisfy({ brainDomains.contains($0.domain) || secretsDomains.contains($0.domain) }) else { throw CloudFailure.unsupportedFormat }
    for domain in Set(sources.map(\.domain)) {
      guard adapters[domain] == nil else { throw CloudFailure.idReused }
    }
    // 13 Nov (two-copy proof): an adapter with nothing to list yet (boot files before a project folder is chosen on
    // this Mac) still owns its domain, so packs of that kind are applied (or wait inside it) instead of waiting
    // for a kind that never registers.
    let declared = (adapter as? any CloudDomainDeclaring)?.declaredDomains ?? []
    guard declared.allSatisfy({ brainDomains.contains($0) || secretsDomains.contains($0) }) else { throw CloudFailure.unsupportedFormat }
    for domain in declared.subtracting(sources.map(\.domain)) { guard adapters[domain] == nil else { throw CloudFailure.idReused } }
    // Known before its sources' coverage is first written below.
    if adapter is any CloudDomainWithoutSetup { withoutSetup.formUnion(declared) }
    for source in sources {
      try store.set("coverage-domain:" + source.sourceId, source.domain)
      guard adapter.inventoryRows.contains(source.inventoryRow) else { throw CloudFailure.invalidRequest }
      try setLocalCoverage(source)
      adapters[source.domain] = adapter
    }
    for domain in declared where adapters[domain] == nil { adapters[domain] = adapter }
    if let owner = adapter as? any CloudImportRetryReadiness, let stamp = try? await owner.importRetryReadiness() {
      for domain in Set(sources.map(\.domain)).union(declared) { parkedReadiness[domain] = stamp }
    }
    rescheduleWake()
    // N2: packs that waited for one of these kinds are read again at the next pull.
    if try store.kindWaitingCount() > 0 { pullRequested = true; scheduleSend() }
  }
  public func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
    try await enqueueOwned(operations, files: files, associations: [])
  }
  /// The contract's association call (CloudOutboxPort); replaces the refusing default for this outbox.
  public func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob], associations: [CloudFileAssociation]) async throws -> CloudLocalReceipt {
    try await enqueueOwned(operations, files: files, associations: associations)
  }
  private func enqueueOwned(_ operations: [CloudOperation], files: [CloudLocalBlob], associations: [CloudFileAssociation]) async throws -> CloudLocalReceipt {
    if operations.contains(where: { $0.domain == "project-folders" }) { projectHeadsPublishNeeded = true }
    try Self.checkRecordSizes(operations)
    try validateClasses(operations)
    // 13 Nov blocker: a record that could never be packed (an id outside the version-4 layout, for one) is refused
    // here, where its producer hears it, instead of entering the queue and stopping every later send.
    try CloudSyncPack.validateStructure(operations)
    guard files.isEmpty || !operations.isEmpty else { throw CloudFailure.invalidRequest }
    if !files.isEmpty {
      // Live files are staged under the same bound and free-disk floor; the producer keeps its copy and retries.
      let incoming = files.reduce(Int64(0)) { $0 + $1.bytes }
      if let free = staging.freeBytes(store.root), free < staging.minimumFreeBytes {
        try store.set("stagingPaused", "Uploads are paused: this Mac is low on free disk space.")
        throw CloudFailure.unavailable
      }
      let staged = try store.stagedBytes()
      // d24: a Code backup handover keeps room for the others (an empty queue takes any size). It asks again at its next
      // look; nothing of his waits, so no "catching up" words.
      if staged > 0, staged + incoming + staging.backupHeadroomBytes > staging.maximumStagedBytes,
        operations.allSatisfy({ Self.sentBehindDomains.contains($0.domain) }) {
        sendRequested = true; scheduleSend()
        throw CloudFailure.unavailable
      }
      guard staged + incoming <= staging.maximumStagedBytes else {
        try store.set("stagingPaused", "Uploads are catching up: this Mac's staging limit is full.")
        sendRequested = true; scheduleSend()
        throw CloudFailure.unavailable
      }
    }
    let receipt = try store.enqueue(operations, files: files, associations: associations)
    try fault(.afterLocalWrite)
    sendRequested = true
    scheduleSend()
    return receipt
  }
  /// Nothing unsendable may enter the queue: a record must fit one live pack (contract CloudWire limits).
  private static func checkRecordSizes(_ operations: [CloudOperation]) throws {
    for op in operations {
      // The service refuses any pack whose domain breaks its name rule (round 5 item A): refuse at enqueue.
      guard CloudWire.isValidDomainName(op.domain) else { throw CloudDomainNameInvalid(domain: op.domain) }
      let payload = try CloudSyncCanonical.encode(op.payload).count
      guard payload <= CloudWire.maximumRecordPayloadBytes else { throw CloudRecordTooLarge(operationId: op.opId, bytes: payload, limit: CloudWire.maximumRecordPayloadBytes) }
      let whole = try CloudSyncCanonical.encode(op).count
      guard whole <= CloudWire.maximumRecordBytes else { throw CloudRecordTooLarge(operationId: op.opId, bytes: whole, limit: CloudWire.maximumRecordBytes) }
    }
  }
  private func validateClasses(_ operations: [CloudOperation]) throws {
    for op in operations {
      guard brainDomains.contains(op.domain) || secretsDomains.contains(op.domain) || op.domain == Self.coverageDomain else { throw CloudFailure.unsupportedFormat }
      if secretsDomains.contains(op.domain) {
        // This payload is already encrypted by V. Never ask V to open this inner envelope here.
        let envelope = try decodeEnvelope(CloudSyncCanonical.encode(op.payload))
        guard envelope.storageClass == .secrets, envelope.purpose.permits(.secrets), envelope.epoch > 0 else { throw CloudFailure.unsupportedFormat }
        try CloudSyncSealedFile.validate(CloudSyncCanonical.encode(envelope), reference: CloudSyncBytes.blob(CloudSyncCanonical.encode(envelope), envelope: envelope))
      }
    }
  }
  private func port(for storageClass: CloudStorageClass) throws -> any CloudContentPort {
    if storageClass == .brain { return content }
    guard let secretsContent else { throw CloudFailure.secretsLocked }
    return secretsContent
  }
  public func coverage(sourceId: String) async throws -> CloudCoverage {
    guard let coverage: CloudCoverage = try store.value("coverage:" + sourceId) else { throw CloudFailure.invalidRequest }
    return try reported(coverage, notes: unattributedNotes())
  }
  /// Stored coverage, read by key range on the metadata primary key (not a scan of all metadata).
  private func allCoverage() throws -> [CloudCoverage] {
    try store.prefixed("coverage:").map { try JSONDecoder().decode(CloudCoverage.self, from: $0.1) }
  }
  /// Coverage as reported through the port: protected warnings and unlinked-file notes appear as reasons
  /// on saved-password sources. They never change `complete`, so memory readiness is unaffected.
  private func reportedCoverage() throws -> [CloudCoverage] {
    let notes = try unattributedNotes()
    // 0.23.6 (CPU): the queue facts are read once per report, not once per source (25 sources on the Mac mini).
    let facts = try queueFacts()
    return try allCoverage().map { try reported($0, notes: notes, facts: facts) }
  }
  /// 0.23.6 (CPU, Mac mini 23 Nov): what holds queued or parked records back, per source. Read for each of the 25
  /// sources at every progress read (every 2 s while anything waits), the held-for-files walk alone took 1.0 s each
  /// over 201,528 waiting rows: 25 s of work every 27 s, on the sync core, which the sends then waited for.
  struct QueueFacts {
    var behindParked: [String: Int] = [:]
    var parked: [String: (count: Int, reason: String)] = [:]
    var parkedSends: [String: (count: Int, reason: String)] = [:]
    var held: [String: Int] = [:]
    var missing: [String: Int] = [:]
  }
  func queueFacts() throws -> QueueFacts {
    QueueFacts(behindParked: try waitingBehindParkedSends(), parked: try parkedBySource(), parkedSends: try sendParkedBySource(),
               held: try heldForFiles(), missing: try missingSetupFiles())
  }
  private func unattributedNotes() throws -> [String: Int] {
    var totals: [String: Int] = [:]
    for (_, value) in try store.prefixed("unattributedProtectedFiles:") {
      for (source, count) in try JSONDecoder().decode([String: Int].self, from: value) { totals[source, default: 0] += count }
    }
    return totals
  }
  static let heldForFilesQuery = "SELECT DISTINCT r.bytes FROM outbox_files f CROSS JOIN outbox ON outbox.opId=f.opId CROSS JOIN records r ON r.opId=outbox.opId WHERE outbox.state='queued' AND NOT EXISTS (SELECT 1 FROM objects o WHERE o.blobId=f.blobId)"
  /// Queued records held back because a file they were handed with is not on this Mac, per source.
  private func heldForFiles() throws -> [String: Int] {
    var totals: [String: Int] = [:]
    // 0.23.6 (CPU): from the file links first (CROSS JOIN keeps that order). Led by the waiting rows, SQLite read the
    // record of every one of them (201,528) to find none with a file: 1.0 s per call.
    for row in try store.rows(Self.heldForFilesQuery) {
      totals[try JSONDecoder().decode(CloudOperation.self, from: row[0]).source.sourceId, default: 0] += 1
    }
    return totals
  }
  /// Files named by setup records that are not on this Mac, per source (round 4 S2).
  private func missingSetupFiles() throws -> [String: Int] {
    var totals: [String: Int] = [:]
    for (_, value) in try store.prefixed("bootstrapMissingFiles:") {
      for (source, ids) in try JSONDecoder().decode([String: [String]].self, from: value) { totals[source, default: 0] += ids.count }
    }
    return totals
  }
  // The retired list is normally empty. CROSS JOIN keeps SQLite from starting at the full send history.
  static let retiredSendsCountQuery = "SELECT count(*) FROM retired_sends CROSS JOIN outbox ON outbox.opId=retired_sends.opId WHERE outbox.domain=?"

  private func reported(_ coverage: CloudCoverage, notes: [String: Int], facts known: QueueFacts? = nil) throws -> CloudCoverage {
    let facts = try known ?? queueFacts()
    let domain: String? = try store.value("coverage-domain:" + coverage.sourceId)
    var reasons = coverage.blockedReasons
    var complete = coverage.complete
    if let paused: String = try store.value("stagingPaused") { reasons.append(paused); complete = false }
    if let paused: String = try store.value("downloadPaused") { reasons.append(paused); complete = false }
    // The service keeps refusing this Mac's clock (CloudSyncTransport, after one corrected retry).
    if let skew: String = try store.value("clockSkew") { reasons.append(skew); complete = false }
    if let blocked: String = try store.value("publishBlocked") { reasons.append(blocked); complete = false }
    if let stopped: String = try store.value("sendStopped"), let domain, brainDomains.contains(domain) || secretsDomains.contains(domain) { reasons.append(stopped); complete = false }
    if let waiting = facts.behindParked[coverage.sourceId], waiting > 0 {
      reasons.append("\(waiting) edits wait behind an earlier edit of the same record that could not be sent.")
      complete = false
    }
    if let parked = facts.parked[coverage.sourceId], parked.count > 0 {
      reasons.append("\(parked.count) records could not be applied on this Mac and are kept for retry: \(parked.reason)")
      complete = false
    }
    if let parkedSends = facts.parkedSends[coverage.sourceId], parkedSends.count > 0 {
      reasons.append("\(parkedSends.count) edits could not be sent and are kept here: \(parkedSends.reason)")
      complete = false
    }
    if let held = facts.held[coverage.sourceId], held > 0 {
      reasons.append("\(held) records wait for a file that is not on this Mac; they send once it is handed over.")
      complete = false
    }
    if let missing = facts.missing[coverage.sourceId], missing > 0 {
      reasons.append("\(missing) files named by records are not on this Mac, so setup cannot finish; hand them over or start setup again.")
      complete = false
    }
    if let count = notes[coverage.sourceId], count > 0 { reasons.append("\(count) saved-password files were not linked to a record; they upload with the setup snapshot.") }
    var exclusions = coverage.exclusions
    if let domain, secretsDomains.contains(domain) {
      for key in ["protectedSendFailure", "protectedFailure"] { if let text: String = try store.value(key) { reasons.append(text) } }
      let parked = try store.parkedPackCounts(), packs = parked.waiting
      if packs > 0 { reasons.append("\(packs) saved-password packs cannot be opened on this Mac yet; they are kept and retried."); complete = false }
      let retired = Int(String(decoding: try store.rows(Self.retiredSendsCountQuery, [Data(domain.utf8)])[0][0], as: UTF8.self)) ?? 0
      // Round 6 S6: a retired item may be the only copy of that change: a GAP until saved passwords re-save it
      // under the new key or confirm it is not needed (`confirmRetired`).
      if retired > 0 { reasons.append("\(retired) saved-password items were sealed with an older key and never uploaded; they wait to be saved again under the new key."); complete = false }
      let superseded = Int(String(decoding: try store.rows("SELECT count(*) FROM superseded_packs")[0][0], as: UTF8.self)) ?? 0
      if superseded > 0 { exclusions.append("\(superseded) saved-password packs were sealed with an older key that the new key replaced; no device can open them.") }
      // The service says only "locked" for these, never why: the line names every reason it has, and claims none.
      if parked.noKeyOpens > 0 { exclusions.append("The Cloud keeps \(parked.noKeyOpens) saved-password packs locked for this Mac (their key was replaced, this Mac is not approved yet, or the plan does not hold their kind); they are kept and tried again.") }
    }
    if let domain, brainDomains.contains(domain), let text: String = try store.value("memoryProtectedRefusal") {
      reasons.append(text); complete = false
    }
    guard reasons != coverage.blockedReasons || complete != coverage.complete || exclusions != coverage.exclusions else { return coverage }
    return .init(sourceId: coverage.sourceId, inventoryRow: coverage.inventoryRow, complete: complete, items: coverage.items,
      bytes: coverage.bytes, blockedReasons: Array(Set(reasons)).sorted(), exclusions: Array(Set(exclusions)).sorted())
  }
  /// X3: true from creation until the account tells whether the person paused sync. Steps wait, saying "starting up".
  private var startingUp = false
  public func holdForStartup() async throws { startingUp = true }
  public func setPaused(_ paused: Bool) async throws {
    startingUp = false
    try store.set("paused", paused)
    if !paused { sendRequested = true; pullRequested = true; scheduleSend() }
  }
  /// What readiness names as missing while the baseline is not settled.
  private var unsettledBaselineLabel: String { firstUpload ? "Verified cloud inventory" : "This Mac's setup" }
  /// The baseline is settled: an inventory was imported (first upload), or this Mac's setup finished without one
  /// (lean first version: baseline "feed", the feed itself is the baseline).
  private func baselineSettled() throws -> Bool {
    let imported: Bool = try store.value("inventoryVerified") ?? false
    let baseline: String? = try store.value("baseline")
    return imported || baseline == "feed"
  }
  private func scheduleSend() {
    if outgoingNetworkActive, pullRequested { wakeIncomingTurn() }
    // Also while this Mac's own baseline is still going up: that upload IS the ordinary send.
    let initialized = (try? baselineSettled()) == true || (try? store.value("feedBaseline") as FeedBaseline?) != nil
    guard automatic, (pullRequested || (sendRequested && initialized)), !busy, sendTask == nil else { return }
    let pullFirst = pullRequested
    let send = sendRequested && initialized
    #if DEBUG
    if debugCatchupTracking, send { debugScheduledSendTurns += 1 }
    #endif
    pullRequested = false
    if send { sendRequested = false }
    sendTask = Task {
      var failed = false
      do {
        // Queued edits get the first turn. Events can still wake incoming work while an upload waits.
        var sent = false
        if send, ((try? store.hasQueued()) ?? false) { _ = try await flush(waiting: true); sent = true }
        if pullFirst { _ = try await pull(waiting: true, pageLimit: Self.scheduledFeedPages, slice: scheduledSliceSeconds, catchupSlice: scheduledCatchupSeconds) }
        if send, !sent || ((try? store.hasQueued()) ?? false) { _ = try await flush(waiting: true) }
        localRetryStreak = 0
      } catch {
        // MAC-NEXT-5 (two real Macs, 13 Nov): a step that ended without doing its work, for ANY reason (busy,
        // a local refusal such as idReused, cancelled), leaves its request pending and arms a timed retry. Before,
        // the request was cleared up front and only a counted network failure armed a timer: queued records then
        // waited, silently, for the next local change (244 s on the Mac mini; for ever on a joining MacBook).
        failed = true
        if pullFirst { pullRequested = true }
        if send { sendRequested = true }
        try? store.set("blocked", true)
      }
      // The timer is armed BEFORE this step counts as ended: there is no moment with queued records and neither.
      if failed { armRetryNow() }
      // 0.23.4 (fault 4c): a quiet moment (the step went well, no other step running) may give space back to the disk.
      else { await compactIfDue() }
      sendTask = nil
      if !failed {
        // A productive catch-up asks for its next turn below. Give interactive work a chance
        // before starting that turn; there is no timer or event-stream wait between batches.
        await Task.yield()
        scheduleSend()
      }
      scheduleWake()
    }
  }
  /// Feed pages (of 128 packs) the scheduler reads before it lets this Mac's own sends go (it then reads on).
  static let scheduledFeedPages = 2
  /// 0.23.4 (fault 4c): `sync.sqlite` is rewritten without its empty pages only when they are worth it (at least 1 GB
  /// and half the file), the upload queue is down to the staging bound (what waited to go up has gone, so the space
  /// came free), the disk has twice the live data and the 5 GB floor besides, and no compaction ran in the last 7 days
  /// (in practice: once, after a backlog like the Mac mini's 7 GB of project folders went up).
  var compactMinimumFreeBytes: Int64 = 1 << 30
  /// Tests compact a small store.
  func setCompactMinimumFreeBytes(_ bytes: Int64) { compactMinimumFreeBytes = bytes }
  static let compactGapMilliseconds: Int64 = 7 * 86_400_000
  /// Returns true when the file was compacted.
  @discardableResult
  func compactIfDue() async -> Bool {
    // Quiet = no step running and none waiting for the engine. Sends asked for meanwhile wait the minute it takes
    // (the pump keeps asking while project folders go up, which would otherwise never leave a moment).
    guard !busy, busyWaiters.isEmpty else { return false }
    guard var space = try? store.fileSpace(), space.file >= compactMinimumFreeBytes else { return false }
    let wholePages = space.free >= compactMinimumFreeBytes && space.free * 2 >= space.file
    if let at = (try? store.value("compactedAt") as Int64?).flatMap({ $0 }), CloudSyncBytes.now() - at < Self.compactGapMilliseconds { return false }
    if !wholePages {
      // s31: the empty space sits inside the pages. Worth it from the same size and a third of the file on. This one does
      // not wait for the upload queue to run dry: 18 GB still go up on the Mac mini, for weeks, and each piece leaves more.
      space.free += emptyInsidePagesToday()
      guard space.free >= compactMinimumFreeBytes, space.free * 3 >= space.file else { return false }
    }
    // The rewrite needs about twice the live data (a temporary copy and the log) on top of the 5 GB floor (Decker, 21 Nov).
    let needed = 2 * (space.file - space.free) + staging.minimumFreeBytes
    guard let disk = staging.freeBytes(store.root), disk >= needed,
          staging.rewriteFits(database: store.root.appendingPathComponent("sync.sqlite"), pageBytes: space.file) else {
      stateLine("compact:disk", "space: \(Self.gigabytes(space.free)) of sync.sqlite is empty; it is given back when the disk has \(Self.gigabytes(needed)) free")
      return false
    }
    if wholePages {
      guard let queued = try? store.queuedBytes(domain: nil, stopAfter: staging.maximumStagedBytes), queued <= staging.maximumStagedBytes else { return false }
    }
    busy = true
    defer { endBusy() }
    // Said BEFORE it starts, so an app closed meanwhile leaves the reason in the log (SQLite keeps the old file whole).
    CloudSyncDiagnostics.shared.info("space: giving \(Self.gigabytes(space.free)) of empty space in sync.sqlite back to the disk")
    let root = store.root, started = Date()
    let result = await Task.detached(priority: .background) { Result { try CloudSyncStore.compact(root: root) } }.value
    let seconds = Int(Date().timeIntervalSince(started).rounded())
    switch result {
    case .success:
      let after = (try? store.fileSpace())?.file ?? space.file
      try? store.set("compactedAt", CloudSyncBytes.now())
      try? store.set("insideEmptyBytes", Int64(0))
      CloudSyncDiagnostics.shared.info("space: sync.sqlite went from \(Self.gigabytes(space.file)) to \(Self.gigabytes(after)) in \(seconds) s")
      return true
    case .failure(let error):
      // Not marked as done: the next quiet moment tries again. Nothing was lost (SQLite keeps the old file until done).
      _ = CloudSyncDiagnostics.shared.report("space", error)
      return false
    }
  }
  /// s31: `CloudSyncStore.emptyInsidePages`, read at most once a day (it reads the whole file, 12 s on the Mac mini) on a
  /// background thread that nothing waits for: the number is there at one of the next quiet moments.
  private func emptyInsidePagesToday() -> Int64 {
    let now = CloudSyncBytes.now(), kept: Int64 = ((try? store.value("insideEmptyBytes") as Int64?) ?? nil) ?? 0
    if let at = (try? store.value("insideMeasuredAt") as Int64?).flatMap({ $0 }), now >= at, now - at < 86_400_000 { return kept }
    try? store.set("insideMeasuredAt", now)
    Task(priority: .background) { [weak self] in await self?.measureEmptyInsidePages() }
    return kept
  }
  func measureEmptyInsidePages(_ measure: @Sendable (URL) async -> Int64? = { root in
    await Task.detached(priority: .background) { CloudSyncStore.emptyInsidePages(root: root) }.value
  }) async {
    let root = store.root, rewritten = (try? store.value("compactedAt") as Int64?) ?? nil
    let bytes = await measure(root) ?? 0
    // The file was rewritten while this was read: the number is about the old one.
    guard ((try? store.value("compactedAt") as Int64?) ?? nil) == rewritten else { return }
    try? store.set("insideEmptyBytes", bytes)
  }
  static func gigabytes(_ bytes: Int64) -> String { String(format: "%.2f GB", Double(bytes) / 1_000_000_000) }
  /// 0.23.4 (fault 1): see `CloudOutboxPort.queuedBytes`.
  public func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? {
    try store.queuedBytes(domain: domain, stopAfter: stopAfter)
  }
  /// fix11 C05: the queued file pieces, counted apart from changes (see `CloudOutboxPort.queuedFileParts`).
  public func queuedFileParts() async throws -> Int? { try store.queuedCount(domains: CloudBrainFilesFormat.queuedFileDomains) }
  /// X2: seconds a download slice runs before this Mac's own waiting work (its records, its first copy) goes.
  static let scheduledSlice: TimeInterval = 10
  /// fix10: the slice the scheduler, a send's incoming turn and the trust release run with (tests shorten it).
  private var scheduledSliceSeconds = CloudSyncEngine.scheduledSlice
  func setScheduledSlice(_ seconds: TimeInterval) { scheduledSliceSeconds = max(0, seconds) }
  /// Migration history gets a useful batch before another expensive owner inventory pass.
  static let scheduledCatchupSlice: TimeInterval = 120
  private var scheduledCatchupSeconds = CloudSyncEngine.scheduledCatchupSlice
  private var forcedParkedDevices: Set<String> = []
  private var wakeTask: Task<Void, Never>?
  func nextParkedRetry() async throws -> Int64? {
    let rows = try store.rows("SELECT domain,origin,min(nextAt) FROM parked_ops WHERE conflict=0 AND nextAt>0 GROUP BY domain,origin")
    var earliest: Int64?
    for row in rows {
      let domain = String(decoding: row[0], as: UTF8.self)
      guard adapters[domain] != nil, !held.contains(domain),
            let deadline = Int64(String(decoding: row[2], as: UTF8.self)) else { continue }
      if case .list = trust {
        guard let origin = try? JSONDecoder().decode(CloudImportOrigin.self, from: row[1]) else { continue }
        guard await stillTrusted(origin.deviceId, writtenAt: origin.committedAt) else { continue }
      }
      earliest = min(earliest ?? deadline, deadline)
    }
    return earliest
  }
  private func rescheduleWake() {
    wakeTask?.cancel()
    wakeTask = nil
    scheduleWake()
  }
  /// Slow timer for parked records and paced saved-password work: wakes a pull/flush when the earliest
  /// back-off is due (at least one second away), only while automatic sync runs.
  private func scheduleWake() {
    guard automatic, wakeTask == nil else { return }
    wakeTask = Task {
      let parkedNext = try? await nextParkedRetry()
      guard !Task.isCancelled else { return }
      await sleepUntilWake(parkedNext: parkedNext)
    }
  }
  private func sleepUntilWake(parkedNext: Int64?) async {
    let sendsNext = (try? store.rows("SELECT min(p.nextAt) FROM parked_sends p JOIN outbox o ON o.opId=p.opId WHERE o.state='parked' AND p.permanent=0"))?.first.flatMap { Int64(String(decoding: $0[0], as: UTF8.self)) }
    let protectedNext = try? store.value("protectedRetryAt") as Int64?
    let heldPackNext = nextHeldPackRetry()
    let stoppedUntil = (try? store.value("sendStoppedUntil") as Int64?).flatMap { $0 }.flatMap { $0 > CloudSyncBytes.now() ? $0 : nil }
    // A "slow down" (13 Nov) resumes by itself, at its own short time. 14 Nov: there is no day's allowance wait.
    let allowanceNext = (try? store.value("budget") as CloudSyncBudgetSnapshot?).flatMap { $0 }.flatMap { state -> Int64? in
      // MAC-NEXT-12b: no block without a timer. A sign-in block (device_revoked) and a network pause are asked
      // again too: one signed status read; served, the block lifts (`CloudSyncBudget.served(deviceProven:)`).
      if state.blocked == "auth" { return CloudSyncBytes.now() + Int64(allowanceProbeSeconds * 1000) }
      if state.blocked == "network" { return state.retryAt > CloudSyncBytes.now() ? state.retryAt : CloudSyncBytes.now() + 1_000 }
      return state.blocked == "rate" && state.retryAt > CloudSyncBytes.now() ? state.retryAt : nil
    }
    // Only a stamp still ahead arms the timer (an ended one is taken by the next fetch; one left behind by a row that
    // went another way must never fire every second).
    let kindWaitingNext = nextKindWaitingRetry().flatMap { $0 > CloudSyncBytes.now() ? $0 : nil }
    let other = [sendsNext, protectedNext ?? nil, stoppedUntil, allowanceNext, heldPackNext, kindWaitingNext].compactMap { $0 }.filter { $0 > 0 }.min()
    guard let at = [parkedNext, other].compactMap({ $0 }).min() else { wakeTask = nil; return }
    let delay = max(min(1_000, Int64(allowanceProbeSeconds * 1000)), at - CloudSyncBytes.now())
    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
    guard !Task.isCancelled else { return }
    if at == parkedNext, other.map({ $0 > CloudSyncBytes.now() }) != false {
      let current = try? await nextParkedRetry()
      guard !Task.isCancelled else { return }
      if current.map({ $0 > CloudSyncBytes.now() }) != false {
        wakeTask = nil
        scheduleWake()
        return
      }
    }
    await probeAllowance()
    guard !Task.isCancelled else { return }
    wakeTask = nil
    pullRequested = true; sendRequested = true
    scheduleSend()
  }
  /// A wait with a name and its own end, or one only the person ends: no local retry timer is armed for these
  /// (the wake timer ends the timed ones). nil when nothing names the wait.
  private func namedWait(_ state: CloudSyncBudgetSnapshot?) -> (reason: String, until: Int64?)? {
    let now = CloudSyncBytes.now()
    if startingUp { return ("Cloud is starting up on this Mac", nil) }
    if (try? store.value("paused") as Bool?) == true { return ("sync is paused by the person", nil) }
    if let state {
      if state.blocked == "rate", state.retryAt > now { return ("Cloud asked this Mac to slow down", state.retryAt) }
      if state.blocked == "auth" { return ("Cloud needs a new sign-in on this Mac", nil) }
      if state.blocked == "remote" { return ("Cloud refused the upload; Try again sends it again", nil) }
    }
    if let stopped = (try? store.value("sendStoppedUntil") as Int64?).flatMap({ $0 }), stopped > now { return ("Cloud refused three uploads in a row", stopped) }
    return nil
  }
  /// MAC-NEXT-5: after ANY failed or refused step, a timed retry: the service's own back-off when it gave one,
  /// otherwise 2 s doubling to 60 s (reset by a step that succeeds). Not for a named wait (above): the wake timer
  /// ends a timed one, the person ends the others.
  /// The timer is armed at once, synchronously (MAC-NEXT-6: the invariant broke in the moments the old code spent
  /// awaiting the budget before arming it, and after clearing it before asking for the next step). Inside the timer:
  /// a named wait hands over to the wake timer or the person; otherwise it sleeps its delay and asks for a step.
  private func armRetryNow() {
    guard automatic, retryTask == nil else { return }
    retryTask = Task {
      let state = try? await budget.status()
      let now = CloudSyncBytes.now()
      if let wait = namedWait(state) {
        stateLine("waiting:" + wait.reason, "waiting: " + wait.reason + (wait.until.map { ", for \(max(1, ($0 - now + 999) / 1000)) s" } ?? "") + heldNote())
        retryTask = nil
        scheduleWake()
        return
      }
      let delay: Int64
      if let state, state.failures > 0, state.retryAt > now { delay = state.retryAt - now }
      else { delay = min(60_000, Int64(2_000) << Int64(min(localRetryStreak, 5))); localRetryStreak += 1 }
      stateLine("waiting:retry", "waiting: the last Cloud step did not finish; trying again in \(max(1, delay / 1000)) s" + heldNote())
      do {
        try await transport.backoff(milliseconds: max(1, delay))
        try Task.checkCancellation()
      } catch { retryTask = nil; return }
      // Five network failures in a row block sending until a wake; this timer is that check, now.
      if (try? await budget.status())?.blocked == "network" { try? await budget.resume(networkOrWake: true) }
      retryTask = nil
      pullRequested = true
      sendRequested = true
      scheduleSend()
    }
  }
  #if DEBUG
  /// Test seam: nil while the invariant holds (records queued and sync not paused and no named wait => a send is
  /// running or a timer is armed); otherwise what is wrong. `idle` is true when no step is running.
  func debugSyncInvariant() async -> (idle: Bool, broken: String?) {
    // The one suspension first: everything below is read at the same moment.
    let state = try? await budget.status()
    let idle = sendTask == nil && !busy
    let queued = (try? store.queuedCount()) ?? 0
    let blocked = ((try? store.value("blocked") as Bool?) ?? nil) ?? false
    if namedWait(state) != nil { return (idle, nil) }
    if sendTask != nil || busy || retryTask != nil || wakeTask != nil { return (idle, nil) }
    if queued > 0 { return (idle, "\(queued) records queued with no send running and no timer armed") }
    if blocked { return (idle, "blocked with no timer and no named wait") }
    return (idle, nil)
  }
  #endif
  private func refreshRegistration() async throws {
    guard let registration = transport as? any CloudSyncRegistrationPort else { return }
    let current = try await registration.currentDeviceId()
    try CloudSyncBytes.transportID(current)
    let owner: String? = try store.value("activeOutboxDevice")
    guard owner == deviceId || owner == current else { throw CloudFailure.unavailable }
    if current != deviceId {
      // A signer fixed to the old registration would sign new attempts with a key the service no longer accepts.
      guard signerFollowsRegistration else { throw CloudFailure.unsafeConfiguration }
      try store.bindDevice(current); deviceId = current
    }
    try await budget.registered(deviceId: current)
  }
  /// Claims the engine before touching the registration, so a rebind can never happen underneath a
  /// suspended flush, pull or bootstrap (which would spend the one-time sign-in reset and then fail).
  private func admit(bootstrap: Bool = false, waiting: Bool = false) async throws {
    // fix10: a step asked for while a send runs (a changed/hello event, a first read, Sync now) is a new arrival: its
    // incoming turn runs at once, not at the backlog's pace.
    if busy, outgoingNetworkActive { pullRequested = true; incomingTurnNeeded = true; wakeIncomingTurn() }
    if busy, waiting { try await waitUntilFree() }
    if launchAttemptPending { launchAttemptPending = false; try? await budget.resume(networkOrWake: false, launch: true) }
    // 13 Nov blocker: a refusal here sends nothing, so it names itself for the one log line.
    guard !busy else {
      CloudSyncDiagnostics.shared.noteBusy("this Mac's sync was busy with another step")
      // MAC-NEXT-5: the refused caller's work is not dropped: the scheduler fetches and sends once the step ends.
      pullRequested = true; sendRequested = true
      wakeIncomingTurn()
      throw CloudFailure.unavailable
    }
    busy = true
    do {
      try await refreshRegistration()
      let active: String? = try store.value("activeOutboxDevice")
      guard active == deviceId else { CloudSyncDiagnostics.shared.noteLocal("another sign-in owns this Mac's queue"); throw CloudFailure.unavailable }
      let cut: String? = try store.value("bootstrapInProgress")
      if startingUp { CloudSyncDiagnostics.shared.noteLocal("Cloud is starting up on this Mac"); throw CloudFailure.unavailable }
      if try store.value("paused") ?? false { CloudSyncDiagnostics.shared.noteLocal("sync is paused by the person"); throw CloudFailure.unavailable }
      guard bootstrap || cut == nil else { CloudSyncDiagnostics.shared.noteBusy("the first saved copy is still being made"); throw CloudFailure.unavailable }
    } catch { endBusy(); throw error }
  }
  public func flush() async throws -> [CloudReceipt] { try await flush(waiting: false) }
  private func flush(waiting: Bool) async throws -> [CloudReceipt] {
    try await admit(waiting: waiting)
    defer { endBusy(); scheduleSend() }
    do {
      incomingTurnsAllowed = true
      incomingTurnNeeded = false
      defer { incomingTurnsAllowed = false; incomingTurnNeeded = false }
      let result = try await flushOwned()
      // fix9 C00: a send no longer asks for a project-file list by itself; a project-folders record queued here
      // (`enqueueOwned`) or applied from another device (`apply`) does.
      if !result.isEmpty { _ = try await pullOwned(pageLimit: Self.scheduledFeedPages, slice: scheduledSliceSeconds, catchupSlice: scheduledCatchupSeconds) }
      try await budget.succeeded()
      try store.set("blocked", false)
      localRetryStreak = 0
      if lastStateKey.hasPrefix("waiting:") { stateLine("resumed", "resumed") }
      try noteLevel()
      CloudSyncDiagnostics.shared.succeeded()
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("memoryProtectedRefusal".utf8)])
      // The queue drained without a refusal stop (a paused flush sends nothing and keeps the reason).
      if ((try store.value("sendStoppedUntil") as Int64?) ?? 0) <= CloudSyncBytes.now() {
        for key in ["sendStopStreak", "sendStoppedUntil", "sendStopped"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
      }
      // This Mac's own baseline settles once the last of it went up, by whichever send that was.
      try await settleFeedBaselineIfSent()
      await publishCurrentProjectHeadsIfReady()
      try releaseSettled()
      if try store.stagedBytes() < staging.maximumStagedBytes, (try store.value("bootstrapInProgress") as String?) == nil {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data("stagingPaused".utf8)])
      }
      return result
    }
    catch { throw try await recordFailure(error, "send") }
  }
  /// The admission lock stays held, so registration, journals and applies have one owner. Only immutable
  /// outgoing HTTP work runs alongside that owner's incoming turns. Events wake it without a polling timer.
  private var incomingTurnsAllowed = false
  private var incomingTurnNeeded = false
  private var outgoingNetworkActive = false
  private var outgoingNetworkStarted = false
  private var outgoingNetworkFinished = false
  private var outgoingNetworkId: UUID?
  private var incomingTurnWake: CheckedContinuation<Void, Never>?
  /// d24 U2: a pack that went up and whose byte-for-byte read-back still runs. It counts as sent only in `confirmFirst`,
  /// after that read-back; until then it is queued here and a restart sends it again under its own id.
  private struct ConfirmingPack {
    let segment: CloudSegment
    let ids: [String]
    /// The Cloud's receipt; nil while its upload still waits for the answer (s31: `uploads`).
    var receipt: CloudReceipt?
    let upload: Task<CloudReceipt, Error>
    let readBack: Task<CloudChangeEntry, Error>
    /// What it changes, for the packs that may go beside its upload.
    let touched: PackTouches
    let sentAt: Int64
    /// The first send of this pack, with no other upload under way: only then its receipt says what time it is.
    let tellsTime: Bool
    var id: String { segment.descriptor.segmentId }
  }
  /// In the order they were sent, at most `packsInFlight`; the ones without a receipt are the last ones.
  private var confirming: [ConfirmingPack] = []
  /// s31 (26 Dec, measured on the Mac mini: 2.9 s per pack, 1.9 s of it the service's own work; the rest the way there and
  /// back, and this Mac making the next pack while nothing was under way). The next pack waits at the service when the one
  /// before it is done: two uploads under way, and up to four while that helps (`CloudSyncUploadCount`).
  private var uploads = CloudSyncUploadCount()
  /// Tests: always this many; 1 is the send of 0.23.7.27, one upload at a time.
  func setUploadsUnderWay(_ count: Int) { uploads = .init(fixed: count) }
  var uploadsAllowed: Int { uploads.allowed }
  /// One upload; how long its answer took says whether more beside each other help.
  private func commit(_ segment: CloudSegment, underWay: Int) async throws -> CloudReceipt {
    do {
      let (receipt, seconds) = try await Self.timed(segment, transport)
      uploads.answered(after: seconds, underWay: underWay)
      return receipt
    } catch {
      if !(error is CancellationError), !Self.refusedForGood(error) { uploads.failed() }
      throw error
    }
  }
  /// Off this actor: its own work never counts as the service's.
  @concurrent private static func timed(_ segment: CloudSegment, _ transport: any CloudTransportPort) async throws -> (CloudReceipt, Double) {
    let began = ContinuousClock.now
    let receipt = try await transport.commit(segment)
    return (receipt, (ContinuousClock.now - began) / .seconds(1))
  }
  private static func refusedForGood(_ error: any Error) -> Bool {
    guard case CloudFailure.remote(let detail) = error else { return false }
    return !detail.retryable && CloudSyncTransport.packOnlyCodes.contains(detail.code)
  }
  /// Uploads under way may reach the service in any order. So only packs of file pieces go beside each other, and
  /// only when they have nothing in common: no record, and no file except the same version of it. So two versions of one
  /// file go up in their order, also after a lost answer or a crash (the same pack goes again under its own id). Not after
  /// a refusal for good: the refused pack's records go again alone, or wait here, behind what went up beside or after them.
  struct PackTouches {
    let sideBySide: Bool
    private var records: Set<String> = []
    private var files: [String: String] = [:]
    init(_ operations: [CloudOperation]) {
      sideBySide = !operations.isEmpty && operations.allSatisfy { CloudSyncEngine.sentLastDomains.contains($0.domain) || $0.domain.hasPrefix("brain/files/") }
      guard sideBySide else { return }
      for operation in operations {
        records.insert(operation.domain + "\n" + operation.entityId)
        let file = operation.domain + "\n" + operation.source.sourceId + "\n" + operation.source.recordId
        // A removal, or two versions in one pack: nothing of that file goes beside it.
        let version = operation.kind == .put ? operation.source.rawHash ?? "" : ""
        files[file] = files[file].map { $0 == version ? version : "" } ?? version
      }
    }
    func apart(from other: PackTouches) -> Bool {
      guard sideBySide, other.sideBySide, records.isDisjoint(with: other.records) else { return false }
      return files.allSatisfy { file, version in other.files[file].map { !version.isEmpty && $0 == version } ?? true }
    }
  }
  /// The feed entries of packs on their way, read by one question for all of them (`listed`).
  private var listedPacks: [String: CloudChangeEntry] = [:]
  private var listing: Task<Void, Error>?
  private var confirmingIds: [String] { confirming.map(\.segment.descriptor.segmentId) }
  /// The last `confirmFirst` of this send failed: nothing committed after that pack may be acknowledged before it.
  private var confirmFailed = false
  /// d24 U2 (24 Dec: a pack took 3.8 s, 2.4-2.7 s of it reading the last one back): the next packs go up meanwhile.
  /// U7: a read-back takes about two commits. The transport still runs at most two downloads.
  /// s31: three for each upload under way: their read-backs share one question, which may wait its turn behind the uploads.
  static let packsInFlightDefault = 3 * CloudSyncUploadCount.most
  private var packsInFlight = CloudSyncEngine.packsInFlightDefault
  /// Tests: 1 is the send of 0.23.7.16, one pack at a time.
  func setPacksInFlight(_ count: Int) { packsInFlight = max(1, count) }
  /// d24 U9: set before the first commit of a pack that may go while earlier ones are read back, gone at its acknowledgement
  /// or when it is retired. After a restart or a failed read-back `confirming` is empty and the one-time backlogs are not
  /// known yet; this note still says that the pack waits for its own acknowledgement and is never applied from the feed.
  private static let sentOverlappingPrefix = "sent-overlapping:"
  /// This pack is never sent again: its feed entry (if the Cloud has it) no longer waits for an acknowledgement, and the
  /// next fetch looks at the waiting packs again.
  func retirePack(_ segmentId: String) throws {
    try store.retireSegment(segmentId)
    try store.execute("DELETE FROM metadata WHERE key=?", [Data((Self.sentOverlappingPrefix + segmentId).utf8)])
    kindWaitingQuiet = nil
  }
  /// One of this Mac's own packs that is on its way: being committed, or committed and being read back.
  private func onItsWay(_ segmentId: String?) -> Bool {
    guard let segmentId else { return false }
    return confirming.contains { $0.segment.descriptor.segmentId == segmentId }
  }
  private func wakeIncomingTurn() {
    let wake = incomingTurnWake; incomingTurnWake = nil; wake?.resume()
  }
  /// fix10 (live 0.23.7.12: 5 project-file parts per pack, ~15 a minute): every pack's upload ran a backlog turn (the
  /// release, catch-up) of at least one slice beside it, so each pack waited 10 s or more. Beside a send, a backlog turn
  /// starts at most one slice after the last one ended; a changed/hello/read event (a new arrival) still runs one at once, and the
  /// scheduler's own fetch between send steps is unchanged.
  private var lastBacklogTurnBesideSend = Date.distantPast
  #if DEBUG
  /// Tests: incoming turns that ran beside a send's upload.
  private(set) var debugIncomingTurnsBesideSend = 0
  #endif
  private func backlogTurnDue() -> Bool { Date().timeIntervalSince(lastBacklogTurnBesideSend) >= scheduledSliceSeconds }
  /// d24 U3 (24 Dec: 13,000 packs of another Mac waited, about 10 a minute were taken): with more than this many packs
  /// to take, a backlog turn beside a send goes on for `backlogShareSeconds`, also once the send's answer is in (before:
  /// one pack). The gap of a slice between two such turns stays, so sending keeps its larger part of the time; turns
  /// started by an event in between read the new arrivals only.
  static let manyWaitingPacks = 1_000
  static let backlogShare: TimeInterval = 4
  private var manyWaiting = CloudSyncEngine.manyWaitingPacks
  private var backlogShareSeconds = CloudSyncEngine.backlogShare
  func setBacklogShare(over packs: Int, seconds: TimeInterval) { manyWaiting = max(0, packs); backlogShareSeconds = max(0, seconds) }
  /// Until when the running turn beside a send may go on after the send's answer (nil: it gives way at once).
  private var besideSendShareEnd: Date?
  /// Beside a send: whether an incoming step gives way now.
  private func besideSendOver() -> Bool { outgoingNetworkFinished && (besideSendShareEnd.map { Date() >= $0 } ?? true) }
  /// Packs of kinds this Mac takes that wait here (rows for kinds it does not take never count).
  private func takeableWaiting(skipping: Set<String> = []) throws -> Int {
    let waiting = try store.kindWaitingKinds().reduce(0) { $0 + (kindsNotTaken($1.domains).isEmpty ? $1.packs : 0) }
    guard waiting > 0, !skipping.isEmpty else { return waiting }
    let skipped = try skipping.filter { try store.kindWaiting(CloudSequence(rawValue: $0)) }.count
    return max(0, waiting - skipped)
  }
  private func manyPacksWait() throws -> Bool {
    if try takeableWaiting() > manyWaiting { return true }
    return try store.releasingDevices().reduce(0) { $0 + (try store.heldRow($1)?.packs ?? 0) } > manyWaiting
  }
  private func outgoingNetwork<T: Sendable>(_ operation: @escaping @Sendable (isolated CloudSyncEngine) async throws -> T) async throws -> T {
    guard incomingTurnsAllowed else { return try await operation(self) }
    outgoingNetworkActive = true; outgoingNetworkStarted = false; outgoingNetworkFinished = false
    let id = UUID(); outgoingNetworkId = id
    let transfer = Task {
      defer { if outgoingNetworkId == id { outgoingNetworkFinished = true; wakeIncomingTurn() } }
      try Task.checkCancellation()
      if outgoingNetworkId == id { outgoingNetworkStarted = true; wakeIncomingTurn() }
      // The isolated closure stays on this actor until it issues its network request.
      // The resumed incoming owner cannot take a turn before that first suspension.
      return try await operation(self)
    }
    defer { outgoingNetworkActive = false; outgoingNetworkId = nil; transfer.cancel(); wakeIncomingTurn() }
    return try await withTaskCancellationHandler {
      // A queued hello can arrive before the outgoing task gets its first actor turn.
      // Wait for its request to start; later incoming events still run while its answer waits.
      while !outgoingNetworkStarted {
        try Task.checkCancellation()
        await withCheckedContinuation { incomingTurnWake = $0 }
      }
      // Incoming work starts from changed/hello/read events, then continues while the backlog advances.
      var requested = incomingTurnNeeded || (pullRequested && backlogTurnDue())
      incomingTurnNeeded = false
      while !outgoingNetworkFinished || requested {
        try Task.checkCancellation()
        if requested || incomingTurnNeeded || (pullRequested && backlogTurnDue()) {
          #if DEBUG
          debugIncomingTurnsBesideSend += 1
          #endif
          let many = try manyPacksWait(), withBacklog = !many || backlogTurnDue()
          requested = false; pullRequested = false; incomingTurnNeeded = false
          if many, withBacklog { besideSendShareEnd = Date().addingTimeInterval(backlogShareSeconds) }
          // The gap is counted from the END of a turn: a whole slice of sending follows each one.
          defer {
            besideSendShareEnd = nil
            if withBacklog { lastBacklogTurnBesideSend = Date() }
          }
          let before: CloudSequence = try store.value("brainSeq") ?? .zero
          let waiting = try store.kindWaitingCount()
          var incomingFailed = false
          do {
            _ = try await pullOwned(pageLimit: Self.scheduledFeedPages, slice: scheduledSliceSeconds, catchupSlice: scheduledCatchupSeconds, backlog: withBacklog)
          } catch let error as CancellationError { throw error }
          catch {
            // Sending keeps its own result; a failed incoming turn remains requested for the shared retry.
            CloudSyncDiagnostics.shared.report("fetch during send", error)
            pullRequested = true
            incomingFailed = true
          }
          let after: CloudSequence = try store.value("brainSeq") ?? .zero
          let remaining = try store.kindWaitingCount()
          if !incomingFailed, pullRequested, after > before || remaining < waiting { continue }
        }
        if outgoingNetworkFinished { break }
        // Asked for during the turn that just ended: nobody waited here then, so that wake was lost.
        if incomingTurnNeeded { continue }
        // A changed/hello event, an explicit read request, cancellation or transfer completion resumes this.
        await withCheckedContinuation { incomingTurnWake = $0 }
      }
      return try await transfer.value
    } onCancel: {
      transfer.cancel()
      Task { await self.wakeIncomingTurn() }
    }
  }
  private func recordFailure(_ error: Error, _ what: String) async throws -> CloudFailure {
    // 13 Nov blocker: never silent. One plain line per failed step (CloudSyncDiagnostics).
    // 15 Dec (SYNC-WRITES.md): silent only when this step itself was stopped; an owner's own cancellation is a failure.
    if !(error is CancellationError) || !Task.isCancelled { CloudSyncDiagnostics.shared.report(what, error) }
    try store.set("blocked", true)
    // MAC-NEXT-5: whatever failed, its work stays requested and a timed retry is armed (never a silent stop).
    pullRequested = true; sendRequested = true
    defer { armRetryNow() }
    if error is CloudSyncTransferFailure { try await budget.failed(error) }
    if error as? CloudFailure == .secretsLocked {
      // A saved-password refusal that reached here hit a MEMORY step (protected work is parked earlier).
      // Pace it with the shared back-off and retry timer, and say so on memory coverage.
      try await budget.failed(CloudFailure.unavailable)
      try store.set("memoryProtectedRefusal", "The service refused a memory upload as saved-password work; retrying with back-off.")
    }
    return error as? CloudFailure ?? .unavailable
  }
  /// Feed links live about a minute. On the first expired link, the rest of the page is read again in ONE call
  /// and every later entry uses its renewed link, instead of paying one renewal call per pack.
  private var renewedLinks: [String: CloudChangeEntry] = [:]
  /// At most eight sealed packs (2 MiB) in flight. Trust and selected kinds are checked before any fetch;
  /// decoding, the signed hash check and all adapter work still happen in the original apply order.
  static let parallelEntryDownloads = 8
  private var prefetchedEntries: [String: (CloudChangeEntry, Task<Data, Error>)] = [:]
  private var prefetchedJudgments: [String: (CloudChangeEntry, Judged)] = [:]
  private var cancelledPrefetches: [Task<Data, Error>] = []
  private func discardPrefetchedEntries() {
    for (_, task) in prefetchedEntries.values { task.cancel(); cancelledPrefetches.append(task) }
    prefetchedEntries.removeAll()
    prefetchedJudgments.removeAll()
  }
  private func prefetchEntries(_ entries: [CloudChangeEntry]) async {
    // The debug verifier is an arbitrary closure checked by openPack, so do not fetch ahead of it.
    guard case .list = trust else { return }
    // A sliced or cancelled page cannot leave eight old reads behind a new window of eight.
    let cancelled = cancelledPrefetches; cancelledPrefetches = []
    for task in cancelled { _ = await task.result }
    for entry in entries.prefix(Self.parallelEntryDownloads) {
      guard entry.storageClass == .brain, entry.deviceId != deviceId, !onItsWay(entry.segmentId),
        prefetchedJudgments[entry.seq.rawValue] == nil, let verdict = try? await judge(entry) else { continue }
      prefetchedJudgments[entry.seq.rawValue] = (entry, verdict)
      guard case .apply(let descriptor, _) = verdict,
        kindsNotTaken(descriptor.domains).isEmpty, !(prioritizingArrival && Self.waitingPriority(descriptor.domains) >= 5), descriptor.bytes > 0, descriptor.bytes <= 262_144,
        descriptor.format == "td-ops-1", descriptor.purpose.permits(entry.storageClass),
        (1...256).contains(descriptor.opCount), entry.getUrl != nil else { continue }
      guard (try? store.applied(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256)) == false else { continue }
      prefetchedEntries[entry.seq.rawValue] = (entry, Task { try await self.downloadEntryDirect(entry) })
    }
  }
  private func downloadEntry(_ entry: CloudChangeEntry) async throws -> Data {
    if let (expected, task) = prefetchedEntries.removeValue(forKey: entry.seq.rawValue) {
      guard sameEntry(expected, entry) else { task.cancel(); throw CloudFailure.checksumMismatch }
      return try await task.value
    }
    return try await downloadEntryDirect(entry)
  }
  private func downloadEntryDirect(_ entry: CloudChangeEntry) async throws -> Data {
    // Client cut 2: a pack this Mac committed and already read back byte-for-byte is not downloaded again;
    // its local ciphertext is used only when the feed entry's sequence, pack id, hash and size all match.
    if let id = entry.segmentId, let row = try store.rows("SELECT bytes,receipt FROM segments WHERE segmentId=?", [Data(id.utf8)]).first, !row[1].isEmpty {
      let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
      let receipt = try JSONDecoder().decode(CloudReceipt.self, from: row[1])
      let bytes = try CloudSyncBytes.unbase64(segment.ciphertext)
      if receipt.seq == entry.seq, segment.descriptor.sha256 == entry.sha256, Int64(bytes.count) == entry.bytes,
        CloudSyncBytes.hash(bytes) == entry.sha256 { return bytes }
    }
    let renewed = renewedLinks[entry.seq.rawValue].flatMap { sameEntry($0, entry) ? $0.getUrl : nil }
    guard let url = renewed ?? entry.getUrl else { throw CloudFailure.invalidRequest }
    do { return try await objects.download(url, maximumBytes: 262_144) }
    catch CloudSyncTransferFailure.readExpired {
      guard let seq = UInt64(entry.seq.rawValue), seq > 0 else { throw CloudFailure.invalidRequest }
      let page = try await transport.changes(after: CloudSequence(seq - 1), limit: Self.feedPageLimit)
      renewedLinks = [:]
      for fresh in page.segments { renewedLinks[fresh.seq.rawValue] = fresh }
      guard let fresh = renewedLinks[entry.seq.rawValue], sameEntry(fresh, entry), let freshURL = fresh.getUrl else { throw CloudFailure.checksumMismatch }
      return try await objects.download(freshURL, maximumBytes: 262_144)
    }
  }
  // X5: transfer reads are paced in the transport (CloudSyncTransferPacer), where the service limit lives.
  private func sameEntry(_ a: CloudChangeEntry, _ b: CloudChangeEntry) -> Bool {
    a.seq == b.seq && a.segmentId == b.segmentId && a.sha256 == b.sha256 && a.bytes == b.bytes
  }
  /// Client cut 4: the Worker allows 128 feed entries per page.
  static let feedPageLimit = 128
  private func reconcileDeviceAttempts() async throws {
    let target: String? = try store.value("deviceReconciliation")
    let foreign = try store.foreignSegments(device: deviceId)
    guard target == deviceId || !foreign.isEmpty else { return }
    // A lost ACK may already be in the feed. Verify/apply it before replacing any signed attempt.
    _ = try await pullOwned()
    var protectedWaiting = false, offset = 0
    while true {
      let old = try store.foreignSegments(device: deviceId, offset: offset)
      if old.isEmpty { break }
      var retired = 0
      for (segment, _) in old {
        if segment.descriptor.storageClass == .secrets {
          let state = await secretsContent?.state(storageClass: .secrets)
          let protectedCursor: CloudSequence = try store.value("secretsSeq") ?? .zero
          let reconciledHead: CloudSequence = try store.value("brainSeq") ?? .zero
          if state?.available != true || protectedCursor < reconciledHead { protectedWaiting = true; continue }
        }
        // Keep the old encrypted attempt for audit/recovery. Its immutable operation IDs remain queued.
        try retirePack(segment.descriptor.segmentId)
        retired += 1
      }
      offset += old.count - retired
      if old.count < 64 { break }
    }
    if !protectedWaiting { try store.execute("DELETE FROM metadata WHERE key=?", [Data("deviceReconciliation".utf8)]) }
  }
  /// Snapshot files whose protected upload was refused during bootstrap may be unattributed to any
  /// operation (opaque producer pages). They go up before any protected segment can reference them.
  /// Round 6 S4: the waiting files are listed by id in `protectedWaitingFiles`, outside the setup's staging rows
  /// (which go when setup ends), and launch reconciliation keeps their bytes until they are sent.
  private func sendWaitingProtectedSnapshotFiles() async throws {
    guard (try store.value("protectedSnapshotFilesWaiting") as Bool?) == true else { return }
    let waiting: [String] = try store.value("protectedWaitingFiles") ?? []
    var refs: [CloudBlobRef] = []
    for id in waiting {
      if let row = try store.rows("SELECT descriptor FROM objects WHERE blobId=? AND (receipt IS NULL OR length(receipt)=0)", [Data(id.utf8)]).first {
        refs.append(try JSONDecoder().decode(CloudBlobRef.self, from: row[0]))
      }
    }
    try await sendObjects(refs.filter { $0.storageClass == .secrets })
    for key in ["protectedSnapshotFilesWaiting", "protectedWaitingFiles"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
  }
  private func noteWaitingProtectedFiles(_ refs: [CloudBlobRef]) throws {
    let old: [String] = try store.value("protectedWaitingFiles") ?? []
    try store.set("protectedWaitingFiles", Array(Set(old).union(refs.filter { $0.storageClass == .secrets }.map(\.blobId))).sorted())
    try store.set("protectedSnapshotFilesWaiting", true)
    try store.set("protectedSendFailure", "Saved passwords are waiting to upload.")
  }
  /// A service refusal of saved-password work is paced: no protected attempt before `protectedRetryAt`,
  /// doubling from one minute to six hours per consecutive refusal; any protected success resets it.
  private func protectedRefused() throws {
    let streak = ((try store.value("protectedRetryStreak") as Int?) ?? 0) + 1
    try store.set("protectedRetryStreak", min(streak, 64))
    try store.set("protectedRetryAt", CloudSyncBytes.now() + min(21_600_000, Int64(60_000) << Int64(min(streak - 1, 20))))
    try store.set("protectedSendFailure", "Saved passwords are waiting to upload.")
  }
  private func protectedSucceeded() throws {
    for key in ["protectedRetryStreak", "protectedRetryAt"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
  }
  private func protectedPaced() throws -> Bool {
    ((try store.value("protectedRetryAt") as Int64?) ?? 0) > CloudSyncBytes.now()
  }
  /// After "Start new saved passwords" elsewhere (a newer secrets epoch), saved-password work sealed under an
  /// older key can never be opened by any device: its packs are retired and its records leave the send queue
  /// (state 'retired', kept with a reason, reported), never sent and never blocking what is queued behind them.
  private func retireOlderEpochProtected(currentEpoch: Int) async throws {
    guard currentEpoch > 0, !secretsDomains.isEmpty else { return }
    for row in try store.rows("SELECT segments.segmentId,segments.bytes FROM segments LEFT JOIN segment_bindings b ON b.segmentId=segments.segmentId WHERE segments.receipt IS NULL AND coalesce(b.retired,0)=0") {
      let segment = try JSONDecoder().decode(CloudSegment.self, from: row[1])
      if segment.descriptor.storageClass == .secrets, segment.descriptor.keyEpoch < currentEpoch { try store.retireSegment(segment.descriptor.segmentId) }
    }
    // s54: only what entered the queue since the last look (`CloudSyncStore.EpochCheck`); a failure leaves it to be looked at.
    let check = store.toCheckEpoch(currentEpoch, domains: secretsDomains)
    guard check.whole || !check.added.isEmpty else { return }
    var older: [CloudOperation] = []
    for bytes in try store.queuedToCheckEpoch(check) {
      quietReads.epoch += 1
      let op = try JSONDecoder().decode(CloudOperation.self, from: bytes)
      if try decodeEnvelope(CloudSyncCanonical.encode(op.payload)).epoch < currentEpoch { older.append(op) }
    }
    guard !older.isEmpty else { store.checkedEpoch(check); return }
    try store.transaction {
      for op in older {
        try store.execute("UPDATE outbox SET state='retired' WHERE opId=?", [Data(op.opId.utf8)])
        store.forgetMeasured()
        try store.execute("INSERT OR REPLACE INTO retired_sends(opId,reason,retiredAt) VALUES (?,?,CAST(? AS INTEGER))",
          [Data(op.opId.utf8), Data("Sealed with an older saved-password key; the new key replaces it.".utf8), Data(String(CloudSyncBytes.now()).utf8)])
      }
    }
    store.checkedEpoch(check)
  }
  /// 14 Dec (SYNC-DRAIN.md, Decker): this Mac's queued records of one kind whose record id `leftOut` names are never sent
  /// (an AI app's own bin and cache copies: 35,600 of them, 1.13 GB, were queued on the MacBook). They leave the queue as
  /// 'left-out'; nothing is deleted, no removal is made and nothing in the Cloud changes (`CloudSyncStore.leaveOut`).
  @discardableResult
  /// fix12: a leave-out rule naming whole files by their record id, whose parts are "<id>/part/<n>".
  public static func filesAndTheirParts(_ ids: Set<String>) -> @Sendable (String) -> Bool {
    { recordId in ids.contains(recordId.components(separatedBy: "/part/")[0]) }
  }
  public func leaveOutQueued(domain: String, where leftOut: @escaping @Sendable (String) -> Bool) async throws -> Int {
    try store.leaveOut(domain: domain, leftOut)
  }
  /// 14 Dec (SYNC-UPLOADER.md, B): for the AI-files arrival step. nil: pack `seq` never waited for its kind (an
  /// ordinary arrival). Otherwise: whether a LATER waiting pack holding `domain`, of kinds taken here now (the ones
  /// `retryKindWaiting` releases), still waits. `seq` nil: whether any such pack waits at all.
  public func backlogWaits(after seq: CloudSequence?, domain: String) throws -> Bool? {
    if let seq, try !store.kindWaiting(seq) { return nil }
    return try store.kindWaitingHolds(domain, after: seq.flatMap { UInt64($0.rawValue) } ?? 0,
      skipping: pendingOwnFeedSequences()) { kindsNotTaken($0).isEmpty }
  }
  /// The project-folder owner has joined or chosen to receive files again.
  public func projectFilesJoined() {
    projectHeadsReadPending = true; projectHeadsPublishNeeded = true; lastProjectHeadsGeneration = nil; projectHeadsQuietUntil = 0
    projectHeadsUnavailable = false; projectHeadsPublishRetryAt = 0; projectHeadsPublishAttempts = 0; projectHeadsReadFailure = nil
  }
  /// Kinds every other record may name: sent first (G).
  static let sentFirstDomains: Set<String> = ["projects", "agents"]
  /// 0.23.6 (Asad, 23 Nov: "why its not syncing properly from this mac"): pieces of his project folders go up LAST.
  /// 0.23.3 queued 211,000 of them (9 GB) before his newer memory notes, chats, settings, tasks and saved passwords,
  /// and the queue goes in row order, so those waited days behind them. Everything else is sent first, every pack.
  static let sentLastDomains: Set<String> = [CloudBrainFilesFormat.domain("I26")]
  /// fix9 C79/C91 (22 Dec: 6,100 app-chat file parts, 256 MB, held his memory notes and messages about 3 hours): the
  /// parts of every other file kind go up after his records and before project folders. Records are small and come
  /// one by one, so a pack with room still fills with file parts.
  static let sentAfterRecordsDomains: Set<String> = Set(CloudBrainFilesFormat.engineRows.map(CloudBrainFilesFormat.domain))
    .subtracting(sentLastDomains)
  /// 0.23.6 (CPU): a project-folder piece is ~41 KB as queued, so a sealed pack holds about 5. Reading 256 of them for
  /// each pack decoded 10.6 MB of JSON to send 5; 16 are read first and the full 256 only when they are small.
  static let sentLastFirstRead = 16
  /// 0.23.6: one send step ends after a minute while more waits (it is asked again at once), so the fetch of his other
  /// devices' changes and every other Cloud step get their turn. Before, ONE step ran until the whole backlog was sent:
  /// the Mac mini fetched nothing from 20 Nov 04:32 on and "Sync now" said "busy with another Cloud step".
  static let sendSliceMilliseconds: Int64 = 60_000
  var sendSlice = CloudSyncEngine.sendSliceMilliseconds
  /// Tests end a send step after one pack.
  func setSendSlice(_ milliseconds: Int64) { sendSlice = milliseconds }
  private var sentRecords = 0, sentPacks = 0
  /// 0.23.6: the last send step ended by its slice (more waits); the next one continues its log lines and counts.
  private var sendSliceEnded = false
  private var sendingSince = Date()
  private func flushOwned() async throws -> [CloudReceipt] {
    // Sending paused after three refusals in a row: wait for the timed retry (pulls go on).
    if ((try store.value("sendStoppedUntil") as Int64?) ?? 0) > CloudSyncBytes.now() { return [] }
    // C: one line when sending starts and one when it ends (numbers only); a step that goes on after its slice is
    // the same sending (0.23.6), so it writes no new pair of lines.
    let continuing = sendSliceEnded
    sendSliceEnded = false
    let queued = try store.queuedCount()
    if !continuing { sentRecords = 0; sentPacks = 0; sendingSince = Date() }
    if queued > 0, !continuing { stateLine("sending", "sending started: \(queued) records queued") }
    defer {
      if sentPacks > 0, !sendSliceEnded { stateLine("sent", "sending finished: \(sentRecords) records in \(sentPacks) packs, \(Int(Date().timeIntervalSince(sendingSince).rounded())) s") }
    }
    return try await flushQueue()
  }
  /// 15 Dec 2026 (MacBook; SYNC-DRAIN.md, Part 1): this Mac's own pack, just acknowledged and read back byte for byte, is
  /// the very next position of the feed: it is settled here as the fetch would settle it (`settleOwnReleasedPack`,
  /// `settleOwnSentPack`: from what this Mac kept, no download, no adapter), so sending never puts this Mac behind.
  /// Only the next position, never past one that was not read; anything else is left to the fetch, as before.
  private func settleIfNext(_ entry: CloudChangeEntry, _ descriptor: CloudSegmentDescriptor) {
    guard descriptor.storageClass == .brain, !brainDomains.isEmpty else { return }
    do {
      guard let position: CloudSequence = try store.value("brainSeq"), let n = UInt64(position.rawValue), n < UInt64.max,
        entry.seq == CloudSequence(n + 1) else { return }
      if try store.settleOwnReleasedPack(seq: entry.seq, segmentId: descriptor.segmentId, sha256: descriptor.sha256,
                                         committedAt: entry.createdAt, cursorKey: "brainSeq") { return }
      _ = try store.settleOwnSentPack(seq: entry.seq, segmentId: descriptor.segmentId, sha256: descriptor.sha256,
                                      committedAt: entry.createdAt, cursorKey: "brainSeq")
    } catch { _ = CloudSyncDiagnostics.shared.report("send: settling this Mac's own sent pack", error) }
  }
  /// 0.23.6: the queue read of one pack: projects and agents, then everything else of his, then project folders.
  /// fix12 (24 Dec, 0.23.7.13: 25,400 queued parts of one kind sat ahead of his 6,600 project-file parts and of his
  /// memory, which go in row order within a tier): a kind other than memory with this many records waiting is a
  /// one-time backlog. It leaves its tier and shares the last one with project folders, a pack each in turn.
  static let bulkQueuedRows = 512
  private var sharedTurn = 0
  /// A backlog stays one until its last record went up (else its last 511 would again go ahead of project folders).
  private var bulkDomains: Set<String> = []
  func nextPending(_ sendableDomains: Set<String>) throws -> [CloudOperation] {
    let firstKinds = sendableDomains.intersection(Self.sentFirstDomains)
    if !firstKinds.isEmpty {
      let first = try store.pending(limit: 256, domains: firstKinds, deviceId: deviceId, sendable: true, skippingSegments: confirmingIds)
      if !first.isEmpty { return first }
    }
    // Only "any" and "more than `bulkQueuedRows`" are asked below.
    let counts = try store.queuedCounts(upTo: Self.bulkQueuedRows + 1)
    bulkDomains = bulkDomains.filter { (counts[$0] ?? 0) > 0 }
      .union(counts.filter { $0.value >= Self.bulkQueuedRows && !$0.key.hasPrefix("brain/memory/") }.keys)
    let bulk = bulkDomains.intersection(sendableDomains).subtracting(firstKinds)
    let lastKinds = sendableDomains.intersection(Self.sentLastDomains.union(Self.sentBehindDomains)).union(bulk)
    let fileKinds = sendableDomains.intersection(Self.sentAfterRecordsDomains).subtracting(lastKinds)
    let records = sendableDomains.subtracting(lastKinds).subtracting(fileKinds)
    let tiers = [records, fileKinds].filter { !$0.isEmpty }
    if lastKinds.isEmpty, tiers.count <= 1 { return try pendingForOnePack(sendableDomains) }
    for tier in tiers {
      guard try store.hasQueued(domains: tier) else { continue }
      let next = try pendingForOnePack(tier)
      if !next.isEmpty { return next }
    }
    // The last tier: project folders and every one-time backlog, one pack each in turn (never one behind the other).
    // d24 U1: while more than `bulkQueuedRows` project-file parts wait they take the turns of every other one-time
    // backlog (a backlog of his chats keeps its own turn, and his records and small kinds went ahead above).
    let shared = lastKinds.filter { (counts[$0] ?? 0) > 0 }.sorted()
    let parts = Self.sentLastDomains.reduce(0) { $0 + (counts[$1] ?? 0) }
    // The Code backup waits behind them all (`sentBehindDomains`).
    let ahead = shared.filter { domain in
      !Self.sentBehindDomains.contains(domain)
        && (parts <= Self.bulkQueuedRows || Self.sentLastDomains.contains(domain) || Self.carriesChats(domain))
    }
    for group in [ahead, shared.filter { !ahead.contains($0) }] where !group.isEmpty {
      for step in 0..<group.count {
        let at = (sharedTurn + step) % group.count
        let next = try pendingLast([group[at]])
        if !next.isEmpty { sharedTurn = (at + 1) % group.count; return next }
      }
    }
    return []
  }
  /// d24: the Code backup's copies go up after his memory, chats and project files (its record names large files; it
  /// stood among his records and went before the chats' file parts and the project files).
  static let sentBehindDomains: Set<String> = ["backup"]
  /// The kinds that carry his chats (as `waitingPriority` names them).
  static func carriesChats(_ domain: String) -> Bool {
    ["brain/files/i08", "brain/files/i20", "sessions", "chats"].contains(domain) || domain.hasPrefix("conversations")
  }
  /// The read of one pack of a last-tier kind: 16 first, the full 256 only when they are small (0.23.6 CPU).
  private func pendingLast(_ kinds: Set<String>) throws -> [CloudOperation] {
    // Small pieces (small files): read on so a pack is filled as before.
    try store.pendingForPack(first: Self.sentLastFirstRead, enough: 2 * Self.packSealedBytes, most: brainPackPlainCap, oneKind: false,
                             domains: kinds, deviceId: deviceId, skippingSegments: confirmingIds)
  }

  /// 15 Dec 2026 (MacBook, SYNC-CPU.md): an AI file is ~39 KB as queued, so a pack takes 5 to 40 of them, while 256 (10 MB
  /// of JSON) were read and decoded for every pack. 32 are read first; when the first kind among them already holds far
  /// more than one pack can carry, they are enough, otherwise the read goes on as before so a pack is filled.
  static let sentFirstRead = 32
  private func pendingForOnePack(_ domains: Set<String>) throws -> [CloudOperation] {
    try store.pendingForPack(first: Self.sentFirstRead, enough: 4 * Self.packSealedBytes, most: brainPackPlainCap, oneKind: true,
                             domains: domains, deviceId: deviceId, skippingSegments: confirmingIds)
  }
  /// d24 U2: only project-file parts and one-time backlogs overlap (`packsInFlight`), and only packs without files of their own;
  /// every other pack is read back before anything else goes, as before.
  private func overlaps(_ descriptor: CloudSegmentDescriptor) -> Bool {
    packsInFlight > 1 && descriptor.storageClass == .brain && !descriptor.domains.isEmpty
      && Self.sentLastDomains.union(bulkDomains).isSuperset(of: descriptor.domains)
  }
  /// A cloud ACK alone is not byte-recovery proof: the immutable segment is read back and compared. Nothing is written.
  private func readBack(_ segment: CloudSegment, _ receipt: CloudReceipt) async throws -> CloudChangeEntry {
    // A receipt is never at sequence 0; refuse it instead of trapping on the subtraction.
    guard let committed = UInt64(receipt.seq.rawValue), committed > 0 else { throw CloudFailure.checksumMismatch }
    let entry = try await listed(segment.descriptor.segmentId, committed)
    // The Cloud took this pack long ago (its answer never came here, this Mac was away) and has cleared it since: only
    // replaced versions of project files go that way. Nothing is left to read back, and its receipt says it was taken.
    if entry.seq == receipt.seq, entry.isClearedPosition, segment.descriptor.domains == ["project-folders"] { return entry }
    guard entry.seq == receipt.seq, entry.segmentId == segment.descriptor.segmentId,
      entry.sha256 == segment.descriptor.sha256, entry.getUrl != nil else { throw CloudFailure.checksumMismatch }
    let bytes = try await downloadEntryDirect(entry)
    guard bytes == (try CloudSyncBytes.unbase64(segment.ciphertext)) else { throw CloudFailure.checksumMismatch }
    return entry
  }
  /// s31: the feed entry of a pack this Mac just sent. The question takes its turn in the same line as the uploads, so one
  /// answer usually names the packs sent after it too; they do not ask again. Without this every pack cost two turns.
  private func listed(_ id: String, _ committed: UInt64) async throws -> CloudChangeEntry {
    while true {
      if let entry = listedPacks.removeValue(forKey: id) { return entry }
      if let listing { try await listing.value; try Task.checkCancellation(); continue }
      let asked = Task {
        defer { listing = nil }
        let page = try await transport.changes(after: CloudSequence(committed - 1), limit: packsInFlight)
        let mine = Set(confirmingIds)
        for entry in page.segments { if let id = entry.segmentId, mine.contains(id) { listedPacks[id] = entry } }
        // A cleared position names no pack: it answers only for the pack whose own receipt has this very position.
        if let first = page.segments.first, first.seq == CloudSequence(committed), first.isClearedPosition { listedPacks[id] = first }
      }
      listing = asked
      try await asked.value
      guard let entry = listedPacks.removeValue(forKey: id) else { throw CloudFailure.checksumMismatch }
      return entry
    }
  }
  /// Waits for the answer to the upload of pack `index` (every one before it has its receipt). False: the service refused it
  /// for good, and it is no longer on its way. While it waits, this Mac's incoming turns run.
  private func uploadAnswered(_ index: Int) async throws -> Bool {
    let sent = confirming[index]
    if sent.receipt != nil { return true }
    let receipt: CloudReceipt
    do {
      receipt = try await outgoingNetwork { _ in
        try await withTaskCancellationHandler { try await sent.upload.value } onCancel: { sent.upload.cancel() }
      }
    } catch CloudFailure.remote(let detail) where !detail.retryable && CloudSyncTransport.packOnlyCodes.contains(detail.code) {
      // The packs before it were taken: they finish first, so they also end a row of refusals.
      for _ in 0..<index { finished += [try await confirmFirst()].compactMap { $0 } }
      confirming.removeFirst()
      try packRefused(sent.segment, ids: sent.ids, detail)
      return false
    } catch { uploadFailed = sent.id; throw error }
    // Whatever stops this Mac from here on leaves the pack as it is: sent again under its own id, never settled on the way out.
    do {
      // The authenticated receipt states the service's commit time: learn the service clock from it.
      if sent.tellsTime { try CloudSyncServiceClock.observe(store, serverTime: receipt.receipt.committedAt, sentAt: sent.sentAt, receivedAt: CloudSyncBytes.now()) }
      try fault(.afterCommit)
      guard let at = confirming.firstIndex(where: { $0.id == sent.id }) else { throw CloudFailure.unavailable }
      confirming[at].receipt = receipt
    } catch { uploadFailed = sent.id; throw error }
    return true
  }
  /// Packs acknowledged by `uploadAnswered` on its way (`sendQueue` hands them back with the others).
  private var finished: [CloudReceipt] = []
  /// The pack whose upload ended this send: nothing sent after it is acknowledged before it.
  private var uploadFailed: String?
  /// This send already ended by a row of refusals: the ones beside them say the same thing, once.
  private var stopRaised = false
  /// Refusals for good in a row; a pack that went through starts it again.
  private var refusedInARow = 0
  /// Several records: send each alone to find the one the service refuses. One record: park it (kept, reported, retried
  /// later) so the records behind it go on. Three refused packs in a row look like a general refusal (round 5 M3): stop,
  /// record an account failure and leave everything else QUEUED, not parked.
  private func packRefused(_ segment: CloudSegment, ids: [String], _ detail: CloudErrorDetail) throws {
    try retirePack(segment.descriptor.segmentId)
    guard !stopRaised else { throw CloudFailure.remote(detail) }
    refusedInARow += 1
    if refusedInARow >= 3 {
      stopRaised = true
      // Round 6 S1: the stop retries by itself, one minute doubling to six hours; no person needed.
      let streak = ((try store.value("sendStopStreak") as Int?) ?? 0) + 1
      try store.set("sendStopStreak", min(streak, 64))
      try store.set("sendStoppedUntil", CloudSyncBytes.now() + Self.parkedGap(streak - 1))
      try store.set("sendStopped", "The service refused three uploads in a row (\(detail.code)); sending paused, edits stay queued and are retried automatically.")
      throw CloudFailure.remote(detail)
    }
    if ids.count > 1 { for id in ids { try store.set("send-alone:" + id, true) } }
    else if let id = ids.first, let row = try store.rows("SELECT bytes FROM records WHERE opId=?", [Data(id.utf8)]).first {
      try parkSend(JSONDecoder().decode(CloudOperation.self, from: row[0]), reason: "The service refused this edit (\(detail.code)); it is kept here and retried later.")
    }
  }
  /// Waits for the read-back of the OLDEST pack on its way and only then acknowledges it, so packs are acknowledged
  /// strictly in the order they were sent. nil: the service refused that pack for good.
  private func confirmFirst() async throws -> CloudReceipt? {
    guard try await uploadAnswered(0) else { return nil }
    let sent = confirming[0]
    guard let receipt = sent.receipt else { throw CloudFailure.unavailable }
    do {
      let entry = try await withTaskCancellationHandler { try await sent.readBack.value } onCancel: { sent.readBack.cancel() }
      try settleSent(sent.segment, ids: sent.ids, receipt: receipt, entry: entry)
    } catch { confirmFailed = true; throw error }
    confirming.removeFirst()
    refusedInARow = 0
    return receipt
  }
  private func confirmAll() async throws -> [CloudReceipt] {
    var receipts: [CloudReceipt] = []
    while !confirming.isEmpty {
      if let receipt = try await confirmFirst() { receipts.append(receipt) }
      receipts = finished + receipts; finished = []
    }
    return receipts
  }
  /// A send that ends by an error: packs committed before the failing step still finish in order (their read-back goes on);
  /// after a cancelled send or a failed read-back nothing more is acknowledged, and no read-back is left running. What is
  /// not acknowledged stays queued and goes again under the same pack id, which the Cloud answers with the same receipt.
  private func endConfirming(after error: Error) async {
    if !confirmFailed, !(error is CancellationError), !Task.isCancelled {
      do { while let first = confirming.first, first.id != uploadFailed { _ = try await confirmFirst() } }
      catch { _ = CloudSyncDiagnostics.shared.report("send: reading back a sent pack", error) }
    }
    let left = confirming
    confirming = []
    for pack in left { pack.upload.cancel(); pack.readBack.cancel() }
    listing?.cancel()
    for pack in left { _ = await pack.upload.result; _ = await pack.readBack.result }
    listedPacks = [:]; finished = []
  }
  private func flushQueue() async throws -> [CloudReceipt] {
    confirmFailed = false; uploadFailed = nil; stopRaised = false; listedPacks = [:]; finished = []
    do { return try await sendQueue() }
    catch { await endConfirming(after: error); throw error }
  }
  /// One pack that the Cloud holds byte for byte: acknowledged and settled on this Mac.
  /// s31 (26 Dec, measured): in ONE save. Eight saves followed each other here, each written through to the disk. A stop in
  /// the middle now leaves the pack waiting as a whole: it goes again under its own id and gets the same receipt.
  private func settleSent(_ segment: CloudSegment, ids: [String], receipt: CloudReceipt, entry: CloudChangeEntry) throws {
    try store.transaction { try settleSentInOneSave(segment, ids: ids, receipt: receipt, entry: entry) }
    sentRecords += ids.count; sentPacks += 1
  }
  private func settleSentInOneSave(_ segment: CloudSegment, ids: [String], receipt: CloudReceipt, entry: CloudChangeEntry) throws {
    try store.acknowledge(segment, ids: ids, receipt: receipt)
    // Its feed position may already have been passed while this HTTP ACK
    // was outstanding. Settle locally without replay or rewinding either cursor.
    if try store.kindWaiting(entry.seq), try store.settleOwnSentPack(seq: entry.seq,
      segmentId: segment.descriptor.segmentId, sha256: segment.descriptor.sha256,
      committedAt: entry.createdAt, cursorKey: "none") {
      try store.dropKindWaiting(entry.seq)
      try store.execute("DELETE FROM metadata WHERE key=?", [Data((Self.pendingOwnFeedPrefix + entry.seq.rawValue).utf8)])
      ownListedUnsettled.remove(entry.seq.rawValue)
      ownListedQuietAt = nil
    }
    settleIfNext(entry, segment.descriptor)
    for key in ["sendStopStreak", "sendStoppedUntil", "sendStopped"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
    try store.transaction {
      for mark in ["sent-once:", Self.sentOverlappingPrefix] {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data((mark + segment.descriptor.segmentId).utf8)])
      }
      for id in ids {
        try store.execute("DELETE FROM parked_sends WHERE opId=?", [Data(id.utf8)])
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(("send-alone:" + id).utf8)])
      }
    }
    if segment.descriptor.storageClass == .secrets { try protectedSucceeded() }
    let knownHead: CloudSequence = try store.value("headSeq") ?? .zero
    try store.set("headSeq", max(knownHead, receipt.headSeq))
  }
  private func sendQueue() async throws -> [CloudReceipt] {
    try await reconcileDeviceAttempts()
    try retryParkedSends(force: launchSendRetryPending)
    launchSendRetryPending = false
    // This Mac's own baseline still going up: its setup files first, then its records as the ordinary queue.
    try await sendFeedBaselineFiles()
    // After a timed stop, ONE more refusal stops again (longer wait) instead of parking a record that the
    // service would refuse for any record.
    refusedInARow = ((try store.value("sendStopStreak") as Int?) ?? 0) > 0 ? 2 : 0
    if let state = await secretsContent?.state(storageClass: .secrets), state.available { try await retireOlderEpochProtected(currentEpoch: state.epoch) }
    var receipts: [CloudReceipt] = []
    var protectedWait = try protectedPaced()
    let sliceStarted = CloudSyncBytes.now()
    // 13 Dec (SYNC-PARK.md): the kinds whose pack is held now; their packs and records wait, every other kind goes.
    var heldDomains = try heldPackDomains()
    while true {
      let protectedState = await secretsContent?.state(storageClass: .secrets)
      let allowSecrets = protectedState?.available == true && !protectedWait
      // 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): both queue reads below (a pack waiting to be committed, the next records to
      // pack) only return queued records. With none queued they still read the packs table and the outbox from disk at
      // every step; now one row of the waiting-rows index says so first, and both are skipped. Same answers.
      let queued = try store.hasQueued()
      if queued { quietReads.queue += 1 }
      if queued, let (segment, ids) = try store.unacknowledged(allowSecrets: allowSecrets, deviceId: deviceId, skippingDomains: heldDomains, skippingSegments: confirmingIds).first {
        // Retrying a sealed segment does not require opening its content again.
        let operations = try ids.map { id -> CloudOperation in
          guard let row = try store.rows("SELECT bytes FROM records WHERE opId=?", [Data(id.utf8)]).first else { throw CloudFailure.unavailable }
          return try JSONDecoder().decode(CloudOperation.self, from: row[0])
        }
        let refs = try store.fileReferences(for: ids) + CloudSyncSealedFile.references(in: operations)
        var unique: [String: CloudBlobRef] = [:]
        for ref in refs {
          if let previous = unique[ref.blobId], previous != ref { throw CloudFailure.idReused }
          unique[ref.blobId] = ref
        }
        let overlapping = unique.isEmpty && overlaps(segment.descriptor)
        // At most `packsInFlight` - 1 earlier packs are still being read back while this one goes up.
        while confirming.count >= (overlapping ? packsInFlight : 1) {
          let receipt = try await confirmFirst()
          receipts += finished + [receipt].compactMap { $0 }; finished = []
        }
        // s31: nor more than `uploads.allowed` - 1 uploads without an answer, and none that has something in common with it.
        let touched = PackTouches(operations)
        while let waiting = confirming.firstIndex(where: { $0.receipt == nil }),
          !overlapping || confirming.count - waiting >= uploads.allowed || !confirming[waiting...].allSatisfy({ $0.touched.apart(from: touched) }) {
          _ = try await uploadAnswered(waiting)
          receipts += finished; finished = []
        }
        fileUploadStarted = false
        do {
          if segment.descriptor.storageClass == .secrets { try await sendWaitingProtectedSnapshotFiles() }
          let dependencies = unique.values.sorted(by: { $0.blobId < $1.blobId })
          for ref in dependencies {
            if try store.rows("SELECT blobId FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).isEmpty { _ = try await sealedFile(ref, sourceId: operations.first?.source.sourceId ?? "") }
          }
          try await sendObjects(dependencies)
        } catch CloudFailure.secretsLocked where segment.descriptor.storageClass == .secrets {
          // Only saved-password work waits; memory segments behind it continue in this same flush.
          protectedWait = true
          try protectedRefused()
          continue
        } catch let failure as CloudFailure where failure == .unavailable && fileUploadStarted && Self.holdableDomains.isSuperset(of: segment.descriptor.domains) {
          // 13 Dec (SYNC-PARK.md): a Code backup pack whose files did not go up (slow or dropping link). From its
          // third failed try in a row it waits, and the records of every other kind go up in this same step.
          // A plain outage (its "prepare" request already fails, no upload began) is not counted (review F1).
          guard try notePackFailure(segment) else { throw failure }
          // Review F2: the held try's reason is written too (the step itself may end well and clear it).
          CloudSyncDiagnostics.shared.report("send", failure)
          heldDomains.formUnion(segment.descriptor.domains)
          continue
        }
        // Its files went up: a held Code backup pack's count of failed tries starts again.
        if Self.holdableDomains.isSuperset(of: segment.descriptor.domains) { try clearPackFailures(segment.descriptor.segmentId) }
        // Round 6 M2: the clock learns only from a pack's FIRST send. A retried commit (lost answer, crash) gets
        // the first commit's receipt back with its old time, which must not be taken as "now". The mark is
        // durable before the first attempt.
        let sentOnceKey = "sent-once:" + segment.descriptor.segmentId
        let firstSend = (try store.value(sentOnceKey) as Bool?) != true
        if firstSend || overlapping {
          try store.transaction {
            if firstSend { try store.set(sentOnceKey, true) }
            if overlapping { try store.set(Self.sentOverlappingPrefix + segment.descriptor.segmentId, true) }
          }
        }
        let sentAt = CloudSyncBytes.now()
        let tellsTime = firstSend && confirming.allSatisfy { $0.receipt != nil }
        let underWay = 1 + confirming.count { $0.receipt == nil }
        let upload = Task { try await commit(segment, underWay: underWay) }
        // A cloud ACK alone is not byte-recovery proof: `readBack` reads the segment back, `confirmFirst` acknowledges it.
        confirming.append(.init(segment: segment, ids: ids, receipt: nil, upload: upload,
          readBack: Task { try await self.readBack(segment, try await upload.value) }, touched: touched, sentAt: sentAt, tellsTime: tellsTime))
        // Everything that may not have another upload beside it is answered before anything else is done, as always.
        if !overlapping || uploads.allowed == 1 || !touched.sideBySide {
          do {
            guard try await uploadAnswered(confirming.count - 1) else { receipts += finished; finished = []; continue }
          } catch CloudFailure.secretsLocked where segment.descriptor.storageClass == .secrets {
            // The service refuses protected writes for this device right now; memory continues.
            confirming.removeLast()
            uploadFailed = nil
            protectedWait = true
            try protectedRefused()
            continue
          }
        }
        // 0.23.6: a minute of sending is one step; the rest is asked for again at once, after a fetch.
        if !overlapping || CloudSyncBytes.now() - sliceStarted >= sendSlice { receipts += try await confirmAll() }
        if confirming.isEmpty, CloudSyncBytes.now() - sliceStarted >= sendSlice, try store.hasQueued() {
          sendSliceEnded = true; sendRequested = true; pullRequested = true
          return receipts
        }
        continue
      }
      let sendableDomains = (allowSecrets ? brainDomains.union(secretsDomains) : brainDomains).union([Self.coverageDomain]).subtracting(heldDomains)
      // G (13 Nov): projects and agents go up before anything else queued (memory names them): a joining Mac then
      // knows a project before its memory arrives, instead of keeping tens of thousands of rows waiting for it.
      // 0.23.6: project-folder pieces after everything else (`nextPending`).
      var pending: [CloudOperation] = []
      if queued { pending = try nextPending(sendableDomains) }
      if pending.isEmpty, !confirming.isEmpty {
        // Everything else went up: the last packs are read back and acknowledged, then the queue is looked at once more.
        receipts += try await confirmAll()
        continue
      }
      if pending.isEmpty {
        guard !protectedWait, allowSecrets else { return receipts }
        // Setup files whose protected upload was refused go up even when no protected pack is queued.
        do { try await sendWaitingProtectedSnapshotFiles() }
        catch CloudFailure.secretsLocked { try protectedRefused(); return receipts }
        // Everything this flush could send went out, saved passwords included: the send warning is over.
        try store.execute("DELETE FROM metadata WHERE key=?", [Data("protectedSendFailure".utf8)])
        return receipts
      }
      // One domain per live segment gives the existing writer a single transactional unit.
      let first = pending[0]
      var batch: [CloudOperation] = []
      // A canonical array is 2 + sum(record bytes) + (n - 1) commas: keep a running total and encode the
      // pack once. Packs group one domain (Decker, round 4): order is exact WITHIN a domain; there is no
      // cross-domain order, and adapters resolve a reference that arrives before its target late.
      var batchBytes = 2
      // A record that can never be sent (larger than one pack, e.g. queued by an older build) is parked, not
      // retried at the head of the queue for ever.
      if try CloudSyncCanonical.encode(first).count > CloudWire.maximumRecordBytes {
        try parkSend(first, reason: "This edit is larger than one upload can carry; it is kept here.")
        continue
      }
      let firstAlone: Bool = try store.value("send-alone:" + first.opId) ?? false
      let storageClass: CloudStorageClass = secretsDomains.contains(first.domain) ? .secrets : .brain
      // Mac-next 2 (d): a memory pack is filled up to the service's own rule (256 records, 256 KiB sealed), measured
      // on the SEALED bytes after compression; the old 180,000 plain-byte cap made the owner's first copy ~800 packs
      // instead of ~225. Up to 180,000 plain bytes always fits sealed (the old guarantee), so a pack is only ever made
      // smaller than before when compression did not help. Saved-password packs keep the old plain cap.
      let plainCap = storageClass == .brain ? brainPackPlainCap : Self.compatiblePackPlainBytes
      let mine = firstAlone ? [first] : pending.filter { $0.domain == first.domain }
      var sizes: [Int] = []
      /// Takes the next records in queue order while they fit `cap`; never passes one over.
      func fill(_ cap: Int) throws {
        while batch.count < min(256, mine.count) {
          let op = mine[batch.count]
          if !batch.isEmpty, (try store.value("send-alone:" + op.opId) as Bool?) == true { return }
          let added = try CloudSyncCanonical.encode(op).count + (batch.isEmpty ? 0 : 1)
          if batchBytes + added > cap { return }
          batch.append(op); batchBytes += added; sizes.append(added)
        }
      }
      // s30 (25 Dec): file pieces do not compress, so every pack was encoded and sealed twice, the first time with 16
      // pieces to find that five fit. How the last pack of this kind sealed says where to stop.
      let share = storageClass == .brain ? sealedShare[first.domain] : nil
      let firstCap = share.map { min(plainCap, max(Self.compatiblePackPlainBytes, Int(Double(Self.packSealedBytes) * 0.99 / $0))) } ?? plainCap
      try fill(firstCap)
      guard !batch.isEmpty else { throw CloudFailure.unsupportedFormat }
      var plain = try CloudSyncPack.encode(batch)
      guard plain.count == batchBytes else { throw CloudFailure.unsupportedFormat }
      var id = UUID().uuidString.lowercased()
      let request = UUID().uuidString.lowercased()
      try validateClasses(batch)
      let contentPort = try port(for: storageClass)
      let state = await contentPort.state(storageClass: storageClass)
      // A missing MEMORY key is this Mac's own state, not a service refusal (S8): no saved-password wording.
      guard state.available, state.epoch > 0 else { throw storageClass == .brain ? CloudFailure.unavailable : CloudFailure.secretsLocked }
      let purpose: CloudPurpose = storageClass == .brain ? .brain : try decodeEnvelope(CloudSyncCanonical.encode(first.payload)).purpose
      if storageClass == .secrets {
        guard try batch.allSatisfy({ try decodeEnvelope(CloudSyncCanonical.encode($0.payload)).purpose == purpose }) else { throw CloudFailure.unsupportedFormat }
      }
      let keyEpoch = storageClass == .brain ? epoch : state.epoch
      var envelope = try await contentPort.seal(plain, blobId: id, storageClass: storageClass, purpose: purpose, epoch: keyEpoch, codec: .gzip)
      var bytes = try CloudSyncCanonical.encode(envelope)
      if firstCap < plainCap, bytes.count < Self.packSealedBytes / 5 * 4 {
        // These records compress better than the last pack's did: the pack is filled, never left smaller than before.
        let held = batch.count
        try fill(min(plainCap, Int(Double(batchBytes) * Double(Self.packSealedBytes) * 0.99 / Double(bytes.count))))
        if batch.count > held {
          plain = try CloudSyncPack.encode(batch)
          guard plain.count == batchBytes else { throw CloudFailure.unsupportedFormat }
          id = UUID().uuidString.lowercased()
          envelope = try await contentPort.seal(plain, blobId: id, storageClass: storageClass, purpose: purpose, epoch: keyEpoch, codec: .gzip)
          bytes = try CloudSyncCanonical.encode(envelope)
        }
      }
      while bytes.count > Self.packSealedBytes, batch.count > 1, batchBytes > Self.compatiblePackPlainBytes {
        // Too big once sealed: keep the records whose share fits (with a margin), counted by their bytes, not by their
        // number: small records behind a large one are not dropped with it.
        // 25 Dec: the margin was 10 %. Five 32 KB file pieces are 230,000 sealed bytes and fit, but every pack of 16
        // read was cut to four (1,312 of 1,312 packs on the mini). Too big again only means one more round here.
        let room = Int(Double(batchBytes) * Double(Self.packSealedBytes) * 0.97 / Double(bytes.count))
        var keep = 0, kept = 2
        while keep < batch.count - 1, kept + sizes[keep] <= room { kept += sizes[keep]; keep += 1 }
        keep = max(1, keep)
        batch = Array(batch.prefix(keep)); sizes = Array(sizes.prefix(keep)); batchBytes = 2 + sizes.reduce(0, +)
        plain = try CloudSyncPack.encode(batch)
        guard plain.count == batchBytes else { throw CloudFailure.unsupportedFormat }
        // 13 Nov (MAC-NEXT-4): a smaller pack is a NEW pack with its own id. The content port never seals one id
        // twice (`idReused`), so re-sealing under the first id stopped the owner's upload for good at its first
        // pack that compressed too little (his memory files). Nothing of the bigger attempt was saved or sent.
        id = UUID().uuidString.lowercased()
        envelope = try await contentPort.seal(plain, blobId: id, storageClass: storageClass, purpose: purpose, epoch: keyEpoch, codec: .gzip)
        bytes = try CloudSyncCanonical.encode(envelope)
      }
      // A handful of small records says nothing about a full pack (the envelope itself weighs too much in it).
      if batchBytes >= 65_536 { sealedShare[first.domain] = Double(bytes.count) / Double(batchBytes) }
      guard bytes.count <= 262_144 else { throw CloudFailure.invalidRequest }
      let unsigned = CloudSegmentDescriptor(segmentId: id, requestId: request, storageClass: storageClass, purpose: purpose,
        domains: [first.domain], keyEpoch: keyEpoch, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count),
        opCount: batch.count, format: "td-ops-1", signature: "")
      let signature = try await signer(deviceId, unsigned.syncSigningBytes(subject: subject))
      guard try CloudSyncBytes.unbase64(signature).count == 64 else { throw CloudFailure.invalidRequest }
      let descriptor = CloudSegmentDescriptor(segmentId: id, requestId: request, storageClass: storageClass, purpose: purpose,
        domains: unsigned.domains, keyEpoch: keyEpoch, sha256: unsigned.sha256, bytes: unsigned.bytes,
        opCount: unsigned.opCount, format: unsigned.format, signature: signature)
      try await budget.reserve(packs: 1)
      try store.saveSegment(.init(descriptor: descriptor, ciphertext: CloudSyncBytes.base64(bytes)), operationIds: batch.map(\.opId), deviceId: deviceId)
    }
  }
  /// Mac-next 2 (d): the service takes a pack of up to 256 records and 262,144 sealed bytes (feed.ts). This Mac
  /// fills a pack up to that rule (s30: 250,000 before); a pack's plain bytes are bounded so opening one stays small.
  static let packSealedBytes = 262_144
  /// Sealed bytes per plain byte of the last full pack of a kind (memory only).
  private var sealedShare: [String: Double] = [:]
  static let brainPackPlainBytes = 2_000_000
  /// The cap every earlier build used: 180,000 plain bytes always fit 262,144 sealed, even without compression.
  static let compatiblePackPlainBytes = 180_000
  /// Tests make an older build's small packs with `compatiblePackPlainBytes`.
  var brainPackPlainCap = CloudSyncEngine.brainPackPlainBytes
  func setBrainPackPlainCap(_ bytes: Int) { brainPackPlainCap = bytes }
  public func pull() async throws -> [CloudImportReceipt] { try await pull(waiting: false, pageLimit: nil) }
  // MARK: The first read of an owner (CloudSyncFirstReads.swift)
  private var firstReads = CloudSyncFirstReads()
  /// Milliseconds: one log line after `long`; after `limit` the owner is told "unavailable" and asks again.
  static let firstReadLong: Int64 = 10 * 60_000, firstReadLimit: Int64 = 6 * 3_600_000
  private var firstReadTimes = (long: CloudSyncEngine.firstReadLong, limit: CloudSyncEngine.firstReadLimit)
  /// Tests: short times.
  func setFirstReadTimes(long: Int64, limit: Int64) { firstReadTimes = (long, limit) }
  public func firstRead(owner: String, domains: Set<String>) async throws {
    // No scheduler runs (before the start, after a stop): nothing would ever give it a turn.
    guard automatic, !brainDomains.isEmpty else { _ = try await pull(); return }
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
        guard !Task.isCancelled else { done.resume(throwing: CancellationError()); return }
        let times = firstReadTimes
        firstReads.waits[id] = .init(owner: owner, domains: domains, since: CloudSyncBytes.now(), taken: firstReads.taken,
          rounds: firstReads.rounds, watch: Task { [weak self] in
            do {
              try await Task.sleep(for: .milliseconds(times.long))
              await self?.firstReadIsLong(id)
              try await Task.sleep(for: .milliseconds(max(0, times.limit - times.long)))
            } catch { return }
            await self?.endFirstRead(id, CloudFailure.unavailable)
          }, done: done)
        pullRequested = true; incomingTurnNeeded = true
        scheduleSend()
      }
    } onCancel: { Task { await self.endFirstRead(id, CancellationError()) } }
  }
  private func firstReadIsLong(_ id: UUID) {
    guard let wait = firstReads.waits[id] else { return }
    firstReads.waits[id]?.long = true
    let position: CloudSequence = (try? store.value("brainSeq")) ?? .zero, head: CloudSequence = (try? store.value("headSeq")) ?? .zero
    let behind = (UInt64(head.rawValue) ?? 0) &- min(UInt64(head.rawValue) ?? 0, UInt64(position.rawValue) ?? 0)
    CloudSyncDiagnostics.shared.info("first read: \(wait.owner) has waited \((CloudSyncBytes.now() - wait.since) / 60_000) min for its turn (\(behind) positions to read, "
      + "\((try? store.kindWaitingCount()) ?? 0) older packs of every kind wait)" + (namedWait(nil).map { "; " + $0.reason } ?? ""))
  }
  /// nil: it is through.
  private func endFirstRead(_ id: UUID, _ error: (any Error)?) {
    guard let wait = firstReads.waits.removeValue(forKey: id) else { return }
    wait.watch?.cancel()
    guard let error else {
      CloudSyncDiagnostics.shared.info("first read: \(wait.owner) is through after \((CloudSyncBytes.now() - wait.since) / 1_000) s")
      wait.done.resume()
      return
    }
    if !(error is CancellationError) { CloudSyncDiagnostics.shared.info("first read: \(wait.owner) did not get its turn in time; it asks again") }
    wait.done.resume(throwing: error)
  }
  /// After a fetch that ended well: which of the owners that asked before it began are through.
  private func settleFirstReads(_ ids: Set<UUID>, at position: CloudSequence) throws {
    let ownPending = try pendingOwnFeedSequences()
    for id in ids {
      guard let wait = firstReads.waits[id] else { continue }
      let through = try CloudSyncFirstReads.isThrough(target: wait.target, position: position, takenSince: firstReads.taken - wait.taken,
        roundsSince: firstReads.rounds - wait.rounds, perPull: kindWaitingPerPull) {
          for domain in wait.domains { if try store.kindWaitingHolds(domain, after: 0, skipping: ownPending, taken: { kindsNotTaken($0).isEmpty }) { return true } }
          return false
        }
      if through { endFirstRead(id, nil) }
    }
    // Someone still waits: the next fetch is asked for. A send goes before it, as always (`scheduleSend`).
    // While an owner is busy its "free" asks (`ownerIsFree`), not one fetch after the other.
    if !firstReads.waits.isEmpty, busyOwners.isEmpty { pullRequested = true }
  }
  /// "Sync now" (13 Nov): one attempt past a network pause or a refusal; the service's answer decides.
  public func syncNow() async throws {
    projectHeadsReadPending = true; projectHeadsUnavailable = false; lastProjectHeadsGeneration = nil; projectHeadsQuietUntil = 0
    projectHeadsPublishRetryAt = 0; projectHeadsPublishAttempts = 0; projectHeadsReadFailure = nil
    kindWaitingStampsClearPending = true
    try await budget.resume(networkOrWake: false, userRetry: true)
    // Parked memory (14 Nov): the line promises "Sync now tries again", but parked arrivals waited for their back-off
    // (up to six hours). His press tries every parked arrival at once, like a launch does.
    launchRetryPending = true
    // fix11 D05: the scheduler's slices; what is left is asked for again (pullRequested) and goes by itself.
    _ = try? await pull(waiting: true, pageLimit: Self.scheduledFeedPages, slice: scheduledSliceSeconds, catchupSlice: scheduledCatchupSeconds)
    _ = try await flush(waiting: true)
  }
  /// The first step after launch tries once, whatever network pause an earlier run stored.
  private var launchAttemptPending = true
  /// While a sign-in block is stored, one cheap signed request every `allowanceProbeSeconds` asks the service again.
  private var allowanceProbeSeconds: Double = 600
  #if DEBUG
  func setAllowanceProbe(seconds: Double) { allowanceProbeSeconds = seconds }
  #endif
  /// The probe: the account state read (never blocked locally). Served, the block lifts (`CloudSyncBudget.served`).
  private func probeAllowance() async {
    guard let blocked = (try? await budget.status())?.blocked, ["auth", "network"].contains(blocked) else { return }
    // The status read is signed with this device's proof (account read): its answer proves session and device.
    if (try? await transport.state()) != nil { try? await budget.served(deviceProven: true) }
  }
  /// `pageLimit`: the scheduler reads a long feed in slices (then asks for the rest), so sends go in between.
  private func pull(waiting: Bool, pageLimit: Int?, slice: TimeInterval? = nil, catchupSlice: TimeInterval? = nil) async throws -> [CloudImportReceipt] {
    try await admit(waiting: waiting)
    defer { endBusy(); scheduleSend() }
    do {
      let result = try await pullOwned(pageLimit: pageLimit, slice: slice, catchupSlice: catchupSlice)
      if try !store.hasQueued() { try await budget.succeeded() }
      try store.set("blocked", false)
      localRetryStreak = 0
      if lastStateKey.hasPrefix("waiting:") { stateLine("resumed", "resumed") }
      try noteLevel()
      try releaseSettled()
      return result
    }
    catch { throw try await recordFailure(error, "fetch") }
  }
  /// One line when this Mac is level with Cloud (nothing queued, every position read), once per change.
  private func noteLevel() throws {
    guard try !store.hasQueued(), let head: CloudSequence = try store.value("headSeq"),
      let seq: CloudSequence = try store.value("brainSeq"), seq == head else { return }
    stateLine("level", "level with Cloud at position " + head.rawValue)
  }
  /// X2 (13 Nov): a slice of the download ends after `slice` seconds when this Mac has its own work waiting (records
  /// queued, a first copy or another step waiting for the engine); the rest is fetched right after that work.
  private func ownWorkWaiting() -> Bool {
    !busyWaiters.isEmpty || sendRequested || ((try? store.hasQueued()) ?? false)
  }
  /// fix9 C02/C04: a long incoming step (catch-up, catalogue discovery) gives way at the 10-s slice. Run beside a send
  /// (`outgoingNetwork`), the send already goes; it gives way once that send's answer waits for this turn to end.
  private func incomingShouldYield() -> Bool {
    outgoingNetworkActive ? besideSendOver() : ownWorkWaiting()
  }
  /// fix11 C14: whether a long incoming step stops before its next item. Beside a send it stops as soon as that send's
  /// answer is in (the 10-s slice was a floor: every pack waited 10 s or more); otherwise at the slice, as before.
  /// fix11 D04: positions from which a device's packs wait in its release (per class); catch-up and the parked retry
  /// leave those where they are, so the release keeps that device's order while every other device's packs go on.
  private func releaseWaitsFrom() throws -> [String: (brain: UInt64?, secrets: UInt64?)] {
    var result: [String: (brain: UInt64?, secrets: UInt64?)] = [:]
    for row in try store.heldRows() {
      result[row.deviceId] = (row.first(.brain).flatMap { UInt64($0.rawValue) }, row.first(.secrets).flatMap { UInt64($0.rawValue) })
    }
    return result
  }
  private static func waitsInRelease(_ from: [String: (brain: UInt64?, secrets: UInt64?)], device: String, storageClass: CloudStorageClass, seq: CloudSequence) -> Bool {
    guard let first = from[device], let start = storageClass == .brain ? first.brain : first.secrets, let n = UInt64(seq.rawValue) else { return false }
    return n >= start
  }
  private func incomingSliceOver(_ end: Date) -> Bool {
    outgoingNetworkActive ? besideSendOver() : (Date() >= end && ownWorkWaiting())
  }
  /// X1: packs this Mac could not apply, refused here and listed; they are judged again on this timer (and at launch).
  private var localRefusedRecheckAt: Int64?
  private var packOpenFailures: [String: Int] = [:]
  static let packOpenAttempts = 3
  private static func isServiceOrNetworkFailure(_ error: Error) -> Bool {
    if error is CancellationError || error is CloudSyncTransferFailure || error is CloudSyncTrustWithdrawn { return true }
    if (error as NSError).domain == NSURLErrorDomain { return true }
    if error is CloudFailure { return !isLocalContentFailure(error) }
    // Anything else is this Mac's own (a record it cannot decode, a local store refusal).
    return false
  }
  /// One pack from the feed. X1 (13 Nov): a pack that fails on THIS Mac (not the network, not the service) never
  /// stops the packs after it. Failing while it is applied (the content cannot be taken here), it is refused with its
  /// reason, listed and judged again later; failing while it is opened (download, hash, seal) it is tried again,
  /// and after three failed tries it is listed the same way. Nothing is passed over silently: the line names it.
  private func receiveInFeed(_ entry: CloudChangeEntry) async throws -> [CloudImportReceipt] {
    lastPackStageApplying = false
    do {
      let receipts = try await receive(entry, cursorKey: "brainSeq")
      packOpenFailures[entry.seq.rawValue] = nil
      return receipts
    } catch let error where !Self.isServiceOrNetworkFailure(error) {
      let tries = (packOpenFailures[entry.seq.rawValue] ?? 0) + 1
      packOpenFailures[entry.seq.rawValue] = tries
      let applying = lastPackStageApplying
      guard applying || tries >= Self.packOpenAttempts else { throw error }
      packOpenFailures[entry.seq.rawValue] = nil
      if let id = entry.segmentId { try store.dropPrepared(id) }
      let kind = CloudSyncDiagnostics.kind(error)
      try refuseEntry(entry, reason: "This Mac could not \(applying ? "apply" : "open") this pack (\(kind)). It is kept in the list and checked again.", cursorKey: "brainSeq")
      localRefusedRecheckAt = CloudSyncBytes.now() + Self.localRecheckGap
      CloudSyncDiagnostics.shared.info("fetch: pack at position \(entry.seq.rawValue) could not be \(applying ? "applied" : "opened") on this Mac (\(kind)); it is listed and checked again, the feed goes on")
      return []
    }
  }
  static let localRecheckGap: Int64 = 10 * 60_000
  /// Set by `applyJudged`: true once the pack was opened and its records are being applied.
  private var lastPackStageApplying = false
  /// `backlog` false (d24 U3): a turn beside a send that an event started while many packs wait. It reads the new arrivals;
  /// the release and the waiting packs have their own turns.
  private func pullOwned(pageLimit: Int? = nil, slice: TimeInterval? = nil, catchupSlice: TimeInterval? = nil, backlog: Bool = true) async throws -> [CloudImportReceipt] {
    let sliceEnd = slice.map { Date().addingTimeInterval($0) }
    let catchupEnd = (catchupSlice ?? slice).map { Date().addingTimeInterval($0) }
    // Owners that asked for their first read before this fetch began: it can be the one they wait for.
    let readers = Set(firstReads.waits.keys)
    // Device trust, R6: the release comes FIRST on every path. A release for devices trusted since the last pull
    // runs here, and one interrupted by a restart resumes here, before a parked pack or record is retried and
    // before anything newer is read below.
    // fix10 (23 Dec, 5 retired registrations' history released beside a send): the release gives way at the slice like
    // every other long incoming step; it ends this turn so nothing newer is read before it, and goes on next turn.
    releaseYieldAt = sliceEnd ?? Date().addingTimeInterval(scheduledSliceSeconds)
    defer { releaseYieldAt = nil }
    // fix11 D05: the release has its own slice in every pull (Sync now, setup pulls), never one pass of hours.
    var receipts: [CloudImportReceipt] = []
    if backlog { receipts = try await releaseTrustedHeld(yieldAt: sliceEnd ?? Date().addingTimeInterval(scheduledSliceSeconds)) }
    else { pullRequested = true }
    // fix10 (live 0.23.7.12): a release that gave way no longer ends the fetch. Newer packs of its devices still wait
    // behind it (`receive` holds them, R6); every other device's chats and memory are read (they waited 20 min).
    if releaseGaveWay { pullRequested = true }
    // Newest project files are placed before replaying old packages. Their selection grants no
    // trust or delete authority, and advances neither feed cursor nor history receipts.
    receipts += try await receiveCurrentProjectHeads(yieldAt: sliceEnd)
    receipts += try await retryParkedOwned()
    // A large waiting-memory pass must not make the independent password feed wait two minutes for a turn.
    // Only positions the memory feed already read are eligible here; new positions still go through it below.
    let readThrough: CloudSequence = try store.value("brainSeq") ?? .zero
    let protectedThrough: CloudSequence = try store.value("secretsSeq") ?? .zero
    var protectedTurnTaken = false
    if protectedThrough < readThrough {
      protectedTurnTaken = true
      receipts += try await restoreProtected(through: readThrough)
    }
    // 26 Nov (cause D): this Mac's own packs left in the refused or set-aside lists clear by themselves, locally.
    // Review M1: this local tidy-up never stops the fetch; a failure is said once and the feed is read as always.
    // 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): a look that found none of this Mac's own packs on the lists stays true until a
    // row is added to them (`waitingListsAdded`); before, both lists were read whole at every fetch.
    let listsAdded = store.waitingListsAdded
    if ownListedQuietAt != listsAdded {
      quietReads.ownListed += 1
      do {
        let unsettledBefore = ownListedUnsettled.count
        let settled = try store.settleOwnListedPacks(deviceId: deviceId, limit: Self.ownListedPerPull, unsettled: &ownListedUnsettled)
        if settled == Self.ownListedPerPull { pullRequested = true }
        // Nothing settled and nothing newly passed over: the lists held none of its own packs to look at.
        ownListedQuietAt = settled == 0 && ownListedUnsettled.count == unsettledBefore ? listsAdded : nil
      }
      catch { _ = CloudSyncDiagnostics.shared.report("fetch: settling this Mac's own listed packs", error) }
    }
    let knownPosition: CloudSequence = try store.value("brainSeq") ?? .zero
    let knownHead: CloudSequence = try store.value("headSeq") ?? .zero
    // Discover usable context further down the feed before replaying old conversations already set aside.
    if backlog { receipts += try await retryKindWaiting(until: catchupEnd, yieldAt: sliceEnd, maximumPriority: knownPosition < knownHead ? 4 : nil) }
    // Refused packs are judged again once at each launch, a bounded number, least-checked first: a refusal that
    // was right when made (a key stored wrongly, a service fault) does not stay a silent gap until a click.
    if launchRefusedCheckPending, case .list = trust {
      receipts += try await recheckRefused(store.refusedRowsToCheck(limit: Self.refusedChecksAtLaunch))
      launchRefusedCheckPending = false
    } else if let at = localRefusedRecheckAt, at <= CloudSyncBytes.now() {
      localRefusedRecheckAt = nil
      receipts += try await recheckRefused(store.refusedRowsToCheck(limit: Self.refusedChecksAtLaunch))
    }
    if brainDomains.isEmpty { return try await pullSavedPasswordsOnly(receipts) }
    var cursor: CloudSequence = try store.value("brainSeq") ?? .zero
    // No first upload in this version (the switch): nothing below is fetched or imported.
    if firstUpload {
      if let checkpoint: CloudCheckpoint = try store.value("pendingCheckpoint") {
        receipts += try await importCheckpoint(checkpoint)
        cursor = try store.value("brainSeq") ?? checkpoint.throughSeq
      }
      // Until this Mac holds a verified inventory, the account's checkpoint is imported before more feed,
      // even when this cursor already moved (e.g. a first inventory that landed after an earlier pull).
      // Otherwise its operations would arrive only at a later bootstrap, after their own descendants.
      let verifiedInventory: Bool = try store.value("inventoryVerified") ?? false
      if cursor == .zero || !verifiedInventory, let checkpoint = try await transport.checkpoint() {
        receipts += try await importCheckpoint(checkpoint)
        cursor = try store.value("brainSeq") ?? checkpoint.throughSeq
      }
    }
    // 15 Dec 2026 (MacBook; SYNC-DRAIN.md, Part 1): the feed has its own slice. It shared the one above with the packs that
    // waited for their kind, which used all of it, so the feed stopped after ONE pack while about five went up in the same
    // cycle: the Mac fell 797 positions behind and changes of his other devices came later and later. The waiting packs
    // keep their turn, their order and their rules; they only no longer take the feed's time.
    let feedEnd = slice.map { Date().addingTimeInterval($0) }
    var pagesRead = 0, fetched = 0, fetchedForeign = 0
    var fetchSince: Date?
    var slicedOff = false
    defer { prioritizingArrival = false }
    while true {
      if let feedEnd, pagesRead > 0, incomingSliceOver(feedEnd) { pullRequested = true; break }
      if let pageLimit, pagesRead >= pageLimit {
        // The scheduler's slice is read: the rest is asked for again right after this Mac's own sends.
        pullRequested = true
        break
      }
      let page = try await transport.changes(after: cursor, limit: Self.feedPageLimit)
      pagesRead += 1
      if page.hasMore { prioritizingArrival = true }
      firstReads.sawEnd(readers, at: page.headSeq)
      if fetchSince == nil, !page.segments.isEmpty {
        fetchSince = Date()
        let left = (UInt64(page.headSeq.rawValue) ?? 0) &- (UInt64(cursor.rawValue) ?? 0)
        if page.segments.contains(where: { $0.deviceId != deviceId }) { stateLine("fetching", "fetching started: \(left) packs to fetch") }
      }
      fetched += page.segments.count
      fetchedForeign += page.segments.filter { $0.deviceId != deviceId }.count
      guard page.headSeq >= cursor, page.nextAfter >= cursor, page.nextAfter <= page.headSeq,
        !page.hasMore || !page.segments.isEmpty else { throw CloudFailure.invalidRequest }
      // The switch: a first upload that already sits in the account (slot 1, the only slot the service gives
      // one) is passed over, never imported, so it cannot stall this Mac at position 0.
      let firstUploadOnly = page.segments.isEmpty && !page.hasMore && page.headSeq == CloudSequence(1)
      if !firstUpload, cursor == .zero, page.segments.first?.seq == CloudSequence(2) || firstUploadOnly {
        cursor = try await passOverFirstUpload()
        if page.segments.isEmpty { continue }
      }
      defer { discardPrefetchedEntries() }
      for (index, entry) in page.segments.enumerated() {
        if index % Self.parallelEntryDownloads == 0 {
          discardPrefetchedEntries()
          await prefetchEntries(Array(page.segments[index..<min(page.segments.count, index + Self.parallelEntryDownloads)]))
        }
        guard let previous = UInt64(cursor.rawValue), previous < UInt64.max,
          entry.seq == CloudSequence(previous + 1) else { throw CloudFailure.invalidRequest }
        if entry.storageClass == .secrets {
          // V owns protected application, whether this session can already see its descriptor or not.
          // Brain catch-up must remain usable while that separate cursor is waiting.
          try store.transaction {
            try store.set("brainSeq", entry.seq)
            try store.set("secretsPending", true)
          }
        } else {
          receipts += try await receiveInFeed(entry)
        }
        cursor = entry.seq
        if let feedEnd, entry.seq != page.segments.last?.seq, incomingSliceOver(feedEnd) { slicedOff = true; break }
      }
      if slicedOff {
        // X2: this Mac's own work goes now; the rest of the download is asked for again right after it.
        try store.set("headSeq", page.headSeq)
        pullRequested = true
        break
      }
      guard page.nextAfter == cursor else { throw CloudFailure.invalidRequest }
      try store.set("headSeq", page.headSeq)
      if !page.hasMore {
        guard cursor == page.headSeq else { throw CloudFailure.invalidRequest }
        break
      }
      // F: the position this Mac applied is reported as it goes (the service shows it for this device), not only
      // at the end of a long download.
      try await reportApplied(cursor)
    }
    if let fetchSince, fetchedForeign > 0 {
      stateLine("fetched", "fetching finished: \(fetched) packs in \(Int(Date().timeIntervalSince(fetchSince).rounded())) s")
    }
    if !protectedTurnTaken { receipts += try await restoreProtected(through: cursor) }
    else if cursor > readThrough { pullRequested = true }
    if !receipts.isEmpty || coverageRefreshRequested || inventoryOwed { try await refreshCoverageBesideSync(after: receipts, sparing: moreFollows) }
    try await reportApplied(cursor)
    try settleFirstReads(readers, at: cursor)
    await publishCurrentProjectHeadsIfReady()
    await nameSpaceIfDue()
    return receipts
  }

  // MARK: Cloud gives space back (`CloudSpaceNames.swift`)

  /// Once a day, at the end of a fetch that left this Mac level: the packs that may go. Never a reason for a fetch, never
  /// a failure of one. A service without this (switched off: 404) is asked again the next day.
  private func nameSpaceIfDue() async {
    if adapters["project-folders"] == nil { return await saySwitchedOffIfDue() }
    guard let folders = adapters["project-folders"], kindsNotTaken(["project-folders"]).isEmpty else { return }
    // s69: a door that is missing in between was never said: from 22 to 28 Dec it passed for a service without the list.
    guard let port = transport as? any CloudSpaceNamesPort, let owner = folders as? any CloudSpaceSource else {
      return sayListNotUp("space", "space: the list of packs that may go cannot go up (a part of this app does not pass it on)")
    }
    await saySwitchedOnAgain(port)
    let end = Date().addingTimeInterval(scheduledSliceSeconds)
    var taken = false, counted: SpaceRound?
    func due(in gap: Int64) {
      spaceRound = nil
      do { try store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: CloudSyncBytes.now() + gap, taken: taken)) }
      catch { _ = CloudSyncDiagnostics.shared.report("the list of packs that may go", error) }
    }
    do {
      if let next: CloudSpaceDue = try store.value(CloudSpaceDue.key) {
        guard next.isDue(CloudSyncBytes.now()) else { return }
        taken = next.taken
      }
      guard let through = try levelForLists() else { return }
      if let waits = try projectFilesWait() {
        spaceRound = nil
        return sayListNotUp("space", "space: the list of packs that may go is not made (" + waits + ")")
      }
      guard await ownersFree(["project-folders"]) else { return }
      if !taken {
        _ = try await port.nameSpace(.question())
        taken = true
        try store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: 0, taken: true))
      }
      try store.prepareSpaceNames()
      // s69: with his own work waiting it gives way at the 10-s slice like every long step, and goes on in the next turn
      // from where it was. It began anew an hour later before, so a Mac that is written on all day might never get through.
      var round = spaceRound.flatMap { $0.through <= through && CloudSyncBytes.now() - $0.since < CloudSpaceDue.day ? $0 : nil } ?? SpaceRound(through: through, since: CloudSyncBytes.now())
      while round.positions == nil {
        let page = try await owner.replacedProjectFiles(after: round.after, limit: 128)
        try store.countReplaced(page.files, through: round.through, into: &round.count)
        if let next = page.next, let last = round.after, !last.utf8.lexicographicallyPrecedes(next.utf8) { throw CloudFailure.invalidRequest }
        round.after = page.next
        if page.next == nil { round.positions = round.count.replaced.keys.sorted()[...] }
        await Task.yield()
        if incomingSliceOver(end) { spaceRound = round; return }
      }
      while let positions = round.positions, !positions.isEmpty {
        round.names += try store.spaceNames(round.count, positions: positions.prefix(512))
        round.positions = positions.dropFirst(512)
        await Task.yield()
        if incomingSliceOver(end) { spaceRound = round; return }
      }
      // A pack that came to wait here meanwhile: another list, later. What was set aside here is asked last.
      if let waits = try projectFilesWait() {
        sayListNotUp("space", "space: the list of packs that may go is not made (" + waits + ")")
        return due(in: CloudSpaceDue.soon)
      }
      // 31 Dec: a network that fails now costs only the sending, never the count.
      counted = round
      let setAside = try store.spaceSetAside(), names = round.names.filter { !setAside.contains($0) }
      let pages = CloudSpaceNames.pages(names, through: round.through, list: UUID().uuidString.lowercased())
      var named = 0, refused = 0
      for (index, page) in pages.enumerated() {
        let answer = try await port.nameSpace(page)
        guard answer.next == (index + 1 < pages.count ? pages[index + 1].from : nil) else { throw CloudFailure.invalidRequest }
        named += answer.named; refused += answer.refused
      }
      due(in: CloudSpaceDue.day)
      listWentUp("space")
      CloudSyncDiagnostics.shared.info("space: \(names.count) packs hold only replaced versions of project files; the Cloud noted \(named) and left out \(refused) (\((CloudSyncBytes.now() - round.since) / 1000) s)")
    } catch is CancellationError {
    } catch {
      let off = CloudSyncTransport.isNotFound(error)
      if off { taken = false }
      let gap = CloudSpaceDue.gap(after: error)
      due(in: gap)
      if gap == CloudSpaceDue.again { spaceRound = counted }
      if off { sayListNotUp("space", "space: the service does not take a list of packs that may go") }
      else {
        CloudSyncDiagnostics.shared.info("space: the list of packs that may go did not go up (" + CloudSyncDiagnostics.kind(error) + "); it is made again later")
      }
    }
  }

  /// 30 Dec 2026 (his MacBook): with project folders switched off a Mac never sends a list, and the service waited for it:
  /// nothing old was cleared for the whole account. It says "off" instead, once a day (the service believes a word for 48
  /// hours). Safe for his files: a pack goes only when another computer of his holds a newer whole version of every file
  /// in it and the list of current files does not need it. With the folders on again this Mac takes the newest version of
  /// each file and passes over what was cleared, like a Mac that was away for months (CLOUD-SPACE-PLAN.md, 4).
  private func saySwitchedOffIfDue() async {
    guard let port = transport as? any CloudSpaceNamesPort else { return }
    do {
      if let next: CloudSpaceDue = try store.value(CloudSpaceDue.offKey), !next.isDue(CloudSyncBytes.now()) { return }
      guard projectFoldersSwitchedOff() else { return }
      spaceRound = nil
      var gap = CloudSpaceDue.day
      do {
        _ = try await port.nameSpace(.off())
        sayListNotUp("space", "space: project folders are switched off on this Mac; the Cloud does not wait for its list")
      } catch let error as CancellationError { throw error }
      catch {
        gap = CloudSpaceDue.gap(after: error)
        sayListNotUp("space", "space: the Cloud was not told that project folders are switched off here (" + CloudSyncDiagnostics.kind(error) + "); it is told again later")
      }
      try store.set(CloudSpaceDue.offKey, CloudSpaceDue(nextAt: CloudSyncBytes.now() + gap, taken: true))
    } catch is CancellationError {
    } catch { _ = CloudSyncDiagnostics.shared.report("the word that project folders are switched off here", error) }
  }

  /// Project folders are on again. Said at once, also while this Mac is not level yet: the service believes the last "off"
  /// for up to 48 hours and would clear meanwhile without waiting for this Mac's list. The word is forgotten only when the
  /// service heard this (or has no such lists), so a later "off" is said at once, whatever day it is.
  private func saySwitchedOnAgain(_ port: any CloudSpaceNamesPort) async {
    do {
      let said: CloudSpaceDue? = try store.value(CloudSpaceDue.offKey)
      guard said != nil else { return }
      do {
        _ = try await port.nameSpace(.question())
        let next: CloudSpaceDue? = try store.value(CloudSpaceDue.key)
        try store.set(CloudSpaceDue.key, CloudSpaceDue(nextAt: next?.nextAt ?? 0, taken: true))
      } catch where CloudSyncTransport.isNotFound(error) {}
      try store.execute("DELETE FROM metadata WHERE key=?", [Data(CloudSpaceDue.offKey.utf8)])
    } catch is CancellationError {
    } catch {
      CloudSyncDiagnostics.shared.info("space: the Cloud was not told that project folders are on again here (" + CloudSyncDiagnostics.kind(error) + "); it is told at the next fetch")
    }
  }

  // MARK: Current project files, ahead of retained history

  /// The list of current project files: names, versions and positions from the owner's records, using receipts already read
  /// back from Cloud. s69 (28 Dec, 76,500 files): one round looks at every file's record (no content), at most every eight
  /// hours, and sends only what the service does not have from this Mac. It goes up in portions, each a whole small list (the
  /// service keeps what a list leaves out): after each one this Mac's own work goes first, and a slow service, a dead
  /// network or a restart costs one portion, never the whole list.
  private func publishCurrentProjectHeadsIfReady() async {
    guard projectHeadsPublishNeeded || projectHeadsRound != nil, !projectHeadsUnavailable, projectHeadsPublishRetryAt <= CloudSyncBytes.now(),
      let folders = adapters["project-folders"], kindsNotTaken(["project-folders"]).isEmpty else { return }
    let list = "project files"
    func notUp(_ reason: String) {
      sayListNotUp(list, "Current project-file list is not ready (" + reason + "); ordinary file sync continues.")
    }
    guard let port = transport as? any CloudProjectHeadsPort, let owner = folders as? any CloudProjectHeadSource else {
      return notUp("a part of this app does not pass it on")
    }
    do {
      // (A note that cannot be read is an older build's, or damaged: the list is due, and the round writes a new one.)
      if projectHeadsRound == nil, let last = try? store.value(CloudProjectHeadsRound.key) as CloudProjectHeadsRound?, !last.isDue(CloudSyncBytes.now()) { return }
      guard let through = try levelForLists() else { return }
      if let waits = try projectFilesWait() { notUp(waits); return }
      // d24: it waits for the folders' own look; it is asked again when that look ends.
      guard await ownersFree(["project-folders"]) else { return }
      try store.prepareProjectHeads()
      var round = projectHeadsRound ?? (nil, 0, 0, 0, 0, "", CloudSyncBytes.now())
      // His Cloud began anew: the service has no list, or one that ends before what this Mac put up (another computer's, a
      // list never goes back). What went up before counts no more. 31 Dec: asked in the middle of a round too; the files
      // that had gone up before the break were missing in the new list for good.
      if try store.hasSentProjectHeads() {
        let last: CloudSequence = try store.value(CloudProjectHeadsRound.reachedKey) ?? .zero
        let list = try await port.projectHeads(after: nil, generation: nil)
        if list == nil || list!.through < last {
          try store.forgetSentProjectHeads()
          try store.set(CloudProjectHeadsRound.reachedKey, CloudSequence.zero)
          projectHeadsRound = nil; round = (nil, 0, 0, 0, 0, "", CloudSyncBytes.now())
        }
      }
      if projectHeadsRound == nil {
        // What changes from here on is for the next round.
        projectHeadsPublishNeeded = false
        projectHeadsRound = round
      }
      while true {
        try Task.checkCancellation()
        var heads: [CloudProjectFileHead] = [], keys = Set<String>(), next = round.after, files = 0, notWhole = 0
        repeat {
          let page = try await owner.currentProjectFiles(after: next, limit: min(1024, projectHeadsPortion))
          if let from = next, let to = page.next, !from.utf8.lexicographicallyPrecedes(to.utf8) { throw CloudFailure.invalidRequest }
          let found = try store.unsentProjectHeads(page.files, through: through)
          // A file removed while this walks is met twice: the second time is for the next round.
          heads += found.heads.filter { keys.insert($0.key).inserted }
          files += page.files.count; notWhole += found.notWhole
          next = page.next
          await Task.yield()
        } while next != nil && heads.count < projectHeadsPortion
        if !heads.isEmpty {
          do {
            try await port.publishProjectHeads(heads, through: CloudSequence(through))
            try store.noteSentProjectHeads(heads)
            try store.set(CloudProjectHeadsRound.reachedKey, CloudSequence(through))
            round.sent += heads.count
            projectHeadsPublishAttempts = 0
          } catch CloudFailure.remote(let detail) where !detail.retryable && !CloudSyncTransport.accountCodes.contains(detail.code)
            && !Self.projectHeadsLater.contains(detail.code) {
            if Self.projectHeadsPassing.contains(detail.code), projectHeadsPublishAttempts < 3 { throw CloudFailure.remote(detail) }
            // Refused for good: these wait for the next round, the others go on.
            round.refused += heads.count; round.refusal = detail.code
          }
        }
        round.after = next; round.files += files; round.notWhole += notWhole
        guard next != nil else { break }
        projectHeadsRound = round
        // The rest goes on from here at the end of the next step.
        if ownWorkWaiting() { return }
      }
      projectHeadsRound = nil
      projectHeadsPublishAttempts = 0
      if round.refused + round.notWhole > 0 { projectHeadsPublishNeeded = true }
      try store.set(CloudProjectHeadsRound.key, CloudProjectHeadsRound(
        nextAt: CloudSyncBytes.now() + (Self.projectHeadsPassing.contains(round.refusal) ? CloudSpaceDue.soon : CloudProjectHeadsRound.gap),
        through: CloudSequence(through), files: round.files, sent: round.sent))
      if round.refused > 0 { notUp("\(round.refused) of \(round.files) files were refused, remote " + round.refusal) }
      else { listWentUp(list) }
      if round.sent + round.notWhole > 0 {
        CloudSyncDiagnostics.shared.info("Current project-file list went up: \(round.sent) new or changed of \(round.files) files"
          + (round.notWhole > 0 ? ", \(round.notWhole) left out (not whole in the Cloud yet, or too large for the list)" : "")
          + " (\((CloudSyncBytes.now() - round.since) / 1000) s)")
      }
    } catch is CancellationError {
    } catch {
      if CloudSyncTransport.isNotFound(error) { projectHeadsUnavailable = true; projectHeadsRound = nil; projectHeadsPublishNeeded = true }
      // fix9 C00/C74: a refusal (busy, expired, full) or a network failure waits its back-off.
      projectHeadsPublishAttempts += 1
      projectHeadsPublishRetryAt = CloudSyncBytes.now() + Self.parkedGap(projectHeadsPublishAttempts)
      notUp(CloudSyncDiagnostics.kind(error))
    }
  }
  /// The position this Mac is level at: everything read and nothing to send. nil: not now, the next turn asks again. When
  /// that lasts a whole day it is said once: a record that never leaves the queue would hold both lists back for good.
  private func levelForLists() throws -> UInt64? {
    let position: CloudSequence = try store.value("brainSeq") ?? .zero, head: CloudSequence = try store.value("headSeq") ?? .zero
    let queued = try store.hasQueued(), now = CloudSyncBytes.now()
    if !queued, position > .zero, position >= head { listsNotLevelSince = nil; return UInt64(position.rawValue) }
    let since = listsNotLevelSince ?? now
    listsNotLevelSince = since
    if now - since >= CloudSpaceDue.day {
      sayListNotUp("level", "The two lists of project files wait for a day now: "
        + (queued ? "something still waits to be sent" : "the Cloud is not read to its end") + "; ordinary file sync continues.")
    }
    return nil
  }
  /// Packs with project files that wait on this Mac, in words; nil: none. While one waits neither list goes up.
  private func projectFilesWait() throws -> String? {
    if try !store.heldRows().isEmpty { return "packs of a device that is not trusted on this Mac wait here" }
    if try store.kindWaitingHolds("project-folders", after: 0, skipping: pendingOwnFeedSequences(), taken: { _ in true }) {
      return "packs with project files wait on this Mac"
    }
    return nil
  }

  private func receiveCurrentProjectHeads(yieldAt: Date? = nil) async throws -> [CloudImportReceipt] {
    guard projectHeadsReadPending, let port = transport as? any CloudProjectHeadsPort,
      let owner = adapters["project-folders"] as? any CloudProjectHeadSource,
      kindsNotTaken(["project-folders"]).isEmpty else { return [] }
    var receipts: [CloudImportReceipt] = []
    var readGeneration: String?
    do {
      // s69: this Mac had everything when it last asked, and no pack with project files waits here: the feed is enough.
      if projectHeadsQuietUntil > CloudSyncBytes.now(), projectHeadsQuietUntil <= CloudSyncBytes.now() + Self.projectHeadsQuiet,
        try !store.kindWaitingHolds("project-folders", after: 0, skipping: pendingOwnFeedSequences(), taken: { _ in true }) {
        projectHeadsReadPending = false; return []
      }
      var items: [CloudProjectFileHead] = [], generation: String?, through: CloudSequence?, after: String?
      var seenKeys = Set<String>()
      var catalogueBytes = 0
      pages: repeat {
        guard let page = try await port.projectHeads(after: after, generation: generation) else {
          projectHeadsReadPending = false; return []
        }
        if generation == nil {
          if page.generation == lastProjectHeadsGeneration {
            projectHeadsReadPending = false; projectHeadsQuietUntil = CloudSyncBytes.now() + Self.projectHeadsQuiet
            return []
          }
          // fix9 C01: a list whose pass failed is read again only after its back-off, Sync now, or a new list.
          if let failure = projectHeadsReadFailure, failure.generation == page.generation, failure.retryAt > CloudSyncBytes.now() {
            projectHeadsReadPending = false; return []
          }
          readGeneration = page.generation
          // fix9 C01/C76: a Mac that already read the feed past this list, with no project-folder pack set aside, has
          // every package the list names (the publisher too): one page read, not the whole list and its feed windows.
          let position: CloudSequence = try store.value("brainSeq") ?? .zero
          // (Packs of a device not trusted here are held whatever the list says.)
          // (d24 U9: its own packs that wait only for their acknowledgement are not set aside.)
          if position >= page.through, try !store.kindWaitingHolds("project-folders", after: 0, skipping: pendingOwnFeedSequences(), taken: { _ in true }) {
            projectHeadsCatalogue = nil; projectHeadsReadFailure = nil
            projectHeadsReadPending = false; lastProjectHeadsGeneration = page.generation
            projectHeadsQuietUntil = CloudSyncBytes.now() + Self.projectHeadsQuiet
            return []
          }
          // fix9 C02: discovery for this same list gave way to this Mac's own work last turn: go on from there.
          if let cached = projectHeadsCatalogue, cached.generation == page.generation, cached.through == page.through {
            items = cached.items; generation = cached.generation; through = cached.through
            break pages
          }
          projectHeadsCatalogue = nil
        }
        guard !page.generation.isEmpty, page.generation.count <= 128, page.items.count <= 128,
          generation == nil || generation == page.generation, through == nil || through == page.through else { throw CloudFailure.versionChanged }
        generation = page.generation; through = page.through
        for item in page.items {
          try item.validate(through: page.through)
          // fix9 C74: head data only, as the service counts it.
          catalogueBytes += try CloudSyncCanonical.encode(item).count
          guard catalogueBytes <= CloudProjectFileHead.maximumDataBytes else { throw CloudFailure.invalidRequest }
          guard seenKeys.insert(item.key).inserted, after == nil || item.key > after! else { throw CloudFailure.invalidRequest }
          items.append(item)
        }
        guard items.count <= CloudProjectFileHead.maximumEntries else { throw CloudFailure.invalidRequest }
        if let next = page.next {
          guard next == page.items.last?.key, next != after else { throw CloudFailure.invalidRequest }
        }
        after = page.next
      } while after != nil
      // Learn project names and folder destinations from the ordinary signed feed, without
      // downloading project history first. All deferred positions remain durably waiting.
      if let through, let generation {
        let discovery = try await discoverProjectContext(through: through, yieldAt: yieldAt)
        receipts += discovery.receipts
        guard discovery.finished else {
          // fix9 C02: this Mac's own work goes now; the next turn continues discovery with the list kept here.
          projectHeadsCatalogue = (generation, through, items)
          pullRequested = true
          return receipts
        }
        projectHeadsCatalogue = nil
      }
      let bySequence = Dictionary(grouping: items.flatMap { item in item.sequences.map { ($0, item) } }, by: { $0.0 })
      let sequences = bySequence.keys.sorted()
      var entries: [CloudSequence: CloudChangeEntry] = [:]
      struct PartsSeen { let count: Int; var indexes: Set<Int> }
      var partsSeen: [String: PartsSeen] = [:]
      var previouslyVerifiedKeys = Set<String>()
      defer { discardPrefetchedEntries() }
      var placedHere = 0
      for (index, sequence) in sequences.enumerated() {
        try Task.checkCancellation()
        // fix11 C15: like discovery, the placement gives way to this Mac's own work (beside a send: once its answer is
        // in); the next turn goes on with the list kept here and passes over the packages already placed (mark/applied).
        if let yieldAt, placedHere > 0, incomingSliceOver(yieldAt), let generation, let through {
          projectHeadsCatalogue = (generation, through, items)
          pullRequested = true
          return receipts
        }
        guard let n = UInt64(sequence.rawValue), n > 0 else { throw CloudFailure.invalidRequest }
        let selected = bySequence[sequence]!.map { $0.1 }
        // s69: a package the ordinary feed took here already (a position never changes) needs no feed read and no signature check.
        if try !store.rows("SELECT 1 FROM applied WHERE seq=?", [Data(sequence.rawValue.utf8)]).isEmpty {
          previouslyVerifiedKeys.formUnion(selected.map(\.key)); continue
        }
        let selection = CloudSyncBytes.hash(try CloudSyncCanonical.encode(selected.sorted { $0.key < $1.key }))
        let mark = "project-heads-applied:" + sequence.rawValue + ":" + selection
        // fix9 C01: the local mark first, before any feed read for its window.
        if (try store.value(mark) as Bool?) == true {
          previouslyVerifiedKeys.formUnion(selected.map(\.key)); continue
        }
        if entries[sequence] == nil {
          let page = try await transport.changes(after: .init(n - 1), limit: Self.feedPageLimit)
          entries = Dictionary(page.segments.map { ($0.seq, $0) }, uniquingKeysWith: { a, _ in a })
        }
        guard let entry = entries[sequence], entry.storageClass == .brain else { throw CloudFailure.invalidRequest }
        if prefetchedEntries[sequence.rawValue] == nil {
          await prefetchEntries(sequences[index..<min(sequences.count, index + Self.parallelEntryDownloads)].compactMap { entries[$0] })
        }
        guard case .apply(let descriptor, let signer) = try await judge(entry),
          Set(descriptor.domains) == ["project-folders"] else { continue }
        if try store.applied(id: descriptor.segmentId, seq: sequence, digest: descriptor.sha256) {
          previouslyVerifiedKeys.formUnion(selected.map(\.key)); continue
        }
        // d24: the folders' own look runs: the list is kept and goes on when that look ends.
        guard await ownersFree(["project-folders"]) else {
          if let generation, let through { projectHeadsCatalogue = (generation, through, items) }
          return receipts
        }
        let operations = try await openPack(entry, descriptor, signer: signer)
        prefetchedJudgments.removeValue(forKey: sequence.rawValue)
        // Refill each freed slot immediately. Waiting for a whole group of eight to finish
        // would waste one full network round trip per group on a normal home connection.
        let nextIndex = index + Self.parallelEntryDownloads
        if nextIndex < sequences.count {
          let next = sequences[nextIndex]
          if entries[next] == nil, let nextNumber = UInt64(next.rawValue), nextNumber > 0 {
            let page = try await transport.changes(after: .init(nextNumber - 1), limit: Self.feedPageLimit)
            entries = entries.filter { $0.key >= sequence }
            entries.merge(page.segments.map { ($0.seq, $0) }, uniquingKeysWith: { _, fresh in fresh })
          }
          if let nextEntry = entries[next] { await prefetchEntries([nextEntry]) }
        }
        let wanted = Dictionary(selected.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var incoming: [CloudOperation] = []
        var matchingKeys = Set<String>()
        for operation in operations {
          guard let part = try CloudProjectFileHead.part(operation) else { continue }
          if let head = wanted[part.key], head.version == part.version {
            guard head.at == part.at, head.deviceId == part.deviceId else { throw CloudFailure.checksumMismatch }
            var seen = partsSeen[part.key] ?? PartsSeen(count: part.count, indexes: [])
            guard seen.count == part.count else { throw CloudFailure.checksumMismatch }
            seen.indexes.insert(part.index); partsSeen[part.key] = seen
            matchingKeys.insert(part.key)
            incoming.append(operation)
          }
        }
        // Companion delete-intent metadata is checked by the existing folder owner. It has no
        // effect without its selected archive and is never itself file-placement authority.
        if incoming.contains(where: { $0.kind == .archive }) {
          for operation in operations where (try CloudProjectFileHead.part(operation)) == nil { incoming.append(operation) }
        }
        guard matchingKeys == Set(wanted.keys) else { throw CloudFailure.checksumMismatch }
        try store.checkIdentity(incoming)
        let prepared = try await owner.validateIncoming(incoming, files: [])
        guard prepared.operations == incoming, prepared.files.isEmpty,
          kindsNotTaken(["project-folders"]).isEmpty,
          await stillTrusted(signer, writtenAt: entry.createdAt) else { throw CloudFailure.versionChanged }
        let receipt = try await owner.applyCurrentProjectFiles(prepared,
          origin: .init(deviceId: signer, sequence: sequence, committedAt: entry.createdAt, late: true))
        let verified = try await owner.verify(receipt)
        guard receipt.preparationId == prepared.preparationId,
          receipt.results.map(\.entityId).sorted() == incoming.map(\.entityId).sorted(), verified.verified,
          verified.counts == receipt.counts, verified.counts.blocked == 0 else { throw CloudFailure.checksumMismatch }
        if incoming == operations {
          // Every record of this package was validated, applied and read back. Its ordinary
          // history receipt is now complete too, so the later replay need not download it again.
          try store.finishApply(id: descriptor.segmentId, seq: sequence, digest: descriptor.sha256,
            operations: operations, committedAt: entry.createdAt, cursorKey: "none")
          try store.dropKindWaiting(sequence)
          try releaseAfterApply()
        } else { try store.set(mark, true) }
        receipts.append(receipt)
        placedHere += 1
      }
      guard partsSeen.allSatisfy({ previouslyVerifiedKeys.contains($0.key) || $0.value.indexes.count == $0.value.count }) else {
        throw CloudFailure.checksumMismatch
      }
      projectHeadsReadPending = false
      lastProjectHeadsGeneration = generation
      projectHeadsReadFailure = nil
      if !receipts.isEmpty { CloudSyncDiagnostics.shared.info("Current project-file pass finished; older versions continue separately.") }
    } catch let error as CancellationError { projectHeadsCatalogue = nil; throw error }
    catch {
      // An unavailable or incomplete optional index cannot stall the durable ordinary feed,
      // manufacture deletes, or create a scheduler loop. A new registration/explicit retry asks again.
      projectHeadsReadPending = false
      projectHeadsCatalogue = nil
      if let readGeneration {
        let attempts = (projectHeadsReadFailure?.generation == readGeneration ? projectHeadsReadFailure?.attempts ?? 0 : 0) + 1
        projectHeadsReadFailure = (readGeneration, CloudSyncBytes.now() + Self.parkedGap(attempts), attempts)
      }
      CloudSyncDiagnostics.shared.info("Current project-file list could not finish; ordinary file sync continues (" + CloudSyncDiagnostics.kind(error) + ").")
    }
    return receipts
  }

  private func discoverProjectContext(through target: CloudSequence, yieldAt: Date? = nil) async throws -> (receipts: [CloudImportReceipt], finished: Bool) {
    var cursor: CloudSequence = try store.value("brainSeq") ?? .zero
    guard cursor < target else { return ([], true) }
    discoveringProjectHeads = true; prioritizingArrival = true
    defer { discoveringProjectHeads = false; prioritizingArrival = false }
    var receipts: [CloudImportReceipt] = []
    var appliedAny = false
    while cursor < target {
      let page = try await transport.changes(after: cursor, limit: Self.feedPageLimit)
      guard page.headSeq >= target, page.nextAfter >= cursor, !page.segments.isEmpty else { throw CloudFailure.invalidRequest }
      if !firstUpload, cursor == .zero, page.segments.first?.seq == .init(2) { cursor = try await passOverFirstUpload() }
      let before = cursor
      for entry in page.segments where entry.seq <= target {
        try Task.checkCancellation()
        guard let n = UInt64(cursor.rawValue), n < UInt64.max, entry.seq == .init(n + 1) else { throw CloudFailure.invalidRequest }
        // fix9 C02: like the feed, discovery gives way to this Mac's own work at the 10-s slice; it resumes from
        // brainSeq on the next turn (every pack it took is applied or durably set aside).
        if let yieldAt, appliedAny, incomingSliceOver(yieldAt) {
          try store.set("headSeq", page.headSeq)
          return (receipts, false)
        }
        if entry.storageClass == .secrets {
          try store.transaction { try store.set("brainSeq", entry.seq); try store.set("secretsPending", true) }
        } else { receipts += try await receiveInFeed(entry) }
        cursor = entry.seq
        appliedAny = true
      }
      guard cursor > before else { throw CloudFailure.invalidRequest }
      try store.set("headSeq", page.headSeq)
    }
    return (receipts, true)
  }
  /// `reportedSeq`: the feed position last reported through POST /v1/applied. The service keeps it as this device's
  /// `appliedSeq` and shows it in the account's device list ("received", "receiving n items"). Advisory: a report
  /// that is refused or not answered leaves the pull done (what was applied stays applied) and is sent again later.
  private func reportApplied(_ cursor: CloudSequence) async throws {
    // A concurrent incoming turn does not retry advisory reports inside the same send.
    // The ordinary pull after its ACK reports both final positions once.
    guard !outgoingNetworkActive else { return }
    let previous: CloudSequence = try store.value("reportedSeq") ?? .zero
    let secrets: CloudSequence = try store.value("secretsSeq") ?? .zero
    let reportedSecrets: CloudSequence = try store.value("reportedSecretsSeq") ?? .zero
    guard cursor > previous || secrets > reportedSecrets else { return }
    let checkpointId: String? = try store.value("checkpointId")
    do {
      _ = try await transport.applied(brainSeq: cursor, secretsSeq: secrets, checkpointId: checkpointId)
      try store.set("reportedSecretsSeq", secrets)
      try store.set("reportedSeq", cursor)
    } catch CloudFailure.secretsLocked {
      // The protected position cannot be reported while this device is not approved; report memory alone.
      // A device that lost approval after reporting a protected position may be refused again: skip the report.
      do {
        _ = try await transport.applied(brainSeq: cursor, secretsSeq: reportedSecrets, checkpointId: checkpointId)
        try store.set("reportedSeq", cursor)
      } catch {}
    } catch let error as CancellationError { throw error }
    catch {}
  }
  /// An engine with NO memory domains (saved passwords alone, or nothing switched on yet). The memory feed is not
  /// consumed: its position stays where it is, so no memory pack is passed over, judged, counted or able to stop
  /// this Mac, and memory starts from that position once a memory kind is switched on. Saved passwords have their
  /// own position and go on. The applied position is not reported to the service meanwhile (it is advisory).
  private func pullSavedPasswordsOnly(_ earlier: [CloudImportReceipt]) async throws -> [CloudImportReceipt] {
    var receipts = earlier
    let position: CloudSequence = try store.value("secretsSeq") ?? .zero
    let page = try await transport.changes(after: position, limit: 1)
    guard page.headSeq >= position else { throw CloudFailure.invalidRequest }
    try store.set("headSeq", page.headSeq)
    guard !secretsDomains.isEmpty else { return receipts }
    if page.headSeq > position { try store.set("secretsPending", true) }
    do {
      receipts += try await pullSecretsOwned(through: page.headSeq)
      if (try store.value("secretsPending") as Bool?) == false { try store.execute("DELETE FROM metadata WHERE key=?", [Data("protectedFailure".utf8)]) }
    } catch {
      CloudSyncDiagnostics.shared.info("saved passwords restore (protected feed): " + CloudSecretsLog.caseName(error))
      if error is CancellationError { throw error }
      try store.set("secretsPending", true)
      try store.set("protectedFailure", "Saved passwords are waiting to finish restoring.")
    }
    if !receipts.isEmpty || coverageRefreshRequested || inventoryOwed { try await refreshCoverageBesideSync(after: receipts, sparing: moreFollows) }
    return receipts
  }
  /// Only slot 1, and only when the service states that a first upload exists: this Mac's position moves to 1
  /// and the feed is read from position 2. The upload is recorded by id for the screens; nothing of it is read.
  private func passOverFirstUpload() async throws -> CloudSequence {
    guard let checkpoint = try await transport.checkpoint() else { throw CloudFailure.invalidRequest }
    try store.transaction {
      try store.set("brainSeq", CloudSequence(1))
      try store.set("ignoredFirstUpload", checkpoint.checkpointId)
    }
    return CloudSequence(1)
  }
  // MARK: Device trust: the verdict for an incoming pack (cloud-device-trust-design.md section 3)

  /// Refusal reasons beside CloudPackVerdict's: a verified pack that repeats or contradicts an applied one.
  public static let repeatedPackReason = "repeated-pack"
  public static let packIdReusedReason = "pack-id-reused"
  public static let positionReusedReason = "position-reused"
  private enum Judged {
    /// The signature checks under the key this Mac's trusted list stores for `signer`.
    case apply(CloudSegmentDescriptor, signer: String)
    /// The device the service names is not trusted on this Mac.
    case held(device: String)
    case refused(reason: String)
  }
  /// The descriptor a feed entry states, or nil when a field is missing. Shape only; no judgement.
  private static func descriptor(of entry: CloudChangeEntry) -> CloudSegmentDescriptor? {
    guard entry.locked != true, let id = entry.segmentId, let request = entry.requestId, let purpose = entry.purpose,
      let domains = entry.domains, let epoch = entry.keyEpoch, let hash = entry.sha256, let size = entry.bytes,
      let count = entry.opCount, let format = entry.format, let signature = entry.signature else { return nil }
    return .init(segmentId: id, requestId: request, storageClass: entry.storageClass, purpose: purpose, domains: domains,
      keyEpoch: epoch, sha256: hash, bytes: size, opCount: count, format: format, signature: signature)
  }
  /// Asked for every feed entry BEFORE anything of it is downloaded. The device the service names for the entry
  /// selects the stored key; the signature under that key decides. No key on this Mac's list: the pack waits.
  /// "Own" is nothing special: an entry carrying this Mac's device id applies only if it checks under the key
  /// the list stores for that id. Nothing here asks the service, and no field inside the pack is read.
  private func judge(_ entry: CloudChangeEntry) async throws -> Judged {
    guard let device = entry.deviceId, (try? CloudSyncBytes.transportID(device)) != nil else {
      #if DEBUG
      if case .seam = trust { throw CloudFailure.unsupportedFormat }
      #endif
      return .refused(reason: CloudPackVerdict.noDevice)
    }
    switch trust {
    #if DEBUG
    case .seam:
      // Test seam: the closure is asked in `openPack`, at the point the old check ran.
      guard let descriptor = Self.descriptor(of: entry) else { throw CloudFailure.unsupportedFormat }
      return .apply(descriptor, signer: device)
    #endif
    case .list(let list):
      let current = await list.trustedSigningKey(deviceId: device)
      let historical = current == nil ? await list.historicalSigningKey(deviceId: device) : nil
      guard let key = current ?? (historical?.permits(entry.createdAt) == true ? historical?.key : nil) else { return .held(device: device) }
      guard let descriptor = Self.descriptor(of: entry) else { return .refused(reason: CloudPackVerdict.malformed) }
      switch descriptor.syncSignatureCheck(key: key, subject: subject) {
      case .valid:
        // A pack that verifies but repeats or contradicts what this Mac already applied (the same pack id at a
        // new position, a pack id with other bytes, another pack at an applied position) is refused with its
        // reason and the feed moves on. It used to stop the Mac for good.
        if let reason = try store.repeatedPackReason(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) { return .refused(reason: reason) }
        return .apply(descriptor, signer: device)
      // The key stored for this device cannot be read. Nothing is wrong with the pack, so it WAITS; refused, it
      // would be passed over though the pack may be perfectly good once the key is right.
      case .badKey: return .held(device: device)
      case .badSignature: return historical == nil ? .refused(reason: CloudPackVerdict.badSignature) : .held(device: device)
      }
    }
  }
  /// A pack whose signer was judged trusted: its remaining shape is checked, then it is downloaded, compared with
  /// its signed hash, opened and decoded. A failure here stops the pull and keeps the position, as before (S06):
  /// the signature was good, so nothing is passed over.
  private func openPack(_ entry: CloudChangeEntry, _ descriptor: CloudSegmentDescriptor, signer: String) async throws -> [CloudOperation] {
    guard descriptor.purpose.permits(entry.storageClass), !descriptor.domains.isEmpty, descriptor.keyEpoch > 0,
      descriptor.bytes > 0, descriptor.bytes <= 262_144, (1...256).contains(descriptor.opCount), descriptor.format == "td-ops-1",
      entry.getUrl != nil else { throw CloudFailure.unsupportedFormat }
    try CloudSyncBytes.transportID(descriptor.segmentId)
    try CloudSyncBytes.transportID(descriptor.requestId)
    guard try CloudSyncBytes.unbase64(descriptor.signature).count == 64 else { throw CloudFailure.checksumMismatch }
    #if DEBUG
    if case .seam(let verify) = trust { try await verify(descriptor, signer) }
    #endif
    let bytes = try await downloadEntry(entry)
    guard Int64(bytes.count) == descriptor.bytes, CloudSyncBytes.hash(bytes) == descriptor.sha256 else { throw CloudFailure.checksumMismatch }
    let envelope = try decodeEnvelope(bytes)
    guard envelope.blobId == descriptor.segmentId, envelope.epoch == descriptor.keyEpoch, envelope.storageClass == entry.storageClass,
      envelope.purpose == descriptor.purpose else { throw CloudFailure.checksumMismatch }
    let operations = try CloudSyncPack.decode(await port(for: entry.storageClass).open(envelope))
    try validateClasses(operations)
    guard operations.allSatisfy({ entry.storageClass == .brain ? (brainDomains.contains($0.domain) || $0.domain == Self.coverageDomain) : secretsDomains.contains($0.domain) }) else { throw CloudFailure.unsupportedFormat }
    guard operations.count == descriptor.opCount, Set(operations.map(\.domain)) == Set(descriptor.domains) else { throw CloudFailure.checksumMismatch }
    return operations
  }
  /// One feed entry, judged and then handled by its verdict. Whatever the verdict, the position named by
  /// `cursorKey` moves past the entry ("none": a position already passed is being read again).
  /// `fromWaitingList` (d24 U3): the pack stood on the list of packs that waited for their kind (`retryKindWaiting`).
  private func receive(_ entry: CloudChangeEntry, cursorKey: String, fromWaitingList: Bool = false) async throws -> [CloudImportReceipt] {
    let verdict: Judged
    if let (expected, prefetched) = prefetchedJudgments.removeValue(forKey: entry.seq.rawValue), expected == entry {
      // Earlier applies in this same window may have exposed a repeated pack id since prefetch judged it.
      if case .apply(let descriptor, _) = prefetched,
        let reason = try store.repeatedPackReason(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) {
        verdict = .refused(reason: reason)
      } else { verdict = prefetched }
    } else { verdict = try await judge(entry) }
    switch verdict {
    case .held(let device):
      try holdEntry(entry, device: device, cursorKey: cursorKey)
      return []
    case .refused(let reason):
      try refuseEntry(entry, reason: reason, cursorKey: cursorKey)
      return []
    case .apply(let descriptor, let signer):
      var receipts: [CloudImportReceipt] = []
      // d24 U3: a pack read again that this Mac already applied starts no release and never joins the waiting ones.
      if cursorKey == "none", try store.applied(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) { return [] }
      // R6: nothing of a device is applied while its older packs still wait here, whatever brought this pack up
      // (the feed, or a parked saved-password pack read again). Their release runs (or resumes) first. If trust
      // was withdrawn meanwhile, this pack waits with them. A pack read again ("none") is a late arrival.
      // A signer without a row may still have older packs past the list: once per signer its release reads the
      // feed again from the lowest unlisted position.
      // d24 U3 (24 Dec: the release of 13,000 packs stood still): a pack of the waiting list that lies before the release's
      // position has no older pack waiting. It was handed back to the release, which moved back to it at every fetch.
      let firstWaiting = try store.heldRow(signer)?.first(entry.storageClass)
      let waitingHere = firstWaiting.map { !fromWaitingList || $0 <= entry.seq } ?? false
      let pastTheList = try firstWaiting == nil && !unlistedCleared.contains(signer) && store.unlistedHeldFirst(entry.storageClass) != nil
      if waitingHere || pastTheList {
        // fix10 (live 0.23.7.11): the release a pack of this signer starts (here from catch-up, 24,463 packs) gives
        // way at this fetch's slice too; this pack then waits with the rest and goes in order when the release goes on.
        receipts += try await releaseTrustedHeld(only: [signer], yieldAt: releaseYieldAt)
        // The release may have taken this very pack and gone on past it.
        if cursorKey == "none", try store.applied(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) { return receipts }
        if let first = try store.heldRow(signer)?.first(entry.storageClass), !fromWaitingList || first <= entry.seq {
          try holdEntry(entry, device: signer, cursorKey: cursorKey)
          return receipts
        }
      }
      do { receipts += try await applyJudged(entry, descriptor, signer: signer, late: cursorKey == "none", cursorKey: cursorKey) }
      catch is CloudSyncTrustWithdrawn {
        // Stopped between prepare and apply: what was prepared is dropped and the pack waits like any other.
        try store.dropPrepared(descriptor.segmentId)
        try holdEntry(entry, device: signer, cursorKey: cursorKey)
      }
      return receipts
    }
  }
  /// A judged pack of a trusted signer: opened and applied. The origin handed to adapters is the verified signer,
  /// never the pack's own origin field; `late` marks an arrival out of feed order (its position and commit time
  /// stay the original ones).
  private var prioritizingArrival = false
  private static let pendingOwnFeedPrefix = "pending-own-feed:"
  /// 26 Dec (s39, measured: 10 % of a core for as long as a first upload runs): the own waiting packs whose bytes were
  /// decoded and compared since the app started, with their class. The bytes of a pack without a receipt never change in the
  /// store, so once is enough. Holds only packs that wait now; one that did not match is never in it.
  private var ownWaitingChecked: [String: CloudStorageClass] = [:]
  /// Tests: how many packs were decoded for it.
  private(set) var ownWaitingDecoded = 0
  /// These rows wait for this Mac's outgoing ACK, not for an incoming download.
  /// Only durable markers created after exact own-pack verification qualify.
  func pendingOwnFeedSequences() throws -> Set<String> {
    var skipped = Set<String>(), waiting: [String: CloudStorageClass] = [:]
    for mark in try store.rows("SELECT key,value FROM metadata WHERE key LIKE 'pending-own-feed:%'") {
      let key = String(decoding: mark[0], as: UTF8.self), seq = String(String(decoding: mark[0], as: UTF8.self).dropFirst(Self.pendingOwnFeedPrefix.count))
      guard let n = UInt64(seq), n > 0, let id = try? JSONDecoder().decode(String.self, from: mark[1]),
        let row = try store.rows("SELECT receipt FROM segments WHERE segmentId=? AND EXISTS (SELECT 1 FROM segment_bindings b WHERE b.segmentId=segments.segmentId AND b.deviceId=?)",
          [Data(id.utf8), Data(deviceId.utf8)]).first,
        row[0].isEmpty else {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
        continue
      }
      let storageClass = try ownWaitingChecked[id] ?? checkOwnWaiting(id)
      // d24 U9: a pack that is never sent again waits for no acknowledgement (saved passwords: as before).
      if storageClass == .brain, try !store.goesUpAgain(id, deviceId: deviceId) {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
        continue
      }
      waiting[id] = storageClass
      skipped.insert(seq)
    }
    ownWaitingChecked = waiting
    return skipped
  }
  /// The pack's bytes against its own description, remembered only when they match.
  private func checkOwnWaiting(_ id: String) throws -> CloudStorageClass {
    guard let row = try store.rows("SELECT bytes FROM segments WHERE segmentId=?", [Data(id.utf8)]).first else { throw CloudFailure.unavailable }
    ownWaitingDecoded += 1
    let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
    let bytes = try CloudSyncBytes.unbase64(segment.ciphertext)
    guard segment.descriptor.segmentId == id, Int64(bytes.count) == segment.descriptor.bytes,
      CloudSyncBytes.hash(bytes) == segment.descriptor.sha256 else { throw CloudFailure.checksumMismatch }
    ownWaitingChecked[id] = segment.descriptor.storageClass
    return segment.descriptor.storageClass
  }
  /// A locally sealed pack without an ACK must never echo through an adapter,
  /// including after a lost answer/restart. The feed only lists its position;
  /// acknowledgement still requires the existing byte-for-byte readback.
  /// d24 U9: only while that acknowledgement can come (`goesUpAgain`); else the entry takes the ordinary path and never
  /// waits for ever. Saved passwords keep the earlier rule.
  private func isOwnPendingEntry(_ entry: CloudChangeEntry) throws -> Bool {
    guard entry.deviceId?.lowercased() == deviceId.lowercased(), let id = entry.segmentId,
      let row = try store.rows("SELECT bytes,receipt FROM segments WHERE segmentId=?", [Data(id.utf8)]).first,
      row[1].isEmpty, try entry.storageClass != .brain || store.goesUpAgain(id, deviceId: deviceId) else { return false }
    let local = try JSONDecoder().decode(CloudSegment.self, from: row[0])
    let descriptor = local.descriptor
    guard descriptor.segmentId == id, descriptor.sha256 == entry.sha256, descriptor.bytes == entry.bytes,
      descriptor.storageClass == entry.storageClass, descriptor.keyEpoch == entry.keyEpoch,
      descriptor.domains == entry.domains, descriptor.requestId == entry.requestId,
      descriptor.opCount == entry.opCount, descriptor.format == entry.format,
      descriptor.purpose == entry.purpose, descriptor.signature == entry.signature else { throw CloudFailure.checksumMismatch }
    let bytes = try CloudSyncBytes.unbase64(local.ciphertext)
    guard Int64(bytes.count) == descriptor.bytes, CloudSyncBytes.hash(bytes) == descriptor.sha256 else { throw CloudFailure.checksumMismatch }
    return true
  }
  private func applyJudged(_ entry: CloudChangeEntry, _ descriptor: CloudSegmentDescriptor, signer: String, late: Bool, cursorKey: String) async throws -> [CloudImportReceipt] {
    // A position read again (release, check again) that was applied earlier: nothing is downloaded.
    if cursorKey == "none", try store.applied(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) { return [] }
    // 0.23.4 (fault 4a): this Mac's own pack whose sealed copy left at its acknowledgement is settled without a download.
    // A failure here falls through to the ordinary path (download and apply), said once in the log.
    if signer.lowercased() == deviceId.lowercased() {
      do {
        if try store.settleOwnReleasedPack(seq: entry.seq, segmentId: descriptor.segmentId, sha256: descriptor.sha256,
                                           committedAt: entry.createdAt, cursorKey: cursorKey) { return [] }
      } catch { _ = CloudSyncDiagnostics.shared.report("fetch: settling this Mac's own sent pack without a download", error) }
      // 26 Nov (cause D): every other pack this Mac sent itself is settled the same way; never applied over newer work.
      do {
        if try store.settleOwnSentPack(seq: entry.seq, segmentId: descriptor.segmentId, sha256: descriptor.sha256,
                                       committedAt: entry.createdAt, cursorKey: cursorKey) { return [] }
      } catch { _ = CloudSyncDiagnostics.shared.report("fetch: settling this Mac's own sent pack", error) }
      let pendingOwn: String? = try store.value(Self.pendingOwnFeedPrefix + entry.seq.rawValue)
      let sentOverlapping: Bool? = try store.value(Self.sentOverlappingPrefix + descriptor.segmentId)
      if onItsWay(descriptor.segmentId) || pendingOwn != nil || sentOverlapping == true,
         try isOwnPendingEntry(entry) {
        try store.set(Self.pendingOwnFeedPrefix + entry.seq.rawValue, descriptor.segmentId)
        try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
        return []
      }
    }
    // N2: a trusted pack of a kind this Mac does not take now (memory off here, or a kind this build does not
    // know) WAITS: nothing is downloaded, it is kept by position and applied as a late arrival once every kind it
    // names is taken here. It is never refused or passed over, and it stops nothing: the position moves on and
    // later packs (other kinds, other devices, saved passwords) go on. The kinds are the signed descriptor's.
    if !kindsNotTaken(descriptor.domains).isEmpty {
      try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
      return []
    }
    if discoveringProjectHeads, descriptor.domains.contains("project-folders") {
      try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
      return []
    }
    // The durable waiting list lets a fresh Mac discover project context behind old chat packs first.
    // No content is skipped: the selected history is replayed by priority once the feed has been discovered.
    if prioritizingArrival, cursorKey == "brainSeq", Self.waitingPriority(descriptor.domains) >= 5 {
      try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
      pullRequested = true
      return []
    }
    // d24: the owner's own job runs, or older packs of this kind were passed over for it: this one waits behind them.
    if cursorKey == "brainSeq", !passedOver.isDisjoint(with: descriptor.domains) {
      try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
      if busyOwners.isDisjoint(with: descriptor.domains) { pullRequested = true }
      return []
    }
    if await !ownersFree(descriptor.domains) {
      passedOver.formUnion(descriptor.domains)
      try waitForKind(entry, device: signer, domains: descriptor.domains, cursorKey: cursorKey)
      return []
    }
    lastPackStageApplying = false
    let operations = try await openPack(entry, descriptor, signer: signer)
    lastPackStageApplying = true
    return try await apply(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256,
      origin: .init(deviceId: signer, sequence: entry.seq, committedAt: entry.createdAt, late: late ? true : nil),
      operations: operations, cursorKey: cursorKey)
  }

  // MARK: Device trust: read at the moment of applying; release (design 3.4, 3.5; review R6)

  /// Thrown inside an apply when the pack's device is no longer trusted at that moment.
  private struct CloudSyncTrustWithdrawn: Error {}
  /// Trust is read again at the moment of applying, and so also when a prepared pack is replayed from the
  /// journal after a restart: stopping a device takes effect for everything not yet applied.
  private func stillTrusted(_ deviceId: String, writtenAt: Int64? = nil) async -> Bool {
    guard case .list(let list) = trust else { return true }
    if await list.trustedSigningKey(deviceId: deviceId) != nil { return true }
    return await list.historicalSigningKey(deviceId: deviceId)?.permits(writtenAt) == true
  }
  private func canReleaseHistory(_ deviceId: String, list: any CloudDeviceTrustPort) async -> Bool {
    if await list.trustedSigningKey(deviceId: deviceId) != nil { return true }
    return await list.historicalSigningKey(deviceId: deviceId) != nil
  }
  /// Releases the waiting packs of every device this Mac's list trusts NOW (all waiting devices, or `named`).
  /// Called at the start of every pull, so a release starts by itself after a trust click and resumes first after
  /// a restart, and before a newer pack of such a device is applied (`receive`).
  /// fix10: true when the last release pass stopped at `yieldAt` for this Mac's own work; its devices stay marked as
  /// releasing (each pack already applied moved its row on), so the next pull resumes the pass where it stopped.
  private var releaseGaveWay = false
  /// fix10: the slice end of the fetch that is running (nil outside one): a release started by a pack inside it uses it.
  private var releaseYieldAt: Date?
  private func releaseTrustedHeld(only named: Set<String>? = nil, yieldAt: Date? = nil) async throws -> [CloudImportReceipt] {
    releaseGaveWay = false
    guard case .list(let list) = trust else { return [] }
    // Whom to ask the list about. Named devices (a trust click, or a pack of that signer about to apply); or, at
    // the start of a pull, the devices whose release already began (resumed first after a restart) plus a few
    // listed devices in rotation. So a pull's cost does not grow with the number of waiting rows, and a device
    // trusted without any call from the wiring is still found.
    var candidates: [String], resuming = Set<String>()
    if let named { candidates = Array(named) }
    else {
      candidates = try store.releasingDevices()
      resuming = Set(candidates)
      let page = try store.heldDeviceIds(after: releaseScanAfter, limit: Self.releaseScanPerPull)
      releaseScanAfter = page.count < Self.releaseScanPerPull ? "" : (page.last ?? "")
      candidates += page
    }
    var devices = Set<String>(), withdrawn = Set<String>()
    for device in Set(candidates) {
      guard await canReleaseHistory(device, list: list) else {
        if resuming.contains(device) { withdrawn.insert(device) }
        continue
      }
      // A named device without a row: packs past the list may be its own (adoptUnlisted).
      if named != nil, try !store.adoptUnlisted(device) { continue }
      if try store.heldRow(device) != nil { devices.insert(device) }
    }
    if !withdrawn.isEmpty { try store.setReleasing(withdrawn, false) }
    guard !devices.isEmpty else { return [] }
    try store.setReleasing(devices, true)
    unlistedCleared.formUnion(devices)
    var receipts: [CloudImportReceipt] = []
    // With no memory kind switched on here the memory feed is not read at all, so no memory pack is released.
    if !brainDomains.isEmpty { receipts += try await releasePass(devices, storageClass: .brain, yieldAt: yieldAt) }
    if releaseGaveWay { pullRequested = true; return receipts }
    // Saved passwords have their own position; their pass runs once this Mac can open them.
    if let secretsContent, await secretsContent.state(storageClass: .secrets).available {
      receipts += try await releasePass(devices, storageClass: .secrets, yieldAt: yieldAt)
      if releaseGaveWay { pullRequested = true }
    }
    return receipts
  }
  /// Listed waiting devices asked about per pull, in rotation.
  static let releaseScanPerPull = 8
  private var releaseScanAfter = ""
  /// Trusted signers already released since packs went past the list (in memory; see `receive`).
  private var unlistedCleared: Set<String> = []
  /// ONE pass over the feed, in feed order, from the lowest first waiting position among `devices` up to this
  /// Mac's position for that class. Entries of other devices are passed over. Each waiting pack is judged under
  /// the stored key at that moment and applied with its ORIGINAL device, position and commit time, marked late;
  /// one that does not check is refused. The device's row moves forward pack by pack, so a restart resumes where
  /// the pass stopped; when the pass reaches this Mac's position the row's position is cleared. A device stopped
  /// during the pass keeps its remaining packs waiting. Nothing is recorded per pack: whatever verifies now is
  /// applied.
  /// fix10: `yieldAt` (the slice): once a pack of these devices was taken and the slice is over, the pass stops before the
  /// next position when this Mac's own work waits (beside a send: once that send's answer is in), `releaseGaveWay`.
  private func releasePass(_ devices: Set<String>, storageClass: CloudStorageClass, yieldAt: Date? = nil) async throws -> [CloudImportReceipt] {
    var active: [String: CloudSequence] = [:]
    for row in try store.heldRows() where devices.contains(row.deviceId) {
      if let first = row.first(storageClass) { active[row.deviceId] = first }
    }
    guard let start = active.values.min(), let from = UInt64(start.rawValue), from > 0 else { return [] }
    let end: CloudSequence = try store.value(storageClass == .brain ? "brainSeq" : "secretsSeq") ?? .zero
    var secretsEpoch = 0
    if storageClass == .secrets, let secretsContent { secretsEpoch = await secretsContent.state(storageClass: .secrets).epoch }
    var cursor = CloudSequence(from - 1), receipts: [CloudImportReceipt] = [], tookOne = false
    // d24 U3: the release fetched one pack at a time and waited for each; the next packs are now fetched ahead as in the
    // feed (`prefetchEntries`, the same two download places), and still judged and applied one by one in feed order. Not in
    // a turn beside a send that gives way after one pack: those downloads would be thrown away.
    let ahead = storageClass == .brain && (!outgoingNetworkActive || besideSendShareEnd != nil)
    defer { if ahead { discardPrefetchedEntries() } }
    scan: while cursor < end, !active.isEmpty {
      let page = try await transport.changes(after: cursor, limit: Self.feedPageLimit)
      guard !page.segments.isEmpty else { throw CloudFailure.invalidRequest }
      var fetchedAhead = 0
      for (index, entry) in page.segments.enumerated() {
        // fix11 D04: the release stops at its slice even when none of his own work waits, so the rest of the fetch (his
        // other devices' chats, memory and saved passwords) is read in the same turn; the release goes on next turn.
        if let yieldAt, tookOne, outgoingNetworkActive ? besideSendOver() : Date() >= yieldAt { releaseGaveWay = true; return receipts }
        guard let previous = UInt64(cursor.rawValue), previous < UInt64.max - 1, entry.seq == CloudSequence(previous + 1) else { throw CloudFailure.invalidRequest }
        if entry.seq > end { break scan }
        cursor = entry.seq
        // A saved-password pack the service now serves as locked names no device: it is parked (kept and
        // retried) as in the ordinary pull, and judged when it can be read with its descriptor.
        // A cleared position holds no password pack at all: nothing to keep or retry.
        if entry.isClearedPosition { continue }
        if storageClass == .secrets, entry.storageClass == .secrets, entry.locked == true {
          try parkPack(entry.seq, reason: CloudSyncStore.lockedPack)
          continue
        }
        guard entry.storageClass == storageClass, let device = entry.deviceId, let first = active[device], entry.seq >= first else { continue }
        tookOne = true
        if ahead {
          if fetchedAhead == 0 {
            let next = page.segments[index...].filter { later in
              guard later.storageClass == storageClass, later.seq <= end, let from = later.deviceId.flatMap({ active[$0] }) else { return false }
              return later.seq >= from
            }.prefix(Self.parallelEntryDownloads)
            discardPrefetchedEntries()
            await prefetchEntries(Array(next))
            fetchedAhead = next.count
          }
          fetchedAhead -= 1
        }
        var stopped = false
        if storageClass == .secrets, let older = entry.keyEpoch, older < secretsEpoch {
          // Sealed with a saved-password key the newer key replaced: recorded once, as in the ordinary pull.
          try supersedePack(entry.seq, keyEpoch: older)
        } else {
          switch try await judge(entry) {
          case .held:
            stopped = true
          case .refused(let reason):
            try refuseEntry(entry, reason: reason, cursorKey: "none")
          case .apply(let descriptor, let signer):
            do {
              receipts += try await applyJudged(entry, descriptor, signer: signer, late: true, cursorKey: "none")
              // d24 U3: a pack that also stood on the list of waiting packs leaves it once it is applied.
              if try store.kindWaiting(entry.seq), try store.applied(id: descriptor.segmentId, seq: entry.seq, digest: descriptor.sha256) {
                try store.dropKindWaiting(entry.seq)
                try store.execute("DELETE FROM metadata WHERE key=?", [Data((Self.kindWaitingRetryPrefix + entry.seq.rawValue).utf8)])
              }
            }
            catch is CloudSyncTrustWithdrawn {
              try store.dropPrepared(descriptor.segmentId)
              stopped = true
            }
            catch let failure as CloudFailure where failure == .checksumMismatch || failure == .unsupportedFormat {
              // A pack with a good signature that cannot be opened or does not match its hash (S06). It is not
              // passed over; the release of THIS device stops at it, its packs go on waiting in order, and the
              // pull goes on for everyone else instead of failing every time.
              stopped = true
            }
          }
        }
        if stopped {
          // Trust was removed during the pass: this pack and the device's later ones go on waiting.
          try store.setHeldPosition(deviceId: device, storageClass: storageClass, to: entry.seq)
          try store.setReleasing([device], false)
          active.removeValue(forKey: device)
        } else {
          try store.released(deviceId: device, storageClass: storageClass, next: CloudSequence(previous + 2),
            domains: entry.domains ?? [], operations: entry.opCount ?? 0)
        }
      }
    }
    // The pass reached this Mac's position: nothing of these devices waits in this class any more.
    for device in active.keys { try store.setHeldPosition(deviceId: device, storageClass: storageClass, to: nil) }
    return receipts
  }
  /// REFUSED: nothing is fetched or applied; the pack is recorded for the screens ("check again") and the
  /// position moves on in the same transaction. Never a stall.
  private func refuseEntry(_ entry: CloudChangeEntry, reason: String, cursorKey: String) throws {
    guard cursorKey == "none" || ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
    try store.transaction {
      try store.recordRefused(seq: entry.seq, storageClass: entry.storageClass, deviceId: entry.deviceId, reason: reason)
      if cursorKey != "none" { try store.set(cursorKey, entry.seq) }
    }
  }
  /// HELD: nothing is fetched, opened, merged or shown to an adapter. Only the device's waiting row changes (its
  /// first waiting position and the counts the service reported), and the position moves on in the same
  /// transaction, so the pack is counted once and never stops the feed or a trusted device's change behind it.
  /// A waiting pack is no gap: readiness, coverage and Continue never look at this table.
  private func holdEntry(_ entry: CloudChangeEntry, device: String, cursorKey: String) throws {
    guard cursorKey == "none" || ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
    let listed = try store.transaction { () throws -> Bool in
      // A pack prepared while its device was still trusted (a journal left by a restart) is dropped with it.
      if let id = entry.segmentId { try store.dropPrepared(id) }
      let listed = try store.hold(deviceId: device, seq: entry.seq, storageClass: entry.storageClass, domains: entry.domains ?? [], operations: entry.opCount ?? 0)
      if cursorKey != "none" { try store.set(cursorKey, entry.seq) }
      return listed
    }
    // Past the list (no row): if this device is trusted later, its release must read the feed again.
    if !listed { unlistedCleared.remove(device) }
  }
  /// The kinds named in a pack that no adapter on this Mac takes now (the engine's own coverage kind is taken).
  private func kindsNotTaken(_ domains: [String]) -> Set<String> {
    Set(domains.filter { $0 != Self.coverageDomain && (adapters[$0] == nil || held.contains($0)) })
  }
  /// d24 (24 Dec, his Mac): one waiting pack of his project files waited 72 s (76 and 41 s before) for the folders' own look,
  /// and with it the fetch, the read-back of the pack that had just gone up and every pack behind it: one pack went up in six
  /// minutes. An owner whose job runs gets a moment; then its packs wait by position, like those of a kind not taken now, and
  /// are asked for the moment that job ends. Nothing counts as a failed try. Kinds named here are busy until `ownerIsFree`.
  private var busyOwners: Set<String> = []
  /// Kinds with packs passed over this way: a later pack of the kind goes behind them until none waits (order within a kind).
  private var passedOver: Set<String> = []
  private var ownerPatience: Duration = .seconds(1)
  /// Tests: a short moment.
  func setOwnerPatience(_ patience: Duration) { ownerPatience = patience }
  private func ownersFree(_ domains: [String]) async -> Bool {
    for domain in domains {
      if busyOwners.contains(domain) { return false }
      guard let owner = adapters[domain] as? any CloudImportTurn else { continue }
      // Named before it is asked, so its "free" can never come before the name.
      busyOwners.insert(domain)
      if await owner.importTurn(within: ownerPatience, free: { [weak self] in Task { await self?.ownerIsFree(domain) } }) {
        busyOwners.remove(domain)
        continue
      }
      guard busyOwners.contains(domain) else { continue }
      stateLine("busy:" + domain, domain + " is busy on this Mac; its arriving packs wait in order, everything else goes on")
      return false
    }
    return true
  }
  private func ownerIsFree(_ domain: String) {
    guard busyOwners.remove(domain) != nil else { return }
    pullRequested = true
    scheduleSend()
  }
  /// N2: keeps a trusted pack whose kind this Mac does not take; the position moves on in the same transaction.
  private func waitForKind(_ entry: CloudChangeEntry, device: String, domains: [String], cursorKey: String) throws {
    guard cursorKey == "none" || ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
    try store.transaction {
      if let id = entry.segmentId { try store.dropPrepared(id) }
      try store.waitForKind(seq: entry.seq, storageClass: entry.storageClass, deviceId: device, domains: domains)
      if cursorKey != "none" { try store.set(cursorKey, entry.seq) }
    }
  }
  /// N2: packs that waited for a kind this Mac now takes are read again in feed order and judged afresh (trust is
  /// read again; a release of their device comes first, as for any late arrival). Rows whose kinds are still not
  /// taken are not touched. A pack that verifies but cannot be opened stays waiting and stops nothing.
  /// 26 Nov (MacBook, 30,486 waiting packs): the waiting packs are read a feed page at a time (one request per
  /// `feedPageLimit` positions, not one per pack), and one pull takes at most `kindWaitingPerPull` of them; the
  /// rest follow in the next pull, so a long catch-up never holds the engine for hours and sends go in between.
  static let kindWaitingPerPullDefault = 1_024
  /// Own listed packs settled locally per pull (cause D); the rest in the next pulls.
  static let ownListedPerPull = 256
  /// Review S2: own listed positions that could not be settled in this run (memory only; a restart tries them once more).
  private var ownListedUnsettled: Set<String> = []
  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): the store's count of rows added to the waiting lists when the last look found
  /// nothing to do there (nil: look at the next fetch). See `retryKindWaiting` and `pullOwned`.
  private var ownListedQuietAt: Int?
  private var kindWaitingQuiet: (listsAdded: Int, taking: Set<String>, held: Set<String>)?
  /// Tests: how often the waiting lists and the send queue were really read.
  struct QuietReads: Equatable, Sendable { var kindWaiting = 0, ownListed = 0, queue = 0, epoch = 0 }
  private(set) var quietReads = QuietReads()
  var kindWaitingPerPull = CloudSyncEngine.kindWaitingPerPullDefault
  /// Tests: a small bound shows the catch-up going on over several pulls.
  func setKindWaitingPerPull(_ count: Int) { kindWaitingPerPull = max(1, count) }
  /// Review M2: where the next fetch resumes (in memory). Rows that cannot be opened stay listed, so always starting
  /// from the lowest position could take the same ones for ever and never reach the rows behind them.
  private var kindWaitingResumeAfter: [Int: UInt64] = [:]
  private var appliedWaitingSweepPending = true
  private struct KindWaitingRetry: Codable { let reason: String; let nextAt: Int64; let attempts: Int }
  private struct KindWaitingEntryMissing: Error {}
  private struct KindWaitingOwnerNotReady: Error {}
  static let kindWaitingRetryPrefix = "kind-waiting-retry:"
  /// The first key after every `kind-waiting-retry:` key (';' follows ':'), so the range read uses the key index.
  static let kindWaitingRetryEnd = "kind-waiting-retry;"
  /// fix9 C03: failures that say nothing about one pack: no network, a local pause, a transfer, or the service unavailable,
  /// slowing down or refusing the account.
  static func isAccountWideFailure(_ error: Error) -> Bool {
    // A read link that ran out (or an object gone) belongs to that pack: it keeps its own back-off.
    if (error as NSError).domain == NSURLErrorDomain { return true }
    guard let failure = error as? CloudFailure else { return false }
    switch failure {
    case .unavailable, .budgetPaused, .deviceRevoked, .gateClosed, .storageRequired: return true
    case .remote(let detail): return detail.retryable || CloudSyncTransport.accountCodes.contains(detail.code)
    default: return false
    }
  }
  /// fix9 C03: the earliest per-pack catch-up back-off, so a timer wakes the fetch when it ends.
  func nextKindWaitingRetry() -> Int64? {
    guard let rows = try? store.rows("SELECT value FROM metadata WHERE key>=? AND key<?",
      [Data(Self.kindWaitingRetryPrefix.utf8), Data(Self.kindWaitingRetryEnd.utf8)]) else { return nil }
    let now = CloudSyncBytes.now()
    return rows.compactMap { try? JSONDecoder().decode(KindWaitingRetry.self, from: $0[0]).nextAt }.filter { $0 > now }.min()
  }
  /// First arrival: usable project context before old memory and conversations. Order within each
  /// priority stays the feed order (including the existing resume rotation after a bounded pass).
  static func waitingPriority(_ domains: [String]) -> Int {
    domains.map { domain in
      switch domain {
      case "brain/memory/i01": return 0
      case "projects", "dev-processes", "project-folders", "brain/files/i09", "brain/files/i26": return 1
      case "agents", "routines": return 2
      case "accounts", "settings": return 3
      case "brain/memory/i04", "brain/memory/i05": return 4
      case "brain/memory/i02", "brain/memory/i03", "brain/memory/i06": return 5
      case "brain/files/i08", "brain/files/i20", "sessions", "chats", "conversations": return 6
      default: return 4
      }
    }.min() ?? 4
  }
  /// One descriptor page, bounded by feedPageLimit. Reused across passes; signed download URLs are refreshed soon.
  private var kindWaitingPage: (entries: [String: CloudChangeEntry], range: ClosedRange<UInt64>, expires: Date)?
  #if DEBUG
  struct CatchupPass: Sendable {
    let started: Date
    let finished: Date
    let attempted: Int
    let removed: Int
    let remaining: Int
  }
  private(set) var debugCatchupPasses: [CatchupPass] = []
  private(set) var debugScheduledSendTurns = 0
  private var debugCatchupTracking = false
  func debugTrackCatchup() { debugCatchupTracking = true }
  /// Changes only the slice length. The real scheduler, Date clock and tasks still run themselves.
  func debugSetCatchupSeconds(_ seconds: TimeInterval) { scheduledCatchupSeconds = max(0, seconds) }
  var debugPullRequested: Bool { pullRequested }
  func debugClearPullRequested() { pullRequested = false }
  /// fix9 tests: the next project-file list may go up now (no gap or back-off), and this Mac has its own work waiting.
  func debugAllowProjectHeadsPublish() {
    projectHeadsPublishRetryAt = 0
    try? store.execute("DELETE FROM metadata WHERE key=?", [Data(CloudProjectHeadsRound.key.utf8)])
  }
  func debugSetProjectHeadsPortion(_ files: Int) { projectHeadsPortion = files }
  func debugRequestSend() { sendRequested = true }
  var debugKindWaitingStamps: Int {
    (try? store.rows("SELECT key FROM metadata WHERE key>=? AND key<?", [Data(Self.kindWaitingRetryPrefix.utf8), Data(Self.kindWaitingRetryEnd.utf8)]).count) ?? -1
  }
  /// A fetch with the scheduler's time slice, as `scheduleSend` runs it (tests).
  func debugPull(slice: TimeInterval, catchupSlice: TimeInterval? = nil) async throws -> [CloudImportReceipt] {
    try await pull(waiting: false, pageLimit: nil, slice: slice, catchupSlice: catchupSlice)
  }
  #endif
  /// Catch-up has its own longer slice, still at most kindWaitingPerPull packs and in the same order. Coverage
  /// refreshes once in pullOwned after that batch. Slow owners still yield to this Mac's waiting work at the bound.
  private func retryKindWaiting(until: Date? = nil, yieldAt: Date? = nil, maximumPriority: Int? = nil) async throws -> [CloudImportReceipt] {
    if kindWaitingStampsClearPending {
      try store.execute("DELETE FROM metadata WHERE key>=? AND key<?", [Data(Self.kindWaitingRetryPrefix.utf8), Data(Self.kindWaitingRetryEnd.utf8)])
      kindWaitingStampsClearPending = false
    }
    if appliedWaitingSweepPending {
      // d24 U3: rows an earlier build left behind for packs its release had applied (867 on the Mac mini). Once per launch.
      let gone = try store.dropAppliedKindWaiting()
      appliedWaitingSweepPending = false
      if gone > 0 { CloudSyncDiagnostics.shared.info("catch-up: \(gone) waiting packs were already taken; their waiting notes are cleared") }
    }
    // 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): with 28,000 packs waiting for kinds this Mac does not take, every fetch read and
    // decoded all of them to find none to take. Which ones can be taken changes only when a row is added, a kind is
    // taken or let go (`adapters`), or a kind is held or taken again (`held`): while none of these moved since a read
    // that found nothing, the pass is the empty pass below, without the read.
    let listsAdded = store.waitingListsAdded, taking = Set(adapters.keys)
    if let quiet = kindWaitingQuiet, quiet.listsAdded == listsAdded, quiet.taking == taking, quiet.held == held {
      kindWaitingResumeAfter = [:]
      firstReads.rounds += 1
      return []
    }
    let started = Date()
    quietReads.kindWaiting += 1
    var receipts: [CloudImportReceipt] = []
    let pendingOwn = try pendingOwnFeedSequences()
    let releasing = try releaseWaitsFrom()
    let takenKinds = try store.kindWaitingRows().filter { !pendingOwn.contains($0.seq.rawValue) && kindsNotTaken($0.domains).isEmpty }
    let eligible = takenKinds.filter { !Self.waitsInRelease(releasing, device: $0.deviceId, storageClass: $0.storageClass, seq: $0.seq) }
    let rows = eligible.filter { row in maximumPriority.map { Self.waitingPriority(row.domains) <= $0 } ?? true }
    // Rows left for a running release are not "nothing to take": the quiet mark looks at every row of a taken kind.
    kindWaitingQuiet = takenKinds.isEmpty ? (listsAdded: listsAdded, taking: taking, held: held) : nil
    // From just after the last row taken, then round to the start.
    let groups = Dictionary(grouping: rows) { Self.waitingPriority($0.domains) }
    let ordered = groups.keys.sorted().flatMap { priority in
      let group = groups[priority]!, resume = kindWaitingResumeAfter[priority] ?? 0
      return group.filter { (UInt64($0.seq.rawValue) ?? 0) > resume } + group.filter { (UInt64($0.seq.rawValue) ?? 0) <= resume }
    }
    var taken = 0, left = 0, stoppedEarly = false, ownerBusy = false
    defer { discardPrefetchedEntries() }
    for (index, row) in ordered.enumerated() {
      if taken >= kindWaitingPerPull { stoppedEarly = true; break }
      if let until, taken > 0, Date() >= until { stoppedEarly = true; break }
      // fix9 C04: as in 0.23.7, this Mac's own waiting work goes after the 10-s slice; the rest follows at once.
      if let yieldAt, taken > 0, incomingSliceOver(yieldAt) { stoppedEarly = true; pullRequested = true; break }
      if row.storageClass == .secrets {
        guard let secretsContent, await secretsContent.state(storageClass: .secrets).available else { continue }
      }
      guard let n = UInt64(row.seq.rawValue), n > 0 else { try store.dropKindWaiting(row.seq); left += 1; continue }
      let retryKey = Self.kindWaitingRetryPrefix + row.seq.rawValue
      if let retry: KindWaitingRetry = try store.value(retryKey), retry.nextAt > CloudSyncBytes.now() { continue }
      // d24: an owner in the middle of its own job: its packs keep their place, the other kinds are taken.
      guard await ownersFree(row.domains) else { ownerBusy = true; continue }
      taken += 1
      // Advance before any fallible work, so a failure cannot reset this pass to its first row.
      let priority = Self.waitingPriority(row.domains), resumeBefore = kindWaitingResumeAfter[priority]
      kindWaitingResumeAfter[priority] = n
      do {
        if kindWaitingPage.map({ !$0.range.contains(n) || $0.expires <= Date() }) ?? true {
          let read = try await transport.changes(after: CloudSequence(n - 1), limit: Self.feedPageLimit)
          let expiry = read.segments.compactMap(\.expiresAt).min().map {
            Date(timeIntervalSince1970: Double($0) / 1000 - 5)
          } ?? Date().addingTimeInterval(60)
          kindWaitingPage = (Dictionary(read.segments.map { ($0.seq.rawValue, $0) }, uniquingKeysWith: { first, _ in first }),
            n...max(n, read.segments.compactMap { UInt64($0.seq.rawValue) }.max() ?? n), expiry)
        }
        if prefetchedEntries[row.seq.rawValue] == nil {
          discardPrefetchedEntries()
          let candidates = ordered[index..<min(ordered.count, index + Self.parallelEntryDownloads)]
            .compactMap { kindWaitingPage?.entries[$0.seq.rawValue] }
          await prefetchEntries(candidates)
        }
        if row.storageClass == .brain, kindWaitingPage?.entries[row.seq.rawValue]?.isClearedPosition == true {
          // The service gave this pack's space back (every computer had named it): there is nothing left to take.
          try dropClearedWaiting(row.seq, retryKey: retryKey); left += 1; continue
        }
        guard let entry = kindWaitingPage?.entries[row.seq.rawValue], entry.storageClass == row.storageClass else {
          throw KindWaitingEntryMissing()
        }
        // Keep a durable pending own row until its idempotent commit is ACKed.
        // Do not let the ordinary eligible-kind cleanup drop this deferred row.
        if try isOwnPendingEntry(entry) { continue }
        // fix9 join: an owner that is not ready for this one pack ("unavailable" from its apply) is this pack's own
        // back-off; it must never end the pass and hold every later pack behind it.
        do { receipts += try await receive(entry, cursorKey: "none", fromWaitingList: true) }
        catch CloudFailure.unavailable { throw KindWaitingOwnerNotReady() }
        // Its job began while this pack was fetched: the pack waits on, and this kind starts again at it.
        if !busyOwners.isDisjoint(with: row.domains) { kindWaitingResumeAfter[priority] = resumeBefore; ownerBusy = true; continue }
        if kindsNotTaken(row.domains).isEmpty { try store.dropKindWaiting(row.seq); left += 1 }
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(retryKey.utf8)])
      } catch let error as CancellationError { throw error }
      catch where Self.isAccountWideFailure(error) {
        // fix9 C03: the network, a pause or the service's own answer for the whole account is not this pack's fault.
        // The pass ends without stamping rows (as in 0.23.7); the feed below meets the same failure and its retry.
        // The next pass starts again at this row, so the packs keep their feed order.
        kindWaitingResumeAfter[priority] = resumeBefore
        stoppedEarly = true
        CloudSyncDiagnostics.shared.info("Catch-up paused at pack " + row.seq.rawValue + " (" + CloudSyncDiagnostics.kind(error) + "); it goes on with the next fetch.")
        break
      }
      catch {
        let previous: KindWaitingRetry? = try store.value(retryKey)
        let reason = "Waiting pack " + row.seq.rawValue + " could not finish (" + CloudSyncDiagnostics.kind(error) + "). Later packs continue."
        let attempts = (previous?.attempts ?? 0) + 1
        try store.set(retryKey, KindWaitingRetry(reason: reason, nextAt: CloudSyncBytes.now() + Self.parkedGap(attempts), attempts: attempts))
        if previous?.reason != reason { CloudSyncDiagnostics.shared.info(reason) }
      }
    }
    // Not a whole round while an owner was passed over: nobody's first read ends by it.
    if ownerBusy { stoppedEarly = true }
    if !stoppedEarly { kindWaitingResumeAfter = [:] }
    if !passedOver.isEmpty {
      let own = try pendingOwnFeedSequences()
      for domain in passedOver where try !store.kindWaitingHolds(domain, after: 0, skipping: own, taken: { _ in true }) { passedOver.remove(domain) }
    }
    firstReads.taken += taken
    if !stoppedEarly { firstReads.rounds += 1 }
    // A productive batch continues immediately while eligible rows remain, including rows added
    // during an adapter await. A failed/backed-off batch never asks itself to spin again.
    let stillPendingOwn = try pendingOwnFeedSequences()
    let remaining = try takeableWaiting(skipping: stillPendingOwn)
    if left > 0 && remaining > 0 {
      pullRequested = true
      // Do not turn an otherwise empty send into a full settled-record maintenance walk.
      // A real queued edit still goes before the next catch-up (enqueue also requests it).
      if try store.hasQueued() { sendRequested = true }
    }
    #if DEBUG
    if debugCatchupTracking {
      debugCatchupPasses.append(.init(started: started, finished: Date(), attempted: taken, removed: left, remaining: remaining))
    }
    #endif
    if taken > 0 {
      CloudSyncDiagnostics.shared.info("catch-up: \(left) waiting packs taken in \(Int(Date().timeIntervalSince(started).rounded())) s; \(remaining) of the kinds this Mac takes still wait")
    }
    return receipts
  }
  private func dropClearedWaiting(_ seq: CloudSequence, retryKey: String) throws {
    try store.transaction {
      try store.dropKindWaiting(seq)
      try store.execute("DELETE FROM metadata WHERE key=?", [Data(retryKey.utf8)])
    }
    CloudSyncDiagnostics.shared.info("space: waiting pack " + seq.rawValue + " was cleared in the Cloud (only replaced versions); it leaves the waiting list")
  }
  private func decodeEnvelope(_ bytes: Data) throws -> CloudContentEnvelope {
    try CloudWire.decode(CloudContentEnvelope.self, from: bytes,
      allowedKeys: ["v", "suite", "class", "purpose", "epoch", "blobId", "codec", "plainBytes", "nonce", "ciphertext", "tag"], maximumBytes: CloudWire.maximumBlobBytes)
  }
  /// Applies one feed pack. If an adapter refuses records ("cannot apply these"), the pack is applied again one
  /// record at a time: refused records are parked durably with a reason (later versions wait behind them),
  /// everything else applies, and the feed position advances. Any other error stops the pack, as before.
  private func apply(id: String, seq: CloudSequence, digest: String, origin: CloudImportOrigin, operations: [CloudOperation], cursorKey: String = "brainSeq") async throws -> [CloudImportReceipt] {
    if try store.applied(id: id, seq: seq, digest: digest) { return [] }
    try validateClasses(operations)
    if operations.contains(where: { $0.domain == "project-folders" }) { projectHeadsPublishNeeded = true }
    let parked = try await parkedIndex()
    if !operations.contains(where: { parked.blocks($0) != nil }) {
      do { return try await applyWhole(id: id, seq: seq, digest: digest, origin: origin, operations: operations, cursorKey: cursorKey) }
      catch let error where Self.isRecordRefusal(error) {}
    }
    let (receipts, conflicts) = try await applyIndividually(operations, origin: origin, journalPrefix: id)
    try store.finishApply(id: id, seq: seq, digest: digest, operations: operations,
      remembering: operations.filter { !conflicts.contains($0.opId) }, committedAt: origin.committedAt, cursorKey: cursorKey)
    try releaseAfterApply()
    return receipts
  }
  private func applyWhole(id: String, seq: CloudSequence, digest: String, origin: CloudImportOrigin, operations: [CloudOperation], cursorKey: String) async throws -> [CloudImportReceipt] {
    do { try store.checkIdentity(operations) }
    catch let failure as CloudFailure where failure == .idReused || failure == .invalidRequest { throw CloudSyncIdentityRefused() }
    // Device trust: read again before anything of the pack takes effect, a coverage correction included.
    guard await stillTrusted(origin.deviceId, writtenAt: origin.committedAt) else { throw CloudSyncTrustWithdrawn() }
    // Own records whose files already left this Mac are not handed back to the adapter (no download back);
    // coverage corrections are the engine's own records.
    try applyCoverageCorrections(operations, signer: origin.deviceId)
    let forAdapter = try operations.filter { try $0.domain != Self.coverageDomain && !ownWithDroppedFile($0) }
    var journal: CloudSyncJournal? = nil
    if let row = try store.rows("SELECT bytes FROM prepare_journal WHERE segmentId=?", [Data(id.utf8)]).first {
      let saved = try? JSONDecoder().decode(CloudSyncJournal.self, from: row[0])
      if let saved, saved.seq == seq, saved.digest == digest, saved.origin.deviceId == origin.deviceId, saved.origin.sequence == origin.sequence,
        Set(saved.prepared.flatMap(\.operations).map(\.opId)).isSubset(of: Set(operations.map(\.opId))) { journal = saved }
      // X1 (13 Nov): a journal that does not match this pack is not a reason to stop the feed: it is dropped and the
      // pack is prepared again from its own records.
      else { try store.execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data(id.utf8)]) }
    }
    if journal == nil {
      var prepared: [CloudPreparedImport] = []
      let domains = Set(forAdapter.map(\.domain)).sorted()
      for domain in domains {
        guard let adapter = adapters[domain] else { throw CloudFailure.unsupportedFormat }
        let incoming = forAdapter.filter { $0.domain == domain }
        let files = try await incomingFiles(incoming)
        let plan = try await adapterStep(id) { try await adapter.validateIncoming(incoming, files: files) }
        guard plan.operations == incoming, plan.files == files else { throw CloudFailure.checksumMismatch }
        prepared.append(plan)
      }
      let fresh = CloudSyncJournal(id: id, seq: seq, digest: digest, origin: origin, prepared: prepared, domains: domains)
      try store.stage(id, fresh)
      journal = fresh
    }
    guard let journal else { throw CloudFailure.unavailable }
    var receipts: [CloudImportReceipt] = []
    for (domain, prepared) in zip(journal.domains, journal.prepared) {
      guard let adapter = adapters[domain] else { throw CloudFailure.unsupportedFormat }
      for file in prepared.files { _ = try await sealedFile(file.reference, sourceId: file.sourceId) }
      // Device trust: read again at the moment of applying (also when this journal is replayed after a restart).
      guard await stillTrusted(origin.deviceId, writtenAt: origin.committedAt) else { throw CloudSyncTrustWithdrawn() }
      let receipt = try await adapterStep(id) { try await adapter.applyPrepared(prepared, origin: origin) }
      try fault(.duringApply)
      guard receipt.preparationId == prepared.preparationId, receipt.results.map(\.entityId).sorted() == prepared.operations.map(\.entityId).sorted() else { throw CloudFailure.unavailable }
      if receipt.results.contains(where: { $0.status == .blocked }) || receipt.counts.blocked > 0 { throw CloudSyncItemsBlocked(reason: "") }
      let verification = try await adapter.verify(receipt)
      guard verification.verified, verification.counts == receipt.counts, verification.counts.blocked == 0 else { throw CloudFailure.checksumMismatch }
      receipts.append(receipt)
    }
    try store.finishApply(id: id, seq: seq, digest: digest, operations: operations, committedAt: origin.committedAt, cursorKey: cursorKey)
    try releaseAfterApply()
    // Coverage is refreshed once per pull (pullOwned), not per pack: an inventory walks every source.
    return receipts
  }

  // MARK: Poison records (contract: CloudRecordRefusal)

  private struct CloudSyncItemsBlocked: Error { let reason: String }
  private static let individualPreparation = "td-sync-individual"
  /// Journal marker for own records not handed back to the adapter (their files already left this Mac).
  private static let ownPreparation = "td-sync-own"
  private struct CloudSyncIdentityRefused: Error {}
  /// X1 (13 Nov, the owner's Mac mini stuck at 404 of 407): an adapter that cannot take records of a pack (its own
  /// identity or shape check, e.g. memory's `idReused` for a row another Mac re-sent under its own name) used to
  /// throw a plain CloudFailure out of the feed loop: the pack's journal replayed the same failure every minute and
  /// nothing after it, and nothing of this Mac's own, moved. Now it is a record refusal: the pack is applied record
  /// by record, the ones that cannot be taken are parked and listed, and the feed goes on.
  struct CloudSyncAdapterRefused: Error { let reason: String }
  static func isLocalContentFailure(_ error: Error) -> Bool {
    guard let failure = error as? CloudFailure else { return false }
    switch failure {
    case .idReused, .invalidRequest, .unsupportedFormat, .checksumMismatch, .versionChanged: return true
    default: return false
    }
  }
  /// Runs one adapter call; a content refusal of the adapter drops the pack's journal and becomes a record refusal.
  private func adapterStep<T>(_ journalKey: String, _ body: () async throws -> T) async throws -> T {
    do { return try await body() }
    catch let error where Self.isLocalContentFailure(error) {
      try store.execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data(journalKey.utf8)])
      try store.dropPrepared(journalKey)
      throw CloudSyncAdapterRefused(reason: "This Mac could not take this record (\(CloudSyncDiagnostics.kind(error))). It is kept and tried again.")
    }
  }
  private static func isRecordRefusal(_ error: Error) -> Bool {
    error is CloudRecordRefusal || error is CloudSyncItemsBlocked || error is CloudSyncIdentityRefused || error is CloudSyncAdapterRefused
  }
  private struct ParkedRecord {
    let op: CloudOperation, origin: CloudImportOrigin, reason: String, conflict: Bool, attempts: Int, nextAt: Int64
    var parkedAt: Int64 = 0
  }
  private struct ParkedIndex {
    var ids: Set<String> = [], entities: Set<String> = []
    static func key(_ op: CloudOperation) -> String { op.domain + "\u{0}" + op.entityId }
    mutating func add(_ op: CloudOperation) { ids.insert(op.opId); entities.insert(Self.key(op)) }
    /// Why `op` must wait, if it must: it is parked itself, an earlier version of the same record is parked,
    /// or a record it depends on is parked.
    func blocks(_ op: CloudOperation) -> String? {
      if ids.contains(op.opId) { return "parked" }
      if entities.contains(Self.key(op)) { return "Waiting behind an earlier version of this record that could not be applied here." }
      if op.parents.contains(where: { ids.contains($0) }) { return "Waiting behind a record it depends on that could not be applied here." }
      return nil
    }
  }
  private func parkedRecords() throws -> [ParkedRecord] {
    try store.rows("SELECT bytes,origin,reason,conflict,attempts,nextAt,parkedAt FROM parked_ops ORDER BY parkedAt,rowid").map {
      .init(op: try JSONDecoder().decode(CloudOperation.self, from: $0[0]), origin: try JSONDecoder().decode(CloudImportOrigin.self, from: $0[1]),
        reason: String(decoding: $0[2], as: UTF8.self), conflict: String(decoding: $0[3], as: UTF8.self) == "1",
        attempts: Int(String(decoding: $0[4], as: UTF8.self)) ?? 0, nextAt: Int64(String(decoding: $0[5], as: UTF8.self)) ?? 0,
        parkedAt: Int64(String(decoding: $0[6], as: UTF8.self)) ?? 0)
    }
  }
  private func parkedIndex() async throws -> ParkedIndex {
    var index = ParkedIndex()
    // A conflict park makes nothing wait (round 6 M3): it can never heal, so waiting behind it would be for ever.
    for row in try store.rows("SELECT domain,entityId,opId,origin FROM parked_ops WHERE conflict=0") {
      // Device trust: a parked record of a device that is not trusted now is not retried, so it makes nothing
      // wait either; a trusted device's later change to the same record applies.
      if let origin = try? JSONDecoder().decode(CloudImportOrigin.self, from: row[3]) {
        if !(await stillTrusted(origin.deviceId, writtenAt: origin.committedAt)) { continue }
      }
      index.ids.insert(String(decoding: row[2], as: UTF8.self))
      index.entities.insert(String(decoding: row[0], as: UTF8.self) + "\u{0}" + String(decoding: row[1], as: UTF8.self))
    }
    return index
  }
  /// 13 Dec (SYNC-PARK.md): the kinds whose pack may wait while the others go up. Only Code backup: no record of
  /// another kind refers to its records, and its packs carry the large files that a slow link cannot finish.
  static let holdableDomains: Set<String> = ["backup"]
  /// Failed tries in a row before such a pack waits.
  static let packHoldFailures = 3
  /// Review F1: a file upload itself began during the current pack's try (set just before each upload).
  private var fileUploadStarted = false
  private struct HeldPack: Codable { let until: Int64; let domains: [String] }
  /// Counts one failed file upload of `segment`. From the third in a row the pack waits: 10 minutes, doubling with
  /// each further failed try, at most 2 hours. True when it waits now.
  private func notePackFailure(_ segment: CloudSegment) throws -> Bool {
    let id = segment.descriptor.segmentId
    let fails = ((try store.value("pack-fails:" + id) as Int?) ?? 0) + 1
    try store.set("pack-fails:" + id, fails)
    guard fails >= Self.packHoldFailures else { return false }
    let holds = ((try store.value("pack-holds:" + id) as Int?) ?? 0) + 1
    try store.set("pack-holds:" + id, holds)
    let wait = min(Int64(7_200_000), Int64(600_000) << Int64(min(holds - 1, 10)))
    try store.set("held-pack:" + id, HeldPack(until: CloudSyncBytes.now() + wait, domains: segment.descriptor.domains))
    CloudSyncDiagnostics.shared.info("held: a Code backup pack did not go up \(fails) times in a row; it waits \(wait / 60_000) min while the other records go up")
    return true
  }
  /// The pack's files went up: its count of failed tries and its wait end.
  private func clearPackFailures(_ segmentId: String) throws {
    for prefix in ["pack-fails:", "pack-holds:", "held-pack:"] {
      try store.execute("DELETE FROM metadata WHERE key=?", [Data((prefix + segmentId).utf8)])
    }
  }
  /// The waits of held packs, ending first to last (ended ones included).
  private func heldPacks() throws -> [HeldPack] {
    try store.rows("SELECT key FROM metadata WHERE CAST(key AS TEXT) LIKE 'held-pack:%'").compactMap { row in
      try store.value(String(decoding: row[0], as: UTF8.self)) as HeldPack?
    }
  }
  /// The kinds of the packs that wait now.
  private func heldPackDomains() throws -> Set<String> {
    let now = CloudSyncBytes.now()
    return Set(try heldPacks().filter { $0.until > now }.flatMap(\.domains))
  }
  /// When the first waiting pack is tried again (for the wake timer).
  private func nextHeldPackRetry() -> Int64? {
    let now = CloudSyncBytes.now()
    return (try? heldPacks())?.map(\.until).filter { $0 > now }.min()
  }
  /// Waiting records (behind another parked record) are due as soon as their blocker clears; refused ones
  /// retry after a growing gap: one minute, doubling, at most six hours.
  private static func parkedGap(_ attempts: Int) -> Int64 { min(21_600_000, Int64(60_000) << Int64(min(attempts, 20))) }
  private func park(_ op: CloudOperation, origin: CloudImportOrigin, reason: String, conflict: Bool, waiting: Bool) throws {
    let now = CloudSyncBytes.now()
    try store.execute("INSERT OR IGNORE INTO parked_ops(opId,domain,entityId,sourceId,projectId,bytes,origin,reason,conflict,attempts,nextAt,parkedAt) VALUES (?,?,?,?,?,?,?,?,CAST(? AS INTEGER),0,CAST(? AS INTEGER),CAST(? AS INTEGER))", [
      Data(op.opId.utf8), Data(op.domain.utf8), Data(op.entityId.utf8), Data(op.source.sourceId.utf8), Data((op.projectId ?? "").utf8),
      try CloudSyncCanonical.encode(op), try CloudSyncCanonical.encode(origin), Data(reason.utf8), Data((conflict ? "1" : "0").utf8),
      Data(String(waiting || conflict ? 0 : now + Self.parkedGap(0)).utf8), Data(String(now).utf8)])
  }
  private func parkedAgain(_ op: CloudOperation, attempts: Int, reason: String) throws {
    try store.execute("UPDATE parked_ops SET attempts=CAST(? AS INTEGER),nextAt=CAST(? AS INTEGER),reason=? WHERE opId=?", [
      Data(String(attempts + 1).utf8), Data(String(CloudSyncBytes.now() + Self.parkedGap(attempts + 1)).utf8), Data(reason.utf8), Data(op.opId.utf8)])
  }
  /// One record through the adapter, with its own journal so an interrupted apply replays the same preparation.
  private func applyOne(_ op: CloudOperation, origin: CloudImportOrigin, journalKey: String) async throws -> CloudImportReceipt {
    guard let adapter = adapters[op.domain] else { throw CloudFailure.unsupportedFormat }
    let prepared: CloudPreparedImport
    if let row = try store.rows("SELECT bytes FROM prepare_journal WHERE segmentId=?", [Data(journalKey.utf8)]).first {
      let journal = try? JSONDecoder().decode(CloudSyncJournal.self, from: row[0])
      if let plan = journal?.prepared.first, plan.operations == [op] { prepared = plan }
      else {
        // X1: a journal that does not match is dropped and the record prepared again, never a stop.
        try store.execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data(journalKey.utf8)])
        return try await applyOne(op, origin: origin, journalKey: journalKey)
      }
    } else {
      let files = try await incomingFiles([op])
      prepared = try await adapterStep(journalKey) { try await adapter.validateIncoming([op], files: files) }
      guard prepared.operations == [op], prepared.files == files else { throw CloudFailure.checksumMismatch }
      try store.stage(journalKey, CloudSyncJournal(id: journalKey, seq: origin.sequence, digest: op.payloadHash, origin: origin, prepared: [prepared], domains: [op.domain]))
    }
    let clearJournal = { try self.store.execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data(journalKey.utf8)]) }
    for file in prepared.files { _ = try await sealedFile(file.reference, sourceId: file.sourceId) }
    // Device trust: read again at the moment of applying.
    guard await stillTrusted(origin.deviceId, writtenAt: origin.committedAt) else { try clearJournal(); throw CloudSyncTrustWithdrawn() }
    let receipt: CloudImportReceipt
    do { receipt = try await adapterStep(journalKey) { try await adapter.applyPrepared(prepared, origin: origin) } }
    catch let refusal as CloudRecordRefusal { try clearJournal(); throw refusal }
    try fault(.duringApply)
    guard receipt.preparationId == prepared.preparationId, receipt.results.map(\.entityId) == [op.entityId] else { throw CloudFailure.unavailable }
    if let blocked = receipt.results.first(where: { $0.status == .blocked }) {
      try clearJournal()
      throw CloudSyncItemsBlocked(reason: blocked.reason ?? "")
    }
    let verification = try await adapter.verify(receipt)
    guard verification.verified, verification.counts == receipt.counts, verification.counts.blocked == 0 else { throw CloudFailure.checksumMismatch }
    try clearJournal()
    return receipt
  }
  /// Round 5 M1: an incoming record whose id is already used here by DIFFERENT bytes is parked as a conflict:
  /// it is not acknowledged, verified or receipted, and it never enters `records`. If this Mac's own record
  /// with that id is still unsent, that one is parked on the send side too (never sent, never marked saved).
  /// While any conflict is parked this Mac publishes no inventory (it would carry the wrong version).
  private func parkConflict(_ op: CloudOperation, origin: CloudImportOrigin) throws {
    try park(op, origin: origin, reason: "Another device saved a different record under this record's id; both are kept and neither replaces the other.", conflict: true, waiting: false)
    guard let row = try store.rows("SELECT state FROM outbox WHERE opId=?", [Data(op.opId.utf8)]).first,
      ["queued", "parked"].contains(String(decoding: row[0], as: UTF8.self)),
      let local = try store.rows("SELECT bytes FROM records WHERE opId=?", [Data(op.opId.utf8)]).first else { return }
    for segment in try store.rows("SELECT so.segmentId FROM segment_ops so JOIN segments s ON s.segmentId=so.segmentId WHERE so.opId=? AND s.receipt IS NULL", [Data(op.opId.utf8)]) {
      try retirePack(String(decoding: segment[0], as: UTF8.self))
    }
    try parkSend(try JSONDecoder().decode(CloudOperation.self, from: local[0]),
      reason: "Another device saved a different record under this edit's id; this edit is kept here and not sent.", permanent: true)
  }
  private static func parkReason(_ error: Error) -> String {
    let text: String
    if let refusal = error as? CloudRecordRefusal { text = refusal.reason }
    else if let blocked = error as? CloudSyncItemsBlocked { text = blocked.reason }
    else if let refused = error as? CloudSyncAdapterRefused { text = refused.reason }
    else { text = "" }
    return text.isEmpty ? "This Mac could not apply this record." : text
  }
  /// Applies `operations` one at a time in order; parks refused ones and everything waiting behind them.
  /// Returns the receipts of applied records and the ids parked for an identity conflict.
  private func applyIndividually(_ operations: [CloudOperation], origin: CloudImportOrigin, journalPrefix: String) async throws -> ([CloudImportReceipt], Set<String>) {
    var index = try await parkedIndex(), receipts: [CloudImportReceipt] = [], conflicts = Set<String>()
    let existingConflicts = Set(try store.rows("SELECT opId FROM parked_ops WHERE conflict=1").map { String(decoding: $0[0], as: UTF8.self) })
    guard await stillTrusted(origin.deviceId, writtenAt: origin.committedAt) else { throw CloudSyncTrustWithdrawn() }
    try applyCoverageCorrections(operations, signer: origin.deviceId)
    for op in operations {
      if op.domain == Self.coverageDomain { continue }
      if try ownWithDroppedFile(op) { continue }
      let reason = index.blocks(op)
      if existingConflicts.contains(op.opId) { conflicts.insert(op.opId); continue }
      if reason == "parked" { continue }
      // The identity check comes first, also for records that would only wait (round 5 S6).
      var conflict = false
      do { try store.checkIdentity([op]) }
      catch let failure as CloudFailure where failure == .idReused || failure == .invalidRequest { conflict = true }
      if conflict {
        try parkConflict(op, origin: origin)
        conflicts.insert(op.opId); continue
      }
      if let reason {
        try park(op, origin: origin, reason: reason, conflict: false, waiting: true); index.add(op); continue
      }
      do { receipts.append(try await applyOne(op, origin: origin, journalKey: journalPrefix + ":rec:" + op.opId)) }
      catch let error where error is CloudRecordRefusal || error is CloudSyncItemsBlocked || error is CloudSyncAdapterRefused {
        try park(op, origin: origin, reason: Self.parkReason(error), conflict: false, waiting: false); index.add(op)
      }
    }
    return (receipts, conflicts)
  }
  private var launchRetryPending = true
  /// Parked arrivals already named in the log in this run (once each), and the age after which they are named.
  private var oldParkedSaid: Set<String> = []
  static let parkedOldAfter: Int64 = 86_400_000
  private var forcedParkedDomains: Set<String>? = nil
  private var parkedReadiness: [String: String] = [:]
  /// Retries parked records, oldest first: at launch (all), when an adapter reports a change (its domains),
  /// and when their back-off is due. A record applies only once nothing earlier of the same record (or that
  /// it depends on) is still parked; success releases the records waiting behind it in order.
  private func retryParkedOwned() async throws -> [CloudImportReceipt] {
    let packs = try await retryParkedPacks(force: launchRetryPending || forcedParkedDomains?.isDisjoint(with: secretsDomains) == false)
    let records = try parkedRecords()
    // A password that arrived before its profile is kept with the other refused records. A new profile is a
    // local readiness change: retry that domain now, without retrying unchanged refusals or adding a poll.
    for domain in Set(records.map { $0.op.domain }).intersection(secretsDomains).sorted() {
      guard let owner = adapters[domain] as? any CloudImportRetryReadiness,
        let stamp = try? await owner.importRetryReadiness() else { continue }
      if let previous = parkedReadiness[domain], previous != stamp {
        forcedParkedDomains = (forcedParkedDomains ?? []).union([domain])
      }
      parkedReadiness[domain] = stamp
    }
    let retryDevices = forcedParkedDevices
    forcedParkedDevices.removeAll()
    guard !records.isEmpty else { launchRetryPending = false; forcedParkedDomains = nil; return packs }
    let forceAll = launchRetryPending, forced = forcedParkedDomains ?? []
    launchRetryPending = false; forcedParkedDomains = nil
    var remaining = ParkedIndex(), receipts: [CloudImportReceipt] = []
    let now = CloudSyncBytes.now()
    let releasing = try releaseWaitsFrom()
    for record in records {
      let op = record.op
      // fix11 D04: a record of a pack its device's release still holds waits for that release (order of that device).
      if Self.waitsInRelease(releasing, device: record.origin.deviceId, storageClass: .brain, seq: record.origin.sequence)
        || Self.waitsInRelease(releasing, device: record.origin.deviceId, storageClass: .secrets, seq: record.origin.sequence) {
        remaining.add(op); continue
      }
      // Parked memory (14 Nov): two arrivals sat parked on the MacBook all day and the log said nothing after the
      // morning. One plain line per run for an arrival parked more than a day, so a watch after an install sees it.
      if record.parkedAt > 0, now - record.parkedAt > Self.parkedOldAfter, oldParkedSaid.insert(op.opId).inserted {
        CloudSyncDiagnostics.shared.info("fetch: an arriving \(op.domain) record has waited on this Mac for more than a day (\(record.attempts) tries): \(record.reason)")
      }
      let waiting = remaining.entities.contains(ParkedIndex.key(op)) || op.parents.contains { remaining.ids.contains($0) }
      let due = forceAll || forced.contains(op.domain) || retryDevices.contains(record.origin.deviceId) || record.nextAt <= now
      // A conflict cannot change by waiting (records are immutable): it stays parked and reported (S8).
      if record.conflict { continue }
      if waiting || !due { remaining.add(op); continue }
      // N2: a record of a kind this Mac does not take now stays parked (later versions wait behind it) and
      // stops nothing; it is retried once that kind is taken here. The same for a kind on hold.
      if adapters[op.domain] == nil || held.contains(op.domain) { remaining.add(op); continue }
      // d24: its owner's own job runs; a retry asked for by hand or at launch is kept for the next turn.
      guard await ownersFree([op.domain]) else {
        if forceAll || forced.contains(op.domain) { forcedParkedDomains = (forcedParkedDomains ?? []).union([op.domain]) }
        if retryDevices.contains(record.origin.deviceId) { forcedParkedDevices.insert(record.origin.deviceId) }
        remaining.add(op); continue
      }
      // Device trust: a parked record of a device that is not trusted now is not retried; it stays parked.
      guard await stillTrusted(record.origin.deviceId, writtenAt: record.origin.committedAt) else { continue }
      do {
        let receipt = try await applyOne(op, origin: record.origin, journalKey: "parked:" + op.opId)
        try store.transaction {
          if record.conflict { try store.remember([op]) }
          try store.execute("DELETE FROM parked_ops WHERE opId=?", [Data(op.opId.utf8)])
        }
        receipts.append(receipt)
      } catch let error where Self.isRecordRefusal(error) {
        try parkedAgain(op, attempts: record.attempts, reason: Self.parkReason(error)); remaining.add(op)
      } catch is CloudSyncTrustWithdrawn {}
    }
    return packs + receipts
  }
  private func supersedePack(_ seq: CloudSequence, keyEpoch: Int) throws {
    try store.execute("INSERT OR IGNORE INTO superseded_packs(seq,keyEpoch,recordedAt) VALUES (?,CAST(? AS INTEGER),CAST(? AS INTEGER))",
      [Data(seq.rawValue.utf8), Data(String(keyEpoch).utf8), Data(String(CloudSyncBytes.now()).utf8)])
  }
  private func parkPack(_ seq: CloudSequence, reason: String) throws {
    try store.execute("INSERT OR IGNORE INTO parked_packs(seq,reason,attempts,nextAt) VALUES (?,?,0,CAST(? AS INTEGER))",
      [Data(seq.rawValue.utf8), Data(reason.utf8), Data(String(CloudSyncBytes.now() + Self.parkedGap(0)).utf8)])
  }
  /// Parked saved-password packs are read again (at launch, on retryParked, when due) and applied without moving
  /// the protected cursor back; still unreadable ones wait longer.
  private func retryParkedPacks(force: Bool) async throws -> [CloudImportReceipt] {
    guard let secretsContent, await secretsContent.state(storageClass: .secrets).available else { return [] }
    var receipts: [CloudImportReceipt] = []
    for row in try store.rows("SELECT seq,attempts,nextAt,reason FROM parked_packs ORDER BY CAST(seq AS INTEGER)") {
      let seq = try CloudSequence(rawValue: String(decoding: row[0], as: UTF8.self))
      let attempts = Int(String(decoding: row[1], as: UTF8.self)) ?? 0
      let due = (Int64(String(decoding: row[2], as: UTF8.self)) ?? 0) <= CloudSyncBytes.now()
      guard force || due, let n = UInt64(seq.rawValue), n > 0 else { continue }
      // A try before its time (at launch, by hand) is no wait: the count and the next time stay, so the count always says
      // how long the pack has waited (`CloudSyncStore.lockedTries`).
      let again = { guard due else { return }
        try self.store.execute("UPDATE parked_packs SET attempts=CAST(? AS INTEGER),nextAt=CAST(? AS INTEGER) WHERE seq=?",
          [Data(String(attempts + 1).utf8), Data(String(CloudSyncBytes.now() + Self.parkedGap(attempts + 1)).utf8), row[0]]) }
      let current = await secretsContent.state(storageClass: .secrets).epoch
      guard let entry = try await transport.changes(after: CloudSequence(n - 1), limit: 1).segments.first, entry.seq == seq else { try again(); continue }
      if let older = entry.keyEpoch, older < current {
        try store.transaction { try supersedePack(seq, keyEpoch: older); try store.execute("DELETE FROM parked_packs WHERE seq=?", [row[0]]) }
        continue
      }
      guard entry.locked != true, entry.keyEpoch != nil else {
        if row[3] == Data(CloudSyncStore.lockedPack.utf8) { try again(); continue }
        // Parked by an older version, or readable in between: its hour begins now.
        try store.execute("UPDATE parked_packs SET reason=?,attempts=0,nextAt=CAST(? AS INTEGER) WHERE seq=?",
          [Data(CloudSyncStore.lockedPack.utf8), Data(String(CloudSyncBytes.now() + Self.parkedGap(0)).utf8), row[0]])
        continue
      }
      try store.execute("UPDATE parked_packs SET reason=? WHERE seq=?", [Data(CloudSyncStore.readablePack.utf8), row[0]])
      do {
        // Judged like any pack once it can be read with its descriptor (it may then wait or be refused).
        receipts += try await receive(entry, cursorKey: "none")
        try store.execute("DELETE FROM parked_packs WHERE seq=?", [row[0]])
      } catch let failure as CloudFailure where failure == .checksumMismatch || failure == .unsupportedFormat { try again() }
    }
    return receipts
  }
  /// Contract addition (device trust): packs this Mac refused, oldest first, at most 1,000.
  public func refusedPacks() async throws -> [CloudRefusedPack] { try store.refusedRows() }
  /// Contract addition (device trust): the person trusted `deviceId` in this Mac's window. The entry must already
  /// be on this Mac's trusted list with exactly `signKey` (the key captured when the sheet was drawn, R1): a list
  /// that holds another key, or none, releases nothing.
  public func trustDevice(deviceId: String, signKey: CloudPublicJWK) async throws -> [CloudImportReceipt] {
    guard case .list(let list) = trust else { throw CloudFailure.unsupportedFormat }
    guard await list.trustedSigningKey(deviceId: deviceId) == signKey else { throw CloudFailure.versionChanged }
    return try await releaseHeld(deviceIds: [deviceId])
  }
  /// Contract addition (device trust): one release pass now, in feed order, for the named devices the list trusts.
  public func releaseHeld(deviceIds: [String]) async throws -> [CloudImportReceipt] {
    guard case .list(let list) = trust else { throw CloudFailure.unsupportedFormat }
    forcedParkedDevices.formUnion(deviceIds)
    pullRequested = true
    rescheduleWake()
    // Busy, paused or in the middle of a setup: nothing is lost. The click is remembered durably (T1): each named
    // device the list trusts gets its release mark (a device without a row first gets one from the packs past the
    // list), so the release runs first in the next pull, before anything newer of these devices is applied.
    do { try await admit() } catch {
      var marked = Set<String>()
      for device in Set(deviceIds) where await canReleaseHistory(device, list: list) {
        if try store.adoptUnlisted(device) { marked.insert(device) }
      }
      if !marked.isEmpty { try store.setReleasing(marked, true) }
      pullRequested = true
      return []
    }
    defer { endBusy(); scheduleSend() }
    do {
      let receipts = try await releaseTrustedHeld(only: Set(deviceIds), yieldAt: Date().addingTimeInterval(scheduledSliceSeconds))
      try releaseSettled()
      return receipts
    } catch { throw try await recordFailure(error, "trust device") }
  }
  /// Contract addition (device trust), "Check again": the refused position (nil: every listed one) is read again
  /// and judged afresh. A pack that now checks is applied as a late arrival and leaves the list; anything else
  /// stays listed with one more check counted.
  public func checkRefusedAgain(sequence: CloudSequence?) async throws -> [CloudImportReceipt] {
    guard case .list = trust else { throw CloudFailure.unsupportedFormat }
    try await admit()
    defer { endBusy(); scheduleSend() }
    do {
      // The release comes first here too: no refused pack of a device is applied before its older waiting ones.
      var receipts: [CloudImportReceipt] = try await releaseTrustedHeld()
      // One position, or everything: a bounded number of listed rows per call (least-checked first, so repeated
      // calls go round), then the packs past the list.
      let rows: [CloudRefusedPack]
      if let sequence { rows = try store.refusedRows().filter { $0.sequence == sequence } }
      else { rows = try store.refusedRowsToCheck(limit: Self.refusedChecksPerCall) }
      receipts += try await recheckRefused(rows)
      if sequence == nil { receipts += try await rescanUnlistedRefused() }
      try releaseSettled()
      return receipts
    } catch { throw try await recordFailure(error, "check refused packs") }
  }
  static let refusedChecksAtLaunch = 16
  static let refusedChecksPerCall = 64
  private var launchRefusedCheckPending = true
  /// Contract addition (device trust): refused packs past the list (only counted; "Check again" reaches them).
  public func refusedBeyondList() async throws -> Int { try store.value("refusedBeyondList") ?? 0 }
  /// Reads each given refused position again and judges it afresh: one that checks now is applied as a late
  /// arrival and leaves the list; anything else stays listed with one more check counted.
  private func recheckRefused(_ rows: [CloudRefusedPack]) async throws -> [CloudImportReceipt] {
      var receipts: [CloudImportReceipt] = []
      for refused in rows {
        if refused.storageClass == .secrets {
          guard let secretsContent, await secretsContent.state(storageClass: .secrets).available else { continue }
        }
        var reason = refused.reason, applied = false
        if let n = UInt64(refused.sequence.rawValue), n > 0,
          let entry = try await transport.changes(after: CloudSequence(n - 1), limit: 1).segments.first, entry.seq == refused.sequence {
          // Cleared in the Cloud since: there is nothing left to check.
          if refused.storageClass == .brain, entry.isClearedPosition { try store.dropRefused(seq: refused.sequence); continue }
          // MAC-NEXT-7 (1): this check catches exactly what `receiveInFeed` catches. Any failure of THIS Mac's own
          // (not the network, not the service), whether judging, opening or applying, keeps the pack listed with its
          // reason and the next row, and the pull, go on. Before, an error that was neither a network nor a content
          // failure left this loop; the launch check stayed pending, so every later fetch failed the same way and
          // receiving stopped while sending went on.
          do {
            switch try await judge(entry) {
            case .held: break
            case .refused(let again): reason = again
            case .apply(let descriptor, let signer):
              // Older packs of this device still wait (their release did not finish): this one stays listed.
              if try store.heldRow(signer)?.first(entry.storageClass) != nil { break }
              lastPackStageApplying = false
              do {
                receipts += try await applyJudged(entry, descriptor, signer: signer, late: true, cursorKey: "none")
                applied = true
              } catch is CloudSyncTrustWithdrawn { try store.dropPrepared(descriptor.segmentId) }
              catch let failure where !Self.isServiceOrNetworkFailure(failure) {
                // T2/X1: verifies now but cannot be opened, does not match its hash, or holds something this Mac
                // cannot take: it stays listed (one more check counted).
                try? store.dropPrepared(descriptor.segmentId)
                reason = "This Mac could not \(lastPackStageApplying ? "apply" : "open") this pack (\(CloudSyncDiagnostics.kind(failure))). It is kept in the list and checked again."
              }
            }
          } catch let failure where !Self.isServiceOrNetworkFailure(failure) {
            reason = "This Mac could not check this pack (\(CloudSyncDiagnostics.kind(failure))). It is kept in the list and checked again."
          }
        }
        if applied { try store.dropRefused(seq: refused.sequence) }
        else { try store.recordRefused(seq: refused.sequence, storageClass: refused.storageClass, deviceId: refused.deviceId, reason: reason) }
      }
      return receipts
  }
  /// Past the refused list only a count and the lowest unlisted position are kept. "Check again" for everything
  /// reads the feed again from that position to this Mac's position and judges every pack there that is neither
  /// applied, listed, parked nor waiting. One that checks now is applied late; one that does not is listed if
  /// there is room again, else counted again; one that cannot be judged now keeps the position within reach.
  private func rescanUnlistedRefused() async throws -> [CloudImportReceipt] {
    guard let first: CloudSequence = try store.value("refusedBeyondFirst"), let from = UInt64(first.rawValue), from > 0 else { return [] }
    let end: CloudSequence = try store.value("brainSeq") ?? .zero
    let secretsEnd: CloudSequence = try store.value("secretsSeq") ?? .zero
    var secretsReadable = false, secretsEpoch = 0
    if let secretsContent {
      let state = await secretsContent.state(storageClass: .secrets)
      secretsReadable = state.available; secretsEpoch = state.epoch
    }
    try store.transaction {
      for key in ["refusedBeyondList", "refusedBeyondFirst"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
    }
    var cursor = CloudSequence(from - 1), receipts: [CloudImportReceipt] = []
    scan: while cursor < end {
      let page = try await transport.changes(after: cursor, limit: Self.feedPageLimit)
      guard !page.segments.isEmpty else { throw CloudFailure.invalidRequest }
      for entry in page.segments {
        guard let previous = UInt64(cursor.rawValue), previous < UInt64.max, entry.seq == CloudSequence(previous + 1) else { throw CloudFailure.invalidRequest }
        if entry.seq > end { break scan }
        cursor = entry.seq
        if entry.locked == true { continue }
        if try store.positionSettled(entry.seq) { continue }
        if entry.storageClass == .secrets {
          if let older = entry.keyEpoch, older < secretsEpoch { continue }
          if entry.seq > secretsEnd { continue }
          if !secretsReadable { try store.noteUnlistedRefused(entry.seq); continue }
        }
        switch try await judge(entry) {
        case .held:
          continue
        case .refused(let reason):
          try refuseEntry(entry, reason: reason, cursorKey: "none")
        case .apply(let descriptor, let signer):
          if try store.heldRow(signer)?.first(entry.storageClass) != nil { try store.noteUnlistedRefused(entry.seq); continue }
          do { receipts += try await applyJudged(entry, descriptor, signer: signer, late: true, cursorKey: "none") }
          catch is CloudSyncTrustWithdrawn {
            try store.dropPrepared(descriptor.segmentId)
            try store.noteUnlistedRefused(entry.seq)
          }
        }
      }
    }
    return receipts
  }
  /// Contract addition (device trust): waiting packs of devices past the list of 500 (only counted).
  public func waitingBeyondList() async throws -> Int { try store.value("heldBeyondList") ?? 0 }
  /// Contract addition ("See what is in your Cloud"): what this Mac's store knows, from local state only.
  /// 15 Dec 2026 (SYNC-DRAIN.md, Part 2): read beside the sync core, not on it (the store takes its turn statement by
  /// statement), so a send or a fetch does not wait for the whole read. Two askers at once share one read.
  public func contents(limit: Int) async throws -> CloudSyncContents {
    if let contentsRead { return try await contentsRead.value }
    let held = try await heldDevices(), store = self.store, device = deviceId
    if let contentsRead { return try await contentsRead.value }
    let read = Task.detached(priority: .utility) { try store.contents(thisDevice: device, held: held, limit: limit) }
    contentsRead = read
    defer { contentsRead = nil }
    return try await read.value
  }
  private var contentsRead: Task<CloudSyncContents, any Error>?
  /// Contract addition (device trust): the devices whose packs wait on this Mac, oldest first.
  public func heldDevices() async throws -> [CloudHeldDevice] {
    let head: CloudSequence? = try store.value("headSeq")
    let position: CloudSequence = try store.value("brainSeq") ?? .zero
    // Counts may still grow while this Mac has not read the feed to the last head it knows.
    let counting = head.map { position < $0 } ?? true
    return try store.heldRows().map { row in
      CloudHeldDevice(deviceId: row.deviceId, firstHeldSeq: row.firstSeq, firstHeldSecretsSeq: row.firstSecretsSeq, packs: row.packs,
        operations: row.operations, byDomain: row.byDomain.keys.sorted().map { name in
          CloudHeldDomainCount(domain: name, packs: row.byDomain[name]?.first ?? 0, operations: row.byDomain[name]?.last ?? 0)
        }, firstSeenAt: row.firstSeenAt, counting: counting)
    }
  }
  /// A record already parked before a device was retired has no held pack to trigger history
  /// recovery on a new Mac. Return its verified pack signer, never its payload's origin field.
  public func migrationHistoryDeviceIds() async throws -> [String] {
    var devices = Set<String>()
    for record in try parkedRecords() where !record.conflict {
      if !(await stillTrusted(record.origin.deviceId, writtenAt: record.origin.committedAt)) {
        devices.insert(record.origin.deviceId)
      }
    }
    return devices.sorted()
  }

  /// Contract addition: the record's cloud receipt once its pack was committed and read back (own records),
  /// applied from the feed, or imported from an inventory; nil before that (queued, in flight, held, parked).
  public func cloudReceipt(operationId: String) async throws -> CloudOperationReceipt? {
    guard let row = try store.rows("SELECT seq,committedAt FROM op_receipts WHERE opId=?", [Data(operationId.utf8)]).first else { return nil }
    return .init(operationId: operationId, sequence: try CloudSequence(rawValue: String(decoding: row[0], as: UTF8.self)),
      committedAt: row[1].isEmpty ? nil : Int64(String(decoding: row[1], as: UTF8.self)))
  }
  /// 31 Dec (sweep row 32): `cloudReceipt` for many records with one question per 400. On the Mac mini 21,187 key-file
  /// records that are never sent were asked for one after the other at every look at the key files.
  public func cloudReceived(operationIds: [String]) async throws -> Set<String> {
    var received: Set<String> = [], from = 0
    while from < operationIds.count {
      let page = operationIds[from..<min(from + 400, operationIds.count)]
      from += page.count
      for row in try store.rows("SELECT opId FROM op_receipts WHERE opId IN (" + page.map { _ in "?" }.joined(separator: ",") + ")", page.map { Data($0.utf8) }) {
        received.insert(String(decoding: row[0], as: UTF8.self))
      }
    }
    return received
  }
  /// Contract addition: the service's time as best this Mac knows it (see CloudSyncServiceClock); nil = unknown.
  public nonisolated func serviceTime() -> Int64? { CloudSyncServiceClock.serviceTime(store) }
  /// Contract addition: stable identity of this outbox; a lost or rebuilt sync.sqlite gets a new one.
  public func outboxIdentity() async throws -> String {
    if let id: String = try store.value("outboxIdentity") { return id }
    let id = UUID().uuidString.lowercased()
    try store.set("outboxIdentity", id)
    return id
  }
  /// Contract addition: narrow readiness for one project and its named sources (Continue, context barrier).
  public func contextReady(projectId: String, sources: Set<String>) async throws -> CloudContextReady {
    // An empty list names nothing to check narrowly: it is the account-wide question (S7).
    guard !sources.isEmpty else { return try await contextReady(projectId: projectId) }
    let reported = Dictionary(try reportedCoverage().map { ($0.sourceId, $0) }, uniquingKeysWith: { first, _ in first })
    let named = sources.sorted().map { (id: $0, coverage: reported[$0]) }
    let hasPending = try store.hasPending(projectId: projectId, domains: brainDomains)
    let projectParked = try !store.rows("SELECT opId FROM parked_ops WHERE projectId=? OR length(projectId)=0 LIMIT 1", [Data(projectId.utf8)]).isEmpty ||
      !store.rows("SELECT parked_sends.opId FROM parked_sends JOIN operation_projects p ON p.opId=parked_sends.opId WHERE p.projectId=? OR p.projectId IS NULL OR length(p.projectId)=0 LIMIT 1", [Data(projectId.utf8)]).isEmpty
    let budgetState = try await budget.status()
    let locallyBlocked: Bool = try store.value("blocked") ?? false
    let bootstrapCut: String? = try store.value("bootstrapInProgress")
    let brainBlocked = locallyBlocked || bootstrapCut != nil || budgetState.blocked != nil || budgetState.retryAt > CloudSyncBytes.now()
    let head: CloudSequence? = try store.value("headSeq")
    let brainSeq: CloudSequence = try store.value("brainSeq") ?? .zero
    let verifiedInventory = try baselineSettled()
    let paused: Bool = try store.value("paused") ?? false
    let missing = named.filter { $0.coverage?.complete != true }.map(\.id)
    let ready = verifiedInventory && head != nil && brainSeq == head && !hasPending && !projectParked && !brainBlocked && !paused && missing.isEmpty
    let counted = named.compactMap(\.coverage)
    return .init(projectId: projectId, throughSeq: brainSeq,
      sourceCounts: .init(domains: counted.count, records: counted.reduce(0) { $0 + $1.items }, files: 0, bytes: counted.reduce(0) { $0 + $1.bytes },
        blocked: brainBlocked || projectParked ? 1 : 0), verified: ready,
      missingSources: missing + (verifiedInventory ? [] : [unsettledBaselineLabel]))
  }
  /// Contract addition: an adapter reports it changed; its parked records retry at the next pull.
  /// Round 6 S6 contract addition: saved-password records retired here (older key), until lane V confirms them.
  public func retiredRecords() async throws -> [CloudRetiredRecord] {
    try store.rows("SELECT rs.opId,rs.reason,rs.retiredAt,r.bytes FROM retired_sends rs JOIN outbox o ON o.opId=rs.opId JOIN records r ON r.opId=rs.opId WHERE o.state='retired' ORDER BY rs.retiredAt,rs.opId").map { row in
      let op = try JSONDecoder().decode(CloudOperation.self, from: row[3])
      let epoch = (try? decodeEnvelope(CloudSyncCanonical.encode(op.payload)).epoch) ?? 0
      return .init(operationId: op.opId, domain: op.domain, sourceId: op.source.sourceId, recordId: op.source.recordId, keyEpoch: epoch,
        reason: String(decoding: row[1], as: UTF8.self), retiredAt: Int64(String(decoding: row[2], as: UTF8.self)) ?? 0)
    }
  }
  /// Round 6 S6 contract addition: lane V's final answer. The record leaves the gap list (outbox state
  /// 'superseded', kept for the record) and its unsent files, named by no other unsent record, are released.
  public func confirmRetired(operationIds: [String]) async throws {
    try store.transaction {
      for id in Set(operationIds).sorted() {
        let key = Data(id.utf8)
        guard try !store.rows("SELECT opId FROM retired_sends WHERE opId=?", [key]).isEmpty else { continue }
        try store.execute("DELETE FROM retired_sends WHERE opId=?", [key])
        try store.execute("UPDATE outbox SET state='superseded' WHERE opId=? AND state='retired'", [key])
        try store.execute("""
          DELETE FROM objects WHERE (receipt IS NULL OR length(receipt)=0) AND blobId IN (SELECT blobId FROM outbox_files WHERE opId=?)
            AND NOT EXISTS (SELECT 1 FROM outbox_files f JOIN outbox q ON q.opId=f.opId WHERE f.blobId=objects.blobId AND q.state IN ('queued','parked','retired'))
          """, [key])
      }
    }
  }
  public func retryParked(domains: Set<String>) async throws {
    forcedParkedDomains = (forcedParkedDomains ?? []).union(domains.isEmpty ? Set(adapters.keys) : domains)
    // The adapter's own inventory may have changed too (a healed gap, an ended exclusion).
    coverageRefreshRequested = true
    // Edits parked on the send side return to the queue for these domains (never an id conflict).
    try retryParkedSends(force: false, domains: domains.isEmpty ? Set(adapters.keys) : domains)
    // A person's retry ends a timed refusal stop now; the streak stays, so one more refusal stops again.
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("sendStoppedUntil".utf8)])
    sendRequested = true
    pullRequested = true
    scheduleSend()
    if !automatic { _ = try await pull() }
  }
  /// Send-side park: a queued record the service refuses for good, or one too large to send. It leaves the
  /// queue (state 'parked'), is reported on its source, and returns to the queue on `retryParked(domains:)`.
  /// Send-side park. Retried by itself (round 5 M3): at launch, by the wake timer once its back-off is due
  /// (one minute doubling to six hours), and on retryParked; `permanent` (an id conflict) is never retried.
  private func parkSend(_ op: CloudOperation, reason: String, permanent: Bool = false) throws {
    try store.transaction {
      let attempts = (try store.rows("SELECT attempts FROM parked_sends WHERE opId=?", [Data(op.opId.utf8)]).first).flatMap { Int(String(decoding: $0[0], as: UTF8.self)) } ?? 0
      let now = CloudSyncBytes.now()
      try store.execute("UPDATE outbox SET state='parked' WHERE opId=?", [Data(op.opId.utf8)])
      store.forgetMeasured()
      try store.execute("INSERT OR REPLACE INTO parked_sends(opId,reason,parkedAt,attempts,nextAt,permanent) VALUES (?,?,CAST(? AS INTEGER),CAST(? AS INTEGER),CAST(? AS INTEGER),CAST(? AS INTEGER))", [
        Data(op.opId.utf8), Data(reason.utf8), Data(String(now).utf8), Data(String(attempts + 1).utf8),
        Data(String(permanent ? 0 : now + Self.parkedGap(attempts)).utf8), Data((permanent ? "1" : "0").utf8)])
    }
  }
  private var launchSendRetryPending = true
  /// Parked edits whose back-off is due (or all retryable ones at launch, or those of `domains`) go back to the
  /// queue; their attempt count stays, so a new refusal waits longer.
  private func retryParkedSends(force: Bool, domains: Set<String>? = nil) throws {
    let now = CloudSyncBytes.now()
    try store.transaction {
      for row in try store.rows("SELECT p.opId,o.domain,p.nextAt FROM parked_sends p JOIN outbox o ON o.opId=p.opId WHERE o.state='parked' AND p.permanent=0") {
        let due = force || (Int64(String(decoding: row[2], as: UTF8.self)) ?? 0) <= now || (domains?.contains(String(decoding: row[1], as: UTF8.self)) ?? false)
        if due {
          try store.execute("UPDATE outbox SET state='queued' WHERE opId=?", [row[0]])
          store.noteToCheckEpoch(String(decoding: row[0], as: UTF8.self), domain: String(decoding: row[1], as: UTF8.self))
        }
        store.forgetMeasured()
      }
    }
  }
  /// Queued edits held behind an edit of the same record that is parked on the send side (round 5 S1).
  private func waitingBehindParkedSends() throws -> [String: Int] {
    var totals: [String: Int] = [:]
    // 0.23.6 (CPU): nothing parked on the send side (the usual case) holds nothing back; no walk of the waiting rows.
    guard try !store.rows("SELECT 1 FROM outbox WHERE state='parked' LIMIT 1").isEmpty else { return totals }
    for row in try store.rows("SELECT r.bytes FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.state='queued' AND EXISTS (SELECT 1 FROM outbox p WHERE p.state='parked' AND p.domain=o.domain AND p.entityId=o.entityId AND p.rowid<o.rowid AND NOT EXISTS (SELECT 1 FROM parked_sends ps WHERE ps.opId=p.opId AND ps.permanent=1))") {
      totals[try JSONDecoder().decode(CloudOperation.self, from: row[0]).source.sourceId, default: 0] += 1
    }
    return totals
  }
  private func sendParkedBySource() throws -> [String: (count: Int, reason: String)] {
    var result: [String: (count: Int, reason: String)] = [:]
    for row in try store.rows("SELECT r.bytes,parked_sends.reason FROM parked_sends JOIN outbox ON outbox.opId=parked_sends.opId JOIN records r ON r.opId=outbox.opId WHERE outbox.state='parked'") {
      let source = try JSONDecoder().decode(CloudOperation.self, from: row[0]).source.sourceId
      result[source] = ((result[source]?.count ?? 0) + 1, String(decoding: row[1], as: UTF8.self))
    }
    return result
  }
  /// Parked records per source: count and the newest reason (reported as a gap).
  private func parkedBySource() throws -> [String: (count: Int, reason: String)] {
    var result: [String: (count: Int, reason: String)] = [:]
    for row in try store.rows("SELECT sourceId,count(*),max(reason) FROM parked_ops GROUP BY sourceId") {
      result[String(decoding: row[0], as: UTF8.self)] = (Int(String(decoding: row[1], as: UTF8.self)) ?? 0, String(decoding: row[2], as: UTF8.self))
    }
    return result
  }
  /// The domain reader can request nested sealed file references through this same bounded route.
  public func sealedFile(_ ref: CloudBlobRef, sourceId: String) async throws -> CloudLocalBlob {
    let bytes: Data
    let row = try store.rows("SELECT bytes,descriptor FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).first
    if let row { guard try JSONDecoder().decode(CloudBlobRef.self, from: row[1]) == ref else { throw CloudFailure.idReused } }
    if let row, !row[0].isEmpty { bytes = row[0] }
    else {
      // Not here, or dropped after its cloud receipt: download again (handed over, then released after the operation).
      bytes = try await downloadObject(ref)
      try CloudSyncSealedFile.validate(bytes, reference: ref)
      if row != nil {
        try store.execute("UPDATE objects SET bytes=?,receipt=? WHERE blobId=?", [bytes, try CloudSyncCanonical.encode(ref), Data(ref.blobId.utf8)])
      } else {
        try store.execute("INSERT INTO objects(blobId,bytes,descriptor,receipt) VALUES (?,?,?,?)", [Data(ref.blobId.utf8), bytes,
          try CloudSyncCanonical.encode(ref), try CloudSyncCanonical.encode(ref)])
      }
    }
    if ref.storageClass == .brain { _ = try await content.open(decodeEnvelope(bytes)) }
    return try store.materialize(bytes, reference: ref, sourceId: sourceId)
  }
  private func incomingFiles(_ operations: [CloudOperation]) async throws -> [CloudLocalBlob] {
    var files: [CloudLocalBlob] = []
    let refs = try CloudSyncSealedFile.references(in: operations)
    try roomForDownloads(refs)
    for ref in refs {
      files.append(try await sealedFile(ref, sourceId: operations.first?.source.sourceId ?? ""))
    }
    return files
  }
  /// Round 6 S3: files are downloaded only within the staging bound and above the free-disk floor. Received bytes
  /// of earlier packs are released first; if the files still do not fit, the pull stops with a plain reason and
  /// is retried (nothing is applied half). A set of files larger than the whole bound is refused with its reason.
  private func roomForDownloads(_ refs: [CloudBlobRef]) throws {
    var needed: Int64 = 0
    for ref in refs {
      let present = try !store.rows("SELECT blobId FROM objects WHERE blobId=? AND length(bytes)>0", [Data(ref.blobId.utf8)]).isEmpty
      if !present { needed += ref.bytes }
    }
    guard needed > 0 else { return }
    guard needed <= staging.maximumStagedBytes else {
      try store.set("downloadPaused", "Some records' files are larger together than this Mac's staging limit, so they cannot be restored here yet.")
      throw CloudFailure.invalidRequest
    }
    if let free = staging.freeBytes(store.root), free - needed < staging.minimumFreeBytes {
      let floor = Double(staging.minimumFreeBytes) / 1_073_741_824
      try store.set("downloadPaused", "Downloads are paused: less than \(String(format: "%.0f", floor)) GB would be free on this Mac. They continue by themselves when space is free.")
      throw CloudFailure.unavailable
    }
    if try store.stagedBytes() + needed > staging.maximumStagedBytes {
      try store.dropReceiptedBytes(except: keepBytes)
      if try store.stagedBytes() + needed > staging.maximumStagedBytes {
        try store.set("downloadPaused", "Downloads are waiting: files staged on this Mac fill its staging limit.")
        throw CloudFailure.unavailable
      }
    }
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("downloadPaused".utf8)])
  }
  private func verifyAbsentInitialProtectedSlot() async throws {
    // The switch: first uploads are passed over ENTIRELY in this version, for saved passwords as for memory.
    // Whatever sits in slot 1 (also a first upload that carries a saved-password part) is never read and nothing
    // waits on it; the feed, which starts at position 2, already shows that slot 1 holds no pack.
    guard firstUpload else { return }
    let verified: Bool = try store.value("inventoryVerified") ?? false
    guard verified, let checkpoint = try await transport.checkpoint(), checkpoint.secretsRoot == nil else {
      // An unsupported protected checkpoint must wait; it must never become an applied cursor.
      throw CloudFailure.unsupportedFormat
    }
  }
  /// A protected restore yields even when there are no local sends. Otherwise thousands of owner reads can
  /// hold the engine for minutes and prevent waiting memory packs and first reads from taking their next turn.
  var protectedPacksPerPull = 128
  var protectedSlice: TimeInterval = 10
  func setProtectedSlice(_ seconds: TimeInterval, packs: Int = 128) { protectedSlice = seconds; protectedPacksPerPull = max(1, packs) }
  private func restoreProtected(through head: CloudSequence) async throws -> [CloudImportReceipt] {
    do {
      let receipts = try await pullSecretsOwned(through: head)
      if (try store.value("secretsPending") as Bool?) == false {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data("protectedFailure".utf8)])
      }
      return receipts
    } catch {
      CloudSyncDiagnostics.shared.info("saved passwords restore (protected feed): " + CloudSecretsLog.caseName(error))
      if error is CancellationError { throw error }
      try store.set("secretsPending", true)
      try store.set("protectedFailure", "Saved passwords are waiting to finish restoring.")
      return []
    }
  }
  private func pullSecretsOwned(through head: CloudSequence) async throws -> [CloudImportReceipt] {
    guard let secretsContent, await secretsContent.state(storageClass: .secrets).available else { return [] }
    let currentEpoch = await secretsContent.state(storageClass: .secrets).epoch
    var cursor: CloudSequence = try store.value("secretsSeq") ?? .zero
    var savedCursor = cursor
    func savePosition() throws {
      guard cursor != savedCursor else { return }
      try store.set("secretsSeq", cursor)
      savedCursor = cursor
    }
    var receipts: [CloudImportReceipt] = []
    let until = Date().addingTimeInterval(protectedSlice)
    var taken = 0, positions = 0
    while cursor < head {
      let page = try await transport.changes(after: cursor, limit: Self.feedPageLimit)
      guard page.headSeq >= head, page.nextAfter >= cursor, page.nextAfter <= page.headSeq else { throw CloudFailure.invalidRequest }
      if cursor == .zero, page.segments.isEmpty, head == CloudSequence(1), !page.hasMore {
        try await verifyAbsentInitialProtectedSlot()
        cursor = CloudSequence(1)
        try store.set("secretsSeq", cursor)
        break
      }
      guard !page.segments.isEmpty else { throw CloudFailure.invalidRequest }
      let before = cursor
      if cursor == .zero, page.segments.first?.seq == CloudSequence(2) {
        // The retained, authenticated feed proves that slot 1 has no segment.
        // A later checkpoint alone never provides that proof.
        try await verifyAbsentInitialProtectedSlot()
        cursor = CloudSequence(1)
        try store.set("secretsSeq", cursor)
      }
      for entry in page.segments where entry.seq <= head {
        try Task.checkCancellation()
        if positions > 0, taken >= protectedPacksPerPull || positions >= 8_192 || Date() >= until || (outgoingNetworkActive && outgoingNetworkFinished) {
          try savePosition()
          try store.set("secretsPending", true)
          pullRequested = true
          return receipts
        }
        positions += 1
        guard let n = UInt64(cursor.rawValue), n < UInt64.max, entry.seq == CloudSequence(n + 1) else { throw CloudFailure.invalidRequest }
        if entry.storageClass == .secrets {
          // Memory-only positions have no password work. Save their contiguous prefix together, before a
          // fallible protected pack and at each page boundary, with the same FULL durability as before.
          try savePosition()
          taken += 1
          // This Mac holds the current saved-password key (checked above). A pack it still cannot open (the
          // service hides an older-key pack as locked, or opening fails) is parked and retried, never a stall.
          // An integrity failure of a current-key pack still stops here (nothing unverified applies, S06).
          if let older = entry.keyEpoch, older < currentEpoch {
            // Round 6 S6: sealed with a key the new key replaced: no device can open it. Recorded ONCE as
            // superseded (an intentional exclusion), never parked and retried for ever.
            try supersedePack(entry.seq, keyEpoch: older)
          } else if entry.locked == true {
            try parkPack(entry.seq, reason: CloudSyncStore.lockedPack)
          } else {
            receipts += try await receive(entry, cursorKey: "secretsSeq")
          }
        }
        cursor = entry.seq
        if entry.storageClass == .secrets { try savePosition() }
      }
      try savePosition()
      guard cursor > before, cursor >= head || page.hasMore, page.nextAfter > head || page.nextAfter == cursor else { throw CloudFailure.invalidRequest }
    }
    try store.set("secretsPending", false)
    return receipts
  }
  private func currentInventory() async throws -> [String: CloudSourceInventory] { try await askedInventory().sources }
  /// The sources the adapters list now, and the domains that were really ASKED. The loop awaits each adapter, so an
  /// adapter registered meanwhile (actor reentrancy: lane L3's settings adapter registers right after the tasks
  /// adapter, while a pull's coverage refresh is in this loop) is in `adapters` afterwards without having been asked.
  /// `secretsToo` false: the saved-password owners are not asked (see `secretsInventoryGap`); what they said stays.
  /// `passOver` (after a fetch): an owner that cannot answer is passed over; it is not in `asked`, so what it said before stays.
  private func askedInventory(secretsToo: Bool = true, passOver: Bool = false, sparing: Bool = false, kept: Bool = false) async throws -> (sources: [String: CloudSourceInventory], asked: Set<String>) {
    var result: [String: CloudSourceInventory] = [:], asked: Set<String> = []
    for (domain, adapter) in adapters {
      if secretsDomains.contains(domain) {
        guard secretsToo, let secretsContent, await secretsContent.state(storageClass: .secrets).available else { continue }
        secretsInventoryAt = CloudSyncBytes.now()
        askingDomain = domain
        // s67: every look at the code backups asks for this count; a source that did not move says its last one (`kept`:
        // never at setup, nor when a person or an owner asked for a retry).
        do {
          let sources: [CloudSourceInventory]
          if kept, let keeping = adapter as? any CloudKeptInventory { sources = try await keeping.keptInventory() } else { sources = try await adapter.sourceInventory() }
          for source in sources { result[source.sourceId] = source }
        }
        catch { continue }
        // Their time counts from the answer: a look longer than the gap would be due again the moment it ends.
        secretsInventoryAt = CloudSyncBytes.now()
      } else {
        if sparing, let at = inventoryAt[domain], (0..<Self.backlogInventoryGapMilliseconds).contains(CloudSyncBytes.now() - at) {
          inventoryOwed = true
          continue
        }
        askingDomain = domain
        do { for source in try await adapter.sourceInventory() { result[source.sourceId] = source } }
        catch let error where passOver {
          // This step itself was stopped: that is not the owner's answer.
          try Task.checkCancellation()
          if unansweredDomains.insert(domain).inserted {
            CloudSyncDiagnostics.shared.info("what this Mac holds: \(domain) did not answer (\(CloudSyncDiagnostics.kind(error))); its last answer stays and sync goes on")
          }
          continue
        }
        unansweredDomains.remove(domain)
        inventoryAt[domain] = CloudSyncBytes.now()
      }
      asked.insert(domain)
    }
    return (result, asked)
  }
  /// d24 perf: every owner was asked what it holds after EVERY fetch that applied something. The AI files and the chats look
  /// through their folders for that (measured: about 0.5 s of processor time each), and with thousands of project-file packs
  /// waiting a fetch ends every few seconds. While another fetch follows by itself, an owner asked less than a minute ago
  /// is not asked again and its last answer stays; what is owed is asked at the latest by the fetch that ends the backlog.
  /// Setup, a retry and an owner's own change still ask everyone at once.
  static let backlogInventoryGapMilliseconds: Int64 = 60_000
  private var inventoryAt: [String: Int64] = [:]
  private var inventoryOwed = false
  /// Another fetch is already asked for and runs by itself.
  private var moreFollows: Bool {
    #if DEBUG
    if let debugMoreFollows { return debugMoreFollows }
    #endif
    return automatic && pullRequested
  }
  #if DEBUG
  private var debugMoreFollows: Bool?
  func debugSetMoreFollows(_ value: Bool?) { debugMoreFollows = value }
  #endif
  /// Owners that did not answer the last time they were asked (one log line each, until they answer again).
  private var unansweredDomains: Set<String> = []
  // MARK: Coverage: what the verified inventory says (published) and what this Mac's adapter says (local) are
  // kept apart and combined FRESH each time, so a gap that heals clears (complete returns to true without a
  // new setup) and an ended exclusion disappears. Gaps (`blockedReasons`) make a source incomplete;
  // intentional exclusions never do.

  private func setPublishedCoverage(_ coverage: CloudCoverage) throws {
    try store.set("coverage-published:" + coverage.sourceId, coverage)
    try recomputeCoverage(coverage.sourceId)
  }
  private func setLocalCoverage(_ source: CloudSourceInventory) throws {
    try store.set("coverage-local:" + source.sourceId, source)
    // A source an adapter lists only later (a boot-file folder chosen after sign-in) is known by its domain too.
    try store.set("coverage-domain:" + source.sourceId, source.domain)
    try recomputeCoverage(source.sourceId)
  }
  private func recomputeCoverage(_ sourceId: String) throws {
    let published: CloudCoverage? = try store.value("coverage-published:" + sourceId)
    let local: CloudSourceInventory? = try store.value("coverage-local:" + sourceId)
    // 13 Nov leftover: a source of a domain that is never in a first saved copy (boot files) has no verified snapshot
    // to wait for. With none published, this Mac's own statement is the whole of it.
    let domain: String? = try store.value("coverage-domain:" + sourceId)
    // 14 Nov (Mac mini): with no first upload a source's published coverage is only this Mac's own setup statement
    // (settleFeedBaselineIfSent), and this Mac owns it. When that statement is gone (lost to the registration race
    // fixed in dropVanishedCoverage), nothing can ever publish it again: this Mac's own statement is the whole of it,
    // never "Waiting for a verified snapshot." for good. A source still in an unsettled first copy is not owned yet.
    let ownFeedStatement = try published == nil && !firstUpload && (store.value("baseline") as String?) == "feed"
      && (store.value("coverage-owner:" + sourceId) as Bool?) == true
    let noSnapshot = published == nil && ((domain.map { withoutSetup.contains($0) } ?? false) || ownFeedStatement)
    let gaps = (published.map { $0.blockedReasons } ?? (noSnapshot ? [] : ["Waiting for a verified snapshot."])) +
      (local.map { $0.blockedReasons } ?? ["This source has not been inventoried here."])
    try store.set("coverage:" + sourceId, CloudCoverage(sourceId: sourceId, inventoryRow: local?.inventoryRow ?? published?.inventoryRow ?? "",
      complete: (published?.complete ?? noSnapshot) && local?.complete == true, items: local?.items ?? published?.items ?? 0,
      bytes: local?.bytes ?? published?.bytes ?? 0, blockedReasons: Array(Set(gaps)).sorted(),
      exclusions: Array(Set((published?.exclusions ?? []) + (local?.exclusions ?? []))).sorted()))
  }
  private func rememberCoverage(_ coverage: [CloudCoverage]) async throws {
    for source in coverage { try setPublishedCoverage(source) }
    try await refreshKnownCoverage()
  }
  private var coverageRefreshRequested = false
  /// 15 Dec 2026 (MacBook, 0.23.6.9; SYNC-CPU.md): asking the saved-password owners what they hold makes them read it all
  /// again (the key files look through every project folder). It was asked after EVERY fetch that brought anything, while
  /// the engine was held: a minute of sending, then two to three minutes of that, and nothing went up meanwhile. They are
  /// asked when the fetch brought saved passwords, when a person or an owner asked for a retry, at setup, and otherwise
  /// at most every 15 minutes. Their own captures on a change are not touched.
  static let secretsInventoryGapMilliseconds: Int64 = 15 * 60_000
  private var secretsInventoryGap = CloudSyncEngine.secretsInventoryGapMilliseconds
  /// Tests: a short gap.
  func setSecretsInventoryGap(_ milliseconds: Int64) { secretsInventoryGap = milliseconds }
  private var secretsInventoryAt: Int64?
  private func secretsInventoryDue(after receipts: [CloudImportReceipt]) -> Bool {
    guard !coverageRefreshRequested, let at = secretsInventoryAt else { return true }
    let since = CloudSyncBytes.now() - at
    if since >= secretsInventoryGap || since < 0 { return true }
    return bringsSavedPasswords(receipts)
  }
  /// `after`: what a fetch just brought, or nothing when an owner's own look changed; nil at setup: everything is asked.
  /// 15 Dec 2026 (MacBook; SYNC-WRITES.md): after a fetch one owner that cannot answer is passed over. On his Mac EVERY
  /// fetch that applied something ended as a failed step here, after all its work was done: 2, 4, ... 60 s of back-off each
  /// time with nothing sent meanwhile, the applied position never reported, and no log line (the chats owner answers with a
  /// cancellation while it is stopped, and a cancellation wrote none). At setup the answer of every owner is still needed.
  private func refreshKnownCoverage(after receipts: [CloudImportReceipt]? = nil, sparing: Bool = false) async throws {
    var secretsToo = true
    if let receipts { secretsToo = secretsInventoryDue(after: receipts) }
    let spare = sparing && !coverageRefreshRequested, kept = receipts != nil && !coverageRefreshRequested
    coverageRefreshRequested = false
    inventoryOwed = false
    let current: [String: CloudSourceInventory], asked: Set<String>
    do { (current, asked) = try await askedInventory(secretsToo: secretsToo, passOver: receipts != nil, sparing: spare, kept: kept) }
    catch { inventoryOwed = true; throw error }
    // The engine was stopped while an owner answered: nothing is written any more.
    if receipts != nil, Task.isCancelled { inventoryOwed = true; throw CancellationError() }
    for source in current.values {
      try setLocalCoverage(source)
      try correctPublishedGapIfHealed(source)
    }
    try dropVanishedCoverage(listed: Set(current.keys), asked: asked)
  }
  /// d24 (24 Dec, his Mac): after a fetch the engine waited here, with the send, until EVERY owner had said what it holds.
  /// Nine times in one afternoon that took 30 to 243 s, once 929 s, and nothing went up meanwhile. The answers are only the
  /// numbers of the Cloud page, so an owner gets a moment; after that sync goes on and its answer is written when it comes.
  /// One look at a time: what a fetch brings during a look is asked for once that look has ended.
  private func refreshCoverageBesideSync(after receipts: [CloudImportReceipt], sparing: Bool) async throws {
    guard coverageLook == nil else {
      inventoryOwed = true
      if bringsSavedPasswords(receipts) { coverageRefreshRequested = true }
      return
    }
    let id = UUID(), began = Date()
    let look = Task {
      var failure: (any Error)?
      do { try await refreshKnownCoverage(after: receipts, sparing: sparing) } catch { failure = error }
      coverageLookEnded(id, failure, began: began)
    }
    coverageLook = CoverageLook(id: id, task: look)
    let patience = Task { try? await Task.sleep(for: inventoryPatience); wakeCoverageWait(id) }
    let slow = Task {
      try? await Task.sleep(for: .seconds(30))
      if !Task.isCancelled, coverageLook?.id == id {
        CloudSyncDiagnostics.shared.info("what this Mac holds: \(askingDomain ?? "an owner") still reads after 30 s; sync goes on")
      }
    }
    coverageLook?.slow = slow
    await withTaskCancellationHandler {
      await withCheckedContinuation { (wait: CheckedContinuation<Void, Never>) in
        if coverageLook?.id == id { coverageLook?.wait = wait } else { wait.resume() }
      }
    } onCancel: { look.cancel(); Task { await self.wakeCoverageWait(id) } }
    patience.cancel()
    if coverageLook?.id == id {
      coverageLook?.passed = true
      try Task.checkCancellation()
      return
    }
    if let failure = coverageLookFailure { coverageLookFailure = nil; throw failure }
  }
  private struct CoverageLook {
    let id: UUID
    let task: Task<Void, Never>
    var slow: Task<Void, Never>?
    var wait: CheckedContinuation<Void, Never>?
    /// Sync went on without it.
    var passed = false
  }
  private var coverageLook: CoverageLook?
  /// The failure of a look the fetch still waited for: it fails that fetch, as before.
  private var coverageLookFailure: (any Error)?
  /// The owner being asked now (one log line).
  private var askingDomain: String?
  private var inventoryPatience: Duration = .seconds(1)
  /// Tests: a short moment.
  func setInventoryPatience(_ patience: Duration) { inventoryPatience = patience }
  private func wakeCoverageWait(_ id: UUID) {
    guard coverageLook?.id == id else { return }
    let wait = coverageLook?.wait; coverageLook?.wait = nil; wait?.resume()
  }
  private func coverageLookEnded(_ id: UUID, _ failure: (any Error)?, began: Date) {
    guard let look = coverageLook, look.id == id else { return }
    coverageLook = nil
    look.slow?.cancel()
    guard look.passed else { coverageLookFailure = failure; look.wait?.resume(); return }
    let took = Int(Date().timeIntervalSince(began).rounded())
    if let failure, !(failure is CancellationError) { CloudSyncDiagnostics.shared.report("fetch: what this Mac holds", failure) }
    else if failure == nil, took >= 30 { CloudSyncDiagnostics.shared.info("what this Mac holds: read in \(took) s; sync went on meanwhile") }
    // Something came in during the look: one more fetch asks for it. A failed look waits for the next ordinary fetch.
    if failure == nil, inventoryOwed || coverageRefreshRequested { pullRequested = true; scheduleSend() }
  }
  private func bringsSavedPasswords(_ receipts: [CloudImportReceipt]) -> Bool {
    let rows = Set(adapters.filter { secretsDomains.contains($0.key) }.flatMap { $0.value.inventoryRows })
    return receipts.contains { !rows.isDisjoint(with: $0.inventoryRow.split(separator: ",").map(String.init)) }
  }
  /// Contract addition (13 Nov leftover): an adapter's sources changed outside a pull (boot files: a folder chosen and
  /// the waiting files written). The coverage the Cloud page reads is taken again now. Nothing is sent or fetched.
  public func refreshCoverage() async throws { try await refreshKnownCoverage(after: []) }
  /// 13 Nov leftover: a source its adapter no longer lists (boot files' "wait for a folder" line once every file has
  /// its folder) kept its last statement for ever, so the page said "2 boot files wait for a folder" after they were
  /// written. A registered adapter's word is the whole truth about its own sources: such a source leaves coverage.
  /// Saved-password sources are skipped (a locked vault lists nothing without the sources having gone). With a first
  /// upload, what the account's inventory published about the source stays and only this Mac's part goes.
  /// 14 Nov (Mac mini, "Settings: Not complete" for ever): only a domain whose adapter was ASKED in this pass may lose
  /// a source. Judged against the live adapter list, an adapter registered during the pass lost its first-copy coverage
  /// the moment it registered, and nothing ever wrote it again ("Waiting for a verified snapshot." for good).
  private func dropVanishedCoverage(listed: Set<String>, asked: Set<String>) throws {
    for (key, value) in try store.prefixed("coverage-local:") {
      let sourceId = String(key.dropFirst("coverage-local:".count))
      guard !listed.contains(sourceId), let local = try? JSONDecoder().decode(CloudSourceInventory.self, from: value),
        asked.contains(local.domain), adapters[local.domain] != nil, !secretsDomains.contains(local.domain) else { continue }
      try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
      let published: CloudCoverage? = try store.value("coverage-published:" + sourceId)
      if published != nil && firstUpload { try recomputeCoverage(sourceId); continue }
      for gone in ["coverage:", "coverage-published:"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data((gone + sourceId).utf8)]) }
    }
  }

  // MARK: Coverage corrections (round 5 S3, Decker): no gap is permanent by construction.

  /// Engine-owned record kind carried in the feed: a source's corrected published coverage.
  static let coverageDomain = "sync-coverage"
  /// The Mac that healed a gap present in the published inventory publishes the correction: once its own source
  /// is complete and nothing of it is queued, held or parked, it queues a coverage record (once per published
  /// state). Every Mac, itself included, adopts it as that source's published coverage.
  private func correctPublishedGapIfHealed(_ local: CloudSourceInventory) throws {
    // Only the Mac that published the account's inventory may correct it: another Mac being complete locally
    // says nothing about what the publisher failed to upload (round 6 M1).
    let owner: Bool = try store.value("coverage-owner:" + local.sourceId) ?? false
    let maker: String? = try store.value("inventoryMaker")
    let baseline: String? = try store.value("baseline")
    // The switch: with no first upload a source's published coverage is this Mac's OWN setup statement. It never
    // travels, so this Mac corrects it here and sends no record.
    let ownStatement = !firstUpload && baseline == "feed"
    guard owner, ownStatement || maker == deviceId else { return }
    guard local.complete, local.blockedReasons.isEmpty, brainDomains.contains(local.domain),
      let published: CloudCoverage = try store.value("coverage-published:" + local.sourceId), !published.complete || !published.blockedReasons.isEmpty else { return }
    let marker = "coverage-correction:" + local.sourceId
    let state = CloudSyncBytes.hash(try CloudSyncCanonical.encode(published))
    guard (try store.value(marker) as String?) != state else { return }
    guard try store.rows("SELECT opId FROM parked_ops WHERE sourceId=? LIMIT 1", [Data(local.sourceId.utf8)]).isEmpty else { return }
    for row in try store.rows("SELECT r.bytes FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.state IN ('queued','parked')") {
      if try JSONDecoder().decode(CloudOperation.self, from: row[0]).source.sourceId == local.sourceId { return }
    }
    let corrected = CloudCoverage(sourceId: local.sourceId, inventoryRow: local.inventoryRow, complete: true, items: local.items, bytes: local.bytes,
      blockedReasons: [], exclusions: Array(Set(published.exclusions + local.exclusions)).sorted())
    if ownStatement {
      try store.set(marker, state)
      try setPublishedCoverage(corrected)
      return
    }
    // Device trust: no coverage record is published while any pack waits on this Mac.
    guard try store.heldRows().isEmpty else { return }
    let payload = CloudValue(try NativeRPCValue.parseJSON(CloudSyncCanonical.encode(corrected)))
    let id = UUID().uuidString.lowercased()
    let op = CloudOperation(v: 1, opId: id, originDevice: deviceId, domain: Self.coverageDomain, entityId: local.sourceId, revision: id,
      parents: [], kind: .put, source: .init(sourceId: local.sourceId, recordId: id), createdAt: CloudSyncBytes.now(),
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
    _ = try store.enqueue([op])
    try store.set(marker, state)
    try setPublishedCoverage(corrected)
    sendRequested = true
  }
  /// A correction is adopted only from the account inventory's maker (round 6 M1), and under device trust only
  /// when the pack's VERIFIED signer is that maker: the record's own origin field can only narrow this, never
  /// grant it. With no first upload there is no maker and no correction is adopted. Any other device's
  /// correction is kept as a record, not adopted.
  private func applyCoverageCorrections(_ operations: [CloudOperation], signer: String) throws {
    let maker: String? = try store.value("inventoryMaker")
    for op in operations where op.domain == Self.coverageDomain {
      let corrected = try JSONDecoder().decode(CloudCoverage.self, from: CloudSyncCanonical.encode(op.payload))
      guard corrected.sourceId == op.entityId else { throw CloudFailure.checksumMismatch }
      guard let maker, signer == maker, op.originDevice == maker else { continue }
      try setPublishedCoverage(corrected)
    }
  }
  public func restoreProgress() async throws -> CloudRestoreProgress {
    let budgetState = try await budget.status()
    let locallyBlocked: Bool = try store.value("blocked") ?? false
    let protectedPending: Bool = try store.value("secretsPending") ?? false
    let bootstrapCut: String? = try store.value("bootstrapInProgress")
    let parked = Int(String(decoding: try store.rows("SELECT count(*) FROM parked_ops")[0][0], as: UTF8.self)) ?? 0
    // Round 6 S7d: only edits still parked; a parked_sends row of an edit back in the queue keeps its back-off only.
    let parkedSends = Int(String(decoding: try store.rows("SELECT count(*) FROM parked_sends p JOIN outbox o ON o.opId=p.opId WHERE o.state='parked'")[0][0], as: UTF8.self)) ?? 0
    // Round 6 S6: a saved-password pack this Mac cannot open stays a gap on saved-password sources; it does not
    // hold the account-wide flag (saved passwords never block memory).
    let blocked = locallyBlocked || protectedPending || bootstrapCut != nil || parked > 0 || parkedSends > 0
    // Parked records are kept as cloud-verified for inventories, but they are not applied here.
    let applied = max(0, try store.verifiedCount() - parked)
    return .init(queued: try store.queuedCount(), applied: applied,
      blocked: (blocked || budgetState.blocked != nil || budgetState.retryAt > CloudSyncBytes.now()) ? 1 : 0,
      brainSeq: try store.value("brainSeq") ?? .zero, secretsSeq: try store.value("secretsSeq") ?? .zero, coverage: try reportedCoverage())
  }
  public func contextReady(projectId: String) async throws -> CloudContextReady {
    let progress = try await restoreProgress()
    let sourceCoverage = try progress.coverage.filter { coverage in
      let domain: String? = try store.value("coverage-domain:" + coverage.sourceId)
      return domain.map { brainDomains.contains($0) } ?? true
    }
    let hasPending = try store.hasPending(projectId: projectId, domains: brainDomains)
    let budgetState = try await budget.status()
    let locallyBlocked: Bool = try store.value("blocked") ?? false
    let bootstrapCut: String? = try store.value("bootstrapInProgress")
    let brainBlocked = locallyBlocked || bootstrapCut != nil || budgetState.blocked != nil || budgetState.retryAt > CloudSyncBytes.now()
    let head: CloudSequence? = try store.value("headSeq")
    let verifiedInventory = try baselineSettled()
    let paused: Bool = try store.value("paused") ?? false
    // Round 5 M2: nothing parked, in or out, whatever source it belongs to (a source may have no row here).
    let nothingParked = try ["parked_ops", "parked_sends WHERE permanent IN (0,1) AND opId IN (SELECT opId FROM outbox WHERE state='parked')"].allSatisfy {
      try store.rows("SELECT 1 FROM " + $0 + " LIMIT 1").isEmpty
    }
    let ready = verifiedInventory && head != nil && progress.brainSeq == head && !hasPending && !brainBlocked &&
      !sourceCoverage.isEmpty && sourceCoverage.allSatisfy(\.complete) && !paused && nothingParked
    return .init(projectId: projectId, throughSeq: progress.brainSeq,
      sourceCounts: .init(domains: sourceCoverage.count, records: sourceCoverage.reduce(0) { $0 + $1.items }, files: 0,
        bytes: sourceCoverage.reduce(0) { $0 + $1.bytes }, blocked: brainBlocked ? 1 : 0), verified: ready,
      missingSources: sourceCoverage.filter { !$0.complete }.map(\.sourceId) + (verifiedInventory ? [] : [unsettledBaselineLabel]))
  }
  /// Seals and stores an inventory object; it is uploaded later in a batch (`sendObjects`), before publishing.
  private func persistObject(_ plain: Data, key base: String) async throws -> CloudBlobRef {
    // The content hash is part of the key: a retry whose bytes changed (e.g. live source counts moved
    // after a failed upload) seals a new object instead of reusing one that no longer matches its digest.
    let key = base + ":" + CloudSyncBytes.hash(plain)
    // Reuse needs either the sealed bytes or the cloud's receipt (launch reconciliation may have removed an
    // unsent, unreferenced object; then it is sealed again, under the same content key).
    if let id: String = try store.value(key), let row = try store.rows("SELECT descriptor,bytes,receipt FROM objects WHERE blobId=?", [Data(id.utf8)]).first,
      !row[1].isEmpty || !row[2].isEmpty {
      let ref = try JSONDecoder().decode(CloudBlobRef.self, from: row[0])
      inventoryObjects.append(ref)
      if !row[1].isEmpty { keepBytes.insert(ref.blobId) }
      return ref
    }
    let id = UUID().uuidString.lowercased()
    let envelope = try await content.seal(plain, blobId: id, storageClass: .brain, purpose: .brain, epoch: epoch, codec: .gzip)
    let bytes = try CloudSyncCanonical.encode(envelope)
    let ref = CloudSyncBytes.blob(bytes, envelope: envelope)
    // Never more than the staging bound: before staging this object, send what is sealed so far and let its
    // bytes go (the publisher then reads those leaves back from the cloud when it imports its own inventory).
    if try store.stagedBytes() + Int64(bytes.count) > staging.maximumStagedBytes, !inventoryObjects.isEmpty {
      try await sendObjects(inventoryObjects)
      keepBytes.subtract(inventoryObjects.map(\.blobId))
      try store.dropReceiptedBytes(inventoryObjects.map(\.blobId))
    }
    try store.transaction {
      try store.execute("INSERT INTO objects(blobId,bytes,descriptor) VALUES (?,?,?)", [Data(id.utf8), bytes, try CloudSyncCanonical.encode(ref)])
      try store.set(key, id)
    }
    inventoryObjects.append(ref)
    keepBytes.insert(ref.blobId)
    return ref
  }
  /// Objects sealed for the inventory being built; sent together (batched) just before it is published.
  private var inventoryObjects: [CloudBlobRef] = []
  /// Client cut 1: uploads up to 16 objects per prepare and per finalize (and a batch of at most 48 MiB, so every
  /// upload finishes well inside its five-minute ticket), then reads them back with one `/blobs/read` per batch.
  /// Each item's finalize result is handled on its own: an item with any error goes through the single-object
  /// path (`sendObject`), which keeps the repair, saved-password and failure rules.
  private func sendObjects(_ refs: [CloudBlobRef]) async throws {
    var batch: [(CloudBlobRef, Data)] = [], batchBytes: Int64 = 0, seen = Set<String>()
    for ref in refs where seen.insert(ref.blobId).inserted {
      guard let row = try store.rows("SELECT receipt,descriptor,bytes FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).first else { throw CloudFailure.unavailable }
      guard try JSONDecoder().decode(CloudBlobRef.self, from: row[1]) == ref else { throw CloudFailure.idReused }
      if !row[0].isEmpty {
        guard try JSONDecoder().decode(CloudBlobRef.self, from: row[0]) == ref else { throw CloudFailure.idReused }
        continue
      }
      if batch.count >= uploadBatchLimit || (!batch.isEmpty && batchBytes + ref.bytes > Self.uploadBatchBytes) {
        try await sendBatch(batch); batch = []; batchBytes = 0
      }
      batch.append((ref, row[2])); batchBytes += ref.bytes
    }
    if !batch.isEmpty { try await sendBatch(batch) }
  }
  static let uploadBatchBytes: Int64 = 48 * 1024 * 1024
  /// Files per prepare/finalize: starts small and grows to 16 at the measured upload rate (round 5 S5).
  private var uploadBatchLimit = 4
  static func milliseconds(_ duration: Duration) -> Int64 {
    let parts = duration.components
    return parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
  }
  private func sendBatch(_ batch: [(CloudBlobRef, Data)]) async throws {
    if batch.count == 1 { _ = try await sendObject(batch[0].0); return }
    var uploads: [CloudBlobUpload] = []
    for (ref, bytes) in batch {
      try CloudSyncSealedFile.validate(bytes, reference: ref)
      if ref.storageClass == .brain { _ = try await content.open(decodeEnvelope(bytes)) }
      let uploadKey = "upload:" + ref.blobId + ":device:" + deviceId
      let uploadId: String
      if let existing: String = try store.value(uploadKey) { uploadId = existing }
      else { uploadId = UUID().uuidString.lowercased(); try store.set(uploadKey, uploadId) }
      uploads.append(.init(uploadId: uploadId, blobId: ref.blobId, storageClass: ref.storageClass, purpose: ref.purpose,
        keyEpoch: ref.keyEpoch, bytes: ref.bytes, sha256: ref.sha256, md5: ref.md5))
    }
    let sendingTransport = transport
    let preparing = uploads
    let tickets = try await outgoingNetwork { _ in try await sendingTransport.prepareBlobs(preparing) }
    guard tickets.count == uploads.count, zip(tickets, uploads).allSatisfy({ $0.uploadId == $1.uploadId && $0.blobId == $1.blobId }) else { throw CloudFailure.checksumMismatch }
    var finalize: [CloudBlobFinalize] = [], single: [CloudBlobRef] = [], deferred: [(CloudBlobRef, Data)] = []
    // Round 5 S5: finalize while the oldest ticket is still young. Once the upload window (default three
    // minutes) has passed since prepare, the remaining files go to a fresh batch instead of being uploaded
    // under tickets that would expire before finalize and then be uploaded a second time.
    let preparedAt = CloudSyncBytes.now()
    let window = Self.milliseconds(staging.uploadWindow)
    for ((ref, bytes), (ticket, upload)) in zip(batch, zip(tickets, uploads)) {
      if !ticket.alreadyPresent, !finalize.isEmpty, CloudSyncBytes.now() - preparedAt > window { deferred.append((ref, bytes)); continue }
      if !ticket.alreadyPresent {
        do { fileUploadStarted = true; let io = objects, uploadTicket = ticket; try await outgoingNetwork { _ in try await io.upload(bytes, ticket: uploadTicket) } }
        catch CloudSyncTransferFailure.uploadExpired { single.append(ref); continue }
      }
      try fault(.afterUpload)
      finalize.append(.init(uploadId: upload.uploadId, blobId: ref.blobId, ticket: ticket.ticket))
    }
    var finalized: [CloudBlobRef] = []
    if !finalize.isEmpty {
      let finalizing = finalize
      let results = try await outgoingNetwork { _ in try await sendingTransport.finalizeBlobs(finalizing) }
      guard results.count == finalize.count else { throw CloudFailure.checksumMismatch }
      for (item, result) in zip(finalize, results) {
        guard result.uploadId == item.uploadId, let ref = batch.first(where: { $0.0.blobId == item.blobId })?.0 else { throw CloudFailure.checksumMismatch }
        if result.error != nil { single.append(ref); continue }
        guard result.blob == ref else { throw CloudFailure.checksumMismatch }
        try fault(.afterFinalize)
        finalized.append(ref)
      }
    }
    // Finalized objects are read back before their publication or local receipt: one call for the batch.
    if !finalized.isEmpty {
      let links = try await transport.readBlobs(ids: finalized.map(\.blobId))
      for ref in finalized {
        guard let bytes = batch.first(where: { $0.0.blobId == ref.blobId })?.1 else { throw CloudFailure.unavailable }
        guard let link = links.first(where: { $0.blob.blobId == ref.blobId }), link.blob == ref else { throw CloudFailure.checksumMismatch }
        let remote: Data
        do { remote = try await objects.download(link.getUrl, maximumBytes: CloudWire.maximumBlobBytes) }
        catch CloudSyncTransferFailure.readExpired { remote = try await downloadObject(ref) }
        guard remote == bytes else { throw CloudFailure.checksumMismatch }
        try store.execute("UPDATE objects SET receipt=? WHERE blobId=?", [try CloudSyncCanonical.encode(ref), Data(ref.blobId.utf8)])
        // The cloud holds it with a read-back receipt: the sealed bytes leave this Mac (references stay).
        if !keepBytes.contains(ref.blobId) { try store.dropReceiptedBytes([ref.blobId]) }
      }
    }
    for ref in single { _ = try await sendObject(ref) }
    // Grow the batch while uploads finish well inside the window; halve it when files had to wait.
    if deferred.isEmpty, CloudSyncBytes.now() - preparedAt < window / 3 { uploadBatchLimit = min(16, uploadBatchLimit * 2) }
    else if !deferred.isEmpty { uploadBatchLimit = max(1, uploadBatchLimit / 2) }
    if !deferred.isEmpty { try await sendBatch(deferred) }
  }
  private func sendObject(_ ref: CloudBlobRef) async throws -> CloudBlobRef {
    guard let row = try store.rows("SELECT receipt,descriptor FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).first else { throw CloudFailure.unavailable }
    guard try JSONDecoder().decode(CloudBlobRef.self, from: row[1]) == ref else { throw CloudFailure.idReused }
    if !row[0].isEmpty {
      guard try JSONDecoder().decode(CloudBlobRef.self, from: row[0]) == ref else { throw CloudFailure.idReused }
      return ref
    }
    guard let bytes = try store.rows("SELECT bytes FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).first?[0] else { throw CloudFailure.unavailable }
    try CloudSyncSealedFile.validate(bytes, reference: ref)
    if ref.storageClass == .brain { _ = try await content.open(decodeEnvelope(bytes)) }
    let uploadId: String
    let uploadKey = "upload:" + ref.blobId + ":device:" + deviceId
    if let existing: String = try store.value(uploadKey) { uploadId = existing }
    else { uploadId = UUID().uuidString.lowercased(); try store.set(uploadKey, uploadId) }
    let upload = CloudBlobUpload(uploadId: uploadId, blobId: ref.blobId, storageClass: ref.storageClass, purpose: ref.purpose,
      keyEpoch: ref.keyEpoch, bytes: ref.bytes, sha256: ref.sha256, md5: ref.md5)
    var results: [CloudBlobResult] = []
    for attempt in 0..<2 {
      let sendingTransport = transport
      guard var ticket = try await outgoingNetwork({ _ in try await sendingTransport.prepareBlobs([upload]) }).first, ticket.uploadId == uploadId, ticket.blobId == ref.blobId else { throw CloudFailure.checksumMismatch }
      if !ticket.alreadyPresent {
        do { fileUploadStarted = true; let io = objects, uploadTicket = ticket; try await outgoingNetwork { _ in try await io.upload(bytes, ticket: uploadTicket) } }
        catch CloudSyncTransferFailure.uploadExpired {
          guard let renewed = try await outgoingNetwork({ _ in try await sendingTransport.prepareBlobs([upload]) }).first, renewed.uploadId == uploadId, renewed.blobId == ref.blobId else { throw CloudFailure.checksumMismatch }
          ticket = renewed
          if !ticket.alreadyPresent { fileUploadStarted = true; let io = objects, uploadTicket = ticket; try await outgoingNetwork { _ in try await io.upload(bytes, ticket: uploadTicket) } }
        }
      }
      try fault(.afterUpload)
      let finalizing = CloudBlobFinalize(uploadId: uploadId, blobId: ref.blobId, ticket: ticket.ticket)
      results = try await outgoingNetwork { _ in try await sendingTransport.finalizeBlobs([finalizing]) }
      guard results.count == 1, results[0].uploadId == uploadId else { throw CloudFailure.checksumMismatch }
      guard let detail = results[0].error else { break }
      // An expired ticket or a vanished staging copy is repaired here: re-prepare and re-upload once.
      if attempt == 0, Self.repairableFinalizeCodes.contains(detail.code) {
        // The service keeps its answer per request id. A fresh prepare gets a new ticket, so the repaired
        // finalize is a different request instead of a replay of the saved refusal.
        try store.set("refresh-upload:" + uploadId, true)
        continue
      }
      // Protected-only refusals wait with saved passwords; they never block brain sync for the account.
      if ref.storageClass == .secrets, Self.protectedFinalizeCodes.contains(detail.code) { throw CloudFailure.secretsLocked }
      let failure = CloudFailure.remote(.init(code: detail.code, message: "Cloud file finalization is waiting.", retryable: detail.retryable, requestId: uploadId))
      try await budget.failed(failure)
      throw failure
    }
    guard results.count == 1, results[0].error == nil, results[0].blob == ref else { throw CloudFailure.checksumMismatch }
    try fault(.afterFinalize)
    // Finalized object is independently read back before its publication or local receipt.
    let remote = try await downloadObject(ref)
    guard remote == bytes else { throw CloudFailure.checksumMismatch }
    try store.execute("UPDATE objects SET receipt=? WHERE blobId=?", [try CloudSyncCanonical.encode(ref), Data(ref.blobId.utf8)])
    if !keepBytes.contains(ref.blobId) { try store.dropReceiptedBytes([ref.blobId]) }
    return ref
  }
  private func downloadObject(_ ref: CloudBlobRef) async throws -> Data {
    guard let first = try await transport.readBlobs(ids: [ref.blobId]).first, first.blob == ref else { throw CloudFailure.checksumMismatch }
    do { return try await objects.download(first.getUrl, maximumBytes: CloudWire.maximumBlobBytes) }
    catch CloudSyncTransferFailure.readExpired {
      guard let renewed = try await transport.readBlobs(ids: [ref.blobId]).first, renewed.blob == ref else { throw CloudFailure.checksumMismatch }
      return try await objects.download(renewed.getUrl, maximumBytes: CloudWire.maximumBlobBytes)
    }
  }
  private func readObject(_ ref: CloudBlobRef) async throws -> Data {
    guard let plain = try await readObjects([ref]).first else { throw CloudFailure.checksumMismatch }
    return plain
  }
  /// Inventory objects, up to 16 per call (client cut 3): a copy this Mac already holds with a verified receipt
  /// (its own uploads after read-back, or earlier downloads) is used locally (cut 5: the publisher does not
  /// download its own leaves again); the rest are asked for in ONE `/blobs/read`, and if links expire part-way
  /// only the remaining ids are asked for again.
  private func readObjects(_ refs: [CloudBlobRef]) async throws -> [Data] {
    guard refs.count <= 16 else {
      var all: [Data] = []
      for start in stride(from: 0, to: refs.count, by: 16) { all += try await readObjects(Array(refs[start..<min(start + 16, refs.count)])) }
      return all
    }
    var sealed: [String: Data] = [:], remote: [CloudBlobRef] = []
    for ref in refs {
      guard ref.storageClass == .brain, ref.purpose == .brain, ref.keyEpoch > 0 else { throw CloudFailure.unsupportedFormat }
      if let row = try store.rows("SELECT bytes,receipt FROM objects WHERE blobId=?", [Data(ref.blobId.utf8)]).first,
        !row[0].isEmpty, !row[1].isEmpty, row[1] == (try CloudSyncCanonical.encode(ref)) { sealed[ref.blobId] = row[0] }
      else if !remote.contains(ref) { remote.append(ref) }
    }
    var stalled = 0
    while !remote.isEmpty {
      let links = try await transport.readBlobs(ids: remote.map(\.blobId))
      for ref in remote {
        guard let link = links.first(where: { $0.blob.blobId == ref.blobId }), link.blob == ref else { throw CloudFailure.checksumMismatch }
        do { sealed[ref.blobId] = try await objects.download(link.getUrl, maximumBytes: CloudWire.maximumBlobBytes) }
        catch CloudSyncTransferFailure.readExpired { break }
      }
      let left = remote.filter { sealed[$0.blobId] == nil }
      // Links live about a minute: renew only what is left; give up if a fresh link expires before any download.
      if left.count == remote.count { stalled += 1; if stalled >= 2 { throw CloudFailure.unavailable } } else { stalled = 0 }
      remote = left
    }
    var plain: [Data] = []
    for ref in refs {
      guard let bytes = sealed[ref.blobId] else { throw CloudFailure.checksumMismatch }
      plain.append(try await openObject(bytes, ref: ref))
    }
    return plain
  }
  private func openObject(_ bytes: Data, ref: CloudBlobRef) async throws -> Data {
    try CloudSyncBytes.verify(bytes, ref: ref)
    let envelope = try decodeEnvelope(bytes)
    guard envelope.blobId == ref.blobId, envelope.epoch == ref.keyEpoch, envelope.storageClass == ref.storageClass,
      envelope.purpose == ref.purpose else { throw CloudFailure.checksumMismatch }
    return try await content.open(envelope)
  }
  private var setupGateChecked: String?
  /// The switch (no first upload): an upload that cannot go right now (a slow-down, no network) does not
  /// fail the setup. The files stay staged, within the staging bound, and go up with the baseline; for the rest
  /// of that setup run nothing more is tried as it arrives. Making ROOM under the staging bound (waitForRoom)
  /// still needs the upload: a setup whose files exceed the bound cannot finish without the network.
  private var setupUploadsDeferred = false
  private func uploadSetupFilesAsTheyArrive(_ cut: String) async throws {
    guard !firstUpload else { return try await uploadSetupFiles(cut) }
    guard !setupUploadsDeferred else { return }
    do { try await uploadSetupFiles(cut) }
    catch let failure as CloudFailure where failure == .budgetPaused || failure == .unavailable { setupUploadsDeferred = true }
  }
  /// Mac-next 2: how far the first copy is prepared on this Mac (records stored, records the cut holds), while setup
  /// reads its pages; nil otherwise. Shown by `baselineProgress()` instead of "Sending is held up".
  private var preparing: (done: Int, total: Int)?
  public func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt {
    // MAC-NEXT-5: a first copy waits for a fetch running alongside (a joining Mac's download) instead of failing
    // "busy" and waiting for a retry nobody arms (projects and agents never started on the joining MacBook).
    try await admit(bootstrap: true, waiting: true)
    setupGateChecked = nil
    setupUploadsDeferred = false
    defer { endBusy(); preparing = nil; scheduleSend() }
    do {
      guard !sources.isEmpty else { throw CloudFailure.invalidRequest }
      try beginBootstrap(cut.snapshotId)
      var estimate: Int? = 0
      for source in sources {
        if let known = estimate, let counting = source as? any CloudDomainSetupEstimating, let more = await counting.setupEstimate(cut: cut) { estimate = known + more }
        else { estimate = nil }
      }
      if let estimate { preparing = (0, estimate) }
      // Proof 3 (13 Nov): one information line when preparing starts and one when it ends; never a failure line.
      let preparingSince = Date()
      var prepared = 0
      CloudSyncDiagnostics.shared.info("preparing the first copy: " + (estimate.map { "\($0) records" } ?? "records not counted yet"))
      var coverage: [String: CloudCoverage] = [:], watermarks = cut.watermarks
      var declaredSources = Set<String>(), operationSources = Set<String>()
      for (sourceIndex, source) in sources.enumerated() {
        let inventory = try await source.sourceInventory()
        guard inventory.allSatisfy({ source.inventoryRows.contains($0.inventoryRow) && (brainDomains.contains($0.domain) || secretsDomains.contains($0.domain)) }) else { throw CloudFailure.unsupportedFormat }
        declaredSources.formUnion(inventory.map(\.sourceId))
        for item in inventory { try store.set("coverage-domain:" + item.sourceId, item.domain) }
        var pageIndex = 0
        for try await page in await source.snapshotPages(cut: cut) {
          try Task.checkCancellation()
          guard page.cut.snapshotId == cut.snapshotId, page.cut.at == cut.at else { throw CloudFailure.versionChanged }
          for (id, watermark) in page.cut.watermarks {
            if let old = watermarks[id], old != watermark { throw CloudFailure.versionChanged }
            watermarks[id] = watermark
          }
          try Self.checkRecordSizes(page.operations)
          try CloudSyncPack.validate(page.operations)
          try validateClasses(page.operations)
          operationSources.formUnion(page.operations.map { $0.source.sourceId })
          let files = page.files
          let key = "snapshot-page:\(cut.snapshotId):\(sourceIndex):\(pageIndex)"
          let digest = try Self.replayDigest(page)
          // Back-pressure: the next page is not stored (nor the one after it asked for) until it fits the bound.
          if (try store.value(key) as String?) == nil { try await waitForRoom(files.reduce(Int64(0)) { $0 + $1.bytes }) }
          try store.transaction {
            if let old: String = try store.value(key) {
              // An exact replay of a page already stored is accepted from its saved references alone: the
              // adapter need not (and cannot) seal the same bytes again, and the bytes are already retained.
              guard old == digest else { throw CloudFailure.idReused }
              return
            }
            // Rows and sealed bytes are durable before the next adapter page is requested.
            _ = try store.enqueue(page.operations, files: files, associations: page.associations, snapshotPage: key)
            try store.retainSnapshot(cut.snapshotId, operations: page.operations, keepBytes: false)
            for file in files {
              try store.execute("INSERT OR IGNORE INTO snapshot_files(snapshotId,blobId) VALUES (?,?)", [Data(cut.snapshotId.utf8), Data(file.blobId.utf8)])
            }
            try store.set(key, digest)
          }
          // Uploaded as it arrives; the sealed bytes leave at each file's read-back receipt.
          try await uploadSetupFilesAsTheyArrive(cut.snapshotId)
          for item in page.coverage { coverage[item.sourceId] = item }
          pageIndex += 1
          // A record's first part starts at offset 0; its later parts are not counted again.
          let firstParts = page.operations.filter { ($0.source.offset ?? 0) == 0 }.count
          prepared += firstParts
          if let now = preparing { preparing = (now.done + firstParts, now.total) }
        }
        let countKey = "snapshot-pages:\(cut.snapshotId):\(sourceIndex)"
        if let old: Int = try store.value(countKey), old != pageIndex { throw CloudFailure.idReused }
        try store.set(countKey, pageIndex)
      }
      CloudSyncDiagnostics.shared.info("first copy prepared: \(prepared) records in \(Int(Date().timeIntervalSince(preparingSince).rounded())) s")
      // Prepared: from here the page shows the send's own progress, never "Preparing n of n" during a download.
      preparing = nil
      guard !coverage.isEmpty, declaredSources.isSubset(of: Set(coverage.keys)), operationSources.isSubset(of: Set(coverage.keys)) else { throw CloudFailure.invalidRequest }
      try store.linkSnapshotFiles(cut.snapshotId)
      let actualCut = CloudSnapshotCut(snapshotId: cut.snapshotId, at: cut.at, watermarks: watermarks)
      let receipt = try await bootstrapStaged(cut: actualCut, coverage: coverage.values.sorted { $0.sourceId < $1.sourceId })
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("bootstrapInProgress".utf8)])
      try dropSetupStaging(cut.snapshotId)
      try releaseSettled()
      if !((try store.value("blocked") as Bool?) ?? false) { CloudSyncDiagnostics.shared.succeeded() }
      return receipt
    } catch { throw try await recordFailure(error, "first saved copy") }
  }
  public func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt {
    try await admit(bootstrap: true, waiting: true)
    setupUploadsDeferred = false
    defer { endBusy(); scheduleSend() }
    do {
      guard let first = snapshots.first else { throw CloudFailure.invalidRequest }
      try beginBootstrap(first.cut.snapshotId)
      let receipt = try await bootstrapOwned(snapshots)
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("bootstrapInProgress".utf8)])
      try dropSetupStaging(first.cut.snapshotId)
      try releaseSettled()
      return receipt
    }
    catch { throw try await recordFailure(error, "first saved copy") }
  }
  /// Contract addition, lane A's wiring only: give up a first setup that never published, so a NEW snapshot id
  /// may be used. Keeps the queue, the records, retained files and receipts (records of the old cut stay queued
  /// and send as ordinary records later; adapters keep stable record ids). Allowed in every state (round 6 S7a).
  public func abandonUnpublishedSetup() async throws {
    try await admit(bootstrap: true)
    defer { endBusy(); scheduleSend() }
    guard let cut: String = try store.value("bootstrapInProgress") else { return }
    // Round 6 S7a: allowed in every state, also after THIS Mac published and its own import then failed (with a
    // cut that cannot be replayed it would be stuck). Nothing is lost: the queue and receipts stay, and the Mac
    // joins the account's inventory (its own, if it published one) through the normal pull.
    try store.transaction {
      try store.execute("DELETE FROM metadata WHERE key=?", [Data(("setupPublished:" + cut).utf8)])
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("bootstrapInProgress".utf8)])
      try store.execute("DELETE FROM metadata WHERE key=?", [Data(("bootstrapMissingFiles:" + cut).utf8)])
      // S8: the abandoned cut's unlinked-file notes leave coverage with it.
      for (key, _) in try store.prefixed("unattributedProtectedFiles:snapshot-page:" + cut) + store.prefixed("unattributedProtectedFiles:snapshot:" + cut) {
        try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)])
      }
    }
  }
  /// What makes a setup page "the same page" on replay: the cut, its records, the REFERENCES of its files
  /// (id, hashes, size, class, purpose, epoch, source; not their local paths or bytes), its coverage numbers
  /// and its associations. A changed cut, record, file or coverage number is refused (idReused).
  private struct ReplayFile: Encodable { let reference: CloudBlobRef; let sourceId: String }
  private struct ReplayPage: Encodable {
    let cut: CloudSnapshotCut; let operations: [CloudOperation]; let files: [ReplayFile]
    let coverage: [CloudCoverage]; let associations: [CloudFileAssociation]
  }
  private static func replayDigest(_ page: CloudDomainSnapshot) throws -> String {
    CloudSyncBytes.hash(try CloudSyncCanonical.encode(ReplayPage(cut: page.cut, operations: page.operations,
      files: page.files.map { .init(reference: $0.reference, sourceId: $0.sourceId) }, coverage: page.coverage, associations: page.associations)))
  }
  // MARK: Staging bound and free-disk guard (setup pages, live files, inventory objects)

  /// Waits until `bytes` more sealed bytes fit: below the free-disk floor the setup pauses (reason in coverage)
  /// and resumes by itself; above the staging bound this cut's staged files are uploaded (and their bytes leave)
  /// first. A page larger than the bound, or staged bytes that cannot be uploaded now, stop the call with a reason.
  private func waitForRoom(_ bytes: Int64) async throws {
    guard bytes <= staging.maximumStagedBytes else {
      try store.set("stagingPaused", "A setup page is larger than the upload staging limit; the adapter must send smaller pages.")
      throw CloudFailure.invalidRequest
    }
    while true {
      if let free = staging.freeBytes(store.root), free < staging.minimumFreeBytes {
        let floor = Double(staging.minimumFreeBytes) / 1_073_741_824
        try store.set("stagingPaused", "Setup is paused: less than \(String(format: "%.0f", floor)) GB is free on this Mac. It continues by itself when space is free.")
        try await Task.sleep(for: staging.pauseInterval)
        continue
      }
      if try store.stagedBytes() + bytes <= staging.maximumStagedBytes { break }
      if let cut: String = try store.value("bootstrapInProgress") { try await uploadSetupFiles(cut) }
      try store.dropReceiptedBytes(except: keepBytes)
      if try store.stagedBytes() + bytes <= staging.maximumStagedBytes { break }
      try store.set("stagingPaused", "Uploads are waiting: files staged for upload fill this Mac's staging limit.")
      throw CloudFailure.unavailable
    }
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("stagingPaused".utf8)])
  }
  /// Sends this cut's staged files that the cloud does not hold yet (saved-password files wait apart).
  private func uploadSetupFiles(_ cut: String) async throws {
    let refs = try store.rows("SELECT objects.descriptor FROM objects JOIN snapshot_files ON objects.blobId=snapshot_files.blobId WHERE snapshot_files.snapshotId=? AND length(objects.bytes)>0 AND (objects.receipt IS NULL OR length(objects.receipt)=0)",
      [Data(cut.utf8)]).map { try JSONDecoder().decode(CloudBlobRef.self, from: $0[0]) }
    guard !refs.isEmpty else { return }
    // Round 6 S7b: the gate is asked once per setup run, not once per page with files.
    if setupGateChecked != cut {
      let gate = try await transport.capabilities()
      guard gate.features.contains("cloud") else { throw CloudFailure.gateClosed }
      guard gate.storageEntitled == true else { throw CloudFailure.storageRequired }
      setupGateChecked = cut
    }
    try await sendObjects(refs.filter { $0.storageClass == .brain })
    do { try await sendObjects(refs.filter { $0.storageClass == .secrets }) }
    catch CloudFailure.secretsLocked { try noteWaitingProtectedFiles(refs) }
  }
  private func beginBootstrap(_ snapshot: String) throws {
    if let previous: String = try store.value("bootstrapInProgress"), previous != snapshot { throw CloudFailure.versionChanged }
    try store.set("bootstrapInProgress", snapshot)
  }
  private func bootstrapOwned(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt {
    guard let first = snapshots.first else { throw CloudFailure.invalidRequest }
    var watermarks = first.cut.watermarks, coverage: [String: CloudCoverage] = [:]
    let replay = try snapshots.map { try Self.replayDigest($0) }
    if let retained: [String] = try store.value("snapshot-replay:" + first.cut.snapshotId), retained != replay { throw CloudFailure.idReused }
    try store.set("snapshot-replay:" + first.cut.snapshotId, replay)
    for (pageIndex, snapshot) in snapshots.enumerated() {
      guard snapshot.cut.snapshotId == first.cut.snapshotId, snapshot.cut.at == first.cut.at else { throw CloudFailure.versionChanged }
      for (id, value) in snapshot.cut.watermarks {
        if let previous = watermarks[id], previous != value { throw CloudFailure.versionChanged }
        watermarks[id] = value
      }
      try Self.checkRecordSizes(snapshot.operations)
      try validateClasses(snapshot.operations)
      let files = snapshot.files
      let pageKey = "snapshot:\(first.cut.snapshotId):\(pageIndex)"
      if (try store.value("snapshot-page-stored:" + pageKey) as Bool?) != true { try await waitForRoom(files.reduce(Int64(0)) { $0 + $1.bytes }) }
      try store.transaction {
        if (try store.value("snapshot-page-stored:" + pageKey) as Bool?) == true { return }
        _ = try store.enqueue(snapshot.operations, files: files, associations: snapshot.associations, snapshotPage: pageKey)
        try store.set("snapshot-page-stored:" + pageKey, true)
        try store.retainSnapshot(first.cut.snapshotId, operations: snapshot.operations, keepBytes: false)
        for file in files { try store.execute("INSERT OR IGNORE INTO snapshot_files(snapshotId,blobId) VALUES (?,?)", [Data(first.cut.snapshotId.utf8), Data(file.blobId.utf8)]) }
      }
      try await uploadSetupFilesAsTheyArrive(first.cut.snapshotId)
      for item in snapshot.coverage { coverage[item.sourceId] = item }
    }
    try store.linkSnapshotFiles(first.cut.snapshotId)
    return try await bootstrapStaged(cut: .init(snapshotId: first.cut.snapshotId, at: first.cut.at, watermarks: watermarks), coverage: coverage.values.sorted { $0.sourceId < $1.sourceId })
  }
  private func bootstrapStaged(cut: CloudSnapshotCut, coverage: [CloudCoverage]) async throws -> CloudCheckpointReceipt {
    // The switch: no first upload. Setup ends once every page is stored on this Mac (beginFeedBaseline).
    if !firstUpload { return try await beginFeedBaseline(cut: cut, coverage: coverage) }
    let remote = try await transport.state()
    guard remote.capabilities.features.contains("cloud") else { throw CloudFailure.gateClosed }
    guard remote.capabilities.storageEntitled == true else { throw CloudFailure.storageRequired }
    // On a non-empty account catch up first: a file a record names may arrive with the feed.
    if remote.headSeq > .zero { _ = try await pullOwned() }
    let refs = try setupFileRefs(cut)
    try await sendObjects(refs.filter { $0.storageClass == .brain })
    do { try await sendObjects(refs.filter { $0.storageClass == .secrets }) }
    catch CloudFailure.secretsLocked {
      // A protected-only refusal must not hold the memory inventory; protected segments send it first.
      try noteWaitingProtectedFiles(refs)
    }
    if remote.headSeq > .zero { return try await importExistingBaseline(cut: cut, coverage: coverage) }
    return try await publishStagedInventory(cut: cut, coverage: coverage, staging: cut.snapshotId, through: .zero)
  }
  /// Every file the cut hands over AND every file its records name. All must be on this Mac before the setup can
  /// count those records as saved; a named file that is not here refuses the setup (a gap on its source).
  private func setupFileRefs(_ cut: CloudSnapshotCut) throws -> [CloudBlobRef] {
    var blobIds = Set(try store.rows("SELECT blobId FROM snapshot_files WHERE snapshotId=?", [Data(cut.snapshotId.utf8)]).map { String(decoding: $0[0], as: UTF8.self) })
    var sourceOf: [String: String] = [:]
    for row in try store.rows("SELECT DISTINCT outbox_files.blobId,snapshot_sources.sourceId FROM outbox_files JOIN snapshot_sources ON snapshot_sources.opId=outbox_files.opId WHERE snapshot_sources.snapshotId=?",
      [Data(cut.snapshotId.utf8)]) {
      let id = String(decoding: row[0], as: UTF8.self)
      blobIds.insert(id); sourceOf[id] = String(decoding: row[1], as: UTF8.self)
    }
    var refs: [CloudBlobRef] = [], missing: [String: [String]] = [:]
    for id in blobIds.sorted() {
      if let row = try store.rows("SELECT descriptor FROM objects WHERE blobId=?", [Data(id.utf8)]).first { refs.append(try JSONDecoder().decode(CloudBlobRef.self, from: row[0])) }
      else { missing[sourceOf[id] ?? "", default: []].append(id) }
    }
    guard missing.isEmpty else {
      // Reported as a gap on each record's source (coverage), until the file is handed over or setup is abandoned.
      try store.set("bootstrapMissingFiles:" + cut.snapshotId, missing)
      throw CloudFailure.invalidRequest
    }
    try store.execute("DELETE FROM metadata WHERE key=?", [Data(("bootstrapMissingFiles:" + cut.snapshotId).utf8)])
    return refs
  }

  // MARK: The baseline without a first upload: setup ends when its pages are stored; the upload resumes by itself

  /// This Mac's own baseline while it is still going up (key "feedBaseline"; its setup files under
  /// "feedBaselineFiles"). `lastRow` is the queue's last row when setup ended: the baseline is every memory
  /// record queued up to it.
  private struct FeedBaseline: Codable { let cut: String; let coverage: [CloudCoverage]; let lastRow: Int64; let total: Int }
  /// The switch `noFirstUploadInThisVersion`: setup ends WITHOUT a first upload, and as soon as every page is
  /// stored on this Mac. Its records were queued as ordinary records page by page; they go out as ordinary signed
  /// packs and every other Mac reads them from the feed. From here on nothing depends on the caller: the setup
  /// barrier ends (this Mac pulls and applies trusted devices' packs while its own baseline is still going up),
  /// and the upload continues by itself after a pause (a slow-down, no network) or a restart, through the
  /// ordinary send. Only when the baseline is in the Cloud does it settle (settleFeedBaselineIfSent).
  private func beginFeedBaseline(cut: CloudSnapshotCut, coverage: [CloudCoverage]) async throws -> CloudCheckpointReceipt {
    // The gate, asked once. "Not entitled" refuses the setup. No answer does not: every later request is judged
    // by the service anyway, and a setup must not depend on the network being there at this moment.
    do {
      let remote = try await transport.state()
      guard remote.capabilities.features.contains("cloud") else { throw CloudFailure.gateClosed }
      guard remote.capabilities.storageEntitled == true else { throw CloudFailure.storageRequired }
    }
    catch let failure as CloudFailure where failure == .gateClosed || failure == .storageRequired { throw failure }
    catch {}
    let files = try setupFileRefs(cut).map(\.blobId)
    let rows = try store.baselineRows(domains: brainDomains)
    try store.transaction {
      // A new setup over one still going up joins it: nothing of the earlier one is forgotten.
      let earlier: FeedBaseline? = try store.value("feedBaseline")
      let earlierFiles: [String] = try store.value("feedBaselineFiles") ?? []
      var joined = Dictionary((earlier?.coverage ?? []).map { ($0.sourceId, $0) }, uniquingKeysWith: { _, last in last })
      for item in coverage { joined[item.sourceId] = item }
      try store.set("feedBaseline", FeedBaseline(cut: cut.snapshotId, coverage: joined.values.sorted { $0.sourceId < $1.sourceId },
        lastRow: rows.last, total: rows.queued))
      try store.set("feedBaselineFiles", Array(Set(earlierFiles + files)).sorted())
      // Every page is stored: the setup barrier ends here.
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("bootstrapInProgress".utf8)])
    }
    // A first go right away. If it cannot finish now, that is an ordinary sync failure (recorded, retried by
    // itself); the setup itself is done.
    do {
      // B (13 Nov, the joining MacBook): this Mac's own records go up FIRST. They are marked as its baseline and lose
      // to what Cloud already holds (rule J), so nothing needs the download first; before, a joining Mac's 56 records
      // waited behind its whole ~300-pack download (and for ever when that stalled).
      _ = try await flushOwned(); _ = try await pullOwned(pageLimit: Self.scheduledFeedPages, slice: scheduledSliceSeconds, catchupSlice: scheduledCatchupSeconds); _ = try await flushOwned()
      try await budget.succeeded()
      try store.set("blocked", false)
    } catch { _ = try await recordFailure(error, "first saved copy (baseline)") }
    try await settleFeedBaselineIfSent()
    let through: CloudSequence = try store.value("brainSeq") ?? .zero
    return .init(checkpointId: "", throughSeq: through, verifiedBy: [], published: false)
  }
  /// The setup files of the baseline still going up that the Cloud does not hold yet.
  private func feedBaselineFilesWaiting() throws -> [CloudBlobRef] {
    let ids: [String] = try store.value("feedBaselineFiles") ?? []
    var refs: [CloudBlobRef] = []
    for id in ids {
      if let row = try store.rows("SELECT descriptor FROM objects WHERE blobId=? AND length(bytes)>0 AND (receipt IS NULL OR length(receipt)=0)", [Data(id.utf8)]).first {
        refs.append(try JSONDecoder().decode(CloudBlobRef.self, from: row[0]))
      }
    }
    return refs
  }
  /// Before its packs: the baseline's setup files go up (a file with no record of its own has no other way up).
  private func sendFeedBaselineFiles() async throws {
    let refs = try feedBaselineFilesWaiting()
    guard !refs.isEmpty else { return }
    try await sendObjects(refs.filter { $0.storageClass == .brain })
    do { try await sendObjects(refs.filter { $0.storageClass == .secrets }) }
    catch CloudFailure.secretsLocked { try noteWaitingProtectedFiles(refs) }
  }
  /// The baseline settles once it is in the Cloud: none of its memory records is queued any more and its memory
  /// files went up. What this Mac's setup stated about each source then becomes that source's published coverage
  /// on THIS Mac (no account-wide inventory states it), and this Mac is the one that corrects it later. Records
  /// the service keeps refusing are parked, not queued, and are reported on their source, as for any edit.
  private func settleFeedBaselineIfSent() async throws {
    guard let pending: FeedBaseline = try store.value("feedBaseline") else { return }
    // T4: an engine without memory kinds cannot tell what of the baseline is still queued ("nothing left" would be
    // true by definition): the baseline stays pending until memory is switched on again.
    guard !brainDomains.isEmpty, try store.baselineQueued(through: pending.lastRow, domains: brainDomains) == 0,
      try !feedBaselineFilesWaiting().contains(where: { $0.storageClass == .brain }) else { return }
    // T4: the settle and the coverage it publishes are one transaction, so a crash cannot leave one without the other.
    try store.transaction {
      try store.set("baseline", "feed")
      for item in pending.coverage { try store.set("coverage-owner:" + item.sourceId, true) }
      for item in pending.coverage { try setPublishedCoverage(item) }
      for key in ["feedBaseline", "feedBaselineFiles"] { try store.execute("DELETE FROM metadata WHERE key=?", [Data(key.utf8)]) }
    }
    try Self.dropFinishedSetupNotes(store)
    CloudSyncDiagnostics.shared.info("first copy sent: \(pending.total) records")
    try await refreshKnownCoverage()
  }
  /// E (13 Nov): a first copy's per-page notes (`snapshot-page:` and kin, 56,472 rows on the owner's Mac) only make
  /// a replay of an UNFINISHED setup exact. Once the first copy is complete they go: here, and once at launch for a
  /// store whose first copy completed under an earlier build. A replay after that re-stores pages idempotently.
  private static func dropFinishedSetupNotes(_ store: CloudSyncStore) throws {
    // The app's path (no first upload): the baseline went up through the feed.
    let settled = (try store.value("baseline") as String?) == "feed"
    guard (try store.value("bootstrapInProgress") as String?) == nil, settled else { return }
    for prefix in ["snapshot-page:", "snapshot-pages:", "snapshot-page-stored:", "snapshot-replay:"] {
      var upper = Array(prefix.utf8); upper[upper.count - 1] += 1
      try store.execute("DELETE FROM metadata WHERE key>=? AND key<?", [Data(prefix.utf8), Data(upper)])
    }
  }
  /// Why the baseline waits for a person (T4); these do not resume by themselves.
  /// A short "slow down" (429, or an old service's `budget_paused`); it ends by itself. 14 Nov: no daily allowance.
  public static let baselineRateReason = "Cloud asked this Mac to slow down for a moment. The upload goes on by itself in a few seconds."
  static let baselineSignInReason = "Sign in to Cloud again to finish the upload. It does not continue by itself."
  static let baselineRefusedReason = "The Cloud refused the upload. Press Try again on the Cloud page to send it again."
  static let baselinePausedReason = "Cloud sync is paused on this Mac. The upload continues when sync is switched on again."
  static let baselineMemoryOffReason = "Memory sync is switched off on this Mac. The upload continues when it is switched on again."
  static let baselineParkedReason = "Some records wait on this Mac: the Cloud refused them, or they wait behind one it refused. They are listed on their source."
  /// Contract addition: how far this Mac's own baseline has gone up; nil once it settled.
  public func baselineProgress() async throws -> CloudBaselineProgress? {
    if let preparing {
      return .init(total: max(preparing.total, preparing.done), sent: preparing.done, filesWaiting: 0, waitingUntil: nil, reason: nil, preparing: true)
    }
    guard let pending: FeedBaseline = try store.value("feedBaseline") else { return nil }
    // T4: with no memory kind in this engine the queue is counted over every kind but saved passwords; records
    // parked on the send side are not "sent".
    let left = try brainDomains.isEmpty ? store.baselineQueued(through: pending.lastRow, excluding: secretsDomains)
      : store.baselineQueued(through: pending.lastRow, domains: brainDomains)
    let parked = try store.baselineParked(through: pending.lastRow, excluding: secretsDomains)
    let files = try feedBaselineFilesWaiting().count
    let state = try await budget.status(), now = CloudSyncBytes.now()
    let stopped: Int64 = try store.value("sendStoppedUntil") ?? 0
    let paused: Bool = try store.value("paused") ?? false
    var waitingUntil: Int64? = nil, reason: String? = nil
    if state.blocked == "rate" {
      waitingUntil = state.retryAt > now ? state.retryAt : nil
      reason = Self.baselineRateReason
    } else if state.blocked == "auth" {
      reason = Self.baselineSignInReason
    } else if state.blocked == "remote" {
      reason = Self.baselineRefusedReason
    } else if paused {
      reason = Self.baselinePausedReason
    } else if brainDomains.isEmpty {
      reason = Self.baselineMemoryOffReason
    } else if stopped > now {
      waitingUntil = stopped
      reason = try store.value("sendStopped")
    } else if state.blocked != nil || state.retryAt > now {
      waitingUntil = state.retryAt > now ? state.retryAt : nil
      reason = "The Cloud did not answer. The upload is retried by itself."
    } else if parked > 0 {
      reason = Self.baselineParkedReason
    }
    return .init(total: pending.total, sent: max(0, pending.total - left - parked), filesWaiting: files, waitingUntil: waitingUntil, reason: reason)
  }
  private func publishStagedInventory(cut: CloudSnapshotCut, coverage: [CloudCoverage], staging: String, through: CloudSequence) async throws -> CloudCheckpointReceipt {
    guard try store.rows("SELECT opId FROM parked_ops WHERE conflict=1 LIMIT 1").isEmpty else {
      try store.set("publishBlocked", "Setup cannot publish this Mac's inventory while a record conflicts with another device's record of the same id.")
      throw CloudFailure.idReused
    }
    // Device trust: this Mac never builds on material it is holding. An inventory "through" a position would
    // cover packs this Mac never opened, so nothing is published while any pack waits (same guard as a conflict).
    guard try store.heldRows().isEmpty else {
      try store.set("publishBlocked", "Setup cannot publish this Mac's inventory while changes from a device that is not trusted on this Mac are waiting.")
      throw CloudFailure.unavailable
    }
    try store.execute("DELETE FROM metadata WHERE key=?", [Data("publishBlocked".utf8)])
    inventoryObjects = []
    let covered = through == .zero ? CloudSequence(1) : through
    var domains: [CloudSyncManifestDomain] = [], recordCount = 0, byteCount: Int64 = 2
    let names = try store.rows("SELECT DISTINCT domain FROM snapshot_records WHERE snapshotId=? ORDER BY domain", [Data(staging.utf8)]).map { String(decoding: $0[0], as: UTF8.self) }
    for domain in names where brainDomains.contains(domain) {
      let summary = try store.snapshotSummary(staging, domain: domain)
      if recordCount > 0 && summary.records > 0 { byteCount += 1 }
      recordCount += summary.records; byteCount += summary.bytes - 2
      domains.append(try await writeStagedDomain(domain: domain, cut: cut, staging: staging, through: covered))
    }
    let counts = CloudCounts(domains: domains.count, records: recordCount, files: 0, bytes: byteCount, blocked: coverage.filter { !$0.complete }.count)
    let manifest = CloudSyncManifest(v: 1, throughSeq: covered, createdAt: cut.at, sourceSnapshotId: cut.snapshotId,
      domains: domains, pathMaps: [], sourceCoverage: try coverage.filter { item in
        // A source with no known domain is left out of the brain manifest, never defaulted into it.
        let domain: String? = try store.value("coverage-domain:" + item.sourceId)
        return domain.map { brainDomains.contains($0) } ?? false
      }.map { .init(sourceId: $0.sourceId, complete: $0.complete, items: $0.items,
        bytes: $0.bytes, blockedReasons: $0.blockedReasons, cutoff: cut.watermarks[$0.sourceId],
        exclusions: $0.exclusions.isEmpty ? nil : $0.exclusions) }, counts: counts)
    let bytes = try CloudSyncCanonical.encode(manifest)
    let digest = CloudSyncBytes.hash(bytes)
    let key = "inventory:" + cut.snapshotId + ":" + through.rawValue
    let root = try await persistObject(bytes, key: key + ":root")
    let objectsToSend = inventoryObjects
    inventoryObjects = []
    try await sendObjects(objectsToSend)
    let request: CloudCheckpointRequest
    // A saved request is replayed only for exactly these manifest bytes; changed content is a new request.
    let requestKey = key + ":request:" + digest
    if let saved: CloudCheckpointRequest = try store.value(requestKey), saved.root == root, saved.inventoryDigest == digest { request = saved }
    else {
      request = .init(checkpointId: UUID().uuidString.lowercased(), throughSeq: through, root: root, inventoryDigest: digest, counts: counts)
      try store.set(requestKey, request)
    }
    let receipt: CloudCheckpointReceipt
    do { receipt = try await transport.publishCheckpoint(request) }
    catch CloudFailure.remote(let detail) where detail.code == "baseline_changed" { return try await importExistingBaseline(cut: cut, coverage: coverage) }
    // An unguarded Worker answers a raced first inventory with 0; importCheckpoint replays the feed after it.
    let racedInitial = through == .zero && receipt.throughSeq == .zero
    try store.set("setupPublished:" + cut.snapshotId, true)
    // This Mac published these sources' coverage: it is the one that may later correct a gap in it (S3).
    for item in coverage { try store.set("coverage-owner:" + item.sourceId, true) }
    guard receipt.published, receipt.checkpointId == request.checkpointId, receipt.throughSeq == covered || racedInitial,
      let current = try await transport.checkpoint(), current.root == root, current.inventoryDigest == request.inventoryDigest else { throw CloudFailure.checksumMismatch }
    _ = try await importCheckpoint(current)
    // Its own import done, the publisher no longer needs the inventory's sealed bytes.
    let published = keepBytes
    keepBytes = []
    try store.dropReceiptedBytes(Array(published))
    // Setup is complete once its inventory is published and imported. A send or pull failing afterwards is an
    // ordinary sync failure (recorded, retried); it must not leave this Mac behind the setup barrier.
    do {
      _ = try await flushOwned(); _ = try await pullOwned()
      try await budget.succeeded(); try store.set("blocked", false)
    } catch { _ = try await recordFailure(error, "first saved copy (baseline)") }
    try await rememberCoverage(coverage)
    return receipt
  }
  private func importExistingBaseline(cut: CloudSnapshotCut, coverage: [CloudCoverage]) async throws -> CloudCheckpointReceipt {
    // Catch up and drain; repeat a few times if edits keep arriving meanwhile, then publish at the
    // drained head anyway. Edits that are still queued send normally once the inventory exists.
    var rounds = 0
    while true {
      _ = try await pullOwned(); _ = try await flushOwned(); _ = try await pullOwned()
      if let checkpoint = try await transport.checkpoint() {
        _ = try await importCheckpoint(checkpoint)
        // Round 5 S2: the inventory is imported, so setup is complete; a pull failing afterwards is an ordinary
        // sync failure and must not keep this Mac behind the setup barrier.
        do { _ = try await pullOwned() } catch { _ = try await recordFailure(error, "first saved copy (catch-up)") }
        try await rememberCoverage(coverage)
        return .init(checkpointId: checkpoint.checkpointId, throughSeq: checkpoint.throughSeq, verifiedBy: checkpoint.verifiedBy, published: true)
      }
      rounds += 1
      if rounds >= Self.baselineDrainRounds { break }
      if try store.pending(limit: 1, domains: brainDomains, sendable: true).isEmpty { break }
    }
    // Ordinary commits may predate the first inventory. Capture only operations verified through this head.
    let head: CloudSequence = try store.value("brainSeq") ?? .zero
    guard head > .zero else { throw CloudFailure.versionChanged }
    // The first inventory after feed-first commits describes the merged, verified projection,
    // rather than repeating the losing device's original local-only source counts.
    let inventory = try await currentInventory()
    var merged = Dictionary(coverage.map { ($0.sourceId, $0) }, uniquingKeysWith: { _, last in last })
    for source in inventory.values where brainDomains.contains(source.domain) {
      merged[source.sourceId] = .init(sourceId: source.sourceId, inventoryRow: source.inventoryRow, complete: source.complete,
        items: source.items, bytes: source.bytes, blockedReasons: source.blockedReasons)
    }
    let staging = "verified:" + cut.snapshotId + ":" + head.rawValue
    try store.stageVerifiedInventory(staging)
    return try await publishStagedInventory(cut: cut, coverage: merged.values.sorted { $0.sourceId < $1.sourceId }, staging: staging, through: head)
  }
  static let baselineDrainRounds = 3
  static let repairableFinalizeCodes: Set<String> = ["code_expired", "checksum_mismatch"]
  static let protectedFinalizeCodes: Set<String> = ["secrets_locked", "rotation_required"]
  private struct StagedNode { let ref: CloudBlobRef; let after: Int64; let through: Int64 }
  private func writeStagedDomain(domain: String, cut: CloudSnapshotCut, staging: String, through: CloudSequence) async throws -> CloudSyncManifestDomain {
    var nodes: [StagedNode] = [], batch: [CloudOperation] = [], cursor: Int64 = 0, start: Int64 = 0
    // Staged rows are each record's canonical bytes, so a leaf's size is 2 + sum + (n - 1): a running
    // total replaces re-encoding the whole leaf for every record added. Each leaf is encoded once.
    var batchBytes = 2
    func leaf(_ batch: [CloudOperation], expected: Int) throws -> Data {
      let plain = try CloudSyncPack.encode(batch)
      guard plain.count == expected, plain.count <= maximumPackBytes else { throw CloudFailure.unsupportedFormat }
      return plain
    }
    while true {
      let page = try store.snapshotRows(staging, domain: domain, after: cursor)
      if page.isEmpty { break }
      for (index, bytes) in page {
        let operation = try JSONDecoder().decode(CloudOperation.self, from: bytes)
        // An inventory carries full records only: a skeleton (content released after settling) must never be
        // published as if it were the record. Without the content the inventory is not built.
        guard CloudSyncBytes.hash(try CloudSyncCanonical.encode(operation.payload)) == operation.payloadHash else {
          try store.set("publishBlocked", "An inventory cannot be built here: some records' content is no longer on this Mac.")
          throw CloudFailure.unavailable
        }
        if !batch.isEmpty && batchBytes + 1 + bytes.count > maximumPackBytes {
          let ref = try await persistObject(leaf(batch, expected: batchBytes), key: "inventory:\(staging):\(through.rawValue):\(domain):leaf:\(nodes.count)")
          nodes.append(.init(ref: ref, after: start, through: cursor)); start = cursor; batch = []; batchBytes = 2
        }
        guard 2 + bytes.count <= maximumPackBytes else { throw CloudFailure.unsupportedFormat }
        batchBytes += bytes.count + (batch.isEmpty ? 0 : 1)
        batch.append(operation); cursor = index
      }
    }
    if !batch.isEmpty {
      let ref = try await persistObject(leaf(batch, expected: batchBytes), key: "inventory:\(staging):\(through.rawValue):\(domain):leaf:\(nodes.count)")
      nodes.append(.init(ref: ref, after: start, through: cursor))
    }
    var level = 0
    while nodes.count > 16 {
      var parents: [StagedNode] = []
      for index in stride(from: 0, to: nodes.count, by: 16) {
        let children = Array(nodes[index..<min(index + 16, nodes.count)])
        let after = children[0].after, end = children[children.count - 1].through
        let summary = try store.snapshotSummary(staging, domain: domain, after: after, through: end)
        let nested = CloudSyncManifest(v: 1, throughSeq: through, createdAt: cut.at, sourceSnapshotId: cut.snapshotId,
          domains: [.init(domain: domain, records: summary.records, children: children.map(\.ref), digest: summary.digest)], pathMaps: [], sourceCoverage: [],
          counts: .init(domains: 1, records: summary.records, files: 0, bytes: summary.bytes, blocked: 0))
        let ref = try await persistObject(CloudSyncCanonical.encode(nested), key: "inventory:\(staging):\(through.rawValue):\(domain):node:\(level):\(parents.count)")
        parents.append(.init(ref: ref, after: after, through: end))
      }
      nodes = parents; level += 1
    }
    let summary = try store.snapshotSummary(staging, domain: domain)
    return .init(domain: domain, records: summary.records, children: nodes.map(\.ref), digest: summary.digest)
  }
  private func stageTree(_ ref: CloudBlobRef, preloaded: Data, domain: String, snapshotId: String, through: CloudSequence,
                         staging: String, visited: inout Set<String>, depth: Int = 0) async throws {
    guard depth < 64, visited.insert(ref.blobId).inserted else { throw CloudFailure.invalidRequest }
    let bytes = preloaded
    guard let raw = OrderedJSON.parse(bytes) else { throw CloudFailure.invalidRequest }
    if raw.array != nil {
      let operations = try CloudSyncPack.decode(bytes)
      guard operations.allSatisfy({ $0.domain == domain }) else { throw CloudFailure.checksumMismatch }
      for operation in operations {
        guard try store.rows("SELECT opId FROM snapshot_records WHERE snapshotId=? AND opId=?", [Data(staging.utf8), Data(operation.opId.utf8)]).isEmpty else { throw CloudFailure.idReused }
      }
      try store.retainSnapshot(staging, operations: operations)
      return
    }
    let manifest = try decodeManifest(bytes)
    guard manifest.throughSeq == through, manifest.sourceSnapshotId == snapshotId, manifest.domains.count == 1,
      manifest.domains[0].domain == domain, manifest.sourceCoverage.isEmpty, manifest.counts.blocked == 0,
      manifest.counts.domains == 1 else { throw CloudFailure.unsupportedFormat }
    let node = manifest.domains[0]
    guard (1...16).contains(node.children.count) else { throw CloudFailure.unsupportedFormat }
    let before = try store.rows("SELECT coalesce(max(rowid),0) FROM snapshot_records WHERE snapshotId=?", [Data(staging.utf8)])
    let start = Int64(String(decoding: before[0][0], as: UTF8.self)) ?? 0
    let childBytes = try await readObjects(node.children)
    for (child, plain) in zip(node.children, childBytes) { try await stageTree(child, preloaded: plain, domain: domain, snapshotId: snapshotId, through: through,
      staging: staging, visited: &visited, depth: depth + 1) }
    let summary = try store.snapshotSummary(staging, domain: domain, after: start)
    guard summary.records == node.records, summary.records == manifest.counts.records, summary.bytes == manifest.counts.bytes,
      summary.digest == node.digest else { throw CloudFailure.checksumMismatch }
  }
  private func decodeManifest(_ bytes: Data) throws -> CloudSyncManifest {
    let manifest = try CloudWire.decode(CloudSyncManifest.self, from: bytes,
      allowedKeys: ["v", "throughSeq", "createdAt", "sourceSnapshotId", "domains", "pathMaps", "sourceCoverage", "counts"], maximumBytes: CloudWire.maximumPlainChunkBytes)
    guard manifest.v == 1, manifest.pathMaps.isEmpty, manifest.counts.files == 0,
      manifest.counts.records >= 0, manifest.counts.bytes >= 0, manifest.counts.blocked >= 0,
      manifest.sourceCoverage.allSatisfy({ $0.items >= 0 && $0.bytes >= 0 }) else { throw CloudFailure.unsupportedFormat }
    return manifest
  }
  private func importCheckpoint(_ checkpoint: CloudCheckpoint) async throws -> [CloudImportReceipt] {
    if try store.checkpointApplied(id: checkpoint.checkpointId, seq: checkpoint.throughSeq, digest: checkpoint.inventoryDigest) { return [] }
    let identityKey = "checkpoint-identity:" + checkpoint.checkpointId
    if let old: CloudCheckpoint = try store.value(identityKey) {
      // verifiedBy may grow as other devices finish; all immutable checkpoint content must agree.
      guard old.root == checkpoint.root, old.secretsRoot == checkpoint.secretsRoot, old.throughSeq == checkpoint.throughSeq,
        old.inventoryDigest == checkpoint.inventoryDigest, old.counts == checkpoint.counts else { throw CloudFailure.idReused }
    } else { try store.set(identityKey, checkpoint) }
    let bytes = try await readObject(checkpoint.root)
    guard CloudSyncBytes.hash(bytes) == checkpoint.inventoryDigest else { throw CloudFailure.checksumMismatch }
    let manifest = try decodeManifest(bytes)
    // A Worker without the atomic zero-head guard records a raced first inventory at 0 while its
    // manifest names the reserved slot 1. Such an inventory covers no feed entry: import it at 0
    // and replay the whole feed after it, so neither racing device's data is skipped or rejected.
    let racedInitial = checkpoint.throughSeq == .zero && manifest.throughSeq == CloudSequence(1)
    guard manifest.throughSeq == checkpoint.throughSeq || racedInitial, manifest.counts == checkpoint.counts else { throw CloudFailure.unsupportedFormat }
    let staging = "import:" + checkpoint.checkpointId
    try store.transaction {
      for table in ["snapshot_records", "snapshot_entities", "snapshot_links"] {
        try store.execute("DELETE FROM " + table + " WHERE snapshotId=?", [Data(staging.utf8)])
      }
    }
    var visited: Set<String> = [checkpoint.root.blobId], records = 0
    var totalBytes: Int64 = 2
    guard Set(manifest.domains.map(\.domain)).count == manifest.domains.count else { throw CloudFailure.invalidRequest }
    // Fully validate the graph and stage all leaf rows before asking any domain writer to apply.
    for domain in manifest.domains {
      guard brainDomains.contains(domain.domain), domain.children.count <= 16 else { throw CloudFailure.unsupportedFormat }
      let childBytes = try await readObjects(domain.children)
      for (ref, plain) in zip(domain.children, childBytes) { try await stageTree(ref, preloaded: plain, domain: domain.domain, snapshotId: manifest.sourceSnapshotId,
        through: manifest.throughSeq, staging: staging, visited: &visited) }
      let summary = try store.snapshotSummary(staging, domain: domain.domain)
      guard summary.records == domain.records, summary.digest == domain.digest else { throw CloudFailure.checksumMismatch }
      if records > 0 && summary.records > 0 { totalBytes += 1 }
      records += summary.records; totalBytes += summary.bytes - 2
    }
    guard totalBytes == checkpoint.counts.bytes, manifest.domains.count == checkpoint.counts.domains, records == checkpoint.counts.records,
      checkpoint.counts.files == 0 else { throw CloudFailure.checksumMismatch }
    try store.set("pendingCheckpoint", checkpoint)
    // Round 6 S3: page by page. Each page is prepared (its files fetched once, within the staging bound and the
    // free-disk floor), applied and released before the next page is read; the journal survives interruption.
    // The whole inventory graph was validated above, before any page is applied.
    var planIndex = 0
    var receipts: [CloudImportReceipt] = []
    for domain in manifest.domains {
      guard let adapter = adapters[domain.domain] else { throw CloudFailure.unsupportedFormat }
      var cursor: Int64 = 0
      while true {
        let page = try store.snapshotRows(staging, domain: domain.domain, after: cursor)
        if page.isEmpty { break }
        let key = checkpoint.checkpointId + ":page:" + String(planIndex)
        planIndex += 1; cursor = page.last!.0
        let completedKey = "checkpoint-page-applied:" + key
        if let saved: CloudImportReceipt = try store.value(completedKey) { receipts.append(saved); continue }
        let operations = try page.map { try JSONDecoder().decode(CloudOperation.self, from: $0.1) }
        let origin = CloudImportOrigin(deviceId: "checkpoint", sequence: checkpoint.throughSeq)
        let journal: CloudSyncJournal
        if let row = try store.rows("SELECT bytes FROM prepare_journal WHERE segmentId=?", [Data(key.utf8)]).first {
          journal = try JSONDecoder().decode(CloudSyncJournal.self, from: row[0])
          guard Set(journal.prepared.flatMap(\.operations).map(\.opId)) == Set(operations.map(\.opId)), journal.digest == checkpoint.inventoryDigest else { throw CloudFailure.idReused }
        } else {
          // A page touching a parked record, or one an adapter or the identity check refuses, is applied
          // record by record (poison records are parked); the marker preparation says so durably.
          let parked = try await parkedIndex()
          // Own records whose files already left this Mac (the publisher's own inventory) are not handed back.
          let own = try operations.filter { try ownWithDroppedFile($0) }
          let ownIds = Set(own.map(\.opId))
          let forAdapter = operations.filter { !ownIds.contains($0.opId) }
          var prepared: CloudPreparedImport? = nil
          if !forAdapter.isEmpty, !forAdapter.contains(where: { parked.blocks($0) != nil }) {
            do {
              do { try store.checkIdentity(forAdapter, snapshot: staging) }
              catch let failure as CloudFailure where failure == .idReused || failure == .invalidRequest { throw CloudSyncIdentityRefused() }
              let files = try await incomingFiles(forAdapter)
              let plan = try await adapter.validateIncoming(forAdapter, files: files)
              guard plan.operations == forAdapter, plan.files == files else { throw CloudFailure.checksumMismatch }
              prepared = plan
            } catch let error where Self.isRecordRefusal(error) {}
          }
          journal = .init(id: key, seq: checkpoint.throughSeq, digest: checkpoint.inventoryDigest, origin: origin,
            prepared: [prepared ?? .init(preparationId: Self.individualPreparation, operations: forAdapter, files: [])] +
              (own.isEmpty ? [] : [.init(preparationId: Self.ownPreparation, operations: own, files: [])]), domains: [domain.domain])
          try store.stage(key, journal)
        }
        guard let plan = journal.prepared.first else { throw CloudFailure.unsupportedFormat }
        var pageReceipt: CloudImportReceipt? = nil, conflicts = Set<String>()
        if plan.preparationId != Self.individualPreparation {
          do {
            for file in plan.files { _ = try await sealedFile(file.reference, sourceId: file.sourceId) }
            let whole = try await adapter.applyPrepared(plan, origin: journal.origin)
            try fault(.duringApply)
            guard whole.preparationId == plan.preparationId, whole.results.map(\.entityId).sorted() == plan.operations.map(\.entityId).sorted() else { throw CloudFailure.unavailable }
            if whole.results.contains(where: { $0.status == .blocked }) || whole.counts.blocked > 0 { throw CloudSyncItemsBlocked(reason: "") }
            let verification = try await adapter.verify(whole)
            guard verification.verified, verification.counts == whole.counts, verification.counts.blocked == 0 else { throw CloudFailure.checksumMismatch }
            pageReceipt = whole
          } catch let error where Self.isRecordRefusal(error) {}
        }
        if pageReceipt == nil {
          let (applied, parkedConflicts) = try await applyIndividually(plan.operations, origin: journal.origin, journalPrefix: key)
          conflicts = parkedConflicts
          pageReceipt = .init(preparationId: Self.individualPreparation, inventoryRow: applied.first?.inventoryRow ?? "", results: applied.flatMap(\.results),
            counts: .init(domains: 1, records: applied.count, files: 0, bytes: 0, blocked: plan.operations.count - applied.count))
        }
        guard let receipt = pageReceipt else { throw CloudFailure.unavailable }
        let pageOperations = plan.operations + (journal.prepared.first(where: { $0.preparationId == Self.ownPreparation })?.operations ?? [])
        try store.transaction {
          try store.remember(pageOperations.filter { !conflicts.contains($0.opId) })
          for operation in pageOperations where !conflicts.contains(operation.opId) {
            try store.execute("INSERT OR IGNORE INTO verified_ops(opId) VALUES (?)", [Data(operation.opId.utf8)])
            try store.execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(operation.opId.utf8)])
            store.forgetMeasured()
            // From an inventory: in Cloud as of its covered sequence; the original commit time is not carried.
            try store.recordReceipt(operation.opId, seq: checkpoint.throughSeq, committedAt: nil)
          }
          try store.set(completedKey, receipt)
        }
        try releaseAfterApply()
        receipts.append(receipt)
      }
    }
    let verified = try await transport.verifyCheckpoint(id: checkpoint.checkpointId, inventoryDigest: checkpoint.inventoryDigest, counts: checkpoint.counts)
    guard verified.contains(deviceId) else { throw CloudFailure.checksumMismatch }
    try store.transaction {
      try store.execute("INSERT OR IGNORE INTO checkpoint_applied(checkpointId,seq,digest) VALUES (?,?,?)", [Data(checkpoint.checkpointId.utf8), Data(checkpoint.throughSeq.rawValue.utf8), Data(checkpoint.inventoryDigest.utf8)])
      let previous: CloudSequence = try store.value("brainSeq") ?? .zero
      try store.set("brainSeq", max(previous, checkpoint.throughSeq))
      for index in 0..<planIndex {
        try store.execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data((checkpoint.checkpointId + ":page:" + String(index)).utf8)])
      }
      try store.set("checkpointId", checkpoint.checkpointId)
      try store.set("inventoryVerified", true)
      // The inventory's maker: the first device in verifiedBy (the service records its creator first).
      if let maker = checkpoint.verifiedBy.first { try store.set("inventoryMaker", maker) }
      let knownHead: CloudSequence = try store.value("headSeq") ?? .zero
      try store.set("headSeq", max(knownHead, checkpoint.throughSeq))
      for source in manifest.sourceCoverage {
        let old: CloudCoverage? = try store.value("coverage:" + source.sourceId)
        try setPublishedCoverage(CloudCoverage(sourceId: source.sourceId, inventoryRow: old?.inventoryRow ?? "",
          complete: source.complete, items: source.items, bytes: source.bytes, blockedReasons: source.blockedReasons, exclusions: source.exclusions ?? []))
      }
      try store.execute("DELETE FROM metadata WHERE key=?", [Data("pendingCheckpoint".utf8)])
    }
    // The imported inventory's staging rows held downloaded content until it was applied; now they go.
    try store.dropStaging(staging)
    try await refreshKnownCoverage()
    return receipts
  }
  /// A owns lifecycle/watcher wiring. No polling; hello and changed trigger durable-cursor catch-up.
  /// Network returned or the Mac woke (round 5 S4): catch up, and restart the event stream if it had ended.
  private func wakeFromNetwork() {
    guard automatic else { return }
    projectHeadsReadPending = true
    pullRequested = true; sendRequested = true
    if pump == nil { startEvents() }
    scheduleSend()
  }
  public func startEvents() {
    let starting = !automatic
    automatic = true
    // MAC-NEXT-5: at launch what is queued goes by itself, whether or not the event stream ever says "hello".
    if starting { pullRequested = true; sendRequested = true; scheduleSend() }
    guard pump == nil else { return }
    pump = Task {
      if let wake = transport as? any CloudSyncWakePort { await wake.onWake { [weak self] in await self?.wakeFromNetwork() } }
      do {
        for try await event in await transport.events() {
          if Task.isCancelled { break }
          if event.type == "gate" { try await setPaused(true); break }
          eventsRetryStreak = 0
          if ["hello", "changed"].contains(event.type) {
            projectHeadsReadPending = true
            pullRequested = true; sendRequested = true; incomingTurnNeeded = true; scheduleSend()
          }
        }
      } catch {
        // A: an event stream that failed is blocked only with a timer that reconnects it.
        try? store.set("blocked", true)
        pump = nil
        reconnectEvents()
        return
      }
      pump = nil
    }
  }
  /// A failed event stream reconnects after 2 s doubling to 60 s (reset by the next event), and catches up then.
  private var eventsRetryStreak = 0
  private var reconnectTask: Task<Void, Never>?
  private func reconnectEvents() {
    guard automatic, reconnectTask == nil else { return }
    let delay = min(60_000, Int64(2_000) << Int64(min(eventsRetryStreak, 5)))
    eventsRetryStreak += 1
    reconnectTask = Task {
      do { try await transport.backoff(milliseconds: delay) } catch { reconnectTask = nil; return }
      reconnectTask = nil
      guard automatic, pump == nil else { return }
      pullRequested = true; sendRequested = true
      startEvents()
      scheduleSend()
    }
  }
  public func stop() async {
    for id in Array(firstReads.waits.keys) { endFirstRead(id, CancellationError()) }
    placementReaders.removeAll()
    automatic = false; reconnectTask?.cancel(); reconnectTask = nil
    wakeTask?.cancel(); wakeTask = nil; retryTask?.cancel(); retryTask = nil; sendTask?.cancel(); sendTask = nil; pump?.cancel(); pump = nil
    coverageLook?.task.cancel(); coverageLook?.slow?.cancel()
    await transport.stop()
  }
}
