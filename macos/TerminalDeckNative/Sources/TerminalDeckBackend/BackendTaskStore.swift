import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// Wire-preserving record: optional popup fields and unknown future fields are
/// kept byte-semantically through updates rather than discarded by a decoder.
public struct BackendTaskRecord: Sendable, Equatable {
    public let value: NativeRPCValue
    public init(_ value: NativeRPCValue) throws {
        guard let id = value["id"].string, let key = value["keyId"].string, let external = value["externalTaskId"].string,
              id == key + ":" + external, !id.isEmpty else { throw NativeRPCError.malformed("Invalid task identity") }
        self.value = value
    }
    public var id: String { value["id"].string! }
    public var sessionID: String? { value["sessionId"].string }
    public var project: String { value["project"].string ?? "" }
    public var isLocal: Bool { value["local"].bool == true }
    public var process: String { value["process"].string ?? "unknown" }
    public var agentID: String { value["assignee"]["agentId"].string ?? "unknown" }
    public var assigneeKind: String { value["assignee"]["kind"].string ?? "unknown" }
}

public actor BackendTaskStore {
    private var cloudArchive: BackendCloudBrainAgentsArchive?
    private var cloudImporting = false
    private var cloudCaptureFailed = false
    private var cloudRoots: [String: CloudBrainProjectRoot] = [:]
    var arrivalAccount: CloudBrainAgentsAccount?
    var arrivalLifetime: CloudArrivalWriteLifetime?
    var arrivalAttachment: CloudArrivalWriteLifetime?
    private var arrivalEnabled: (@Sendable () -> Bool)?
    private var arrivalKeyEpoch: Int?
    private var arrivalRunImages: [String: NativeRPCValue] = [:]
    let persistence: BackendTaskPersistence
    nonisolated let recordDeletes: RecordsDeleteLedger
    private var tasks: [String: BackendTaskRecord] = [:] { didSet { sessionIndex = nil } }
    private var trash: [String: BackendTaskRecord] = [:]
    /// U140 (#194): which task holds each session, built on the first look after a change. Every session status event
    /// asks it, several times over; each look used to go through every task.
    private var sessionIndex: [String: String]?
    private var order: [String] = [], trashOrder: [String] = []
    private var seen: [String: NativeRPCValue] = [:], ours: [String: Double] = [:]
    private var seenOrder: [String] = [], oursOrder: [String] = []
    private var runs: [String: NativeRPCValue] = [:], runOrder: [String] = []
    private var runRollups: NativeRPCValue = .object([]), runtimeState: NativeRPCValue = .object([])
    private var historySince: Double?, historyCalendar = Calendar(identifier: .gregorian)
    private var loaded = false
    private let changed: @Sendable () async -> Void
    /// U141 (#182): the records live in three files, each written only when its part changed: the tasks and the Trash
    /// (tasks.json), the agents' run history and runtime state (task-runs.json), and the CRM event receipts
    /// (task-receipts.json). Before, every change rewrote all of them in one file, many times a second while agents worked.
    private struct Parts: OptionSet { let rawValue: Int; static let tasks = Parts(rawValue: 1), runs = Parts(rawValue: 2), receipts = Parts(rawValue: 4); static let all: Parts = [.tasks, .runs, .receipts] }
    static let runsFile = "task-runs.json", receiptsFile = "task-receipts.json"
    private var dirty: Parts = [], lastWrite: Double?, writeTimer: BackendTaskTimer?
    /// Milliseconds a routine change waits after the last write, so a burst of them (token counts, notes, status marks)
    /// is written once. 0 (the default) writes every change at once. Changes that must not be lost (decisions, a session
    /// taken or given up, the Trash, goal links, CRM receipts and sequence numbers, an agent's pause) are always written
    /// at once, with anything still waiting.
    private let writeDelay: Double
    public init(persistence: BackendTaskPersistence, writeDelay: Double = 0, changed: @escaping @Sendable () async -> Void = {}) {
        self.persistence = persistence; self.writeDelay = writeDelay; self.changed = changed
        recordDeletes = RecordsDeleteLedger(root: persistence.directory.appendingPathComponent("records-delete"))
    }
    public func start() throws {
        guard !loaded else { return }
        let raw = try persistence.read("tasks.json")
        if let raw { guard raw["v"].number == 1 else { throw NativeRPCError.malformed("Unsupported tasks.json version; existing records were kept") } }
        // A tasks.json written before U141 still holds the run history and the receipts; their own files win once written.
        let runsRaw = try persistence.read(Self.runsFile), receiptsRaw = try persistence.read(Self.receiptsFile)
        for (file, value) in [(Self.runsFile, runsRaw), (Self.receiptsFile, receiptsRaw)] where value != nil && value?["v"].number != 1 {
            throw NativeRPCError.malformed("Unsupported \(file) version; existing records were kept")
        }
        if let history = runsRaw ?? raw {
            for row in history["agentRuns"].elements ?? [] {
                if let id = row["id"].string, row["agent_id"].string != nil, row["session_id"].string != nil || row["conversation_id"].string != nil, row["started_at"].number != nil {
                    if runs[id] == nil { runOrder.append(id) }; runs[id] = row
                }
            }
            if history["agentRunRollups"].fields != nil { runRollups = history["agentRunRollups"] }
            if history["agentRuntimeState"].fields != nil { runtimeState = history["agentRuntimeState"] }
            historySince = history["agentHistorySince"].number
        }
        if let raw {
            for value in raw["tasks"].elements ?? [] { if let task = try? BackendTaskRecord(value) { if tasks[task.id] == nil { order.append(task.id) }; tasks[task.id] = task } }
            for value in raw["trash"].elements ?? [] { if let task = try? BackendTaskRecord(value), tasks[task.id] == nil { if trash[task.id] == nil { trashOrder.append(task.id) }; trash[task.id] = task } }
        }
        if let receipts = receiptsRaw ?? raw {
            for entry in receipts["seen"].elements ?? [] { if let pair = entry.elements, pair.count == 2, let key = pair[0].string, pair[1]["at"].number != nil { if seen[key] == nil { seenOrder.append(key) }; seen[key] = pair[1] } }
            for entry in receipts["ours"].elements ?? [] { if let pair = entry.elements, pair.count == 2, let key = pair[0].string, let at = pair[1].number { if ours[key] == nil { oursOrder.append(key) }; ours[key] = at } }
        }
        // Moved out of an old tasks.json: their own file is written before tasks.json is written without them.
        if runsRaw == nil, ["agentRuns", "agentRunRollups", "agentRuntimeState", "agentHistorySince"].contains(where: { raw?.has($0) == true }) { dirty.insert(.runs) }
        if receiptsRaw == nil, ["seen", "ours"].contains(where: { raw?.has($0) == true }) { dirty.insert(.receipts) }
        loaded = true; pruneReceipts(); prune()
    }
    // MARK: Cloud (lane A2). Capture only from what was written (design D2); import through this writer (D1).
    public func cloudAttach(_ account: CloudBrainAgentsAccount) throws {
        if cloudArchive == nil { cloudArchive = .init(ownerDirectory: persistence.ownership == .memory ? nil : persistence.directory, namespace: "tasks", domains: ["tasks"]) }
        try cloudArchive!.attach(account)
    }
    public func cloudDetach() {
      if let account = arrivalAccount ?? (try? recordDeletes.arrivalAccount()) { recordDeletes.arrivalRetireAdapter(account: account) }
      arrivalAttachment?.invalidate()
      arrivalAccount = nil; arrivalLifetime = nil; arrivalAttachment = nil
      arrivalEnabled = nil; arrivalKeyEpoch = nil
      arrivalRunImages = [:]
      cloudArchive?.detach()
    }
    public func cloudDetach(account: CloudBrainAgentsAccount) {
      // A late legacy stop cannot detach a newer Arrival graph sharing this original archive.
      guard arrivalAccount == nil, (cloudArchive?.ledger?.account ?? (try? recordDeletes.arrivalAccount())) == account else { return }
      recordDeletes.arrivalRetireAdapter(account: account)
      cloudArchive?.detach()
    }
    /// Folder → projectId/rootId of every registered project root, refreshed by the tasks adapter (finding 11).
    public func cloudSetProjectRoots(_ roots: [CloudBrainProjectRoot]) {
        cloudRoots = Dictionary(roots.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// The exact values writeDirty writes for each file.
    private func tasksFileValue() -> NativeRPCValue {
        BackendTaskValues.object([("v", .number(1)), ("tasks", .array(order.compactMap { tasks[$0]?.value })), ("trash", .array(trashOrder.compactMap { trash[$0]?.value }))])
    }
    private func runsFileValue() -> NativeRPCValue {
        BackendTaskValues.object([("v", .number(1)), ("agentRuns", .array(runOrder.compactMap { runs[$0] })), ("agentRunRollups", runRollups),
            ("agentRuntimeState", runtimeState), ("agentHistorySince", historySince.map(NativeRPCValue.number) ?? .null)])
    }
    private func receiptsFileValue() -> NativeRPCValue {
        BackendTaskValues.object([("v", .number(1)),
            ("seen", .array(seenOrder.compactMap { key in seen[key].map { .array([.string(key), $0]) } })), ("ours", .array(oursOrder.compactMap { key in ours[key].map { .array([.string(key), .number($0)]) } }))])
    }
    /// The exact values writeDirty writes for each file (Cloud paths only; a save builds only the part it writes).
    private func cloudFileValues() -> (tasks: NativeRPCValue, runs: NativeRPCValue, receipts: NativeRPCValue) {
        (tasksFileValue(), runsFileValue(), receiptsFileValue())
    }
    /// What the three files hold now. A pre-U141 tasks.json still holding runs/receipts is read the same way start() reads it.
    private func cloudDiskRecords() throws -> [CloudBrainAgentsRecord] {
        guard persistence.ownership != .memory else { let v = cloudFileValues(); return try CloudBrainTasks.records(tasks: v.tasks, runs: v.runs, receipts: v.receipts) }
        let raw = try persistence.read("tasks.json")
        let runsRaw = try persistence.read(Self.runsFile), receiptsRaw = try persistence.read(Self.receiptsFile)
        return try CloudBrainTasks.records(tasks: raw, runs: runsRaw ?? raw, receipts: receiptsRaw ?? raw)
    }
    private static func cloudScope(_ parts: Parts) -> (String) -> Bool {
        { key in
            let kind = key.dropFirst("tasks:".count).split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            switch kind {
            case "task": return parts.contains(.tasks)
            case "run", "rollup", "runtime", "history-since": return parts.contains(.runs)
            case "seen", "ours": return parts.contains(.receipts)
            default: return false
            }
        }
    }
    private static let cloudBlocked = ["The task outbox, goals, routines, connected-task definitions, briefs and attachments are not exported by this adapter.",
        "Kept in Cloud history but not restored on another Mac: agent run totals, live runtime state and runs that were still working."]
    public func cloudTaskInventory() throws -> [CloudCoverage] {
        try requireStarted()
        let failed = cloudCaptureFailed ? ["A save on this Mac could not be recorded for the Cloud yet; the next save or snapshot records it."] : []
        return [try BackendCloudBrainAgentsSupport.coverage(row: "I12", sourceID: "task-store", records: try cloudDiskRecords(), blocked: Self.cloudBlocked + failed, attention: cloudArchive?.attention() ?? [])]
    }
    public func cloudTaskSnapshot(cut: CloudSnapshotCut) throws -> CloudBrainAgentsExport {
        try requireStarted()
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        let records = try cloudDiskRecords().filter { record in
          let payload = try record.persistedValue().raw
          return payload["kind"].string != "run" || arrivalRunImages[payload["id"].string ?? ""] != payload["record"]
        }
        _ = try cloudArchive!.capture(records, sourceID: "task-store", complete: true, shape: cloudShape([:]))
        cloudCaptureFailed = false
        return .init(operations: try cloudArchive!.ownOperations(), coverage: try cloudTaskInventory())
    }
    /// Post-write hook: only the parts that were just written, from the values that were written.
    private func cloudCaptureWritten(_ parts: Parts) {
        guard !cloudImporting, cloudArchive?.attached == true, !parts.isEmpty else { return }
        do {
            let records = try CloudBrainTasks.records(tasks: parts.contains(.tasks) ? tasksFileValue() : nil, runs: parts.contains(.runs) ? runsFileValue() : nil,
                receipts: parts.contains(.receipts) ? receiptsFileValue() : nil).filter { record in
                  let payload = try record.persistedValue().raw
                  return payload["kind"].string != "run" || arrivalRunImages[payload["id"].string ?? ""] != payload["record"]
                }
            try cloudArchive!.capture(records, sourceID: "task-store", complete: true, scope: Self.cloudScope(parts), shape: cloudShape([:]))
        } catch { cloudCaptureFailed = true }
    }
    private func cloudMemoryRecords() throws -> [String: NativeRPCValue] {
        let values = cloudFileValues()
        return Dictionary(try CloudBrainTasks.records(tasks: values.tasks, runs: values.runs, receipts: values.receipts).map { ($0.key, try $0.persistedValue().raw) },
            uniquingKeysWith: { first, _ in first })
    }
    private func cloudShape(_ memory: [String: NativeRPCValue]) -> CloudBrainAgentsShape {
        let roots = cloudRoots
        return CloudBrainAgentsShape(show: { op, payload in
            guard let kind = payload["kind"].string, CloudBrainTasks.kinds.contains(kind), let id = payload["id"].string,
                  op.entityId == CloudBrainTasks.entity(kind: kind, id: id) else { throw CloudFailure.invalidRequest }
            switch kind {
            case "task":
                guard let place = payload["place"].string, place == "tasks" || place == "trash" else { throw CloudFailure.invalidRequest }
                let existing = memory[CloudBrainAgentsLedger.key(domain: "tasks", entityID: op.entityId)]?["record"]
                let local = CloudBrainTasks.show(payload["record"], existing: existing, operationID: op.opId,
                    localPath: { project, root in roots.values.first { $0.projectID == project && $0.rootID == root }?.path })
                guard try BackendTaskRecord(local).id == id else { throw CloudFailure.invalidRequest }
                return payload.setting("record", local)
            case "run":
                let row = payload["record"]
                guard row["id"].string == id, row["agent_id"].string != nil, row["session_id"].string != nil || row["conversation_id"].string != nil,
                      row["started_at"].number != nil else { throw CloudFailure.invalidRequest }
                // A run that was still working elsewhere is history only; it never looks like work running here.
                return row["ended_at"].number == nil ? nil : payload
            case "seen":
                guard payload["record"]["at"].number != nil else { throw CloudFailure.invalidRequest }
                return payload
            case "ours":
                guard payload["record"].number != nil else { throw CloudFailure.invalidRequest }
                return payload
            default:
                return nil
            }
        }, share: { value in
            guard value["kind"].string == "task" else { return value }
            return value.setting("record", CloudBrainTasks.share(value["record"], roots: roots))
        })
    }
    public func cloudTaskImport(_ operations: [CloudOperation]) throws -> [CloudItemResult] {
        try requireStarted(); try persistence.writable()
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        let memory = try cloudMemoryRecords()
        cloudImporting = true
        let results: [CloudItemResult]
        do {
            results = try cloudArchive!.importing(operations, current: { memory[$0] }, shape: cloudShape(memory), write: { try self.cloudWriteProjections($0) })
        } catch { cloudImporting = false; throw error }
        cloudImporting = false
        // Anything the import's write also flushed (a waiting local edit) is captured now, from what was written.
        cloudCaptureWritten(.all)
        // No changed callback, run observer, task engine, outbox or external connector is invoked.
        return results
    }
    /// Re-evaluates Cloud records not shown yet (for example after a project folder was mapped on this Mac).
    public func cloudTaskRefresh() throws -> Int {
        try requireStarted(); try persistence.writable()
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        let memory = try cloudMemoryRecords()
        cloudImporting = true; defer { cloudImporting = false }
        return try cloudArchive!.refresh(current: { memory[$0] }, shape: cloudShape(memory), write: { try self.cloudWriteProjections($0) })
    }
    private func cloudWriteProjections(_ items: [CloudBrainAgentsProjection]) throws -> [String: NativeRPCValue?] {
        var nextTasks = tasks, nextOrder = order, nextTrash = trash, nextTrashOrder = trashOrder
        var nextRuns = runs, nextRunOrder = runOrder, nextSeen = seen, nextSeenOrder = seenOrder, nextOurs = ours, nextOursOrder = oursOrder
        var parts: Parts = []
        for item in items {
            guard let image = item.image, let kind = image["kind"].string, let id = image["id"].string else { continue }
            switch kind {
            case "task":
                let record = try BackendTaskRecord(image["record"])
                let toTrash = image["place"].string == "trash"
                // One place per id; the order lists never repeat an id.
                if toTrash {
                    nextTasks[id] = nil; nextOrder.removeAll { $0 == id }
                    if !nextTrashOrder.contains(id) { nextTrashOrder.append(id) }
                    nextTrash[id] = record
                } else {
                    nextTrash[id] = nil; nextTrashOrder.removeAll { $0 == id }
                    if !nextOrder.contains(id) { nextOrder.append(id) }
                    nextTasks[id] = record
                }
                parts.insert(.tasks)
            case "run":
                if !nextRunOrder.contains(id) { nextRunOrder.append(id) }
                nextRuns[id] = image["record"]; parts.insert(.runs)
            case "seen":
                if !nextSeenOrder.contains(id) { nextSeenOrder.append(id) }
                nextSeen[id] = image["record"]; parts.insert(.receipts)
            case "ours":
                guard let at = image["record"].number else { throw CloudFailure.invalidRequest }
                if !nextOursOrder.contains(id) { nextOursOrder.append(id) }
                nextOurs[id] = at; parts.insert(.receipts)
            default:
                continue
            }
        }
        let before = (tasks, order, trash, trashOrder, runs, runOrder, seen, seenOrder, ours, oursOrder)
        (tasks, order, trash, trashOrder) = (nextTasks, nextOrder, nextTrash, nextTrashOrder)
        (runs, runOrder, seen, seenOrder, ours, oursOrder) = (nextRuns, nextRunOrder, nextSeen, nextSeenOrder, nextOurs, nextOursOrder)
        do { if !parts.isEmpty { try flush(parts, now: true) } } catch {
            (tasks, order, trash, trashOrder) = (before.0, before.1, before.2, before.3)
            (runs, runOrder, seen, seenOrder, ours, oursOrder) = (before.4, before.5, before.6, before.7, before.8, before.9)
            throw error
        }
        let after = try cloudMemoryRecords()
        return Dictionary(items.map { ($0.key, after[$0.key]) }, uniquingKeysWith: { first, _ in first })
    }
    public func cloudTaskRetained(_ operations: [CloudOperation]) throws -> Bool { try cloudArchive?.retained(operations) ?? false }
    public func cloudTaskVersions() throws -> [CloudOperation] { try cloudArchive?.revisions() ?? [] }
    public func cloudTaskOwnChanges(after: String?, limit: Int) throws -> [CloudOperation] { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.ownChanges(after: after, limit: limit) }
    public func cloudTaskCursor() throws -> String? { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.cursor() }
    public func cloudTaskSaveCursor(_ value: String) throws { guard cloudArchive != nil else { throw CloudFailure.gateClosed }; try cloudArchive!.saveCursor(value) }
    public func cloudTaskNotices() -> AsyncStream<Void> {
        guard cloudArchive != nil else { return AsyncStream { $0.finish() } }
        return cloudArchive!.notices()
    }
    // MARK: Cloud lane L3 (14 Nov): this Mac's own tasks (local ones only) on the record rule.
    /// Every LOCAL task with where it is kept ("tasks" or "trash"). Tasks of a connected task system are not in it.
    public func cloudKindsTasks() throws -> [(place: String, row: NativeRPCValue)] {
        try requireStarted()
        return order.compactMap { tasks[$0] }.filter(\.isLocal).map { (place: "tasks", row: $0.value) }
            + trashOrder.compactMap { trash[$0] }.filter(\.isLocal).map { (place: "trash", row: $0.value) }
    }
    /// Stores a task as another Mac shared it, exactly as given, in the list or the Trash. Written at once. No change
    /// callback, run observer, task engine or connector is invoked (the Tasks page is refreshed by the display-only
    /// signal). Never over a connected system's task, never a task that is not local.
    public func cloudKindsWrite(_ value: NativeRPCValue, trash toTrash: Bool) throws {
        try requireStarted(); try persistence.writable()
        let record = try BackendTaskRecord(value)
        guard record.isLocal, record.value["keyId"].string == "local" else { throw NativeRPCError.invalidArguments("Only a task of this app can come from the Cloud.") }
        if let current = tasks[record.id] ?? trash[record.id], !current.isLocal { throw NativeRPCError.invalidArguments("A task of a connected system has this id.") }
        let before = (tasks, order, trash, trashOrder), id = record.id
        if toTrash {
            tasks[id] = nil; order.removeAll { $0 == id }
            if !trashOrder.contains(id) { trashOrder.append(id) }
            trash[id] = record
        } else {
            trash[id] = nil; trashOrder.removeAll { $0 == id }
            if !order.contains(id) { order.append(id) }
            tasks[id] = record
        }
        do { try flush(.tasks, now: true) } catch { (tasks, order, trash, trashOrder) = before; throw error }
    }
    /// The task list's own folder: files uploaded into tasks live in it (`BackendTaskAttachments`), and travel as task
    /// files (row I27) from and to exactly there.
    public nonisolated var cloudFilesFolder: URL { persistence.directory }
    /// The finished runs of this app's own tasks (task-runs.json), as stored. A run still working never travels.
    public func cloudKindsRuns() throws -> [NativeRPCValue] {
        try requireStarted()
        return runOrder.compactMap { runs[$0] }.filter { run in
            run["ended_at"].number != nil && (run["task_id"].string?.hasPrefix(BackendCloudKindsTasks.localKey + ":") ?? false)
        }
    }
    /// Stores a finished run as another Mac shared it (its history only). This Mac's own fields of a run it already has
    /// stay. Written at once; no change callback, run observer, task engine or connector is invoked, and a run still
    /// working here is never touched.
    public func cloudKindsWriteRun(_ value: NativeRPCValue) throws {
        try requireStarted(); try persistence.writable()
        guard let id = value["id"].string, !id.isEmpty, value["agent_id"].string != nil, value["started_at"].number != nil,
              value["ended_at"].number != nil, value["session_id"].string != nil || value["conversation_id"].string != nil,
              value["task_id"].string?.hasPrefix(BackendCloudKindsTasks.localKey + ":") == true else {
            throw NativeRPCError.invalidArguments("Only a finished run of a task of this app can come from the Cloud.")
        }
        if let current = runs[id], current["ended_at"].isNullish { throw NativeRPCError.invalidArguments("This run is still working on this Mac.") }
        let before = (runs, runOrder)
        if runs[id] == nil { runOrder.append(id) }
        runs[id] = runs[id].map { $0.merging(value) } ?? value
        do { try flush(.runs, now: true) } catch { (runs, runOrder) = before; throw error }
    }
    // MARK: Tasks everywhere: read-only copies of the tasks a CRM task link sent to another Mac
    /// On a copy: where it lives, `{device, mac, system}` (this Mac only, never sent). A copy is never edited here.
    public static let copyField = "cloudCopy"
    /// The plain refusal for any change to a copy here.
    public static func copyRefusal(_ value: NativeRPCValue) -> NativeRPCError {
        let mac = value[copyField]["mac"].string ?? "another Mac", system = value[copyField]["system"].string ?? "its CRM"
        return NativeRPCError(code: "read-only-copy", message: "This task is from \(system) and lives on \(mac). It can be changed or worked on there only.")
    }
    private func refuseCopy(_ record: BackendTaskRecord?) throws {
        if let record, !record.value[Self.copyField].isNullish { throw Self.copyRefusal(record.value) }
    }
    /// The live tasks of connected CRM links on this Mac: the ones it receives itself and the copies of other Macs'.
    public func cloudLinkedTasks() throws -> [NativeRPCValue] {
        try requireStarted()
        return order.compactMap { tasks[$0] }.filter { !$0.isLocal }.map(\.value)
    }
    /// Stores the read-only copy of another Mac's CRM task exactly as given. Never over a task this Mac receives
    /// itself or one of its own. No change callback, run observer, task engine or connector is invoked.
    public func cloudKindsWriteCopy(_ value: NativeRPCValue) throws {
        try requireStarted(); try persistence.writable()
        let record = try BackendTaskRecord(value)
        guard !record.isLocal, value[Self.copyField].fields != nil, value["keyId"].string != "local" else {
            throw NativeRPCError.invalidArguments("Only a copy of another Mac's CRM task can be stored here.")
        }
        if let current = tasks[record.id] ?? trash[record.id], current.value[Self.copyField].isNullish {
            throw NativeRPCError.invalidArguments("This Mac has this task itself.")
        }
        let before = (tasks, order), id = record.id
        if !order.contains(id) { order.append(id) }
        tasks[id] = record
        do { try flush(.tasks, now: true) } catch { (tasks, order) = before; throw error }
    }
    /// The original went on its Mac: its copy goes here. Only ever a copy.
    public func cloudKindsRemoveCopy(_ id: String) throws {
        try requireStarted(); try persistence.writable()
        guard let current = tasks[id], !current.value[Self.copyField].isNullish else { return }
        let before = (tasks, order)
        tasks[id] = nil; order.removeAll { $0 == id }
        do { try flush(.tasks, now: true) } catch { (tasks, order) = before; throw error }
    }
    /// A travelling purge only reaches an already binned task; a concurrent edit is kept by ancestry.
    public func cloudKindsPurge(_ id: String) throws {
        try requireStarted(); try persistence.writable()
        guard tasks[id] == nil, let row = trash[id], row.isLocal else { return }
        let before = (trash, trashOrder)
        trash[id] = nil; trashOrder.removeAll { $0 == id }
        do { try flush(.tasks, now: true) } catch { (trash, trashOrder) = before; throw error }
    }
    public func all(includeTrash: Bool = false) throws -> [BackendTaskRecord] { try requireStarted(); return order.compactMap { tasks[$0] } + (includeTrash ? trashOrder.compactMap { trash[$0] } : []) }
    public func inTrash() throws -> [BackendTaskRecord] { try requireStarted(); return trashOrder.compactMap { trash[$0] } }
    public func byID(_ id: String, includeTrash: Bool = false) throws -> BackendTaskRecord? { try requireStarted(); return tasks[id] ?? (includeTrash ? trash[id] : nil) }
    public func bySession(_ id: String) throws -> BackendTaskRecord? {
        try requireStarted()
        if sessionIndex == nil {
            var index: [String: String] = [:]
            for task in tasks.values { if let session = task.sessionID, index[session] == nil { index[session] = task.id } }
            sessionIndex = index
        }
        return sessionIndex?[id].flatMap { tasks[$0] }
    }
    /// `now`: written at once even inside a burst (U141).
    public func put(_ value: NativeRPCValue, now: Bool = false) async throws -> BackendTaskRecord {
        let record = try putNow(value, now: now); await changed(); return record
    }
    /// Every mutation and flush completes before callbacks can reenter Store.
    private func putNow(_ value: NativeRPCValue, decisionOwner: Bool = false, now: Bool = false) throws -> BackendTaskRecord {
        try requireStarted(); try requireCompletionFence(); try persistence.writable()
        let id = value["id"].string ?? "", previous = tasks[id]
        // Tasks everywhere: a read-only copy of another Mac's CRM task is never changed, assigned or started here.
        try refuseCopy(previous)
        var value = value
        if !decisionOwner {
            if let previous {
                for key in PCDecisions.protectedKeys {
                    if !value.has(key), key == "decisionEligible" || !PCDecisions.requires(previous.value) {
                        if previous.value.has(key) { value = value.setting(key, previous.value[key]) }
                    } else if value[key] != previous.value[key] {
                        throw NativeRPCError(code: "decision-protected", message: "Only the owner workflow action can change a task's decision requirement.")
                    }
                }
            } else if PCDecisions.protectedKeys.contains(where: { value.has($0) }) {
                throw NativeRPCError(code: "decision-protected", message: "A new task cannot copy or supply decision approval markers.")
            }
        }
        if previous == nil {
            if PCDecisions.eligible(value), value["assignee"]["kind"].string == "none" { value = value.setting("decisionEligible", .bool(true)) }
        } else if let previous {
            if PCDecisions.requires(previous.value), PCDecisions.scopeKeys.filter({ !$0.hasPrefix("decision") }).contains(where: { previous.value[$0] != value[$0] }) {
                value = value.setting("decisionEpoch", .number((previous.value["decisionEpoch"].number ?? 0) + 1))
            }
            if !["none", "human"].contains(value["assignee"]["kind"].string ?? "") { value = value.removing("decisionEligible") }
        }
        let record = try BackendTaskRecord(value.setting("updatedAt", .number(BackendTaskValues.time())))
        let before = tasks, oldOrder = order, historyBefore = (runs, runOrder, runRollups, historySince)
        do {
            let ran = try observeTaskRun(record, before: tasks[record.id])
            if tasks[record.id] == nil { order.append(record.id) }; tasks[record.id] = record; prune()
            try flush(ran ? [.tasks, .runs] : .tasks, now: decisionOwner || now)
        } catch { tasks = before; order = oldOrder; (runs, runOrder, runRollups, historySince) = historyBefore; throw error }; return record
    }
    public func putDecisionTask(_ value: NativeRPCValue) async throws -> BackendTaskRecord {
        guard PCDecisions.eligible(value), value["assignee"]["kind"].string == "none", value["decisionRequired"].bool == true,
              value["decisionCreateRequest"].string != nil, value["decisionID"].string != nil, value["decisionPolicyID"].string != nil else { throw NativeRPCError.invalidArguments("A decision task must be created unassigned with its protected binding.") }
        let record = try putNow(value, decisionOwner: true); await changed(); return record
    }
    /// The business-decision service is the sole registered owner of this seam.
    /// Generic put/update cannot supply, remove or replace these markers.
    public func decisionMarker(_ id: String, policy: String?, decision: String?, required: Bool, expected: String? = nil) async throws -> BackendTaskRecord {
        guard let task = try byID(id) else { throw NativeRPCError.invalidArguments("That local task no longer exists.") }
        if let expected, BackendPCDecisionMarker.fingerprint(task) != expected { throw NativeRPCError(code: "decision-stale", message: "The task changed at the marker write boundary.") }
        let value = task.value.setting("decisionRequired", .bool(required))
            .setting("decisionPolicyID", policy.map(NativeRPCValue.string) ?? .null)
            .setting("decisionID", decision.map(NativeRPCValue.string) ?? .null)
            .setting("decisionEpoch", .number((task.value["decisionEpoch"].number ?? 0) + 1))
        let record = try putNow(value, decisionOwner: true); await changed(); return record
    }
    public func noteTokenUsage(sessionID: String, totalTokens: Double, expectedTaskID: String,
                               expectedAssignee: NativeRPCValue, expectedRunID: String?) async throws -> (task: BackendTaskRecord, warned: Bool)? {
        try requireStarted(); try requireCompletionFence()
        guard totalTokens.isFinite, (0...1e15).contains(totalTokens), let task = tasks[expectedTaskID],
              task.sessionID == sessionID, task.value["assignee"] == expectedAssignee,
              task.value["agoptRunID"].string == expectedRunID, task.value["stopped"].bool != true,
              task.value["agoptEfficiencyApplied"].bool == true else { return nil }
        let previous = task.value["agoptUsageTotal"].number ?? 0
        guard totalTokens >= previous else { return nil }
        let used = (task.value["tokenUsage"].number ?? 0) + totalTokens - previous
        var buckets = BackendAGOPTTaskPolicy.usageByAgent(task)
        if let agent = task.value["agoptAgentID"].string { buckets = buckets.setting(agent, .number((buckets[agent].number ?? 0) + totalTokens - previous)) }
        let cap = task.value["agoptTaskTokenBudget"].number ?? 0, percent = task.value["agoptWarningPercent"].number ?? 80
        let warned = cap > 0 && used >= cap * percent / 100 && task.value["agoptTaskBudgetWarned"].bool != true
        var value = task.value.setting("agoptUsageTotal", .number(totalTokens)).setting("agoptUsageMeasured", .bool(true))
            .setting("tokenUsage", .number(used)).setting("tokenUsageByAgent", buckets)
        if warned { value = value.setting("agoptTaskBudgetWarned", .bool(true)) }
        let updated = try putNow(value); await changed(); return (updated, warned)
    }
    public func update(_ id: String, patch: NativeRPCValue, now: Bool = false) async throws -> BackendTaskRecord {
        guard let task = try byID(id) else { throw NativeRPCError.invalidArguments("That task no longer exists.") }
        guard !patch.has("id"), !patch.has("keyId"), !patch.has("externalTaskId") else { throw NativeRPCError.invalidArguments("Task identity cannot change") }
        return try await put(task.value.merging(patch), now: now)
    }
    public func note(_ id: String, by: String, kind: String, text: String) async throws {
        guard let task = try byID(id) else { throw NativeRPCError.invalidArguments("That task no longer exists.") }
        let note = BackendTaskValues.object([("id", .string("task-note-" + UUID().uuidString.lowercased())), ("at", .number(BackendTaskValues.time())), ("by", .string(by)), ("kind", .string(kind)), ("text", .string(text))])
        _ = try await update(id, patch: BackendTaskValues.object([("notes", .array(Array(((task.value["notes"].elements ?? []) + [note]).suffix(100))))]))
    }
    public func claim(_ id: String, sessionID: String, liveSessionIDs: Set<String>, expectedAssignee: NativeRPCValue? = nil) async throws -> Bool {
        guard let task = try byID(id) else { throw NativeRPCError.invalidArguments("That task no longer exists.") }
        if let expectedAssignee {
            guard task.value["assignee"] == expectedAssignee, task.value["stopped"].bool != true else { throw NativeRPCError.invalidArguments("The task changed assignment before its brief was delivered. The new session was stopped.") }
        }
        if tasks.values.contains(where: { $0.id != id && $0.sessionID == sessionID }) { return false }
        if let holder = task.sessionID, holder != sessionID, liveSessionIDs.contains(holder) { return false }
        _ = try await update(id, patch: BackendTaskValues.object([("sessionId", .string(sessionID)), ("process", .string("running"))]), now: true); return true
    }
    /// Rebind only one completed, identity-matched worker, in one persistence
    /// transaction. No moment leaves two tasks with the same session grant.
    public func transferSession(from oldID: String, to newID: String, expectedAssignee: NativeRPCValue,
                                liveSessionIDs: Set<String>, expectedChoices: NativeRPCValue? = nil) async throws -> Bool {
        try requireStarted(); try persistence.writable()
        guard oldID != newID, let old = tasks[oldID], let next = tasks[newID],
              let session = old.sessionID, liveSessionIDs.contains(session), next.sessionID == nil,
              !old.value["result"].isNullish, old.value["stopped"].bool != true,
              next.value["stopped"].bool != true, next.value["assignee"] == expectedAssignee,
              next.assigneeKind == "agent", BackendTaskSessionGate.ownerAgentID(old) == next.agentID, old.value["agoptEfficiencyApplied"].bool == true,
              next.value["agoptEfficiencyApplied"].bool == true else { return false }
        for field in ["keyId", "notificationKeyId", "project", "projectId", "agoptAgentID", "agoptProvider", "agoptAccount", "agoptProfileID", "agoptSettingsSignature", "agoptModel", "agoptEffort"] {
            guard old.value[field] == next.value[field] else { return false }
        }
        if let expectedChoices {
            for field in ["model", "effort", "tokenBudget"] {
                let current = next.value[field].isNullish ? NativeRPCValue.null : next.value[field]
                let expected = expectedChoices[field].isNullish ? NativeRPCValue.null : expectedChoices[field]
                guard current == expected else { return false }
            }
        }
        guard !tasks.values.contains(where: { $0.id != oldID && $0.sessionID == session }) else { return false }
        let before = tasks, now = BackendTaskValues.time(), historyBefore = (runs, runOrder, runRollups, historySince)
        tasks[oldID] = try BackendTaskRecord(old.value.setting("agoptRunRetired", .bool(true)).setting("agoptRunEndReason", .string("reassigned")).setting("agoptRunID", .string(UUID().uuidString.lowercased())).setting("sessionId", .null).setting("process", .string("exited"))
            .setting("keepOpenUntil", .null).setting("keepAliveUntilClose", .bool(false)).setting("updatedAt", .number(now)))
        tasks[newID] = try BackendTaskRecord(next.value.setting("sessionId", .string(session)).setting("process", .string("running"))
            .setting("agoptPriorTurn", old.value["lastTurn"].isNullish ? (old.value["agoptPriorTurn"].isNullish ? .null : old.value["agoptPriorTurn"]) : old.value["lastTurn"])
            .setting("conversationId", old.value["conversationId"].isNullish ? .null : old.value["conversationId"]).setting("agoptUsageTotal", old.value["agoptUsageTotal"].isNullish ? .number(0) : old.value["agoptUsageTotal"])
            .setting("keepOpenUntil", .null).setting("keepAliveUntilClose", .bool(false)).setting("runStartedAt", .number(now)).setting("updatedAt", .number(now)))
        do {
            if let movedOld = tasks[oldID], let movedNew = tasks[newID] { _ = try observeTaskRun(movedOld, before: old); _ = try observeTaskRun(movedNew, before: next) }
            try flush([.tasks, .runs], now: true)
        } catch { tasks = before; (runs, runOrder, runRollups, historySince) = historyBefore; throw error }
        await changed(); return true
    }
    public func release(_ id: String, process: String = "exited") async throws {
        _ = try await update(id, patch: BackendTaskValues.object([("sessionId", .null), ("process", .string(process)), ("keepOpenUntil", .null), ("keepAliveUntilClose", .bool(false))]), now: true)
    }
    public func moveToTrash(_ id: String, deletedBy actor: CloudDeleteActor? = nil) async throws {
        // This Mac's name comes from the device list (lead decision 5); read before the checks, so no await follows them.
        let given: CloudDeleteActor
        if let actor { given = actor } else { given = await recordDeletes.currentActor() }
        let scoped = BackendArrivalB9KeeperTransactions.expected
        let expected = scoped.isEmpty ? try recordDeletes.arrivalOriginals().filter { $0.recordId == "task:" + id } : scoped
        try arrivalMoveToTrash(id, actor: given, expected: expected,
          comparing: nil, lease: BackendArrivalB9KeeperTransactions.lease)
        await changed()
    }
    /// Actor exclusion plus the durable ledger transaction surround the final expected-row check,
    /// keep/pending write and tasks.json publication. No await exists inside this operation.
    func arrivalMoveToTrash(_ id: String, actor: CloudDeleteActor, expected: [ArrivalEntry],
      comparing: BackendTaskRecord?, lease: BackendArrivalW8Delete.Lease?) throws {
      guard let current = tasks[id], comparing == nil || current == comparing else { throw CloudFailure.versionChanged }
      try arrivalDeleteTasks(actor: actor, expected: expected, comparing: [current], lease: lease)
    }
    func arrivalDeleteTasks(actor: CloudDeleteActor, expected: [ArrivalEntry], comparing: [BackendTaskRecord],
      lease: BackendArrivalW8Delete.Lease?, engineCommit: Bool = false) throws {
      try requireStarted(); try persistence.writable()
      if let lease { try arrivalRequireActive(lease: lease) }
      guard !comparing.isEmpty, comparing.allSatisfy({ tasks[$0.id] == $0 }) else { throw CloudFailure.versionChanged }
      let removal = BackendArrivalTaskRemovalAuthority.current
      for record in comparing {
        try refuseCopy(record)
        if lease != nil, record.sessionID != nil, removal == nil { throw ArrivalReceiveFailure.ownerBusy }
      }
      try recordDeletes.arrivalWithState(lease: lease, expected: expected, table: BackendCloudKindsTasks.table) { state, keeper in
        func commit() throws {
          if lease != nil, arrivalEnabled?() != true { throw CloudFailure.unavailable }
          // The local service also retires Hoot work without a session id. Its asynchronous engine
          // callback needs E3's real fenced capability; a raw record write cannot stand in for it.
          if let removal {
            guard let lease, lease.account === removal.lease.account, comparing.count == 1, comparing[0] == removal.expected, expected == removal.originals,
              actor == removal.actor, removal.received == nil else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
            try removal.requireFinalRecord(comparing[0])
          }
          if lease != nil, recordDeletes.arrivalNeedsTaskEngineUnlocked(), !engineCommit, removal == nil { throw BackendArrivalW8Delete.Failure.missingWriterLease }
          let pending = expected.isEmpty ? nil : try BackendArrivalB9KeeperTransactions.pending(entries: expected,
            intent: actor.intent(place: "", scope: .everywhere))
          if let pending {
            guard Set(expected.map(\.recordId)) == Set(comparing.map { "task:" + $0.id }) else { throw CloudFailure.versionChanged }
            try state.arrivalPrepare(pending, expected: expected, actor: actor)
            for record in comparing {
              try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "task:" + record.id, kind: "task", content: record.value.encodedJSON())
            }
          }
          let before = (tasks, trash, order, trashOrder)
          for record in comparing {
            let intent = actor.intent(place: "task:" + record.id, scope: .everywhere)
            try recordDeletes.arrivalClearRestoringUnlocked(intent.place)
            try state.putIntent(intent)
            let metadata = RecordsDeleteLedger.metadata(intent, macName: actor.macName)
            tasks[record.id] = nil
            trash[record.id] = try BackendTaskRecord(record.value.merging(metadata).setting("deletedAt", .number(Double(actor.at))).setting("updatedAt", .number(BackendTaskValues.time())))
            order.removeAll { $0 == record.id }
            if !trashOrder.contains(record.id) { trashOrder.append(record.id) }
          }
          var committed = false
          do {
            try flush(.tasks, now: true)
            committed = true
            if persistence.ownership != .memory {
              guard try persistence.read("tasks.json") == tasksFileValue() else { throw CloudFailure.checksumMismatch }
            }
            if let pending { try state.arrivalApplied(pending) }
          } catch { if !committed { (tasks, trash, order, trashOrder) = before }; throw error }
        }
        if let removal { try removal.lease.withMutation(commit) }
        else { try commit() }
      }
    }

    /// Remove exactly one local record already in Trash; active tasks are never eligible.
    public func purgeTrash(_ id: String) async throws {
      try recordDeletes.arrivalWithState(lease: BackendArrivalB9KeeperTransactions.lease) { _, keeper in
        try requireStarted(); try persistence.writable()
        guard let record = trash[id], record.isLocal, record.sessionID == nil else {
          throw NativeRPCError.invalidArguments("Only a stopped local task in Trash can be permanently deleted.")
        }
        let before = (trash, trashOrder)
        trash[id] = nil; trashOrder.removeAll { $0 == id }
        var committed = false
        do {
          try flush(.tasks, now: true)
          committed = true
          if persistence.ownership != .memory {
            guard try persistence.read("tasks.json") == tasksFileValue() else { throw CloudFailure.checksumMismatch }
          }
          try recordDeletes.arrivalSaveUnlocked("purged:task:" + id, .bool(true), restoring: false)
          try keeper.arrivalPurge(itemKey: "task:" + id)
        } catch { if !committed { (trash, trashOrder) = before }; throw error }
      }
      await changed()
    }
    public func restore(_ id: String) async throws -> BackendTaskRecord {
      let restored = try recordDeletes.arrivalWithState(lease: BackendArrivalB9KeeperTransactions.lease) { state, keeper in
        try requireStarted(); try persistence.writable()
        guard let record = trash[id], record.isLocal, tasks[id] == nil else {
          throw NativeRPCError.invalidArguments("That task is not in the Trash.")
        }
        try BackendArrivalB9KeeperTransactions.lease?.require(state.arrivalOriginals().filter { $0.recordId == "task:" + id })
        // The Trash record remains authoritative until tasks.json is published and read back.
        let before = (tasks, trash, order, trashOrder)
        let restored = try BackendTaskRecord(RecordsDeleteLedger.clearing(record.value)
          .setting("deletedAt", .null).setting("updatedAt", .number(BackendTaskValues.time())))
        trash[id] = nil; tasks[id] = restored
        trashOrder.removeAll { $0 == id }; order.append(id)
        var committed = false
        do {
          try flush(.tasks, now: true)
          committed = true
          if persistence.ownership != .memory {
            guard try persistence.read("tasks.json") == tasksFileValue() else { throw CloudFailure.checksumMismatch }
          }
          try state.clearIntent(at: "task:" + id)
          try state.clearMark(at: "task:" + id)
          try recordDeletes.arrivalClearSavedUnlocked("purged:task:" + id)
          try recordDeletes.arrivalSaveUnlocked("task:" + id, .bool(true), restoring: true)
          return restored
        } catch { if !committed { (tasks, trash, order, trashOrder) = before }; throw error }
      }
      await changed()
      return restored
    }
    public func updateInTrash(_ id: String, patch: NativeRPCValue) async throws {
        try requireStarted(); try persistence.writable(); guard let current = trash[id] else { throw NativeRPCError.invalidArguments("That task is not in the Trash.") }
        guard !patch.has("id"), !patch.has("keyId"), !patch.has("externalTaskId") else { throw NativeRPCError.invalidArguments("Task identity cannot change") }
        trash[id] = try BackendTaskRecord(current.value.merging(patch).setting("updatedAt", .number(BackendTaskValues.time())))
        do { try flush(.tasks, now: true) } catch { trash[id] = current; throw error }; await changed()
    }
    @discardableResult public func relinkGoal(_ id: String, parent: String?) async throws -> [BackendTaskRecord] {
        try requireStarted(); try persistence.writable(); let before = (tasks, trash)
        let affected = (Array(tasks.values) + Array(trash.values)).filter { $0.value["goalId"].string == id }
        for key in Array(tasks.keys) where tasks[key]?.value["goalId"].string == id { tasks[key] = try BackendTaskRecord(tasks[key]!.value.setting("goalId", parent.map(NativeRPCValue.string) ?? .null)) }
        for key in Array(trash.keys) where trash[key]?.value["goalId"].string == id { trash[key] = try BackendTaskRecord(trash[key]!.value.setting("goalId", parent.map(NativeRPCValue.string) ?? .null)) }
        do { try flush(.tasks, now: true) } catch { (tasks, trash) = before; throw error }; await changed(); return affected
    }
    public func restoreGoalLinks(_ records: [BackendTaskRecord], expectedParent: String?) async throws {
        try requireStarted(); try persistence.writable(); let before = (tasks, trash)
        for record in records {
            if let current = tasks[record.id], current.value["goalId"].string == expectedParent { tasks[record.id] = try BackendTaskRecord(current.value.setting("goalId", record.value["goalId"])) }
            if let current = trash[record.id], current.value["goalId"].string == expectedParent { trash[record.id] = try BackendTaskRecord(current.value.setting("goalId", record.value["goalId"])) }
        }
        do { try flush(.tasks, now: true) } catch { (tasks, trash) = before; throw error }; await changed()
    }
    public func answered(keyID: String, eventID: String) throws -> NativeRPCValue { try requireStarted(); return seen[keyID + ":" + eventID]?["answer"] ?? .missing }
    public func remember(keyID: String, eventID: String, answer: NativeRPCValue) throws {
        try requireStarted(); try persistence.writable(); let before = seen, oldOrder = seenOrder, key = keyID + ":" + eventID
        if seen[key] == nil { seenOrder.append(key) }; seen[key] = BackendTaskValues.object([("at", .number(BackendTaskValues.time())), ("answer", answer)])
        pruneReceipts(); do { try flush(.receipts, now: true) } catch { seen = before; seenOrder = oldOrder; throw error }
    }
    public func markOurs(keyID: String, eventID: String) throws {
        try requireStarted(); try persistence.writable(); let before = ours, oldOrder = oursOrder, key = keyID + ":" + eventID; if ours[key] == nil { oursOrder.append(key) }; ours[key] = BackendTaskValues.time()
        pruneReceipts(); do { try flush(.receipts, now: true) } catch { ours = before; oursOrder = oldOrder; throw error }
    }
    public func isOurs(keyID: String, eventID: String) throws -> Bool { try requireStarted(); return ours[keyID + ":" + eventID] != nil }
    public func nextSequence(_ id: String) throws -> Int {
        try requireStarted(); try persistence.writable(); guard let current = tasks[id] else { throw NativeRPCError.invalidArguments("That task no longer exists.") }
        let sequence = Int(current.value["seq"].number ?? 0)
        tasks[id] = try BackendTaskRecord(current.value.setting("seq", .number(Double(sequence + 1))).setting("updatedAt", .number(BackendTaskValues.time())))
        do { try flush(.tasks, now: true) } catch { tasks[id] = current; throw error }; return sequence
    }
    public func stop() throws {
        writeTimer?.cancel(); writeTimer = nil
        if loaded, persistence.ownership != .readOnly { try requireCompletionFence(); dirty = .all; try writeDirty() }
    }
    public func requireWritableOwnership() throws { try persistence.writable() }
    private func requireStarted() throws { guard loaded else { throw NativeRPCError(code: "not-started", message: "Task records have not been opened") } }
    /// CRM event receipts older than 7 days, or past 5,000 of a kind, go. Done when one is added and at start (U141: it
    /// went through both 5,000-entry maps on every change of any task).
    private func pruneReceipts() {
        let cutoff = BackendTaskValues.time() - 7 * 86_400_000
        seen = seen.filter { ($0.value["at"].number ?? 0) >= cutoff }; ours = ours.filter { $0.value >= cutoff }
        seenOrder.removeAll { seen[$0] == nil }; oursOrder.removeAll { ours[$0] == nil }
        for key in seenOrder.prefix(max(0, seen.count - 5_000)) { seen[key] = nil }; for key in oursOrder.prefix(max(0, ours.count - 5_000)) { ours[key] = nil }
        seenOrder.removeAll { seen[$0] == nil }; oursOrder.removeAll { ours[$0] == nil }
    }
    /// U141 (#182): a local task 30 days in the Trash is deleted for good, so the Trash (and the file) no longer only
    /// grows. Looked at, at most, once an hour.
    /// Lead decision 2 (review A2): the ageing is THIS MAC'S OWN and never travels (no purge is recorded, so nothing is
    /// sent and no other device loses anything). It goes by the SERVICE clock only; while that clock is not known
    /// nothing ages at all, so a Mac whose own clock is wrong can empty nothing. Only "Delete for good" pressed by a
    /// person (`purgeTrash`) travels.
    static let trashDays = 30.0
    private var trashAgedAt: Double?
    private func ageTrash() {
        guard let service = recordDeletes.serviceNow() else { return }
        let now = Double(service)
        if let last = trashAgedAt, now >= last, now - last < 3_600_000 { return }
        trashAgedAt = now
        let cutoff = now - Self.trashDays * 86_400_000
        for id in trashOrder {
          guard let row = trash[id], row.isLocal, row.sessionID == nil, let deleted = row.value["deletedAt"].number else { continue }
          do {
            if let group = row.value["deletedGroup"].string,
              let deadline = try recordDeletes.arrivalDeadline("task:" + id, group: group) {
              guard service >= deadline else { continue }
            } else { guard deleted < cutoff else { continue } }
            try recordDeletes.save(RecordsDeleteLedger.agedKey("task:" + id), .bool(true))
            trash[id] = nil
          } catch {
            CloudSyncDiagnostics.shared.info("tasks: a retained removal stays while its acceptance cannot be read.")
          }
        }
        do { try recordDeletes.arrivalSweepTaskTrash(before: service) }
        catch { CloudSyncDiagnostics.shared.info("tasks: retained bytes stay while their keeper cleanup cannot finish.") }
    }
    private func prune() {
        ageTrash()
        // U20 (#345): past 500 open CRM tasks the oldest idle ones are archived with a note saying why, never deleted,
        // so they stay findable, restorable and open to later CRM updates.
        let mirrored = order.compactMap { tasks[$0] }.filter { !$0.isLocal && $0.value["archivedAt"].isNullish && $0.value[Self.copyField].isNullish }, extra = mirrored.count - 500
        if extra > 0 {
            let now = BackendTaskValues.time()
            for task in mirrored.filter({ $0.sessionID == nil && $0.process != "queued" }).sorted(by: { ($0.value["updatedAt"].number ?? 0) < ($1.value["updatedAt"].number ?? 0) }).prefix(extra) {
                let note = BackendTaskValues.object([("id", .string("task-note-" + UUID().uuidString.lowercased())), ("at", .number(now)), ("by", .string("system")), ("kind", .string("edited")),
                    ("text", .string("Archived by itself: more than 500 CRM tasks were open here, so the oldest idle ones moved to the archive. Nothing was deleted; Restore from archive brings it back."))])
                if let archived = try? BackendTaskRecord(task.value.setting("archivedAt", .number(now)).setting("notes", .array(Array(((task.value["notes"].elements ?? []) + [note]).suffix(100))))) { tasks[task.id] = archived }
            }
        }
        order.removeAll { tasks[$0] == nil }; trashOrder.removeAll { trash[$0] == nil }
    }
    /// True when the run history changed (U141: only then is task-runs.json written).
    private func observeTaskRun(_ task: BackendTaskRecord, before: BackendTaskRecord?) throws -> Bool {
        let value = task.value, now = BackendTaskValues.time()
        var touched = false
        if let oldID = before?.value["agoptRunID"].string, oldID != value["agoptRunID"].string,
           let oldRun = runs[oldID], oldRun["ended_at"].isNullish {
            let reason = value["agoptRunEndReason"].string ?? "reassigned"
            runs[oldID] = try BackendAGOPTRunHistory.finish(oldRun, outcome: reason == "paused" ? "paused" : "reassigned", at: now, summary: nil, verified: nil); touched = true
        }
        guard value["agoptRunRetired"].bool != true, let id = value["agoptRunID"].string,
              let agent = value["agoptAgentID"].string else { return touched }
        if runs[id] == nil, let session = task.sessionID {
            var row = NativeRPCValue.object([.init("id", .string(id)), .init("agent_id", .string(agent)), .init("task_id", .string(task.id)),
                .init("session_id", .string(session)), .init("conversation_id", value["conversationId"].isNullish ? .null : value["conversationId"]),
                .init("session_name", value["agoptSessionName"].string.map(NativeRPCValue.string) ?? .string(session)),
                .init("provider", value["agoptProvider"]), .init("account_id", value["agoptProfileID"].isNullish ? .null : value["agoptProfileID"]),
                .init("cwd", value["agoptCwd"].string.map(NativeRPCValue.string) ?? .string(task.project)), .init("project_id", value["projectId"].isNullish ? .null : value["projectId"]),
                .init("task_title", value["title"]), .init("started_at", .number(value["runStartedAt"].number ?? now)), .init("ended_at", .null),
                .init("outcome", .string("working")), .init("tokens", .null), .init("cost_usd", .null), .init("billing_kind", .string("unknown")),
                .init("needed_help", .bool(false)), .init("usage_days", .object([])), .init("requested_model", value["agoptModel"].isNullish ? .null : value["agoptModel"]),
                .init("requested_effort", value["agoptEffort"].isNullish ? .null : value["agoptEffort"]),
                // PLAYBOOK-SEATS: what the run used and where each choice came from (playbook / agent / default / task).
                .init("permission", value["agoptPermission"].isNullish ? .null : value["agoptPermission"]),
                .init("sources", value["agoptSources"].isNullish ? .null : value["agoptSources"]),
                .init("playbook_job", value["playbook"]["job"].string.map(NativeRPCValue.string) ?? .null)])
            if let conversation = value["conversationId"].string { row = row.setting("conversation_id", .string(conversation)) }
            runs[id] = row; runOrder.append(id); historySince = historySince ?? now; touched = true
        }
        guard var run = runs[id] else { return touched }
        if let conversation = value["conversationId"].string { run = run.setting("conversation_id", .string(conversation)) }
        if let name = value["agoptSessionName"].string { run = run.setting("session_name", .string(name)) }
        if value["questionOpen"].bool == true { run = run.setting("needed_help", .bool(true)).setting("outcome", .string("waiting")) }
        let previous = before?.value["tokenUsage"].number ?? 0
        if let total = value["tokenUsage"].number, total >= previous, total > previous || run["tokens"].isNullish && value["agoptUsageMeasured"].bool == true {
            run = try BackendAGOPTRunHistory.addUsage(run, tokens: total - previous, reportedAPIUSD: nil,
                billingKind: run["billing_kind"].string ?? "unknown", source: "exact-agent-transcript", at: now, calendar: historyCalendar)
        }
        if run["ended_at"].isNullish {
            if value["stopped"].bool == true { run = try BackendAGOPTRunHistory.finish(run, outcome: "stopped", at: now, summary: nil, verified: nil) }
            else if !value["result"].isNullish {
                let failed = value["result"]["check"].string != nil
                run = try BackendAGOPTRunHistory.finish(run, outcome: failed ? "failed" : "completed", at: value["result"]["at"].number ?? now,
                    summary: value["result"]["answer"].string, verified: value["result"]["verified"].bool)
            } else if before?.sessionID != nil && task.sessionID == nil {
                let reason = value["agoptRunEndReason"].string == "paused" ? "paused" : "lost"
                run = try BackendAGOPTRunHistory.finish(run, outcome: reason, at: now, summary: nil, verified: nil)
            }
        }
        if value["result"]["verified"].bool == true { run = run.setting("verified", .bool(true)) }
        if run != runs[id] { runs[id] = run; touched = true }
        if touched { try pruneRuns() }; return touched
    }
    public func agentRun(_ id: String) throws -> NativeRPCValue? { try requireStarted(); return runs[id] }
    /// Root installs its one calendar before any real run is recorded.
    public func setRunCalendar(_ calendar: Calendar) { historyCalendar = calendar }
    public func agentRuns(_ profileID: String, days: Int? = nil, now: Double) throws -> [NativeRPCValue] {
        try requireStarted()
        let cutoff = days.flatMap { historyCalendar.date(byAdding: .day, value: -$0, to: historyCalendar.startOfDay(for: Date(timeIntervalSince1970: now / 1_000)))?.timeIntervalSince1970 }.map { $0 * 1_000 }
        return runOrder.compactMap { runs[$0] }.filter { row in row["agent_id"].string == profileID && (cutoff.map { (row["started_at"].number ?? 0) >= $0 } ?? true) }
            .sorted { ($0["started_at"].number ?? 0) > ($1["started_at"].number ?? 0) }
    }
    public func agentMonth(_ profileID: String, now: Double) throws -> NativeRPCValue {
        try requireStarted()
        return try BackendAGOPTRunHistory.month(profileID: profileID, runs: Array(runs.values), compacted: runRollups, calendar: historyCalendar, now: now, trackedSince: historySince)
    }
    public func agentWindow(_ profileID: String, days: Int, now: Double) throws -> NativeRPCValue {
        try requireStarted()
        return try BackendAGOPTRunHistory.window(profileID: profileID, runs: Array(runs.values), compacted: runRollups,
            calendar: historyCalendar, now: now, days: days, trackedSince: historySince)
    }
    public func putAgentRun(_ value: NativeRPCValue) async throws {
        try requireStarted(); try requireCompletionFence(); try persistence.writable()
        guard let id = value["id"].string, value["agent_id"].string != nil,
              value["session_id"].string != nil || value["conversation_id"].string != nil,
              value["started_at"].number != nil else { throw NativeRPCError.invalidArguments("Run history needs its real run, agent and session identity.") }
        let before = (runs, runOrder, runRollups, historySince)
        if runs[id] == nil { runOrder.append(id) }; runs[id] = value
        historySince = historySince ?? BackendTaskValues.time()
        do { try pruneRuns(); try flush(.runs) } catch { (runs, runOrder, runRollups, historySince) = before; throw error }
        await changed()
    }
    public func seedRunUsageBaseline(taskID: String, sessionID: String, totalTokens: Double,
                                     expectedRunID: String? = nil, expectedAssignee: NativeRPCValue? = nil) async throws {
        guard totalTokens.isFinite, (0...1e15).contains(totalTokens), let task = try byID(taskID), task.sessionID == sessionID else {
            throw NativeRPCError(code: "usage-unavailable", message: "The measured usage baseline has no current exact task session.")
        }
        guard expectedRunID == nil || task.value["agoptRunID"].string == expectedRunID,
              expectedAssignee == nil || task.value["assignee"] == expectedAssignee else { throw CancellationError() }
        let value = task.value.setting("agoptUsageTotal", .number(max(task.value["agoptUsageTotal"].number ?? 0, totalTokens))).setting("agoptUsageMeasured", .bool(true))
        _ = try putNow(value); await changed()
    }
    public func addAgentRunUsage(_ id: String, tokens: Double?, apiUSD: Double?, billingKind: String, source: String?, at: Double) async throws {
        guard let run = runs[id] else { throw NativeRPCError(code: "missing-run", message: "That actual run is not recorded.") }
        try await putAgentRun(BackendAGOPTRunHistory.addUsage(run, tokens: tokens, reportedAPIUSD: apiUSD, billingKind: billingKind, source: source, at: at, calendar: historyCalendar))
    }
    public func agentRuntime(_ profileID: String) throws -> NativeRPCValue { try requireStarted(); return runtimeState[profileID] }
    /// L4-AGENTS (11 Oct): an agent id that is used again (a new hire with the same name) must not inherit the
    /// old agent's runs. They are kept for the totals under a retired id, never deleted; its runtime state goes.
    public func retireAgentHistory(_ profileID: String) async throws {
        try requireStarted(); try persistence.writable()
        let retiredHistory = try BackendArrivalSeatEffects.withMutation(agentIDs: [profileID]) {
          let ownRuns = runOrder.filter { runs[$0]?["agent_id"].string == profileID }
          let ownRollups = (runRollups.fields ?? []).filter { $0.key.hasPrefix(profileID + ":") }
          guard !ownRuns.isEmpty || !ownRollups.isEmpty || !runtimeState[profileID].isNullish else { return false }
          let before = (runs, runRollups, runtimeState), retired = profileID + "~retired-" + String(Int(BackendTaskValues.time()))
          for id in ownRuns { runs[id] = runs[id]?.setting("agent_id", .string(retired)) }
          var rollups = runRollups
          for field in ownRollups {
              rollups = rollups.removing(field.key)
              var bucket = field.value; if bucket["agent_id"].string == profileID { bucket = bucket.setting("agent_id", .string(retired)) }
              rollups = rollups.setting(retired + String(field.key.dropFirst(profileID.count)), bucket)
          }
          runRollups = rollups; runtimeState = runtimeState.removing(profileID)
          do { try flush(.runs, now: true) } catch { (runs, runRollups, runtimeState) = before; throw error }
          return true
        }
        if retiredHistory { await changed() }
    }
    public func updateAgentRuntime(_ profileID: String, patch: NativeRPCValue) async throws {
        try requireStarted(); try requireCompletionFence(); try persistence.writable()
        let before = runtimeState
        let existing = runtimeState[profileID].fields == nil ? NativeRPCValue.object([]) : runtimeState[profileID]
        runtimeState = runtimeState.setting(profileID, existing.merging(patch))
        do { try flush(.runs, now: true) } catch { runtimeState = before; throw error }; await changed()
    }
    private func pruneRuns() throws {
        let overflow = runOrder.count - 1_000
        guard overflow > 0 else { return }
        let closed = runOrder.compactMap { runs[$0] }.filter { $0["ended_at"].number != nil }
            .sorted { ($0["ended_at"].number ?? 0) < ($1["ended_at"].number ?? 0) }
        for run in closed.prefix(overflow) {
            runRollups = try BackendAGOPTRunHistory.compact(run, into: runRollups, calendar: historyCalendar)
            if let id = run["id"].string { runs[id] = nil; runOrder.removeAll { $0 == id } }
        }
    }
    public func requireCompletionFence() throws {
        guard let run = BackendAGOPTCompletionFence.current else { return }
        try Task.checkCancellation()
        guard let task = tasks[run.taskID], task.value["stopped"].bool != true,
              task.value["agoptRunID"].string == run.runID else { throw CancellationError() }
    }
    /// Marks `parts` changed and writes them, now or (a routine change inside a burst) when the write delay has passed
    /// since the last write. A write now takes every part still waiting with it.
    private func flush(_ parts: Parts, now: Bool = false) throws {
        try requireCompletionFence()
        dirty.formUnion(parts)
        if !now, writeDelay > 0, let last = lastWrite {
            let since = BackendTaskValues.time() - last
            if since >= 0, since < writeDelay { scheduleWrite(after: writeDelay - since); return }
        }
        try writeDirty()
    }
    /// The run history and receipts go first: an old tasks.json loses them only after their own files hold them.
    private func writeDirty() throws {
        if dirty.contains(.runs) {
            try persistence.write(Self.runsFile, value: runsFileValue())
            dirty.remove(.runs)
            // Cloud capture follows each successful write, from exactly the value written (finding 14).
            cloudCaptureWritten(.runs)
        }
        if dirty.contains(.receipts) {
            try persistence.write(Self.receiptsFile, value: receiptsFileValue())
            dirty.remove(.receipts)
            cloudCaptureWritten(.receipts)
        }
        if dirty.contains(.tasks) {
            try persistence.write("tasks.json", value: tasksFileValue())
            dirty.remove(.tasks)
            cloudCaptureWritten(.tasks)
        }
        lastWrite = BackendTaskValues.time()
    }
    private func scheduleWrite(after milliseconds: Double) {
        guard writeTimer == nil else { return }
        writeTimer = BackendTaskTimers.schedule(milliseconds: milliseconds) { [weak self] in await self?.writeWaiting() }
    }
    private func writeWaiting() {
        writeTimer = nil
        guard loaded, !dirty.isEmpty else { return }
        // A failed write keeps the parts marked: tried again after the delay, and by the next change written at once.
        do { try writeDirty() } catch { scheduleWrite(after: max(writeDelay, 1_000)) }
    }
}


extension BackendTaskStore {
  func arrivalFinishPending(_ pending: BackendArrivalW8Delete.PendingPublication,
    lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalRequireActive(lease: lease)
    try recordDeletes.arrivalWithState(lease: lease) { state, _ in
      guard arrivalEnabled?() == true else { throw CloudFailure.unavailable }
      for entry in pending.entries {
        guard let id = BackendCloudKindsTasks.kind.id(of: entry.recordId), tasks[id] == nil,
          trash[id]?.value["deletedGroup"].string == pending.intent.group else { throw CloudFailure.versionChanged }
      }
      try state.arrivalApplied(pending)
    }
  }
  func arrivalReceiveRemoval(_ entry: ArrivalEntry, intent: CloudDeleteIntent, generation: ArrivalCounter,
    committedAt: Int64, expected: [ArrivalEntry], lease: BackendArrivalW8Delete.Lease, engineCommit: Bool = false) throws {
    try arrivalRequireActive(lease: lease); try persistence.writable()
    guard let id = BackendCloudKindsTasks.kind.id(of: entry.recordId), intent.scope == .everywhere else { throw CloudFailure.invalidRequest }
    try recordDeletes.arrivalWithState(lease: lease, expected: tasks[id] == nil ? [] : expected,
      table: BackendCloudKindsTasks.table) { state, keeper in
      let removal = BackendArrivalTaskRemovalAuthority.current
      func commit() throws {
        guard arrivalEnabled?() == true else { throw CloudFailure.unavailable }
        if let record = tasks[id] {
          if let removal {
            guard lease.account === removal.lease.account, removal.entry == entry, removal.originals == expected, removal.received?.0 == generation,
              removal.received?.1 == committedAt, removal.actor.intent(place: entry.recordId, scope: .everywhere) == intent else {
              throw BackendArrivalW8Delete.Failure.invalidAuthority
            }
            try removal.requireFinalRecord(record)
          }
          guard engineCommit || removal != nil || !recordDeletes.arrivalNeedsTaskEngineUnlocked() else { throw BackendArrivalW8Delete.Failure.missingWriterLease }
          guard !expected.isEmpty, record.isLocal else { throw CloudFailure.versionChanged }
          guard record.sessionID == nil || removal != nil else { throw ArrivalReceiveFailure.ownerBusy }
          try refuseCopy(record)
          try state.arrivalReceived(entry, generation: generation, committedAt: committedAt)
          try keeper.arrivalRetain(action: intent.group, itemKey: entry.recordId, kind: "task", content: record.value.encodedJSON())
          try state.arrivalReceived(entry, generation: generation, committedAt: committedAt)
          let before = (tasks, trash, order, trashOrder)
          let actor = CloudDeleteActor(by: intent.by, mac: intent.mac, macName: RecordsDeleteLedger.unknownMac,
            session: intent.session, agent: intent.agent, at: intent.at, group: intent.group)
          tasks[id] = nil
          trash[id] = try BackendTaskRecord(record.value.merging(RecordsDeleteLedger.metadata(intent, macName: actor.macName))
            .setting("deletedAt", .number(Double(intent.at))))
          order.removeAll { $0 == id }; if !trashOrder.contains(id) { trashOrder.append(id) }
          var committed = false
          do {
            try flush(.tasks, now: true)
            committed = true
            if persistence.ownership != .memory {
              guard try persistence.read("tasks.json") == tasksFileValue() else { throw CloudFailure.checksumMismatch }
            }
            try keeper.arrivalAcceptVerified(action: intent.group, generation: generation, committedAt: committedAt)
          } catch { if !committed { (tasks, trash, order, trashOrder) = before }; throw error }
        } else { try state.arrivalReceived(entry, generation: generation, committedAt: committedAt) }
        try state.arrivalReceivedApplied(entry)
      }
      if let removal { try removal.lease.withMutation(commit) }
      else { try commit() }
    }
  }
  func arrivalUseVersion(_ item: String, sha256: String, lease: BackendArrivalW8Delete.Lease) throws {
    try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      try requireStarted(); try persistence.writable()
      guard let id = BackendCloudKindsTasks.kind.id(of: item), let current = tasks[id],
        current.isLocal, current.sessionID == nil, try state.mark(at: item) == nil,
        try keeper.version(itemKey: item, sha256: sha256) != nil,
        let bytes = keeper.content(kind: "task", sha256: sha256) else { throw CloudFailure.versionChanged }
      let previous = try BackendTaskRecord(NativeRPCValue.parseJSON(bytes))
      guard previous.id == id else { throw CloudFailure.invalidRequest }
      _ = try keeper.keep(kind: "task", itemKey: item, name: current.value["title"].string ?? "Task", place: nil,
        at: BackendArrivalB9KeeperTransactions.timestamp(current.value["updatedAt"].number), device: "", content: current.value.encodedJSON(), now: Int64(BackendTaskValues.time()))
      let inert = CloudBrainTasks.show(previous.value, existing: current.value, operationID: sha256, localPath: { _, _ in nil })
      tasks[id] = try BackendTaskRecord(inert)
      do { try flush(.tasks, now: true) } catch { tasks[id] = current; throw error }
    }
  }
}


