import Foundation
import TerminalDeckNativeCore

public protocol BackendTaskExecuting: Sendable {
    func accept(_ id: String) async throws
    func reassign(_ id: String, assignee: NativeRPCValue) async throws
    func reply(_ id: String, text: String) async throws
    func cancel(_ id: String, reason: String) async throws
}

/// Arrival uses the actual task engine, including its execution effects, before the record writer.
public protocol BackendArrivalTaskEffects: Sendable {
  func arrivalRemove(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease) async throws
}

/// A capability acquired by the engine for one expected original. The ledger remains the
/// record owner's existing ledger. No blocking lock is retained while an effect suspends.
public final class BackendArrivalTaskRemovalAuthority: @unchecked Sendable {
  public let entry: ArrivalEntry
  public let expected: BackendTaskRecord
  public let actor: CloudDeleteActor
  public let lease: BackendArrivalW8Delete.Lease
  public let state: TaskRemovalState
  let originals: [ArrivalEntry]
  let received: (ArrivalCounter, Int64)?
  private let ledger: RecordsDeleteLedger
  private let active = CloudArrivalWriteLifetime()
  private let lock = NSLock()
  private var completed = false
  private let publicationValidation: (@Sendable () throws -> Void)?
  @TaskLocal public static var current: BackendArrivalTaskRemovalAuthority?

  init(entry: ArrivalEntry, expected: BackendTaskRecord, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease, originals: [ArrivalEntry], ledger: RecordsDeleteLedger,
    validatePublication: BackendArrivalTaskRuntimeAccess.PublicationValidation? = nil) throws {
    try entry.validate()
    guard entry.kind == "tasks", BackendCloudKindsTasks.kind.id(of: entry.recordId) == expected.id,
      !originals.isEmpty, originals.allSatisfy({ $0.kind == "tasks" && $0.recordId == entry.recordId && $0.removed == nil }) else {
      throw BackendArrivalW8Delete.Failure.invalidAuthority
    }
    let intent = actor.intent(place: entry.recordId, scope: .everywhere)
    if entry.removed != nil {
      guard try BackendArrivalW8Delete.intent(entry) == intent,
        Set(originals.map(\.versionId)) == Set(entry.parents) else { throw CloudFailure.versionChanged }
      guard let index = BackendArrivalB9KeeperTransactions.acceptedIndex,
        let publication = index.publication, index.scanComplete, index.entries.contains(entry),
        let committedAt = publication.committedAt else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      guard let validatePublication else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      try lease.withMutation { try validatePublication(index) }
      publicationValidation = { try validatePublication(index) }
      _ = try BackendArrivalW8Delete.retentionEnd(committedAt)
      received = (index.generation, committedAt)
    } else {
      guard originals == [entry] else { throw CloudFailure.versionChanged }
      received = nil
      publicationValidation = nil
    }
    _ = try BackendArrivalB9KeeperTransactions.pending(entries: originals, intent: intent)
    self.entry = entry; self.expected = expected; self.actor = actor; self.lease = lease
    self.originals = originals; self.ledger = ledger
    state = try TaskRemovalState(record: expected.value)
  }

  /// Each transitive owner calls this INSIDE its final synchronous change after acquiring
  /// its own exclusion. It must not call back into the record ledger while this is held.
  public func withMutation<T>(_ operation: () throws -> T) throws -> T {
    try ledger.arrivalWithState(lease: lease, expected: originals, table: BackendCloudKindsTasks.table) { state, _ in
      try publicationValidation?()
      let retained = try state.arrivalOriginals()
      guard originals.allSatisfy(retained.contains) else { throw CloudFailure.versionChanged }
      return try active.withMutation(operation)
    }
  }
  public func check() throws { try withMutation {} }

  /// Called under the task store's existing final ledger/lifetime transaction. TaskLocal
  /// presence alone is insufficient: the exact engine-acquired capability must be live,
  /// drained and bound to the complete expected row, including goal and session links.
  public func requireFinalRecord(_ record: BackendTaskRecord) throws {
    try active.withMutation {
      try lease.require(originals)
      guard lock.withLock({ completed }), record == expected else { throw CloudFailure.versionChanged }
    }
  }

