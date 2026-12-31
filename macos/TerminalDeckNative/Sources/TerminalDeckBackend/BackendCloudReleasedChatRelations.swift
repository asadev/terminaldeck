import Foundation

/// What says which session a file on this Mac belongs to: the account's lists, this Mac's own list, and the uploader's
/// source paths and Bin marks. `cut` is made for the links; `look` says cheaply whether another cut would differ.
public struct BackendCloudReleasedChatRelations: Sendable {
  let rows: [BackendCloudSessionsRead.Row]
  let listed: [BackendCloudChats.Listed]
  let state: BackendCloudChatsUploader.State
  /// `rows`: the open sessions, then the earlier chats, as the service gave them.
  public init(rows: [BackendCloudSessionsRead.Row], listed: [BackendCloudChats.Listed], state: BackendCloudChatsUploader.State) {
    self.rows = rows; self.listed = listed; self.state = state
  }

  private var refsBySession: [String: String] {
    var refs: [String: String] = [:]
    for row in rows { if let id = row.sessionId, refs[id] == nil || row.mine == true { refs[id] = row.ref } }
    return refs
  }

  public func cut() -> BackendCloudReleasedChatCut {
    let refs = refsBySession
    var relationships: [BackendCloudReleasedChatCut.Relationship] = []
    func add(_ url: URL, recursive: Bool, session: String) {
      relationships.append(.init(path: url, recursive: recursive, session: session, ref: refs[session],
        binned: state.sessions[session]?.binned == true))
    }
    for entry in listed + state.archive.values.map(\.listed) {
      let session = entry.row.sessionId
      if let file = entry.source.raw {
        add(file, recursive: false, session: session)
        if file.pathExtension == "jsonl" { add(file.deletingPathExtension(), recursive: true, session: session) }
      }
      for file in entry.source.tools { add(file, recursive: false, session: session) }
      if let file = entry.source.snap {
        var root = file.deletingLastPathComponent()
        if root.lastPathComponent == "new-engine" { root.deleteLastPathComponent() }
        add(root, recursive: true, session: session)
      }
    }
    // The uploader keeps source paths after a tab closes, including sources already in its Bin.
    for (session, held) in state.sessions {
      for stream in held.streams.values {
        guard let path = stream.source else { continue }
        // Idle load (31 Dec): said to be a file, or the disk is asked about every one of them (thousands per cut).
        let file = URL(fileURLWithPath: path, isDirectory: false)
        add(file, recursive: false, session: session)
        if file.pathExtension == "jsonl" { add(file.deletingPathExtension(), recursive: true, session: session) }
      }
    }
    return .init(relationships: relationships)
  }

  /// Everything `cut` and the answer "is it listed" are made from, and nothing that changes with every message
  /// (times, sizes, states, names).
  struct Look: Equatable, Sendable {
    let refs: Set<String>
    let sessions: Set<String>
    let refsBySession: [String: String]
    let projects: [String: String]
    let binned: Set<String>
    /// Session id to its paths. A path counts differently as a history, a tool file or a saved app chat.
    let paths: [String: Set<String>]
  }
  var look: Look {
    var paths: [String: Set<String>] = [:]
    for entry in listed {
      let session = entry.row.sessionId, source = entry.source
      if let file = source.raw { paths[session, default: []].insert(file.path) }
      for file in source.tools { paths[session, default: []].insert("tool\n" + file.path) }
      if let file = source.snap { paths[session, default: []].insert("snap\n" + file.path) }
    }
    for entry in state.archive.values {
      paths[entry.row.sessionId, default: []].insert((entry.found.format == .appChat ? "snap\n" : "") + entry.found.path)
    }
    for (session, held) in state.sessions {
      for stream in held.streams.values { if let path = stream.source { paths[session, default: []].insert(path) } }
    }
    return .init(refs: Set(rows.map(\.ref)), sessions: Set(rows.compactMap(\.sessionId)), refsBySession: refsBySession,
      projects: Dictionary(rows.compactMap { row in row.project.map { (row.ref, $0.cloudRef) } }, uniquingKeysWith: { _, last in last }),
      binned: Set(state.sessions.filter(\.value.binned).keys), paths: paths)
  }
}
