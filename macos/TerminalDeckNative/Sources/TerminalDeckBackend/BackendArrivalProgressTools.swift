import Foundation
import TerminalDeckNativeCore

/// Supplied whole to deck-tools by L2g. No registration, account lookup or mutation
/// happens until composition supplies these ports and the existing central access gate.
public enum BackendArrivalProgressTools {
  public struct Ports: Sendable {
    /// Resolve names against the caller's account and project/folder grants BEFORE
    /// returning any counters. Q1 refuses restricted progress BEFORE account reads;
    /// discovery delegates scoped owner inventories through its separate existing seam.
    public let scope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ArrivalPageQuery
    public let read: @Sendable (BackendMCPCallContext, ArrivalPageQuery) async throws -> CloudArrivalProgress.Model
    /// Bind the SAME owners as ArrivalPagePort.action. An action never signs in,
    /// starts a session, changes policy or retries through a second private path.
    public let action: @Sendable (BackendMCPCallContext, ArrivalPageQuery, ArrivalPageAction) async throws -> Void

    public init(scope: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ArrivalPageQuery,
                read: @escaping @Sendable (BackendMCPCallContext, ArrivalPageQuery) async throws -> CloudArrivalProgress.Model,
                action: @escaping @Sendable (BackendMCPCallContext, ArrivalPageQuery, ArrivalPageAction) async throws -> Void) {
      self.scope = scope
      self.read = read
      self.action = action
    }

    public static let none = Ports(scope: { _, _ in throw CloudArrivalProgress.Failure.unavailable },
                                   read: { _, _ in throw CloudArrivalProgress.Failure.unavailable },
                                   action: { _, _, _ in throw CloudArrivalProgress.Failure.unavailable })
  }

  public static let readIDs: Set<String> = ["cloud.arrival.status", "cloud.arrival.projects", "cloud.arrival.devices", "cloud.arrival.open"]
  public static let actionIDs: Set<String> = ["cloud.arrival.retry", "cloud.arrival.run_here", "cloud.arrival.provider_sign_in"]
  public static let allIDs = readIDs.union(actionIDs)

