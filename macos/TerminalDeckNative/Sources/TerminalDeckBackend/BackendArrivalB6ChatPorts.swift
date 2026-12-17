import Foundation
import TerminalDeckNativeCore

/// A sub-bundle of the retained chat owners. Constructing this value starts no process or reader.
public struct BackendArrivalB6ChatPorts: Sendable {
  public let chatsCapture: BackendArrivalChats.CapturePorts
  public let chatsPlace: BackendArrivalChats.PlacePorts
  public let appCapture: BackendArrivalAppChats.CapturePorts
  public let appPlace: BackendArrivalAppChats.PlacePorts
  public let sessionRows: @Sendable () async throws -> [BackendArrivalAppChats.SessionRow]
  public let whatsApp: BackendArrivalAppChats.WhatsAppPorts
  public let withSessionMove: @Sendable (BackendArrivalAppChats.Record,
    @escaping @Sendable (String) async throws -> Void) async throws -> Void
  public let observe: @Sendable () async throws -> BackendArrivalW4AI.Observation
  public let manual: BackendArrivalComposition.ManualAccess

  public init(chatsCapture: BackendArrivalChats.CapturePorts, chatsPlace: BackendArrivalChats.PlacePorts,
    appCapture: BackendArrivalAppChats.CapturePorts, appPlace: BackendArrivalAppChats.PlacePorts,
    sessionRows: @escaping @Sendable () async throws -> [BackendArrivalAppChats.SessionRow],
    whatsApp: BackendArrivalAppChats.WhatsAppPorts,
    withSessionMove: @escaping @Sendable (BackendArrivalAppChats.Record,
      @escaping @Sendable (String) async throws -> Void) async throws -> Void,
    observe: @escaping @Sendable () async throws -> BackendArrivalW4AI.Observation,
    manual: BackendArrivalComposition.ManualAccess) {
    self.chatsCapture = chatsCapture
    self.chatsPlace = chatsPlace
    self.appCapture = appCapture
    self.appPlace = appPlace
    self.sessionRows = sessionRows
    self.whatsApp = whatsApp
    self.withSessionMove = withSessionMove
    self.observe = observe
    self.manual = manual
  }
}

/// Missing owner capabilities are failures, never a complete empty inventory.
public enum BackendArrivalB6Unavailable: Error, Equatable, Sendable {
  case retainedConversationGraph
  case durableRangeWriter
  case rawKeeperTransactions
  case nativeResumePlacement
  case completeSessionArchive
  case sessionStartHistory
  case siblingOfferOwner
  case readerDrain
  case sessionMoveOwnership
  case originalRevision
  case combinedMutationScope
}


/// Shared identity/name/type projection. Its inputs are owner cuts, never UI pages or inferred peers.
public enum BackendArrivalB6SessionRows {
  public struct Cut: Codable, Equatable, Sendable {
    public let rows: [BackendArrivalAppChats.SessionRow]
    /// Local process id -> stable Cloud/tab id. Does not claim where an offline peer runs.
    public let aliases: [String: String]
    /// Service reference -> original tab/session id. This is not a process or presence claim.
    public let serviceAliases: [String: String]
    public init(rows: [BackendArrivalAppChats.SessionRow], aliases: [String: String],
      serviceAliases: [String: String] = [:]) {
      self.rows = rows
      self.aliases = aliases
      self.serviceAliases = serviceAliases
    }
    public func validated() throws -> Self {
      let valid = try BackendArrivalAppChats.sessionRows(rows)
      let ids = Set(valid.map(\.id))
      for map in [aliases, serviceAliases] {
        guard map.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("\0") && ids.contains($0.value) }) else {
          throw BackendArrivalAppChats.Failure.incompleteInventory
        }
      }
      guard aliases.allSatisfy({ !ids.contains($0.key) || $0.key == $0.value }) else {
        throw BackendArrivalAppChats.Failure.invalidRecord
      }
      return self
    }
  }
  public static func project(saved: [NativeRPCValue], live: [BackendSessionMeta], archived: [BackendSessionMeta],
    cloud: [BackendArrivalAppChats.SessionRow], names: [String: String],
    serviceAliases: [String: String] = [:]) throws -> Cut {
    var result: [BackendArrivalAppChats.SessionRow] = []
    var positions: [String: Int] = [:]
    var aliases: [String: String] = [:]
    let local = live + archived.filter { item in !live.contains(where: { $0.id == item.id }) }
    var byStable: [String: BackendSessionMeta] = [:]
    for meta in local {
      let stable = BackendCloudChats.cloudID(meta)
      if let previous = byStable[stable], previous.id != meta.id,
        live.contains(where: { $0.id == previous.id }), live.contains(where: { $0.id == meta.id }) {
        throw BackendArrivalAppChats.Failure.invalidRecord
      }
      if byStable[stable] == nil { byStable[stable] = meta }
      aliases[meta.id] = stable
    }
    func append(_ row: BackendArrivalAppChats.SessionRow, replacing: Bool = false) throws {
      _ = try BackendArrivalAppChats.sessionRows([row])
      if let index = positions[row.id] {
        if replacing { result[index] = row }
      } else {
        positions[row.id] = result.count
        result.append(row)
      }
    }
    // The ledger owns recovery order, including held and pending failures. Live metadata supplies
    // the current alias/type; no row is dropped for exit status, origin, age or inactive profile.
    for value in saved {
      guard let stable = value["tabKey"].string ?? value["id"].string, !stable.isEmpty else {
        throw BackendArrivalAppChats.Failure.incompleteInventory
      }
      let meta = byStable[stable]
      guard let name = names[stable] ?? meta.flatMap({ names[$0.id] }) ?? value["title"].string ?? meta?.title,
        !name.isEmpty else { throw BackendArrivalAppChats.Failure.incompleteInventory }
      try append(.init(id: stable, name: name, type: (meta?.chat ?? value["chat"].bool) == true ? .chat : .terminal,
        provider: (meta?.provider ?? value["provider"].string).flatMap(CloudConversationProvider.init(rawValue:)),
        profileId: meta?.profileId ?? value["profileId"].string,
        providerConversationId: meta?.agentSessionId ?? value["agentSessionId"].string,
        projectId: meta?.projectId ?? value["projectId"].string))
    }
    for meta in local {
      let stable = BackendCloudChats.cloudID(meta)
      try append(.init(id: stable, name: names[meta.id] ?? names[stable] ?? meta.title,
        type: meta.chat == true ? .chat : .terminal,
        provider: CloudConversationProvider(rawValue: meta.provider), profileId: meta.profileId,
        providerConversationId: meta.agentSessionId, projectId: meta.projectId))
    }
    for row in try BackendArrivalAppChats.sessionRows(cloud) { try append(row) }
    return try Cut(rows: BackendArrivalAppChats.sessionRows(result), aliases: aliases,
      serviceAliases: serviceAliases).validated()
  }
}
