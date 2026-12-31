import Foundation
import os
import TerminalDeckNativeCore

public enum BackendCloudBrainTasks {
  /// `projects` names task folders by projectId/rootId (finding 11); without it tasks keep only their historical path.
  public static func adapter(owner: BackendTaskStore, account: CloudBrainAgentsAccount, projects: BackendPROJRegistry?) -> CloudBrainAgentsAdapter {
    @Sendable func roots() async throws {
      guard let projects else { return }
      try await projects.cloudAttach(account)
      await owner.cloudSetProjectRoots(try await projects.cloudProjectRoots())
    }
    return .init(row: "I12", domains: ["tasks"], owner: .init(
      inventory: { try await owner.cloudAttach(account); return try await owner.cloudTaskInventory() },
      snapshot: { cut in try await owner.cloudAttach(account); try await roots(); return try await owner.cloudTaskSnapshot(cut: cut) },
      apply: { incoming in try await owner.cloudAttach(account); try await roots(); return try await owner.cloudTaskImport(incoming) },
      retained: { try await owner.cloudTaskRetained($0) },
      ownChanges: { try await owner.cloudTaskOwnChanges(after: $0, limit: $1) },
      cursor: { try await owner.cloudTaskCursor() },
      saveCursor: { try await owner.cloudTaskSaveCursor($0) },
      notices: { await owner.cloudTaskNotices() },
      detach: { await owner.cloudDetach(account: account) }))
  }
}