  public static func definitions(access: BackendDeckToolsAppAccess, ports: Ports = .none) throws -> [BackendDeckToolsDefinition] {
    try allIDs.subtracting(["cloud.arrival.run_here"]).sorted().map { id in
      let tier: BackendMCPTier = readIDs.contains(id) ? .read : .act
      let title = title(id)
      let extra = id == "cloud.arrival.projects" ? ["kind"] : id == "cloud.arrival.retry" ? ["kind", "project"]
        : id == "cloud.arrival.run_here" ? ["project"] : id == "cloud.arrival.provider_sign_in" ? ["provider"] : []
      let properties: [(String, NativeRPCValue)] = (["device", "generation"] + extra).map {
        ($0, o([("type", .string("string")), ("minLength", .number(1))]))
      }
      let required: [String] = id == "cloud.arrival.projects" ? ["kind"]
        : id == "cloud.arrival.run_here" ? ["project"] : id == "cloud.arrival.provider_sign_in" ? ["provider"] : []
      let schema = o([("type", .string("object")), ("properties", o(properties)),
                      ("required", .array(required.map(NativeRPCValue.string))), ("additionalProperties", .bool(false))])
      let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
                                    description: title + ". Uses the Cloud page's counts and the caller's existing access.",
                                    inputSchema: schema, tier: tier)
      return BackendDeckToolsDefinition(spec: spec, title: title) { context, args in
        try await invoke(spec: spec, arguments: args, context: context, access: access, ports: ports)
      }
    }
  }

  /// Kept callable for the authenticated tool bridge as well as a local MCP server.
  public static func invoke(spec: BackendMCPTool, arguments args: NativeRPCValue, context: BackendMCPCallContext,
                            access: BackendDeckToolsAppAccess, ports: Ports) async throws -> BackendMCPToolReply {
    guard allIDs.contains(spec.id) else { throw NativeRPCError.invalidArguments("Unknown arrival action.") }
    // Keep the old id/schema recognizable, but U03/Q4 supplies automatic owned
    // execution, not a manual takeover capability through an older tool handle.
    guard spec.id != "cloud.arrival.run_here" else { throw CloudArrivalProgress.Failure.unavailable }
    let tier: BackendMCPTier = readIDs.contains(spec.id) ? .read : .act
    guard context.allowedTools.contains(spec.id) || context.allowedTools.contains(spec.wireName),
      context.allowedTiers.contains(tier) else { throw NativeRPCError(code: "not-granted", message: "This arrival action is not allowed.") }
    guard let fields = args.fields, fields.allSatisfy({ $0.value.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }) else {
      throw NativeRPCError.invalidArguments("Give nonempty arrival names in an object.")
    }
    try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: args)
    if let generation = args["generation"].string { _ = try ArrivalCounter(decimal: generation) }
    try cancelled(context)
    _ = try await access.caller(context)
    let query = try await ports.scope(context, args)
    try cancelled(context)
    // The existing gate applies seat settings, attendance and person approval;
    // read tier never adds a new approval, and attended alone never authorizes a write.
    try await access.authorize(context, spec.id, args, tier, title(spec.id), false)
    try cancelled(context)
    let output: NativeRPCValue
    switch spec.id {
    case "cloud.arrival.open":
      try await ports.action(context, query, .open)
      output = o([("opened", .bool(true))])
    case "cloud.arrival.retry", "cloud.arrival.run_here", "cloud.arrival.provider_sign_in":
      let action: ArrivalPageAction
      switch spec.id {
      case "cloud.arrival.retry": action = .retry(kind: args["kind"].string, projectId: args["project"].string)
      case "cloud.arrival.run_here": action = .runHere(projectId: try args["project"].requireString("project", nonempty: true))
      default: action = .providerSignIn(provider: try args["provider"].requireString("provider", nonempty: true))
      }
      // Re-resolve grants after approval may have suspended for a person's answer.
      guard try await ports.scope(context, args) == query else {
        throw NativeRPCError(code: "scope-changed", message: "Arrival access changed while waiting for approval.")
      }
      try cancelled(context)
      try await ports.action(context, query, action)
      output = o([("requested", .bool(true))])
    default:
      let model = try await ports.read(context, query)
      try cancelled(context)
      switch spec.id {
      case "cloud.arrival.projects":
        let kind = try args["kind"].requireString("kind", nonempty: true)
        let rows = try model.projects(kind: kind)
        output = o([("generation", counter(model.generation)), ("projects", .array(rows.map { row($0).removing("kind") }))])
      case "cloud.arrival.devices":
        output = o([("generation", counter(model.generation)), ("devices", .array(model.devices.map { device in
          o([("name", .string(device.name)), ("mode", .string(device.service.mode)), ("state", .string(device.title)),
             ("remainingBytes", counter(device.service.remainingBytes)), ("lastReportAt", .string(String(device.service.lastReportAt))),
             ("observedAt", device.service.presence.map { .string(String($0.observedAt)) } ?? .null),
             ("stale", device.service.presence.map { .bool($0.stale) } ?? .null),
             ("requiredSetComplete", device.service.requiredSetComplete.map(NativeRPCValue.bool) ?? .null)])
        }))])
      default:
        output = o([("generation", counter(model.generation)), ("asOf", .string(String(model.asOf))),
                    ("mode", .string(model.mode)), ("state", .string(model.title)), ("catalogComplete", .bool(model.catalogComplete)),
                    ("totals", try wire(model.totals)), ("kinds", .array(model.kinds.map(row)))])
      }
    }
    // Audit facts only: no catalog contents, credentials or arbitrary outside errors.
    try await access.record(context, spec.id, args, o([("operation", .string(spec.id))]))
    return .value(output)
  }

  private static func cancelled(_ context: BackendMCPCallContext) throws {
    try Task.checkCancellation()
    if context.cancellation.isCancelled { throw CancellationError() }
  }

  private static func row(_ row: CloudArrivalProgress.Row) -> NativeRPCValue {
    // All counter fields are decimal strings, including values beyond JavaScript's safe integer range.
    o([("kind", .string(row.key)), ("name", .string(row.title)), ("state", .string(row.statusTitle)),
       ("syncEnabled", .bool(row.syncEnabled)),
       ("items", counter(row.counts.items)), ("bytes", counter(row.counts.bytes)),
       ("arrivedItems", counter(row.counts.arrivedItems)), ("arrivedBytes", counter(row.counts.arrivedBytes)),
       ("arrivingItems", counter(row.counts.arrivingItems)), ("arrivingBytes", counter(row.counts.arrivingBytes)),
       ("waitingItems", counter(row.counts.waitingItems)), ("waitingBytes", counter(row.counts.waitingBytes)),
       ("notHereItems", counter(row.counts.notHereItems)), ("notHereBytes", counter(row.counts.notHereBytes)),
       ("transferBytesDone", counter(row.counts.transferBytesDone)), ("transferBytesTotal", counter(row.counts.transferBytesTotal)),
       ("etaSeconds", row.counts.etaSeconds.map { .number(Double($0)) } ?? .null),
       ("reasons", .array(row.reasons.map(NativeRPCValue.string)))])
  }

  private static func counter(_ counter: ArrivalCounter) -> NativeRPCValue { .string(String(counter.value)) }
  private static func wire<T: Encodable>(_ value: T) throws -> NativeRPCValue {
    try NativeRPCValue.parseJSON(CloudSyncCanonical.encode(value))
  }
  private static func o(_ pairs: [(String, NativeRPCValue)]) -> NativeRPCValue { BackendDeckToolsSupport.object(pairs) }
  private static func title(_ id: String) -> String {
    switch id {
    case "cloud.arrival.status": "Read arrival progress"
    case "cloud.arrival.projects": "Read arrival progress by project"
    case "cloud.arrival.devices": "Read progress on your computers"
    case "cloud.arrival.open": "Open Cloud progress"
    case "cloud.arrival.retry": "Retry waiting arrivals"
    case "cloud.arrival.run_here": "Run a project here"
    case "cloud.arrival.provider_sign_in": "Open an AI program's sign-in"
    default: "Arrival"
    }
  }
}