extension BackendTaskStore {
  public func arrivalHistoryInventory(keyEpoch: Int, authority: BackendArrivalW5Browser.Authority,
    enabled: @Sendable () -> Bool = { true }) throws -> BackendArrivalHistory.Inventory {
    try requireStarted()
    try authority.withMutation { guard enabled() else { throw CloudFailure.unavailable } }
    try arrivalCheck()
    guard arrivalKeyEpoch == keyEpoch else { throw CloudFailure.versionChanged }
    let entries = try arrivalRunEntries(authority: authority)
    return try authority.withMutation {
      guard enabled() else { throw CloudFailure.unavailable }
      return .init(entries: entries, coverage: [.init(category: .taskRun, items: entries.count, complete: true)])
    }
  }

  public func arrivalHistoryMerge(_ restoration: BackendArrivalHistory.Restoration,
    authority: BackendArrivalW5Browser.Authority, enabled: @Sendable () -> Bool = { true }) throws -> ArrivalPlacementReceipt {
    try arrivalCheck(); try persistence.writable()
    guard authority.lifetime === arrivalLifetime, let attachment = arrivalAttachment,
      let account = arrivalAccount else { throw CloudFailure.unavailable }
    let record = restoration.record
    let replacementAt = recordDeletes.serviceNow()
    guard record.value.raw["id"].string == record.id, record.value.raw["agent_id"].string != nil,
      record.value.raw["session_id"].string != nil || record.value.raw["conversation_id"].string != nil,
      record.value.raw["started_at"].number != nil else { throw CloudFailure.invalidRequest }
    // Restoration is constructed by BackendArrivalHistory only after filesVerified succeeds;
    // the exact original Entry retains those immutable receipts/references alongside the row.
    guard record.category == .taskRun, !restoration.running, !restoration.enqueue,
      try BackendArrivalHistory.record(restoration.entry) == record else { throw CloudFailure.unavailable }
    return try recordDeletes.arrivalWithState(lease: authority.keeperLease) { state, keeper in
      try attachment.withMutation {
        guard enabled(), arrivalEnabled?() == true, recordDeletes.arrivalAccountUnlocked() == account,
          try recordDeletes.arrivalHistorySuppressedUnlocked(restoration.entry.recordId) == false,
          try state.mark(at: restoration.entry.recordId) == nil else { throw CloudFailure.unavailable }
        let before = (runs, runOrder)
        let known = try state.arrivalOriginals().filter { $0.kind == BackendArrivalHistory.kind && $0.recordId == restoration.entry.recordId }
        var shouldPlace = true
        if let current = runs[record.id], !CloudBrainRecordAdapter.equal(current, restoration.readableValue.raw) {
          guard let original = try known.first(where: { try ArrivalBrowserHistoryRecords.inert(BackendArrivalHistory.record($0).value.raw) == current }) else {
            // A live/unversioned local change cannot be compared yet. Preserve it; the actual
            // archive's next capture supplies its original revision instead of guessing a stamp.
            throw CloudFailure.unavailable
          }
          shouldPlace = try BackendArrivalB9KeeperTransactions.preferred(restoration.entry, over: original, known: known)
          guard let replacementAt, replacementAt > 0 else { throw CloudFailure.unavailable }
          let loser = shouldPlace ? current : restoration.readableValue.raw
          _ = try keeper.keep(kind: "taskRun", itemKey: record.recordId, name: "Task run", place: nil,
            at: shouldPlace ? original.modifiedAt : restoration.entry.modifiedAt,
            device: shouldPlace ? original.originDeviceId : restoration.entry.originDeviceId,
            content: loser.encodedJSON(), now: replacementAt)
        }
        // Persist original signed value/revision before its inert local projection; crash replay
        // reuses this original and never starts a task or a session.
        try state.arrivalRemember(restoration.entry)
        guard shouldPlace else { return BackendArrivalB9KeeperTransactions.receipt(restoration.entry) }
        arrivalRunImages[record.id] = restoration.readableValue.raw
        runs[record.id] = restoration.readableValue.raw
        if !runOrder.contains(record.id) { runOrder.append(record.id) }
        var committed = false
        do {
          try flush(.runs, now: true)
          committed = true
          if persistence.ownership != .memory {
            guard try persistence.read(Self.runsFile) == runsFileValue() else { throw CloudFailure.checksumMismatch }
          }
        } catch { if !committed { (runs, runOrder) = before }; throw error }
        try recordDeletes.arrivalSaveUnlocked(BackendArrivalTaskLinks.runKey(account.subjectHash, restoration.entry.recordId),
          BackendArrivalTaskLinks.pointer(restoration.entry), restoring: false)
        return BackendArrivalB9KeeperTransactions.receipt(restoration.entry)
      }
    }
  }
  public func arrivalHistoryVerify(_ restoration: BackendArrivalHistory.Restoration,
    authority: BackendArrivalW5Browser.Authority, enabled: @Sendable () -> Bool = { true }) throws -> Bool {
    try arrivalCheck()
    guard authority.lifetime === arrivalLifetime, let attachment = arrivalAttachment,
      let account = arrivalAccount else { throw CloudFailure.unavailable }
    return try recordDeletes.arrivalWithState(lease: authority.keeperLease) { state, _ in
      try attachment.withMutation {
        guard enabled(), arrivalEnabled?() == true, recordDeletes.arrivalAccountUnlocked() == account,
          try recordDeletes.arrivalHistorySuppressedUnlocked(restoration.entry.recordId) == false,
          try state.mark(at: restoration.entry.recordId) == nil else { return false }
        let known = try state.arrivalOriginals().filter { $0.kind == BackendArrivalHistory.kind && $0.recordId == restoration.entry.recordId }
        guard restoration.record.category == .taskRun,
          known.contains(restoration.entry), let current = runs[restoration.record.id] else { return false }
        if current != restoration.readableValue.raw {
          guard let original = try known.first(where: { try ArrivalBrowserHistoryRecords.inert(BackendArrivalHistory.record($0).value.raw) == current }),
            try !BackendArrivalB9KeeperTransactions.preferred(restoration.entry, over: original, known: known) else { return false }
        }
        return try persistence.ownership == .memory || persistence.read(Self.runsFile) == runsFileValue()
      }
    }
  }
}

