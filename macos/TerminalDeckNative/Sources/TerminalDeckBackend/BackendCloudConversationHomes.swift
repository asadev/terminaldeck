import Foundation
import TerminalDeckNativeCore

public struct BackendCloudConversationHome: Sendable {
  /// The owner's stable identity for this home (for example `default`, `profile:<id>`, an account-login or agent-home id).
  /// It, not the directory, is what conversation identities are derived from.
  public let homeID: String
  public let profileID: String
  public let provider: CloudConversationProvider
  public let directory: URL
  public let branch: CloudConversationBranch?
  public init(homeID: String, profileID: String, provider: CloudConversationProvider, directory: URL, branch: CloudConversationBranch? = nil) {
    self.homeID = homeID; self.profileID = profileID; self.provider = provider; self.directory = directory; self.branch = branch
  }
  public init(profileID: String, provider: CloudConversationProvider, directory: URL) {
    self.init(homeID: profileID, profileID: profileID, provider: provider, directory: directory)
  }
}

/// First key given to a physical source wins and is kept when the home moves or another profile alias appears.
public struct BackendCloudConversationHomeKeyTable: Codable, Sendable, Equatable {
  public private(set) var keys: [String: String] = [:]
  public private(set) var order: [String: Int] = [:]
  public private(set) var next = 0
  public init() {}
  public mutating func key(provider: CloudConversationProvider, suffix: String, homeIDs: [String]) -> String {
    let names = homeIDs.sorted().map { provider.rawValue + "/" + suffix + "/" + $0 }
    let chosen = names.compactMap { keys[$0] }.min { (order[$0] ?? .max, $0) < (order[$1] ?? .max, $1) } ?? names[0]
    if order[chosen] == nil { order[chosen] = next; next += 1 }
    for name in names where keys[name] == nil { keys[name] = chosen }
    return chosen
  }
}