  func retainOriginal() throws {
    try ledger.arrivalWithState(lease: lease, expected: originals, table: BackendCloudKindsTasks.table) { state, keeper in
      try active.withMutation {
        try publicationValidation?()
        let retained = try state.arrivalOriginals()
        guard originals.allSatisfy(retained.contains) else { throw CloudFailure.versionChanged }
        let pending = try BackendArrivalB9KeeperTransactions.pending(entries: originals,
          intent: actor.intent(place: entry.recordId, scope: .everywhere))
        let action = entry.removed == nil ? try BackendArrivalB9KeeperTransactions.actionIdentity(pending) : actor.group
        try keeper.arrivalRetain(action: action, itemKey: entry.recordId, kind: "task", content: expected.value.encodedJSON())
        if let received { try state.arrivalReceived(entry, generation: received.0, committedAt: received.1) }
        else { try state.arrivalPrepare(pending, expected: originals, actor: actor) }
      }
    }
  }
  /// Removal consumes a received original. Final engine bookkeeping therefore validates
  /// the completed owner action rather than asking that removed original to still be live.
  func withBookkeeping<T>(_ operation: () throws -> T) throws -> T {
    try ledger.arrivalWithState(lease: lease) { state, _ in
      try active.withMutation {
        try lease.require(originals)
        try publicationValidation?()
        guard lock.withLock({ completed }) else { throw CloudFailure.versionChanged }
        if received == nil {
          let pending = try BackendArrivalB9KeeperTransactions.pending(entries: originals,
            intent: actor.intent(place: entry.recordId, scope: .everywhere))
          guard try state.arrivalActions().contains(where: { $0.pending == pending && $0.applied && $0.expected == originals }) else {
            throw CloudFailure.checksumMismatch
          }
        }
        return try operation()
      }
    }
  }
  func effectsCompleted() throws { try withMutation { lock.withLock { completed = true } } }
  func invalidate() { active.invalidate() }
}