/// A cut is part of the real field revision's detail value, not a lookup in today's task list.
/// Old field revisions lack this witness and cannot establish a complete attachment/run set.
enum BackendTaskArrivalLinks {
  static let cutKey = "arrivalOriginalLinks"

  static func references(_ value: NativeRPCValue) throws -> [String] {
    guard let rows = value.elements else { throw CloudFailure.unavailable }
    let ids = try rows.map { row -> String in
      guard let id = row.string ?? row["recordId"].string ?? row["id"].string else { throw CloudFailure.unavailable }
      try CloudArrivalWire.stableId(id)
      return id
    }
    guard Set(ids).count == ids.count else { throw CloudFailure.invalidRequest }
    return ids
  }

  static func read(_ row: NativeRPCValue) throws -> BackendArrivalRecords.TaskLinks {
    let detail = row["detail"], cut = detail[cutKey]
    guard cut["v"].number == 1, cut["taskId"].string == row["id"].string,
      let comments = detail["comments"].elements else { throw CloudFailure.unavailable }
    let attachments = try references(detail["attachments"])
    guard attachments == (try references(cut["attachments"])) else { throw CloudFailure.checksumMismatch }
    let result = BackendArrivalRecords.TaskLinks(comments: CloudValue(.array(comments)), attachments: attachments,
      runHistory: try references(cut["runHistory"]))
    try BackendArrivalE2Tasks.validate(result)
    return result
  }

