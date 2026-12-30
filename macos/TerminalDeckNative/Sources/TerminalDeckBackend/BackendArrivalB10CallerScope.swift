import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// Type-erased synchronous entry into the ACTUAL grant writer. It owns no grant state.
/// The credential owner checks its expected snapshot under the same exclusion used by
/// ordinary revoke/permission edits, then calls the body exactly once without awaiting.
public struct BackendArrivalB10GrantCommit: Sendable {
  private let commit: @Sendable (() throws -> Void) throws -> Void

  public init(commit: @escaping @Sendable (() throws -> Void) throws -> Void) {
    self.commit = commit
  }

  public func withCurrentGrant<T>(_ operation: () throws -> T) throws -> T {
    var answer: T?
    var entered = false
    try commit {
      guard !entered else { throw Self.unavailable }
      entered = true
      answer = try operation()
    }
    guard entered, let answer else { throw Self.unavailable }
    return answer
  }

  private static var unavailable: NativeRPCError {
    .init(code: "scope-unavailable", message: "The serving grant has no final owner commit capability.")
  }
}

/// Metadata returned by the actual source owner, before secret VALUE/inventory IO.
/// A caller argument, a record label or a path cannot manufacture this association.
public struct BackendArrivalB10OwnerPartition: Equatable, Sendable {
  public let subject: String
  public let project: String?
  public let folder: String?
  public let provider: String?

  public init(subject: String, project: String?, folder: String? = nil, provider: String? = nil) {
    self.subject = subject
    self.project = project
    self.folder = folder
    self.provider = provider
  }
}

/// A projection of the serving authority. No caller, grant table or permission is created here.
public struct BackendArrivalB10Scope: Sendable {
  public let subject: String
  public let revision: String
  public let rpc: NativeRPCContext
  public let projects: Set<String>?
  public let folders: [String]?
  public let providers: Set<String>?
  private let currentGrant: BackendArrivalB10GrantCommit?
  private let projectFolders: [String: [String]]?
  private let logicalKey: (@Sendable (BackendArrivalB10Scope, String, String) throws -> BackendArrivalB10OwnerPartition)?

  public init(subject: String, revision: String, rpc: NativeRPCContext,
    projects: Set<String>?, folders: [String]?, providers: Set<String>?) {
    self.init(subject: subject, revision: revision, rpc: rpc, projects: projects,
      folders: folders, providers: providers, currentGrant: nil)
  }

  public init(subject: String, revision: String, rpc: NativeRPCContext,
    projects: Set<String>?, folders: [String]?, providers: Set<String>?,
    currentGrant: BackendArrivalB10GrantCommit?, projectFolders: [String: [String]]? = nil,
    logicalKey: (@Sendable (BackendArrivalB10Scope, String, String) throws -> BackendArrivalB10OwnerPartition)? = nil) {
    self.currentGrant = currentGrant
    self.projectFolders = projectFolders
    self.logicalKey = logicalKey
    self.subject = subject
    self.revision = revision
    self.rpc = rpc
    self.projects = projects
    self.folders = folders
    self.providers = providers
  }

  public var isRestricted: Bool { projects != nil || folders != nil || providers != nil }

  /// Called INSIDE the real owner's final synchronous write, after its expected-head,
  /// local-mark and receipt checks. The owner still holds its own reservation/lease.
  public func withCurrentGrant<T>(_ operation: () throws -> T) throws -> T {
    guard !subject.isEmpty, !revision.isEmpty, let currentGrant else {
      throw NativeRPCError(code: "scope-unavailable", message: "The serving caller has no atomic final grant handoff.")
    }
    return try currentGrant.withCurrentGrant(operation)
  }

