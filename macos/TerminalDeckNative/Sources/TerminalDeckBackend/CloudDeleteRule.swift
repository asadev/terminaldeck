import Foundation
import TerminalDeckNativeCore

public enum CloudDeleteScope: String, Codable, Sendable, CaseIterable {
    case everywhere, cloud
}

public enum CloudDeleteBy: String, Codable, Sendable {
    case person, ai
}

/// Written BEFORE a kind changes its file/record. Reuse one group for the entire press, tool call or AI command.
/// `place` is the owner's stable path/record key; all times here are service milliseconds, not wall-clock seconds.
public struct CloudDeleteIntent: Codable, Sendable, Equatable {
    public let place: String
    public let scope: CloudDeleteScope
    public let by: CloudDeleteBy
    public let mac: String
    public let session: String?
    public let agent: String?
    public let at: Int64
    public let group: String

    public init(place: String, scope: CloudDeleteScope, by: CloudDeleteBy, mac: String,
                session: String? = nil, agent: String? = nil, at: Int64, group: String) {
        self.place = place; self.scope = scope; self.by = by; self.mac = mac
        self.session = session; self.agent = agent; self.at = at; self.group = group
    }
}

public enum CloudDeleteRuleError: Error, Sendable, Equatable {
    case invalidTravelFields
    case invalidState
}

public enum CloudDeleteTravelRemoval: Sendable, Equatable {
    /// No new-rule field: apply the existing removal as Everywhere, with the older-version Bin label.
    case olderVersion
    case intent(CloudDeleteIntent)
}

/// The SAME six fields in marker front matter and the file engines' sealed payload. The carrier already supplies
/// place, removing Mac and service time; do not invent another spelling for those existing fields here.
public enum CloudDeleteTravel {
    public static let rule = "td_delete_rule"
    public static let scope = "td_scope"
    public static let by = "td_by"
    public static let session = "td_session"
    public static let agent = "td_agent"
    public static let group = "td_group"
    public static let fields = [rule, scope, by, session, agent, group]

    public static func write(_ intent: CloudDeleteIntent, into fields: inout [String: String]) {
        fields[rule] = "1"
        fields[scope] = intent.scope.rawValue
        fields[by] = intent.by.rawValue
        fields[session] = intent.session
        fields[agent] = intent.agent
        fields[group] = intent.group
    }

    /// Malformed/unknown NEW fields are an error, never silently reinterpreted as an older Everywhere removal.
    public static func read(_ fields: [String: String], place: String, mac: String, at: Int64) throws -> CloudDeleteTravelRemoval {
        guard let version = fields[rule] else { return .olderVersion }
        guard version == "1", let scope = fields[Self.scope].flatMap(CloudDeleteScope.init(rawValue:)),
              let by = fields[Self.by].flatMap(CloudDeleteBy.init(rawValue:)),
              let group = fields[Self.group], UUID(uuidString: group) != nil else { throw CloudDeleteRuleError.invalidTravelFields }
        return .intent(.init(place: place, scope: scope, by: by, mac: mac, session: fields[session],
                             agent: fields[agent], at: at, group: group))
    }
}

public enum CloudLocalMark: String, Codable, Sendable, CaseIterable {
    case notOnThisMac = "not-on-this-mac"
    case onlyOnThisMac = "only-on-this-mac"

    public var title: String {
        switch self {
        case .notOnThisMac: CloudDeleteWords.notOnThisMac
        case .onlyOnThisMac: CloudDeleteWords.onlyOnThisMac
        }
    }
}

public struct CloudDeleteMark: Codable, Sendable, Equatable {
    public let place: String
    public let mark: CloudLocalMark
    public let at: Int64
    public init(place: String, mark: CloudLocalMark, at: Int64) {
        self.place = place; self.mark = mark; self.at = at
    }
}

/// Shares the owner's EXISTING connection and transaction, never opens a competing connection to its state file.
/// Memory: the attached `cloud` schema in memory-cloud.db. Folder/artifacts: main in folder.db.
/// Only called inside the owning actor. No changes to either database wrapper are needed.
struct CloudDeleteState {
    private enum Database {
        case memory(DeckMemoryDatabase)
        case files(BackendCloudBrainFilesDatabase)
    }
    private let database: Database
    private let arrivalScope: String
    private var prefix: String {
        if case .memory = database { return "cloud." }
        return ""
    }