  static func original(_ operation: CloudOperation) throws -> BackendArrivalRecords.TaskLinks {
    guard operation.v == 1, operation.kind == .put, operation.domain == BackendCloudKindsTasks.domain,
      operation.source.sourceId == BackendCloudKindsTasks.sourceID,
      operation.source.recordId == operation.entityId,
      BackendCloudKindsTasks.kind.id(of: operation.entityId) != nil,
      operation.opId == operation.revision,
      CloudSyncBytes.hash(try CloudWire.canonical(operation.payload)) == operation.payloadHash else { throw CloudFailure.invalidRequest }
    let version = try CloudBrainMergeVersion(payload: operation.payload.raw)
    guard let fields = version.fields["detail"], let id = version.fields["id"]?.string,
      BackendCloudKindsTasks.kind.entity(id) == operation.entityId else { throw CloudFailure.unavailable }
    return try read(.object([.init("id", .string(id)), .init("detail", fields)]))
  }
}

extension BackendTaskStore {
  /// Called by the enabled account graph, using its retained store and both of its own lifetimes.
  /// Replays use the SAME original archive as the legacy adapter and all ordinary post-write captures.
  public func arrivalActivate(account: CloudBrainAgentsAccount, keyEpoch: Int,
    lifetime: CloudArrivalWriteLifetime, enabled: @escaping @Sendable () -> Bool) throws {
    try requireStarted()
    try persistence.writable()
    guard keyEpoch > 0 else { throw CloudFailure.invalidRequest }
    if persistence.ownership != .memory {
      let descriptor = Darwin.open(persistence.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw CloudFailure.unavailable }
      Darwin.close(descriptor)
    }
    if let previous = arrivalLifetime, !previous.isActive { cloudDetach() }
    try recordDeletes.arrivalWithState(lease: .init(account: lifetime, attachment: lifetime)) { state, _ in
      guard enabled(), recordDeletes.arrivalAccountUnlocked() == account else { throw CloudFailure.unavailable }
      if let current = arrivalLifetime {
        guard current === lifetime, arrivalAccount == account, arrivalKeyEpoch == keyEpoch else { throw CloudFailure.unsafeConfiguration }
        try arrivalAttachment?.check()
        return
      }
      try cloudAttach(account)
      arrivalAccount = account; arrivalLifetime = lifetime; arrivalAttachment = CloudArrivalWriteLifetime()
      arrivalEnabled = enabled; arrivalKeyEpoch = keyEpoch
      // This is a cache of the actual durable original map, never a replacement provenance store.
      for original in try state.arrivalOriginals() where original.kind == BackendArrivalHistory.kind && original.removed == nil {
        let record = try BackendArrivalHistory.record(original)
        let image = ArrivalBrowserHistoryRecords.inert(record.value.raw)
        if CloudBrainRecordAdapter.equal(runs[record.id], image) { arrivalRunImages[record.id] = image }
      }
    }
  }