public enum BackendCloudConversationHomes {
  private struct Candidate {
    let provider: CloudConversationProvider
    let suffix: String
    let directory: URL
    let prefix: String
    let file: String?
    let homeIDs: [String]
    let profileIDs: [String]
    let branch: CloudConversationBranch?
  }
  /// Pure planner with an in-memory key table; `BackendCloudConversationHomeKeys` persists the table per account.
  public static func roots(_ homes: [BackendCloudConversationHome]) throws -> [CloudConversationRoot] {
    var table = BackendCloudConversationHomeKeyTable()
    return try roots(homes, keys: &table)
  }
  /// The caller supplies ALL default, inactive profile, account-login, agent, approved remote and continued-branch homes.
  /// Uses the existing Gemini home resolver; no caller paths are inferred from transcript folder names.
  public static func roots(_ homes: [BackendCloudConversationHome], keys: inout BackendCloudConversationHomeKeyTable) throws -> [CloudConversationRoot] {
    for home in homes {
      try CloudArrivalWire.stableId(home.homeID)
      try CloudArrivalWire.stableId(home.profileID)
      guard home.directory.isFileURL, home.directory.path.hasPrefix("/") else { throw CloudFailure.invalidRequest }
      if let branch = home.branch { _ = try CloudConversationBranch.parse(branch.value) }
    }
    var candidates: [Candidate] = []
    // A continued branch is always its own source, never merged with another home.
    let groups = Dictionary(grouping: homes) { $0.provider.rawValue + "\0" + $0.directory.standardizedFileURL.path + "\0" + ($0.branch == nil ? "" : $0.homeID) }
    for key in groups.keys.sorted() {
      let members = groups[key]!.sorted { $0.homeID < $1.homeID }
      let home = members[0]
      func add(_ suffix: String, directory: URL, prefix: String, file: String? = nil) {
        candidates.append(.init(provider: home.provider, suffix: suffix, directory: directory, prefix: prefix, file: file,
          homeIDs: members.map(\.homeID), profileIDs: members.map(\.profileID), branch: home.branch))
      }
      switch home.provider {
      case .claude:
        add("projects", directory: home.directory.appendingPathComponent("projects"), prefix: "projects")
        add("history", directory: home.directory, prefix: "", file: "history.jsonl")
      case .codex:
        for directory in ["sessions", "archived_sessions"] { add(directory, directory: home.directory.appendingPathComponent(directory), prefix: directory) }
        for name in ["history.jsonl", "session_index.jsonl"] { add(name, directory: home.directory, prefix: "", file: name) }
      case .gemini:
        for (index, path) in BackendTaskAgentTranscripts.geminiRoots(configDirectory: home.directory.path).enumerated() {
          add("tmp-\(index)", directory: URL(fileURLWithPath: path), prefix: index == 0 ? ".gemini/tmp" : ".cache/.gemini/tmp")
        }
      }
    }
    // Managed profiles may share an app-owned projects link. Resolve it only inside another explicitly approved home.
    // Keep every profile association while exporting one physical source once.
    let approved = Dictionary(grouping: homes, by: { $0.provider.rawValue }).mapValues { values in
      values.map { $0.directory.resolvingSymlinksInPath().standardizedFileURL.path }
    }
    var grouped: [String: [Candidate]] = [:]
    for candidate in candidates {
      let real = candidate.directory.resolvingSymlinksInPath().standardizedFileURL
      let allowed = (approved[candidate.provider.rawValue] ?? []).contains { real.path == $0 || NativeTranscriptPaths.isDescendant(real.path, of: $0) }
      let directory = allowed ? real : candidate.directory
      let key = candidate.provider.rawValue + "\0" + directory.path + "\0" + (candidate.file ?? "") + "\0" + (candidate.branch == nil ? "" : candidate.homeIDs.joined(separator: ","))
      grouped[key, default: []].append(.init(provider: candidate.provider, suffix: candidate.suffix, directory: directory, prefix: candidate.prefix,
        file: candidate.file, homeIDs: candidate.homeIDs, profileIDs: candidate.profileIDs, branch: candidate.branch))
    }
    var result: [CloudConversationRoot] = []
    for key in grouped.keys.sorted() {
      let values = grouped[key]!.sorted { ($0.suffix, $0.homeIDs.first ?? "") < ($1.suffix, $1.homeIDs.first ?? "") }, first = values[0]
      let stable = keys.key(provider: first.provider, suffix: first.suffix, homeIDs: Array(Set(values.flatMap(\.homeIDs))))
      let aliases = Array(Set(values.flatMap(\.profileIDs))).sorted()
      result.append(.init(sourceID: "conversation-" + (try CloudConversationIdentity.uuid(["conversation-source", stable])),
        profileID: aliases[0], provider: first.provider, directory: first.directory, relativePrefix: first.prefix,
        singleFile: first.file, aliasProfileIDs: aliases, branch: first.branch))
    }
    return result
  }
  public static func profileHomes(_ profiles: [BackendAccountProfile]) -> [BackendCloudConversationHome] {
    profiles.compactMap { profile in
      guard let provider = CloudConversationProvider(rawValue: profile.provider) else { return nil }
      return .init(homeID: "profile:" + profile.id, profileID: profile.id, provider: provider, directory: URL(fileURLWithPath: profile.configDir))
    }
  }
}

public extension BackendCloudConversationHomes {
  /// Supplied by the retained configuration owners at use time, including inactive profiles.
  /// Empty managed containers are proved by enumeration, never by an optional owner default.
  struct ArrivalSelection: Sendable {
    public let defaults: [BackendCloudConversationHome]
    public let profiles: [BackendAccountProfile]
    public let accountLogins: URL
    public let agents: URL
    public let approved: [BackendCloudConversationHome]
    public let resolve: @Sendable (URL) async throws -> [BackendCloudConversationHome]

    public init(defaults: [BackendCloudConversationHome], profiles: [BackendAccountProfile],
      accountLogins: URL, agents: URL, approved: [BackendCloudConversationHome],
      resolve: @escaping @Sendable (URL) async throws -> [BackendCloudConversationHome]) {
      self.defaults = defaults
      self.profiles = profiles
      self.accountLogins = accountLogins
      self.agents = agents
      self.approved = approved
      self.resolve = resolve
    }

