import Foundation
import WebKit
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Production adapters retain the graph handed through the enabled-service door. Missing owner
/// capabilities fail explicitly; there is no second browser, secrets graph, publisher or catalog.
@MainActor
enum NativeArrivalB7Browser {
  static func make(_ context: NativeArrivalWaveContext, browser: NativeCompositionBrowser,
    passwords: NativeCloudBrowserPasswordsOwners,
    authority: BackendArrivalW5Browser.Authority) async throws -> BackendArrivalW5Browser.Owners {
    try await authority.check()
    guard authority.lifetime === context.shared.lifetime,
      context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      browser.dataRoot == context.dataRoot.standardizedFileURL,
      passwords.store.sourceId == BackendCloudBrowserPasswordsDomain.source,
      browser.started, let logins = browser.passwords else { throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable }
    let secrets = try await NativeArrivalB3Secrets.access(context)
    let accountOwners = try await NativeArrivalB1Files.accountOwners(context)
    let originalContent = try await context.shared.engine.arrivalContent()
    let bookmarks = NativeBrowserBookmarksStore.shared
    try bookmarks.arrivalB7RequireFile(browser.dataRoot.appendingPathComponent("browser-bookmarks.json"))
    let work = NativeArrivalB7OwnerWork()
    let sites = NativeArrivalG83SiteOwner(authority: authority, ports: .init(
      bind: { try await browser.dataBridge.arrivalBindSiteOwners(context, browser: browser, authority: authority) },
      unbind: { await browser.dataBridge.arrivalUnbindSiteOwners(lifetime: authority.lifetime) },
      capture: { try await browser.dataBridge.arrivalB7CaptureSiteValues(profileID: $0, lifetime: authority.lifetime) },
      place: { try await browser.dataBridge.arrivalB7PlaceSiteValues($0, lifetime: authority.lifetime) },
      verify: { try await browser.dataBridge.arrivalB7VerifySiteValues($0, lifetime: authority.lifetime) }))
    let session = NativeArrivalB7BrowserSession(context: context, browser: browser, bookmarks: bookmarks,
      authority: authority, work: work, passwords: passwords.store, originals: originalContent, sites: sites)
    let taskHistory = try await NativeArrivalB9Keepers.history(context, authority: authority)
    let backgroundHistory = try await NativeArrivalB8Background.history(context, authority: authority)
    let scrapeHistory = try await browser.scrapingStore.arrivalHistory(content: originalContent, lifetime: authority.lifetime)
    let historyOwners = [taskHistory, backgroundHistory, scrapeHistory]
    let slices = try BackendArrivalB7HistorySlices(owners: historyOwners)
    let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition = { entry in
      try await authority.check()
      if entry.kind == BackendArrivalBrowser.kind {
        _ = try BackendArrivalBrowser.record(entry)
        return .required // W8 has no released per-record browser mark or browser switch.
      }
      if entry.kind == BackendArrivalHistory.kind { return .required }
      return try await NativeArrivalB9Keepers.recordDisposition(entry, owners: accountOwners,
        lifetime: authority.lifetime)
    }
    let locked = BackendArrivalBrowserPasswords.LockedState(ports: .init(
      authorize: { try await authority.check() }, requireProfile: { try await browser.profiles.requireProfile($0) },
      capture: { profile in try await session.lockedCapture(profile) },
      place: { entry in try await session.lockedPlace(entry) },
      verify: { entry in try await session.lockedVerify(entry) }))
    return .init(browser: .init(inventory: { try await session.inventory() },
      authorize: { try await authority.check() }, localProfiles: {
        try await browser.profiles.arrivalB7Profiles().profiles.map(\.id)
      }, requireProfile: { try await browser.profiles.requireProfile($0) }, disposition: disposition,
      isPublished: { _ in throw BackendArrivalB7Failure.unavailable("verifiedCatalog.beforeAttachment") },
      readContent: { entry, offset, maximum in try await session.read(entry, offset: offset, maximum: maximum) },
      mergeRetaining: { try await session.merge($0) }, verify: { try await session.verify($0.entry) },
      removal: { _ in throw BackendArrivalB7Failure.unavailable("browser.actualKeeperRemovalTransaction") }, locked: locked),
      passwords: .init(store: passwords.store, inventory: {
        try await work.perform {
          try await authority.check()
          let entries = try await NativeArrivalG83Inventory.collect(
            try await logins.arrivalOriginalEntries(lifetime: authority.lifetime), check: { try await authority.check() })
          guard try await passwords.store.captureRemovals().isEmpty else {
            // G25 currently streams live originals. A durable pending removal must not
            // disappear from an allegedly complete password cut before W8 publishes it.
            throw BackendArrivalB7Failure.unavailable("browserPassword.originalArrivalRemovalInventory")
          }
          try await NativeArrivalG83Passwords.retain(entries, keeper: passwords.store, authority: authority)
          return .init(entries: entries, complete: true)
        }
      }, authorize: { try await authority.check() }, disposition: { id in
        try await NativeArrivalG83Passwords.disposition(id, keeper: passwords.store, authority: authority,
          enabled: NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot))
      }, isPublished: { _ in throw BackendArrivalB7Failure.unavailable("verifiedCatalog.beforeAttachment") },
      retainConflict: { entry in
        try await NativeArrivalG83Passwords.retain([entry], keeper: passwords.store, authority: authority)
        try await logins.arrivalB7Remember(entry)
      }, removal: { entry in try await session.removePassword(entry, keeper: passwords.store) },
      rememberOriginal: { entry in
        try await NativeArrivalG83Passwords.retain([entry], keeper: passwords.store, authority: authority)
        try await logins.arrivalB7Adopt(entry)
      }, verifyOriginal: { try await logins.arrivalB7VerifyOriginal($0) }, entryDisposition: { entry in
        _ = try BackendArrivalBrowserPasswords.record(entry)
        return try await NativeArrivalG83Passwords.disposition(entry.recordId, keeper: passwords.store,
          authority: authority, enabled: NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot))
      }),
      history: .init(inventory: { try await work.perform { try await slices.inventory() } }, authorize: { try await authority.check() },
        disposition: disposition, isPublished: { _ in throw BackendArrivalB7Failure.unavailable("verifiedCatalog.beforeAttachment") },
        filesVerified: { row in try await work.perform { try await slices.filesVerified(row) } },
        mergeRetaining: { value in try await work.perform { try await slices.mergeRetaining(value) } },
        verify: { value in try await work.perform { try await slices.verify(value) } },
        removal: { entry in try await work.perform { try await slices.removal(entry) } }),
      content: .init(stage: { entry, authority in try await session.stage(entry, authority: authority) },
        write: { entry, offset, data, authority in try await session.write(entry, offset: offset, data: data, authority: authority) },
        finish: { entry, authority in try await session.finish(entry, authority: authority) },
        abandon: { try await session.abandon($0) }),
      manual: .init(owners: { [passwords] in [passwords.store.sourceId: passwords.store] },
        contents: { throw BackendArrivalB7Failure.unavailable("browser.manualCurrentRowsAndVersions") },
        open: { _, _ in throw BackendArrivalB7Failure.unavailable("browser.manualPinnedVersionReader") },
        useVersion: { _, _ in throw BackendArrivalB7Failure.unavailable("browser.manualKeeperUseVersion") }),
      tools: .init(scope: { call, requested in try await session.scope(call, requested: requested) },
        currentCounts: { call, requested in try await session.counts(call, requested: requested, history: historyOwners) }),
      start: {
        try await authority.check()
        try await secrets.admitBrowser(passwords.store, lifetime: authority.lifetime)
        try await session.start(secrets: secrets)
        try await authority.check()
      }, changes: { try await session.changes(slices: slices) },
      changed: { await context.shared.engine.sourceChanged($0) },
      event: { _ in
        try await authority.check()
        for kind in BackendArrivalW5Browser.kinds { await context.shared.engine.sourceChanged(kind) }
      }, catalog: { index, result in try await session.catalog(index, result: result) },
      failure: { await session.failure($0) }, stop: { await session.stop() })
  }
}