/// Lane L3 (14 Nov): this Mac's OWN tasks in the Cloud (row I12), on the one record rule: title, state, text, labels,
/// dates, its project and its comments travel; per field the newest wins; comments merge one by one, so two Macs adding
/// comments both keep theirs; a joining Mac's first copy loses and the value replaced is kept.
/// What never travels: who a task is assigned to, its running session, its folder path and everything else the signed
/// task table marks "this Mac" (a task arrives on another device stopped and unassigned: nothing starts from the Cloud).
/// Tasks from a CONNECTED task system (an outside tracker and the like, every task whose `local` is not true) are that system's data:
/// each Mac gets them from the system itself, so they are never sent and never applied from the Cloud.
///
/// Tasks everywhere (15 Nov 2026, owner: "every small thing to be synced"), while the delete rule's gate is open:
/// who a task is assigned to, its parent/child and review links, its board, page details (checklists, subtasks,
/// comments, files that are links, activity, time) and which Mac works it also travel. An arriving assignment is
/// INFORMATION: it never starts a session, wakes an agent or changes the task's state here (the arriving-assignment
/// guard in `compose`). The connections to connected task systems travel too (their tokens only inside saved
/// passwords); each Mac fetches the system's tasks itself.
public actor BackendCloudKindsTasks: CloudBrainRecordOwner, CloudDeleteOwning {
    public static let domain = "tasks"
    public static let inventoryRow = "I12"
    public static let sourceID = "task-list"
    public static let table = CloudBrainMergeTables.tasksEverywhere(CloudBrainMergeTables.recordsDeleteRule(CloudBrainMergeTables.task, partner: "place"))
    public static let kind = CloudBrainRecordKind(prefix: "task:", table: table, listedValues: ["title"])
    /// A connected task system's connection (connected-tasks.json), never its token.
    public static let systemKind = CloudBrainRecordKind(prefix: "task-system:", table: CloudBrainMergeTables.taskSystem, listedValues: ["name"])
    /// A CRM task link (task-config.json), name and on/off only: shown on the other Macs as a plain line.
    public static let linkKind = CloudBrainRecordKind(prefix: "task-link:", table: CloudBrainMergeTables.taskLink, listedValues: ["name"])
    /// A task a CRM task link sent to this Mac, shown on his other Macs as a read-only, never-started copy.
    public static let crmKind = CloudBrainRecordKind(prefix: "crm-task:", table: CloudBrainMergeTables.crmTask, listedValues: ["title"])
    /// A finished agent run of one of this app's tasks (task-runs.json), so the task's history is the same on every Mac.
    /// The signed run table's fields (`CloudBrainMergeTables.run`); every one is new in this domain, so all are version 2.
    public static let runTable = CloudBrainMergeTable(domain: domain, version: 2, classes: CloudBrainMergeTables.run.classes,
        introduced: Dictionary(uniqueKeysWithValues: CloudBrainMergeTables.run.classes.keys.map { ($0, 2) }))
    public static let runKind = CloudBrainRecordKind(prefix: "task-run:", table: runTable)
    public static let localKey = "local"
    /// The project a task belongs to, kept on this Mac when the project has no folder here yet (never sent).
    static let refField = "cloudProjectRef"
    /// The name of the Mac working the task (from the device list), on this Mac only; the card shows it.
    public static let workingOnNameField = "workingOnName"
    /// Parts of a task's page details that stay on the Mac that has them: delivery receipts of comments to agent
    /// sessions here, the repeat schedule (the Mac holding it makes the next copy, which then travels) and reminders
    /// (they fire on the Mac they were set on). Uploaded files travel: their row here, their bytes as task files (row I27).
    public static let detailLocalKeys = ["commentMeta", "reminders", "routine", "recurrenceRule", "routineError", "routineVersion", "occurrences", "nextId"]
    public static let exclusions = [
        "Tasks a connected task system (for example your task app) sends to one Mac's own address stay on that Mac; your other devices show which Mac has them. Connected systems your Macs read themselves are connected on every Mac.",
        "Who a task is assigned to travels, but a task is worked on one Mac only: on your other devices it never starts by itself, and its card says which Mac is working on it.",
        "A task's reminders and its repeat schedule stay on the Mac that has them. Files you uploaded into a task travel with it.",
        "A task that needs your approval needs it on every Mac; a copy saying it does not never turns approval off here.",
    ]
    public static let waitsForProject = "Waits until its project is on this Mac."
    public static let connectedSystem = "This task belongs to a connected task system; this Mac gets it from that system."
    public static let workedHereLine = "This task is being worked on this Mac; who it is assigned to changes here when that work stops."

    private let store: BackendTaskStore
    private nonisolated let deletes: RecordsDeleteLedger
    private let projects: @Sendable () async -> [BackendCloudKindsProject]?
    private let display: @Sendable () async -> Void
    private let kept: BackendCloudKindsKept?
    private var localDelete: (@Sendable (String, CloudDeleteActor) async throws -> Void)?
    private var arrivalEffects: (any BackendArrivalTaskEffects)?
    private var receiving: [String: (device: String, at: Int64)] = [:]
    private nonisolated let settle: BackendCloudKindsSettle
    /// Connected task systems this Mac reads itself, and this Mac's CRM task links (nil: not part of this run).
    private var systems: BackendConnectedTasksService?
    private var links: BackendTaskConfiguration?
    /// Whether the last pass read each list whole (only then can a missing one be a removal).
    private var systemsRead = false, linksRead = false, crmRead = false
    /// Tasks whose new fields this Mac may send (see `speaks`); once true it stays true.
    private var speaking = Set<String>()
    /// The plain lines about CRM task links that live on another device, for the Tasks page.
    public static let elsewhere = BackendCloudKindsElsewhere()

    public init(store: BackendTaskStore, projects: @escaping @Sendable () async -> [BackendCloudKindsProject]?,
                display: @escaping @Sendable () async -> Void = {}, kept: BackendCloudKindsKept? = nil,
                settle: BackendCloudKindsSettle = .init(quiet: 0, now: { 0 })) {
        self.deletes = store.recordDeletes
        self.store = store; self.projects = projects; self.display = display; self.kept = kept; self.settle = settle
    }

    // MARK: the shared form of a task

    /// The project a task on this Mac belongs to: the project it names itself (`projectId`, as the task list shows
    /// it), else the project whose folder holds the task's folder (the longest match), else the project it arrived
    /// with while that project has no folder here. Independent is no project.
    static func projectRef(_ row: NativeRPCValue, _ projects: [BackendCloudKindsProject]) -> NativeRPCValue? {
        if let id = row["projectId"].string, PROJProjects.isValidID(id) {
            return id == PROJProjects.independentID ? nil : .object([.init("projectId", .string(id))])
        }
        if let path = row["project"].string, !path.isEmpty {
            var best: (id: String, length: Int)?
            for project in projects {
                for folder in project.folders where !folder.isEmpty && (path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")) {
                    if best == nil || folder.count > best!.length { best = (project.id, folder.count) }
                }
            }
            if let best { return .object([.init("projectId", .string(best.id))]) }
        }
        if let id = row[refField]["projectId"].string, !id.isEmpty { return .object([.init("projectId", .string(id))]) }
        return nil
    }
    static func note(_ element: NativeRPCValue) -> NativeRPCValue {
        guard let fields = element.fields else { return element }
        return .object(fields.filter { CloudBrainMergeTables.noteKeys.contains($0.key) })
    }
    /// What travels of one task row: the signed table's travelling fields, where it is (list or Trash), its project.
    /// `everywhere`: the gate is open AND this Mac may send the new fields of this task (`speaks`); otherwise the
    /// record keeps the form an older Mac reads. `own`: this Mac's device id (names the Mac working the task).
    static func shared(_ row: NativeRPCValue, place: String, projects: [BackendCloudKindsProject],
                       everywhere: Bool = false, own: String? = nil) -> NativeRPCValue {
        var value = CloudBrainRecordAdapter.travelling(row, table: table).removing("place").removing("projectRef")
        value = value.setting("place", .string(place))
        if let ref = projectRef(row, projects) { value = value.setting("projectRef", ref) }
        if let notes = row["notes"].elements { value = value.setting("notes", .array(notes.map(note))) }
        if everywhere {
            if row["detail"].fields != nil { value = value.setting("detail", sharedDetail(row["detail"])) }
            // Which Mac works it: this one while a session (or Hoot's turn) for it runs here; a mark naming this Mac
            // is cleared (as null, so the clearing travels) once that work is over; another Mac's mark is kept.
            if let own, !own.isEmpty {
                if workedHere(row) { value = value.setting("workingOn", .string(own)) }
                else if let other = value["workingOn"].string, other != own {}
                else { value = value.setting("workingOn", .null) }
            }
        } else {
            for field in CloudBrainMergeTables.taskEverywhereFields { value = value.removing(field) }
        }
        return CloudBrainRecordAdapter.travelling(value, table: table)
    }
    static func isUpload(_ attachment: NativeRPCValue) -> Bool { attachment["kind"].string == "upload" }
    /// On a task's page details as they travel: its file list is whole, uploaded files included (sign in and everything
    /// comes, 27 Nov). A copy without it is from an older Mac that leaves uploaded files out; this Mac then keeps its own.
    static let uploadsTravelKey = "uploadsTravel"
    /// A scheduled comment not delivered yet stays on its Mac until it is posted (its delivery runs there).
    static func waitingComment(_ comment: NativeRPCValue, meta: NativeRPCValue) -> Bool {
        guard let id = comment["id"].string else { return false }
        return !meta[id]["scheduledFor"].isNullish && meta[id]["deliveredAt"].isNullish
    }
    /// A task's page details as they travel: without `detailLocalKeys` and comments still scheduled; its file list whole.
    static func sharedDetail(_ detail: NativeRPCValue) -> NativeRPCValue {
        guard detail.fields != nil else { return detail }
        var out = detail
        for key in detailLocalKeys { out = out.removing(key) }
        // The cut was made by the actual Arrival owner. Keep its uploaded-file references and
        // scheduled comment text; delivery receipts and schedules themselves remain local.
        let originalCut = detail[BackendTaskArrivalLinks.cutKey]["v"].number == 1
        // Uploaded files travel with the task: the list as it is, marked whole; the bytes go as task files (row I27).
        if !originalCut, detail["attachments"].elements != nil { out = out.setting(uploadsTravelKey, .bool(true)) }
        if let comments = detail["comments"].elements {
            let meta = detail["commentMeta"]
            out = out.setting("comments", .array(originalCut ? comments : comments.filter { !waitingComment($0, meta: meta) }))
        }
        return out
    }
    /// The page details this Mac stores for arriving ones: the arriving parts, plus this Mac's own local parts.
    /// `unsent`: uploads made on this Mac that it has not handed on yet (review 7D, P2-S7). Another Mac's whole list
    /// cannot have removed them, so they stay (and go out with this Mac's next pass).
    static func mergedDetail(_ incoming: NativeRPCValue, existing: NativeRPCValue?, unsent: Set<String> = []) -> NativeRPCValue {
        // A whole file list (from a Mac on this build) is taken as it is: an upload removed there goes here too.
        let whole = incoming[uploadsTravelKey].bool == true
        let incoming = incoming.fields != nil ? incoming.removing(uploadsTravelKey) : incoming
        guard let existing, existing.fields != nil else { return incoming }
        var out = incoming.fields != nil ? incoming : .object([])
        for key in detailLocalKeys where existing.has(key) { out = out.setting(key, existing[key]) }
        let uploads = (existing["attachments"].elements ?? []).filter { isUpload($0) && (!whole || unsent.contains($0["id"].string ?? "")) }
        if !uploads.isEmpty {
            let ids = Set((out["attachments"].elements ?? []).compactMap { $0["id"].string })
            out = out.setting("attachments", .array((out["attachments"].elements ?? []) + uploads.filter { !ids.contains($0["id"].string ?? "") }))
        }
        let meta = existing["commentMeta"]
        let waiting = (existing["comments"].elements ?? []).filter { waitingComment($0, meta: meta) }
        if !waiting.isEmpty {
            let ids = Set((out["comments"].elements ?? []).compactMap { $0["id"].string })
            out = out.setting("comments", .array((out["comments"].elements ?? []) + waiting.filter { !ids.contains($0["id"].string ?? "") }))
        }
        return out
    }
    /// Live state of work on a Mac: a session (or Hoot's turn) for the task runs here.
    static func workedHere(_ row: NativeRPCValue?) -> Bool {
        guard let row else { return false }
        return (!row["sessionId"].isNullish || row["hootTurnOpen"].bool == true) && row["result"].isNullish && row["stopped"].bool != true
    }
    /// Two shared values that differ only in `updatedAt` (touched by every save) are the same for settling.
    static func sameSettled(_ a: NativeRPCValue, _ b: NativeRPCValue) -> Bool {
        CloudBrainRecordAdapter.equal(a.removing("updatedAt"), b.removing("updatedAt"))
    }
    static func identity(_ id: String) -> (key: String, external: String)? {
        guard id.hasPrefix(localKey + ":") else { return nil }
        let external = String(id.dropFirst(localKey.count + 1))
        return external.isEmpty ? nil : (localKey, external)
    }
    /// The full row this Mac stores for a shared value: an existing row keeps everything that is this Mac's own; a new
    /// one is inert (stopped, unassigned) with its folder from the project's folder here, if any.
    /// `open`: the delete rule's gate is open, so the new fields (`taskEverywhereFields`) are taken; a new field the
    /// value does not carry never removes this Mac's own (an older copy simply does not know it).
    static func compose(_ value: NativeRPCValue, existing: NativeRPCValue?, projects: [BackendCloudKindsProject],
                        open: Bool = false, unsentUploads: Set<String> = []) -> (row: NativeRPCValue, trash: Bool) {
        var row: NativeRPCValue
        if let existing { row = existing } else {
            row = .object([.init(localKey, .bool(true)), .init("assignee", .object([.init("kind", .string("none"))])), .init("sessionId", .null),
                .init("process", .string("stopped")), .init("stopped", .bool(true)), .init("project", .string(""))])
        }
        let everywhere = Set(CloudBrainMergeTables.taskEverywhereFields)
        for (name, kind) in table.classes.sorted(by: { $0.key < $1.key }) where kind != .thisMac && name != "place" && name != "projectRef" {
            if kind == .identity, let existing, existing.has(name) { continue }
            if everywhere.contains(name) {
                guard open, value.has(name) else { continue }
                row = row.setting(name, name == "detail" ? mergedDetail(value[name], existing: existing?["detail"], unsent: unsentUploads) : value[name])
                continue
            }
            row = value.has(name) ? row.setting(name, value[name]) : row.removing(name)
        }
        row = arrivingAssignmentGuard(row, existing: existing)
        // The project: the task names it (`projectId`, what the task list files it under) and takes the project's
        // folder on this Mac. FAULT 15 Nov (MacBook, 9 of 10 tasks under the wrong project): the folder was set only
        // on first arrival or a project change, so a task that arrived before its project had a folder here kept ""
        // forever. Now an empty folder is filled whenever the project has one here (also `fillFolders`).
        let current = existing.flatMap { projectRef($0, projects)?["projectId"].string }
        if let id = value["projectRef"]["projectId"].string, !id.isEmpty {
            row = row.setting(refField, .object([.init("projectId", .string(id))])).setting("projectId", .string(id))
            let folder = projects.first { $0.id == id }?.folders.first ?? ""
            if current != id || (row["project"].string ?? "").isEmpty { row = row.setting("project", .string(folder)) }
        } else {
            row = row.removing(refField)
            // Moved out of its project on another device: it is no longer filed (or worked) under that project here.
            // Only from a Mac on this build (gate open): an older Mac cannot name a project kept by id alone.
            if open, current != nil { row = row.setting("projectId", .string(PROJProjects.independentID)).setting("project", .string("")) }
        }
        // CLOUD-KINDS-3: a task new to this Mac gets what every newly created task gets (`BackendTaskStore.putNow`):
        // an unassigned local task may be put under his approval here.
        if existing == nil, PCDecisions.eligible(row), row["assignee"]["kind"].string == "none" { row = row.setting("decisionEligible", .bool(true)) }
        return (row, value["place"].string == "trash")
    }

    /// THE ARRIVING-ASSIGNMENT GUARD (tasks everywhere, 15 Nov). A task is worked on ONE Mac. Every way the app starts
    /// work on a task (the engine's queue `pumpQueue`, a decision release, a lead seat's sweep, start after setup, a
    /// restart continuation) needs the task's own `stopped` to be off and its `process` queued/setup; both are this
    /// Mac's own fields and never travel. When who a task is assigned to arrives from another device and differs from
    /// what this Mac has (and no work for it runs here), the task is made inert here: stopped, nothing queued, no
    /// question or Hoot turn open. A person on this Mac can still start it here himself (reply, retry, reassign).
    static func arrivingAssignmentGuard(_ row: NativeRPCValue, existing: NativeRPCValue?) -> NativeRPCValue {
        if let existing {
            guard !workedHere(existing),
                  existing["assignee"] != row["assignee"] || existing["mainAssignee"] != row["mainAssignee"] else { return row }
        }
        var inert = row.setting("stopped", .bool(true)).setting("questionOpen", .bool(false)).setting("hootTurnOpen", .bool(false))
            .removing("awaitingSetup")
        if ["queued", "setup", "running"].contains(inert["process"].string ?? "") || existing == nil { inert = inert.setting("process", .string("stopped")) }
        return inert
    }

    private func rows() async throws -> [String: (place: String, row: NativeRPCValue)] {
        var result: [String: (place: String, row: NativeRPCValue)] = [:]
        for entry in try await store.cloudKindsTasks() {
            guard let id = entry.row["id"].string else { continue }
            result[Self.kind.entity(id)] = (entry.place, entry.row)
        }
        return result
    }
    public func count() async -> Int? {
        guard let all = try? await store.cloudKindsTasks() else { return nil }
        return all.filter { $0.place == "tasks" }.count
    }

    // MARK: CloudBrainRecordOwner

    public func cloudRecords() async throws -> [String: NativeRPCValue] {
        var all = try await rows()
        let known = await projects() ?? []
        if await fillFolders(all, known: known) { all = try await rows() }
        var current: [String: NativeRPCValue] = [:]
        let open = await deletes.isOpen()
        let own = deletes.ownDevice()
        for (entity, entry) in all {
            let row = RecordsDeleteLedger.wireRow(try await store.arrivalExportRow(entry.row), open: open)
            current[entity] = Self.shared(row, place: entry.place, projects: known, everywhere: open && speaks(entity), own: own)
        }
        if open {
            current.merge(await connectionRecords()) { first, _ in first }
            current.merge(await crmRecords(known: known, own: own)) { first, _ in first }
            current.merge(await runRecords()) { first, _ in first }
        } else { systemsRead = false; linksRead = false; crmRead = false }
        return settle.pass(current, same: Self.sameSettled)
    }

    /// May this Mac send the new fields of this task (`RecordsDeleteLedger.speaks`)? Once yes, always yes.
    private func speaks(_ entity: String) -> Bool {
        if speaking.contains(entity) { return true }
        guard deletes.speaks(entity, domain: Self.domain) else { return false }
        speaking.insert(entity)
        return true
    }
    private func markSpeaks(_ entity: String) {
        guard !speaking.contains(entity) else { return }
        speaking.insert(entity)
        try? deletes.markSpeaks(entity)
    }

    /// The folder fault, for tasks already here: a task filed under a project (it arrived with it) whose folder is
    /// empty takes the project's folder on this Mac as soon as the project has one. Only this Mac's own fields
    /// change (`project`, `projectId`), so nothing is sent; the Tasks page is refreshed.
    private func fillFolders(_ all: [String: (place: String, row: NativeRPCValue)], known: [BackendCloudKindsProject]) async -> Bool {
        var wrote = false
        for (_, entry) in all where (entry.row["project"].string ?? "").isEmpty {
            guard let id = entry.row[Self.refField]["projectId"].string, !id.isEmpty,
                  let folder = known.first(where: { $0.id == id })?.folders.first, !folder.isEmpty else { continue }
            var row = entry.row.setting("project", .string(folder))
            if row["projectId"].isNullish { row = row.setting("projectId", .string(id)) }
            if (try? await store.cloudKindsWrite(row, trash: entry.place == "trash")) != nil { wrote = true }
        }
        if wrote { await display() }
        return wrote
    }

    // MARK: connected task systems and CRM task links

    /// Hands the owner this Mac's connected task systems and CRM task links (composition, once). The person removing
    /// a connection here marks that removal to travel.
    public func setConnectedSystems(_ service: BackendConnectedTasksService?, links config: BackendTaskConfiguration?) async {
        systems = service; links = config
        let ledger = deletes
        await service?.setCloudRemoved { id in try? ledger.save("purged:" + BackendCloudKindsTasks.systemKind.entity(id), .bool(true)) }
        refreshElsewhere()
    }
    static func systemShared(_ row: NativeRPCValue) -> NativeRPCValue {
        var value = row
        if row["projectIdInferred"].bool == true { value = value.removing("projectId") }
        return CloudBrainRecordAdapter.travelling(value, table: systemKind.table)
    }
    static func linkShared(_ row: NativeRPCValue) -> NativeRPCValue {
        var value = NativeRPCValue.object([.init("keyId", row["keyId"])])
        if let name = row["name"].string { value = value.setting("name", .string(String(name.prefix(60)))) }
        value = value.setting("enabled", .bool(row["enabled"].bool == true))
        return CloudBrainRecordAdapter.travelling(value, table: linkKind.table)
    }
    static func elsewhereKey(_ entity: String) -> String { "elsewhere:" + entity }
    /// This Mac's connections and CRM links, and the links of other Macs held as they arrived (so this Mac never
    /// reports those changed or gone).
    private func connectionRecords() async -> [String: NativeRPCValue] {
        var out: [String: NativeRPCValue] = [:]
        systemsRead = false; linksRead = false
        if let systems, let rows = try? await systems.cloudConnectionRows() {
            systemsRead = true
            for row in rows { if let id = row["id"].string { out[Self.systemKind.entity(id)] = Self.systemShared(row) } }
        }
        if let links, let rows = try? await links.connectionViews() {
            linksRead = true
            for row in rows { if let key = row["keyId"].string, !key.isEmpty { out[Self.linkKind.entity(key)] = Self.linkShared(row) } }
        }
        for held in (try? deletes.savedAll(prefix: Self.elsewhereKey(Self.linkKind.prefix))) ?? [] {
            let entity = String(held.key.dropFirst(Self.elsewhereKey("").count))
            if out[entity] == nil { out[entity] = held.value["value"] }
        }
        return out
    }
    /// The plain lines for the Tasks page: one per CRM task link that sends its tasks to another Mac.
    private func refreshElsewhere() {
        let held = (try? deletes.savedAll(prefix: Self.elsewhereKey(Self.linkKind.prefix))) ?? []
        Self.elsewhere.set(held.compactMap { row -> String? in
            guard row.value["value"]["enabled"].bool != false else { return nil }
            let name = row.value["value"]["name"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "A connected CRM"
            let mac = row.value["mac"].string.flatMap { $0.isEmpty ? nil : $0 } ?? RecordsDeleteLedger.unknownMac
            return "\(name) sends its tasks to \(mac) only, so they are not in this list. Open them on \(mac)."
        }.sorted())
    }
    private func systemPlan(_ id: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
        guard let systems else { return .init(store: nil, waiting: Self.systemsNotHere) }
        guard let rows = try? await systems.cloudConnectionRows() else {
            throw CloudRecordRefusal(reason: "The connected task systems on this Mac cannot be read right now.")
        }
        let mine = rows.first { $0["id"].string == id }.map(Self.systemShared)
        guard let cloud else { return .init(store: nil) }
        guard await deletes.isOpen() else { return Self.gateWaits(mine, Self.systemShared(cloud)) }
        guard cloud["id"].string == id, id.hasPrefix("cts-"), let address = cloud["url"].string, let url = URL(string: address),
              (try? BackendConnectedTasksClient.checkEndpoint(url)) != nil else {
            return .init(store: mine, waiting: Self.systemAddressRefused)
        }
        return .init(store: Self.systemShared(cloud))
    }
    private func linkPlan(_ key: String, entity: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
        let ownRows = try? await links?.connectionViews()
        if let own = ownRows?.first(where: { $0["keyId"].string == key }) { return .init(store: Self.linkShared(own)) }
        let held = try deletes.saved(Self.elsewhereKey(entity))?["value"]
        guard let cloud else { return .init(store: nil) }
        guard await deletes.isOpen() else { return Self.gateWaits(held, Self.linkShared(cloud)) }
        return .init(store: Self.linkShared(cloud))
    }
    // MARK: read-only copies of CRM tasks (the lead's decision, 15 Nov: every number and every list the same)

    static func copyKey(_ entity: String) -> String { "copy:" + entity }
    /// The shared form of a CRM task this Mac receives: its task fields, the CRM's name, this Mac as its home.
    static func crmShared(_ row: NativeRPCValue, projects: [BackendCloudKindsProject], own: String?, system: String?) -> NativeRPCValue {
        var value = shared(row, place: "tasks", projects: projects, everywhere: true, own: own)
        value = CloudBrainRecordAdapter.travelling(value.merging(CloudBrainRecordAdapter.travelling(row, table: crmKind.table)), table: crmKind.table)
        if let notes = row["notes"].elements { value = value.setting("notes", .array(notes.map(note))) }
        if row["detail"].fields != nil { value = value.setting("detail", sharedDetail(row["detail"])) }
        if let own { value = value.setting("homeMac", .string(own)) }
        if let system, !system.isEmpty { value = value.setting("systemName", .string(String(system.prefix(60)))) }
        return value
    }
    /// The CRM tasks this Mac receives (sent as they are), and the copies held here, reported exactly as they
    /// arrived so a copy never sends a change of its own.
    private func crmRecords(known: [BackendCloudKindsProject], own: String?) async -> [String: NativeRPCValue] {
        crmRead = false
        guard let rows = try? await store.cloudLinkedTasks() else { return [:] }
        let names = await linkNames()
        var out: [String: NativeRPCValue] = [:]
        for row in rows {
            guard let id = row["id"].string, let key = row["keyId"].string, key != Self.localKey else { continue }
            let entity = Self.crmKind.entity(id)
            if !row[BackendTaskStore.copyField].isNullish {
                if let held = try? deletes.saved(Self.copyKey(entity)) { out[entity] = held }
            } else {
                out[entity] = Self.crmShared(row, projects: known, own: own, system: names[key])
            }
        }
        crmRead = true
        return out
    }
    private func linkNames() async -> [String: String] {
        var names: [String: String] = [:]
        for link in (try? await links?.connectionViews()) ?? [] {
            if let key = link["keyId"].string, let name = link["name"].string { names[key] = name }
        }
        return names
    }
    private func crmPlan(_ id: String, entity: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
        let rows: [NativeRPCValue]
        do { rows = try await store.cloudLinkedTasks() } catch { throw CloudRecordRefusal(reason: "The task list on this Mac cannot be read right now.") }
        let row = rows.first { $0["id"].string == id }
        // This Mac receives the task itself: the CRM's own copy here wins, always.
        if let row, row[BackendTaskStore.copyField].isNullish {
            let key = row["keyId"].string ?? ""
            return .init(store: Self.crmShared(row, projects: await projects() ?? [], own: deletes.ownDevice(), system: await linkNames()[key]))
        }
        let held = try deletes.saved(Self.copyKey(entity))
        guard let cloud else { return .init(store: nil) }
        guard await deletes.isOpen() else { return Self.gateWaits(held, CloudBrainRecordAdapter.travelling(cloud, table: Self.crmKind.table)) }
        guard let key = cloud["keyId"].string, key != Self.localKey, let external = cloud["externalTaskId"].string,
              cloud["id"].string == id, id == key + ":" + external else {
            return .init(store: held, waiting: Self.crmNotReadable)
        }
        return .init(store: CloudBrainRecordAdapter.travelling(cloud, table: Self.crmKind.table))
    }
    private func crmWrite(_ id: String, entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
        let rows = try await store.cloudLinkedTasks()
        let existing = rows.first { $0["id"].string == id }
        if let existing, existing[BackendTaskStore.copyField].isNullish { return }
        let before = try deletes.saved(Self.copyKey(entity))
        guard CloudBrainRecordAdapter.equal(before, expecting) else {
            throw CloudRecordRefusal(reason: "This task changed on this Mac while a change from another device was being applied; it is applied on the next try.")
        }
        let known = await projects() ?? [], own = deletes.ownDevice()
        let home = value["homeMac"].string ?? receiving[entity]?.device ?? ""
        let mac = await deletes.macName(home)
        let system = value["systemName"].string.flatMap { $0.isEmpty ? nil : $0 } ?? "its CRM"
        // Inert by construction: not local, unassigned work never starts here (the same guard as arriving assignments).
        var row = CloudBrainRecordAdapter.travelling(value, table: Self.crmKind.table)
            .setting(Self.localKey, .bool(false)).setting("sessionId", .null).setting("process", .string("stopped"))
            .setting(BackendTaskStore.copyField, .object([.init("device", .string(home)), .init("mac", .string(mac)), .init("system", .string(system))]))
        if let ref = value["projectRef"]["projectId"].string, !ref.isEmpty {
            row = row.setting("projectId", .string(ref)).setting(Self.refField, .object([.init("projectId", .string(ref))]))
                .setting("project", .string(known.first { $0.id == ref }?.folders.first ?? ""))
        } else { row = row.setting("project", .string("")) }
        if let device = value["workingOn"].string, !device.isEmpty, device != own {
            row = row.setting(Self.workingOnNameField, .string(await deletes.macName(device)))
        }
        row = Self.arrivingAssignmentGuard(row, existing: nil)
        do { try await store.cloudKindsWriteCopy(row) }
        catch let error as NativeRPCError { throw CloudRecordRefusal(reason: "Not applied on this Mac: " + error.message) }
        let held = CloudBrainRecordAdapter.travelling(value, table: Self.crmKind.table)
        try deletes.save(Self.copyKey(entity), held)
        settle.wrote(entity, held)
    }
    // MARK: the run history of tasks (sign in and everything comes, 27 Nov)

    static func runShared(_ row: NativeRPCValue) -> NativeRPCValue { CloudBrainRecordAdapter.travelling(row, table: runTable) }
    /// What an arriving run must be: a finished run of an agent, with its session or conversation and its times.
    static func finishedRun(_ value: NativeRPCValue, id: String) -> Bool {
        value["id"].string == id && value["agent_id"].string != nil && value["started_at"].number != nil && value["ended_at"].number != nil
            && (value["session_id"].string != nil || value["conversation_id"].string != nil)
    }
    /// The finished runs of this Mac's own tasks (a run still working is this Mac's live state and never travels).
    private func runRecords() async -> [String: NativeRPCValue] {
        guard let rows = try? await store.cloudKindsRuns() else { return [:] }
        var out: [String: NativeRPCValue] = [:]
        for row in rows { if let id = row["id"].string { out[Self.runKind.entity(id)] = Self.runShared(row) } }
        return out
    }
    private func runPlan(_ id: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
        let rows: [NativeRPCValue]
        do { rows = try await store.cloudKindsRuns() } catch { throw CloudRecordRefusal(reason: "The run history on this Mac cannot be read right now.") }
        let mine = rows.first { $0["id"].string == id }.map(Self.runShared)
        guard let cloud else { return .init(store: nil) }
        guard await deletes.isOpen() else { return Self.gateWaits(mine, Self.runShared(cloud)) }
        guard Self.finishedRun(cloud, id: id) else { return .init(store: mine, waiting: Self.runNotReadable) }
        return .init(store: Self.runShared(cloud))
    }
    private func runWrite(_ id: String, entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
        let before = try await store.cloudKindsRuns().first { $0["id"].string == id }.map(Self.runShared)
        guard CloudBrainRecordAdapter.equal(before, expecting) else {
            throw CloudRecordRefusal(reason: "This run changed on this Mac while a change from another device was being applied; it is applied on the next try.")
        }
        let shared = Self.runShared(value)
        guard Self.finishedRun(shared, id: id) else { throw CloudRecordRefusal(reason: Self.runNotReadable) }
        do { try await store.cloudKindsWriteRun(shared) }
        catch let error as NativeRPCError { throw CloudRecordRefusal(reason: "Not applied on this Mac: " + error.message) }
        settle.wrote(entity, shared)
        await display()
    }
    public static let runNotReadable = "This run of a task cannot be read safely on this Mac."
    public static let crmNotReadable = "This task from a connected CRM cannot be read safely on this Mac."
    public static let systemsNotHere = "Connected task systems are not part of this Mac's app yet."
    public static let systemAddressRefused = "The address of this connected task system is not one this Mac can use (it must start with https://)."
    public static let waitsForCloudHere = "This arrives by itself as soon as Cloud has finished starting on this Mac."
    /// C83 (22 Dec 2026): while the delete-rule gate is closed (on a new Mac: Cloud has not finished starting) a
    /// connection, CRM link, CRM task copy or run from the Cloud is not placed yet. It waits with a plain line, so it
    /// is looked at again when the gate opens (`cloudContext`), instead of being dropped without a word.
    static func gateWaits(_ have: NativeRPCValue?, _ cloud: NativeRPCValue) -> CloudBrainRecordPlan {
        .init(store: have, waiting: CloudBrainRecordAdapter.equal(have, cloud) ? nil : waitsForCloudHere)
    }

    public func cloudPlan(entity: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
        if let id = Self.runKind.id(of: entity) { return try await runPlan(id, cloud: cloud) }
        if let id = Self.crmKind.id(of: entity) { return try await crmPlan(id, entity: entity, cloud: cloud) }
        if let id = Self.systemKind.id(of: entity) { return try await systemPlan(id, cloud: cloud) }
        if let key = Self.linkKind.id(of: entity) { return try await linkPlan(key, entity: entity, cloud: cloud) }
        guard let id = Self.kind.id(of: entity) else { throw CloudRecordRefusal(reason: "This is not a task record.") }
        let all: [String: (place: String, row: NativeRPCValue)]
        do { all = try await rows() } catch { throw CloudRecordRefusal(reason: "The task list on this Mac cannot be read right now.") }
        guard let known = await projects() else { throw CloudRecordRefusal(reason: "The project list on this Mac cannot be read right now.") }
        let existing = all[entity]
        let open = await deletes.isOpen()
        let own = deletes.ownDevice()
        let mine = existing.map { Self.shared(RecordsDeleteLedger.wireRow($0.row, open: open), place: $0.place, projects: known,
                                              everywhere: open && speaks(entity), own: own) }
        // A purge applies only over Trash. A live local edit stays visible.
        guard let cloud else { return .init(store: existing?.place == "trash" ? nil : mine) }
        // Lead decision 2: a task this Mac aged out of its own Trash is not placed back into that Trash. A task put
        // back on another device (no longer in Trash there) arrives normally.
        if existing == nil, cloud["place"].string == "trash", try deletes.saved(RecordsDeleteLedger.agedKey(entity)) != nil {
            return .init(store: nil)
        }
        guard let identity = Self.identity(id), cloud["keyId"].string == identity.key, cloud["externalTaskId"].string == identity.external,
              cloud["id"].string == id else {
            return .init(store: mine, waiting: Self.connectedSystem)
        }
        if let projectID = cloud["projectRef"]["projectId"].string, !projectID.isEmpty, !known.contains(where: { $0.id == projectID }) {
            return .init(store: mine, waiting: Self.waitsForProject)
        }
        if cloud["place"].string == "trash" { try RecordsDeleteLedger.validate(cloud) }
        var next = cloud, held: [String: String] = [:]
        func hold(_ name: String, _ reason: String) {
            held[name] = reason
            next = mine?.has(name) == true ? next.setting(name, mine![name]) : next.removing(name)
        }
        if cloud.has("taskType"), !cloud["taskType"].isNullish, !CloudBrainMergeTables.taskTypes.contains(cloud["taskType"].string ?? "") {
            hold("taskType", "The kind of task set on another device is not one this Mac knows.")
        }
        if let model = cloud["model"].string, !model.isEmpty, !CloudBrainMergeTables.isValidModel(model) {
            hold("model", "The model set on another device is not one this Mac can use.")
        }
        if !["tasks", "trash"].contains(cloud["place"].string ?? "tasks") { hold("place", "Where the task is kept is not one this Mac knows.") }
        // CLOUD-KINDS-3 (Decker): the safe direction travels. "Needs your approval" arrives and is applied; an arriving
        // "no approval needed" never removes approval this Mac has.
        if cloud["decisionRequired"].bool != true, mine?["decisionRequired"].bool == true {
            hold("decisionRequired", "Approval for this task stays on until you turn it off on this Mac.")
        }
        if !CloudBrainMerge.mayApply(.shrink, before: mine?["tokenBudget"], after: cloud["tokenBudget"]) {
            hold("tokenBudget", "A larger spending limit for this task is never taken from another device.")
        }
        // Tasks everywhere: while work for this task runs on THIS Mac, an assignment made on another device waits (the
        // session here keeps the agent it was started for); it is taken once that work stops.
        if open, Self.workedHere(existing?.row), cloud.has("assignee") || cloud.has("mainAssignee"),
           cloud["assignee"] != mine?["assignee"] || cloud["mainAssignee"] != mine?["mainAssignee"] {
            hold("assignee", Self.workedHereLine); hold("mainAssignee", Self.workedHereLine)
        }
        if let notes = cloud["notes"].elements {
            var merged = notes.map(Self.note)
            // The shared list keeps the newest 100 comments; older ones still on this Mac are kept here, never dropped.
            if notes.count >= 100, let local = existing?.row["notes"].elements {
                let ids = Set(merged.map(CloudBrainMerge.elementID))
                let older = local.map(Self.note).filter { !ids.contains(CloudBrainMerge.elementID($0)) }
                merged = (older + merged).sorted { ($0["at"].number ?? 0) < ($1["at"].number ?? 0) }
            }
            next = next.setting("notes", .array(merged))
        }
        // Exactly what this Mac will hold after the write, so the write is never sent back as a change of its own.
        // A copy carrying the new fields makes this Mac speak for them from then on (`cloudWrite`).
        let composed = Self.compose(next, existing: existing?.row, projects: known, open: open)
        let everywhere = open && (speaks(entity) || Self.carriesNewFields(cloud))
        let stored = Self.shared(composed.row, place: composed.trash ? "trash" : "tasks", projects: known, everywhere: everywhere, own: own)
        return .init(store: stored, held: held)
    }
    /// Uploads in this Mac's row that are not in the value it last handed on (nil = nothing handed on yet in this run:
    /// every upload counts as sent, as before).
    static func unsentUploads(_ row: NativeRPCValue?, handedOn: NativeRPCValue?) -> Set<String> {
        guard let row, let handedOn else { return [] }
        let sent = Set((handedOn["detail"]["attachments"].elements ?? []).compactMap { $0["id"].string })
        return Set((row["detail"]["attachments"].elements ?? []).filter(isUpload).compactMap { $0["id"].string }).subtracting(sent)
    }
    static func withoutUploads(_ row: NativeRPCValue, _ ids: Set<String>) -> NativeRPCValue {
        guard !ids.isEmpty, let list = row["detail"]["attachments"].elements else { return row }
        return row.setting("detail", row["detail"].setting("attachments", .array(list.filter { !ids.contains($0["id"].string ?? "") })))
    }
    static func carriesNewFields(_ value: NativeRPCValue) -> Bool {
        CloudBrainMergeTables.taskEverywhereFields.contains { value.has($0) }
    }
    public func cloudWrite(entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
        if CloudArrivalWriteLifetime.current != nil,
          Self.crmKind.id(of: entity) != nil || Self.systemKind.id(of: entity) != nil || Self.linkKind.id(of: entity) != nil
            || Self.runKind.id(of: entity) != nil {
          throw ArrivalReceiveFailure.unsupportedPlacement
        }
        if let id = Self.runKind.id(of: entity) { return try await runWrite(id, entity: entity, value: value, expecting: expecting) }
        if let id = Self.crmKind.id(of: entity) { return try await crmWrite(id, entity: entity, value: value, expecting: expecting) }
        if let id = Self.systemKind.id(of: entity) { return try await systemWrite(id, entity: entity, value: value, expecting: expecting) }
        if Self.linkKind.id(of: entity) != nil { return try await linkWrite(entity, value: value, expecting: expecting) }
        let all = try await rows()
        guard let known = await projects() else { throw CloudRecordRefusal(reason: "The project list on this Mac cannot be read right now.") }
        let existing = all[entity]
        let open = await deletes.isOpen()
        let own = deletes.ownDevice()
        let exportRow: NativeRPCValue?
        if let existing { exportRow = try await store.arrivalExportRow(existing.row) }
        else { exportRow = nil }
        let before = exportRow.map { Self.shared(RecordsDeleteLedger.wireRow($0, open: open), place: existing?.place ?? "tasks", projects: known,
                                                everywhere: open && speaks(entity), own: own) }
        guard CloudBrainRecordAdapter.equal(before, expecting) else {
            throw CloudRecordRefusal(reason: "This task changed on this Mac while a change from another device was being applied; it is applied on the next try.")
        }
        var value = value
        if value["place"].string == "trash", value["deletedGroup"].string == nil {
            let who = try await deletes.arriving(value, entity: entity, device: receiving[entity]?.device ?? "", at: Int64(value["deletedAt"].number ?? Double(receiving[entity]?.at ?? deletes.now())))
            value = value.merging(RecordsDeleteLedger.metadata(who.intent(place: entity, scope: .everywhere), macName: who.macName))
        }
        let unsent = Self.unsentUploads(existing?.row, handedOn: settle.handedOn(entity))
        var composed = Self.compose(value, existing: existing?.row, projects: known, open: open, unsentUploads: unsent)
        // The card on this Mac names the Mac working the task, from the device list (never an id on the page).
        if open, let device = composed.row["workingOn"].string, !device.isEmpty, device != own {
            composed.row = composed.row.setting(Self.workingOnNameField, .string(await deletes.macName(device)))
        } else {
            composed.row = composed.row.removing(Self.workingOnNameField)
        }
        let lifetime = CloudArrivalWriteLifetime.current
        if let incoming = BackendTaskArrivalImport.current {
            guard let lifetime, open, !composed.trash, incoming.operation.entityId == entity else { throw CloudFailure.unavailable }
            let shared = Self.shared(RecordsDeleteLedger.wireRow(composed.row, open: open), place: "tasks", projects: known,
              everywhere: true, own: own)
            let settling = settle
            try await store.arrivalWriteFields(composed.row, expecting: existing?.row,
              operation: incoming.operation, links: incoming.links, heads: deletes.arrivalHeads(entity),
              lifetime: lifetime, bookkeeping: { settling.wrote(entity, shared) })
            return
        }
        do {
            if let lifetime, composed.row["detail"][BackendTaskArrivalLinks.cutKey]["v"].number == 1 {
              let shared = Self.shared(RecordsDeleteLedger.wireRow(composed.row, open: open), place: composed.trash ? "trash" : "tasks",
                projects: known, everywhere: true, own: own)
              let settling = settle
              try await store.arrivalWriteLegacyFields(composed.row, trash: composed.trash, expecting: existing?.row,
                lifetime: lifetime, bookkeeping: { settling.wrote(entity, shared) })
              return
            }
            else if let lifetime { try await store.arrivalE2Write(composed.row, trash: composed.trash, lifetime: lifetime) }
            else { try await store.cloudKindsWrite(composed.row, trash: composed.trash) }
        }
        catch let error as NativeRPCError { throw CloudRecordRefusal(reason: "Not applied on this Mac: " + error.message) }
        let finish = {
            if open, Self.carriesNewFields(value) { self.markSpeaks(entity) }
            if !composed.trash { try self.deletes.clearSaved(RecordsDeleteLedger.agedKey(entity)) }
            if let before, !CloudBrainRecordAdapter.equal(before, value) { self.kept?.keep(record: entity, value: before) }
            // An upload kept as not sent yet is not counted as handed on: it still goes out with the next pass.
            self.settle.wrote(entity, Self.shared(RecordsDeleteLedger.wireRow(Self.withoutUploads(composed.row, unsent), open: open), place: composed.trash ? "trash" : "tasks", projects: known,
                                             everywhere: open && self.speaks(entity), own: own))
        }
        if let lifetime { try lifetime.withMutation(finish) }
        else { try finish() }
    }
    private func systemWrite(_ id: String, entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
        guard let systems else { throw CloudRecordRefusal(reason: Self.systemsNotHere) }
        let before = try await systems.cloudConnectionRows().first { $0["id"].string == id }.map(Self.systemShared)
        guard CloudBrainRecordAdapter.equal(before, expecting) else {
            throw CloudRecordRefusal(reason: "This connection changed on this Mac while a change from another device was being applied; it is applied on the next try.")
        }
        do { try await systems.cloudPutConnection(value) }
        catch let error as NativeRPCError { throw CloudRecordRefusal(reason: "Not applied on this Mac: " + error.message) }
        if let after = try await systems.cloudConnectionRows().first(where: { $0["id"].string == id }) { settle.wrote(entity, Self.systemShared(after)) }
    }
    private func linkWrite(_ entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
        let before = try deletes.saved(Self.elsewhereKey(entity))?["value"]
        guard CloudBrainRecordAdapter.equal(before, expecting) else {
            throw CloudRecordRefusal(reason: "This connection changed on this Mac while a change from another device was being applied; it is applied on the next try.")
        }
        let shared = Self.linkShared(value)
        let mac = await deletes.macName(receiving[entity]?.device ?? "")
        try deletes.save(Self.elsewhereKey(entity), .object([.init("value", shared), .init("mac", .string(mac))]))
        settle.wrote(entity, shared)
        refreshElsewhere()
    }
    public func cloudImported(_ entities: [String]) async { await display() }
    public func cloudContext() async -> String {
        guard let known = await projects() else { return "projects:?" }
        // C83: the gate too, so records that wait for it are placed at the next pass after it opens.
        let gate = await deletes.isOpen() ? "open" : "closed"
        return "projects:" + known.map(\.id).sorted().joined(separator: ",") + ";gate:" + gate
    }
    /// C83: connections, CRM links, CRM task copies and runs that arrived while the gate was closed were dropped by
    /// earlier versions without a waiting line; they are looked at again. Plain tasks never were.
    public func cloudLooksAgainIfUnplaced(entity: String) async -> Bool {
        Self.systemKind.id(of: entity) != nil || Self.linkKind.id(of: entity) != nil
            || Self.crmKind.id(of: entity) != nil || Self.runKind.id(of: entity) != nil
    }

    public nonisolated func adapter(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins) throws -> CloudBrainRecordAdapter {
        try deletes.bind(store: store, account: account)
        return try deletes.arrivalRecordAdapter(owner: self, store: store, account: account, origins: origins)
    }
    public func setLocalDelete(_ remove: @escaping @Sendable (String, CloudDeleteActor) async throws -> Void) { localDelete = remove }
    public func setArrivalEffects(_ effects: any BackendArrivalTaskEffects) { arrivalEffects = effects }
    /// `serviceTime`: the sync engine's service clock (`engine.serviceTime()`), nil while it is not known. The Trash
    /// ages by it alone, on this Mac only (lead decision 2); without it nothing ages.
    public nonisolated func configureDeleteRule(gate: @escaping @Sendable () async -> Bool, macNames: @escaping @Sendable (String) async -> String,
                                                serviceTime: (@Sendable () -> Int64?)? = nil) {
        deletes.configure(gate: gate, macNames: macNames, serviceTime: serviceTime)
    }
    public func cloudPendingRemovals() async throws -> [String] { try deletes.pending(prefix: "task:") }
    public func cloudMissing(entity: String, last: NativeRPCValue) async throws -> CloudBrainRecordMissing {
        // A run this Mac no longer keeps (its run list keeps the newest 1,000) stays in the Cloud and on the other Macs.
        if Self.runKind.id(of: entity) != nil { return .keep }
        // A CRM task this Mac received that is gone from its whole, readable list: its copies go. A copy here is never
        // the source of a removal.
        if Self.crmKind.id(of: entity) != nil {
            let copy = try deletes.saved(Self.copyKey(entity)) != nil
            return crmRead && !copy ? .remove(metadata: nil) : .keep
        }
        // A connected task system: only one the person removed here (`setCloudRemoved`), read whole this pass.
        if Self.systemKind.id(of: entity) != nil {
            let removed = try deletes.saved("purged:" + entity) != nil
            return systemsRead && removed ? .remove(metadata: nil) : .keep
        }
        // A CRM task link of this Mac that is gone from its whole, readable list (one of another Mac is never missing).
        if Self.linkKind.id(of: entity) != nil {
            let another = try deletes.saved(Self.elsewhereKey(entity)) != nil
            return linksRead && !another ? .remove(metadata: nil) : .keep
        }
        guard try deletes.saved("purged:" + entity) != nil else { return .keep }
        return .remove(metadata: nil)
    }
    public func cloudRestoring(entity: String) async throws -> Bool { try deletes.restoring(entity) }
    public func cloudCaptured(entity: String, removed: Bool) async throws { try deletes.captured(entity, removed: removed) }
    public func cloudReceiving(entity: String, device: String, at: Int64) async { receiving[entity] = (device, at) }
    public func cloudRemove(entity: String, expecting: NativeRPCValue?, removal: NativeRPCValue, device: String, at: Int64) async throws {
        // Run history is never removed from another device; this Mac keeps the runs it has.
        if Self.runKind.id(of: entity) != nil { return }
        if let id = Self.crmKind.id(of: entity) {
            // Only ever the copy; a task this Mac receives itself is the CRM's and is never removed from the Cloud.
            guard try deletes.saved(Self.copyKey(entity)) != nil else { return }
            try await store.cloudKindsRemoveCopy(id)
            try deletes.clearSaved(Self.copyKey(entity))
            await display()
            return
        }
        if let id = Self.systemKind.id(of: entity) {
            guard let systems else { return }
            let before = try await systems.cloudConnectionRows().first { $0["id"].string == id }.map(Self.systemShared)
            guard CloudBrainRecordAdapter.equal(before, expecting) else { throw CloudRecordRefusal(reason: "This connection changed while its removal arrived.") }
            try await systems.cloudRemoveConnection(id)
            return
        }
        if Self.linkKind.id(of: entity) != nil {
            try deletes.clearSaved(Self.elsewhereKey(entity))
            refreshElsewhere()
            return
        }
        guard let id = Self.kind.id(of: entity) else { throw CloudFailure.invalidRequest }
        let rows = try await rows()
        guard let existing = rows[entity], existing.place == "trash" else { return }
        let known = await projects() ?? []
        let open = await deletes.isOpen()
        let before = Self.shared(RecordsDeleteLedger.wireRow(existing.row, open: open), place: existing.place, projects: known,
                                 everywhere: open && speaks(entity), own: deletes.ownDevice())
        guard CloudBrainRecordAdapter.equal(before, expecting) else { throw CloudRecordRefusal(reason: "This task changed while its purge arrived.") }
        try await store.cloudKindsPurge(id)
    }
    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
        var removed: [CloudDeleteItem] = []
        for item in items {
            let id = Self.kind.id(of: item.id) ?? item.id
            guard let row = try await store.byID(id), row.isLocal else { continue }
            if let remove = localDelete ?? deletes.taskDeleter() { try await remove(id, actor) }
            else { try await store.moveToTrash(id, deletedBy: actor) }
            removed.append(.init(id: Self.kind.entity(id), kind: "task", name: row.value["title"].string ?? item.name))
        }
        return .init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent, at: actor.at, items: removed)
    }
    public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        for item in items { _ = try await store.restore(Self.kind.id(of: item.id) ?? item.id) }
        return items
    }
    /// "Put back all" (lead decision 4): every item is tried; one that fails never stops the rest. The answer names
    /// what came back and what did not.
    public func putBackAll(_ group: String) async throws -> RecordsPutBackAnswer {
        guard let found = try await binGroups().first(where: { $0.id == group }) else { return .init(restored: [], notRestored: []) }
        var restored: [CloudDeleteItem] = [], failed: [CloudDeleteItem] = []
        for item in found.items {
            do { _ = try await store.restore(Self.kind.id(of: item.id) ?? item.id); restored.append(item) }
            catch { failed.append(item) }
        }
        return .init(restored: restored, notRestored: failed)
    }
    public func notHere() async throws -> [CloudNotHereItem] { [] }
    public func binGroups() async throws -> [CloudBinGroup] {
        var result: [(CloudDeleteItem, CloudDeleteActor)] = []
        await deletes.refreshOwnName()
        let local = deletes.actor(by: "me")
        for row in try await store.inTrash() where row.isLocal {
            let entity = Self.kind.entity(row.id)
            let actor: CloudDeleteActor
            if row.value["deletedGroup"].string == nil {
                let at = Int64(row.value["deletedAt"].number ?? 0)
                actor = .init(by: .person, mac: local.mac, macName: local.macName, at: at, group: "before:" + local.mac + ":" + String(at / 86_400_000))
            } else if UUID(uuidString: row.value["deletedGroup"].string ?? "") != nil {
                // Lead decision 6: a row whose attribution does not read is left out (one line, never its text).
                do {
                    actor = try await deletes.arriving(row.value, entity: entity, device: row.value["deletedOn"].string ?? "", at: Int64(row.value["deletedAt"].number ?? 0))
                } catch {
                    RecordsDeleteLedger.skippedRow("task")
                    continue
                }
            } else {
                let name = row.value["deletedMacName"].string ?? RecordsDeleteLedger.unknownMac
                actor = .init(by: .person, mac: row.value["deletedOn"].string ?? "", macName: name,
                    at: Int64(row.value["deletedAt"].number ?? 0), group: row.value["deletedGroup"].string ?? "")
            }
            result.append((.init(id: entity, kind: "task", name: row.value["title"].string ?? "Task"), actor))
        }
        return RecordsDeleteLedger.groups(result)
    }
    public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] { try await putBackAll(group).restored }
    public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
        for item in items { try await store.purgeTrash(Self.kind.id(of: item.id) ?? item.id) }
    }

}