    init(memory: DeckMemoryDatabase, arrivalScope: String = "") throws {
        self.arrivalScope = arrivalScope
        database = .memory(memory)
        // Without the attachment, SQLite must not create these local Cloud tables in memory.db by accident.
        guard try memory.rows("PRAGMA database_list").contains(where: { $0.text(1) == "cloud" }) else {
            throw CloudDeleteRuleError.invalidState
        }
        try createTables()
    }
    init(files: BackendCloudBrainFilesDatabase, arrivalScope: String = "") throws {
        self.arrivalScope = arrivalScope
        database = .files(files)
        try createTables()
    }
    private func createTables() throws {
        if case .files(let files) = database, files.hasDeleteRuleTables { return }
        try exec("""
        CREATE TABLE IF NOT EXISTS \(prefix)cloud_delete_intents(
            place TEXT PRIMARY KEY, scope TEXT NOT NULL CHECK(scope IN ('everywhere','cloud')),
            by_who TEXT NOT NULL CHECK(by_who IN ('person','ai')), mac TEXT NOT NULL,
            session TEXT, agent TEXT, at INTEGER NOT NULL, group_id TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS \(prefix)cloud_delete_marks(
            place TEXT PRIMARY KEY, mark TEXT NOT NULL CHECK(mark IN ('not-on-this-mac','only-on-this-mac')),
            at INTEGER NOT NULL);
        """)
        // Made inside a save that is taken back later, they are asked for again.
        if case .files(let files) = database, !files.insideTransaction { files.hasDeleteRuleTables = true }
    }
    func putIntent(_ intent: CloudDeleteIntent) throws {
        guard UUID(uuidString: intent.group) != nil else { throw CloudDeleteRuleError.invalidState }
        try run("INSERT OR REPLACE INTO \(prefix)cloud_delete_intents(place,scope,by_who,mac,session,agent,at,group_id) VALUES (?,?,?,?,?,?,?,?)",
                [.text(intent.place), .text(intent.scope.rawValue), .text(intent.by.rawValue), .text(intent.mac),
                 .optional(intent.session), .optional(intent.agent), .int(intent.at), .text(intent.group)])
    }
    func intent(at place: String) throws -> CloudDeleteIntent? {
        guard let row = try rows("SELECT place,scope,by_who,mac,session,agent,at,group_id FROM \(prefix)cloud_delete_intents WHERE place=?", [.text(place)]).first else { return nil }
        guard let scope = CloudDeleteScope(rawValue: row.text(1)), let by = CloudDeleteBy(rawValue: row.text(2)),
              UUID(uuidString: row.text(7)) != nil else { throw CloudDeleteRuleError.invalidState }
        return .init(place: row.text(0), scope: scope, by: by, mac: row.text(3), session: row.string(4),
                     agent: row.string(5), at: row.int(6), group: row.text(7))
    }
    /// Clear only AFTER the removal was journaled (or the explicit action was cancelled); reads never consume it.
    func clearIntent(at place: String) throws {
        try run("DELETE FROM \(prefix)cloud_delete_intents WHERE place=?", [.text(place)])
    }
    func putMark(_ mark: CloudDeleteMark) throws {
        try run("INSERT OR REPLACE INTO \(prefix)cloud_delete_marks(place,mark,at) VALUES (?,?,?)",
                [.text(mark.place), .text(mark.mark.rawValue), .int(mark.at)])
    }
    func mark(at place: String) throws -> CloudDeleteMark? {
        try marks(where: " WHERE place=?", args: [.text(place)]).first
    }
    func marks() throws -> [CloudDeleteMark] { try marks(where: " ORDER BY at,place", args: []) }
    /// The marks of one source only (keys are `<source>\n<path>`), by the key's own index.
    func marks(of source: String) throws -> [CloudDeleteMark] {
        try marks(where: " WHERE place>=? AND place<?", args: [.text(source + "\n"), .text(source + "\u{0B}")])
    }
    func clearMark(at place: String) throws {
        try run("DELETE FROM \(prefix)cloud_delete_marks WHERE place=?", [.text(place)])
    }
    private func marks(where suffix: String, args: [DeckMemorySQL]) throws -> [CloudDeleteMark] {
        try rows("SELECT place,mark,at FROM \(prefix)cloud_delete_marks" + suffix, args).map { row in
            guard let mark = CloudLocalMark(rawValue: row.text(1)) else { throw CloudDeleteRuleError.invalidState }
            return .init(place: row.text(0), mark: mark, at: row.int(2))
        }
    }
    // Arrival transactions share this exact owner connection, including memory's attached schema.
    struct ArrivalAction: Codable, Equatable, Sendable {
      let pending: BackendArrivalW8Delete.PendingPublication
      let expected: [ArrivalEntry]
      let applied: Bool
      let receipt: ArrivalIndexPublished?
      let actor: CloudDeleteActor?
      init(pending: BackendArrivalW8Delete.PendingPublication, expected: [ArrivalEntry], applied: Bool,
        receipt: ArrivalIndexPublished?, actor: CloudDeleteActor? = nil) {
        self.pending = pending; self.expected = expected; self.applied = applied; self.receipt = receipt; self.actor = actor
      }
    }
    private func arrivalSchema() throws {
      try exec("""
      CREATE TABLE IF NOT EXISTS \(prefix)arrival_keeper_actions(
        action TEXT PRIMARY KEY, body BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS \(prefix)arrival_keeper_originals(
        identity TEXT PRIMARY KEY, body BLOB NOT NULL);
      CREATE TABLE IF NOT EXISTS \(prefix)arrival_keeper_received(
        identity TEXT PRIMARY KEY,body BLOB NOT NULL,generation TEXT NOT NULL,committed_at INTEGER NOT NULL);
      """)
    }
    private var arrivalPrefix: String { arrivalScope + "\n" }
    func arrivalOriginals() throws -> [ArrivalEntry] {
      try arrivalSchema()
      return try rows("SELECT body FROM \(prefix)arrival_keeper_originals WHERE substr(identity,1,length(?))=? ORDER BY identity", [.text(arrivalPrefix), .text(arrivalPrefix)]).map {
        let entry = try JSONDecoder().decode(ArrivalEntry.self, from: $0.data(0) ?? Data())
        try entry.validate()
        return entry
      }
    }
    func arrivalOriginal(kind: String, projectId: String?, recordId: String, versionId: String) throws -> ArrivalEntry? {
      try arrivalSchema()
      let key = arrivalPrefix + BackendArrivalW8Delete.identity(kind: kind, projectId: projectId, recordId: recordId) + "\n" + versionId
      guard let bytes = try rows("SELECT body FROM \(prefix)arrival_keeper_originals WHERE identity=?", [.text(key)]).first?.data(0) else { return nil }
      let entry = try JSONDecoder().decode(ArrivalEntry.self, from: bytes)
      try entry.validate()
      guard entry.kind == kind, entry.projectId == projectId, entry.recordId == recordId, entry.versionId == versionId else { throw CloudDeleteRuleError.invalidState }
      return entry
    }
    func arrivalRemember(_ entry: ArrivalEntry) throws {
      try arrivalSchema()
      try entry.validate()
      guard entry.kind == BackendArrivalHistory.kind ? entry.storageClass == .secrets : entry.storageClass == .brain,
        ["memory", "tasks", "seats", "agents", "projects", "app-history"].contains(entry.kind) else {
        throw CloudDeleteRuleError.invalidState
      }
      if entry.kind == BackendArrivalHistory.kind {
        guard try BackendArrivalHistory.record(entry).category == .taskRun else { throw CloudDeleteRuleError.invalidState }
      }
      let identity = arrivalPrefix + BackendArrivalW8Delete.identity(entry) + "\n" + entry.versionId
      let body = try JSONEncoder().encode(entry)
      if let old = try rows("SELECT body FROM \(prefix)arrival_keeper_originals WHERE identity=?", [.text(identity)]).first {
        guard try JSONDecoder().decode(ArrivalEntry.self, from: old.data(0) ?? Data()) == entry else { throw CloudDeleteRuleError.invalidState }
        return
      }
      try run("INSERT INTO \(prefix)arrival_keeper_originals(identity,body) VALUES (?,?)", [.text(identity), .blob(body)])
    }
    func arrivalReceived(_ entry: ArrivalEntry, generation: ArrivalCounter, committedAt: Int64) throws {
      try arrivalSchema()
      _ = try BackendArrivalW8Delete.retentionEnd(committedAt)
      guard entry.removed != nil, generation.value > 0,
        entry.kind == BackendArrivalHistory.kind ? entry.storageClass == .secrets : entry.storageClass == .brain,
        ["memory", "tasks", "seats", "agents", "projects", "app-history"].contains(entry.kind) else { throw CloudDeleteRuleError.invalidState }
      try exec("CREATE TABLE IF NOT EXISTS \(prefix)arrival_keeper_received(identity TEXT PRIMARY KEY,body BLOB NOT NULL,generation TEXT NOT NULL,committed_at INTEGER NOT NULL)")
      let identity = arrivalPrefix + BackendArrivalW8Delete.identity(entry) + "\n" + entry.versionId
      let body = try JSONEncoder().encode(entry)
      if let old = try rows("SELECT body,generation,committed_at FROM \(prefix)arrival_keeper_received WHERE identity=?", [.text(identity)]).first {
        guard try JSONDecoder().decode(ArrivalEntry.self, from: old.data(0) ?? Data()) == entry,
          old.text(1) == String(generation.value), old.int(2) == committedAt else { throw CloudDeleteRuleError.invalidState }
        return
      }
      try run("INSERT INTO \(prefix)arrival_keeper_received(identity,body,generation,committed_at) VALUES (?,?,?,?)",
        [.text(identity), .blob(body), .text(String(generation.value)), .int(committedAt)])
    }
    func arrivalActions() throws -> [ArrivalAction] {
      try arrivalSchema()
      return try rows("SELECT body FROM \(prefix)arrival_keeper_actions WHERE substr(action,1,length(?))=? ORDER BY action", [.text(arrivalPrefix), .text(arrivalPrefix)]).map {
        let action = try JSONDecoder().decode(ArrivalAction.self, from: $0.data(0) ?? Data())
        try action.pending.validate()
        return action
      }
    }
    /// Persist the exact recoverable action before retention starts. Applied is written only after
    /// keeper bytes/references and the actual removal have both been durably read back.
    func arrivalPrepare(_ pending: BackendArrivalW8Delete.PendingPublication, expected: [ArrivalEntry], actor: CloudDeleteActor? = nil) throws {
      try pending.validate()
      guard !expected.isEmpty, expected.allSatisfy({ $0.removed == nil && $0.storageClass == .brain
        && ["memory", "tasks", "seats", "agents", "projects", "app-history"].contains($0.kind) }),
        pending.entries.count == expected.count,
        Set(pending.entries.map(BackendArrivalW8Delete.identity)) == Set(expected.map(BackendArrivalW8Delete.identity)) else {
        throw CloudDeleteRuleError.invalidState
      }
      let authority = try BackendArrivalW8Delete.intent(pending.entries[0])
      guard try BackendArrivalB9KeeperTransactions.pending(entries: expected, intent: authority) == pending else {
        throw BackendArrivalW8Delete.Failure.changed
      }
      for old in try arrivalActions() where old.pending.intent.group == pending.intent.group {
        if old.pending == pending {
          guard old.expected == expected || (old.applied && old.receipt != nil && old.expected.isEmpty) else { throw BackendArrivalW8Delete.Failure.changed }
          return
        }
        guard Set(old.expected.map(BackendArrivalW8Delete.identity)).isDisjoint(with: Set(expected.map(BackendArrivalW8Delete.identity))) else {
          throw BackendArrivalW8Delete.Failure.changed
        }
      }
      try arrivalSave(.init(pending: pending, expected: expected, applied: false, receipt: nil, actor: actor))
    }
    func arrivalApplied(_ pending: BackendArrivalW8Delete.PendingPublication) throws {
      guard let action = try arrivalActions().first(where: { $0.pending == pending }) else { throw BackendArrivalW8Delete.Failure.changed }
      try arrivalSave(.init(pending: action.pending, expected: action.expected, applied: true, receipt: action.receipt, actor: action.actor))
    }
    func arrivalRecordPublication(_ pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished) throws {
      _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
      guard let action = try arrivalActions().first(where: { $0.pending == pending }), action.applied,
        action.pending.publicationReceipt == nil || action.pending.publicationReceipt == receipt else { throw BackendArrivalW8Delete.Failure.changed }
      let recorded = BackendArrivalW8Delete.PendingPublication(entries: action.pending.entries, intent: action.pending.intent, publicationReceipt: receipt)
      try arrivalSave(.init(pending: recorded, expected: action.expected, applied: true, receipt: action.receipt, actor: action.actor))
    }
    func arrivalPublished(_ pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished) throws -> Int64 {
      let accepted = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
      let actions = try arrivalActions()
      guard let action = actions.first(where: { $0.pending == pending }), action.applied,
        !actions.contains(where: { $0.pending.intent.group != pending.intent.group && $0.receipt?.requestId == receipt.requestId }),
        action.receipt == nil || action.receipt == receipt,
        action.pending.publicationReceipt == nil || action.pending.publicationReceipt == receipt else { throw BackendArrivalW8Delete.Failure.changed }
      if pending.intent.scope == "everywhere" { try arrivalDiscardOriginals(action.expected) }
      // Accepted action metadata keeps its exact tombstones/receipt, not another forever copy of
      // raw removed memory/task material. Bytes remain in the actual 30-day keeper references.
      try arrivalSave(.init(pending: action.pending, expected: [], applied: true, receipt: receipt, actor: action.actor))
      return accepted
    }
    private func arrivalDiscardOriginals(_ entries: [ArrivalEntry]) throws {
      for entry in entries {
        let identity = arrivalPrefix + BackendArrivalW8Delete.identity(entry) + "\n" + entry.versionId
        try run("DELETE FROM \(prefix)arrival_keeper_originals WHERE identity=?", [.text(identity)])
      }
    }
    func arrivalReceivedApplied(_ entry: ArrivalEntry) throws {
      guard entry.removed != nil else { throw CloudDeleteRuleError.invalidState }
      if entry.removed?.scope == "everywhere" {
        for parent in entry.parents {
          let identity = arrivalPrefix + BackendArrivalW8Delete.identity(entry) + "\n" + parent
          try run("DELETE FROM \(prefix)arrival_keeper_originals WHERE identity=?", [.text(identity)])
        }
      }
    }
    /// nil keeps the released legacy ageing rule. An unaccepted Arrival action has no deadline.
    func arrivalDeadline(entity: String, group: String) throws -> Int64? {
      let actions = try arrivalActions().filter {
        $0.pending.intent.group == group && $0.pending.entries.contains(where: { $0.recordId == entity })
      }
      if !actions.isEmpty {
        guard let accepted = actions.compactMap(\.receipt).map(\.committedAt).max() else { return Int64.max }
        return try BackendArrivalW8Delete.retentionEnd(accepted)
      }
      for row in try rows("SELECT body,committed_at FROM \(prefix)arrival_keeper_received WHERE substr(identity,1,length(?))=?",
        [.text(arrivalPrefix), .text(arrivalPrefix)]) {
        let entry = try JSONDecoder().decode(ArrivalEntry.self, from: row.data(0) ?? Data())
        if entry.recordId == entity, entry.removed?.group == group { return try BackendArrivalW8Delete.retentionEnd(row.int(1)) }
      }
      return nil
    }
    private func arrivalSave(_ action: ArrivalAction) throws {
      try arrivalSchema()
      let body = try JSONEncoder().encode(action)
      try run("INSERT INTO \(prefix)arrival_keeper_actions(action,body) VALUES (?,?) ON CONFLICT(action) DO UPDATE SET body=excluded.body",
        [.text(arrivalPrefix + (try BackendArrivalB9KeeperTransactions.actionIdentity(action.pending))), .blob(body)])
      guard let back = try arrivalActions().first(where: { $0.pending == action.pending }), back == action,
        back.pending.publicationReceipt == action.pending.publicationReceipt else {
        throw CloudDeleteRuleError.invalidState
      }
    }
    private func exec(_ sql: String) throws {
        switch database {
        case .memory(let db): try db.exec(sql)
        case .files(let db): try db.exec(sql)
        }
    }
    private func run(_ sql: String, _ args: [DeckMemorySQL]) throws {
        switch database {
        case .memory(let db): _ = try db.run(sql, args)
        case .files(let db): _ = try db.run(sql, args)
        }
    }
    private func rows(_ sql: String, _ args: [DeckMemorySQL] = []) throws -> [DeckMemoryRow] {
        switch database {
        case .memory(let db): try db.rows(sql, args)
        case .files(let db): try db.rows(sql, args)
        }
    }
}