    public func discover(keys: BackendCloudConversationHomeKeys,
      branches: BackendCloudConversationBranches) async throws -> BackendCloudConversationHomeInventory {
      try await BackendCloudConversationHomes.discover(defaultHomes: defaults, profiles: profiles,
        accountLoginsRoot: accountLogins, agentHomesRoot: agents, approvedRemoteHomes: approved,
        branches: branches, keys: keys, resolveOwnedHome: resolve)
    }
  }

  struct ArrivalCut: Sendable {
    public let inventory: BackendArrivalChats.Inventory
    public let evidence: [BackendArrivalDelegatedEvidence.Fact]
  }

  /// One uncapped metadata walk. Resolve/admit before reading a provider file; the legacy
  /// display scan is deliberately absent because its hints read unrelated and suppressed files.
  static func arrivalCut(_ inventory: BackendCloudConversationHomeInventory,
    admit: @Sendable (CloudConversationFile) async throws -> BackendArrivalChats.Source?,
    check: @Sendable () async throws -> Void) async throws -> ArrivalCut {
    try await check()
    guard !inventory.roots.isEmpty else { throw BackendArrivalChats.Failure.incompleteInventory }
    let cursor = try CloudConversationEnumerator(roots: inventory.roots)
    var sources: [BackendArrivalChats.Source] = []
    var failed = Set<String>()
    while let file = try await cursor.next() {
      try await check()
      do {
        guard let source = try await admit(file) else {
          // A local choice preserves known Cloud heads. It is not a complete empty partition.
          failed.insert(file.root.sourceID)
          continue
        }
        guard source.sourceId == file.root.sourceID, source.provider == file.root.provider,
          source.file.relativePath == file.relativePath, source.file.stamp == file.stamp,
          source.file.root.directory == file.root.directory, source.file.bytes == file.bytes,
          source.file.root.relativePrefix == file.root.relativePrefix,
          source.file.root.branch == file.root.branch else { throw BackendArrivalChats.Failure.invalidRecord }
        sources.append(source)
      } catch is CancellationError { throw CancellationError() }
      catch { failed.insert(file.root.sourceID) }
    }
    let completed = await cursor.completedSources()
    failed.formUnion(Set(inventory.roots.map(\.sourceID)).subtracting(completed))
    if !inventory.blockedSources.isEmpty { failed.formUnion(inventory.roots.map(\.sourceID)) }
    var evidence: [BackendArrivalDelegatedEvidence.Fact] = []
    for root in inventory.roots {
      if failed.contains(root.sourceID) {
        evidence.append(.init(sourceId: root.sourceID, kind: "chats", projectId: nil,
          coverage: .failed(code: "provider_home_incomplete")))
        continue
      }
      let rows = sources.filter { $0.sourceId == root.sourceID }
      // Project partitions come from the resolved identity owner, never encoded folder names.
      let projects = Set(rows.map { $0.workingDirectory.projectId })
      let partitions: [String?] = projects.isEmpty ? [nil] : projects.sorted { ($0 ?? "") < ($1 ?? "") }
      for project in partitions {
        let selected = rows.filter { $0.workingDirectory.projectId == project }
        var bytes: Int64 = 0
        var leaves: [String] = []
        for source in selected {
          guard let original = source.original else { throw BackendArrivalChats.Failure.invalidRecord }
          let (sum, overflow) = bytes.addingReportingOverflow(original.byteLength)
          guard !overflow else { throw BackendArrivalChats.Failure.invalidRange }
          bytes = sum
          leaves.append(CloudSyncBytes.hash(try CloudWire.canonical([
            source.recordId, original.versionId, String(original.byteLength), original.rawSha256
          ])))
        }
        evidence.append(.init(sourceId: root.sourceID, kind: "chats", projectId: project,
          coverage: .complete(items: Int64(selected.count), bytes: bytes,
            root: CloudSyncBytes.hash(try CloudWire.canonical(leaves.sorted())))))
      }
    }
    try BackendArrivalDelegatedEvidence.validate(evidence, expectedSourceIds: Set(inventory.roots.map(\.sourceID)))
    try await check()
    return .init(inventory: .init(sources: sources, complete: failed.isEmpty), evidence: evidence)
  }
}

