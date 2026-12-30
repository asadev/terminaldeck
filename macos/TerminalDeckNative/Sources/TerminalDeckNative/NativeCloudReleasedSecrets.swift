import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Only registration and teardown live in NativeCloudSecrets. These owners join the
/// released account graph, including when no all-kind Arrival attachment exists.
struct NativeCloudReleasedSecrets: Sendable {
  private let looseFiles: BackendProjectSecretFilesSavedDeleteOwner
  private let providerLogins: BackendCloudProviderLogins?
  private let github: BackendGitHubAuthenticator?
  private let githubChanges: BackendCompositionChangeHub?
  private let registry: NativeChannelRegistry
  private let stateRoot: URL
  private let requireWriter: @Sendable () throws -> Void
  private let lifetimes = NativeCloudReleasedSecretLifetime()
  var hasGitHub: Bool { github != nil }

  @MainActor init(production: NativeCompositionProduction, dataRoot: URL,
    retained: BackendProjectSecretFilesStore, requireWriter: @escaping @Sendable () throws -> Void) {
    looseFiles = NativeProjectSecretFiles.looseFiles(production: production, dataRoot: dataRoot, retained: retained, requireWriter: requireWriter)
    let source = NativeProjectSecretFiles.Source(production)
    providerLogins = production.sessions?.releasedProviderLogins(requireWriter: requireWriter, context: {
      guard let authority = await source.authority() else { throw CloudFailure.unavailable }
      return try authority.localContext()
    })
    github = production.clients?.githubAuth
    githubChanges = production.clients?.githubChanges
    registry = production.root.registry
    stateRoot = NativeProjectSecretFiles.stateRoot(dataRoot)
    self.requireWriter = requireWriter
  }

  func stores(gate: @escaping @Sendable () async -> Bool,
    serviceClock: @escaping @Sendable () async -> Int64?) async throws -> [any CloudSecretsLogicalStore] {
    let lifetime = lifetimes.begin()
    var result: [any CloudSecretsLogicalStore] = [looseFiles]
    if let providerLogins {
      await providerLogins.setRoutingGate { await NativeCloudFileKindsGate.appSourcesOpen() }
      let vanished = BackendCloudKeysVanished(who: { id, seen, gone in
        guard let path = try? await providerLogins.credentialPath(id) else { return .cannotKnow }
        return await CloudDeleteWitnessSlot.shared.who(removed: URL(fileURLWithPath: path),
          lastSeen: Date(timeIntervalSince1970: Double(seen) / 1000),
          seenGoneAt: Date(timeIntervalSince1970: Double(gone) / 1000))
      }, device: { await NativeProjectSecretFiles.deleteIdentity()?.mac },
        deviceName: { NativeProjectSecretFiles.deviceName() }, judgesAbsence: false)
      result.append(providerLogins.deleteRuleStore(stateRoot: stateRoot, gate: gate,
        serviceClock: serviceClock, vanished: vanished))
    }
    if let github {
      try await github.arrivalConfigureSource(lifetime: lifetime, stateRoot: stateRoot,
        requireWriter: requireWriter, deleteGate: gate, serviceClock: serviceClock)
      result.append(try await github.arrivalLogicalSource(lifetime: lifetime, released: true))
    }
    return result
  }

  func observe(_ changed: @escaping @Sendable (String) -> Void) -> @Sendable () -> Void {
    let lifetime = try? lifetimes.current()
    let files = lifetime.map { NativeCloudReleasedSecretLifetime.observe(registry, lifetime: $0, changed: changed) }
    let github = Task {
      guard let githubChanges else { return }
      let subscription = await githubChanges.observe { changed("github") }
      let pending = AsyncStream<Void> { _ in }
      for await _ in pending { }
      await subscription.cancelAndWait()
    }
    return { lifetime?.invalidate(); files?.cancel(); github.cancel() }
  }

  func arrivalSources(_ lifetime: CloudArrivalWriteLifetime) async throws -> [any CloudSecretsLogicalStore] {
    try lifetime.check()
    guard let github else { return [] }
    return [try await github.arrivalLogicalSource(lifetime: lifetimes.current())]
  }
}
