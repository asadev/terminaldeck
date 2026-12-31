import Foundation
import TerminalDeckNativeCore

/// Local roots for the released file owner. The retained registry supplies stable root ids.
/// New secondary roots get real local folders once; a later hand removal is never repaired by sync.
public actor BackendCloudProjectFolderRoots {
  private struct Saved: Codable {
    var primary: [String: String] = [:]
    var extra: [String: String] = [:]
    /// Extra folders the project list has not taken yet. Optional: a file written before this key still reads.
    var unlisted: [String]?
  }
  private let registry: BackendPROJRegistry
  private let folders: BackendProjectFolders?
  private let file: URL
  private let preferred: @Sendable () -> [String: String]
  private let protected: [String]
  private var saved: Saved
  /// Waiting folders the log has named: one line when the listing first fails, one when it has gone through.
  private var said: Set<String>
  public init(registry: BackendPROJRegistry, folders: BackendProjectFolders?, file: URL, preferred: @escaping @Sendable () -> [String: String] = { [:] }, protected: [String] = []) {
    self.registry = registry; self.folders = folders; self.file = file; self.preferred = preferred; self.protected = protected
    saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
    said = Set(saved.unlisted ?? [])
  }
  public static func key(project: String, root: String) -> String {
    CloudProjectFoldersRules.key(projectId: project) + "-r" + root.lowercased()
  }
  public nonisolated static func bootPlaces(projects: [PROJProject], roots: [String: URL]) -> [BackendCloudBootFilesPlace] {
    var places: [BackendCloudBootFilesPlace] = []
    for project in projects where project.id != PROJProjects.independentID {
      let primary = CloudProjectFoldersRules.key(projectId: project.id)
      if let root = roots[primary] { places.append(.init(kind: .project, identity: project.id, root: root, chosen: true)) }
      for (key, root) in roots.sorted(by: { $0.key < $1.key }) where key.hasPrefix(primary + "-r") {
        let rootID = String(key.dropFirst(19))
        places.append(.init(kind: .project, identity: rootID, root: root, chosen: true, projectID: project.id, rootID: rootID))
      }
    }
    return places
  }
  public func roots() async throws -> [String: URL] {
    let projects = try await registry.projects().filter { $0.id != PROJProjects.independentID }
    let registered = try await registry.cloudProjectRoots()
    var result: [String: URL] = [:]
    for project in projects {
      let roots = registered.filter { root in
        guard root.projectID == project.id else { return false }
        return folders?.refusal(root.path) == nil && BackendProjectFolders.refusal(root.path, protected: protected) == nil
      }.sorted { $0.rootID < $1.rootID }
      guard !roots.isEmpty else { continue }
      let primary = roots.first { $0.path == preferred()[project.id] } ?? roots.first { $0.rootID == saved.primary[project.id] } ?? roots[0]
      saved.primary[project.id] = primary.rootID
      let mainKey = CloudProjectFoldersRules.key(projectId: project.id)
      result[mainKey] = URL(fileURLWithPath: primary.path)
      let imported = saved.extra.filter { $0.value == project.id }
      for root in roots where root.rootID != primary.rootID {
        let url = URL(fileURLWithPath: root.path)
        let remembered = imported.keys.first { extraURL(primary: primary.path, key: $0).standardizedFileURL == url.standardizedFileURL }
        result[remembered ?? Self.key(project: project.id, root: root.rootID)] = url
      }
      for key in imported.keys { result[key] = extraURL(primary: primary.path, key: key) }
      for key in saved.unlisted ?? [] where imported[key] != nil {
        await list(key, project: project.id, target: extraURL(primary: primary.path, key: key))
      }
    }
    try save()
    return result
  }
  private func extraURL(primary: String, key: String) -> URL {
    URL(fileURLWithPath: primary, isDirectory: true).appendingPathComponent(".terminaldeck/roots/" + String(key.dropFirst(19)), isDirectory: true)
  }
  public func resolve(_ keys: [String]) async throws -> [String: URL] {
    var mapped = try await roots()
    for key in Set(keys).sorted() where mapped[key] == nil {
      guard key.count == 55, CloudProjectFoldersRules.refusal(key + "/file") == nil,
        let rootID = UUID(uuidString: String(key.dropFirst(19)))?.uuidString.lowercased(),
        let project = try await registry.projects().first(where: { CloudProjectFoldersRules.key(projectId: $0.id) == String(key.prefix(17)) }) else { continue }
      if project.folders.isEmpty { await folders?.placeMissing() }
      mapped = try await roots()
      guard let primary = mapped[String(key.prefix(17))], CloudProjectFoldersRules.realFolder(primary) else { continue }
      let target = extraURL(primary: primary.path, key: key)
      if saved.extra[key] == nil {
        guard CloudFolderDisk.parents(primary, ".terminaldeck/roots/" + rootID + "/file", make: true) == .ready else { throw CloudFailure.unsafeConfiguration }
        saved.extra[key] = project.id
        saved.unlisted = ((saved.unlisted ?? []) + [key]).sorted()
        try save()
        await list(key, project: project.id, target: target)
        // Fails open: the files go on, and the next look writes this note again.
        try? save()
      }
      mapped[key] = target
    }
    return mapped
  }
  /// SV2 (31 Dec): the project lists an extra folder that arrived. A save the list refuses (a full disk, the list busy)
  /// never stops the folder's files: it stays noted in `unlisted`, and every look (`roots`) tries again until it is done.
  /// Once listed, a folder he takes off the project stays off.
  private func list(_ key: String, project: String, target: URL) async {
    guard CloudProjectFoldersRules.realFolder(target) else { return }
    do {
      guard var current = try await registry.projects().first(where: { $0.id == project }) else { return }
      if !current.folders.contains(target.path) {
        current.folders.append(target.path)
        _ = try await registry.save(current)
      }
    } catch {
      if said.insert(key).inserted {
        CloudSyncDiagnostics.shared.info("project folders: project " + project + " could not list its extra folder " + target.lastPathComponent
          + " (" + String(describing: error) + "); its files still arrive, and the listing is tried again at every look")
      }
      return
    }
    let left = (saved.unlisted ?? []).filter { $0 != key }
    saved.unlisted = left.isEmpty ? nil : left
    if said.remove(key) != nil {
      CloudSyncDiagnostics.shared.info("project folders: project " + project + " now lists its extra folder " + target.lastPathComponent)
    }
  }
  private func save() throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes = try encoder.encode(saved)
    if (try? Data(contentsOf: file)) == bytes { return }
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try bytes.write(to: file, options: .atomic)
  }
}