/// What one "Put back all" press brought back and what it could not, by item (pages show the names only).
public struct RecordsPutBackAnswer: Sendable, Equatable {
    public let restored: [CloudDeleteItem]
    public let notRestored: [CloudDeleteItem]
    public init(restored: [CloudDeleteItem], notRestored: [CloudDeleteItem]) { self.restored = restored; self.notRestored = notRestored }
    /// One plain line, names only: "Put back: Reviewer, Writer. Not put back: Planner."
    public var line: String {
        var parts: [String] = []
        if !restored.isEmpty { parts.append("Put back: " + restored.map(\.name).joined(separator: ", ") + ".") }
        if !notRestored.isEmpty { parts.append("Not put back: " + notRestored.map(\.name).joined(separator: ", ") + ".") }
        return parts.isEmpty ? "Nothing to put back." : parts.joined(separator: " ")
    }
}

/// The Tasks page's plain lines about CRM task links that send their tasks to another Mac (read by the task state).
public final class BackendCloudKindsElsewhere: @unchecked Sendable {
    private let lock = NSLock()
    private var current: [String] = []
    public init() {}
    public var lines: [String] { lock.withLock { current } }
    func set(_ lines: [String]) { lock.withLock { current = lines } }
}

/// The record owners' bookkeeping, not another Bin. Bytes live in the existing keeper (agents/projects)
/// or tasks.json's Trash. The lock also orders adapter binding with owner reads; no lock is held across await.
final class RecordsDeleteLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var root: URL?
    private var opened: BackendCloudBrainFilesDatabase?
    private var keeper: BackendCloudVersionKeeper?
    private var link: (CloudBrainAgentsStore, CloudBrainAgentsAccount)?
    private var taskDelete: (@Sendable (String, CloudDeleteActor) async throws -> Void)?
    private weak var taskAdapter: CloudBrainRecordAdapter?
    private weak var taskAdapterOwner: BackendCloudKindsTasks?
    private var taskAdapterAccount: CloudBrainAgentsAccount?
    private var taskAdapterFile: URL?
    private var gate: @Sendable () async -> Bool = { false }
    private var macNames: @Sendable (String) async -> String = { _ in RecordsDeleteLedger.unknownMac }
    /// Review A2 / lead decision 2: the SERVICE clock only (nil while it is not known). The Trash and the keeper Bin
    /// age by it; until it is known nothing ages at all, so a Mac with a wrong clock can empty nothing.
    private var serviceTime: (@Sendable () -> Int64?)?
    /// Review A7 / lead decision 5: this Mac's name from the device list (the composition's `macNames`), cached;
    /// never `Host.current()`, which can block for seconds.
    private var ownName: String?
    static let unknownMac = "another device"
    static let thisMac = "this Mac"
    static let log = Logger(subsystem: "dev.terminaldeck.app", category: "records-delete")
    init(root: URL? = nil) { self.root = root }
    func setTaskDeleter(_ remove: @escaping @Sendable (String, CloudDeleteActor) async throws -> Void) {
        lock.withLock { taskDelete = remove }
    }
    func taskDeleter() -> (@Sendable (String, CloudDeleteActor) async throws -> Void)? { lock.withLock { taskDelete } }
    func bind(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount) throws {
        try lock.withLock {
            let next = store.file.deletingLastPathComponent().appendingPathComponent("records-delete")
            // Owners with local persistence keep their state across sign-in/offline deletes. Binding must
            // never hide an existing intent or Bin. Owners without local persistence use the account's folder.
            if root == nil { root = next }
            let destination = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: store.file.deletingLastPathComponent()))
            let location = try db().first("SELECT path,migrated FROM record_delete_keeper_location WHERE id=1")
            let fallbackRoot = BackendCloudVersionKeeper.root(besideStateRoot: root!)
            let fallback: BackendCloudVersionKeeper?
            if location?.int(1) != 1, FileManager.default.fileExists(atPath: fallbackRoot.appendingPathComponent("versions.sqlite").path), fallbackRoot != destination.root {
                fallback = BackendCloudVersionKeeper(root: fallbackRoot)
            } else { fallback = nil }
            if link == nil, let keeper = fallback {
                // A first-ever offline delete used the keeper before an account existed. Copy its owned store
                // for safety, then copy its rows into the account's EXISTING keeper. Delete nothing in migration.
                if FileManager.default.fileExists(atPath: keeper.root.path) {
                    let safety = keeper.root.deletingLastPathComponent().appendingPathComponent("versions-before-records-" + UUID().uuidString.lowercased())
                    try FileManager.default.copyItem(at: keeper.root, to: safety)
                }
                for kind in ["agent", "project"] {
                    for row in try keeper.versions(kind: kind) {
                        guard let bytes = keeper.content(kind: kind, sha256: row.sha256) else { throw CloudFailure.unavailable }
                        _ = try destination.keep(kind: kind, itemKey: row.itemKey, name: row.name, place: row.place, at: row.at,
                            device: row.device, content: bytes, now: row.keptUntil - CloudBinGroup.retentionMilliseconds)
                    }
                    for row in try keeper.binAll(kind: kind) {
                        guard let bytes = keeper.content(kind: kind, sha256: row.sha256) else { throw CloudFailure.unavailable }
                        _ = try destination.binPut(kind: kind, itemKey: row.itemKey, name: row.name, place: row.place, path: row.path,
                            removedAt: row.removedAt, device: row.device, content: bytes, shown: row.shown,
                            now: row.keptUntil - CloudBinGroup.retentionMilliseconds)
                    }
                }
            }
            try db().run("INSERT OR REPLACE INTO record_delete_keeper_location(id,path,migrated) VALUES (1,?,1)", [.text(destination.root.path)])
            keeper = destination
            link = (store, account)
        }
    }
    func configure(gate: @escaping @Sendable () async -> Bool, macNames: @escaping @Sendable (String) async -> String,
                   serviceTime: (@Sendable () -> Int64?)? = nil) {
        lock.withLock {
            self.gate = gate; self.macNames = macNames
            if let serviceTime { self.serviceTime = serviceTime }
        }
    }
    /// The service clock now, or nil while it is not known (then nothing ages).
    func serviceNow() -> Int64? { let read = lock.withLock { serviceTime }; return read?() }
    func isOpen() async -> Bool { await refreshOwnName(); let read = lock.withLock { gate }; return await read() }
    func macName(_ device: String) async -> String {
        let read = lock.withLock { macNames }
        return await read(device)
    }
    /// Reads this Mac's own name from the device list once more (every capture pass and every delete).
    func refreshOwnName() async {
        guard let device = lock.withLock({ link?.1.deviceID }) else { return }
        let name = await macName(device)
        guard !name.isEmpty, name != Self.unknownMac else { return }
        lock.withLock { ownName = name }
    }
    func ownMacName() -> String { lock.withLock { ownName } ?? Self.thisMac }
    /// Who is deleting, with this Mac's name freshly read from the device list.
    func currentActor(by: String = BackendTaskActor.current) async -> CloudDeleteActor {
        await refreshOwnName()
        return actor(by: by)
    }
    func actor(by: String = BackendTaskActor.current) -> CloudDeleteActor {
        let (context, name) = lock.withLock { (link, ownName) }
        let person = by == "me" || BackendTaskActor.deviceActorName(by) != nil
        return .init(by: person ? .person : .ai, mac: context?.1.deviceID ?? "this-mac",
            macName: name ?? Self.thisMac, session: nil,
            agent: person ? nil : (by == "hoot" ? "Hoot" : BackendTaskActor.appActorName(by)), at: context?.0.clock.read() ?? Int64(BackendTaskValues.time()), group: UUID().uuidString.lowercased())
    }
    func now() -> Int64 { lock.withLock { link?.0.clock.read() ?? Int64(BackendTaskValues.time()) } }
    /// This Mac's device id in the account, nil before the adapter is bound.
    func ownDevice() -> String? { lock.withLock { link?.1.deviceID } }
    /// Tasks everywhere: may this Mac send the new fields of `entity`? Yes for a record with no history yet (made
    /// here, never synced) and for one whose first revision this Mac made; for a record another Mac made, only once
    /// this Mac has applied a copy of it carrying those fields (`markSpeaks`). So a Mac never sends its inert local
    /// "stopped, unassigned" as if the person had changed them when the gate first opens.
    func speaks(_ entity: String, domain: String) -> Bool {
        if (try? saved("speaks:" + entity)) != nil { return true }
        let context = lock.withLock { link }
        guard let context, let key = try? CloudBrainRecordKey(domain: domain, entity: entity),
              let graph = try? context.0.graph(key) else { return false }
        if graph.nodes.isEmpty { return true }
        let roots = graph.nodes.values.filter { $0.parents.isEmpty }
        let first = roots.filter { !$0.baseline }.min { $0.time < $1.time } ?? roots.min { $0.time < $1.time }
        guard first?.device == context.1.deviceID else { return false }
        try? markSpeaks(entity)
        return true
    }
    func markSpeaks(_ entity: String) throws { try save("speaks:" + entity, .bool(true)) }
    /// Saved values whose key starts with `prefix` (bookkeeping only).
    func savedAll(prefix: String) throws -> [(key: String, value: NativeRPCValue)] {
        try lock.withLock {
            try db().rows("SELECT entity, value FROM record_delete_saved WHERE substr(entity, 1, length(?)) = ? ORDER BY entity",
                          [.text(prefix), .text(prefix)]).map { row in (key: row.text(0), value: try NativeRPCValue.parseJSON(row.data(1) ?? Data())) }
        }
    }
    private func db() throws -> BackendCloudBrainFilesDatabase {
        if let opened { return opened }
        guard let root else { throw CloudFailure.gateClosed }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = try BackendCloudBrainFilesDatabase(path: root.appendingPathComponent("state.sqlite").path, engineTables: false)
        _ = try CloudDeleteState(files: db)
        try db.exec("CREATE TABLE IF NOT EXISTS record_delete_saved(entity TEXT PRIMARY KEY, value BLOB NOT NULL, restoring INTEGER NOT NULL DEFAULT 0); CREATE TABLE IF NOT EXISTS record_delete_seen(entity TEXT PRIMARY KEY, at INTEGER NOT NULL); CREATE TABLE IF NOT EXISTS record_delete_keeper_location(id INTEGER PRIMARY KEY CHECK(id=1),path TEXT NOT NULL,migrated INTEGER NOT NULL)")
        opened = db
        return db
    }
    private func bin() throws -> BackendCloudVersionKeeper {
        // Another record owner may have completed the one offline-to-account migration on this shared state.
        let location = try db().first("SELECT path FROM record_delete_keeper_location WHERE id=1")?.string(0)
        let known = location.map { URL(fileURLWithPath: $0) }
        if let keeper, known == nil || keeper.root == known { return keeper }
        guard let root else { throw CloudFailure.gateClosed }
        let state = link?.0.file.deletingLastPathComponent() ?? root
        let keeper = BackendCloudVersionKeeper(root: known ?? BackendCloudVersionKeeper.root(besideStateRoot: state))
        self.keeper = keeper
        return keeper
    }
    func pending(prefix: String) throws -> [String] {
        try lock.withLock { try db().rows("SELECT place FROM cloud_delete_intents ORDER BY place").map { $0.text(0) }.filter { $0.hasPrefix(prefix) } }
    }
    func hasHistory(_ entity: String, domain: String) throws -> Bool {
        let context = lock.withLock { link }
        guard let context else { return false }
        return try !context.0.graph(CloudBrainRecordKey(domain: domain, entity: entity)).nodes.isEmpty
    }
    func intent(_ entity: String) throws -> CloudDeleteIntent? { try lock.withLock { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").intent(at: entity) } }
    func saveIntent(_ intent: CloudDeleteIntent) throws { try arrivalMutation { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").putIntent(intent) } }
    func clearIntent(_ entity: String) throws {
      try arrivalMutation {
        let state = try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline")
        if let group = BackendArrivalB9KeeperTransactions.restoringGroup, let current = try state.intent(at: entity), current.group != group {
          throw CloudFailure.versionChanged
        }
        try state.clearIntent(at: entity)
      }
    }
    func mark(_ entity: String) throws -> CloudDeleteMark? { try arrivalMutation { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").mark(at: entity) } }
    func mark(_ entity: String, _ mark: CloudLocalMark, at: Int64) throws {
        try arrivalMutation { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").putMark(.init(place: entity, mark: mark, at: at)) }
    }
    func marks() throws -> [CloudDeleteMark] { try lock.withLock { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").marks() } }
    func clearMark(_ entity: String) throws {
      try arrivalMutation {
        let state = try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline")
        if BackendArrivalB9KeeperTransactions.markPlaces.contains(entity) {
          guard try state.mark(at: entity) == BackendArrivalB9KeeperTransactions.marks[entity] else { throw CloudFailure.versionChanged }
        }
        try state.clearMark(at: entity)
      }
    }
    func save(_ entity: String, _ value: NativeRPCValue, restoring: Bool = false) throws {
        try arrivalMutation { try saveUnlocked(entity, value, restoring: restoring) }
    }
    private func saveUnlocked(_ entity: String, _ value: NativeRPCValue, restoring: Bool) throws {
        let bytes = try value.encodedJSON()
        // s31 (26 Dec, profile): every agent's value was written again at every pass (10 s), changed or not.
        if try db().first("SELECT 1 FROM record_delete_saved WHERE entity=? AND value=? AND typeof(value)='blob' AND restoring>=?",
                          [.text(entity), .blob(bytes), .int(restoring ? 1 : 0)]) != nil { return }
        try db().run("INSERT INTO record_delete_saved(entity,value,restoring) VALUES (?,?,?) ON CONFLICT(entity) DO UPDATE SET value=excluded.value, restoring=MAX(record_delete_saved.restoring, excluded.restoring)", [.text(entity), .blob(bytes), .int(restoring ? 1 : 0)])
    }
    /// A new delete is never a put back: a put-back flag left from before it is dropped (lead decision 1).
    func clearRestoring(_ entity: String) throws {
        try arrivalMutation { try db().run("UPDATE record_delete_saved SET restoring=0 WHERE entity=?", [.text(entity)]) }
    }
    func rememberVersion(_ entity: String, _ value: NativeRPCValue) throws {
        try arrivalMutation {
            let bytes = try value.encodedJSON(), now = nowUnlocked()
            // 15 Dec (SYNC-CPU.md): asked at every pass over the agents, changed or not, and each time only to move the same
            // copy's date on by a few seconds: one disk write per agent per pass (4.4 GB in 5 hours). Once an hour is enough.
            if let kept = try bin().version(itemKey: entity, sha256: BackendCloudBrainMemoryHash.bytes(bytes)),
               kept.keptUntil > now + CloudBootFilesRules.keptFor - 3_600_000 { return }
            _ = try bin().keep(kind: "agent", itemKey: entity, name: "Agent instructions", place: nil, at: now,
                device: link?.1.deviceID ?? "this-mac", content: bytes, now: now)
        }
    }
    /// s31: the exact time is kept here and saved once a minute (a write through to the disk per agent every 10 s before).
    private var seenAt: [String: (now: Int64, saved: Int64)] = [:]
    static let seenSavedEvery: Int64 = 60_000
    func seen(_ entity: String, at: Int64) throws {
        try lock.withLock {
            if let known = seenAt[entity], at >= known.saved, at - known.saved < Self.seenSavedEvery { seenAt[entity] = (at, known.saved); return }
            try db().run("INSERT OR REPLACE INTO record_delete_seen(entity,at) VALUES (?,?)", [.text(entity), .int(at)])
            seenAt[entity] = (at, at)
        }
    }
    func lastSeen(_ entity: String) throws -> Date? {
        if let known = lock.withLock({ seenAt[entity]?.now }) { return Date(timeIntervalSince1970: Double(known) / 1000) }
        return try lock.withLock { try db().first("SELECT at FROM record_delete_seen WHERE entity=?", [.text(entity)]).map { Date(timeIntervalSince1970: Double($0.int(0)) / 1000) } }
    }
    func captured(_ entity: String, removed: Bool) throws {
        try arrivalMutation {
            try db().run("UPDATE record_delete_saved SET restoring=0 WHERE entity=?", [.text(entity)])
            if removed {
                try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").clearIntent(at: entity)
                try db().run("DELETE FROM record_delete_saved WHERE entity=?", [.text("purged:" + entity)])
                if try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").mark(at: entity) == nil {
                    try db().run("DELETE FROM record_delete_saved WHERE entity=?", [.text(entity)])
                }
            }
        }
    }
    func saved(_ entity: String) throws -> NativeRPCValue? {
        try lock.withLock {
            guard let row = try db().first("SELECT value FROM record_delete_saved WHERE entity=?", [.text(entity)]) else { return nil }
            return try NativeRPCValue.parseJSON(row.data(0) ?? Data())
        }
    }
    func clearSaved(_ entity: String) throws {
        try arrivalMutation { try db().run("DELETE FROM record_delete_saved WHERE entity=?", [.text(entity)]) }
    }
    func restoring(_ entity: String) throws -> Bool {
        try lock.withLock { try db().first("SELECT restoring FROM record_delete_saved WHERE entity=?", [.text(entity)])?.int(0) == 1 }
    }
    func merged(_ entity: String, table: CloudBrainMergeTable) throws -> CloudBrainMergeView? {
        let context = lock.withLock { link }
        guard let context else { return nil }
        return try context.0.view(CloudBrainRecordKey(domain: table.domain, entity: entity), table: table)
    }
    func removalSeen(_ entity: String, group: String, table: CloudBrainMergeTable) throws -> Bool {
        guard let view = try merged(entity, table: table), view.fields["deletedGroup"]?.string == group else { return false }
        return !view.exists || view.conflicts.contains { $0.field == CloudBrainMerge.existsField && $0.value.bool == false }
    }
    func newest(_ entity: String, table: CloudBrainMergeTable) throws -> NativeRPCValue? {
        let context = lock.withLock { link }
        guard let context else { return nil }
        let key = try CloudBrainRecordKey(domain: table.domain, entity: entity)
        guard let view = try context.0.view(key, table: table), view.exists else { return nil }
        return view.shown()
    }
    func priorValues(_ entity: String, table: CloudBrainMergeTable) throws -> [NativeRPCValue] {
        try lock.withLock {
            try bin().versions(itemKey: entity).compactMap { row in
                guard let bytes = try bin().content(kind: row.kind, sha256: row.sha256) else { return nil }
                return try NativeRPCValue.parseJSON(bytes)
            }
        }
    }
    func binnedValue(_ entity: String) throws -> NativeRPCValue? {
        try lock.withLock {
            guard let row = try bin().bin(itemKey: entity), let bytes = try bin().content(kind: row.kind, sha256: row.sha256) else { return nil }
            return try NativeRPCValue.parseJSON(bytes).removing("deleteActor")
        }
    }

    /// The group of the delete that put this record in the Bin, or nil when it is not in the Bin.
    func binnedGroup(_ entity: String) throws -> String? {
        try lock.withLock {
            guard let row = try bin().bin(itemKey: entity), let bytes = try bin().content(kind: row.kind, sha256: row.sha256) else { return nil }
            return try NativeRPCValue.parseJSON(bytes)["deleteActor"]["group"].string
        }
    }
    /// Lead decision 1 (review A1): a record found back in its list while its Bin copy exists counts as PUT BACK only
    /// when no delete intent exists for it and the Bin copy is still the one seen (`group`). Checked and taken under one
    /// lock, so a delete made while a sync pass runs keeps its Bin copy and its removal travels.
    func takeRestoredBin(_ entity: String, also companion: String, companionValue: NativeRPCValue, group: String) throws -> Bool {
        try arrivalMutation {
            let state = try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline")
            guard try state.intent(at: entity) == nil, try state.intent(at: companion) == nil,
                  let held = try bin().bin(itemKey: entity), let bytes = try bin().content(kind: held.kind, sha256: held.sha256),
                  try NativeRPCValue.parseJSON(bytes)["deleteActor"]["group"].string == group else { return false }
            try saveUnlocked(entity, .bool(true), restoring: true)
            try saveUnlocked(companion, companionValue, restoring: true)
            try bin().binTake(itemKey: entity, now: nowUnlocked())
            return true
        }
    }
    func keepReplacement(kind: String, entity: String, name: String, value: NativeRPCValue) throws {
        try arrivalMutation {
            let at = nowUnlocked()
            _ = try bin().keep(kind: kind, itemKey: entity, name: name, place: nil, at: at,
                device: link?.1.deviceID ?? "this-mac", content: value.encodedJSON(), now: at)
        }
    }
    func putBin(kind: String, entity: String, name: String, value: NativeRPCValue, actor: CloudDeleteActor) throws {
        try arrivalMutation {
            if let held = try bin().bin(itemKey: entity), let bytes = try bin().content(kind: held.kind, sha256: held.sha256),
               try NativeRPCValue.parseJSON(bytes)["deleteActor"]["group"].string == actor.group { return }
            let payload = value.setting("deleteActor", try NativeRPCValue.parseJSON(JSONEncoder().encode(actor)))
            _ = try bin().binPut(kind: kind, itemKey: entity, name: name, place: nil, path: entity,
                removedAt: actor.at, device: actor.mac, content: payload.encodedJSON(), shown: true, now: nowUnlocked())
        }
    }
    private func nowUnlocked() -> Int64 { link?.0.clock.read() ?? Int64(BackendTaskValues.time()) }
    func binRows(kind: String) throws -> [(item: CloudDeleteItem, actor: CloudDeleteActor, value: NativeRPCValue)] {
        let service = serviceNow()
        return try arrivalMutation {
            // Each Mac ages its own Bin by the service clock only; nothing ages while that clock is not known.
            if let service { _ = try bin().sweepBin(kind: kind, keptUntilBefore: service) }
            return try bin().binList(kind: kind).compactMap { row -> (item: CloudDeleteItem, actor: CloudDeleteActor, value: NativeRPCValue)? in
                // Lead decision 6: one row that does not read is left out (one line, no content); the rest shows.
                do {
                    guard let content = try bin().content(kind: kind, sha256: row.sha256) else { throw CloudFailure.unavailable }
                    let value = try NativeRPCValue.parseJSON(content)
                    let actor = try JSONDecoder().decode(CloudDeleteActor.self, from: value["deleteActor"].encodedJSON())
                    return (CloudDeleteItem(id: row.itemKey, kind: kind, name: row.name), actor, value.removing("deleteActor"))
                } catch {
                    Self.skippedRow(kind)
                    return nil
                }
            }
        }
    }
    static func skippedRow(_ kind: String) {
        log.error("One \(kind, privacy: .public) Bin row could not be read and is left out of the list.")
    }
    func takeBin(_ entity: String, permanently: Bool = false) throws {
        try arrivalMutation {
            if let group = BackendArrivalB9KeeperTransactions.restoringGroup,
              let held = try bin().bin(itemKey: entity), let bytes = try bin().content(kind: held.kind, sha256: held.sha256),
              try NativeRPCValue.parseJSON(bytes)["deleteActor"]["group"].string != group { throw CloudFailure.versionChanged }
            if permanently { try bin().arrivalPurge(itemKey: entity) }
            else { try bin().binTake(itemKey: entity, now: nowUnlocked()) }
        }
    }
    /// The record ledger lock is taken before either lifetime. The callback must not call a
    /// locking ledger method: it receives this same connection and keeper explicitly.
    func arrivalWithState<T>(lease: BackendArrivalW8Delete.Lease?,
      expected: [ArrivalEntry] = [], table: CloudBrainMergeTable? = nil, externallyFenced: Bool = false,
      operation: (CloudDeleteState, BackendCloudVersionKeeper) throws -> T) throws -> T {
      try withoutActuallyEscaping(operation) { body in
        try lock.withLock {
        let mutation = {
          let state = try CloudDeleteState(files: self.db(), arrivalScope: self.link?.1.subjectHash ?? "offline")
          try (lease ?? BackendArrivalB9KeeperTransactions.lease)?.require(expected)
          if let table, !expected.isEmpty {
            guard let link = self.link else { throw CloudFailure.unavailable }
            for (entity, entries) in Dictionary(grouping: expected, by: \.recordId) {
              guard try state.mark(at: entity) == nil else { throw CloudFailure.versionChanged }
              let graph = try link.0.graph(CloudBrainRecordKey(domain: table.domain, entity: entity))
              let ids = Set(entries.map(\.versionId))
              guard !graph.heads.isEmpty, Set(graph.heads).isSubset(of: ids) else { throw CloudFailure.versionChanged }
              for entry in entries {
                let op = try BackendArrivalB9KeeperTransactions.operation(entry)
                guard let node = graph.nodes[op.revision], node.parents == op.parents.sorted(),
                  node.device == op.originDevice, node.time == op.createdAt else { throw CloudFailure.versionChanged }
              }
            }
          }
          return try body(state, self.bin())
        }
        if externallyFenced { return try mutation() }
        if let lease { return try lease.withMutation(mutation) }
        return try BackendArrivalB9KeeperTransactions.withMutation(mutation)
      }
      }
    }

    private func arrivalMutation<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock { try BackendArrivalB9KeeperTransactions.withMutation(operation) }
    }
    func arrivalViewUnlocked(_ entity: String, table: CloudBrainMergeTable) throws -> CloudBrainMergeView? {
      guard let link else { throw CloudFailure.unavailable }
      return try link.0.view(CloudBrainRecordKey(domain: table.domain, entity: entity), table: table)
    }
    func arrivalNeedsTaskEngineUnlocked() -> Bool { taskDelete != nil }
    func arrivalSavedUnlocked(_ entity: String) throws -> NativeRPCValue? {
      guard let row = try db().first("SELECT value FROM record_delete_saved WHERE entity=?", [.text(entity)]) else { return nil }
      return try NativeRPCValue.parseJSON(row.data(0) ?? Data())
    }
    func arrivalSaveUnlocked(_ entity: String, _ value: NativeRPCValue, restoring: Bool) throws {
      try saveUnlocked(entity, value, restoring: restoring)
    }
    func arrivalClearRestoringUnlocked(_ entity: String) throws {
      try db().run("UPDATE record_delete_saved SET restoring=0 WHERE entity=?", [.text(entity)])
    }
    func arrivalSweepTaskTrash(before: Int64) throws {
      try arrivalMutation { _ = try bin().sweepBin(kind: "task", keptUntilBefore: before) }
    }
    func arrivalDeadline(_ entity: String, group: String) throws -> Int64? {
      try lock.withLock { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").arrivalDeadline(entity: entity, group: group) }
    }
    func arrivalClearSavedUnlocked(_ entity: String) throws {
      try db().run("DELETE FROM record_delete_saved WHERE entity=?", [.text(entity)])
    }
    func arrivalRemember(_ entries: [ArrivalEntry], lease: BackendArrivalW8Delete.Lease) throws {
      try arrivalWithState(lease: lease) { state, _ in
        for entry in entries { try state.arrivalRemember(entry) }
      }
    }
    func arrivalOriginals() throws -> [ArrivalEntry] {
      try arrivalMutation { try CloudDeleteState(files: db(), arrivalScope: link?.1.subjectHash ?? "offline").arrivalOriginals() }
    }
    func arrivalPending(lease: BackendArrivalW8Delete.Lease) throws -> [CloudDeleteState.ArrivalAction] {
      try arrivalWithState(lease: lease) { state, _ in try state.arrivalActions() }
    }
    func arrivalRecordPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
      receipt: ArrivalIndexPublished, lease: BackendArrivalW8Delete.Lease) throws {
      try arrivalWithState(lease: lease) { state, _ in try state.arrivalRecordPublication(pending, receipt: receipt) }
    }
    func arrivalPublished(_ pending: BackendArrivalW8Delete.PendingPublication,
      receipt: ArrivalIndexPublished, lease: BackendArrivalW8Delete.Lease) throws {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
      try arrivalWithState(lease: lease) { state, keeper in
        guard try state.arrivalActions().contains(where: { $0.pending == pending && $0.applied }) else { throw CloudFailure.versionChanged }
        try keeper.arrivalAccept(pending, receipt: receipt)
        _ = try state.arrivalPublished(pending, receipt: receipt)
      }
    }
    static func metadata(_ intent: CloudDeleteIntent, macName: String) -> NativeRPCValue {
        .object([.init("deletedBy", .string(intent.by.rawValue)), .init("deletedOn", .string(intent.mac)),
            .init("deletedGroup", .string(intent.group)), .init("deletedScope", .string(intent.scope.rawValue)),
            .init("deletedTime", .number(Double(intent.at))), .init("deletedMacName", .string(macName)), .init("deletedWithAgent", .bool(false)),
            .init("deletedSession", intent.session.map(NativeRPCValue.string) ?? .null), .init("deletedAgent", intent.agent.map(NativeRPCValue.string) ?? .null)])
    }
    static func clearing(_ row: NativeRPCValue) -> NativeRPCValue {
        CloudBrainMergeTables.recordDeleteFields.reduce(row) { $0.removing($1) }
    }
    static func wireRow(_ row: NativeRPCValue, open: Bool) -> NativeRPCValue {
        guard open, let group = row["deletedGroup"].string, UUID(uuidString: group) != nil else { return clearing(row) }
        return row
    }
    static func validate(_ value: NativeRPCValue) throws {
        // Old records lack attribution. A partial/malformed new removal never becomes Everywhere.
        guard !value["deletedGroup"].isNullish || !value["deletedScope"].isNullish || !value["deletedBy"].isNullish else { return }
        guard let group = value["deletedGroup"].string, UUID(uuidString: group) != nil,
              CloudDeleteBy(rawValue: value["deletedBy"].string ?? "") != nil,
              CloudDeleteScope(rawValue: value["deletedScope"].string ?? "") != nil,
              let device = value["deletedOn"].string, !device.isEmpty,
              let time = value["deletedTime"].number, time.isFinite, time > 0, time < Double(Int64.max) else {
            throw CloudRecordRefusal(reason: "This removal's attribution or scope cannot be read safely.")
        }
    }
    func arriving(_ value: NativeRPCValue, entity: String, device: String, at: Int64) async throws -> CloudDeleteActor {
        try Self.validate(value)
        let mac = value["deletedOn"].string ?? device
        let name: String
        if let held = value["deletedMacName"].string { name = held } else { name = await macName(mac) }
        return .init(by: CloudDeleteBy(rawValue: value["deletedBy"].string ?? "") ?? .person, mac: mac, macName: name,
            session: value["deletedSession"].string, agent: value["deletedAgent"].string,
            at: Int64(value["deletedTime"].number ?? Double(at)), group: value["deletedGroup"].string ?? Self.olderGroup(mac, at))
    }
    /// A task this Mac aged out of its own Trash (local only, never sent).
    static func agedKey(_ entity: String) -> String { "aged:" + entity }
    static func olderGroup(_ mac: String, _ at: Int64) -> String { "older:" + mac + ":" + String(at / 86_400_000) }
    static func groups(_ rows: [(CloudDeleteItem, CloudDeleteActor)]) -> [CloudBinGroup] {
        Dictionary(grouping: rows, by: { $0.1.group }).values.compactMap { rows in
            guard let actor = rows.first?.1 else { return nil }
            return .init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent,
                at: actor.at, items: rows.map { $0.0 }, era: actor.group.hasPrefix("older:") ? .olderVersion : (actor.group.hasPrefix("before:") ? .beforeNewRule : .current))
        }.sorted { $0.at > $1.at }
    }
}


extension BackendCloudKindsTasks: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
  public func arrivalW8Item(_ entry: ArrivalEntry) throws -> CloudDeleteItem? {
    if entry.kind == BackendArrivalHistory.kind {
      guard let original = try deletes.arrivalHistoryOriginal(entry),
        try BackendArrivalHistory.record(original).category == .taskRun else { return nil }
      return .init(id: entry.recordId, kind: "task", name: "Task run")
    }
    guard entry.kind == "tasks", Self.kind.id(of: entry.recordId) != nil else { return nil }
    return try BackendArrivalW8Delete.recordTarget(entry)?.item
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
    try deletes.arrivalWithState(lease: lease) { state, _ in try state.mark(at: entry.recordId) }
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lease.check()
    try await store.arrivalRequireActive(lease: lease)
    switch action {
    case .catalog(let entries):
      // These are retained original references, not a claim that a local task has arrived.
      for entry in entries {
        if entry.kind == "tasks", Self.kind.id(of: entry.recordId) != nil { continue }
        guard entry.kind == BackendArrivalHistory.kind,
          try BackendArrivalHistory.record(entry).category == .taskRun else { throw CloudFailure.invalidRequest }
      }
      try deletes.arrivalRemember(entries, lease: lease)
      return .done
    case .delete(let items, let expected, let scope, let actor):
      guard scope == .everywhere, !items.isEmpty else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      guard Set(expected.map(\.recordId)) == Set(items.map(\.id)) else { throw CloudFailure.versionChanged }
      if expected.allSatisfy({ $0.kind == BackendArrivalHistory.kind }) {
        try await store.arrivalHistoryDelete(expected, actor: actor, lease: lease)
        return .group(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
          agent: actor.agent, at: actor.at, items: items))
      }
      guard expected.allSatisfy({ $0.kind == "tasks" }) else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      if let effects = arrivalEffects {
        for entity in Set(expected.map(\.recordId)).sorted() {
          let originals = expected.filter { $0.recordId == entity }
          guard let entry = originals.first else { throw CloudFailure.versionChanged }
          try await BackendArrivalB9KeeperTransactions.$expected.withValue(originals) {
            try await effects.arrivalRemove(entry, actor: actor, lease: lease)
          }
        }
        return .group(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
          agent: actor.agent, at: actor.at, items: items))
      }
      guard localDelete == nil, deletes.taskDeleter() == nil else { throw BackendArrivalW8Delete.Failure.missingWriterLease }
      var snapshots: [BackendTaskRecord] = []
      for item in items {
        guard let id = Self.kind.id(of: item.id), let current = try await store.byID(id), current.isLocal else { throw CloudFailure.versionChanged }
        snapshots.append(current)
      }
      let current = try await cloudRecords()
      for entity in Set(expected.map(\.recordId)) {
        let view = try deletes.merged(entity, table: Self.table)
        var before = current[entity] ?? .missing, after = view?.shown() ?? .missing
        for (name, kind) in Self.table.classes {
          guard case .collection = kind else { continue }
          if before[name].elements?.isEmpty == true, after[name].isNullish { after = after.setting(name, .array([])) }
          if after[name].elements?.isEmpty == true, before[name].isNullish { before = before.setting(name, .array([])) }
        }
        guard let view, view.exists,
          CloudBrainRecordAdapter.equal(before, after) else { throw CloudFailure.versionChanged }
      }
      try await store.arrivalDeleteTasks(actor: actor, expected: expected, comparing: snapshots, lease: lease)
      return .group(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
        agent: actor.agent, at: actor.at, items: items))
    case .pending:
      var actions = try deletes.arrivalPending(lease: lease).filter { $0.pending.entries.allSatisfy { $0.kind == "tasks" || $0.kind == BackendArrivalHistory.kind } }
      for action in actions where !action.applied {
        let i = action.pending.intent
        let macName = await deletes.macName(i.mac)
        let actor = action.actor ?? CloudDeleteActor(by: i.by == "ai" ? .ai : .person, mac: i.mac,
          macName: macName, session: i.session, agent: i.agent, at: i.at, group: i.group)
        if action.expected.allSatisfy({ $0.kind == BackendArrivalHistory.kind }) {
          try await store.arrivalHistoryReplay(action.pending, expected: action.expected, actor: actor, lease: lease)
          continue
        }
        if let effects = arrivalEffects {
          for entity in Set(action.expected.map(\.recordId)).sorted() {
            let expected = action.expected.filter { $0.recordId == entity }
            guard let entry = expected.first else { throw CloudFailure.versionChanged }
            try await BackendArrivalB9KeeperTransactions.$expected.withValue(expected) {
              try await effects.arrivalRemove(entry, actor: actor, lease: lease)
            }
          }
          continue
        }
        var snapshots: [BackendTaskRecord] = []
        for entity in Set(action.expected.map(\.recordId)).sorted() {
          guard let id = Self.kind.id(of: entity) else { throw CloudFailure.unavailable }
          if let current = try await store.byID(id) { snapshots.append(current) }
        }
        if snapshots.isEmpty { try await store.arrivalFinishPending(action.pending, lease: lease) }
        else {
          guard snapshots.count == Set(action.expected.map(\.recordId)).count else { throw CloudFailure.versionChanged }
          try await store.arrivalDeleteTasks(actor: actor, expected: action.expected, comparing: snapshots, lease: lease)
        }
      }
      actions = try deletes.arrivalPending(lease: lease).filter { $0.pending.entries.allSatisfy { $0.kind == "tasks" || $0.kind == BackendArrivalHistory.kind } }
      return .pending(actions.filter { $0.applied && $0.receipt == nil }.map(\.pending))
    case .recordPublication(let pending, let receipt):
      try deletes.arrivalRecordPublication(pending, receipt: receipt, lease: lease); return .done
    case .published(let pending, let receipt):
      try deletes.arrivalPublished(pending, receipt: receipt, lease: lease); return .done
    case .remove: throw BackendArrivalW8Delete.Failure.unavailable
    case .removeVerified(let entry, let intent, let generation, let committedAt):
      guard entry.kind == "tasks" || entry.kind == BackendArrivalHistory.kind else { throw CloudFailure.invalidRequest }
      guard intent.scope == .everywhere, try BackendArrivalW8Delete.intent(entry) == intent else { throw CloudFailure.invalidRequest }
      try deletes.arrivalKeepReceiveContext(entry, generation: generation, committedAt: committedAt, lease: lease)
      if entry.kind == BackendArrivalHistory.kind {
        try await store.arrivalHistoryReceiveRemoval(entry, intent: intent, generation: generation, committedAt: committedAt, lease: lease)
        return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
      }
      guard intent.scope == .everywhere, try BackendArrivalW8Delete.intent(entry) == intent,
        let id = Self.kind.id(of: entry.recordId) else { throw CloudFailure.invalidRequest }
      if let effects = arrivalEffects {
        let actor = CloudDeleteActor(by: intent.by, mac: intent.mac, macName: await deletes.macName(intent.mac),
          session: intent.session, agent: intent.agent, at: intent.at, group: intent.group)
        try await effects.arrivalRemove(entry, actor: actor, lease: lease)
        return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
      }
      let originals = try deletes.arrivalOriginals().filter {
        $0.recordId == entry.recordId && entry.parents.contains($0.versionId)
      }
      try await store.arrivalReceiveRemoval(entry, intent: intent, generation: generation,
        committedAt: committedAt, expected: originals, lease: lease)
      _ = id
      return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
    case .bringBack(let items, _):
      return try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) { .items(try await self.bringBack(items, to: .thisMac)) }
    case .putBack(let group):
      return try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) { .items(try await self.putBackGroup(group)) }
    case .notHere:
      let names = Dictionary(try await store.cloudKindsTasks().compactMap { row -> (String, String)? in
        guard let id = row.row["id"].string else { return nil }
        return (Self.kind.entity(id), row.row["title"].string ?? "Task")
      }, uniquingKeysWith: { first, _ in first })
      return try deletes.arrivalWithState(lease: lease) { state, _ in
        .marks(try state.marks().filter { Self.kind.id(of: $0.place) != nil }.map {
          .init(item: .init(id: $0.place, kind: "task", name: names[$0.place] ?? "Task"), mark: $0.mark, at: $0.at)
        })
      }
    case .binGroups:
      return try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) { .groups(try await self.binGroups()) }
    case .purge(let items):
      // Task-run custody is retained by the same keeper, but the old Trash purger only knows
      // task rows. Refuse a history request before that path can return a misleading success.
      guard items.allSatisfy({ Self.kind.id(of: $0.id) != nil }) else { throw BackendArrivalW8Delete.Failure.unavailable }
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) { try await self.deleteForGood(items) }; return .done
    case .useVersion(let item, let version):
      try await store.arrivalUseVersion(item, sha256: version, lease: lease); return .done
    case .restore(let entries, let latest, let group):
      guard !entries.isEmpty, entries.allSatisfy({ ($0.kind == "tasks" || $0.kind == BackendArrivalHistory.kind) && $0.removed == nil }) else {
        throw BackendArrivalW8Delete.Failure.unavailable
      }
      return try await BackendTaskArrivalRestoration.$current.withValue(.init(originals: entries, latest: latest, group: group)) {
        var authored: [ArrivalEntry] = []
        let partitions = Dictionary(grouping: entries, by: BackendArrivalW8Delete.identity)
        for key in partitions.keys.sorted() {
          guard let candidates = partitions[key], var chosen = candidates.first else { throw CloudFailure.invalidRequest }
          for candidate in candidates.dropFirst() {
            if try BackendArrivalB9KeeperTransactions.preferred(candidate, over: chosen, known: entries + latest) { chosen = candidate }
          }
          if chosen.kind == BackendArrivalHistory.kind {
            authored.append(try await self.store.arrivalRestoreHistory(chosen, lease: lease))
          } else { authored.append(try await self.store.arrivalRestore(chosen, lease: lease)) }
        }
        return .entries(authored)
      }
    }
  }
}