  public func arrivalDeactivate(account: CloudBrainAgentsAccount, lifetime: CloudArrivalWriteLifetime) {
    guard arrivalAccount == account, arrivalLifetime === lifetime else { return }
    cloudDetach()
  }

  /// Retires only this delivery attachment; the still-running field adapter keeps its original reservation.
  public func arrivalRetireLinkDelivery(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
    guard arrivalLifetime === account, arrivalAttachment === attachment else { return }
    attachment.invalidate()
    arrivalAccount = nil; arrivalLifetime = nil; arrivalAttachment = nil; arrivalEnabled = nil; arrivalKeyEpoch = nil
    arrivalRunImages = [:]; cloudArchive?.detach()
  }

  func arrivalCheck() throws {
    try arrivalCheck(recordedAccount: recordDeletes.arrivalAccount())
  }
  func arrivalCheckHoldingLedger() throws {
    guard let recorded = recordDeletes.arrivalAccountUnlocked() else { throw CloudFailure.unavailable }
    try arrivalCheck(recordedAccount: recorded)
  }
  private func arrivalCheck(recordedAccount: CloudBrainAgentsAccount) throws {
    try BackendArrivalE2Tasks.additionalCheck?()
    try requireStarted()
    guard let account = arrivalAccount, let lifetime = arrivalLifetime, let attachment = arrivalAttachment,
      let enabled = arrivalEnabled, enabled(), cloudArchive?.ledger?.account == account,
      recordedAccount == account else { throw CloudFailure.unavailable }
    try lifetime.check(); try attachment.check(); try Task.checkCancellation()
    if persistence.ownership != .memory {
      let descriptor = Darwin.open(persistence.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw CloudFailure.unavailable }
      Darwin.close(descriptor)
      if !runOrder.isEmpty || cloudArchive?.ledger?.local.contains(where: { $0.key.hasPrefix("tasks:run:") && $0.value.image != nil }) == true,
        try persistence.read(Self.runsFile) == nil,
        try persistence.read("tasks.json")?["agentRuns"].elements == nil {
        // A formerly captured physical run file went missing. Keep the known Cloud originals;
        // neither an empty cut nor a receive callback may silently repair a hand removal.
        throw CloudFailure.unavailable
      }
    }
  }

