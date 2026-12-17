import Foundation
import TerminalDeckNativeCore

/// A deck-tools contribution, exported for L2g without registering a second MCP door.
/// Retry/restore address current verified code only; there is no Bin/history or GitHub operation.
public enum BackendArrivalCodeTools {
  public enum Action: Sendable { case retry, restore }
  public struct Scope: Equatable, Sendable {
    public let account: String
    public let keys: Set<BackendArrivalCode.Key>
    /// Bind the authenticated attachment and grant revision, so a sign-out/regrant during approval refuses.
    public let revision: String
    public let original: BackendArrivalB10Scope?
    public init(account: String, keys: Set<BackendArrivalCode.Key>, revision: String,
      original: BackendArrivalB10Scope? = nil) {
      self.account = account
      self.keys = keys
      self.revision = revision
      self.original = original
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
      guard lhs.account == rhs.account, lhs.keys == rhs.keys, lhs.revision == rhs.revision else { return false }
      switch (lhs.original, rhs.original) {
      case (nil, nil): return true
      case (let a?, let b?):
        do { try a.requireSame(b); return true } catch { return false }
      default: return false
      }
    }
  }
  public struct Row: Sendable {
    public let key: BackendArrivalCode.Key
    public let name: String
    public let status: BackendArrivalCode.Status
    public init(key: BackendArrivalCode.Key, name: String, status: BackendArrivalCode.Status) {
      self.key = key
      self.name = name
      self.status = status
    }
  }
  public struct Ports: Sendable {
    /// Resolve repository/project names through the existing account + folder grants before reading anything.
    /// No caller argument chooses an account, disk path, generation, snapshot or retained Bin item.
    public let scope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> Scope
    public let read: @Sendable (BackendMCPCallContext, Scope) async throws -> [Row]
    /// Same action owners as the person-facing Cloud page. Restore means retry the live ready queue.
    public let action: @Sendable (BackendMCPCallContext, Scope, Action) async throws -> Void
    public init(scope: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> Scope,
      read: @escaping @Sendable (BackendMCPCallContext, Scope) async throws -> [Row],
      action: @escaping @Sendable (BackendMCPCallContext, Scope, Action) async throws -> Void) {
      self.scope = scope
      self.read = read
      self.action = action
    }
    public static let none = Self(scope: { _, _ in throw BackendArrivalCodeFailure.unavailable },
      read: { _, _ in throw BackendArrivalCodeFailure.unavailable },
      action: { _, _, _ in throw BackendArrivalCodeFailure.unavailable })
  }

  public static let readIDs: Set<String> = ["cloud.arrival.code.status", "cloud.arrival.code.repositories"]
  public static let actionIDs: Set<String> = ["cloud.arrival.code.retry", "cloud.arrival.code.restore"]
  public static let allIDs = readIDs.union(actionIDs)

  public static func definitions(access: BackendDeckToolsAppAccess, ports: Ports = .none) throws -> [BackendDeckToolsDefinition] {
    try allIDs.sorted().map { id in
      let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
        description: title(id) + ". Uses your existing repository access.",
        inputSchema: object([("type", .string("object")), ("properties", object([
          ("project", object([("type", .string("string")), ("minLength", .number(1))])),
          ("repository", object([("type", .string("string")), ("minLength", .number(1))]))
        ])), ("required", .array(actionIDs.contains(id) ? [.string("repository")] : [])),
          ("additionalProperties", .bool(false))]), tier: readIDs.contains(id) ? .read : .act)
      return BackendDeckToolsDefinition(spec: spec, title: title(id)) { context, arguments in
        try await invoke(spec: spec, arguments: arguments, context: context, access: access, ports: ports)
      }
    }
  }

  public static func invoke(spec: BackendMCPTool, arguments: NativeRPCValue, context: BackendMCPCallContext,
    access: BackendDeckToolsAppAccess, ports: Ports) async throws -> BackendMCPToolReply {
    guard allIDs.contains(spec.id) else { throw NativeRPCError.invalidArguments("Unknown code arrival operation.") }
    let mutation = actionIDs.contains(spec.id)
    let tier: BackendMCPTier = mutation ? .act : .read
    // Check canonical ids, not an arbitrary wire alias supplied in a synthetic tool spec.
    guard context.allowedTools.contains(spec.id) || context.allowedTools.contains(spec.id.replacingOccurrences(of: ".", with: "_")),
      context.allowedTiers.contains(tier) else {
      throw NativeRPCError(code: "not-granted", message: "This code arrival operation is not allowed.")
    }
    guard let fields = arguments.fields, fields.allSatisfy({
      ["project", "repository"].contains($0.key) && $0.value.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }), !mutation || arguments["repository"].string != nil else {
      throw NativeRPCError.invalidArguments("Give a repository name for a code action.")
    }
    try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: arguments)
    try cancelled(context)
    _ = try await access.caller(context)
    try cancelled(context)
    let scope = try await ports.scope(context, arguments)
    try cancelled(context)
    guard !scope.account.isEmpty, !scope.revision.isEmpty, !mutation || scope.keys.count == 1 else {
      throw NativeRPCError(code: "not-granted", message: "Choose a repository within your existing access.")
    }
    // The central gate owns person approval. Attendance or a provider name never substitutes for consent.
    try await access.authorize(context, spec.id, arguments, tier, title(spec.id), mutation)
    try cancelled(context)
    guard try await ports.scope(context, arguments) == scope else {
      throw NativeRPCError(code: "scope-changed", message: "Code arrival access changed while waiting.")
    }
    try cancelled(context)
    let output: NativeRPCValue
    if mutation {
      try await ports.action(context, scope, spec.id == "cloud.arrival.code.retry" ? .retry : .restore)
      try cancelled(context)
      output = object([("requested", .bool(true))])
    } else {
      let rows = try await ports.read(context, scope)
      try cancelled(context)
      guard rows.allSatisfy({ scope.keys.contains($0.key) && $0.key == $0.status.key }) else {
        throw NativeRPCError(code: "not-granted", message: "Code arrival access changed.")
      }
      output = object([("repositories", .array(rows.map { row in
        object([("name", .string(row.name)), ("state", .string(row.status.phase.rawValue)),
          ("direction", .string(row.status.direction.rawValue)),
          ("generation", row.status.publication.map { .string(String($0.generation.value)) } ?? .null),
          ("targetRoot", row.status.publication.map { .string($0.targetRoot) } ?? .null),
          ("reason", row.status.reason.map { .string($0.rawValue) } ?? .null),
          ("provider", row.status.providerId.map(NativeRPCValue.string) ?? .null)])
      }))])
    }
    try await access.record(context, spec.id, arguments, object([("operation", .string(spec.id))]))
    return .value(output)
  }

  private static func cancelled(_ context: BackendMCPCallContext) throws {
    try Task.checkCancellation()
    if context.cancellation.isCancelled { throw CancellationError() }
  }
  private static func object(_ pairs: [(String, NativeRPCValue)]) -> NativeRPCValue { BackendDeckToolsSupport.object(pairs) }
  private static func title(_ id: String) -> String {
    switch id {
    case "cloud.arrival.code.status": "Read code arrival status"
    case "cloud.arrival.code.repositories": "List arriving repositories"
    case "cloud.arrival.code.retry": "Retry code arrival"
    case "cloud.arrival.code.restore": "Restore a waiting repository"
    default: "Code arrival"
    }
  }
}