extension BackendCloudKindsTasks {
  public func arrivalManualContents() async throws -> [BackendCloudContents.Item] {
    let all = try await store.cloudKindsTasks()
    return try deletes.arrivalWithState(lease: nil) { state, keeper in
      try all.map { entry in
        guard let id = entry.row["id"].string else { throw CloudFailure.unavailable }
        let item = CloudDeleteItem(id: Self.kind.entity(id), kind: "task", name: entry.row["title"].string ?? "Task")
        var row = BackendArrivalB9KeeperTransactions.manualItem(item, kind: .tasks,
          bytes: Int64(try entry.row.encodedJSON().count), at: try BackendArrivalB9KeeperTransactions.timestamp(entry.row["updatedAt"].number),
          versions: try keeper.versions(itemKey: item.id), binned: entry.place == "trash")
        row.localMark = try state.mark(at: item.id)?.mark
        return row
      }
    }
  }
  public func arrivalManualOpen(_ id: String, version: String?) async throws -> Data? {
    guard let task = Self.kind.id(of: id) else { throw CloudFailure.invalidRequest }
    if let version {
      return try deletes.arrivalWithState(lease: nil) { _, keeper in
        guard try keeper.version(itemKey: id, sha256: version) != nil else { throw CloudFailure.versionChanged }
        guard let bytes = keeper.content(kind: "task", sha256: version) else { throw CloudFailure.checksumMismatch }
        return bytes
      }
    }
    guard let row = try await store.cloudKindsTasks().first(where: { $0.row["id"].string == task }) else { return nil }
    return try row.row.encodedJSON(pretty: true)
  }
}