  public func arrivalLinkCapture() async throws -> (@Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks) {
    try arrivalCheck()
    guard let account = arrivalAccount, let lifetime = arrivalLifetime, let attachment = arrivalAttachment,
      let enabled = arrivalEnabled else { throw CloudFailure.unavailable }
    let ledger = recordDeletes
    return { operation in
      try ledger.arrivalReadOriginal(operation, account: account, lifetime: lifetime, attachment: attachment, enabled: enabled)
      return try BackendTaskArrivalLinks.original(operation)
    }
  }

  /// Current readback deliberately reopens tasks.json. It never substitutes for original capture.
  public func arrivalReadLinks(taskId: String) async throws -> BackendArrivalRecords.TaskLinks {
    try arrivalCheck()
    let id = BackendCloudKindsTasks.kind.id(of: taskId) ?? taskId
    let rows: [NativeRPCValue]
    if persistence.ownership == .memory { rows = try cloudKindsTasks().map(\.row) }
    else {
      guard let file = try persistence.read("tasks.json"), file["v"].number == 1,
        let active = file["tasks"].elements else { throw CloudFailure.unavailable }
      // A Bin row is never reachable through this readback capability.
      rows = active
    }
    guard let row = rows.first(where: { $0["id"].string == id }), row["local"].bool == true,
      tasks[id]?.value == row else { throw CloudFailure.versionChanged }
    let result = try BackendTaskArrivalLinks.read(arrivalExportRow(row))
    try arrivalCheck()
    return result
  }

  /// Only active Arrival capture adds this original cut; off/legacy owners keep their old projection.
  func arrivalExportRow(_ row: NativeRPCValue) throws -> NativeRPCValue {
    guard arrivalAccount != nil else { return row }
    try arrivalCheck()
    guard row["local"].bool == true, let id = row["id"].string else { throw CloudFailure.invalidRequest }
    var detail = row["detail"].fields == nil ? NativeRPCValue.object([]) : row["detail"]
    if detail["comments"].isNullish { detail = detail.setting("comments", .array([])) }
    if detail["attachments"].isNullish { detail = detail.setting("attachments", .array([])) }
    let files = try BackendTaskArrivalLinks.references(detail["attachments"])
    let proofs = try (detail["attachments"].elements ?? []).map { file -> NativeRPCValue in
      guard let id = file["id"].string else { throw CloudFailure.invalidRequest }
      // Link-only attachments keep their logical identity; only owned uploaded/document bytes
      // have a private path. A failed/missing owned file refuses the entire original cut.
      guard file["kind"].string == "upload" || file["kind"].string == "document" else {
        return .object([.init("id", .string(id)), .init("linked", .bool(true))])
      }
      let proof = try arrivalAttachmentProof(file)
      return .object([.init("id", .string(id)), .init("bytes", .string(String(proof.bytes))), .init("sha256", .string(proof.hash))])
    }
    let history = try arrivalRunEntries().filter { try BackendArrivalHistory.record($0).value.raw["task_id"].string == id }
    let heldRuns = detail[BackendTaskArrivalLinks.cutKey]["runHistory"]
    let retainedRuns = heldRuns.isNullish ? [] : try BackendTaskArrivalLinks.references(heldRuns)
    let runIDs = Array(Set(history.map(\.recordId) + retainedRuns)).sorted()
    let cut = NativeRPCValue.object([.init("v", .number(1)), .init("taskId", .string(id)),
      .init("attachments", .array(files.map(NativeRPCValue.string))), .init("files", .array(proofs)),
      .init("runHistory", .array(runIDs.map(NativeRPCValue.string)))])
    return row.setting("detail", detail.setting(BackendTaskArrivalLinks.cutKey, cut))
  }

  private func arrivalRunEntries(authority: BackendArrivalW5Browser.Authority? = nil) throws -> [ArrivalEntry] {
    try arrivalCheck()
    guard let epoch = arrivalKeyEpoch, var archive = cloudArchive else { throw CloudFailure.unavailable }
    defer { cloudArchive = archive }
    let originals = try recordDeletes.arrivalOriginals().filter { $0.kind == BackendArrivalHistory.kind && $0.removed == nil }
    let imported = try Set(originals.compactMap { entry -> String? in
      let record = try BackendArrivalHistory.record(entry)
      guard record.category == .taskRun else { throw CloudFailure.invalidRequest }
      return CloudBrainRecordAdapter.equal(ArrivalBrowserHistoryRecords.inert(record.value.raw), runs[record.id]) ? record.id : nil
    })
    let records = try cloudDiskRecords().filter {
      let payload = try $0.persistedValue().raw
      return payload["kind"].string == "run" && !imported.contains(payload["id"].string ?? "")
    }
    let keys = Set(records.map(\.key))
    guard let lifetime = arrivalLifetime, let attachment = arrivalAttachment else { throw CloudFailure.unavailable }
    let captured = try lifetime.withMutation {
      try attachment.withMutation {
        try archive.capture(records, sourceID: "task-store", complete: true,
          scope: { keys.contains($0) }, shape: cloudShape([:]))
      }
    }
    guard captured.refused.isEmpty, captured.foreign == 0 else { throw CloudFailure.unavailable }
    var entries = originals
    for original in try archive.revisions() where original.kind == .put && original.payload.raw["kind"].string == "run" {
      guard let id = original.payload.raw["id"].string else { throw CloudFailure.unavailable }
      let value = original.payload.raw["record"]
      let files = value["files"].isNullish ? [] : try BackendTaskArrivalLinks.references(value["files"])
      let record = BackendArrivalHistory.Record(category: .taskRun, id: id, projectId: original.projectId,
        value: CloudValue(value), files: files)
      if try recordDeletes.arrivalHistoryRemoved(record.recordId) { continue }
      let entry = try BackendArrivalHistory.entry(record, revision: .init(id: original.revision, parents: original.parents,
        deviceId: original.originDevice, modifiedAt: original.createdAt, keyEpoch: epoch))
      if let held = entries.first(where: { $0.recordId == entry.recordId && $0.versionId == entry.versionId }) {
        guard try BackendArrivalHistory.record(held) == record,
          held.parents == entry.parents, held.originDeviceId == entry.originDeviceId,
          held.modifiedAt == entry.modifiedAt else { throw CloudFailure.versionChanged }
      } else { entries.append(entry) }
    }
    entries = try entries.filter { try !recordDeletes.arrivalHistoryRemoved($0.recordId) }
    let retained = try Set(entries.map { try BackendArrivalHistory.record($0).id })
    guard Set(runOrder).isSubset(of: retained) else { throw CloudFailure.unavailable }
    // Persist original references through the same keeper; no second history/version database.
    try recordDeletes.arrivalWithState(lease: authority?.keeperLease, externallyFenced: authority == nil) { state, _ in
      guard let lifetime = arrivalLifetime, let attachment = arrivalAttachment, let enabled = arrivalEnabled else { throw CloudFailure.unavailable }
      let remember = { [entries] in
        try attachment.withMutation {
          guard enabled() else { throw CloudFailure.unavailable }
          for entry in entries { try state.arrivalRemember(entry) }
        }
      }
      if authority != nil { try remember() }
      else { try lifetime.withMutation(remember) }
    }
    return entries.sorted { ($0.recordId, $0.versionId) < ($1.recordId, $1.versionId) }
  }
}

extension BackendTaskStore {
  /// The task actor is the row/file writer. The retained field adapter holds its own reservation
  /// across this call; ledger marks, expected graph, links and field bookkeeping commit together.
  func arrivalWriteFields(_ value: NativeRPCValue, expecting: NativeRPCValue?, operation: CloudOperation,
    links: BackendArrivalRecords.TaskLinks, heads: [String], lifetime: CloudArrivalWriteLifetime,
    bookkeeping: @escaping @Sendable () throws -> Void) throws {
    try arrivalCheck(); try persistence.writable()
    guard arrivalLifetime === lifetime, let attachment = arrivalAttachment, let epoch = arrivalKeyEpoch,
      let enabled = arrivalEnabled, let account = arrivalAccount,
      let id = BackendCloudKindsTasks.kind.id(of: operation.entityId), value["id"].string == id else { throw CloudFailure.unavailable }
    guard try BackendArrivalE2Tasks.equal(BackendTaskArrivalLinks.read(value), links) else { throw CloudFailure.checksumMismatch }
    let adapter = try recordDeletes.arrivalCurrentAdapter()
    let source = try BackendArrivalRecords.tasks(adapter: adapter, keyEpoch: epoch, links: { _ in links },
      place: { _, _ in throw CloudFailure.unavailable })
    let entry = try source.entry(operation)
    let inherited = BackendArrivalB9KeeperTransactions.lease
    if let inherited, inherited.account !== lifetime { throw CloudFailure.versionChanged }
    let lease = inherited ?? BackendArrivalW8Delete.Lease(account: lifetime, attachment: attachment)
    let restoring = BackendTaskArrivalRestoration.current
    try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      let mutation = { [self] in
        let originalRow = tasks[id] ?? trash[id]
        let restoringTrash = restoring != nil && trash[id]?.value["deletedGroup"].string == restoring?.group
        let replayingRestoration = try restoring != nil && heads == [operation.revision]
          && CloudBrainRecordAdapter.equal(tasks[id]?.value, value) && state.arrivalOriginals().contains(entry)
        guard enabled(), recordDeletes.arrivalAccountUnlocked() == account,
          originalRow?.value == expecting, (trash[id] == nil || restoringTrash),
          (restoring == nil || tasks[id] == nil || replayingRestoration),
          (try state.mark(at: operation.entityId) == nil || restoringTrash),
          try recordDeletes.arrivalHeadsUnlocked(operation.entityId) == heads.sorted(),
          let view = try recordDeletes.arrivalViewUnlocked(operation.entityId, table: BackendCloudKindsTasks.table), view.exists else { throw CloudFailure.versionChanged }
        try lease.require([entry])
        // Link readiness is checked independently at this actual write, including every run body.
        try arrivalVerifyRunLinks(links, state: state)
        try arrivalVerifyAttachmentLinks(value)
        if let current = originalRow, current.value != value {
          guard let service = recordDeletes.arrivalServiceTimeUnlocked(), service > 0 else { throw CloudFailure.unavailable }
          _ = try keeper.keep(kind: "task", itemKey: operation.entityId, name: current.value["title"].string ?? "Task", place: nil,
            at: BackendArrivalB9KeeperTransactions.timestamp(current.value["updatedAt"].number), device: "",
            content: current.value.encodedJSON(), now: service)
        }
        try state.arrivalRemember(entry)
        let before = (tasks, order, trash, trashOrder)
        if tasks[id] == nil { order.append(id) }
        trash[id] = nil; trashOrder.removeAll { $0 == id }
        tasks[id] = try BackendTaskRecord(value)
        var committed = false
        do {
          try flush(.tasks, now: true); committed = true
          if persistence.ownership != .memory {
            guard try persistence.read("tasks.json") == tasksFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
          }
          guard try BackendArrivalE2Tasks.equal(BackendTaskArrivalLinks.read(tasks[id]?.value ?? .null), links) else { throw ArrivalReceiveFailure.ownerVerification }
          try recordDeletes.arrivalSaveUnlocked("speaks:" + operation.entityId, .bool(true), restoring: false)
          try recordDeletes.arrivalClearSavedUnlocked(RecordsDeleteLedger.agedKey(operation.entityId))
          try bookkeeping()
        } catch { if !committed { (tasks, order, trash, trashOrder) = before }; throw error }
      }
      if inherited != nil { try attachment.withMutation(mutation) }
      else { try mutation() }
    }
  }

  private func arrivalVerifyRunLinks(_ links: BackendArrivalRecords.TaskLinks, state: CloudDeleteState) throws {
    let history = try state.arrivalOriginals().filter { $0.kind == BackendArrivalHistory.kind && $0.removed == nil }
    for id in links.runHistory {
      guard let entry = history.first(where: { $0.recordId == id }) else { throw CloudFailure.unavailable }
      let record = try BackendArrivalHistory.record(entry)
      guard record.category == .taskRun, CloudBrainRecordAdapter.equal(runs[record.id], ArrivalBrowserHistoryRecords.inert(record.value.raw)) else { throw CloudFailure.unavailable }
    }
  }
}

