import Foundation
import TerminalDeckNativeCore

/// Portable credentials join the existing protected logical sync. Rotating credentials
/// stay with the provider; the existing signed-out account flow asks for sign-in on this Mac.
public actor BackendCloudProviderLogins: CloudSecretsLogicalStore {
  public nonisolated let sourceId = "provider-logins"
  public nonisolated let inventoryRow = "I13"
  // Portable credentials use the released app-secret route, as GitHub does. Provider-owned
  // device-bound sessions are never exported; no new service subscription switch is required.
  public nonisolated let domain = CloudSecretsDomain.app
  struct Value: Codable, Sendable {
    let profile: BackendAccountProfile
    let slots: [String: String]
    let needsSignIn: Bool
    var routing: BackendCloudAccountRouting? = nil
  }
  private let profiles: BackendAccountProfileStore?
  private let vault: BackendAccountVault?
  private let broker: BackendAccountBroker?
  private let forward: (@Sendable (String, [NativeRPCValue]) async throws -> NativeRPCValue)?
  private let requireWriter: @Sendable () throws -> Void
  private let evidence: @Sendable (BackendAccountProfile) async throws -> BackendArrivalProviderEvidence.Credential.Kind?
  public init(profiles: BackendAccountProfileStore, vault: BackendAccountVault, broker: BackendAccountBroker? = nil,
    requireWriter: @escaping @Sendable () throws -> Void = {},
    evidence: @escaping @Sendable (BackendAccountProfile) async throws -> BackendArrivalProviderEvidence.Credential.Kind? = { _ in nil }) {
    self.profiles = profiles; self.vault = vault; self.requireWriter = requireWriter; self.evidence = evidence; self.broker = broker; forward = nil
  }
  /// The session host running now is from before `host.cloud.logins` (an app update keeps it running; 0.23.6 is one).
  /// Not a failure: AI sign-ins wait for the session host update and are tried again at every sync. Nothing else waits.
  public struct WaitsForHostUpdate: CloudSecretsSourceWaiting, LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "Waits for the session host update." }
    /// An arriving sign-in is kept back (refused for now and tried again) while that older host runs.
    public var waitingWords: String { "AI sign-ins wait for the session host update." }
  }
  public init(forward: @escaping @Sendable (String, [NativeRPCValue]) async throws -> NativeRPCValue) {
    // Only the host's typed "unknown channel" answer means an older host; every other refusal stays a real failure.
    self.forward = { operation, arguments in
      do { return try await forward(operation, arguments) }
      catch is BackendHOSTUnknownChannel { throw WaitsForHostUpdate() }
    }
    profiles = nil; vault = nil; broker = nil; requireWriter = {}; evidence = { _ in nil }
  }
  public nonisolated static func credentialFiles(_ provider: String) -> [String] {
    if provider == "gemini" { return ["oauth_creds.json", "google_accounts.json"] }
    return BackendAccountStrategies.strategy(provider)?.credentialFile.map { [$0] } ?? []
  }
  private func directory(_ profile: BackendAccountProfile, owner: BackendAccountProfileStore) -> URL {
    if profile.provider == "gemini", profile.system {
      return URL(fileURLWithPath: BackendAppAccountSignInParsing.geminiDirectory(
        environment: owner.configuration.inheritedEnvironment, home: owner.configuration.homeDirectory.path))
    }
    return URL(fileURLWithPath: profile.configDir)
  }
  private static func rotatingCodex(_ credential: String) throws -> Bool {
    let raw = try NativeRPCValue.parseJSON(Data(credential.utf8))
    return raw["auth_mode"].string == "chatgpt" || !(raw["tokens"]["refresh_token"].string ?? "").isEmpty
  }
  private func encoded(_ record: CloudSecretRecord) throws -> NativeRPCValue {
    try NativeRPCValue.parseJSON(JSONEncoder().encode(record))
  }
  /// 22 Dec (Stage A): 0.23.7 decodes these records strictly (re-encodes and requires the same bytes), so a record
  /// carrying "routing" is refused there and that profile's sign-ins stop. While this gate is closed the field is left
  /// out, and a record that existed only for its routing is not sent; nil (tests, the host side) sends it as is.
  private var routingGate: (@Sendable () async -> Bool)?
  public func setRoutingGate(_ gate: (@Sendable () async -> Bool)?) { routingGate = gate }
  public func capture() async throws -> [CloudSecretRecord] {
    let records = try await captureAll()
    guard let routingGate, !(await routingGate()) else { return records }
    return try records.compactMap { record in
      var value = try BackendCloudSecretsRecords.decode(Value.self, record, source: sourceId, domain: domain)
      guard value.routing != nil else { return record }
      value.routing = nil
      if value.slots.isEmpty && !value.needsSignIn { return nil }
      return try BackendCloudSecretsRecords.record(sourceId, record.recordId, domain, value)
    }
  }
  private func captureAll() async throws -> [CloudSecretRecord] {
    if let forward {
      let value = try await forward("capture", [])
      return try CloudWire.decode([CloudSecretRecord].self, from: value.encodedJSON(), maximumBytes: 2 * 1024 * 1024)
    }
    guard let profiles, let vault else { throw CloudFailure.unavailable }
    guard await vault.state() == .ready else { throw CloudFailure.secretsLocked }
    var result: [CloudSecretRecord] = []
    for profile in try await profiles.list() where ["claude", "codex", "gemini"].contains(profile.provider) {
      // API account identities and their files already have the released API owner.
      let ownedAPI = BackendAPIAccountRecord.isOwnedAPIProfile(profile, configuration: profiles.configuration)
      // A local model without a key never travels, so its "who uses what" would wait for it on every other Mac for ever.
      if ownedAPI, let local = try? BackendAPIAccountRecord.read(profile), !local.requiresKey { continue }
      let kind = ownedAPI ? nil : try await evidence(profile)
      if kind == .unavailable { throw CloudFailure.unavailable }
      var needsSignIn = kind == .machineBoundRotating
      let provider: BackendAccountBroker.CloudCredentialSnapshot?
      let names: [String]
      if needsSignIn || ownedAPI { provider = nil; names = [] }
      else { provider = try await broker?.cloudCredentialSnapshot(profile); names = await vault.summary(profile.id)?.slots ?? [] }
      var slots: [String: String] = provider?.slots ?? [:]
      for slot in names {
        if provider?.usesKeychain == true, slot.hasPrefix("keychain:") { continue }
        guard let value = await vault.readSlot(profile.id, slot: slot) else { throw CloudFailure.unavailable }
        if !needsSignIn { slots[slot] = value }
      }
      for name in needsSignIn ? [] : Self.credentialFiles(profile.provider) {
        let file = directory(profile, owner: profiles).appendingPathComponent(name)
        if let bytes = try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024), let value = String(data: bytes, encoding: .utf8) {
          if !needsSignIn { slots["file:" + name] = value }
        }
      }
      // Codex's ChatGPT login owns a rotating refresh chain (U02). Its concrete
      // provider schema, unlike a generic expiry/refresh field, identifies this exception.
      if profile.provider == "codex", let credential = slots["file:auth.json"] {
        if try Self.rotatingCodex(credential) { needsSignIn = true }
      }
      if needsSignIn { slots.removeAll() }
      var portable = profile
      portable.configDir = ""
      // This is a provider's own file store when no live broker is holding its login.
      let routing = try await profiles.cloudRouting(profile)
      // fix9 join C23: a choice cleared or moved to another account still travels (its edit time), so the record stays.
      if !slots.isEmpty || needsSignIn || !routing.carriesNothing {
        result.append(try BackendCloudSecretsRecords.record(sourceId, profile.id, domain,
          Value(profile: portable, slots: slots, needsSignIn: needsSignIn, routing: routing.carriesNothing ? nil : routing)))
      }
    }
    return result
  }
  private func decode(_ record: CloudSecretRecord) throws -> Value {
    let value = try BackendCloudSecretsRecords.decode(Value.self, record, source: sourceId, domain: domain)
    let p = value.profile
    try value.routing?.validate()
    guard p.id == record.recordId, !p.id.isEmpty, !p.id.contains("/"), !p.id.contains(".."),
      p.configDir.isEmpty, ["claude", "codex", "gemini"].contains(p.provider),
      p.system ? p.id == BackendAccountProfile.systemID(p.provider) : p.id != "system",
      !value.needsSignIn || value.slots.isEmpty,
      value.slots.allSatisfy({ slot, credential in
        guard BackendAccountProfile.validSlot(slot), !credential.isEmpty else { return false }
        if slot.hasPrefix("file:") { return Self.credentialFiles(p.provider).contains(String(slot.dropFirst(5))) }
        if slot.hasPrefix("keychain:") {
          return p.provider == "claude" && ["keychain:Claude Code-credentials", "keychain:Claude Code"].contains(slot)
            || p.provider == "gemini" && p.system && slot == "keychain:gemini-cli-oauth"
        }
        return slot.hasPrefix("env:")
      }) else { throw CloudFailure.invalidRequest }
    if p.provider == "codex", let credential = value.slots["file:auth.json"], try Self.rotatingCodex(credential) {
      throw CloudFailure.invalidRequest
    }
    return value
  }
  public func validate(_ record: CloudSecretRecord) async throws { _ = try decode(record) }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    let value = try decode(record)
    if let forward {
      let result = try await forward("merge", [encoded(record)])
      guard let status = CloudApplyStatus(rawValue: result.string ?? "") else { throw CloudFailure.invalidRequest }
      return status
    }
    guard let profiles, let vault else { throw CloudFailure.unavailable }
    try requireWriter()
    let target = try await profiles.cloudImportLoginProfile(value.profile)
    if !value.slots.isEmpty, try await evidence(target) == .machineBoundRotating { throw CloudFailure.invalidRequest }
    var changed = false, conflict = false
    if let routing = value.routing {
      let status = try await profiles.cloudImportRouting(routing, profile: target)
      changed = status == .applied
      conflict = status == .keptBoth
    }
    for (slot, credential) in value.slots {
      if slot.hasPrefix("keychain:"), let broker,
        let result = try await broker.cloudMergeKeychain(target, slot: slot, value: credential, requireWriter: requireWriter) {
        if result == .keptBoth { conflict = true; continue }
        if result == .applied { changed = true }
      }
      if slot.hasPrefix("file:") {
        let name = String(slot.dropFirst(5))
        guard Self.credentialFiles(target.provider).contains(name) else { throw CloudFailure.invalidRequest }
        let file = directory(target, owner: profiles).appendingPathComponent(name)
        if let existing = try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024) {
          if existing != Data(credential.utf8) { conflict = true }
        } else {
          try requireWriter()
          _ = try BackendArrivalKeys.Disk.addChunks([Data(credential.utf8)], to: file.path,
            sha256: BackendArrivalKeys.Disk.hash(Data(credential.utf8)), mode: 0o600)
          guard try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024) == Data(credential.utf8) else { throw CloudFailure.checksumMismatch }
          changed = true
        }
      }
      if let existing = await vault.readSlot(target.id, slot: slot) {
        if existing != credential { conflict = true }
      } else {
        try requireWriter()
        guard await vault.write(accountID: target.id, provider: target.provider, slot: slot, value: credential, source: "cloud").ok else { throw CloudFailure.unavailable }
        changed = true
      }
    }
    return conflict ? .keptBoth : changed ? .applied : .alreadyPresent
  }
  public func locallyMissing(_ record: CloudSecretRecord) async throws -> Bool {
    let value = try decode(record)
    if let forward { return try await forward("missing", [encoded(record)]).bool == true }
    guard let profiles, let vault else { throw CloudFailure.unavailable }
    guard await vault.state() == .ready else { throw CloudFailure.secretsLocked }
    guard let profile = try await profiles.find(value.profile.id) else { return true }
    guard !value.slots.isEmpty else { return false }
    let provider = try await broker?.cloudCredentialSnapshot(profile)
    for slot in value.slots.keys {
      if slot.hasPrefix("keychain:"), provider?.usesKeychain == true {
        if provider?.slots[slot] != nil { return false }
        continue
      }
      if await vault.readSlot(profile.id, slot: slot) != nil { return false }
      if slot.hasPrefix("file:"), try BackendAccountFiles.boundedRead(
        directory(profile, owner: profiles).appendingPathComponent(String(slot.dropFirst(5))), maximum: 32 * 1024) != nil { return false }
    }
    return true
  }
  public func credentialPath(_ id: String) async throws -> String? {
    if let forward { return try await forward("path", [.string(id)]).string }
    guard let profiles else { throw CloudFailure.unavailable }
    guard let profile = try await profiles.find(id), let name = Self.credentialFiles(profile.provider).first else { return nil }
    return directory(profile, owner: profiles).appendingPathComponent(name).path
  }
  public func remove(_ record: CloudSecretRecord) async throws -> Bool {
    let value = try decode(record)
    if let forward { return try await forward("remove", [encoded(record)]).bool == true }
    guard let profiles, let vault else { throw CloudFailure.unavailable }
    guard let profile = try await profiles.find(value.profile.id) else { return true }
    guard await vault.state() == .ready else { throw CloudFailure.secretsLocked }
    for (slot, expected) in value.slots {
      if let actual = await vault.readSlot(profile.id, slot: slot), actual != expected { return false }
      if slot.hasPrefix("file:"), let actual = try BackendAccountFiles.boundedRead(
        directory(profile, owner: profiles).appendingPathComponent(String(slot.dropFirst(5))), maximum: 32 * 1024), actual != Data(expected.utf8) { return false }
    }
    for (slot, expected) in value.slots {
      try requireWriter()
      if slot.hasPrefix("keychain:"), let broker,
        let removed = try await broker.cloudRemoveKeychain(profile, slot: slot, expecting: expected, requireWriter: requireWriter), !removed { return false }
      if slot.hasPrefix("file:") {
        let file = directory(profile, owner: profiles).appendingPathComponent(String(slot.dropFirst(5)))
        let result = try BackendProjectSecretFilesStore.unlinkExactly(file.deletingLastPathComponent(), file.lastPathComponent, expected: Data(expected.utf8))
        if result == .kept { return false }
      }
      guard try await vault.cloudRemoveSlot(profile.id, slot: slot, expecting: expected) else { return false }
    }
    return true
  }
  public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
    serviceClock: @escaping @Sendable () async -> Int64?, vanished: BackendCloudKeysVanished? = nil) -> BackendProjectSecretFilesSavedDeleteOwner {
    BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate,
      name: { record in
        (try? BackendCloudSecretsRecords.decode(Value.self, record, source: "provider-logins", domain: .app))?.profile.name ?? "AI sign-in"
      }, remove: { try await self.remove($0) }, serviceClock: serviceClock, vanished: vanished,
      locallyMissing: { try await self.locallyMissing($0) })
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    let value = try decode(record)
    if let forward { return try await forward("verify", [encoded(record), .string(outcome.rawValue)]).bool == true }
    guard let profiles, let vault else { throw CloudFailure.unavailable }
    guard let target = try await profiles.list().first(where: { $0.id == value.profile.id && $0.provider == value.profile.provider }) else { return false }
    if outcome == .keptBoth { return true }
    // fix9 join C23: a level where a newer choice made here won is settled too.
    if let required = value.routing, !(try await profiles.cloudRoutingSettled(required, profile: target)) { return false }
    for (slot, credential) in value.slots {
      if slot.hasPrefix("file:") {
        let file = directory(target, owner: profiles).appendingPathComponent(String(slot.dropFirst(5)))
        guard try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024) == Data(credential.utf8) else { return false }
      } else if slot.hasPrefix("keychain:"), let provider = try await broker?.cloudCredentialSnapshot(target), provider.usesKeychain {
        if provider.slots[slot] != credential { return false }
      } else if await vault.readSlot(target.id, slot: slot) != credential { return false }
    }
    return true
  }
}

extension BackendCompositionSessions {
  public nonisolated func releasedProviderLogins(requireWriter: @escaping @Sendable () throws -> Void = {},
    context: @escaping @Sendable () async throws -> NativeRPCContext) -> BackendCloudProviderLogins? {
    #if TD_HOST_ACCOUNT_BRIDGE
    let rpc = accountRPC
    return BackendCloudProviderLogins(forward: { operation, arguments in
      let caller = try await context()
      guard caller.caller == .nativeApp else { throw CloudFailure.gateClosed }
      return try await rpc.invoke(BackendCloudProviderLoginsRPC.channel, args: [.string(operation)] + arguments, context: caller)
    })
    #else
    let signIn = signIn
    return BackendCloudProviderLogins(profiles: profiles, vault: vault, broker: broker, requireWriter: requireWriter,
      evidence: { profile in try await signIn.releasedCredentialKind(profile: profile, rpc: context()) })
    #endif
  }
}