extension RecordsDeleteLedger {
  func arrivalAccount() throws -> CloudBrainAgentsAccount {
    try lock.withLock {
      guard let account = link?.1 else { throw CloudFailure.unavailable }
      return account
    }
  }

  func arrivalRecordAdapter(owner: BackendCloudKindsTasks, store: CloudBrainAgentsStore,
    account: CloudBrainAgentsAccount, origins: CloudBrainRecordOrigins) throws -> CloudBrainRecordAdapter {
    try lock.withLock {
      if let cached = taskAdapter, taskAdapterAccount == account {
        guard taskAdapterFile == store.file, taskAdapterOwner === owner else { throw CloudFailure.unsafeConfiguration }
        return cached
      }
      let adapter = try CloudBrainRecordAdapter(domain: BackendCloudKindsTasks.domain,
        inventoryRow: BackendCloudKindsTasks.inventoryRow, sourceId: BackendCloudKindsTasks.sourceID,
        kinds: [BackendCloudKindsTasks.kind, BackendCloudKindsTasks.systemKind, BackendCloudKindsTasks.linkKind, BackendCloudKindsTasks.crmKind,
          BackendCloudKindsTasks.runKind],
        store: store, account: account, owner: owner, origins: origins, exclusions: BackendCloudKindsTasks.exclusions)
      taskAdapter = adapter; taskAdapterOwner = owner; taskAdapterAccount = account; taskAdapterFile = store.file
      return adapter
    }
  }