public enum CloudDeleteWitnessAnswer: Sendable, Equatable {
    /// Names, captured at command time. L7 resolves the existing witness's session id before returning it here.
    /// `command` is the command's start time, NOT its text. One command uses the same group for every target.
    case ai(session: String, agent: String?, command: Date, group: String)
    case notAI
    case cannotKnow

    public var by: CloudDeleteBy {
        if case .ai = self { return .ai }
        return .person
    }
}

public protocol CloudDeleteWitness: Sendable {
    func who(removed path: URL, lastSeen: Date, seenGoneAt: Date) async -> CloudDeleteWitnessAnswer
}

public struct CloudDeleteUnknownWitness: CloudDeleteWitness {
    public init() {}
    public func who(removed path: URL, lastSeen: Date, seenGoneAt: Date) async -> CloudDeleteWitnessAnswer { .cannotKnow }
}

/// L7 installs its adapter ONCE during composition, before engines start. Until then a gone file is by hand.
public final class CloudDeleteWitnessSlot: @unchecked Sendable {
    public static let shared = CloudDeleteWitnessSlot()
    private let lock = NSLock()
    private var witness: (any CloudDeleteWitness)?
    public init() {}
    @discardableResult public func installOnce(_ witness: any CloudDeleteWitness) -> Bool {
        lock.withLock {
            guard self.witness == nil else { return false }
            self.witness = witness
            return true
        }
    }
    public func who(removed path: URL, lastSeen: Date, seenGoneAt: Date) async -> CloudDeleteWitnessAnswer {
        guard path.isFileURL, lastSeen <= seenGoneAt else { return .cannotKnow }
        let current = lock.withLock { witness ?? CloudDeleteUnknownWitness() }
        return await current.who(removed: path, lastSeen: lastSeen, seenGoneAt: seenGoneAt)
    }
}

