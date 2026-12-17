import Foundation
import TerminalDeckNativeCore

/// Q4 adapters, not a launchd discovery service or a second definition store.
/// The native attachment supplies its retained owners; nothing is opened by installing a binding.
public enum BackendArrivalManagedLaunchItems {
  public enum Failure: Error, Equatable, Sendable {
    case ownerUnavailable, incompleteInventory, duplicateItem, invalidOriginal, changed, outsideOwnership
  }

  public struct Root: Hashable, Sendable {
    public let projectId: String
    public let rootId: String
    public init(projectId: String, rootId: String) { self.projectId = projectId; self.rootId = rootId }
  }

  public struct Registrations: Equatable, Sendable {
    public let revision: String
    public let roots: Set<Root>
    public init(revision: String, roots: Set<Root>) { self.revision = revision; self.roots = roots }
  }

  /// These facts must come from the registering owner, never a label, executable name or path heuristic.
  public enum Ownership: Equatable, Sendable {
    case appCreated
    case registeredProject(Root)
    case unowned, localHost, localReceiver, signInTransport
  }

  /// Original metadata stays with the existing keeper. This adapter never authors a revision or history.
  /// Deliberately not Codable: this is an owner capability, not a tool response containing raw fields.
  public struct Item: Equatable, Sendable {
    public let subject: String
    public let ownership: Ownership
    public let original: ArrivalEntry
    public init(subject: String, ownership: Ownership, original: ArrivalEntry) {
      self.subject = subject; self.ownership = ownership; self.original = original
    }

    public func definition() throws -> BackendArrivalBackgroundDefinition {
      // Refuse removed material before decoding its body. No Bin path is accepted by this adapter.
      guard original.kind == "background", original.removed == nil,
        original.payloadType == "td-arrival-definition-2", original.slices.isEmpty else {
        throw Failure.invalidOriginal
      }
      try original.validate()
      let bytes = try CloudWire.canonical(original.payload)
      guard original.rawSha256 == BackendCloudBrainMemoryHash.bytes(bytes),
        original.rawBytes.value == Int64(bytes.count) else { throw Failure.invalidOriginal }
      let value = try CloudWire.decode(BackendArrivalBackgroundDefinition.self, from: bytes)
      try value.validate()
      guard value.itemId == original.recordId else { throw Failure.invalidOriginal }
      // A codec which drops unknown definition fields cannot claim that their values travelled.
      guard try CloudWire.canonical(value) == bytes else { throw Failure.invalidOriginal }
      return value
    }
  }

  public enum Inventory: Sendable {
    case complete([Item])
    case incomplete
  }

  /// Scope is resolved by the existing caller authority before an owner reads any rows.
  /// No Bin/history selector or provider-to-project grant inference is exposed here.
  public struct Reach: Sendable {
    public let projects: Set<String>?
    public let folders: [String]?
    public init(projects: Set<String>? = nil, folders: [String]? = nil) {
      self.projects = projects; self.folders = folders
    }
  }

  /// A supplier is the real registering/retaining owner, not a filesystem/process scanner.
  /// `read` must apply reach before accessing values; an unreadable/unactivated owner throws.
  public struct Supplier: Sendable {
    public let id: String
    public let read: @Sendable (BackendArrivalPaths, Reach) async throws -> Inventory
    public init(id: String, read: @escaping @Sendable (BackendArrivalPaths, Reach) async throws -> Inventory) {
      self.id = id; self.read = read
    }
  }

  /// No global owner registry: the account's existing attachment retains this immutable adapter.
  /// Required supplier IDs are supplied by its actual registration graph, not inferred from disk.
  public struct Binding: Sendable {
    public let subject: String
    public let account: CloudArrivalWriteLifetime
    public let attachment: CloudArrivalWriteLifetime
    private let requiredSuppliers: Set<String>
    private let suppliers: [Supplier]
    private let roots: @Sendable () async throws -> Registrations
    private let current: @Sendable () async throws -> Void

