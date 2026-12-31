import Foundation
import TerminalDeckNativeCore

/// `memory.briefing` gives a caller with no lasting memory a summary of where Hoot stands: every project with its lead, its open "where we are" topics, what its sessions do now, the newest
/// decisions, results and open items, and his newest corrections in his own words. With `project`, one project deeper.
/// With `since` (the cursor the last answer returned), only what changed after it.
///
/// Read from the store only (the database and the kept note texts): never the meaning model, never a helper AI, so it
/// answers in a moment. At most `limit` characters per answer, with a `more` cursor for everything that did not fit.
/// Plain text a person could read: no file paths, ids or sizes.
public enum DeckMemoryBriefing {
  public static let toolID = "memory.briefing"
  public static let wireName = "memory_briefing"
  public static let title = "Brief me on every project"
  /// Characters per answer. Claude allows about 150,000 per result; a briefing stays far below.
  public static let limit = 20_000
  /// The whole read; past it the caller is told to try again.
  static let seconds: Double = 10

  public struct Answer: Sendable, Equatable {
    public var text: String
    /// Pass as `since` next time: only what changed after this moment comes back.
    public var next: String
    /// Pass as `more` (with the same project and since) for the rest of a cut answer. nil = nothing was cut.
    public var more: String?
  }

  // MARK: The tool

  static let description = "Call first in any conversation about the person's projects, before answering or advising: it says what is going on now. Without arguments: every project with its lead, its open \"where we are\" topics, what its sessions are doing, the newest decisions, results and open items, and the person's newest corrections in their own words. project (a name): that project deeper (its rules in short, full topics, notes by kind, who works on what). since (the cursor the last answer gave): only what changed after it, small enough to check every hour. Plain text, newest first within each section, at most 20,000 characters; finish any more pages before using next. Continuations expire after 15 minutes. Use memory_search for anything older."
  static let schema = #"{"type":"object","properties":{"project":{"type":"string","description":"A project's name. Leave out for every project."},"since":{"type":"string","description":"The next cursor of an earlier answer (an ISO time). Only what changed after it comes back."},"more":{"type":"string","description":"The more cursor of a cut answer; pass the same project and since with it."}},"additionalProperties":false}"#

  public static func definitions(access: BackendDeckToolsAppAccess) throws -> [BackendDeckToolsDefinition] {
    typealias K = BackendDeckToolsAppKit
    let tool = try BackendMCPTool(id: toolID, wireName: wireName, description: description,
                   inputSchema: NativeRPCValue.parseJSON(Data(schema.utf8)), tier: .read, advertised: false)
    return [BackendDeckToolsDefinition(spec: tool, title: title, index: description) { context, args in
      do {
        guard args.fields != nil else { throw BackendDeckToolsArgs.bad("arguments must be an object") }
        guard context.allowedTiers.contains(.read) else { throw K.refused("This caller is not permitted to use that tool.") }
        if context.cancellation.isCancelled { throw CancellationError() }
        try BackendDeckCoreCatalogueSchema.check(schema: tool.inputSchema, arguments: args)
        guard DeckMemory.isReady else { throw K.unavailable("Memory") }
        let caller = try await DeckMemoryTools.caller(access, context)
        let project = try K.optStr(args, "project", trimmed: true)
        let sinceText = try K.optStr(args, "since", trimmed: true), more = try K.optStr(args, "more", trimmed: true)
        let since = try sinceText.map { text -> Date in
          guard let date = DeckMemoryFiles.date(text) else { throw BackendDeckToolsArgs.bad("since must be the next cursor of an earlier answer (an ISO time, like 2026-12-16T09:30:00Z)") }
          return date
        }
        // A session reads its own project only; Hoot and AI apps with a key read every project.
        var only: String?
        if caller.projects != nil {
          // A key limited to some folders reads the projects in them, one briefing at a time.
          only = try keyProject(project, caller)
        } else if !caller.seesAll {
          guard let own = caller.stamp.project else {
            throw K.refused("This session belongs to no project, so there is no project briefing for it. Read your seat with memory_card_read and memory_board_read.")
          }
          only = own
        }
        let scope = only
        let safe = K.object([("project", project.map(NativeRPCValue.string) ?? .missing), ("since", sinceText.map(NativeRPCValue.string) ?? .missing),
                  ("more", .bool(more != nil))])
        try await access.authorize(context, toolID, safe, .read, project.map { "Read the briefing on \($0)" } ?? "Read the briefing on every project", false)
        if context.cancellation.isCancelled { throw CancellationError() }
        let store = DeckMemory.store, now = Date(timeIntervalSince1970: access.now() / 1000), share = caller.kind != .local
        let built = await BackendMCPCallBudget.within(seconds) { () async -> Result<Answer, any Error> in
          do { return .success(try await build(store, project: project, since: since, more: more, now: now, only: scope, share: share)) }
          catch { return .failure(error) }
        }
        guard let built else {
          return BackendDeckToolsMachinesFactory.failureReply(NativeRPCError(code: "busy", message: "The memory is busy on this Mac just now. Try memory_briefing again in a minute."))
        }
        let answer = try built.get()
        try await access.record(context, toolID, safe, K.object([("characters", K.n(answer.text.count)), ("cut", .bool(answer.more != nil))]))
        return reply(answer)
      } catch is CancellationError { throw CancellationError() }
      catch let error as DeckMemoryError {
        return BackendDeckToolsMachinesFactory.failureReply(NativeRPCError(code: error.code == .notFound ? "not-found" : "memory", message: error.message))
      }
      catch { return BackendDeckToolsMachinesFactory.failureReply(error) }
    }]
  }