@MainActor
private final class NativeArrivalB7BrowserSession {
  private let context: NativeArrivalWaveContext
  private let browser: NativeCompositionBrowser
  private let bookmarks: NativeBrowserBookmarksStore
  private let authority: BackendArrivalW5Browser.Authority
  private let passwords: BackendProjectSecretFilesSavedDeleteOwner
  private let originals: BackendArrivalOriginalContent
  private let sites: NativeArrivalG83SiteOwner
  private let work: NativeArrivalB7OwnerWork
  private var observations: [Task<Void, Never>] = []
  private let pending = NativeArrivalW5BrowserPendingKinds()
  private var streaming = false
  private var ownerBinding: BackendBrowserArrivalBinding?
  private var received: [String: NativeArrivalBrowserReceivedContent] = [:]
  private struct VerifiedRemoval {
    let entry: ArrivalEntry
    let index: ArrivalVerifiedIndex
  }
  private var removals: [String: VerifiedRemoval] = [:]
  private var stopped = false

  init(context: NativeArrivalWaveContext, browser: NativeCompositionBrowser, bookmarks: NativeBrowserBookmarksStore,
    authority: BackendArrivalW5Browser.Authority, work: NativeArrivalB7OwnerWork,
    passwords: BackendProjectSecretFilesSavedDeleteOwner, originals: BackendArrivalOriginalContent,
    sites: NativeArrivalG83SiteOwner) {
    self.context = context
    self.browser = browser
    self.bookmarks = bookmarks
    self.authority = authority
    self.work = work
    self.passwords = passwords
    self.originals = originals
    self.sites = sites
  }
  private func check() async throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    try await authority.check()
    guard !stopped else { throw CancellationError() }
  }
  func start(secrets: BackendArrivalB3SecretAccess) async throws {
    try await check()
    let root = context.dataRoot
    let requireWriter = browser.dependencies.requireWriter
    let finalCheck: @Sendable ([ArrivalEntry]) throws -> Void = { entries in
      try requireWriter()
      for entry in entries where entry.kind == BackendArrivalBrowserPasswords.kind {
        guard try NativeArrivalB1Files.currentChoices(root).isOn(.secrets) else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
      }
    }
    let binding = try BackendBrowserArrivalBinding(subject: context.shared.subject,
      deviceID: context.shared.device.deviceId, keyEpoch: context.shared.capabilities.unlock.epoch,
      lifetime: authority.lifetime, authority: authority, finalCheck: finalCheck)
    try browser.arrivalInstallProfileSupplier(subject: context.shared.subject, authority: authority,
      policy: { _, expected in try finalCheck(expected.map { [$0] } ?? []) })
    ownerBinding = binding
    try await browser.profiles.arrivalBindOriginalOwner(binding)
    guard let logins = browser.passwords else { throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable }
    try await logins.arrivalBindOriginalOwner(binding, keeper: passwords)
    let cipher = try await logins.arrivalOriginalsCipher(lifetime: authority.lifetime)
    try await browser.profiles.arrivalBindCookieOriginals(cipher: cipher, lifetime: authority.lifetime)
    guard let downloads = browser.arrivalB7Downloads else { throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable }
    let files = try await NativeArrivalB1Files.fileAuthority(context)
    try await downloads.arrivalAttach(.init(subject: context.shared.subject, deviceID: context.shared.device.deviceId,
      keyEpoch: context.shared.capabilities.unlock.epoch,
      roots: [browser.downloadsDirectory, browser.screenshotDirectory], authority: authority, files: files,
      content: originals, withOwnerMutation: { expected, mutation in
        try binding.withMutation(entries: expected.map { [$0] } ?? [], operation: mutation)
      }, check: { try binding.check(entries: $0.map { [$0] } ?? []) }))
    try await sites.start()
    try await browser.tabs.arrivalB7AttachTabs(subject: context.shared.subject, deviceID: context.shared.device.deviceId,
      epoch: context.shared.capabilities.unlock.epoch,
      file: context.shared.directory.appendingPathComponent("browser-tab-recovery.json"), authority: authority,
      seal: { try await secrets.seal($0) }, open: { try await secrets.open($0) })
  }
  func inventory() async throws -> BackendArrivalBrowser.Inventory {
    try await work.perform { [self] in try await self.inventoryCut() }
  }
  private func inventoryCut() async throws -> BackendArrivalBrowser.Inventory {
    try await check()
    return try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
      let profiles = try await browser.profiles.arrivalB7Profiles().profiles.map(\.id)
      for profile in profiles { _ = try await cookieCapture(profile) }
      let ownerEntries = try await NativeArrivalG83Inventory.collect(
        try await browser.profiles.arrivalOriginalEntries(lifetime: authority.lifetime), check: { try await self.check() })
      let bookmarkEntries = try bookmarks.arrivalB7Capture(deviceID: context.shared.device.deviceId,
        keyEpoch: context.shared.capabilities.unlock.epoch, subject: context.shared.subject)
      let tabEntries = try await browser.tabs.arrivalB7CaptureTabs(authority: authority)
      var siteEntries: [ArrivalEntry] = []
      for profile in profiles {
        try await check()
        // The logical supplier must propagate its per-site not-carried facts. An unsupported
        // value never turns into a complete zero or a site-name placeholder here.
        siteEntries += try await sites.capture(profile)
      }
      guard let downloads = browser.arrivalB7Downloads else {
        throw BackendArrivalB7Failure.unavailable("browser.actualDownloadOwner")
      }
      let files = try await NativeArrivalG83Inventory.collect(
        try await BackendArrivalBrowserDownloadOriginals.entries(owner: downloads, content: originals,
          lifetime: authority.lifetime), check: { try await self.check() })
      let current = try await browser.profiles.arrivalB7Profiles().profiles.map(\.id)
      try await check()
      return try NativeArrivalG83Inventory.browser(profiles: profiles, current: current, cuts: [
        .init(types: [.profile, .history, .cookie], entries: ownerEntries),
        .init(types: [.bookmark], entries: bookmarkEntries), .init(types: [.tab], entries: tabEntries),
        .init(types: [.siteData], entries: siteEntries), .init(types: [.download, .screenshot], entries: files)
      ])
    }
  }
  func merge(_ value: BackendArrivalBrowser.Restoration) async throws -> ArrivalPlacementReceipt {
    try await work.perform { [self] in try await self.mergeCut(value) }
  }
  private func mergeCut(_ value: BackendArrivalBrowser.Restoration) async throws -> ArrivalPlacementReceipt {
    try await check()
    return try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
      // Site import acquires the same transaction in g25; nesting it would deadlock.
      if value.record.recordType == .siteData {
        return try await sites.place(value.entry)
      }
      if value.record.recordType == .profile,
        try await !browser.profiles.arrivalB7Profiles().profiles.contains(where: { $0.id == value.record.profileId }) {
        return try await browser.arrivalMergeProfile(value)
      }
      return try await browser.arrivalWithProfileTransaction(profileID: value.record.profileId,
        lifetime: authority.lifetime) { [self] in
        try browser.arrivalB7RequireDispositionLease()
        switch value.record.recordType {
        case .profile: return try await browser.arrivalMergeProfile(value)
        case .history: return try await browser.profiles.arrivalB7Merge(value)
        case .bookmark:
          try await browser.profiles.requireProfile(value.record.profileId)
          return try bookmarks.arrivalB7Merge(value.entry)
        case .siteData: return try await sites.place(value.entry)
        case .cookie: return try await NativeArrivalBrowserCookies.place(value.entry, browser: browser, authority: authority)
        case .tab: return try await browser.tabs.arrivalB7MergeTab(value.entry, authority: authority)
        case .download, .screenshot:
          guard let downloads = browser.arrivalB7Downloads else {
            throw BackendArrivalB7Failure.unavailable("browser.actualDownloadOwner")
          }
          if value.record.file == nil {
            return try await downloads.arrivalMergeMetadata(value.entry, context: browser.dependencies.uiContext)
          }
          guard let handoff = received[key(value.entry)], handoff.entry == value.entry else {
            throw BackendArrivalW5Browser.Failure.incompleteContent
          }
          let original = try await handoff.accepted()
          let destination = try await downloads.arrivalReceivedDestination(value.entry)
          let receipt = try await downloads.arrivalPlaceReceived(entry: value.entry, original: original,
            destination: destination, stage: handoff.stage, stageId: handoff.stageID,
            context: browser.dependencies.uiContext)
          received[key(value.entry)] = nil
          return receipt
        }
      }
    }
  }
  func verify(_ entry: ArrivalEntry) async throws -> Bool {
    try await work.perform { [self] in try await self.verifyCut(entry) }
  }
  private func verifyCut(_ entry: ArrivalEntry) async throws -> Bool {
    try await check()
    let record = try BackendArrivalBrowser.record(entry)
    switch record.recordType {
    case .profile, .history: return try await browser.profiles.arrivalB7Verify(entry)
    case .bookmark: return try bookmarks.arrivalB7Verify(entry)
    case .siteData: return try await sites.verify(entry)
    case .tab: return try await browser.tabs.arrivalB7VerifyTab(entry, authority: authority)
    case .download, .screenshot:
      guard let downloads = browser.arrivalB7Downloads else { throw BackendArrivalB7Failure.unavailable("browser.actualDownloadOwner") }
      return try await downloads.arrivalVerify(entry)
    case .cookie: return try await cookieVerify(entry)
    }
  }
  func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) async throws -> Data {
    try await work.perform { [self] in try await self.readCut(entry, offset: offset, maximum: maximum) }
  }
  private func readCut(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) async throws -> Data {
    try await check()
    let record = try BackendArrivalBrowser.record(entry)
    switch record.recordType {
    case .download, .screenshot:
      guard let downloads = browser.arrivalB7Downloads else {
        throw BackendArrivalB7Failure.unavailable("browser.actualDownloadOwner")
      }
      // g67's source pins via G27 before inventory and reads only G05's locked copy.
      // Never fall back to a live landed file or to the receiver's mutable staging bytes.
      return try await downloads.arrivalRead(entry, offset: offset, maximum: maximum)
    case .siteData:
      return try await NativeArrivalWebKitTransaction.read(entry, offset: offset, maximum: maximum,
        bridge: browser.dataBridge, lifetime: authority.lifetime)
    case .profile, .history, .bookmark, .tab, .cookie:
      throw BackendArrivalB7Failure.invalidContent
    }
  }
  func stage(_ entry: ArrivalEntry, authority incoming: BackendArrivalW5Browser.Authority) async throws {
    try await work.perform { @MainActor [self] in
      try await check()
      guard incoming === authority else { throw CancellationError() }
      _ = try BackendArrivalBrowser.record(entry)
      guard entry.path != nil, received[key(entry)] == nil else { throw BackendArrivalW5Browser.Failure.busy }
      let common = try await context.shared.engine.arrivalReceiveStage()
      received[key(entry)] = try await NativeArrivalBrowserReceivedContent.begin(entry, stage: common, authority: incoming)
    }
  }
  func write(_ entry: ArrivalEntry, offset: ArrivalCounter, data: Data,
    authority incoming: BackendArrivalW5Browser.Authority) async throws {
    try await work.perform { @MainActor [self] in
      try await check()
      guard incoming === authority, let handoff = received[key(entry)], handoff.entry == entry else { throw CancellationError() }
      try await handoff.write(offset: offset, bytes: data)
    }
  }
  func finish(_ entry: ArrivalEntry, authority incoming: BackendArrivalW5Browser.Authority) async throws {
    try await work.perform { @MainActor [self] in
      try await check()
      guard incoming === authority, let handoff = received[key(entry)], handoff.entry == entry else { throw CancellationError() }
      try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
        let original = try await handoff.accepted()
        _ = try await originals.retain(entry: entry, read: { offset, maximum in
          try await handoff.stage.read(stageId: handoff.stageID, offset: offset, maximumBytes: maximum)
        })
        try await handoff.requireOriginal(original)
      }
    }
  }
  func abandon(_ entry: ArrivalEntry) async throws {
    // G06/G05 retain accepted ranges for restart and the keeper. Drop only this handoff.
    // Abandoning the shared stage here could erase a pin held by another original owner.
    received[key(entry)] = nil
  }

  func lockedCapture(_ profile: String) async throws -> [ArrivalEntry] {
    try await cookieCapture(profile) + sites.capture(profile)
  }
  func lockedPlace(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    let record = try BackendArrivalBrowser.record(entry)
    if record.recordType == .cookie {
      return try await browser.arrivalWithProfileTransaction(profileID: record.profileId, lifetime: authority.lifetime) {
        try await NativeArrivalBrowserCookies.place(entry, browser: self.browser, authority: self.authority)
      }
    }
    return try await sites.place(entry)
  }
  func lockedVerify(_ entry: ArrivalEntry) async throws -> Bool {
    if try BackendArrivalBrowser.record(entry).recordType == .cookie { return try await cookieVerify(entry) }
    return try await sites.verify(entry)
  }
  private func cookieCapture(_ profile: String) async throws -> [ArrivalEntry] {
    try await browser.arrivalWithProfileTransaction(profileID: profile, lifetime: authority.lifetime) {
      try await NativeArrivalBrowserCookies.capture(profile, browser: self.browser, authority: self.authority)
    }
  }
  private func cookieVerify(_ entry: ArrivalEntry) async throws -> Bool {
    let record = try BackendArrivalBrowser.record(entry)
    return try await browser.arrivalWithProfileTransaction(profileID: record.profileId, lifetime: authority.lifetime) {
      try await NativeArrivalBrowserCookies.verify(entry, browser: self.browser, authority: self.authority)
    }
  }
  func removePassword(_ entry: ArrivalEntry, keeper: BackendProjectSecretFilesSavedDeleteOwner) async throws -> Void {
    try await work.perform { [self] in try await self.removePasswordCut(entry, keeper: keeper) }
  }
  private func removePasswordCut(_ entry: ArrivalEntry, keeper: BackendProjectSecretFilesSavedDeleteOwner) async throws {
    try await check()
    _ = try BackendArrivalBrowserPasswords.record(entry)
    guard keeper === passwords, let verified = removals[key(entry)], verified.entry == entry,
      let logins = browser.passwords else {
      throw BackendArrivalB7Failure.unavailable("browserPassword.verifiedKeeperRemovalTransaction")
    }
    // g26 resolves the authentic predecessor and calls the SAME B3 keeper's removeVerified.
    // Passing the tombstone as the saved original would fail S14's parent proof.
    try await logins.arrivalRemoveVerifiedPassword(entry, index: verified.index, lifetime: authority.lifetime)
    try await check()
  }
  func scope(_ call: BackendMCPCallContext, requested: BackendArrivalW5Browser.ToolScope) async throws
    -> BackendArrivalW5Browser.ToolScope {
    try await check()
    let args: NativeRPCValue = .object([.init("kind", .string(requested.kind)),
      .init("project", requested.projectId.map(NativeRPCValue.string) ?? .null),
      .init("profile", requested.profileId.map(NativeRPCValue.string) ?? .null)])
    let grant = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: args)
    guard grant.subject == context.shared.subject, !grant.revision.isEmpty else { throw CancellationError() }
    if let projects = grant.projects {
      guard let project = requested.projectId, projects.contains(project) else { throw ArrivalFailure.unavailable }
    }
    // ToolPorts.scope is shared by status AND retry, while Owners.changed carries only a
    // kind. Until that caller preserves G69's original scope, admitting a restricted call
    // here would turn its retry into a whole-account source read. Refuse before owner IO.
    try grant.requireUnrestricted()
    if let profile = requested.profileId {
      try await browser.dependencies.authorizeProfiles(grant.rpc,
        .init(domain: "profiles", action: "list", tier: .read, profileID: profile))
    } else if grant.projects != nil { throw ArrivalFailure.unavailable }
    try await check()
    return requested
  }
  func counts(_ call: BackendMCPCallContext, requested: BackendArrivalW5Browser.ToolScope,
    history: [BackendArrivalB7HistoryOwner]) async throws -> BackendArrivalW5Browser.Counts {
    _ = try await scope(call, requested: requested)
    let args: NativeRPCValue = .object([.init("kind", .string(requested.kind)),
      .init("project", requested.projectId.map(NativeRPCValue.string) ?? .null),
      .init("profile", requested.profileId.map(NativeRPCValue.string) ?? .null)])
    let grant = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: args)
    guard grant.subject == context.shared.subject else { throw CancellationError() }
    // G70 builds owner-partitioned queries BEFORE an inventory is read. Browser/profile
    // owners have no corresponding scoped query yet, so refuse before touching them.
    guard requested.kind == BackendArrivalHistory.kind, requested.profileId == nil else {
      throw BackendArrivalB7Failure.unavailable("browser.currentGrantScopedCompleteCounts")
    }
    let result = try await NativeArrivalG83Inventory.historyCounts(history, scope: grant,
      projectID: requested.projectId)
    let current = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: args)
    try grant.requireSame(current)
    try await check()
    return try grant.withCurrentGrant { result }
  }
  func changes(slices: BackendArrivalB7HistorySlices) async throws -> AsyncThrowingStream<String, Error> {
    try await check()
    guard observations.isEmpty, !streaming else { throw BackendArrivalW5Browser.Failure.busy }
    streaming = true
    let bookmarkStream = bookmarks.arrivalB7Changes()
    let browserStream = browser.arrivalB7Changes()
    let profileStream = await browser.profiles.arrivalB7Changes()
    observations.append(Task { [weak self] in
      for await _ in profileStream {
        guard !Task.isCancelled, let self, !self.stopped else { return }
        do { try await self.pending.send("browser") }
        catch { await self.observationFailed()
        return }
      }
    })
    observations.append(Task { [weak self] in
      for await kind in browserStream {
        guard !Task.isCancelled, let self, !self.stopped else { return }
        do { try await self.pending.send(kind) }
        catch { await self.observationFailed()
        return }
      }
    })
    observations.append(Task { [weak self] in
      for await _ in bookmarkStream {
        guard !Task.isCancelled, let self, !self.stopped else { return }
        do { try await self.pending.send("browser") }
        catch { await self.observationFailed()
        return }
      }
    })
    do {
      for open in slices.changeSources() {
        let source = try await open()
        observations.append(Task { [weak self] in
        do {
          for try await kind in source {
            try Task.checkCancellation()
            guard let self, !self.stopped else { return }
            guard kind == "app-history" else { throw BackendArrivalW5Browser.Failure.invalidEntry }
            try await self.pending.send(kind)
          }
          await self?.observationFailed()
        } catch is CancellationError { }
        catch { await self?.observationFailed() }
        })
        try await check()
      }
      try await check()
    } catch { await stop()
    throw error }
    return AsyncThrowingStream(unfolding: { [pending] in try await pending.next() })
  }
  func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws -> Void {
    try await work.perform { [self] in try await self.catalogCut(index, result: result) }
  }
  private func catalogCut(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try await check()
    guard index.isForAccount(context.shared.subject), index.scanComplete else { throw ArrivalReceiveFailure.invalidIndex }
    var captured: [String: VerifiedRemoval] = [:]
    for entry in index.entries where BackendArrivalW5Browser.kinds.contains(entry.kind) && entry.removed != nil {
      guard let publication = index.publication, publication.generation == index.generation,
        let at = publication.committedAt, at >= 0, let signed = publication.deleteIntent else {
        throw BackendArrivalB7Failure.unavailable("browser.authenticatedRemovalPublication")
      }
      let intent = try BackendArrivalW8Delete.intent(entry)
      guard signed.scope == intent.scope.rawValue, signed.by == intent.by.rawValue,
        signed.mac == intent.mac, signed.at == intent.at, signed.group == intent.group,
        signed.session == intent.session, signed.agent == intent.agent,
        signed.removals.contains(where: { $0.kind == entry.kind && $0.projectId == entry.projectId && $0.items.value > 0 }) else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      captured[key(entry)] = .init(entry: entry, index: index)
    }
    try await check()
    // This is only the verified removal capability, not another catalog/store/publisher. W8 owns
    // retained generations, full intent validation and the global person-only removal door.
    try await browser.profiles.arrivalB7Accept(index, subject: context.shared.subject)
    try bookmarks.arrivalB7Accept(index, subject: context.shared.subject)
    if let logins = browser.passwords {
      try await NativeArrivalG83Passwords.accept(try await logins.arrivalB7Originals(), index: index,
        subject: context.shared.subject, keeper: passwords, authority: authority)
      try await logins.arrivalB7Accept(index, subject: context.shared.subject)
    }
    if let downloads = browser.arrivalB7Downloads { try await downloads.arrivalAccept(index, subject: context.shared.subject) }
    removals = removals.filter { index.projectId != nil && $0.value.entry.projectId != index.projectId }
    removals.merge(captured) { _, new in new }
    _ = result
  }
  func observationFailed() async {
    await pending.fail()
  }
  func failure(_ failure: BackendArrivalW5Browser.Failure) async {
    if failure == .cleanup { browser.arrivalB7ReportFailure() }
    await pending.fail()
  }
  func stop() async {
    guard !stopped else { return }
    stopped = true
    authority.invalidate()
    await sites.stop()
    do { try await browser.arrivalProfileGate.detach(authority: authority) }
    catch { browser.arrivalB7ReportFailure() }
    await work.stop()
    if let binding = ownerBinding {
      await browser.profiles.arrivalUnbindOriginalOwner(binding: binding)
      await browser.passwords?.arrivalUnbindOriginalOwner(binding: binding)
      ownerBinding = nil
    }
    received.removeAll()
    await browser.tabs.arrivalB7DetachTabs(authority: authority)
    await pending.stop()
    let running = observations
    observations = []
    for task in running { task.cancel() }
    for task in running { await task.value }
    if let downloads = browser.arrivalB7Downloads { await downloads.arrivalDetach(authority) }
    removals.removeAll()
  }
  private func key(_ entry: ArrivalEntry) -> String { entry.recordId + ":" + entry.versionId }
}