  func arrivalCurrentAdapter() throws -> CloudBrainRecordAdapter {
    try lock.withLock {
      guard let cached = taskAdapter, taskAdapterAccount == link?.1, taskAdapterFile == link?.0.file else { throw CloudFailure.unavailable }
      return cached
    }
  }

  func arrivalReadOriginal(_ operation: CloudOperation, account: CloudBrainAgentsAccount,
    lifetime: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
    enabled: @Sendable () -> Bool) throws {
    try lock.withLock {
      try lifetime.withMutation {
        try attachment.withMutation {
          guard enabled(), let link, link.1 == account else { throw CloudFailure.unavailable }
          let held = try Self.arrivalOperation(store: link.0, account: account,
            entity: operation.entityId, revision: operation.revision)
          guard held == operation else { throw CloudFailure.versionChanged }
        }
      }
    }
  }

  /// Reopens the actual immutable payload, never the record image or the current task row.
  private static func arrivalOperation(store: CloudBrainAgentsStore, account: CloudBrainAgentsAccount,
    entity: String, revision: String) throws -> CloudOperation {
    guard store.file.path.contains("/cloud/" + account.subjectHash + "/") else { throw CloudFailure.unsafeConfiguration }
    let database = try DeckMemoryDatabase(path: store.file.path, readOnly: true)
    defer { database.close() }
    guard let row = try database.first("""
      SELECT n.parents,n.device,n.time,p.version FROM node n JOIN payload p ON p.op_id=n.op_id
      WHERE n.domain=? AND n.entity=? AND n.op_id=?
      """, [.text(BackendCloudKindsTasks.domain), .text(entity), .text(revision)]),
      let bytes = row.data(3), let parents = row.string(0), let device = row.string(1) else { throw CloudFailure.unavailable }
    let payload = CloudValue(try NativeRPCValue.parseJSON(bytes))
    _ = try CloudBrainMergeVersion(payload: payload.raw)
    return .init(v: 1, opId: revision, originDevice: device, domain: BackendCloudKindsTasks.domain,
      entityId: entity, revision: revision, parents: try JSONDecoder().decode([String].self, from: Data(parents.utf8)), kind: .put,
      source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: entity), createdAt: row.int(2),
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
  }