  /// The one project a folder-limited key asked for, by its name or its id. With a single project it needs no name.
  static func keyProject(_ wanted: String?, _ caller: DeckMemoryTools.Caller) throws -> String {
    let mine = caller.projects ?? []
    guard let wanted else {
      if mine.count == 1, let one = mine.first { return one }
      throw BackendDeckToolsArgs.bad("Pass project. This key's projects: " + mine.sorted().joined(separator: ", ") + ".")
    }
    let named = BackendAgentDoorTools.projectsNamed(wanted, in: PROJProjects.defaults).map { DeckMemoryOwner.folderName($0.id) }
    guard let id = (mine.contains(wanted) ? [wanted] : named.filter(mine.contains)).first else { throw DeckMemoryTools.outside(caller) }
    return id
  }

  static func reply(_ answer: Answer) -> BackendMCPToolReply {
    // The production policy prefers structuredContent over text. Keeping only cursors
    // there would silently drop the entire briefing when called through the key door.
    BackendMCPToolReply(content: [.object([.init("type", .string("text")), .init("text", .string(answer.text))])])
  }

  // MARK: The answer

  /// One item of an answer. Large topics continue across pages; ordinary items stay whole.
  struct Block: Sendable {
    var heading: String
    var text: String
  }
  struct Project: Sendable {
    var id: String
    var name: String
    var displayName: String
    var lead: String?
    /// The seats that belong to it (its shared space, its lead, its roles).
    var seats: [DeckMemoryOwner]
    var heading: String { "## " + name + " · lead: " + (lead ?? "not named yet") }
  }