    public init(subject: String, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
      requiredSuppliers: Set<String>, suppliers: [Supplier],
      roots: @escaping @Sendable () async throws -> Registrations,
      current: @escaping @Sendable () async throws -> Void) throws {
      try CloudArrivalWire.uuid(subject)
      guard !requiredSuppliers.isEmpty, requiredSuppliers.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
        Set(suppliers.map(\.id)) == requiredSuppliers, suppliers.count == requiredSuppliers.count else {
        throw Failure.ownerUnavailable
      }
      self.subject = subject; self.account = account; self.attachment = attachment
      self.requiredSuppliers = requiredSuppliers; self.suppliers = suppliers
      self.roots = roots; self.current = current
    }

    fileprivate func check() async throws {
      try Task.checkCancellation()
      try account.check(); try attachment.check()
      try await current()
      try account.check(); try attachment.check()
    }

    public func inventory(paths: BackendArrivalPaths, reach: Reach = .init()) async throws -> [Item] {
      try await check()
      let registered = try await roots()
      guard !registered.revision.isEmpty else { throw Failure.incompleteInventory }
      var result: [Item] = []
      var seen = Set<String>()
      var answered = Set<String>()
      for supplier in suppliers {
        try await check()
        let answer = try await supplier.read(paths, reach)
        try await check()
        guard case .complete(let items) = answer else { throw Failure.incompleteInventory }
        answered.insert(supplier.id)
        for item in items {
          guard item.subject == subject else { throw ArrivalFailure.identityMismatch }
          switch item.ownership {
          case .unowned, .localHost, .localReceiver, .signInTransport: continue
          case .appCreated: break
          case .registeredProject(let root):
            guard registered.roots.contains(root) else { throw Failure.outsideOwnership }
          }
          let definition = try item.definition()
          if case .registeredProject(let root) = item.ownership {
            guard definition.cwd.anchor == .project, definition.cwd.projectId == root.projectId,
              definition.cwd.rootId == root.rootId else { throw Failure.outsideOwnership }
          }
          // Defense against a supplier returning a broader answer than the authority it was given.
          if let projects = reach.projects, definition.cwd.projectId.map(projects.contains) != true {
            throw Failure.outsideOwnership
          }
          if let folders = reach.folders {
            let cwd = try paths.project(definition.cwd)
            guard folders.contains(where: { cwd == $0 || cwd.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else {
              throw Failure.outsideOwnership
            }
          }
          guard seen.insert(definition.itemId).inserted else { throw Failure.duplicateItem }
          result.append(item)
        }
      }
      guard answered == requiredSuppliers else { throw Failure.incompleteInventory }
      // Root changes during any supplier await invalidate the whole cut, including a zero inventory.
      guard try await roots() == registered else { throw Failure.changed }
      try await check()
      return result.sorted { $0.original.recordId < $1.original.recordId }
    }
  }

  /// The production registration graph has two portable writers: declared project recipes and
  /// app-created routines. HOST keepers and the setup tunnel own local services, not portable work.
  /// Both cuts below come from those retained writers, including their original revision receipts.
  public static func retainedOwners(subject: String, account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime, dev: BackendDevServers, routines: BackendRoutinesStore,
    roots: @escaping @Sendable () async throws -> Registrations,
    current: @escaping @Sendable () async throws -> Void) throws -> Binding {
    let suppliers = [Supplier(id: "project-dev-owner", read: { paths, reach in
      guard reach.projects == nil, reach.folders == nil else { throw Failure.ownerUnavailable }
      let definitions = try await dev.arrivalB8Definitions()
      var result: [Item] = []
      for definition in definitions {
        // These are the actual declared-script owner's invariants, never a launchd name/path guess.
        guard definition.cwd.anchor == .project, let project = definition.cwd.projectId,
          let root = definition.cwd.rootId, definition.itemId == "dev-" + root,
          definition.cwd.segments.isEmpty, definition.schedule == nil,
          ["npm", "pnpm", "yarn", "bun"].contains(definition.program.toolId),
          definition.args.count == 2, definition.args.first == .literal("run"),
          ["dev", "start", "serve"].contains(where: { definition.args.last == .literal($0) }) else {
          throw Failure.outsideOwnership
        }
        _ = try paths.project(definition.cwd)
        let originals = try await dev.arrivalB8Current([.init(id: "background:" + definition.itemId,
          kind: "background", name: definition.name)])
        guard originals.count == 1, let original = originals.first else { throw Failure.incompleteInventory }
        let item = Item(subject: subject, ownership: .registeredProject(.init(projectId: project, rootId: root)), original: original)
        guard try item.definition() == definition else { throw Failure.changed }
        result.append(item)
      }
      return .complete(result)
    }), Supplier(id: "app-routine-owner", read: { paths, reach in
      guard reach.projects == nil, reach.folders == nil else { throw Failure.ownerUnavailable }
      let definitions = try routines.arrivalB8Definitions(paths: paths)
      var result: [Item] = []
      for definition in definitions {
        guard definition.schedule?.raw["owner"].string == "routine" else { throw Failure.outsideOwnership }
        let originals = try await routines.arrivalB8Current([.init(id: "background:" + definition.itemId,
          kind: "background", name: definition.name)])
        guard originals.count == 1, let original = originals.first else { throw Failure.incompleteInventory }
        let item = Item(subject: subject, ownership: .appCreated, original: original)
        guard try item.definition() == definition else { throw Failure.changed }
        result.append(item)
      }
      return .complete(result)
    })]
    return try Binding(subject: subject, account: account, attachment: attachment,
      requiredSuppliers: ["project-dev-owner", "app-routine-owner"], suppliers: suppliers,
      roots: roots, current: current)
  }

  // Resolver injection only. TaskLocal presence never acquires an owner writer or authorizes execution.
  @TaskLocal private static var binding: Binding?

  public static func withBinding<T: Sendable>(_ value: Binding,
    operation: @Sendable () async throws -> T) async rethrows -> T {
    try await $binding.withValue(value, operation: operation)
  }

  /// G34. Absent/legacy/free/off attachments do no supplier IO and cannot report complete empty.
  public static func definitions(context: BackendArrivalComposition.AttachmentContext,
    paths: BackendArrivalPaths) async throws -> [BackendArrivalBackgroundDefinition] {
    guard context.capabilities.enabled, context.capabilities.storageEntitled,
      let binding, binding.subject == context.subject, binding.account === context.lifetime else {
      throw Failure.ownerUnavailable
    }
    try await context.check()
    let result = try await binding.inventory(paths: paths)
    try await context.check()
    return try result.map { try $0.definition() }
  }

  /// Final synchronous custody check, called INSIDE the real owner's reservation. The owner passes
  /// its actual current original, ownership and policy, and keeps that reservation through operation.
  /// There is no alternate definition table or async preflight pretending to own a final commit.
  public static func withCurrent<T>(expected: Item, actual: Item, required: Bool,
    binding: Binding, permit: any BackendArrivalBackgroundLaunchPermit,
    operation: () throws -> T) throws -> T {
    // Consume the common lifecycle permit passed by start, once. Do not reacquire its held lifetimes.
    return try permit.withLaunch {
      guard expected.subject == binding.subject, expected == actual, required else { throw Failure.changed }
      switch actual.ownership {
      case .appCreated, .registeredProject: break
      case .unowned, .localHost, .localReceiver, .signInTransport: throw Failure.outsideOwnership
      }
      _ = try actual.definition()
      return try operation()
    }
  }

  /// G30: the common lifecycle supplies the actual V2 claim/permit. This adapter never claims,
  /// renews or releases a second lease and never down-converts the receipt to the legacy shape.
  public static func start(expected: Item, paths: BackendArrivalPaths,
    secret: @Sendable (String) async throws -> String?,
    lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit,
    execution: any BackendArrivalBackgroundExecutionV2, deviceId: String,
    binding: Binding) async throws -> BackendArrivalBackgroundStart {
    guard expected.subject == binding.subject else { throw ArrivalFailure.identityMismatch }
    try await binding.check()
    let definition = try expected.definition()
    let fence = try ArrivalCounter(decimal: lease.fence)
    guard lease.itemId == definition.itemId, lease.deviceId == deviceId,
      lease.definitionHash == expected.original.rawSha256,
      UUID(uuidString: lease.leaseId) != nil, UUID(uuidString: lease.requestId) != nil,
      fence.value > 0 else {
      throw Failure.changed
    }
    switch expected.ownership {
    case .appCreated, .registeredProject: break
    case .unowned, .localHost, .localReceiver, .signInTransport: throw Failure.outsideOwnership
    }
    guard definition.platform == "macos" else { throw Failure.outsideOwnership }
    let command = try paths.invocation(definition.program, arguments: definition.args)
    guard command.executable.hasPrefix("/"), !command.executable.contains("\0") else { throw Failure.ownerUnavailable }
    let cwd = try paths.project(definition.cwd)
    var environment: [String: String] = [:]
    for key in definition.env.keys.sorted() {
      try await binding.check()
      switch definition.env[key] {
      case .literal(let value): environment[key] = value
      case .path(let path): environment[key] = try paths.project(path)
      case .secretRef(let reference):
        guard let value = try await secret(reference), !value.contains("\0") else { throw Failure.ownerUnavailable }
        environment[key] = value
      case nil: throw Failure.invalidOriginal
      }
    }
    try await binding.check()
    let invocation = BackendArrivalBackgroundInvocation(executable: command.executable, arguments: command.arguments,
      cwd: cwd, environment: environment, ports: definition.ports)
    // The real execution owner must compare the current original and invocation inside its reservation
    // and consume the same permit at physical spawn. This is not permission for a generic shell runner.
    // G29/G79 already bind authority, deadlines and the account/attachment fences into this
    // exact permit. Wrapping it in a second lifetime acquisition could recursively re-lock it.
    return try await execution.startV2(invocation, lease: lease, permit: permit)
  }

  /// G31 physical primitive, called synchronously by the retained dev writer while IT holds its
  /// reservation. The executor consumes the supplied combined permit at spawn; do not consume it
  /// here and then recursively consume/reacquire it in arrivalSpawn.
  public static func spawnUnderReservation(expected: Item, actual: Item, required: Bool,
    binding: Binding, invocation: BackendArrivalBackgroundInvocation, runId: String,
    lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit,
    executor: BackendDevProcessExecutor, inheritedEnvironment: [String: String]) throws -> any BackendArrivalB8Child {
    guard expected.subject == binding.subject, actual == expected, required,
      lease.itemId == expected.original.recordId, lease.definitionHash == expected.original.rawSha256 else {
      throw Failure.changed
    }
    switch actual.ownership {
    case .appCreated, .registeredProject: break
    case .unowned, .localHost, .localReceiver, .signInTransport: throw Failure.outsideOwnership
    }
    _ = try actual.definition()
    return try executor.arrivalSpawn(invocation, runId: runId, lease: lease, permit: permit,
      inheritedEnvironment: inheritedEnvironment)
  }

  /// G31. Only the retained dev owner can prove exit for its exact six-field receipt. Detaching an
  /// inventory never calls this; the common claim lifecycle invokes it before its own release.
  public static func fenceAndConfirmExit(devServers: BackendDevServers,
    lease: BackendArrivalBackgroundLeaseV2) async throws {
    try await devServers.arrivalFenceAndConfirmExit(lease: lease)
  }
}
