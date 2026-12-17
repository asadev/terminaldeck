import Foundation
import TerminalDeckNativeCore

/// I08 — memory flow history and Hoot knowledge. Inert until the account assembly constructs it after the Cloud gate.
///
/// Owners and how an incoming version reaches them:
/// - `D/deck-memory/{flow-state.json,job-flow.jsonl,helper/**}` (DeckMemoryFlowStateFile, BackendJobFlowLog, the flow's
///   helper work folder). The flow engine loads its state once and owns it while running; its contents are this Mac's
///   reading positions (paths, inodes, offsets). Raw bytes are uploaded and kept readable in the Cloud archive area on
///   every Mac; they are never made live on another device (archive-only), so no running owner is overwritten.
/// - `<hoot>/{memory,specs,runs}/**` (Hoot's memory folder, briefs/specs, routine run reports). Their owners read files
///   on demand; an absent file is created once (create-only, read back). A different existing file stays and the
///   incoming version is kept beside it.
/// - `D/knowledge/<projectKey>/{project.json,*.md,log.jsonl}` (BackendKnowledgeStore, which reads from disk on demand).
///   The folder key is a hash of the project's local path, so it is recomputed from this Mac's path map: the project
///   identity travels on each operation, and project.json's `project` field is set to the local folder. Unmapped
///   projects wait, retained, until their folder is known.
public enum BackendCloudBrainFlow {
    public static let flowArchiveReason = "This Mac's own reading positions and helper work; kept readable, never made live on another device."

    public static func adapter(dataRoot: URL, hootRoot: URL, deviceId: String, stateRoot: URL, projects: [BackendCloudBrainProjectRoot],
                               resolveProject: @escaping @Sendable (String, String) async -> URL?) throws -> BackendCloudBrainFiles {
        return try BackendCloudBrainFiles(inventoryRow: "I08", deviceId: deviceId, stateRoot: stateRoot,
            sources: sources(dataRoot: dataRoot, hootRoot: hootRoot, projects: projects, resolveProject: resolveProject))
    }

    /// Reuse the same knowledge/path projection in the bulk arrival owner; no second knowledge store.
    public static func sources(dataRoot: URL, hootRoot: URL, projects: [BackendCloudBrainProjectRoot],
                               resolveProject: @escaping @Sendable (String, String) async -> URL?) -> [BackendCloudBrainFilesSource] {
        let knowledgeRoot = dataRoot.appendingPathComponent("knowledge", isDirectory: true)
        var byKey: [String: (projectId: String, rootId: String)] = [:]
        for project in projects {
            let real = (try? BackendKnowledgeFormat.realProject(project.path.path)) ?? project.path.resolvingSymlinksInPath().path
            byKey[BackendKnowledgeFormat.projectKey(real)] = (projectId: project.projectId, rootId: project.rootId)
        }
        let keys = byKey
        let flow = BackendCloudBrainFilesSource(
            sourceId: "flow", root: dataRoot.appendingPathComponent("deck-memory", isDirectory: true),
            include: ["flow-state.json", "job-flow.jsonl", "helper/**"], exclude: BackendCloudBrainFilesNames.locks, excludeExecutables: true,
            projection: .archiveOnly(flowArchiveReason))
        let hoot = BackendCloudBrainFilesSource(
            sourceId: "hoot", root: hootRoot, include: ["memory/**", "specs/**", "runs/**"], exclude: BackendCloudBrainFilesNames.locks,
            excludeExecutables: true, projection: .createOnly(transform: nil))
        let knowledge = BackendCloudBrainFilesSource(
            sourceId: "knowledge", root: knowledgeRoot, include: ["*/project.json", "*/*.md", "*/log.jsonl"], exclude: BackendCloudBrainFilesNames.locks,
            projection: .custom({ incoming in try await placeKnowledge(incoming, knowledgeRoot: knowledgeRoot, resolveProject: resolveProject) }),
            project: { relative in
                guard let folder = relative.split(separator: "/").first else { return nil }
                return keys[String(folder)]
            })
        return [flow, hoot, knowledge]
    }