extension BackendTaskStore {
  func arrivalOpenAttachment(_ file: NativeRPCValue) throws -> Int32 {
    guard let relative = file["file"].string, !relative.hasPrefix("/"), !relative.contains("\0"),
      !relative.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
      throw ArrivalReceiveFailure.unsafePath
    }
    let components = relative.split(separator: "/").map(String.init)
    guard components.count == 2, UUID(uuidString: components[0]) != nil else { throw ArrivalReceiveFailure.unsafePath }
    let originalId: String
    if file["kind"].string == "document" {
      guard let document = file["documentId"].string else { throw ArrivalReceiveFailure.unsafePath }
      let identity = document.split(separator: "/").map(String.init)
      guard identity.count == 2, identity[0] == "local:" + components[0] else { throw ArrivalReceiveFailure.unsafePath }
      originalId = identity[1]
    } else { originalId = file["id"].string ?? "" }
    guard UUID(uuidString: originalId) != nil, components[1].hasPrefix(originalId + "-") else { throw ArrivalReceiveFailure.unsafePath }
    let root = persistence.directory
    return try BackendFilesystemAuthority.openStable(.init(root: root,
      path: root.appendingPathComponent(relative), relative: relative))
  }

  func arrivalAttachmentProof(_ file: NativeRPCValue) throws -> (bytes: Int64, hash: String) {
    let descriptor = try arrivalOpenAttachment(file)
    defer { Darwin.close(descriptor) }
    return try arrivalAttachmentProof(file, descriptor: descriptor)
  }

  func arrivalAttachmentProof(_ file: NativeRPCValue, descriptor: Int32) throws -> (bytes: Int64, hash: String) {
    guard lseek(descriptor, 0, SEEK_SET) >= 0 else { throw CloudFailure.unavailable }
    var before = stat()
    guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else { throw CloudFailure.unavailable }
    var digest = SHA256(), buffer = [UInt8](repeating: 0, count: 64 * 1024), count: Int64 = 0
    while true {
      try Task.checkCancellation()
      let n = Darwin.read(descriptor, &buffer, buffer.count)
      if n == 0 { break }
      if n < 0 { if errno == EINTR { continue }; throw CloudFailure.unavailable }
      let (next, overflow) = count.addingReportingOverflow(Int64(n))
      guard !overflow else { throw CloudFailure.invalidRequest }
      count = next; digest.update(data: Data(buffer.prefix(n)))
    }
    var after = stat()
    guard fstat(descriptor, &after) == 0, count == before.st_size, after.st_size == before.st_size,
      after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
      file["sizeBytes"].number == nil || Int64(exactly: file["sizeBytes"].number ?? -1) == count else { throw CloudFailure.versionChanged }
    return (count, digest.finalize().map { String(format: "%02x", $0) }.joined())
  }

  private func arrivalVerifyAttachmentLinks(_ value: NativeRPCValue) throws {
    let detail = value["detail"]
    guard let files = detail["attachments"].elements,
      let proofs = detail[BackendTaskArrivalLinks.cutKey]["files"].elements,
      proofs.count == files.count, Set(proofs.compactMap { $0["id"].string }).count == proofs.count else { throw CloudFailure.unavailable }
    for file in files {
      guard let proof = proofs.first(where: { $0["id"].string == file["id"].string }) else { throw CloudFailure.unavailable }
      if file["kind"].string == "upload" || file["kind"].string == "document" {
        let actual = try arrivalAttachmentProof(file)
        guard proof["sha256"].string == actual.hash, proof["bytes"].string == String(actual.bytes) else { throw CloudFailure.checksumMismatch }
      } else { guard proof["linked"].bool == true else { throw CloudFailure.unavailable } }
    }
  }

  /// Bounded reads for G38/G05 over a witnessed immutable original. The file owner supplies
  /// its real relative file name; this method never derives an identity from that path.
  public func arrivalReadAttachment(operation: CloudOperation, attachmentId: String,
    offset: Int64, maximumBytes: Int) async throws -> Data {
    let capture = try await arrivalLinkCapture()
    let links = try capture(operation)
    guard links.attachments.contains(attachmentId), offset >= 0, maximumBytes > 0 else { throw CloudFailure.invalidRequest }
    let detail = try CloudBrainMergeVersion(payload: operation.payload.raw).fields["detail"] ?? .null
    let row = NativeRPCValue.object([.init("id", .string(BackendCloudKindsTasks.kind.id(of: operation.entityId) ?? "")), .init("detail", detail)])
    try arrivalVerifyAttachmentLinks(row)
    guard let file = detail["attachments"].elements?.first(where: { $0["id"].string == attachmentId }) else { throw CloudFailure.unavailable }
    let descriptor = try arrivalOpenAttachment(file)
    defer { Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, offset <= info.st_size else { throw CloudFailure.invalidRequest }
    guard let proof = detail[BackendTaskArrivalLinks.cutKey]["files"].elements?.first(where: { $0["id"].string == attachmentId }) else { throw CloudFailure.unavailable }
    let before = try arrivalAttachmentProof(file, descriptor: descriptor)
    guard proof["sha256"].string == before.hash, proof["bytes"].string == String(before.bytes) else { throw CloudFailure.checksumMismatch }
    let length = Int(min(Int64(min(maximumBytes, CloudArrivalBundle.readBufferBytes)), info.st_size - offset))
    var bytes = Data(count: length), received = 0
    while received < length {
      try Task.checkCancellation()
      let count = bytes.withUnsafeMutableBytes { raw -> Int in
        guard let address = raw.baseAddress else { return -1 }
        return Darwin.pread(descriptor, address.advanced(by: received), length - received, off_t(offset + Int64(received)))
      }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw CloudFailure.unavailable }
      received += count
    }
    let after = try arrivalAttachmentProof(file, descriptor: descriptor)
    guard after == before else { throw CloudFailure.checksumMismatch }
    try arrivalCheck()
    return bytes
  }
}

extension BackendTaskStore {
  /// G42 calls only after draining its real session/Hoot/goals effects while holding its
  /// engine reservation. This actor owns the last row comparison, pending bytes and file commit.
  public func arrivalCommitTaskRemoval(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease, comparing: BackendTaskRecord) throws {
    guard entry.kind == "tasks", entry.removed == nil,
      BackendCloudKindsTasks.kind.id(of: entry.recordId) == comparing.id,
      BackendArrivalTaskRemovalAuthority.current != nil || (comparing.sessionID == nil && comparing.value["hootTurnOpen"].bool != true
        && !["running", "queued", "setup"].contains(comparing.process)) else { throw ArrivalReceiveFailure.ownerBusy }
    let supplied = BackendArrivalB9KeeperTransactions.expected
    let expected = supplied.isEmpty ? [entry] : supplied.filter { $0.recordId == entry.recordId }
    try arrivalDeleteTasks(actor: actor, expected: expected, comparing: [comparing], lease: lease, engineCommit: true)
  }

  /// Receive-side counterpart; verified generation/acceptance is kept before actual row removal.
  public func arrivalCommitVerifiedTaskRemoval(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    generation: ArrivalCounter, committedAt: Int64, lease: BackendArrivalW8Delete.Lease,
    comparing: BackendTaskRecord?) throws {
    guard entry.kind == "tasks", let id = BackendCloudKindsTasks.kind.id(of: entry.recordId), tasks[id] == comparing,
      BackendArrivalTaskRemovalAuthority.current != nil || (comparing?.sessionID == nil && comparing?.value["hootTurnOpen"].bool != true
        && !["running", "queued", "setup"].contains(comparing?.process ?? "stopped")) else { throw ArrivalReceiveFailure.ownerBusy }
    let intent = try BackendArrivalW8Delete.intent(entry)
    guard intent.scope == .everywhere, intent == actor.intent(place: intent.place, scope: .everywhere) else { throw CloudFailure.invalidRequest }
    let context = try arrivalVerifiedRemovalContext(entry, lease: lease)
    guard context.generation == generation, context.committedAt == committedAt else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let expected = try recordDeletes.arrivalOriginals().filter { $0.recordId == entry.recordId && entry.parents.contains($0.versionId) }
    try arrivalReceiveRemoval(entry, intent: intent, generation: generation, committedAt: committedAt,
      expected: expected, lease: lease, engineCommit: true)
  }
}

extension BackendTaskStore {
  /// The common W8 caller supplies authenticated retained originals and a freshly read catalog.
  /// Only its person-only restoration route installs this context; ordinary links/tools cannot.
  public func arrivalRestore(_ entry: ArrivalEntry,
    lease: BackendArrivalW8Delete.Lease) async throws -> ArrivalEntry {
    try arrivalCheck(); try persistence.writable()
    guard let context = BackendTaskArrivalRestoration.current, context.originals.contains(entry), entry.removed == nil,
      entry.kind == "tasks", let id = BackendCloudKindsTasks.kind.id(of: entry.recordId),
      let epoch = arrivalKeyEpoch, let account = arrivalAccount, let enabled = arrivalEnabled,
      lease.account === arrivalLifetime else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let current = context.latest.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(entry) }
    guard !current.isEmpty, current.allSatisfy({ $0.removed?.group == context.group }) else { throw CloudFailure.versionChanged }
    for removed in current {
      guard try BackendArrivalW8Delete.intent(removed).scope == .everywhere else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
    }
    let operation = try BackendArrivalB9KeeperTransactions.operation(entry)
    let links = try BackendTaskArrivalLinks.original(operation)
    let adapter = try recordDeletes.arrivalCurrentAdapter()
    let source = try BackendArrivalRecords.tasks(adapter: adapter, keyEpoch: entry.keyEpoch, links: { _ in links },
      place: { _, _ in throw CloudFailure.unavailable })
    guard try source.entry(operation) == entry else { throw CloudFailure.checksumMismatch }
    let version = try CloudBrainMergeVersion(payload: operation.payload.raw)
    var fields = NativeRPCValue.object(version.fields.map { .init($0.key, $0.value) })
    for (name, collection) in version.collections {
      fields = fields.setting(name, .array(collection.keys.sorted().compactMap { collection[$0]?.value }))
    }
    fields = RecordsDeleteLedger.clearing(fields).setting("place", .string("tasks"))
    let restored = BackendCloudKindsTasks.compose(fields, existing: nil, projects: [], open: true).row
    // Capture the actual local deletion through the adapter's own reservation before proposing
    // its inverse. The draft therefore follows the real field heads, including this removal.
    let restoreKey = "arrival-restore:" + account.subjectHash + ":" + entry.recordId + ":" + context.group
    let hasDraft = try recordDeletes.arrivalWithState(lease: lease) { _, _ in
      try recordDeletes.arrivalSavedUnlocked(restoreKey) != nil
    }
    if !hasDraft { _ = try await adapter.captureLocal() }
    try arrivalRequireActive(lease: lease)
    let proposal: ArrivalEntry = try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      try lease.require([entry] + current)
      guard enabled(), recordDeletes.arrivalAccountUnlocked() == account else { throw CloudFailure.versionChanged }
      if let saved = try recordDeletes.arrivalSavedUnlocked(restoreKey) {
        guard saved["original"].string == entry.versionId, CloudBrainRecordAdapter.equal(saved["row"], restored) else { throw CloudFailure.versionChanged }
        let authored = try CloudArrivalWire.decode(ArrivalEntry.self, from: saved["entry"].encodedJSON())
        guard authored.recordId == entry.recordId, authored.removed == nil,
          authored.keyEpoch == epoch else { throw CloudFailure.versionChanged }
        return authored
      }
      guard tasks[id] == nil else { throw CloudFailure.versionChanged }
      if let local = trash[id] {
        guard local.isLocal, local.value["deletedGroup"].string == context.group else { throw CloudFailure.versionChanged }
        try keeper.arrivalRetain(action: "restore:" + context.group, itemKey: entry.recordId, kind: "task", content: local.value.encodedJSON())
      }
      try state.arrivalRemember(entry)
      try arrivalVerifyRunLinks(links, state: state); try arrivalVerifyAttachmentLinks(restored)
      try keeper.arrivalRetain(action: "restore-original:" + context.group, itemKey: entry.recordId, kind: "task",
        content: CloudArrivalWire.encode(entry))
      let operation = try recordDeletes.arrivalDraftTaskUnlocked(entity: entry.recordId, value: fields,
        originalVersions: Set(context.originals.filter { $0.recordId == entry.recordId }.map(\.versionId)), group: context.group)
      let source = try BackendArrivalRecords.tasks(adapter: adapter, keyEpoch: epoch, links: { _ in links },
        place: { _, _ in throw CloudFailure.unavailable })
      let authored = try source.entry(operation)
      let body = try JSONDecoder().decode(CloudValue.self, from: CloudArrivalWire.encode(authored))
      // The actual owner intent retains the whole draft before the adapter receives it. Lost
      // replies reuse this exact UUID/body; no second source revision database is introduced.
      try recordDeletes.arrivalSaveUnlocked(restoreKey, .object([.init("original", .string(entry.versionId)),
        .init("entry", body.raw), .init("row", restored)]), restoring: true)
      return authored
    }
    let proposalOperation = try BackendArrivalB9KeeperTransactions.operation(proposal)
    let prepared = try await adapter.validateIncoming([proposalOperation], files: [])
    let writer = try recordDeletes.arrivalCurrentTaskOwner()
    try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) {
      _ = try await writer.arrivalApply(prepared,
        origin: .init(deviceId: account.deviceID, sequence: .zero), links: links, lifetime: lease.account)
    }
    try arrivalRequireActive(lease: lease)
    return try recordDeletes.arrivalWithState(lease: lease) { state, _ in
      try lease.require([entry] + current)
      guard enabled(), let local = tasks[id], local.sessionID == nil, local.value["stopped"].bool == true,
        local.value["hootTurnOpen"].bool != true, trash[id] == nil,
        try recordDeletes.arrivalHeadsUnlocked(entry.recordId) == [proposal.versionId],
        try recordDeletes.arrivalTaskShownUnlocked(entry.recordId, row: local.value),
        try state.arrivalOriginals().contains(proposal) else { throw CloudFailure.versionChanged }
      try arrivalVerifyAttachmentLinks(local.value); try arrivalVerifyRunLinks(links, state: state)
      try state.clearIntent(at: entry.recordId); try state.clearMark(at: entry.recordId)
      return proposal
    }
  }

  public func arrivalVerifiedRemovalContext(_ entry: ArrivalEntry,
    lease: BackendArrivalW8Delete.Lease) throws -> (generation: ArrivalCounter, committedAt: Int64) {
    try recordDeletes.arrivalWithState(lease: lease) { _, _ in
      try lease.require([entry])
      return try recordDeletes.arrivalReceiveContextUnlocked(entry)
    }
  }
}