  func arrivalHistoryRemoved(_ entity: String) throws -> Bool {
    try lock.withLock { try arrivalSavedUnlocked("arrival-history-removed:" + (link?.1.subjectHash ?? "offline") + ":" + entity) != nil }
  }

  func arrivalHeads(_ entity: String) throws -> [String] {
    try lock.withLock {
      guard let store = link?.0 else { throw CloudFailure.unavailable }
      return try store.graph(CloudBrainRecordKey(domain: BackendCloudKindsTasks.domain, entity: entity)).heads.sorted()
    }
  }
}

/// Carries the immutable original through the retained adapter's existing enter/leave reservation.
/// It confers no authority: the task actor acquires the actual ledger and both live fences again.
private enum BackendTaskArrivalImport {
  struct Context: Sendable {
    let operation: CloudOperation
    let links: BackendArrivalRecords.TaskLinks
  }
  @TaskLocal static var current: Context?
}

extension BackendCloudKindsTasks {
  public func arrivalApply(_ prepared: CloudPreparedImport, origin: CloudImportOrigin,
    links: BackendArrivalRecords.TaskLinks, lifetime: CloudArrivalWriteLifetime) async throws -> CloudVerification {
    guard prepared.operations.count == 1, let operation = prepared.operations.first,
      prepared.files.isEmpty, operation.originDevice == origin.deviceId,
      Self.kind.id(of: operation.entityId) != nil else { throw ArrivalReceiveFailure.unsupportedPlacement }
    let original = try BackendTaskArrivalLinks.original(operation)
    guard try BackendArrivalE2Tasks.equal(original, links) else { throw CloudFailure.checksumMismatch }
    try lifetime.check()
    let adapter = try deletes.arrivalCurrentAdapter()
    return try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try await BackendTaskArrivalImport.$current.withValue(.init(operation: operation, links: links)) {
        let checked = try await adapter.validateIncoming(prepared.operations, files: prepared.files)
        let receipt = try await adapter.applyPrepared(checked, origin: origin)
        try lifetime.check()
        guard try await self.store.arrivalVerifyOriginalLinks(operation, links: links) else { throw ArrivalReceiveFailure.ownerVerification }
        let verified = try await adapter.verify(receipt)
        guard verified.verified else { throw ArrivalReceiveFailure.ownerVerification }
        return verified
      }
    }
  }
}