  /// `only`: the one project a session may read (nil = every project). `share`: take private parts and secrets out
  /// (every caller but Hoot). `now`: the completed-second watermark becomes the next cursor.
  public static func build(_ memory: any DeckMemoryStoring, project wanted: String?, since: Date?, more: String?, now: Date,
              only: String? = nil, share: Bool = true) async throws -> Answer {
    // Files stamp topics to seconds. Read only completed seconds so a save later in the
    // current second cannot fall behind the cursor. At most two seconds of fresh work waits.
    let asOf = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - 1)
    if let since, since > asOf { throw BackendDeckToolsArgs.bad("since must be a cursor from an earlier briefing") }
    let scope = Scope(project: wanted, since: since, only: only, share: share)
    if let more {
      let parts = more.split(separator: "~").map(String.init)
      guard parts.count == 3, let index = Int(parts[1]), index >= 0, let character = Int(parts[2]), character >= 0,
         let snapshot = await pages.read(parts[0], scope: scope, now: now), index < snapshot.blocks.count,
         character < snapshot.blocks[index].text.count else {
        throw BackendDeckToolsArgs.bad("This more cursor expired or belongs to a different briefing. Start a fresh briefing with the same since.")
      }
      return page(head: snapshot.head + " · continued", blocks: snapshot.blocks, empty: nil, tail: snapshot.tail,
            asOf: snapshot.next, pageKey: parts[0], offset: index, character: character, limit: Self.limit)
    }
    let owners = try await memory.owners()
    let text = Words(share: share)
    let names = Dictionary(owners.map { ($0.owner.key, text.line($0.name, most: 100)) }, uniquingKeysWith: { first, _ in first })
    let registry = PROJProjects.defaults
    let allProjects: [Project] = owners.compactMap { info in
      guard case .project(let id) = info.owner else { return nil }
      // Memory can retain an older card title after the person renames the project.
      let displayName = registry.first { $0.id == id }?.name ?? info.name
      let heading = text.line(displayName, most: 100)
      return Project(id: id, name: heading.isEmpty ? "Unnamed project" : heading, displayName: displayName,
                     lead: names[DeckMemoryOwner.lead(id).key], seats: owners.map(\.owner).filter { $0.projectID == id })
    }
    let onlyID = only.map(DeckMemoryOwner.folderName)
    let projects = allProjects.filter { onlyID == nil || $0.id == onlyID }
    var focus: Project?
    if let wanted {
      let named = BackendAgentDoorTools.projectsNamed(wanted, in: registry.filter { $0.id != PROJProjects.independentID })
      if named.count == 1, let project = named.first, onlyID == nil || onlyID == project.id {
        // A registered project can have a lead before its first memory card.
        focus = allProjects.first { $0.id == project.id } ?? Project(id: project.id,
          name: text.line(project.name, most: 100), displayName: project.name,
          lead: AGTSeats.lead(of: project).map { text.line($0.name, most: 100) }, seats: [])
      } else if named.isEmpty, let found = find(wanted, in: allProjects), onlyID == nil || found.id == onlyID {
        focus = found
      } else {
        if only != nil { throw BackendDeckToolsAppKit.refused("A session reads its own project's briefing only. Leave project out.") }
        let known = projects.map(\.name).sorted().joined(separator: ", ")
        throw BackendDeckToolsArgs.bad("There is no unique project called \(text.line(wanted)) in memory." + (known.isEmpty ? "" : " Projects: " + known + "."))
      }
    } else if only != nil {
      focus = projects.first
    }
    let blocks: [Block]
    // A session whose project keeps no memory yet gets nothing, never the other projects.
    if (only != nil && focus == nil) || (focus.map { project in !allProjects.contains { $0.id == project.id } } ?? false) {
      blocks = []
    } else if let since {
      blocks = try await changes(memory, since: since, asOf: asOf, projects: focus.map { [$0] } ?? projects, everyProject: focus == nil,
                   names: names, text: text, general: only == nil)
    } else if let focus {
      blocks = try await deep(memory, focus, asOf: asOf, names: names, text: text, general: only == nil)
    } else {
      blocks = try await overview(memory, projects: projects, asOf: asOf, names: names, text: text)
    }
    let next = DeckMemoryFiles.stamp(asOf)
    var head = "Project briefing · " + (focus.map { $0.name + " · lead: " + ($0.lead ?? "not named yet") } ?? "every project") + " · as of " + text.when(asOf)
    if let since { head += " · what changed since " + text.when(since) }
    var empty: String?
    if blocks.isEmpty {
      empty = since == nil ? "Nothing is kept in memory for this yet." : "Nothing changed since " + text.when(since!) + "."
    }
    let tail = "Next check: call memory_briefing with since=\"\(next)\" to get only what changed after this. Anything older: memory_search."
    let key = UUID().uuidString
    let answer = page(head: head, blocks: blocks, empty: empty, tail: tail, asOf: next, pageKey: key,
             offset: 0, limit: Self.limit)
    if answer.more != nil {
      await pages.keep(key, snapshot: .init(scope: scope, head: head, blocks: blocks, tail: tail, next: next, at: now))
    }
    return answer
  }

  /// Whole items where possible. An unusually large topic continues at a character offset:
  /// no tail is thrown away just because one topic is larger than a page.
  static func page(head: String, blocks: [Block], empty: String?, tail: String, asOf: String, pageKey: String,
          offset: Int, character: Int = 0, limit: Int) -> Answer {
    func moreLine(_ cursor: String) -> String {
      "More: call memory_briefing with the same project and since, and more=\"\(cursor)\". Finish these pages before using next."
    }
    let reserve = head.count + tail.count + moreLine("\(pageKey)~\(blocks.count)~\(Int.max)").count + 12
    let room = max(0, limit - reserve)
    var body = "", heading: String?, index = offset, start = character
    while index < blocks.count {
      let block = blocks[index]
      let prefix = (heading == block.heading ? "" : block.heading + "\n") + (start > 0 ? "(continued)\n" : "")
      let rest = String(block.text.dropFirst(start))
      let separator = body.isEmpty ? "" : "\n\n"
      let available = room - body.count - separator.count - prefix.count
      if rest.count > available {
        if !body.isEmpty { break }
        guard available > 0 else { break }
        body += prefix + String(rest.prefix(available))
        start += available
        break
      }
      body += separator + prefix + rest
      heading = block.heading; index += 1; start = 0
    }
    let more = index < blocks.count ? "\(pageKey)~\(index)~\(start)" : nil
    let parts = [head, body.isEmpty ? (empty ?? "Nothing more after the earlier pages.") : body]
      + (more.map { [moreLine($0)] } ?? []) + [tail]
    return .init(text: parts.joined(separator: "\n\n"), next: asOf, more: more)
  }

  struct Scope: Sendable, Equatable {
    var project: String?
    var since: Date?
    var only: String?
    var share: Bool
  }
  struct Snapshot: Sendable {
    var scope: Scope
    var head: String
    var blocks: [Block]
    var tail: String
    var next: String
    var at: Date
  }
  /// Continuations read the same material even if a lead edits a topic between pages.
  /// Ephemeral, bounded, with no timer, disk write or caller session to maintain.
  actor Pages {
    private var kept: [String: Snapshot] = [:]
    func keep(_ key: String, snapshot: Snapshot) {
      kept = kept.filter { snapshot.at.timeIntervalSince($0.value.at) < 900 }
      if kept.count >= 8, let oldest = kept.min(by: { $0.value.at < $1.value.at })?.key { kept.removeValue(forKey: oldest) }
      kept[key] = snapshot
    }
    func read(_ key: String, scope: Scope, now: Date) -> Snapshot? {
      guard let found = kept[key], found.scope == scope, now.timeIntervalSince(found.at) < 900 else { return nil }
      return found
    }
  }
  static let pages = Pages()

  static func find(_ wanted: String, in projects: [Project]) -> Project? {
    let exact = projects.filter { $0.displayName == wanted }
    if !exact.isEmpty { return exact.count == 1 ? exact.first : nil }

    let key = DeckMemoryOwner.slug(wanted), lower = wanted.lowercased()
    let normalized = projects.filter { $0.displayName.lowercased() == lower || $0.id == key || DeckMemoryOwner.slug($0.displayName) == key }
    if !normalized.isEmpty { return normalized.count == 1 ? normalized.first : nil }

    let close = projects.filter { $0.displayName.lowercased().contains(lower) || $0.id.contains(key) }
    return close.count == 1 ? close.first : nil
  }

  // MARK: Every project

  static let workTypes: [DeckMemoryNoteType] = [.decision, .result, .openItem]

  static func overview(_ memory: any DeckMemoryStoring, projects: [Project], asOf: Date, names: [String: String], text: Words) async throws -> [Block] {
    var blocks: [Block] = []
    let card = try await memory.assembledCard(.hoot)
    if !card.topRules.isEmpty {
      blocks.append(.init(heading: "## The person's top rules", text: card.topRules.map(text.clean).joined(separator: "\n")))
    }
    for note in try await personNotes(memory, asOf: asOf, project: nil, everyProject: true).prefix(8) {
      blocks.append(.init(heading: "## His newest corrections, in his own words", text: text.personLine(note)))
    }
    let rows = try await readBoard(memory, project: nil, asOf: asOf)
    // Hoot's own: work across projects.
    var hoot: [String] = []
    let hootTopics = try await readTopics(memory, .hoot, asOf: asOf)
    if !hootTopics.isEmpty { hoot.append("Where we are:\n" + hootTopics.map(text.topicLine).joined(separator: "\n")) }
    let hootRows = rows.filter { $0.labels.project == nil }
    if !hootRows.isEmpty { hoot.append("Sessions now:\n" + hootRows.map { text.rowLine($0, names: names) }.joined(separator: "\n")) }
    let hootNotes = try await latestWork(memory, owner: .hoot, asOf: asOf)
    if !hootNotes.isEmpty { hoot.append("Newest (up to two decisions, results and open items each):\n" + hootNotes.map { text.noteLine($0, withKind: true) }.joined(separator: "\n")) }
    if !hoot.isEmpty { blocks.append(.init(heading: "## Across all projects (Hoot)", text: hoot.joined(separator: "\n"))) }
    // Projects with the newest activity come first, including quiet projects with no notes.
    var found: [(Date, Block)] = []
    for project in projects {
      var parts: [String] = [], latest = Date.distantPast
      var topics: [DeckMemoryTopic] = []
      for seat in project.seats {
        topics += try await readTopics(memory, seat, asOf: asOf)
      }
      topics.sort { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
      if let first = topics.first { latest = max(latest, first.updatedAt) }
      if !topics.isEmpty { parts.append("Where we are:\n" + topics.map(text.topicLine).joined(separator: "\n")) }
      let mine = rows.filter { $0.labels.project == project.id }
      if let first = mine.first { latest = max(latest, first.updatedAt) }
      if !mine.isEmpty {
        parts.append("Sessions now:\n" + mine.map { text.rowLine($0, names: names) }.joined(separator: "\n"))
      }
      let notes = try await latestWork(memory, project: project.id, asOf: asOf)
      if let first = notes.first { latest = max(latest, first.updatedAt) }
      if !notes.isEmpty { parts.append("Newest (up to two decisions, results and open items each):\n" + notes.prefix(6).map { text.noteLine($0, withKind: true) }.joined(separator: "\n")) }
      if parts.isEmpty { parts.append("No current topics, sessions or notes are kept yet.") }
      found.append((latest, .init(heading: "## Projects", text: "### " + project.name + " · lead: " + (project.lead ?? "not named yet") + "\n" + parts.joined(separator: "\n"))))
    }
    blocks += found.sorted { $0.0 == $1.0 ? $0.1.text < $1.1.text : $0.0 > $1.0 }.map(\.1)
    return blocks
  }

  // MARK: One project, deeper

  static func deep(_ memory: any DeckMemoryStoring, _ project: Project, asOf: Date, names: [String: String], text: Words,
          general: Bool) async throws -> [Block] {
    var blocks: [Block] = []
    var rules: [String] = []
    if general {
      let top = try await memory.assembledCard(.hoot).topRules.map(text.clean)
      if !top.isEmpty { rules.append("The person's top rules:\n" + top.joined(separator: "\n")) }
    }
    if project.seats.contains(.project(project.id)), let card = try? await memory.card(.project(project.id)) {
      let short = text.clean(card.text).trimmingCharacters(in: .whitespacesAndNewlines)
      if !short.isEmpty { rules.append(short.count > 2_500 ? String(short.prefix(2_500)) + " …" : short) }
    }
    if project.seats.contains(.lead(project.id)), let card = try? await memory.card(.lead(project.id)) {
      let top = try await memory.assembledCard(card.owner).topRules.map(text.clean)
      if !top.isEmpty { rules.append("The lead's top rules:\n" + top.map { $0.hasPrefix("-") || $0.hasPrefix("*") ? $0 : "- " + $0 }.joined(separator: "\n")) }
    }
    if !rules.isEmpty { blocks.append(.init(heading: "## Its card and rules, in short", text: rules.joined(separator: "\n\n"))) }
    for note in try await personNotes(memory, asOf: asOf, project: project.id, everyProject: false, general: general).prefix(10) {
      blocks.append(.init(heading: "## His newest corrections, in his own words", text: text.personLine(note)))
    }
    var topics: [DeckMemoryTopic] = []
    for seat in project.seats { topics += try await readTopics(memory, seat, asOf: asOf) }
    for topic in topics.sorted(by: { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }) {
      let body = text.clean(topic.body).trimmingCharacters(in: .whitespacesAndNewlines)
      blocks.append(.init(heading: "## Where we are (open topics)",
                text: "### " + text.line(topic.title, most: 160) + " · " + (names[topic.owner.key] ?? "the project") + " · " + text.when(topic.updatedAt)
                  + (body.isEmpty ? "" : "\n" + body)))
    }
    let rows = try await readBoard(memory, project: project.id, asOf: asOf)
    for row in rows {
      blocks.append(.init(heading: "## Who works on what now", text: text.rowLine(row, names: names)))
    }
    for type in DeckMemoryNoteType.standard {
      let some = try await readNotes(memory, .init(project: project.id, type: type, limit: 6), asOf: asOf)
      guard !some.isEmpty else { continue }
      blocks.append(.init(heading: "## Newest notes, by kind (up to six each)", text: "### " + kindName(type) + "\n" + some.map { text.noteLine($0, withKind: false) }.joined(separator: "\n")))
    }
    return blocks
  }

  // MARK: What changed since the cursor

  static func changes(_ memory: any DeckMemoryStoring, since: Date, asOf: Date, projects: [Project], everyProject: Bool,
            names: [String: String], text: Words, general: Bool) async throws -> [Block] {
    var blocks: [Block] = []
    func fresh(_ date: Date) -> Bool { date > since && date <= asOf }
    let only = everyProject ? nil : projects.first?.id
    // Include edits and archives too; a note's original date never changes when edited.
    struct Item { var date: Date; var line: String }
    var groups: [String: [Item]] = [:]
    let hootKey = ""
    var notes = try await readNotes(memory, .init(project: only, includeArchived: true, limit: 5000), since: since, asOf: asOf)
    if !everyProject && general {
      notes += try await personNotes(memory, asOf: asOf, project: nil, everyProject: false, since: since)
        .filter { $0.labels.project == nil }
    }
    notes = notes.filter { everyProject || $0.labels.project == only || (general && $0.labels.project == nil && $0.isFromThePerson) }
    for note in notes {
      let personal = note.isFromThePerson && [.correction, .preference].contains(note.type)
      let line = (personal ? text.personLine(note) : text.noteLine(note, withKind: true))
        + (note.isArchived ? " (" + note.status.title.lowercased() + ")" : "")
      groups[note.labels.project ?? hootKey, default: []].append(.init(date: note.updatedAt, line: line))
    }
    var seats = projects.flatMap(\.seats)
    if everyProject { seats.insert(.hoot, at: 0) }
    for seat in seats {
      let card = try await memory.card(seat)
      if let date = card.updatedAt, fresh(date) {
        groups[seat.projectID ?? hootKey, default: []].append(.init(date: date,
          line: "- Card and rules updated · " + (names[seat.key] ?? "the project") + ": " + text.line(card.text, most: 2500)))
      }
      for topic in try await readTopics(memory, seat, since: since, asOf: asOf, closed: true) {
        let line = text.topicLine(topic) + (topic.open ? "" : " (closed)") + " · " + (names[seat.key] ?? "Hoot")
        groups[seat.projectID ?? hootKey, default: []].append(.init(date: topic.updatedAt, line: "- Where we are: " + String(line.dropFirst(2))))
      }
    }
    let rows = try await readBoard(memory, project: only, since: since, asOf: asOf, archived: true)
    for row in rows {
      var line = text.rowLine(row, names: names)
      if row.archivedAt != nil { line += " (finished, off the board)" }
      groups[row.labels.project ?? hootKey, default: []].append(.init(date: boardChangeDate(row), line: line))
    }
    let byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let ordered = groups.flatMap { key, items in items.map { (key, $0) } }.sorted { first, second in
      if first.1.date != second.1.date { return first.1.date > second.1.date }
      return first.0 == second.0 ? first.1.line < second.1.line : first.0 < second.0
    }
    for (key, item) in ordered {
      let heading: String
      if key == hootKey { heading = "## Across all projects (Hoot)" }
      else if let project = byID[key] { heading = project.heading }
      else if everyProject { heading = "## Other project" } else { continue }
      blocks.append(.init(heading: heading, text: item.line))
    }
    return blocks
  }

  // MARK: Pieces

  /// The person's own corrections and rules, current only, newest edits first. Not `everyProject`: the
  /// project's own, plus (`general`) those that belong to no project. A session gets its project's only.
  static func personNotes(_ memory: any DeckMemoryStoring, asOf: Date, project: String?, everyProject: Bool, general: Bool = true,
              since: Date? = nil) async throws -> [DeckMemoryNote] {
    var found: [DeckMemoryNote] = []
    for type in [DeckMemoryNoteType.correction, .preference] {
      found += try await readNotes(memory, .init(type: type, limit: 5000), since: since, asOf: asOf).filter { note in
        note.isFromThePerson && !note.isArchived
          && (everyProject || note.labels.project == project || (general && note.labels.project == nil))
      }
    }
    return found.sorted { $0.updatedAt == $1.updatedAt ? $0.id > $1.id : $0.updatedAt > $1.updatedAt }
  }

  static func latestWork(_ memory: any DeckMemoryStoring, owner: DeckMemoryOwner? = nil, project: String? = nil,
             asOf: Date) async throws -> [DeckMemoryNote] {
    var notes: [DeckMemoryNote] = []
    for type in workTypes {
      notes += try await readNotes(memory, .init(owner: owner, project: project, type: type, limit: 2), asOf: asOf)
    }
    return notes.sorted { $0.updatedAt == $1.updatedAt ? $0.id > $1.id : $0.updatedAt > $1.updatedAt }
  }
  static func readNotes(_ memory: any DeckMemoryStoring, _ query: DeckMemoryNoteQuery, since: Date? = nil,
             asOf: Date) async throws -> [DeckMemoryNote] {
    if let store = memory as? DeckMemoryStore { return try await store.briefingNotes(query, since: since, through: asOf) }
    return try await memory.notes(query).filter { note in note.updatedAt <= asOf && (since.map { note.updatedAt > $0 } ?? true) }
  }
  static func readTopics(_ memory: any DeckMemoryStoring, _ owner: DeckMemoryOwner, since: Date? = nil,
             asOf: Date, closed: Bool = false) async throws -> [DeckMemoryTopic] {
    if let store = memory as? DeckMemoryStore { return try await store.briefingTopics(owner, since: since, through: asOf, closed: closed) }
    return try await memory.topics(owner, includeClosed: closed).filter { topic in
      topic.updatedAt <= asOf && (since.map { topic.updatedAt > $0 } ?? true)
    }.sorted { $0.updatedAt > $1.updatedAt }
  }
  static func readBoard(_ memory: any DeckMemoryStoring, project: String?, since: Date? = nil,
             asOf: Date, archived: Bool = false) async throws -> [DeckMemoryBoardRow] {
    if let store = memory as? DeckMemoryStore { return try await store.briefingBoard(project: project, since: since, through: asOf, archived: archived) }
    return try await memory.board(.init(project: project, includeArchived: archived, limit: 5000)).filter { row in
      let date = boardChangeDate(row)
      return date <= asOf && (since.map { date > $0 } ?? true)
    }.sorted { boardChangeDate($0) > boardChangeDate($1) }
  }

  static func boardChangeDate(_ row: DeckMemoryBoardRow) -> Date {
    max(row.updatedAt, row.archivedAt ?? row.updatedAt)
  }

  static func kindName(_ type: DeckMemoryNoteType) -> String {
    switch type {
    case .decision: "Decisions"
    case .preference: "Preferences"
    case .correction: "Corrections"
    case .result: "Results"
    case .openItem: "Open items"
    case .lesson: "Lessons"
    case .howTo: "How to"
    default: "Other notes"
    }
  }

  /// Plain words for a person: private parts and secrets out (for every caller but Hoot), file paths and ids out.
  struct Words: Sendable {
    var share: Bool
    static let markdownLink = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)|\[\[[^\]]+\]\]"#)
    static let path = try? NSRegularExpression(pattern:
      #"file://[^\s<>]+|(?:[A-Za-z]:\\|\\\\)[^\s<>\"'`]+|(?<![\w:/.])(?:~?/|\./|\.\./)[^\s,;:)\]\"'`]+|(?<![\w:/.])[\w.-]+(?:/[\w.-]+)+|\b[\w.-]+\.(?:swift|md|jsonl?|sqlite|db|ts|tsx|js|py|sh|txt|ya?ml|conf|log)\b"#)
    static let ids = try? NSRegularExpression(pattern:
      #"\bn-\d{8}-[a-z0-9]+\b|\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b|\b(?:session|task|project|lead|role|agent):[\w./:-]+"#)
    static let sizes = try? NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\s*(?:[KMGT]i?B|bytes?|characters?|tokens?)\b"#)

    func clean(_ raw: String) -> String {
      var value = share ? DeckMemoryRedaction.forSharing(raw) : raw
      for (pattern, replacement) in [(Self.markdownLink, "$1"), (Self.ids, ""), (Self.path, "[a file]"), (Self.sizes, "")] {
        guard let pattern else { continue }
        value = pattern.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: replacement)
      }
      return value
    }
    /// The first lines of a text as one line, at most `most` characters.
    func line(_ raw: String, most: Int = 220) -> String {
      let flat = clean(raw).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }.joined(separator: " ")
      return flat.count > most ? String(flat.prefix(most)).trimmingCharacters(in: .whitespaces) + " …" : flat
    }
    func when(_ date: Date) -> String {
      let format = DateFormatter(); format.locale = Locale(identifier: "en_GB_POSIX"); format.dateFormat = "d MMM yyyy HH:mm"
      return format.string(from: date)
    }
    func day(_ date: Date) -> String {
      let format = DateFormatter(); format.locale = Locale(identifier: "en_GB_POSIX"); format.dateFormat = "d MMM"
      return format.string(from: date)
    }
    func noteLine(_ note: DeckMemoryNote, withKind: Bool) -> String {
      let personal = note.isFromThePerson && [.correction, .preference].contains(note.type)
      let body = line(personal ? DeckMemoryBrief.personWords(note) : note.body)
      return "- " + (withKind ? note.type.title + " · " : "")
        + line(personal ? DeckMemoryBrief.personTitle(note) : note.title, most: 160) + " (" + day(note.isFromThePerson ? note.validFrom : note.labels.date) + ")" + (body.isEmpty ? "" : ": " + body)
    }
    func personLine(_ note: DeckMemoryNote) -> String {
      "- " + line(DeckMemoryBrief.personTitle(note), most: 160) + " (" + day(note.validFrom) + "): “" + clean(DeckMemoryBrief.personWords(note)) + "”"
    }
    func topicLine(_ topic: DeckMemoryTopic) -> String {
      let body = line(topic.body, most: 200)
      return "- " + line(topic.title, most: 160) + " (" + day(topic.updatedAt) + ")" + (body.isEmpty ? "" : ": " + body)
    }
    func rowLine(_ row: DeckMemoryBoardRow, names: [String: String]) -> String {
      var text = "- " + (row.title.isEmpty ? "A " + row.kind.rawValue : line(row.title, most: 120)) + " (" + row.kind.rawValue + ", " + day(DeckMemoryBriefing.boardChangeDate(row)) + ")"
      if let seat = names[row.labels.owner.key], row.labels.owner.isSeat { text += " · " + seat }
      if !row.doing.isEmpty { text += ": " + line(row.doing, most: 160) }
      if !row.lastResult.isEmpty { text += "\n  Last result" + (row.state.map { " [" + $0.rawValue + "]" } ?? "") + ": " + line(row.lastResult, most: 240) }
      if !row.waitingForUser.isEmpty { text += "\n  Waiting for the person: " + line(row.waitingForUser, most: 200) }
      return text
    }
  }
}