public enum CloudDeleteGate {
    public static let feature = "deleterule"
    public static let format = 1
    public static let freshFor: Int64 = 3 * 24 * 60 * 60 * 1000
    public static let renewAfter: Int64 = 12 * 60 * 60 * 1000
    public static let none = "none"
    public static func key(device: String) -> String { "onerule.understands.deleterule." + device.lowercased() }
    public static func value(at: Int64) -> String { "v1:" + String(at) }

    /// `computers` comes from oneRuleAccountMacs; nil/empty or an unknown service clock fails closed.
    /// `announcements` is keyed by the FULL setting key. J-1: `none` is an explicit opt-out, never waited for.
    public static func isOpen(computers: [String]?, announcements: [String: String], now: Int64?) -> Bool {
        guard let computers, !computers.isEmpty, let now, now > 0 else { return false }
        return computers.allSatisfy { device in
            guard !device.isEmpty, let raw = announcements[key(device: device)] else { return false }
            if raw == none { return true }
            guard raw.hasPrefix("v1:"), let at = Int64(raw.dropFirst(3)), at > 0, at <= now else { return false }
            return now - at <= freshFor
        }
    }
}

extension DeckMemoryStore {
    /// The delete-rule gate, including J-1's `none` opt-out. Other feature gates keep their existing semantics.
    public func cloudDeleteRuleIsOpen() -> Bool {
        guard let macs = cloudCompatibilityMacs() else { return false }
        var announcements: [String: String] = [:]
        for device in macs {
            let key = CloudDeleteGate.key(device: device)
            if let raw = try? setting(key, owner: nil) { announcements[key] = raw }
        }
        return CloudDeleteGate.isOpen(computers: Array(macs), announcements: announcements,
                                      now: DeckMemoryCloudClocks.shared.now(for: self))
    }
}