/// The per-account home key table. Written only when a new home or alias first appears.
public actor BackendCloudConversationHomeKeys {
  public nonisolated let subjectHash: String
  private let persistence: BackendTaskPersistence
  private var table: BackendCloudConversationHomeKeyTable?
  public init(directory: URL, subjectHash: String) throws {
    try BackendCloudConversationAccount.check(directory, subjectHash: subjectHash)
    self.subjectHash = subjectHash
    persistence = try .init(directory: directory, ownership: .exclusive)
  }
  public func roots(_ homes: [BackendCloudConversationHome]) throws -> [CloudConversationRoot] {
    var current: BackendCloudConversationHomeKeyTable
    if let table { current = table }
    else if let bytes = try persistence.readOwnedBytes("home-keys.json", maximumBytes: 16 * 1024 * 1024) {
      current = try JSONDecoder().decode(BackendCloudConversationHomeKeyTable.self, from: bytes)
    } else { current = .init() }
    let before = current
    let roots = try BackendCloudConversationHomes.roots(homes, keys: &current)
    if current != before {
      try BackendArrivalW4AI.withCurrentOwnerMutation {
        let bytes = try JSONEncoder().encode(current)
        try persistence.writeBytes("home-keys.json", data: bytes)
        guard try persistence.readOwnedBytes("home-keys.json", maximumBytes: bytes.count) == bytes else {
          throw CloudFailure.checksumMismatch
        }
      }
    }
    table = current
    return roots
  }
}

public struct BackendCloudConversationHomeInventory: Sendable {
  public let homes: [BackendCloudConversationHome]
  public let roots: [CloudConversationRoot]
  public let blockedSources: [String]
}

public extension BackendCloudConversationHomes {
  /// The home owner classifies each managed directory; filenames never guess an account's provider.
  /// Every child is visited, including inactive accounts. Unresolved/unreadable children block coverage.
  /// Continued-conversation branch homes from this account's registry are always included.
  static func discover(defaultHomes: [BackendCloudConversationHome], profiles: [BackendAccountProfile],
                       accountLoginsRoot: URL, agentHomesRoot: URL, approvedRemoteHomes: [BackendCloudConversationHome],
                       branches: BackendCloudConversationBranches? = nil, keys: BackendCloudConversationHomeKeys? = nil,
                       resolveOwnedHome: @Sendable (URL) async throws -> [BackendCloudConversationHome]) async throws -> BackendCloudConversationHomeInventory {
    var homes = defaultHomes + profileHomes(profiles) + approvedRemoteHomes
    var blocked: [String] = []
    for container in [accountLoginsRoot, agentHomesRoot] {
      let errors = BackendCloudConversationInventoryErrors()
      var directory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: container.path, isDirectory: &directory), directory.boolValue,
            (try? container.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
            let cursor = FileManager.default.enumerator(at: container,
              includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsSubdirectoryDescendants], errorHandler: { _, _ in errors.record(); return true }) else {
        blocked.append("A managed-home container is absent or unreadable."); continue
      }
      while let entry = cursor.nextObject() as? URL {
        try Task.checkCancellation()
        do {
          let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
          if values.isSymbolicLink == true { blocked.append("A managed-home link requires explicit owner approval."); continue }
          guard values.isDirectory == true else { continue }
          let resolved = try await resolveOwnedHome(entry)
          guard !resolved.isEmpty, resolved.allSatisfy({ $0.directory.standardizedFileURL == entry.standardizedFileURL ||
            NativeTranscriptPaths.isDescendant($0.directory.standardizedFileURL.path, of: entry.standardizedFileURL.path) }) else {
            blocked.append("A managed home has no resolved provider owner."); continue
          }
          homes += resolved
        } catch is CancellationError { throw CancellationError() }
        catch { blocked.append("A managed home could not be resolved completely.") }
      }
      if errors.failed { blocked.append("A managed-home directory could not be fully enumerated.") }
    }
    if let branches { homes += try await branches.homes() }
    // A repeated owner entry is the same source; distinct profiles retain their association even on a shared home.
    var seen = Set<String>()
    homes = homes.filter { seen.insert($0.provider.rawValue + "\0" + $0.homeID + "\0" + $0.profileID + "\0" + $0.directory.standardizedFileURL.path).inserted }
    if homes.isEmpty { blocked.append("No approved provider homes were exported.") }
    for home in homes where home.provider == .codex && home.branch == nil {
      do {
        let names = try FileManager.default.contentsOfDirectory(atPath: home.directory.path)
        if names.contains(where: { $0.hasPrefix("state_") && $0.hasSuffix(".sqlite") }) {
          blocked.append("Codex database metadata needs a logical database adapter; the database was not copied.")
        }
      } catch { blocked.append("A Codex home could not be inventoried.") }
    }
    let planned: [CloudConversationRoot]
    if let keys { planned = try await keys.roots(homes) } else { planned = try Self.roots(homes) }
    return .init(homes: homes, roots: planned, blockedSources: Array(Set(blocked)).sorted())
  }
}