// Read projections only: the note query's ordinary `since` is its *original* date,
// and its limit is applied before filtering. Briefings need edits, archives and
// all changes in the cursor window, without silently skipping the older page.
extension DeckMemoryStore {
  func briefingNotes(_ query: DeckMemoryNoteQuery, since: Date?, through: Date) throws -> [DeckMemoryNote] {
    var clauses = ["missing = 0", "updated <= ?"], args: [DeckMemorySQL] = [.date(through)]
    if let owner = query.owner { let clause = Self.ownerClause(owner); clauses.append(clause.sql); args += clause.args }
    if let project = query.project { let clause = Self.projectClause(project); clauses.append(clause.sql); args += clause.args }
    if let type = query.type { clauses.append("type = ?"); args.append(.text(type.rawValue)) }
    if let since { clauses.append("updated > ?"); args.append(.date(since)) }
    if !query.includeArchived { clauses.append("archived IS NULL") }
    var sql = "SELECT \(Self.noteColumns) FROM notes WHERE \(clauses.joined(separator: " AND ")) ORDER BY updated DESC, id DESC"
    if since == nil { sql += " LIMIT ?"; args.append(.int(Int64(query.limit))) }
    return try db.rows(sql, args).map(note)
  }
  func briefingTopics(_ owner: DeckMemoryOwner, since: Date?, through: Date, closed: Bool) throws -> [DeckMemoryTopic] {
    // Closing a topic changes its file time, while its original date is kept.
    var clauses = ["missing = 0", "owner = ?", "MAX(date, mtime) <= ?"]
    var args: [DeckMemorySQL] = [.text(owner.key), .date(through)]
    if let since { clauses.append("MAX(date, mtime) > ?"); args.append(.date(since)) }
    if !closed { clauses.append("open = 1") }
    return try db.rows("SELECT \(Self.topicColumns), mtime FROM topics WHERE \(clauses.joined(separator: " AND ")) ORDER BY MAX(date, mtime) DESC, id", args).map { row in
      var item = topic(row)
      item.updatedAt = max(item.updatedAt, row.date(11) ?? item.updatedAt)
      return item
    }
  }
  func briefingBoard(project: String?, since: Date?, through: Date, archived: Bool) throws -> [DeckMemoryBoardRow] {
    // Archiving records its own timestamp and leaves the row's last edit intact.
    let changed = "MAX(updated, COALESCE(archived, updated))"
    var clauses = ["\(changed) <= ?"], args: [DeckMemorySQL] = [.date(through)]
    if let project { let clause = Self.projectClause(project); clauses.append(clause.sql); args += clause.args }
    if let since { clauses.append("\(changed) > ?"); args.append(.date(since)) }
    if !archived { clauses.append("archived IS NULL") }
    return try db.rows("SELECT \(Self.boardColumns) FROM board WHERE \(clauses.joined(separator: " AND ")) ORDER BY \(changed) DESC, id", args).map(boardRow)
  }
}