extension BackendTaskStore {
  func arrivalHistoryDelete(_ entries: [ArrivalEntry], actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalCheck(); try persistence.writable()
    guard !entries.isEmpty, let account = arrivalAccount, lease.account === arrivalLifetime else { throw CloudFailure.unavailable }
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: actor.intent(place: "", scope: .everywhere))
    try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      try lease.require(entries)
      guard arrivalEnabled?() == true, recordDeletes.arrivalAccountUnlocked() == account else { throw CloudFailure.versionChanged }
      let selected = try arrivalSelectHistoryHeads(entries, known: state.arrivalOriginals())
      for entry in selected {
        let record = try BackendArrivalHistory.record(entry)
        guard CloudBrainRecordAdapter.equal(runs[record.id], record.value.raw) || CloudBrainRecordAdapter.equal(runs[record.id], ArrivalBrowserHistoryRecords.inert(record.value.raw)) else { throw CloudFailure.versionChanged }
      }
      for entry in entries {
        let record = try BackendArrivalHistory.record(entry)
        guard record.category == .taskRun,
          try state.mark(at: entry.recordId) == nil,
          try state.arrivalOriginals().contains(entry) else { throw CloudFailure.versionChanged }
        try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: entry.recordId,
          kind: "taskRun", content: CloudArrivalWire.encode(entry))
      }
      try state.arrivalPrepare(pending, expected: entries, actor: actor)
      let before = (runs, runOrder)
      for entry in entries {
        let record = try BackendArrivalHistory.record(entry)
        runs[record.id] = nil; runOrder.removeAll { $0 == record.id }
        let body = try JSONDecoder().decode(CloudValue.self, from: CloudArrivalWire.encode(entry))
        try recordDeletes.arrivalSaveUnlocked("arrival-history-removed:" + account.subjectHash + ":" + entry.recordId,
          body.raw, restoring: false)
      }
      var committed = false
      do {
        try flush(.runs, now: true); committed = true
        if persistence.ownership != .memory {
          guard try persistence.read(Self.runsFile) == runsFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
        }
        try state.arrivalApplied(pending)
      } catch { if !committed { (runs, runOrder) = before }; throw error }
    }
  }

  /// Called only from W8's verified-publication route, with the exact retained context on disk.
  func arrivalHistoryReceiveRemoval(_ entry: ArrivalEntry, intent: CloudDeleteIntent,
    generation: ArrivalCounter, committedAt: Int64, lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalCheck(); try persistence.writable()
    guard entry.kind == BackendArrivalHistory.kind, intent.scope == .everywhere,
      try BackendArrivalW8Delete.intent(entry) == intent, let account = arrivalAccount,
      lease.account === arrivalLifetime else { throw CloudFailure.invalidRequest }
    try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      try lease.require([entry])
      let context = try recordDeletes.arrivalReceiveContextUnlocked(entry)
      guard context.0 == generation, context.1 == committedAt else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      guard arrivalEnabled?() == true, recordDeletes.arrivalAccountUnlocked() == account else { throw CloudFailure.unavailable }
      let allOriginals = try state.arrivalOriginals().filter { $0.recordId == entry.recordId }
      let originals = try state.arrivalOriginals().filter { $0.recordId == entry.recordId && entry.parents.contains($0.versionId) }
      guard !originals.isEmpty else { throw CloudFailure.unavailable }
      let hasCurrent = try originals.contains { runs[try BackendArrivalHistory.record($0).id] != nil }
      if hasCurrent { try arrivalValidateHistoryHeads(expected: originals, known: allOriginals) }
      var ids = Set<String>()
      for original in originals {
        let record = try BackendArrivalHistory.record(original)
        guard record.category == .taskRun else { throw CloudFailure.unavailable }
        if let current = runs[record.id] {
          guard CloudBrainRecordAdapter.equal(current, record.value.raw) || CloudBrainRecordAdapter.equal(current, ArrivalBrowserHistoryRecords.inert(record.value.raw)) else { throw CloudFailure.versionChanged }
        }
        ids.insert(record.id)
        try keeper.arrivalRetain(action: intent.group, itemKey: entry.recordId, kind: "taskRun", content: CloudArrivalWire.encode(original))
      }
      // Exact signed entry, generation and service committedAt precede the first destructive write.
      try state.arrivalReceived(entry, generation: generation, committedAt: committedAt)
      let before = (runs, runOrder)
      for id in ids { runs[id] = nil }
      runOrder.removeAll { ids.contains($0) }
      let body = try JSONDecoder().decode(CloudValue.self, from: CloudArrivalWire.encode(entry))
      try recordDeletes.arrivalSaveUnlocked("arrival-history-removed:" + account.subjectHash + ":" + entry.recordId, body.raw, restoring: false)
      var committed = false
      do {
        try flush(.runs, now: true); committed = true
        if persistence.ownership != .memory {
          guard try persistence.read(Self.runsFile) == runsFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
        }
        try keeper.arrivalAcceptVerified(action: intent.group, generation: generation, committedAt: committedAt)
        // Keep the original references for exact replay; the active inventory excludes the
        // durable suppression marker, while raw material remains in its ordinary keeper.
      } catch { if !committed { (runs, runOrder) = before }; throw error }
    }
  }
}

extension BackendTaskStore {
  func arrivalHistoryReplay(_ pending: BackendArrivalW8Delete.PendingPublication, expected: [ArrivalEntry],
    actor: CloudDeleteActor, lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalRequireActive(lease: lease)
    try recordDeletes.arrivalWithState(lease: lease) { state, _ in
      try lease.require(expected)
      guard arrivalEnabled?() == true else { throw CloudFailure.unavailable }
      let selected = try arrivalSelectHistoryHeads(expected, known: state.arrivalOriginals())
      guard expected.allSatisfy({ $0.kind == BackendArrivalHistory.kind }) else { throw CloudFailure.invalidRequest }
      for entry in selected {
        let row = try BackendArrivalHistory.record(entry)
        if let current = runs[row.id], current != row.value.raw && current != ArrivalBrowserHistoryRecords.inert(row.value.raw) {
          throw CloudFailure.versionChanged
        }
      }
      let before = (runs, runOrder)
      for entry in expected {
        let row = try BackendArrivalHistory.record(entry)
        runs[row.id] = nil; runOrder.removeAll { $0 == row.id }
      }
      var committed = false
      do {
        try flush(.runs, now: true); committed = true
        if persistence.ownership != .memory {
          guard try persistence.read(Self.runsFile) == runsFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
        }
        try state.arrivalApplied(pending)
      } catch { if !committed { (runs, runOrder) = before }; throw error }
    }
  }

  public func arrivalHistoryEvidence(keyEpoch: Int, authority: BackendArrivalW5Browser.Authority,
    enabled: @Sendable () -> Bool = { true }) throws -> [BackendArrivalDelegatedEvidence.Fact] {
    let inventory = try arrivalHistoryInventory(keyEpoch: keyEpoch, authority: authority, enabled: enabled)
    let partitions = Dictionary(grouping: inventory.entries, by: { $0.projectId ?? "" })
    let keys = partitions.isEmpty ? [""] : partitions.keys.sorted()
    let facts: [BackendArrivalDelegatedEvidence.Fact] = try keys.map { key in
      let entries = partitions[key] ?? []
      let bytes = try entries.reduce(Int64(0)) { count, entry in
        let (next, overflow) = count.addingReportingOverflow(entry.rawBytes.value)
        guard !overflow else { throw CloudFailure.invalidRequest }
        return next
      }
      var digest = SHA256()
      digest.update(data: Data("task-run-archive-1\n".utf8))
      for entry in entries {
        let body = try CloudArrivalWire.encode(entry)
        var length = UInt64(body.count).bigEndian
        withUnsafeBytes(of: &length) { digest.update(data: Data($0)) }
        digest.update(data: body)
      }
      return .init(sourceId: "task-run-archive", kind: BackendArrivalHistory.kind,
        projectId: key.isEmpty ? nil : key,
        coverage: .complete(items: Int64(entries.count), bytes: bytes,
          root: digest.finalize().map { String(format: "%02x", $0) }.joined()))
    }
    try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: ["task-run-archive"])
    return facts
  }

  /// No forwarding Task is created: the existing archive terminates its own subscriptions on
  /// exact account detach, and each pull checks both captured lifetimes before and after waiting.
  public func arrivalHistoryChanges() throws -> AsyncThrowingStream<String, Error> {
    try arrivalCheck()
    guard let lifetime = arrivalLifetime, let attachment = arrivalAttachment else { throw CloudFailure.unavailable }
    let reader = BackendTaskArrivalHistoryChanges(stream: cloudTaskNotices(), lifetime: lifetime, attachment: attachment)
    return AsyncThrowingStream(unfolding: { try await reader.next() })
  }
}

private actor BackendTaskArrivalHistoryChanges {
  private var iterator: AsyncStream<Void>.Iterator
  private let lifetime: CloudArrivalWriteLifetime
  private let attachment: CloudArrivalWriteLifetime
  init(stream: AsyncStream<Void>, lifetime: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
    iterator = stream.makeAsyncIterator(); self.lifetime = lifetime; self.attachment = attachment
  }
  func next() async throws -> String? {
    try lifetime.check(); try attachment.check()
    var pull = iterator
    let event = await pull.next(isolation: self)
    iterator = pull
    try lifetime.check(); try attachment.check()
    return event == nil ? nil : BackendArrivalHistory.kind
  }
}

extension BackendTaskStore {
  /// Compatibility calls with an Arrival cut still acquire this store's attachment fence. A
  /// captured cut from a retired graph cannot fall back to the account-only legacy write.
  func arrivalWriteLegacyFields(_ value: NativeRPCValue, trash toTrash: Bool, expecting: NativeRPCValue?,
    lifetime: CloudArrivalWriteLifetime, bookkeeping: @escaping @Sendable () throws -> Void) throws {
    try arrivalCheck()
    guard lifetime === arrivalLifetime, let attachment = arrivalAttachment,
      let id = value["id"].string, let enabled = arrivalEnabled else { throw CloudFailure.unavailable }
    let lease = BackendArrivalW8Delete.Lease(account: lifetime, attachment: attachment)
    try recordDeletes.arrivalWithState(lease: lease) { state, _ in
      guard enabled(), (tasks[id] ?? trash[id])?.value == expecting,
        try state.mark(at: BackendCloudKindsTasks.kind.entity(id)) == nil else { throw CloudFailure.versionChanged }
      try arrivalVerifyAttachmentLinks(value)
      try arrivalVerifyRunLinks(BackendTaskArrivalLinks.read(value), state: state)
      try cloudKindsWrite(value, trash: toTrash)
      if persistence.ownership != .memory {
        guard try persistence.read("tasks.json") == tasksFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
      }
      let entity = BackendCloudKindsTasks.kind.entity(id)
      try recordDeletes.arrivalSaveUnlocked("speaks:" + entity, .bool(true), restoring: false)
      if !toTrash { try recordDeletes.arrivalClearSavedUnlocked(RecordsDeleteLedger.agedKey(entity)) }
      try bookkeeping()
    }
  }
}

extension BackendTaskStore {
  func arrivalRequireActive(lease: BackendArrivalW8Delete.Lease) throws {
    try arrivalCheck()
    guard lease.account === arrivalLifetime else { throw CloudFailure.versionChanged }
    try lease.check()
  }
}

extension BackendTaskStore {
  func arrivalVerifyOriginalLinks(_ operation: CloudOperation, links: BackendArrivalRecords.TaskLinks) async throws -> Bool {
    let capture = try await arrivalLinkCapture()
    let actual = try await arrivalReadLinks(taskId: operation.entityId)
    guard try BackendArrivalE2Tasks.equal(capture(operation), links),
      try BackendArrivalE2Tasks.equal(actual, links) else { return false }
    let fields = try CloudBrainMergeVersion(payload: operation.payload.raw).fields
    let original = NativeRPCValue.object(fields.map { .init($0.key, $0.value) })
    // Compare reopened bytes against the ORIGINAL proof, rather than a hash of today's row.
    try arrivalVerifyAttachmentLinks(original)
    return true
  }
}

extension BackendTaskStore {
  func arrivalRestoreHistory(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) throws -> ArrivalEntry {
    try arrivalRequireActive(lease: lease); try persistence.writable()
    guard let context = BackendTaskArrivalRestoration.current, context.originals.contains(entry),
      entry.removed == nil, let account = arrivalAccount, let epoch = arrivalKeyEpoch,
      let attachment = arrivalAttachment else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let record = try BackendArrivalHistory.record(entry)
    guard record.category == .taskRun, record.files.isEmpty else { throw CloudFailure.unavailable }
    let current = context.latest.filter { BackendArrivalW8Delete.identity($0) == BackendArrivalW8Delete.identity(entry) }
    guard !current.isEmpty, current.allSatisfy({ $0.removed?.group == context.group }) else { throw CloudFailure.versionChanged }
    for tombstone in current {
      guard try BackendArrivalW8Delete.intent(tombstone).scope == .everywhere else { throw CloudFailure.invalidRequest }
    }
    let key = "arrival-history-restore:" + account.subjectHash + ":" + entry.recordId + ":" + context.group
    return try recordDeletes.arrivalWithState(lease: lease) { state, keeper in
      try attachment.withMutation {
        try lease.require([entry] + current)
        guard arrivalEnabled?() == true, recordDeletes.arrivalAccountUnlocked() == account else { throw CloudFailure.unavailable }
        let authored: ArrivalEntry
        if let saved = try recordDeletes.arrivalSavedUnlocked(key) {
          authored = try CloudArrivalWire.decode(ArrivalEntry.self, from: saved.encodedJSON())
          guard try BackendArrivalHistory.record(authored) == record,
            runs[record.id] == nil || CloudBrainRecordAdapter.equal(runs[record.id], ArrivalBrowserHistoryRecords.inert(record.value.raw)) else { throw CloudFailure.versionChanged }
        } else {
          guard runs[record.id] == nil, let now = recordDeletes.arrivalServiceTimeUnlocked(), now > 0,
            let parentTime = current.map(\.modifiedAt).max(), parentTime < Int64.max else { throw CloudFailure.versionChanged }
          try keeper.arrivalRetain(action: "restore-history:" + context.group, itemKey: entry.recordId,
            kind: "taskRun", content: CloudArrivalWire.encode(entry))
          authored = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(),
            parents: Array(Set(current.map(\.versionId) + [entry.versionId])).sorted(), deviceId: account.deviceID,
            modifiedAt: max(now, parentTime + 1), keyEpoch: epoch))
          let body = try JSONDecoder().decode(CloudValue.self, from: CloudArrivalWire.encode(authored))
          try recordDeletes.arrivalSaveUnlocked(key, body.raw, restoring: true)
        }
        try state.arrivalRemember(authored)
        let before = (runs, runOrder)
        arrivalRunImages[record.id] = ArrivalBrowserHistoryRecords.inert(record.value.raw)
        runs[record.id] = ArrivalBrowserHistoryRecords.inert(record.value.raw)
        if !runOrder.contains(record.id) { runOrder.append(record.id) }
        var committed = false
        do {
          try flush(.runs, now: true); committed = true
          if persistence.ownership != .memory {
            guard try persistence.read(Self.runsFile) == runsFileValue() else { throw ArrivalReceiveFailure.ownerVerification }
          }
          try recordDeletes.arrivalClearSavedUnlocked("arrival-history-removed:" + account.subjectHash + ":" + entry.recordId)
          try state.clearIntent(at: entry.recordId); try state.clearMark(at: entry.recordId)
        } catch { if !committed { (runs, runOrder) = before }; throw error }
        return authored
      }
    }
  }
}

extension BackendTaskStore {
  private func arrivalValidateHistoryHeads(expected: [ArrivalEntry], known: [ArrivalEntry]) throws {
    for original in expected {
      for other in known where other.kind == BackendArrivalHistory.kind && other.recordId == original.recordId && other.versionId != original.versionId {
        if expected.contains(other) { continue }
        if try BackendArrivalB9KeeperTransactions.preferred(other, over: original, known: known) { throw CloudFailure.versionChanged }
      }
    }
  }
}

extension BackendTaskStore {
  private func arrivalSelectHistoryHeads(_ expected: [ArrivalEntry], known: [ArrivalEntry]) throws -> [ArrivalEntry] {
    try arrivalValidateHistoryHeads(expected: expected, known: known)
    return try Dictionary(grouping: expected, by: BackendArrivalW8Delete.identity).values.map { entries in
      guard var selected = entries.first else { throw CloudFailure.invalidRequest }
      for other in entries.dropFirst() {
        if try BackendArrivalB9KeeperTransactions.preferred(other, over: selected, known: known) { selected = other }
      }
      return selected
    }
  }
}