private final class BackendCloudConversationInventoryErrors: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  func record() { lock.withLock { value = true } }
  var failed: Bool { lock.withLock { value } }
}

public extension BackendCloudConversationHomes {
  /// Arrival uses exactly the same stable home keys and physical-root deduplication as conversations.
  /// The supplied defaults are explicit; all profiles (including inactive ones) and owner-approved
  /// login/agent/continued homes are retained. No directory names are used to guess a provider.
  static func arrivalRoots(defaultHomes: [BackendCloudConversationHome], profiles: [BackendAccountProfile],
                           additionalHomes: [BackendCloudConversationHome],
                           keys: inout BackendCloudConversationHomeKeyTable) throws -> [CloudConversationRoot] {
    try roots(defaultHomes + profileHomes(profiles) + additionalHomes, keys: &keys)
  }

  /// Raw coverage is the uncapped conversation enumerator, NOT the earlier-chat UI scan. The latter
  /// supplies existing display hints only; its file limit, helper-thread filter and missing Gemini cwd
  /// cannot erase any source. Resolution uses the project's existing identity/root owner. No session
  /// folder becomes a project here, and no Bin/version keeper is ever passed as a root.
  static func arrivalInventory(_ inventory: BackendCloudConversationHomeInventory,
    knownNames: [String: String] = [:],
    admission: @Sendable (CloudConversationFile) async throws -> BackendArrivalChats.CaptureDisposition,
    resolve: @Sendable (CloudConversationFile, BackendCloudChatsArchive.Found?) async throws -> BackendArrivalChats.Source
  ) async throws -> BackendArrivalChats.Inventory {
    guard !inventory.roots.isEmpty else { return .init(sources: [], complete: false) }
    let enumerator = try CloudConversationEnumerator(roots: inventory.roots)
    var files: [CloudConversationFile] = []
    var allAdmitted = true
    var complete = inventory.blockedSources.isEmpty
    while let file = try await enumerator.next() {
      try Task.checkCancellation()
      do {
        switch try await admission(file) {
        case .active: files.append(file)
        case .keepPublished, .withheld: allAdmitted = false
        }
      } catch is CancellationError { throw CancellationError() }
      catch {
        complete = false
        allAdmitted = false
      }
    }
    // The legacy display scan reads heads. Never call it across a suppressed local copy; hints
    // are optional, so a per-file mark simply uses the identity owner without these display hints.
    let hints = allAdmitted && complete ? BackendCloudChatsArchive.scan(homes: inventory.homes.map(\.directory), chats: nil,
      skip: [], knownNames: knownNames) : []
    let byPath = Dictionary(hints.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    var sources: [BackendArrivalChats.Source] = []
    for file in files {
      try Task.checkCancellation()
      do {
        let source = try await resolve(file, byPath[file.root.directory.appendingPathComponent(file.relativePath).path])
        guard source.file.root.sourceID == file.root.sourceID, source.file.relativePath == file.relativePath,
              source.file.stamp == file.stamp, source.file.bytes == file.bytes,
              source.file.root.directory == file.root.directory, source.file.root.provider == file.root.provider else { throw BackendArrivalChats.Failure.invalidRecord }
        sources.append(source)
      } catch is CancellationError { throw CancellationError() }
      catch { complete = false }
    }
    // Legacy coverage intentionally refuses an empty conversation source; v2 instead permits an
    // explicitly enumerated zero. completedSources still excludes missing/unreadable/symlinked roots.
    let completed = await enumerator.completedSources()
    complete = complete && completed == Set(inventory.roots.map(\.sourceID))
    return .init(sources: sources, complete: complete)
  }

  /// Native layout is derived from the declared provider root, not from a filename date/hash guess.
  /// Conversation and project identities must already have been resolved by their existing owners.
  static func arrivalSource(file: CloudConversationFile, homeId: String, conversationId: String,
                            workingDirectory: PortablePath, links: [String] = [], name: String = "Chat", codexStartedAt: Int64? = nil,
                            original: BackendArrivalChats.Original? = nil) throws -> BackendArrivalChats.Source {
    let components = file.relativePath.split(separator: "/").map(String.init)
    guard !components.isEmpty, CloudConversationEnumerator.safeRelative(file.relativePath) else {
      throw BackendArrivalChats.Failure.invalidRecord
    }
    let layout: String
    let format: BackendArrivalChatPaths.Format
    switch file.root.provider {
    case .claude:
      if file.root.singleFile == "history.jsonl" {
        layout = "history.jsonl"
        format = .claudeHistoryJSONL
      } else {
        guard file.root.relativePrefix == "projects", components.count >= 2 else { throw BackendArrivalChats.Failure.invalidRecord }
        layout = components.dropFirst().joined(separator: "/")
        if layout == "sessions-index.json" { format = .claudeIndexJSON }
        else { format = layout.hasSuffix(".jsonl") ? .claudeJSONL : .opaque }
      }
    case .codex:
      if let single = file.root.singleFile {
        guard ["history.jsonl", "session_index.jsonl"].contains(single) else { throw BackendArrivalChats.Failure.invalidRecord }
        layout = single
        format = .codexIndexJSONL
      } else {
        guard ["sessions", "archived_sessions"].contains(file.root.relativePrefix) else { throw BackendArrivalChats.Failure.invalidRecord }
        if file.root.relativePrefix == "archived_sessions", file.relativePath.hasSuffix(".jsonl") {
          guard let codexStartedAt else { throw BackendArrivalChatPaths.Failure.unsupportedMetadata }
          layout = try BackendArrivalChatPaths.codexArchiveLayout(fileName: components.last ?? "", conversationId: conversationId, startedAt: codexStartedAt)
        } else { layout = file.root.relativePrefix + "/" + file.relativePath }
        format = layout.hasSuffix(".jsonl") ? .codexJSONL : .opaque
      }
    case .gemini:
      guard components.count >= 2 else { throw BackendArrivalChats.Failure.invalidRecord }
      layout = components.dropFirst().joined(separator: "/")
      if layout.hasSuffix(".jsonl") { format = .geminiJSONL }
      else if layout.hasSuffix(".json") && components.contains("chats") { format = .geminiJSON }
      else { format = .opaque }
    }
    let primary = (format == .claudeJSONL && layout == conversationId + ".jsonl") ||
      format == .codexJSONL || format == .geminiJSON || format == .geminiJSONL
    let identity = try CloudConversationIdentity.uuid(["arrival-chat-file-2", file.root.provider.rawValue, homeId,
      conversationId, primary ? "conversation" : layout])
    return .init(recordId: identity, homeId: homeId, file: file, conversationId: conversationId,
      workingDirectory: workingDirectory, format: format, layout: layout, links: links, name: name, original: original)
  }
}