/// Installed only by the retained execution owners. These operations reserve their actual
/// session/Hoot writers, carry authority to each final change, and return after exact drain.
/// A legacy bare-id callback is deliberately not promoted to this capability.
public struct BackendArrivalTaskRuntimeAccess: Sendable {
  public typealias PublicationValidation = @Sendable (ArrivalVerifiedIndex) throws -> Void
  public typealias Remove = @Sendable (BackendTaskRecord, BackendArrivalTaskRemovalAuthority) async throws -> Void
  public typealias Start = @Sendable (String, BackendRoutinesLaunchInput, BackendArrivalBackgroundLeaseV2,
    any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart
  public typealias Fence = @Sendable (String, BackendArrivalBackgroundLeaseV2) async throws -> Void
  public let removeSession: Remove?
  public let removeHoot: Remove?
  public let commitRemoval: Remove?
  public let startRoutine: Start?
  public let fenceRoutine: Fence?
  public let validatePublication: PublicationValidation?
  public init(removeSession: Remove? = nil, removeHoot: Remove? = nil, commitRemoval: Remove? = nil,
    startRoutine: Start? = nil, fenceRoutine: Fence? = nil, validatePublication: PublicationValidation? = nil) {
    self.removeSession = removeSession; self.removeHoot = removeHoot; self.commitRemoval = commitRemoval
    self.startRoutine = startRoutine; self.fenceRoutine = fenceRoutine; self.validatePublication = validatePublication
  }
}

public actor BackendTaskLocalService {
    public nonisolated static let statuses = TaskStatuses.all
    public let store: BackendTaskStore
    public nonisolated let configuration: BackendTaskConfiguration
    private let config: BackendTaskConfiguration, goals: BackendGoalStore, engine: any BackendTaskExecuting
    public typealias UpdateObserver = @Sendable (BackendTaskRecord, BackendTaskRecord, [NativeRPCValue], String) async throws -> Void
    private var updateObserver: UpdateObserver?
    private var busy = false, waiters: [CheckedContinuation<Void, Never>] = []
    public init(store: BackendTaskStore, configuration: BackendTaskConfiguration, goals: BackendGoalStore, engine: any BackendTaskExecuting) {
        self.store = store; config = configuration; self.configuration = configuration; self.goals = goals; self.engine = engine
        store.recordDeletes.setTaskDeleter { [weak self] id, actor in
            guard let self else { throw CancellationError() }
            try await self.remove(id, by: actor.by == .person ? "me" : BackendTaskActor.current, deletedBy: actor)
        }
    }
    public func assignee(_ input: NativeRPCValue) async throws -> NativeRPCValue {
        let id = input.string ?? "none", kind: String
        guard input.isNullish || input.string != nil else { throw NativeRPCError.invalidArguments("Assign it to nobody, to yourself, to Hoot or to one of your task agents.") }
        if id.isEmpty || id == "none" { return Self.assignment("none", kind: "none") }
        if id == "me" { kind = "human" } else if id == "hoot" { kind = "hoot" }
        else if BackendAGTLeadSeats.isAddress(id) {
            // L4-AGENTS: a project's lead seat ("lead:<project id>"). A lead that is a saved agent takes it as that
            // agent; a lead that is a session holds it by the SEAT, so it survives a restart of that session.
            guard let seats = BackendAGTLeadSeats.shared else { throw NativeRPCError.invalidArguments("Agents are still starting. Try again in a moment.") }
            return try await seats.assignment(id)
        }
        else { guard let agent = try await config.agent(id) else { throw NativeRPCError.invalidArguments("Assign it to nobody, to yourself, to Hoot or to one of your task agents.") }; return Self.assignment(agent["id"].string!, kind: "agent") }
        return Self.assignment(id, kind: kind)
    }
    public func create(_ input: NativeRPCValue, by: String = BackendTaskActor.current, parentID: String? = nil, notificationKeyID: String? = nil, decisionBinding: NativeRPCValue? = nil) async throws -> BackendTaskRecord {
        await enter(); var held = true; defer { if held { leave() } }; try Task.checkCancellation()
        let title = try BackendTaskValues.text(input["title"], "The title", max: 300, required: true)!, details = try BackendTaskValues.text(input["instructions"], "The details", max: 20_000) ?? ""
        let assignment = try await assignee(input["assignee"]), project = try await projectFolder(input["project"], assignment: assignment)
        try Self.checkProject(project, assignment: assignment)
        let status = try Self.status(input["status"]) ?? "To-Do", external = UUID().uuidString.lowercased(), now = BackendTaskValues.time()
        let parent: BackendTaskRecord?
        if let parentID { parent = try await task(parentID) } else { parent = nil }
        if let parent { guard (parent.value["hops"].number ?? 0) < 3 else { throw NativeRPCError.invalidArguments("The hand-off limit for this task tree is reached.") } }
        var value = BackendTaskValues.object([("id", .string("local:" + external)), ("keyId", .string("local")), ("externalTaskId", .string(external)),
            ("originExternalTaskId", parent?.value["originExternalTaskId"] ?? .string(external)), ("externalThreadId", .null), ("parentExternalTaskId", parent?.value["externalTaskId"] ?? .null),
            ("title", .string(title)), ("instructions", .string(details)), ("project", .string(project)), ("assignee", assignment), ("mainAssignee", assignment["identity"]),
            ("creator", .string("me")), ("requestedBy", .string(by)), ("crmStatus", .string(status)), ("process", .string("idle")), ("sessionId", .null), ("conversationId", .null),
            ("runStartedAt", .null), ("keepOpenUntil", .null), ("hops", .number((parent?.value["hops"].number ?? -1) + 1)), ("result", .null), ("questionOpen", .bool(false)),
            ("lastTurn", .null), ("childrenTold", .null), ("stopped", .bool(false)), ("seq", .number(0)), ("local", .bool(true)), ("notes", .array([])), ("handedFrom", .null),
            ("labels", .array([])), ("taskType", .string("task")), ("completedAt", status == "Done" ? .number(now) : .null), ("createdAt", .number(now)), ("updatedAt", .number(now))])
        value = try value.merging(Self.fields(input))
        value = value.setting("parentTaskId", parent.map { .string($0.id) } ?? .null)
        if let key = notificationKeyID ?? parent?.value["notificationKeyId"].string { value = value.setting("notificationKeyId", .string(key)) }
        if input.has("goalId") { value = value.setting("goalId", try await goal(input["goalId"])) }
        else if let parent { value = value.setting("goalId", parent.value["goalId"]) }
        // L4-AGENTS: a hand added on a seat ("Add a hand") always gets a session of its own; a helper's task names its seat.
        if input["agtHand"].bool == true { value = value.setting("agtHand", .bool(true)) }
        if let role = input["agtSeat"].string, AGTSeats.isValidRole(role) { value = value.setting("agtSeat", .string(role)) }
        if input.has("useWorkspace") { guard let flag = input["useWorkspace"].bool else { throw NativeRPCError.invalidArguments("Running in its own workspace is on or off.") }; value = value.setting("useWorkspace", .bool(flag)) }
        let record: BackendTaskRecord
        if let binding = decisionBinding {
            guard assignment["kind"].string == "none" else { throw NativeRPCError.invalidArguments("Create decision work unassigned first.") }
            value = value.setting("decisionRequired", .bool(true)).setting("decisionID", binding["id"]).setting("decisionPolicyID", binding["policy"])
                .setting("decisionEpoch", .number(1)).setting("decisionCreateRequest", binding["operation"])
            record = try await store.putDecisionTask(value)
        } else { record = try await store.put(value) }
        try await store.note(record.id, by: by, kind: "edited", text: "Created, assigned to \(await nameOf(assignment)).")
        // U70 (18 Oct): the start (an agent's session can take many seconds) runs after the lock is let go,
        // so no other task edit, reply or new task waits for it.
        held = false; leave()
        if status != "Done" { try await engine.accept(record.id) }; return try await task(record.id)
    }
    public func update(_ id: String, input: NativeRPCValue, by: String = BackendTaskActor.current, notificationKeyID: String? = nil) async throws -> BackendTaskRecord {
        await enter(); var held = true; defer { if held { leave() } }; try Task.checkCancellation(); let before = try await task(id)
        var patch = try Self.fields(input)
        for (key, maximum, label) in [("title", 300, "The title"), ("instructions", 20_000, "The details"), ("project", 1_024, "The project folder")] {
            if input.has(key), let text = try BackendTaskValues.text(input[key], label, max: maximum, required: key == "title") { patch = patch.setting(key, .string(text)) }
        }
        let assignment = input.has("assignee") ? try await assignee(input["assignee"]) : before.value["assignee"]
        if (patch["project"].string ?? before.project).isEmpty {
            patch = patch.setting("project", .string(try await projectFolder(.null, assignment: assignment)))
        }
        if input.has("assignee"), let notificationKeyID { patch = patch.setting("notificationKeyId", .string(notificationKeyID)) }
        try Self.checkProject(patch["project"].string ?? before.project, assignment: assignment)
        if let status = try Self.status(input["status"]) { patch = patch.setting("crmStatus", .string(status)).setting("completedAt", status == "Done" ? .number(BackendTaskValues.time()) : .null) }
        if input.has("goalId") { patch = patch.setting("goalId", try await goal(input["goalId"])) }
        if input.has("useWorkspace") { guard let flag = input["useWorkspace"].bool else { throw NativeRPCError.invalidArguments("Running in its own workspace is on or off.") }; patch = patch.setting("useWorkspace", .bool(flag)) }
        if input.has("archived") { patch = patch.setting("archivedAt", input["archived"].bool == true ? .number(BackendTaskValues.time()) : .null) }
        _ = try await store.update(id, patch: patch)
        var changed: [String] = []
        for (key, word) in [("title", "title"), ("instructions", "details"), ("project", "project")] where patch.has(key) && patch[key] != before.value[key] { changed.append(word) }
        for (key, word) in Self.fieldWords where patch.has(key) && Self.same(patch[key], before.value[key]) == false { changed.append(word) }
        if patch.has("projectId"), patch["projectId"] != before.value["projectId"], !changed.contains("project") { changed.append("project") }
        if !changed.isEmpty { try await store.note(id, by: by, kind: "edited", text: "Changed the \(changed.joined(separator: ", ")).") }
        if patch.has("crmStatus"), patch["crmStatus"] != before.value["crmStatus"] { try await store.note(id, by: by, kind: "status", text: "Status: " + (patch["crmStatus"].string ?? "")) }
        if patch.has("archivedAt"), patch["archivedAt"].isNullish != before.value["archivedAt"].isNullish { try await store.note(id, by: by, kind: "edited", text: patch["archivedAt"].isNullish ? "Restored from the archive." : "Archived.") }
        if patch.has("goalId"), patch["goalId"] != before.value["goalId"] { let goalID = patch["goalId"].string ?? "", title = try await goals.byID(goalID)?["title"].string ?? goalID; try await store.note(id, by: by, kind: "edited", text: patch["goalId"].isNullish ? "No longer part of a goal." : "Part of the goal “\(title)”.") }
        if patch.has("useWorkspace"), patch["useWorkspace"] != before.value["useWorkspace"] { try await store.note(id, by: by, kind: "edited", text: patch["useWorkspace"].bool == true ? "Runs in a workspace of its own from its next start." : "Runs in its project folder from its next start, unless it already has a workspace.") }
        if assignment["identity"] != before.value["assignee"]["identity"] {
            try await store.note(id, by: by, kind: "assigned", text: "Assigned to \(await nameOf(assignment)).")
            held = false; leave() // U70: the new assignee's start runs outside the lock.
            try await engine.reassign(id, assignee: assignment); _ = try await store.update(id, patch: BackendTaskValues.object([("handedFrom", .null)]))
        }
        let after = try await task(id)
        if let updateObserver {
            let beforeNotes = Set((before.value["notes"].elements ?? []).map(\.compact)), writtenNotes = (after.value["notes"].elements ?? []).filter { !beforeNotes.contains($0.compact) }
            try await updateObserver(before, after, writtenNotes, by)
        }; return after
    }
    public func remove(_ id: String, by: String = BackendTaskActor.current, deletedBy actor: CloudDeleteActor? = nil) async throws {
        if let lease = BackendArrivalB9KeeperTransactions.lease {
          try lease.check()
          let originals = BackendArrivalB9KeeperTransactions.expected.filter { $0.recordId == "task:" + id }
          guard originals.count == 1, let entry = originals.first else { throw BackendArrivalW8Delete.Failure.missingWriterLease }
          let given: CloudDeleteActor
          if let actor { given = actor } else { given = await store.recordDeletes.currentActor(by: by) }
          try await arrivalRemove(entry, actor: given, lease: lease)
          return
        }
        let record = try await task(id)
        // U70: stopping its session (which can start the next queued task) runs outside the lock.
        if record.sessionID != nil { try await engine.cancel(id, reason: "the task was deleted.") }
        // FORK-TASKS: Hoot has no session on the task, so nothing stopped it when its task was deleted.
        await (engine as? BackendTaskEngine)?.taskRemoved(id)
        let given: CloudDeleteActor
        if let actor { given = actor } else { given = await store.recordDeletes.currentActor(by: by) }
        await enter(); defer { leave() }
        try await store.note(id, by: by, kind: "edited", text: "Moved to Trash."); try await store.moveToTrash(id, deletedBy: given)
    }
    public func restore(_ id: String, by: String = BackendTaskActor.current) async throws -> BackendTaskRecord {
        await enter(); defer { leave() }; _ = try await store.restore(id); try await store.note(id, by: by, kind: "edited", text: "Restored from Trash."); return try await task(id)
    }
    public func reply(_ id: String, text: String) async throws -> BackendTaskRecord {
        await enter(); var held = true; defer { if held { leave() } }; let record = try await task(id)
        let reply = try BackendTaskValues.text(.string(text), "The reply", max: 20_000, required: true)!
        let agent = record.assigneeKind == "agent" ? record.agentID : record.value["handedFrom"].string
        var hasWaitingAgent = false
        if let agent { hasWaitingAgent = try await config.agent(agent) != nil }
        guard record.assigneeKind == "hoot" || record.assigneeKind == BackendAGTLeadSeats.kind || hasWaitingAgent else { throw NativeRPCError.invalidArguments("No agent is waiting on this task. Assign it to one instead.") }
        held = false; leave() // U70: a reply that starts the agent again runs outside the lock.
        try await engine.reply(id, text: reply); return try await task(id)
    }
    public func task(_ id: String) async throws -> BackendTaskRecord {
        guard let task = try await store.byID(id), task.isLocal else { throw NativeRPCError.invalidArguments("That task no longer exists.") }; return task
    }
    public func setUpdateObserver(_ observer: UpdateObserver?) { updateObserver = observer }
    public func projectFolder(_ raw: NativeRPCValue, assignment: NativeRPCValue) async throws -> String {
        let given = try BackendTaskValues.text(raw, "The project folder", max: 1_024) ?? ""
        if !given.isEmpty { return given }
        if assignment["kind"].string == BackendAGTLeadSeats.kind, let id = assignment["agentId"].string { return await BackendAGTLeadSeats.shared?.folder(id) ?? given }
        guard assignment["kind"].string == "agent", let id = assignment["agentId"].string else { return given }
        return try await config.agent(id)?["defaultProject"].string ?? given
    }
    /// Hoot's task turn on this task, when one is running now (nil otherwise, and for a stub engine).
    public func hootWriting(_ id: String) async -> NativeRPCValue? {
        guard let actual = engine as? BackendTaskEngine else { return nil }; return await actual.hootWriting(id)
    }
    public func installEngineStatusObserver(_ observer: (@Sendable (String, String) async -> Void)?) async -> Bool {
        guard let actual = engine as? BackendTaskEngine else { return false }; await actual.setLocalStatusObserver(observer); return true
    }
    /// task-local.ts FIELD_WORDS, in the order crmFieldsOf yields them (position is not announced).
    private static let fieldWords = [("model", "model"), ("effort", "thinking level"), ("tokenBudget", "token budget"), ("priority", "priority"), ("startDate", "start date"), ("dueDate", "due date"), ("startTime", "start time"), ("dueTime", "due time"), ("labels", "tags"), ("board", "board"), ("taskType", "type"), ("estimateMinutes", "estimate")]
    /// JSON.stringify(a ?? null) === JSON.stringify(b ?? null)
    private static func same(_ a: NativeRPCValue, _ b: NativeRPCValue) -> Bool { (a.isNullish && b.isNullish) || a == b }
    private func nameOf(_ assignee: NativeRPCValue) async -> String {
        switch assignee["kind"].string ?? "none" {
        case "none": return "nobody"
        case "human": return "you"
        case "hoot": return "Hoot"
        default: let id = assignee["agentId"].string ?? "nobody"; return (try? await config.agent(id))?["name"].string ?? id
        }
    }
    public nonisolated static func assignment(_ id: String, kind: String) -> NativeRPCValue { BackendTaskValues.object([("kind", .string(kind)), ("agentId", .string(id)), ("identity", .string(id))]) }
    private func goal(_ raw: NativeRPCValue) async throws -> NativeRPCValue {
        if raw.isNullish || raw.string == "" { return .null }
        guard let id = raw.string, try await goals.byID(id) != nil else { throw NativeRPCError.invalidArguments("That goal no longer exists.") }; return .string(id)
    }
    private static func status(_ raw: NativeRPCValue) throws -> String? {
        if raw.isNullish || raw.string == "" { return nil }
        guard let status = raw.string, statuses.contains(status) else { throw NativeRPCError.invalidArguments("The status has to be one of: \(statuses.joined(separator: ", ")).") }; return status
    }
    private static func checkProject(_ path: String, assignment: NativeRPCValue) throws {
        guard path.isEmpty || (path.hasPrefix("/") && !path.contains("\0")) else { throw NativeRPCError.invalidArguments("\(path) is not a full folder path.") }
        guard !["agent", "hoot"].contains(assignment["kind"].string ?? "") || !path.isEmpty else { throw NativeRPCError.invalidArguments("Choose the project folder the agent should work in.") }
    }
    private static func fields(_ input: NativeRPCValue) throws -> NativeRPCValue {
        // task-local.ts crmFieldsOf: same refusals, same words, same order.
        var out = NativeRPCValue.object([])
        if input.has("projectId") {
            guard let id = input["projectId"].string, PROJProjects.isValidID(id) else {
                throw NativeRPCError.invalidArguments("Choose a valid project, or Independent.")
            }
            out = out.setting("projectId", .string(id))
        }
        for key in ["model", "effort"] where input.has(key) {
            if input[key].isNullish { out = out.setting(key, .null) }
            else if let value = try BackendTaskValues.text(input[key], key == "model" ? "The model" : "The thinking level", max: 200, required: true) { out = out.setting(key, .string(value)) }
        }
        if input.has("tokenBudget") {
            let raw = input["tokenBudget"]
            if raw.isNullish { out = out.setting("tokenBudget", .null) }
            else if let value = raw.number, value.isFinite, value.rounded() == value, (0...1_000_000_000).contains(value) { out = out.setting("tokenBudget", raw) }
            else { throw NativeRPCError.invalidArguments("The task token budget is a whole number from 0 to 1,000,000,000.") }
        }
        if input.has("priority") {
            let raw = input["priority"]
            if raw.isNullish || raw.string == "" { out = out.setting("priority", .null) }
            else if let text = raw.string, ["Low", "Medium", "High", "Critical"].contains(text) { out = out.setting("priority", raw) }
            else { throw NativeRPCError.invalidArguments("The priority has to be one of: Low, Medium, High, Critical, or none.") }
        }
        for (key, label) in [("startDate", "The start date"), ("dueDate", "The due date")] where input.has(key) {
            let raw = input[key]
            if raw.isNullish || raw.string == "" { out = out.setting(key, .null); continue }
            guard let text = raw.string, isDate(text) else { throw NativeRPCError.invalidArguments("\(label) has to be a date.") }
            out = out.setting(key, raw)
        }
        for (key, label) in [("startTime", "The start time"), ("dueTime", "The due time")] where input.has(key) {
            let raw = input[key]
            if raw.isNullish || raw.string == "" { out = out.setting(key, .null); continue }
            guard let text = raw.string, text.range(of: #"^([01]\d|2[0-3]):[0-5]\d$"#, options: .regularExpression) != nil else { throw NativeRPCError.invalidArguments("\(label) has to be a time like 09:30.") }
            out = out.setting(key, raw)
        }
        if input.has("labels") {
            guard let raw = input["labels"].elements else { throw NativeRPCError.invalidArguments("Tags have to be a list.") }
            var labels: [String] = []
            for entry in raw {
                guard let text = entry.string else { continue }; let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if label.isEmpty || labels.contains(label) { continue }
                guard label.utf16.count <= 40 else { throw NativeRPCError.invalidArguments("A tag can be at most 40 characters.") }
                labels.append(label)
            }
            guard labels.count <= 20 else { throw NativeRPCError.invalidArguments("A task can have at most 20 tags.") }
            out = out.setting("labels", .array(labels.map(NativeRPCValue.string)))
        }
        if input.has("board") {
            let raw = input["board"]
            if raw.isNullish || (raw.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true) { out = out.setting("board", .null) }
            else if let text = raw.string?.trimmingCharacters(in: .whitespacesAndNewlines), text.utf16.count <= 40 { out = out.setting("board", .string(text)) }
            else { throw NativeRPCError.invalidArguments("A board's name can be at most 40 characters.") }
        }
        if input.has("taskType") {
            guard let text = input["taskType"].string, ["task", "milestone"].contains(text) else { throw NativeRPCError.invalidArguments("The type is a task or a milestone.") }
            out = out.setting("taskType", .string(text))
        }
        if input.has("estimateMinutes") {
            let raw = input["estimateMinutes"]
            if raw.isNullish || raw.string == "" { out = out.setting("estimateMinutes", .null) }
            else if let number = raw.number, number.rounded() == number, number >= 0, number <= 100_000 { out = out.setting("estimateMinutes", raw) }
            else { throw NativeRPCError.invalidArguments("The estimate is a whole number of minutes, at most 100000.") }
        }
        if input.has("position") {
            let raw = input["position"]
            if raw.isNullish { out = out.setting("position", .null) }
            else if let number = raw.number, number.isFinite { out = out.setting("position", raw) }
            else { throw NativeRPCError.invalidArguments("The position has to be a number.") }
        }
        return out
    }
    private static func isDate(_ text: String) -> Bool {
        guard text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return false }
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.calendar = Calendar(identifier: .gregorian); formatter.dateFormat = "yyyy-MM-dd"; formatter.isLenient = false
        guard let date = formatter.date(from: text) else { return false }; return formatter.string(from: date) == text
    }
    private func enter() async { if !busy { busy = true; return }; await withCheckedContinuation { waiters.append($0) } }
    private func leave() { if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() } }
}