/// Tracks only this attachment's accepted owner work. It holds no lock across await and never
/// drains a session, the browser process, the common publisher, or another account's tasks.
actor NativeArrivalB7OwnerWork {
  private var active = 0
  private var stopped = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func perform<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
    guard !stopped else { throw CancellationError() }
    active += 1
    do {
      try Task.checkCancellation()
      let value = try await operation()
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      leave()
      return value
    } catch {
      leave()
      throw error
    }
  }
  private func leave() {
    active -= 1
    if active == 0 {
      let pending = waiters
      waiters = []
      for waiter in pending { waiter.resume() }
    }
  }
  func stop() async {
    stopped = true
    guard active > 0 else { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

/// Assembly validation over actual completed owner cuts. It does not scan paths, mint originals,
/// choose a winner or store history. A supplier returning normally is its complete-cut contract.
enum NativeArrivalG83Inventory {
  struct Cut: Sendable {
    let types: Set<BackendArrivalBrowser.RecordType>
    let entries: [ArrivalEntry]
  }

  static func collect(_ stream: AsyncThrowingStream<ArrivalEntry, Error>,
    check: @Sendable () async throws -> Void) async throws -> [ArrivalEntry] {
    try await check()
    var entries: [ArrivalEntry] = []
    for try await entry in stream {
      try Task.checkCancellation()
      try await check()
      entries.append(entry)
    }
    try await check()
    return entries
  }

  static func browser(profiles: [String], current: [String], cuts: [Cut]) throws -> BackendArrivalBrowser.Inventory {
    let known = Set(profiles)
    guard !known.isEmpty, known.count == profiles.count, known == Set(current), current.count == profiles.count,
      profiles.allSatisfy(BackendBrowserProfiles.validID) else { throw BackendArrivalB7Failure.staleRevision }
    var claimed: Set<BackendArrivalBrowser.RecordType> = []
    var versions: Set<String> = []
    var entries: [ArrivalEntry] = []
    var counts: [String: [BackendArrivalBrowser.RecordType: Int]] = [:]
    var definitions: Set<String> = []
    for cut in cuts {
      guard !cut.types.isEmpty, claimed.isDisjoint(with: cut.types) else { throw BackendArrivalB7Failure.damagedOwner }
      claimed.formUnion(cut.types)
      for entry in cut.entries {
        let row = try BackendArrivalBrowser.record(entry)
        guard cut.types.contains(row.recordType), known.contains(row.profileId), entry.removed == nil,
          versions.insert(entry.recordId + ":" + entry.versionId).inserted else {
          throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
        if row.recordType == .profile { definitions.insert(row.profileId) }
        counts[row.profileId, default: [:]][row.recordType, default: 0] += 1
        entries.append(entry)
      }
    }
    guard claimed == Set(BackendArrivalBrowser.RecordType.allCases), definitions == known else {
      throw ArrivalBrowserHistoryFailure.incompleteInventory
    }
    return .init(profiles: profiles, entries: entries, coverage: profiles.flatMap { profile in
      BackendArrivalBrowser.RecordType.allCases.map { type in
        .init(profileId: profile, recordType: type, items: counts[profile]?[type] ?? 0, complete: true)
      }
    }, complete: true)
  }

  static func historyCounts(_ owners: [BackendArrivalB7HistoryOwner], scope: BackendArrivalB10Scope,
    projectID: String?) async throws -> BackendArrivalW5Browser.Counts {
    // S9 has no requested-project argument. Do not read several projects and then pretend
    // that a filtered count came from an exact owner query for just one of them.
    if let projectID, scope.projects != Set([projectID]) { throw ArrivalFailure.unavailable }
    try scope.withCurrentGrant {}
    let selected = try owners.map { try $0.arrivalScoped(scope) }
    let scoped = selected.map { owner in
      BackendArrivalB7HistoryOwner(categories: owner.categories, inventory: {
        try scope.withCurrentGrant {}
        let cut = try await owner.inventory()
        try scope.withCurrentGrant {}
        return cut
      }, filesVerified: owner.filesVerified, mergeRetaining: owner.mergeRetaining,
        verify: owner.verify, removal: owner.removal, changes: owner.changes)
    }
    let slices = try BackendArrivalB7HistorySlices(owners: scoped)
    let inventory = try await slices.inventory()
    var items: Int64 = 0
    var bytes: Int64 = 0
    for entry in inventory.entries {
      guard entry.removed == nil, projectID == nil || entry.projectId == projectID else {
        throw ArrivalBrowserHistoryFailure.incompleteInventory
      }
      let nextItems = items.addingReportingOverflow(1)
      let nextBytes = bytes.addingReportingOverflow(entry.rawBytes.value)
      guard !nextItems.overflow, !nextBytes.overflow else { throw ArrivalFailure.invalidLayout }
      items = nextItems.partialValue
      bytes = nextBytes.partialValue
    }
    return try scope.withCurrentGrant { .init(items: try .init(items), bytes: try .init(bytes)) }
  }
}

/// The password keeper handed to S10 is B3's already-admitted owner. These adapters add no
/// keeper, mark database, credential reader, Bin access or fallback original identity.
enum NativeArrivalG83Passwords {
  static func disposition(_ id: String, keeper: BackendProjectSecretFilesSavedDeleteOwner,
    authority: BackendArrivalW5Browser.Authority, enabled: Bool) async throws -> ArrivalLocalDisposition {
    try await authority.check()
    guard !id.isEmpty else { throw BackendArrivalB7Failure.invalidContent }
    guard enabled else { return .syncOff }
    let state = try await keeper.arrivalDisposition(id)
    try await authority.check()
    switch state {
    case .notOnThisDevice: return .notOnThisDevice
    case .onlyOnThisDevice: return .onlyOnThisDevice
    case .required: return .required
    case .syncOff: return .syncOff
    }
  }

  static func accept(_ originals: [ArrivalEntry], index: ArrivalVerifiedIndex, subject: String,
    keeper: BackendProjectSecretFilesSavedDeleteOwner, authority: BackendArrivalW5Browser.Authority) async throws {
    try await authority.check()
    guard index.isForAccount(subject), index.scanComplete else { throw ArrivalReceiveFailure.invalidIndex }
    try validateOriginals(originals)
    for original in originals {
      if let accepted = index.entries.first(where: { $0.kind == original.kind && $0.recordId == original.recordId
        && $0.versionId == original.versionId }) {
        var comparison = BackendArrivalB7Originals()
        try comparison.remember(original)
        try comparison.remember(accepted)
      }
    }
    // This public g26 handoff enters B3's actual writer, retains exact originals/parents and
    // durably admits the verified service publication before removeVerified is reachable.
    try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
      try await keeper.arrivalBrowserAcceptOriginals(originals, index: index, subject: subject,
        lifetime: authority.lifetime)
    }
    try await authority.check()
  }

  static func retain(_ entries: [ArrivalEntry], keeper: BackendProjectSecretFilesSavedDeleteOwner,
    authority: BackendArrivalW5Browser.Authority) async throws {
    try await authority.check()
    guard keeper.sourceId == BackendCloudBrowserPasswordsDomain.source else { throw BackendArrivalB7Failure.damagedOwner }
    try validateOriginals(entries)
    // The existing W8 writer owns its reservation AND both final fences. A preflight around
    // arrivalRetain, or a TaskLocal without that owner acquisition, cannot replace it.
    guard case .done = try await keeper.arrivalW8Perform(.catalog(entries), lease: authority.keeperLease) else {
      throw BackendArrivalB7Failure.damagedOwner
    }
    try await authority.check()
  }
  private static func validateOriginals(_ entries: [ArrivalEntry]) throws {
    var versions: Set<String> = []
    for entry in entries {
      _ = try BackendArrivalBrowserPasswords.record(entry)
      guard entry.removed == nil, versions.insert(entry.recordId + ":" + entry.versionId).inserted else {
        throw BackendArrivalB7Failure.invalidContent
      }
    }
  }

}

/// S10's lifecycle adapter over the existing G66 bridge. The provider owns logical values,
/// unsupported-site reporting, durable originals, native transactions and protected ranges.
/// This adapter only pairs one successful binding with its own drained unbind.
@MainActor
final class NativeArrivalG83SiteOwner {
  struct Ports: Sendable {
    let bind: @MainActor @Sendable () async throws -> Void
    let unbind: @MainActor @Sendable () async -> Void
    let capture: @MainActor @Sendable (String) async throws -> [ArrivalEntry]
    let place: @MainActor @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt
    let verify: @MainActor @Sendable (ArrivalEntry) async throws -> Bool
  }
  private let authority: BackendArrivalW5Browser.Authority
  private let ports: Ports
  private let work = NativeArrivalB7OwnerWork()
  private var bound = false
  private var starting = false
  private var stopped = false
  private var stopTask: Task<Void, Never>?
  private var cancellations: [UUID: @MainActor @Sendable () -> Void] = [:]

  private func perform<T: Sendable>(_ operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
    guard !stopped else { throw CancellationError() }
    let id = UUID()
    let task = Task { try await work.perform(operation) }
    cancellations[id] = { task.cancel() }
    defer { cancellations[id] = nil }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  init(authority: BackendArrivalW5Browser.Authority, ports: Ports) {
    self.authority = authority
    self.ports = ports
  }
  func start() async throws {
    try await authority.check()
    guard !stopped else { throw CancellationError() }
    if bound { return }
    guard !starting else { throw BackendArrivalW5Browser.Failure.busy }
    starting = true
    defer { starting = false }
    do {
      try await perform { [self] in
        do {
          try await ports.bind()
          bound = true
          try await authority.check()
          guard !stopped else { throw CancellationError() }
        } catch {
          // A refused acquisition belongs to another binding. G66 rolls back its own
          // failed attempt; this caller unbinds only a binding it actually acquired.
          if bound { bound = false; await ports.unbind() }
          throw error
        }
      }
    } catch {
      if bound { bound = false; await ports.unbind() }
      throw error
    }
  }
  private func check() async throws {
    try Task.checkCancellation()
    try await authority.check()
    guard bound, !stopped else { throw BackendArrivalB7Failure.unavailable("browser.siteOwnersNotBound") }
  }
  func capture(_ profile: String) async throws -> [ArrivalEntry] {
    try await perform { [self] in
      try await check()
      guard BackendBrowserProfiles.validID(profile) else { throw BackendArrivalB7Failure.invalidContent }
      let entries = try await ports.capture(profile)
      for entry in entries {
        let row = try BackendArrivalBrowser.record(entry)
        guard row.profileId == profile, row.recordType == .siteData, entry.removed == nil else {
          throw BackendArrivalB7Failure.invalidContent
        }
      }
      try await check()
      return entries
    }
  }
  func place(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try await perform { [self] in
      try await check()
      let row = try BackendArrivalBrowser.record(entry)
      guard row.recordType == .siteData, entry.removed == nil else { throw BackendArrivalB7Failure.invalidContent }
      let receipt = try await ports.place(entry)
      guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
        receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256,
        try await ports.verify(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      try await check()
      return receipt
    }
  }
  func verify(_ entry: ArrivalEntry) async throws -> Bool {
    try await perform { [self] in
      try await check()
      let row = try BackendArrivalBrowser.record(entry)
      guard row.recordType == .siteData, entry.removed == nil else { throw BackendArrivalB7Failure.invalidContent }
      let answer = try await ports.verify(entry)
      try await check()
      return answer
    }
  }
  func stop() async {
    if let stopTask { await stopTask.value; return }
    guard !stopped else { return }
    stopped = true
    authority.invalidate()
    for cancel in cancellations.values { cancel() }
    let task = Task { @MainActor [self] in
      if bound { bound = false; await ports.unbind() }
      await work.stop()
    }
    stopTask = task
    await task.value
    stopTask = nil
  }
}

/// The receiver writes directly into G73's retained encrypted range owner. The handle below is
/// the one returned by begin/finish; it is never reconstructed from a filename at placement.
actor NativeArrivalBrowserReceivedContent {
  let entry: ArrivalEntry
  let stage: ArrivalPinnedRangeStage
  let stageID: String
  private let expected: ArrivalPinnedRangeStage.Original
  private let authority: BackendArrivalW5Browser.Authority
  private var offset: Int64 = 0
  private var finished = false
  private var busy = false

  private init(entry: ArrivalEntry, stage: ArrivalPinnedRangeStage, stageID: String,
    original: ArrivalPinnedRangeStage.Original, authority: BackendArrivalW5Browser.Authority) {
    self.entry = entry; self.stage = stage; self.stageID = stageID
    expected = original; self.authority = authority
  }
  static func begin(_ entry: ArrivalEntry, stage: ArrivalPinnedRangeStage,
    authority: BackendArrivalW5Browser.Authority) async throws -> NativeArrivalBrowserReceivedContent {
    try entry.validate()
    let record = try BackendArrivalBrowser.record(entry)
    guard entry.removed == nil, record.file != nil,
      [.siteData, .download, .screenshot].contains(record.recordType) else { throw BackendArrivalB7Failure.invalidContent }
    try await authority.check()
    let descriptor = ArrivalPinnedRangeStage.Original(sourceId: entry.recordId, originalId: entry.versionId,
      rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    let id = try await stage.begin(descriptor)
    try await authority.check()
    return .init(entry: entry, stage: stage, stageID: id, original: descriptor, authority: authority)
  }
  func write(offset: ArrivalCounter, bytes: Data) async throws {
    guard !busy, !finished, offset.value == self.offset, !bytes.isEmpty,
      bytes.count <= CloudArrivalBundle.readBufferBytes, Int64(bytes.count) <= expected.rawBytes - self.offset else {
      throw BackendArrivalW5Browser.Failure.invalidEntry
    }
    busy = true; defer { busy = false }
    try await authority.check()
    try await stage.accept(stageId: stageID, offset: self.offset, bytes: bytes)
    try await authority.check()
    self.offset += Int64(bytes.count)
  }
  func accepted() async throws -> ArrivalPinnedRangeStage.Original {
    guard !busy, offset == expected.rawBytes else { throw BackendArrivalW5Browser.Failure.incompleteContent }
    busy = true; defer { busy = false }
    try await authority.check()
    let actual = try await stage.finish(stageId: stageID)
    try await authority.check()
    guard actual == expected else { throw BackendArrivalB7Failure.invalidContent }
    finished = true
    return actual
  }
  func requireOriginal(_ original: ArrivalPinnedRangeStage.Original) throws {
    guard finished, original == expected else { throw BackendArrivalW5Browser.Failure.incompleteContent }
  }
}

/// WebKit supplies values and independent readback. The existing profile actor supplies original
/// custody, the durable pending decision, conflict ordering and the commit/rollback checks.
@MainActor
enum NativeArrivalBrowserCookies {
  struct Native: Sendable {
    let read: @MainActor @Sendable () async throws -> [CloudBrowserCookie]
    let put: @MainActor @Sendable (CloudBrowserCookie) async throws -> Void
    let replace: @MainActor @Sendable ([CloudBrowserCookie]) async throws -> Void
  }
  private static func native(_ browser: NativeCompositionBrowser, profile: String) throws -> Native {
    try native(bridge: browser.dataBridge, profile: profile)
  }
  static func native(bridge: NativeBrowserDataBridge, profile: String) throws -> Native {
    let store = try bridge.cloudCookieStore(profileID: profile)
    let migration = NativeBrowserCookieMigration.shared
    let set: @MainActor @Sendable (CloudBrowserCookie) async throws -> Void = { value in
      let cookie = try migration.cloudCookie(value)
      await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in
        store.setCookie(cookie) { reply.resume() }
      }
    }
    return .init(read: { try await bridge.cloudCookies(profileID: profile) }, put: { try await set($0) },
      replace: { values in
        // Validate every prior value before deleting any native value. Callbacks are awaited
        // to physical completion, even in the uncancelled rollback task after account retirement.
        let cookies = try values.map { try migration.cloudCookie($0) }
        let current = await withCheckedContinuation { reply in store.getAllCookies { reply.resume(returning: $0) } }
        for cookie in current {
          await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in store.delete(cookie) { reply.resume() } }
        }
        for cookie in cookies {
          await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in store.setCookie(cookie) { reply.resume() } }
        }
      })
  }
  static func cookie(_ entry: ArrivalEntry) throws -> CloudBrowserCookie {
    let record = try BackendArrivalBrowser.record(entry)
    guard record.recordType == .cookie, entry.removed == nil else { throw BackendArrivalB7Failure.invalidContent }
    let value = try JSONDecoder().decode(CloudBrowserCookie.self, from: record.fields.raw.encodedJSON())
    try value.validate()
    guard value.profileId == record.profileId, value.identity == record.identity,
      value.partitionKey == nil else { throw CloudFailure.unsupportedFormat }
    return value
  }
  static func capture(_ profile: String, browser: NativeCompositionBrowser,
    authority: BackendArrivalW5Browser.Authority) async throws -> [ArrivalEntry] {
    try await capture(profile, profiles: browser.profiles, authority: authority,
      native: native(browser, profile: profile), check: { try browser.arrivalB7RequireDispositionLease() })
  }
  static func place(_ entry: ArrivalEntry, browser: NativeCompositionBrowser,
    authority: BackendArrivalW5Browser.Authority) async throws -> ArrivalPlacementReceipt {
    let value = try cookie(entry)
    return try await place(entry, profiles: browser.profiles, authority: authority,
      native: native(browser, profile: value.profileId), check: { try browser.arrivalB7RequireDispositionLease() })
  }
  static func verify(_ entry: ArrivalEntry, browser: NativeCompositionBrowser,
    authority: BackendArrivalW5Browser.Authority) async throws -> Bool {
    let value = try cookie(entry)
    try browser.arrivalB7RequireDispositionLease()
    let actual = try await native(browser, profile: value.profileId).read()
    try browser.arrivalB7RequireDispositionLease()
    return try await browser.profiles.arrivalVerifyCookieOriginal(entry, readback: actual, lifetime: authority.lifetime)
  }

  private static func recover(_ profile: String, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority, native: Native) async throws {
    let pending = try await profiles.arrivalPendingCookieImports(lifetime: authority.lifetime)
      .filter { (try? BackendArrivalBrowser.record($0.entry).profileId) == profile }
    guard !pending.isEmpty else { return }
    // The profile journal, not today's WebKit state, retains the pre-import partition after a crash.
    let prior = try await profiles.arrivalCurrentCookieOriginals(profileID: profile, lifetime: authority.lifetime)
      .map { try cookie($0) }
    try await native.replace(prior)
    let restored = try await native.read()
    try await profiles.arrivalRollbackCookieImport(profileID: profile, readback: restored, lifetime: authority.lifetime)
  }
  static func capture(_ profile: String, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority, native: Native,
    check: @MainActor @Sendable () throws -> Void) async throws -> [ArrivalEntry] {
    try check()
    try await recover(profile, profiles: profiles, authority: authority, native: native)
    let actual = try await native.read()
    try check()
    return try await profiles.arrivalCaptureCookies(profileID: profile, cookies: actual, complete: true, lifetime: authority.lifetime)
  }
  static func place(_ entry: ArrivalEntry, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority, native: Native,
    check: @escaping @MainActor @Sendable () throws -> Void) async throws -> ArrivalPlacementReceipt {
    let incoming = try cookie(entry), profile = incoming.profileId
    _ = try await capture(profile, profiles: profiles, authority: authority, native: native, check: check)
    let prior = try await profiles.arrivalCurrentCookieOriginals(profileID: profile, lifetime: authority.lifetime).map { try cookie($0) }
    if try await profiles.arrivalRetainSupersededCookie(entry, lifetime: authority.lifetime) {
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    let partition = try await profiles.arrivalCookiePartitionRevision(profileID: profile, lifetime: authority.lifetime)
    try check()
    try await profiles.arrivalPrepareCookieImport(entry, expectedPartition: partition, lifetime: authority.lifetime)
    do {
      try check()
      try await native.put(incoming)
      let actual = try await native.read()
      try check()
      return try await profiles.arrivalCommitCookieImport(entry, readback: actual, lifetime: authority.lifetime)
    } catch {
      let failure = error
      let cleanup = Task { @MainActor in
        // A final metadata rename may already have committed. Reopen that decision before
        // touching WebKit; a lost acknowledgement cannot roll a committed import backwards.
        do {
          try await profiles.arrivalReloadCookieOriginals(lifetime: authority.lifetime)
          let pending = try await profiles.arrivalPendingCookieImports(lifetime: authority.lifetime)
          if !pending.contains(where: { $0.entry == entry }),
             try await profiles.arrivalVerifyCookieOriginal(entry, readback: native.read(), lifetime: authority.lifetime) {
            return true
          }
        } catch { /* Revocation keeps the durable pending decision for the next attachment. */ }
        try await native.replace(prior)
        let restored = try await native.read()
        try await profiles.arrivalRollbackCookieImport(profileID: profile, readback: restored, lifetime: authority.lifetime)
        return false
      }
      if try await cleanup.value {
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
      }
      throw failure
    }
  }
}