/// Shared page/tool input. `id` and `place` are routing values; pages show ONLY name and dates.
public struct CloudDeleteItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String
    public let name: String
    public let place: String?
    public init(id: String, kind: String, name: String, place: String? = nil) {
        self.id = id; self.kind = kind; self.name = name; self.place = place
    }
}

/// One call's attribution. The caller creates ONE UUID group and reuses this value across all kind owners involved.
public struct CloudDeleteActor: Codable, Sendable, Equatable {
    public let by: CloudDeleteBy
    public let mac: String
    public let macName: String
    public let session: String?
    public let agent: String?
    public let at: Int64
    public let group: String
    public init(by: CloudDeleteBy, mac: String, macName: String, session: String? = nil, agent: String? = nil, at: Int64, group: String) {
        self.by = by; self.mac = mac; self.macName = macName; self.session = session; self.agent = agent
        self.at = at; self.group = group
    }
    public func intent(place: String, scope: CloudDeleteScope) -> CloudDeleteIntent {
        .init(place: place, scope: scope, by: by, mac: mac, session: session, agent: agent, at: at, group: group)
    }
}

public enum CloudBringBackDestination: String, Codable, Sendable {
    case thisMac = "this-mac"
    case cloud
}

public struct CloudNotHereItem: Sendable, Equatable {
    public let item: CloudDeleteItem
    public let mark: CloudLocalMark
    public let at: Int64
    public init(item: CloudDeleteItem, mark: CloudLocalMark, at: Int64) {
        self.item = item; self.mark = mark; self.at = at
    }
}