  /// Owner metadata selects a partition before that owner's inventory or counts run.
  /// A folder grant never authorizes enumerating its containing project.
  public func requireOwner(subject: String, project: String?, folder: String? = nil,
    provider: String? = nil) throws {
    guard self.subject == subject, !subject.isEmpty, !revision.isEmpty else {
      throw NativeRPCError(code: "scope-changed", message: "The owner belongs to a different Arrival account.")
    }
    if let providers {
      if let provider {
        guard providers.contains(provider) else { throw Self.notGranted }
      } else if !providers.isEmpty || (projects == nil && folders == nil) {
        // Provider-only reach cannot become account-wide non-provider inventory.
        throw Self.notGranted
      }
    }
    if let folders {
      if let folder {
        guard folder.hasPrefix("/"), !folder.contains("\0"),
          folders.contains(where: { BackendCompositionAuthority.within(folder, $0) }) else { throw Self.notGranted }
        if let project, projects?.contains(project) != true {
          guard let roots = projectFolders?[project], !roots.isEmpty,
            roots.contains(where: { BackendCompositionAuthority.within(folder, $0) }) else { throw Self.notGranted }
        }
      } else {
        // Only the registry's fully covered projects permit a whole-project query.
        guard let project, projects?.contains(project) == true else { throw Self.notGranted }
      }
    } else if let projects {
      guard let project, projects.contains(project) else { throw Self.notGranted }
    }
  }

  /// ToolRef's executable hint is never identity or authority. Registered helper tools
  /// are resolved by their project owner, not inferred from an executable/path prefix.
  public func requireTool(_ reference: ToolRef, subject: String, project: String?,
    folder: String? = nil, provider: String?) throws {
    guard !reference.toolId.isEmpty, !reference.toolId.contains("\0") else { throw ArrivalPathFailure.invalidField }
    if BackendAIToolInstallPlan.tools.contains(reference.toolId) {
      guard reference.toolId == provider else { throw Self.notGranted }
    } else {
      throw NativeRPCError(code: "scope-unavailable", message: "This tool has no authoritative provider or registered-helper classification.")
    }
    try requireOwner(subject: subject, project: project, folder: folder, provider: provider)
  }

  /// Exact logical identity plus its owner partition; neither a secret's label nor a
  /// pathname creates an account/project/provider association. Call before value IO.
  public func requireLogicalKey(sourceID: String, recordID: String, subject: String,
    project: String?, folder: String? = nil, provider: String? = nil) throws {
    guard !sourceID.isEmpty, !sourceID.contains("\0"), !recordID.isEmpty, !recordID.contains("\0") else {
      throw ArrivalFailure.invalidWire
    }
    try requireOwner(subject: subject, project: project, folder: folder, provider: provider)
    guard let logicalKey else {
      throw NativeRPCError(code: "scope-unavailable", message: "The logical key owner has no scoped identity classifier.")
    }
    let actual = try logicalKey(self, sourceID, recordID)
    guard actual == .init(subject: subject, project: project, folder: folder, provider: provider) else {
      throw Self.notGranted
    }
    try requireOwner(subject: actual.subject, project: actual.project, folder: actual.folder, provider: actual.provider)
  }

  private static var notGranted: NativeRPCError {
    .init(code: "not-granted", message: "That owner partition is outside this caller's current grant.")
  }

  public func requireUnrestricted() throws {
    guard projects == nil, folders == nil, providers == nil else {
      throw NativeRPCError(code: "scope-unavailable", message: "Scoped Cloud progress is unavailable for this caller.")
    }
  }

  public func requireSame(_ other: Self) throws {
    guard subject == other.subject, revision == other.revision,
      rpc.requestID == other.rpc.requestID, rpc.caller == other.rpc.caller,
      rpc.ownerID == other.rpc.ownerID, rpc.origin == other.rpc.origin,
      rpc.capabilities == other.rpc.capabilities, projects == other.projects,
      folders == other.folders, providers == other.providers,
      projectFolders == other.projectFolders else {
      throw NativeRPCError(code: "scope-changed", message: "Arrival access changed during this call.")
    }
  }
}

/// Stateless adapters over current serving facts. The revision is a content revision of
/// the exact live grant projection, not a clock, catalogue generation or new grant counter.
public enum BackendArrivalB10CallerScope {
  public struct Grant: Sendable {
    public let caller: BackendDeckCoreSecurityCaller
    public let revision: String
    public init(caller: BackendDeckCoreSecurityCaller, revision: String) {
      self.caller = caller
      self.revision = revision
    }
  }

