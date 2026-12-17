import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@objc(TDArrivalW9ToolsFactory)
@MainActor
final class TDArrivalW9ToolsFactory: NSObject, NativeArrivalToolsFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled, let owners = context.owners else {
      return .init(id: "w9")
    }
    try await shared.check()
    let routes = await shared.engine.routes
    return try attachment(enabled: true) {
      let production = owners.production, joins = production.joins
      let authority = try joins.authority()
      let folders = production.remoteTrust.map {
        BackendCompositionDeckToolsDeviceFolders(trust: $0, authority: authority).scopeFolders
      }
      let access = BackendCompositionDeckToolsAccess.appAccess(gate: try joins.deckToolsGate(),
        deviceFolders: folders, workspaces: production.files?.workspaces, browserSlots: { _, _ in [] })
      let owner = "native.arrival.w9." + UUID().uuidString.lowercased()
      let report = production.report
      return BackendArrivalW9Tools(ownerID: owner, server: owners.root.mcp, access: access,
        lifetime: shared.lifetime, check: { try await shared.check() },
        definitions: { try await routes.toolDefinitions(access: $0) }, catalogue: { definitions in
          let bundle = try BackendDeckCoreCatalogueBundle(metadata: definitions.map(\.catalogueMetadata),
            policies: definitions.map { joins.nativePolicy($0) })
          try joins.replaceContributions(owner: owner, [bundle], policiesWrapped: true)
        }, detach: {
          do { try joins.replaceContributions(owner: owner, [], policiesWrapped: true) }
          catch { report("Arrival tools could not be detached from the current catalogue.") }
        }, catalogueChanged: { [weak production] in
          guard let production else { throw CancellationError() }
          try await Self.refreshHostCatalogue(production)
        }, reportDetachFailure: {
          report("Arrival tools could not be detached from the session host catalogue.")
        })
    }
  }

  private static func refreshHostCatalogue(_ production: NativeCompositionProduction) async throws {
    #if TD_HOST_ACCOUNT_BRIDGE && TD_HOST_INTEGRATED
    try await production.hostManaged?.refreshActualCatalogue()
    #endif
  }

  /// Shared with synthetic fixtures: an off service or absent owner creates no registration.
  static func attachment(enabled: Bool, make: () throws -> BackendArrivalW9Tools?) rethrows
    -> BackendArrivalComposition.Attachment {
    guard enabled, let registration = try make() else { return .init(id: "w9") }
    return .init(id: "w9", start: { try await registration.start() }, stop: { await registration.stop() })
  }
}