public enum CloudBinEra: String, Codable, Sendable {
    case current, olderVersion, beforeNewRule
}

public struct CloudBinGroup: Codable, Sendable, Equatable, Identifiable {
    public static let retentionMilliseconds: Int64 = 30 * 24 * 60 * 60 * 1000
    /// Routing only, never a page label. For current removals this is the intent's UUID group.
    public let id: String
    public let by: CloudDeleteBy
    public let macName: String
    public let session: String?
    public let agent: String?
    public let at: Int64
    public let items: [CloudDeleteItem]
    public let era: CloudBinEra
    public var count: Int { items.count }
    public var title: String {
        switch era {
        case .beforeNewRule: CloudDeleteWords.beforeNewRule
        case .olderVersion: CloudDeleteWords.removedOlderVersion(on: macName)
        case .current: by == .ai ? CloudDeleteWords.removedByAI(on: macName) : CloudDeleteWords.removed(on: macName)
        }
    }
    public init(id: String, by: CloudDeleteBy, macName: String, session: String? = nil, agent: String? = nil,
                at: Int64, items: [CloudDeleteItem], era: CloudBinEra = .current) {
        self.id = id; self.by = by; self.macName = macName; self.session = session; self.agent = agent
        self.at = at; self.items = items; self.era = era
    }
}