  static func sameCaller(_ a: BackendDeckCoreSecurityCaller, _ b: BackendDeckCoreSecurityCaller) -> Bool {
    a.kind == b.kind && a.tiers == b.tiers && a.deviceID == b.deviceID && a.keyID == b.keyID
      && a.keyName == b.keyName && a.askFirst == b.askFirst && a.tasks == b.tasks && a.folders == b.folders
      && a.sessionID == b.sessionID && a.machineID == b.machineID && a.projectRoot == b.projectRoot
      && a.taskProject == b.taskProject && a.defaultTaskFolder == b.defaultTaskFolder
  }

  public static func revision(identity: String, caller: BackendDeckCoreSecurityCaller,
    tools: Set<String>?, native: BackendMCPCallContext, limits: NativeRPCValue) throws -> String {
    func optional(_ value: String?) -> NativeRPCValue { value.map(NativeRPCValue.string) ?? .null }
    func strings(_ value: Set<String>?) -> NativeRPCValue {
      value.map { .array($0.sorted().map(NativeRPCValue.string)) } ?? .null
    }
    guard !identity.isEmpty, !caller.tiers.isEmpty, !native.cancellation.isCancelled else {
      throw CancellationError()
    }
    let value = NativeRPCValue.object([
      .init("identity", .string(identity)), .init("kind", .string(caller.kind.rawValue)),
      .init("device", optional(caller.deviceID)), .init("key", optional(caller.keyID)),
      .init("session", optional(caller.sessionID)), .init("machine", optional(caller.machineID)),
      .init("project", optional(caller.projectRoot)), .init("taskProject", optional(caller.taskProject)),
      .init("defaultTaskFolder", optional(caller.defaultTaskFolder)),
      .init("folders", caller.folders.map { .array($0.sorted().map(NativeRPCValue.string)) } ?? .null),
      .init("tiers", strings(Set(caller.tiers.map(\.rawValue)))), .init("tools", strings(tools)),
      .init("allowedTools", strings(native.allowedTools)),
      .init("allowedTiers", strings(Set(native.allowedTiers.map(\.rawValue)))),
      .init("tasks", .bool(caller.tasks)), .init("askFirst", caller.askFirst.map(NativeRPCValue.bool) ?? .null),
      .init("attended", .bool(native.attended)), .init("limits", limits.isNullish ? .null : limits)
    ])
    return try digest(value)
  }

  public static func digest(_ value: NativeRPCValue) throws -> String {
    let bytes = try CloudSyncCanonical.encode(CloudValue(value))
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  /// An already resolved app session supplies names, and a key that stands in for Hoot signs with its own name (it
  /// has no session, so its name fills both places). Ordinary keys, and Hoot without a captured session, remain unavailable; neither an id, a path nor the word Hoot fills that gap.
  public static func actor(caller: BackendDeckCoreSecurityCaller, session: BackendSessionMeta?,
    deviceID: String, deviceName: String, at: Int64, group: String) throws -> CloudDeleteActor {
    if caller.standsInForHoot, (caller.sessionID ?? "").isEmpty, (caller.machineID ?? "").isEmpty,
      let key = BackendCloudContentsWords.plain(caller.keyName),
      UUID(uuidString: deviceID) != nil, let deviceName = BackendCloudContentsWords.plain(deviceName),
      at >= 0, UUID(uuidString: group) != nil {
      return .init(by: .ai, mac: deviceID, macName: deviceName, session: key, agent: key, at: at, group: group)
    }
    guard caller.kind == .session || caller.kind == .local,
      (caller.machineID ?? "").isEmpty,
      let id = caller.sessionID, !id.isEmpty, let session, session.id == id, session.exitCode == nil,
      let name = BackendCloudContentsWords.plain(session.title),
      UUID(uuidString: deviceID) != nil, let deviceName = BackendCloudContentsWords.plain(deviceName),
      at >= 0, UUID(uuidString: group) != nil else {
      throw NativeRPCError(code: "attribution-unavailable", message: "This action has no captured app session attribution.")
    }
    return .init(by: .ai, mac: deviceID, macName: deviceName, session: name,
      agent: BackendCloudContentsWords.plain(session.profileName), at: at, group: group)
  }
}