extension RecordsDeleteLedger {
  func arrivalAccountUnlocked() -> CloudBrainAgentsAccount? { link?.1 }
  func arrivalServiceTimeUnlocked() -> Int64? { serviceTime?() }
  func arrivalHeadsUnlocked(_ entity: String) throws -> [String] {
    guard let link else { throw CloudFailure.unavailable }
    return try link.0.graph(CloudBrainRecordKey(domain: BackendCloudKindsTasks.domain, entity: entity)).heads.sorted()
  }
}

enum BackendTaskArrivalRestoration {
  struct Context: Sendable {
    let originals: [ArrivalEntry]
    let latest: [ArrivalEntry]
    let group: String
  }
  @TaskLocal static var current: Context?
}

extension RecordsDeleteLedger {
  func arrivalDraftTaskUnlocked(entity: String, value: NativeRPCValue,
    originalVersions: Set<String>, group: String) throws -> CloudOperation {
    guard let link else { throw CloudFailure.unavailable }
    let key = try CloudBrainRecordKey(domain: BackendCloudKindsTasks.domain, entity: entity)
    let graph = try link.0.graph(key), view = try link.0.view(key, table: BackendCloudKindsTasks.table)
    let sameRemoval = view?.fields["place"]?.string == "trash" && view?.fields["deletedGroup"]?.string == group
    guard !graph.heads.isEmpty, Set(view?.heads ?? []) == Set(graph.heads),
      Set(graph.heads).isSubset(of: originalVersions) || sameRemoval else { throw CloudFailure.versionChanged }
    guard let revision = CloudBrainMerge.revision(over: view, image: nil, local: value, held: [],
      chosen: Set(BackendCloudKindsTasks.table.classes.filter {
        if case .collection = $0.value { return false }
        return $0.value != .thisMac
      }.map(\.key)).union([CloudBrainMerge.existsField]),
      restore: true, table: BackendCloudKindsTasks.table, opId: UUID().uuidString.lowercased(),
      device: link.1.deviceID, clock: link.0.clock, baseline: false, graph: graph) else { throw CloudFailure.unavailable }
    let payload = CloudValue(revision.version.payload())
    return .init(v: 1, opId: revision.opId, originDevice: revision.node.device, domain: BackendCloudKindsTasks.domain,
      entityId: entity, revision: revision.opId, parents: revision.parents, kind: .put,
      source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: entity), createdAt: revision.time,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
  }

  func arrivalCurrentTaskOwner() throws -> BackendCloudKindsTasks {
    try lock.withLock {
      guard let owner = taskAdapterOwner, taskAdapterAccount == link?.1 else { throw CloudFailure.unavailable }
      return owner
    }
  }

  func arrivalTaskShownUnlocked(_ entity: String, row: NativeRPCValue) throws -> Bool {
    guard let link else { throw CloudFailure.unavailable }
    let image = try link.0.image(CloudBrainRecordKey(domain: BackendCloudKindsTasks.domain, entity: entity))
    let shared = BackendCloudKindsTasks.shared(row, place: "tasks", projects: [], everywhere: true, own: link.1.deviceID)
    return image.stored && CloudBrainRecordAdapter.equal(shared, image.value)
  }

  func arrivalKeepReceiveContext(_ entry: ArrivalEntry, generation: ArrivalCounter, committedAt: Int64,
    lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalWithState(lease: lease) { state, _ in
      try lease.require([entry])
      try state.arrivalReceived(entry, generation: generation, committedAt: committedAt)
      let body = try JSONDecoder().decode(CloudValue.self, from: CloudArrivalWire.encode(entry))
      try arrivalSaveUnlocked("arrival-received:" + (link?.1.subjectHash ?? "offline") + ":" + entry.recordId,
        .object([.init("entry", body.raw), .init("generation", .string(String(generation.value))),
          .init("committedAt", .number(Double(committedAt)))]), restoring: false)
    }
  }

  func arrivalReceiveContextUnlocked(_ entry: ArrivalEntry) throws -> (ArrivalCounter, Int64) {
    guard let body = try arrivalSavedUnlocked("arrival-received:" + (link?.1.subjectHash ?? "offline") + ":" + entry.recordId),
      try CloudArrivalWire.decode(ArrivalEntry.self, from: body["entry"].encodedJSON()) == entry,
      let generation = body["generation"].string.flatMap(Int64.init),
      let at = body["committedAt"].number.flatMap({ Int64(exactly: $0) }) else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    return (try .init(generation), at)
  }
}

extension RecordsDeleteLedger {
  func arrivalHistoryOriginal(_ entry: ArrivalEntry) throws -> ArrivalEntry? {
    if entry.removed == nil {
      guard try BackendArrivalHistory.record(entry).category == .taskRun else { return nil }
      return entry
    }
    return try arrivalWithState(lease: nil) { state, _ in
      guard let original = try state.arrivalOriginals().first(where: {
        $0.kind == BackendArrivalHistory.kind && $0.recordId == entry.recordId && entry.parents.contains($0.versionId)
      }) else { return nil }
      guard try BackendArrivalHistory.record(original).category == .taskRun else { return nil }
      return original
    }
  }
}

extension RecordsDeleteLedger {
  func arrivalHistorySuppressedUnlocked(_ entity: String) throws -> Bool {
    try arrivalSavedUnlocked("arrival-history-removed:" + (link?.1.subjectHash ?? "offline") + ":" + entity) != nil
  }
}

extension BackendCloudKindsTasks {
  /// The registered manual route is this real owner. A durable service acknowledgement never
  /// clears its pending action before the exact receipt is fsynced and reopened by its ledger.
  public func arrivalAcknowledgePublication(_ pending: BackendArrivalW8Delete.PendingPublication,
    publisher: BackendArrivalCatalogPublisher, lease: BackendArrivalW8Delete.Lease) async throws {
    try lease.check()
    guard let receipt = pending.publicationReceipt else { throw CloudFailure.unavailable }
    guard let accepted = try await publisher.acceptedPublication(requestId: receipt.requestId), accepted == receipt else {
      throw BackendArrivalW8Delete.Failure.unexpectedAnswer
    }
    try deletes.arrivalRecordPublication(pending, receipt: accepted, lease: lease)
    let durable = try deletes.arrivalPending(lease: lease)
    guard durable.contains(where: { $0.pending == pending && $0.applied && $0.pending.publicationReceipt == accepted }) else {
      throw BackendArrivalW8Delete.Failure.changed
    }
    try await publisher.acknowledgePublication(requestId: accepted.requestId, ownerId: "task")
    try lease.check()
  }
}

extension RecordsDeleteLedger {
  func arrivalRetireAdapter(account: CloudBrainAgentsAccount) {
    lock.withLock {
      guard taskAdapterAccount == account else { return }
      taskAdapter = nil; taskAdapterOwner = nil; taskAdapterAccount = nil; taskAdapterFile = nil
    }
  }
}