    /// The same declared project field and path-key rule used by the legacy knowledge importer.
    /// A project must be registered before this is called; an absent map remains Waiting.
    public static func knowledgePath(relative: String, project: URL, knowledgeRoot: URL) throws -> URL {
        guard BackendCloudBrainFilesSource.safeRelative(relative) else { throw CloudFailure.invalidRequest }
        let parts = relative.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw CloudFailure.invalidRequest }
        let real = (try? BackendKnowledgeFormat.realProject(project.path)) ?? project.resolvingSymlinksInPath().path
        return knowledgeRoot.appendingPathComponent(BackendKnowledgeFormat.projectKey(real)).appendingPathComponent(parts[1])
    }

    public static func arrivalPathFields(owner: BackendArrivalAppChats.Owner, relative: String,
                                         identity: BackendArrivalAppChats.Identity) throws -> [PathField] {
        guard owner == .knowledge, (relative as NSString).lastPathComponent == "project.json" else { return identity.pathFields }
        guard let projectId = identity.projectId, let rootId = identity.rootId else { throw CloudFailure.invalidRequest }
        let project = try PortablePath(anchor: .project, projectId: projectId, rootId: rootId)
        let expected = PathField(pointer: "/project", syntax: .json, path: project)
        guard identity.pathFields.filter({ $0.pointer == "/project" }).allSatisfy({ $0 == expected }) else { throw CloudFailure.invalidRequest }
        return identity.pathFields.filter { $0.pointer != "/project" } + [expected]
    }

    public static func placeKnowledge(_ incoming: BackendCloudBrainFilesIncoming, knowledgeRoot: URL,
                               resolveProject: @Sendable (String, String) async -> URL?) async throws -> BackendCloudBrainFilesPlacement {
        guard let projectId = incoming.projectId, let rootId = incoming.rootId else {
            return .waiting("This knowledge belongs to a project folder that is not registered.")
        }
        guard let local = await resolveProject(projectId, rootId) else { return .waiting("The project's folder is not on this Mac yet.") }
        let real = (try? BackendKnowledgeFormat.realProject(local.path)) ?? local.resolvingSymlinksInPath().path
        let parts = incoming.relative.split(separator: "/", maxSplits: 1).map(String.init)
        guard BackendCloudBrainFilesSource.safeRelative(incoming.relative), parts.count == 2 else { throw CloudFailure.invalidRequest }
        var bytes = incoming.bytes
        if parts[1] == "project.json" {
            // Only the known path field is projected; message text is never rewritten.
            let value = try NativeRPCValue.parseJSON(incoming.bytes)
            guard let fields = value.fields else { throw CloudFailure.unsupportedFormat }
            var replaced = false
            let mapped = fields.map { field -> NativeRPCValue.Field in
                guard field.key == "project" else { return field }
                replaced = true
                return .init("project", .string(real))
            }
            guard replaced else { throw CloudFailure.unsupportedFormat }
            bytes = try NativeRPCValue.object(mapped).encodedJSON()
        }
        return .write(try knowledgePath(relative: incoming.relative, project: local, knowledgeRoot: knowledgeRoot), bytes)
    }
}


extension BackendCloudBrainFlow {
  /// I07 is supplied separately by its registered provider owner. No profile/home guessing.
  public static func arrivalRoots(dataRoot: URL, hootRoot: URL, projects: [BackendCloudBrainProjectRoot],
    resolveProject: @escaping @Sendable (String, String) async -> URL?,
    identify: @escaping @Sendable (BackendArrivalAppChats.Owner, String, String) async throws -> BackendArrivalAppChats.Identity
  ) throws -> [BackendArrivalAppChats.Root] {
    guard Set(projects.map { $0.projectId + "\0" + $0.rootId }).count == projects.count else {
      throw BackendCloudBrainAppChats.ArrivalFailure.invalidBinding
    }
    return try sources(dataRoot: dataRoot, hootRoot: hootRoot, projects: projects,
      resolveProject: resolveProject).map { source in
      let owner: BackendArrivalAppChats.Owner
      switch source.sourceId {
      case "flow": owner = .flow
      case "hoot": owner = .hootKnowledge
      case "knowledge": owner = .knowledge
      default: throw BackendCloudBrainAppChats.ArrivalFailure.invalidBinding
      }
      // The registered knowledge owner owns the complete project subtree, including assets and
      // historical originals. The legacy markdown display list is not a custody inventory.
      let complete = BackendCloudBrainFilesSource(sourceId: source.sourceId, root: source.root,
        include: owner == .knowledge ? ["*/**"] : source.include, exclude: source.exclude,
        optional: source.optional, projection: source.projection, project: source.project, modifiedAt: source.modifiedAt)
      return BackendArrivalAppChats.Root(owner: owner, source: complete, identify: { relative in
        let identity = try await identify(owner, complete.sourceId, relative)
        try identity.validate()
        if owner == .knowledge {
          guard let project = complete.project?(relative), identity.projectId == project.projectId,
            identity.rootId == project.rootId else { throw BackendCloudBrainAppChats.ArrivalFailure.invalidBinding }
        }
        return identity
      })
    }
  }
}
