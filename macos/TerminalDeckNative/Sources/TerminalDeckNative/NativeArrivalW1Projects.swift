import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Installed by the existing production owner assembly, never by a static initializer. The resolver
/// is account-neutral: each invocation receives the current account and returns its actual owners.
@MainActor
enum NativeArrivalW1ProjectsOwners {
  typealias Resolve = @MainActor @Sendable (NativeArrivalWaveContext) async throws -> BackendArrivalW1Projects.Ports
  static var resolve: Resolve?

  /// Reads the existing account registry's identities, without deriving an identity from a disk path.
  /// Additional roots/coverage come from the actual rule, Cloud-folder and artifact owners, including
  /// explicit zero partitions. Session working directories are deliberately not an input.
  static func inventory(registry: BackendPROJRegistry,
    additionalRoots: [BackendArrivalProjects.Root], coverage: Set<BackendArrivalW1Projects.Partition>,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalW1Projects.Inventory {
    try lifetime.check()
    let snapshot = try await registry.arrivalW1RegisteredRoots(lifetime: lifetime)
    let projects = snapshot.projects.filter { $0.id != PROJProjects.independentID }
    let roots = snapshot.roots.filter { $0.projectID != PROJProjects.independentID }
    try lifetime.check()
    let ids = projects.map(\.id)
    guard roots.allSatisfy({ ids.contains($0.projectID) }) else { throw ArrivalReceiveFailure.incompleteScan }
    var declared = coverage
    var registered: [BackendArrivalProjects.Root] = []
    for root in roots {
      let path = try PortablePath(anchor: .project, projectId: root.projectID, rootId: root.rootID)
      registered.append(try .init(sourceId: "project/" + root.projectID + "/" + root.rootID,
        local: URL(fileURLWithPath: root.path, isDirectory: true), path: path))
      declared.insert(.init(projectId: root.projectID, kind: "project-folders"))
      declared.insert(.init(projectId: root.projectID, kind: "rules"))
    }
    // A project without its mapped root is unavailable, not a verified empty project folder.
    for project in projects where project.folders.isEmpty
      || Set(roots.filter { $0.projectID == project.id }.map(\.path)) != Set(project.folders) {
      declared.remove(.init(projectId: project.id, kind: "project-folders"))
      declared.remove(.init(projectId: project.id, kind: "rules"))
    }
    return try .init(roots: registered + additionalRoots, coverage: declared, projects: ids)
  }

  /// Shared portable projection for declared fields and argv. No prose replacement, hook install,
  /// executable search or outside-folder discovery runs during construction.
  static func paths(home: String, deck: String, roots: [BackendArrivalProjects.Root],
    legacy: [BackendArrivalPaths.Anchor],
    tool: @escaping @Sendable (ToolRef) throws -> String,
    external: @escaping @Sendable (String) throws -> BackendArrivalPaths.Anchor) throws -> BackendArrivalPaths {
    var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: home),
      BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: deck)]
    for root in roots where root.path.anchor == .project && root.path.segments.isEmpty {
      if anchors.contains(where: { $0.identity == root.path }) { continue }
      let aliases = legacy.filter { $0.identity == root.path }.flatMap { [$0.localPath] + $0.legacyAliases }
      anchors.append(try .init(identity: root.path, localPath: root.local.path, legacyAliases: Array(Set(aliases))))
    }
    return try .init(anchors: anchors, platform: .posix, tool: tool, catalogueExternal: external)
  }
}

@objc(TDArrivalW1ProjectsFactory)
@MainActor
final class NativeArrivalW1ProjectsFactory: NSObject, NativeArrivalProjectsFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    try await make(context, resolve: NativeArrivalW1ProjectsOwners.resolve)
  }

  /// The same entry used by synthetic fixtures, without replacing global owners.
  static func make(_ context: NativeArrivalWaveContext,
    resolve: NativeArrivalW1ProjectsOwners.Resolve?) async throws -> BackendArrivalComposition.Attachment {
    let build: (@MainActor @Sendable () async throws -> BackendArrivalW1Projects.Ports)?
    if let resolve {
      build = { try await resolve(context) }
    } else {
      build = nil
    }
    return try await make(shared: context.shared, ownersAvailable: context.owners != nil, resolve: build)
  }

  static func make(shared: BackendArrivalComposition.AttachmentContext, ownersAvailable: Bool,
    resolve: (@MainActor @Sendable () async throws -> BackendArrivalW1Projects.Ports)?) async throws -> BackendArrivalComposition.Attachment {
    let capabilities = shared.capabilities
    guard capabilities.enabled, capabilities.storageEntitled,
      Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(capabilities.formats)) else {
      return .init(id: "w1")
    }
    try await shared.check()
    guard ownersAvailable else { return .init(id: "w1") }
    // Missing owners contribute no source, placement, action or tool and claim no file readiness.
    guard let resolve else { return .init(id: "w1") }
    let ports = try await resolve()
    try await shared.check()
    return BackendArrivalW1Projects.attachment(context: shared, ports: ports)
  }
}