/// Every kind's owner adopts this contract. Tasks/agents force Everywhere. Cloud scope requires the gate.
/// Store the intent and keeper bytes BEFORE removal. Bin retention is 30 days, including AI removals.
/// binGroups/putBackGroup/deleteForGood belong to the person's UI ONLY; never expose them to an AI tool.
public protocol CloudDeleteOwning: Sendable {
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) async throws -> CloudBinGroup
    func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem]
    func notHere() async throws -> [CloudNotHereItem]
    func binGroups() async throws -> [CloudBinGroup]
    func putBackGroup(_ group: String) async throws -> [CloudDeleteItem]
    func deleteForGood(_ items: [CloudDeleteItem]) async throws
    /// Whether a delete can be honoured right now (the secret kinds: false while an older Mac exists, saved passwords
    /// are locked, or there is no sealed Bin). Pages hide both delete buttons when false. Default: yes.
    func canDeleteEverywhere() async -> Bool
}

public extension CloudDeleteOwning {
    func canDeleteEverywhere() async -> Bool { true }
}

public enum CloudDeleteWords {
    public static let notOnThisMac = "Not on this Mac"
    public static let bringBack = "Bring back"
    public static let bringAllBack = "Bring all back"
    public static let onlyOnThisMac = "Only on this Mac"
    public static let putInCloudAgain = "Put in Cloud again"
    public static func removedByAI(on mac: String) -> String { "Removed by an AI on " + mac }
    public static func removed(on mac: String) -> String { "Removed on " + mac }
    public static func removedOlderVersion(on mac: String) -> String { removed(on: mac) + " (older version)" }
    public static let beforeNewRule = "Before the new rule"
    public static let putBackAll = "Put back all"
    public static let cloud = "Cloud"
    public static let everywhere = "Everywhere"
    public static let cloudNeedsUpdatedMacs = "Cloud only works once your other devices are updated"
}