extension Optional where Wrapped == String {
    func asyncMap<T>(isolation: isolated (any Actor)? = #isolation, _ transform: (String) async throws -> T) async rethrows -> T? { guard let value = self else { return nil }; return try await transform(value) }
}

extension BackendTaskLocalService: BackendArrivalTaskEffects {
  public func arrivalRemove(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease) async throws {
    guard let effects = engine as? any BackendArrivalTaskEffects else {
      throw BackendArrivalW8Delete.Failure.missingWriterLease
    }
    try await effects.arrivalRemove(entry, actor: actor, lease: lease)
  }
}

extension BackendTaskEngine: BackendArrivalTaskEffects {
  public func arrivalRemove(_ entry: ArrivalEntry, actor: CloudDeleteActor,
    lease: BackendArrivalW8Delete.Lease) async throws {
    try await arrivalDispatchRemoval(entry, actor: actor, lease: lease)
  }
  public func arrivalRun(_ input: BackendRoutinesLaunchInput,
    lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart {
    try await arrivalRunOwned(input, lease: lease, permit: permit)
  }
  public func arrivalFenceRun(runId: String, lease: BackendArrivalBackgroundLeaseV2) async throws {
    try await arrivalFenceOwnedRun(runId: runId, lease: lease)
  }
}
