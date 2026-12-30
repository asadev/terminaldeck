import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// dashboard-store.ts only: editable tile arrangements, excluding usage/cost
/// and insights. Caller project identity overrides any path in the payload.
public actor BackendDashboardStore {
    private let directory: URL
    private var arrivalLocations: [BackendArrivalDiscovery.RootLocation]?
    private var arrivalLayoutNames: Set<String>?
    private var arrivalHistoryKeeper: BackendCloudVersionKeeper?
    private var arrivalHistoryScope: BackendArrivalB8HistoryScope?
    private let arrivalNotices = BackendArrivalB8Notices()
    private let ownership: NativeStateStore.Ownership
    public init(userData: URL, ownership: NativeStateStore.Ownership = .readOnly) throws {
        guard userData.isFileURL, userData.path.hasPrefix("/") else { throw NativeRPCError.invalidArguments("Dashboards require the app's own data directory") }
        directory = userData.appendingPathComponent("dashboards", isDirectory: true); self.ownership = ownership
    }
    /// When the person last changed a layout (milliseconds). Set by a real edit or copied from
    /// the Mac that made it; never the file date, which copies and history receipts also move.
    static let editedKey = "_portableEditedAt"
    public func load(projectPath: String) throws -> NativeRPCValue {
        let value = try loadStamped(projectPath: projectPath)
        return value.isNullish ? value : value.removing(Self.editedKey)
    }
    private func loadStamped(projectPath: String) throws -> NativeRPCValue {
        let file = try path(projectPath)
        if ownership == .memory {
            let value = memory[file.lastPathComponent] ?? .null
            return value["_arrivalDeleted"].bool == true ? .null : BackendArrivalB8HistoryMetadata.currentOnly(value)
        }
        try BackendArrivalB8AtomicFiles.requireSettled(directory)
        guard FileManager.default.fileExists(atPath: file.path) else { return .null }
        let value: NativeRPCValue
        do { value = try BackendArrivalB8HistoryMetadata.decode(file) }
        catch { return .null }
        let current = BackendArrivalB8HistoryMetadata.currentOnly(value)
        guard try current.encodedJSON().count <= 512 * 1024 else { return .null }
        return value["_arrivalDeleted"].bool == true ? .null : current
    }
    public func save(projectPath: String, layout: NativeRPCValue) throws {
        try save(projectPath: projectPath, layout: layout, editedAt: nil)
    }
    private func save(projectPath: String, layout: NativeRPCValue, editedAt: Double?) throws {
        let layout = layout.removing(Self.editedKey)
        try writable()
        try BackendArrivalB8AtomicFiles.requireSettled(directory)
        guard layout.fields != nil, let widgets = layout["widgets"].elements, widgets.count <= 200 else { throw NativeRPCError.invalidArguments("dashboard: refusing to save a payload that is not a layout") } // dashboard-store.ts:108
        let file = try path(projectPath)
        var projected = layout.setting("projectPath", .string(projectPath))
        guard try projected.encodedJSON().count <= 512 * 1024 else { throw NativeRPCError.invalidArguments("dashboard: payload too large to save") }
        let previous: NativeRPCValue
        if ownership == .memory { previous = memory[file.lastPathComponent] ?? .null }
        else if FileManager.default.fileExists(atPath: file.path) { previous = try BackendArrivalB8HistoryMetadata.decode(file) }
        else { previous = .null }
        if !previous["_arrivalB8"].isNullish { projected = projected.setting("_arrivalB8", previous["_arrivalB8"]) }
        let before: NativeRPCValue? = previous["_arrivalDeleted"].bool == true || previous.isNullish ? nil
            : BackendArrivalB8HistoryMetadata.currentOnly(previous).removing(Self.editedKey).removing("projectPath")
        let unchanged = before == layout.removing("projectPath")
        if let stamp = editedAt ?? (unchanged ? previous[Self.editedKey].number : Double(CloudSyncBytes.now())) {
            projected = projected.setting(Self.editedKey, .number(stamp))
        }
        let data = try projected.encodedJSON(pretty: true)
        arrivalNotices.yield("dashboard")
        if ownership == .memory {
            memory[file.lastPathComponent] = projected
            arrivalLayoutNames?.insert(file.lastPathComponent)
            try arrivalAdmitSavedLayout()
            BackendCloudPortableChanges.changed("dashboard-layouts")
            return
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        arrivalLayoutNames?.insert(file.lastPathComponent)
        try arrivalAdmitSavedLayout()
        BackendCloudPortableChanges.changed("dashboard-layouts")
    }
    private func arrivalAdmitSavedLayout() throws {
        if let scope = arrivalHistoryScope, let locations = arrivalLocations {
            _ = try arrivalB8Capture(locations: locations, device: scope.device, epoch: scope.epoch,
                subject: scope.subject, authority: scope.authority)
        }
    }
    /// The person's reset in the app, or an AI's: it travels to every Mac (delete rule 2-3).
    public func clear(projectPath: String) throws {
        let had = !(try load(projectPath: projectPath)).isNullish
        try clearing(projectPath: projectPath)
        if had { BackendCloudPortableRemovals.removed("dashboard-layouts", key: projectPath) }
    }
    private func clearing(projectPath: String) throws {
        try writable(); let file = try path(projectPath)
        try BackendArrivalB8AtomicFiles.requireSettled(directory)
        let held: NativeRPCValue
        if ownership == .memory { held = memory[file.lastPathComponent] ?? .null }
        else if FileManager.default.fileExists(atPath: file.path) { held = try BackendArrivalB8HistoryMetadata.decode(file) }
        else { return }
        if !held["_arrivalB8"].isNullish {
            var accounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: held["_arrivalB8"].encodedJSON())
            for subject in Array(accounts.keys) {
                guard var records = accounts[subject] else { continue }
                for (key, _) in records.active where records.marks[key] == nil {
                    records.marks[key] = .init(place: key, mark: .notOnThisMac, at: CloudSyncBytes.now())
                }
                accounts[subject] = records
            }
            let tombstone = held.setting("_arrivalDeleted", .bool(true))
                .setting("_arrivalB8", try NativeRPCValue.parseJSON(CloudWire.canonical(accounts)))
            if ownership == .memory { memory[file.lastPathComponent] = tombstone }
            else { try BackendAccountFiles.writeAtomic(tombstone.encodedJSON(), to: file); try BackendCloudBrainMemoryHash.synchronize(file) }
            arrivalNotices.yield("dashboard")
            return
        }
        arrivalNotices.yield("dashboard")
        if ownership == .memory { memory[file.lastPathComponent] = nil; return }
        do { try FileManager.default.removeItem(at: file) } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return }
    }
    private var memory: [String: NativeRPCValue] = [:]
    private func writable() throws { guard ownership == .exclusive || ownership == .memory else { throw NativeRPCError(code: "read-only", message: "Node still owns dashboard persistence; native writes are disabled") } }
    private func path(_ project: String) throws -> URL {
        guard project.hasPrefix("/"), !project.contains("\0") else { throw NativeRPCError.invalidArguments("dashboard: an absolute project path is required") } // dashboard-store.ts:51
        // dashboard-store.ts:35-36: node `resolve` then `basename`, purely lexical; basename('/') is '' so the root becomes `project-<hash>`.
        var segments: [Substring] = []
        for part in project.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { _ = segments.popLast(); continue }
            segments.append(part)
        }
        let canonical = "/" + segments.joined(separator: "/")
        let slug = String((segments.last.map(String.init) ?? "").replacingOccurrences(of: "[^a-zA-Z0-9._-]+", with: "-", options: .regularExpression).prefix(40))
        let digest = String(SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined().prefix(10))
        return directory.appendingPathComponent((slug.isEmpty ? "project" : slug) + "-" + digest + ".json")
    }
}

extension BackendDashboardStore {
  /// Complete saved layouts, with strict errors instead of the UI's nil-on-damage fallback.
  public func arrivalB8ReadAll(projectPaths: Set<String>? = nil) throws -> [String: NativeRPCValue] {
    if ownership == .memory {
      guard let projectPaths else { return memory }
      let names = try Set(projectPaths.map { try path($0).lastPathComponent })
      return memory.filter { names.contains($0.key) }
    }
    try BackendArrivalB8AtomicFiles.requireSettled(directory)
    guard FileManager.default.fileExists(atPath: directory.path) else { return [:] }
    let names: [String]
    if let projectPaths {
      names = try projectPaths.map { try path($0).lastPathComponent }
        .filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }.sorted()
    } else { names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.sorted() }
    var result: [String: NativeRPCValue] = [:]
    var originals: [String: Data] = [:]
    for name in names {
      let url = directory.appendingPathComponent(name)
      let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard info.isRegularFile == true, info.isSymbolicLink != true else { throw BackendArrivalB8Failure.incompleteInventory }
      let bytes = try Data(contentsOf: url)
      let value = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
      guard let projectPath = value["projectPath"].string, try path(projectPath) == url,
        value["widgets"].elements != nil else { throw BackendArrivalB8Failure.incompleteInventory }
      result[name] = value
      originals[name] = bytes
    }
    let after: [String]
    if let projectPaths {
      after = try projectPaths.map { try path($0).lastPathComponent }
        .filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }.sorted()
    } else { after = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.sorted() }
    guard after == names else { throw BackendArrivalB8Failure.changed }
    for (name, bytes) in originals where try Data(contentsOf: directory.appendingPathComponent(name)) != bytes {
      throw BackendArrivalB8Failure.changed
    }
    return result
  }
  public func arrivalB8Capture(locations: [BackendArrivalDiscovery.RootLocation], device: String, epoch: Int, subject: String,
    authority: BackendArrivalW5Browser.Authority) throws -> [ArrivalEntry] {
    let rows = try arrivalB8ReadAll()
    if let names = arrivalLayoutNames, !names.isSubset(of: Set(rows.keys)) { throw BackendArrivalB8Failure.changed }
    return try authority.withMutation {
      guard let scope = arrivalHistoryScope, scope.subject == subject, scope.authority === authority else { throw CancellationError() }
      try writable()
      var entries: [ArrivalEntry] = []
      for (name, layout) in rows.sorted(by: { $0.key < $1.key }) {
        if layout["_arrivalDeleted"].bool == true { continue }
        guard let local = layout["projectPath"].string,
          let root = locations.first(where: { $0.path == local }) else { throw BackendArrivalB8Failure.incompleteInventory }
        let record = BackendArrivalHistory.Record(category: .dashboard, id: root.rootId, projectId: root.projectId,
          value: CloudValue(.object([.init("rootId", .string(root.rootId)),
            .init("layout", layout.removing("projectPath").removing("_arrivalB8").removing("_arrivalDeleted").removing(Self.editedKey))])))
        var receipts = BackendArrivalB8Records()
        if !layout["_arrivalB8"].isNullish {
          receipts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: layout["_arrivalB8"].encodedJSON())[subject] ?? .init()
        }
        let entry = try receipts.admitHistory(record, device: device, epoch: epoch, at: CloudSyncBytes.now(),
          original: BackendArrivalB8Keep.original(arrivalHistoryKeeper, kind: "app-history", id: record.recordId,
            payload: BackendArrivalB8Records.payload(record)))
        try BackendArrivalB8Keep.retain(receipts, keeper: arrivalHistoryKeeper)
        let updated = layout.setting("_arrivalB8", try BackendArrivalB8HistoryMetadata.setting(receipts, subject: subject, on: layout["_arrivalB8"]))
        if updated != layout {
          if ownership == .memory { memory[name] = updated }
          else {
            let url = directory.appendingPathComponent(name)
            try BackendAccountFiles.writeAtomic(updated.encodedJSON(), to: url)
            try BackendCloudBrainMemoryHash.synchronize(url)
          }
        }
        entries.append(entry)
      }
      return entries
    }
  }
  public func arrivalB8Merge(_ restoration: BackendArrivalHistory.Restoration, projectPath: String,
    authority: BackendArrivalW5Browser.Authority, subject: String, required: @Sendable () throws -> Bool) throws -> ArrivalPlacementReceipt {
    guard try BackendArrivalHistory.record(restoration.entry) == restoration.record,
      restoration.readableValue == CloudValue(ArrivalBrowserHistoryRecords.inert(restoration.record.value.raw)),
      restoration.entry.removed == nil,
      restoration.record.category == .dashboard, restoration.record.files.isEmpty,
      !restoration.running, !restoration.enqueue else { throw ArrivalFailure.invalidWire }
    let file = try path(projectPath)
    return try BackendRoutinesArrivalHistoryMutation.withCommit { try authority.withMutation {
      guard try required(), arrivalHistoryScope?.subject == subject,
        arrivalHistoryScope?.authority === authority else { throw BackendArrivalB8Failure.changed }
      try writable()
      let current: NativeRPCValue
      if ownership == .memory { current = memory[file.lastPathComponent] ?? .null }
      else if FileManager.default.fileExists(atPath: file.path) { current = try BackendArrivalB8HistoryMetadata.decode(file) }
      else { current = .null }
      var receipts = BackendArrivalB8Records()
      if !current["_arrivalB8"].isNullish {
        receipts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: current["_arrivalB8"].encodedJSON())[subject] ?? .init()
      }
      guard receipts.disposition(restoration.entry) == .required else { throw BackendArrivalB8Failure.changed }
      let won = try receipts.adopt(restoration.entry)
      try BackendArrivalB8Keep.retain(receipts, keeper: arrivalHistoryKeeper)
      if !won {
        let retained = current.setting("_arrivalB8", try BackendArrivalB8HistoryMetadata.setting(receipts, subject: subject, on: current["_arrivalB8"]))
        if ownership == .memory { memory[file.lastPathComponent] = retained }
        else { try BackendAccountFiles.writeAtomic(retained.encodedJSON(), to: file); try BackendCloudBrainMemoryHash.synchronize(file) }
        throw BackendArrivalB8Failure.changed
      }
      let layout = restoration.readableValue.raw["layout"].setting("projectPath", .string(projectPath))
        .setting("_arrivalB8", try BackendArrivalB8HistoryMetadata.setting(receipts, subject: subject, on: current["_arrivalB8"]))
      guard layout["widgets"].elements != nil else { throw ArrivalFailure.invalidWire }
      if ownership == .memory { memory[file.lastPathComponent] = layout }
      else {
        try BackendAccountFiles.writeAtomic(layout.encodedJSON(), to: file)
        try BackendCloudBrainMemoryHash.synchronize(file)
        guard try Data(contentsOf: file) == layout.encodedJSON() else { throw CloudFailure.checksumMismatch }
      }
      arrivalNotices.yield("dashboard")
      return .init(recordId: restoration.entry.recordId, versionId: restoration.entry.versionId, rawSha256: restoration.entry.rawSha256)
    } }
  }
  public func arrivalB8Verify(_ restoration: BackendArrivalHistory.Restoration, projectPath: String, subject: String, authority: BackendArrivalW5Browser.Authority? = nil) throws -> Bool {
    if let authority {
      return try BackendRoutinesArrivalHistoryMutation.withCommit { try authority.withMutation {
        guard arrivalHistoryScope?.subject == subject, arrivalHistoryScope?.authority === authority else { throw CancellationError() }
        return try arrivalVerifyCurrent(restoration, projectPath: projectPath, subject: subject)
      } }
    }
    return try arrivalVerifyCurrent(restoration, projectPath: projectPath, subject: subject)
  }
  private func arrivalVerifyCurrent(_ restoration: BackendArrivalHistory.Restoration, projectPath: String, subject: String) throws -> Bool {
    let file = try path(projectPath)
    let layout: NativeRPCValue
    if ownership == .memory { layout = memory[file.lastPathComponent] ?? .null }
    else if FileManager.default.fileExists(atPath: file.path) { layout = try BackendArrivalB8HistoryMetadata.decode(file) }
    else { return false }
    guard !layout["_arrivalB8"].isNullish else { return false }
    let receipts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: layout["_arrivalB8"].encodedJSON())[subject] ?? .init()
    return receipts.active[BackendArrivalB8Records.key(restoration.entry)] == restoration.entry
      && CloudValue(layout.removing("projectPath").removing("_arrivalB8").removing("_arrivalDeleted").removing(Self.editedKey)) == CloudValue(restoration.readableValue.raw["layout"])
  }
  public func arrivalB8Changes() -> AsyncStream<String> { arrivalNotices.stream() }
}

extension BackendDashboardStore: BackendArrivalB8DeleteOwner {
  public func arrivalB8BindHistory(subject: String, device: String, epoch: Int, keeperDirectory: URL,
    authority: BackendArrivalW5Browser.Authority) throws {
    try authority.withMutation {
      arrivalHistoryKeeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: keeperDirectory))
      _ = try arrivalHistoryKeeper?.database()
      if ownership != .memory { try BackendArrivalB8AtomicFiles.recover(directory: directory, subject: subject,
        applyHeads: { try arrivalB8ApplyReceiptHeads($0, subject: subject) }) }
      if arrivalHistoryScope?.subject != subject { arrivalLayoutNames = nil; arrivalLocations = nil }
      arrivalHistoryScope = .init(subject: subject, device: device, epoch: epoch, authority: authority)
    }
  }
  private func arrivalB8Receipts() throws -> (rows: [String: NativeRPCValue], records: BackendArrivalB8Records) {
    guard let scope = arrivalHistoryScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    let rows = try arrivalB8ReadAll()
    var records = try BackendArrivalB8Keep.head(arrivalHistoryKeeper, kind: "history-receipt", id: "dashboard", subject: scope.subject) ?? .init()
    for row in rows.values where !row["_arrivalB8"].isNullish {
      let accounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: row["_arrivalB8"].encodedJSON())
      if let part = accounts[scope.subject] { try records.merge(part) }
    }
    return (rows, records)
  }
  private func arrivalB8PerformHistory(_ action: BackendArrivalW8Delete.OwnerAction) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalHistoryScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    try writable()
    let (rows, original) = try arrivalB8Receipts()
    var next = original
    let answer: BackendArrivalW8Delete.OwnerAnswer
    if case .useVersion(let id, let version) = action {
      _ = try next.selectVersion(id, version: version, device: scope.device, epoch: scope.epoch)
      answer = .done
    } else { answer = try next.perform(action, device: scope.device, epoch: scope.epoch) }
    switch action { case .pending, .notHere, .binGroups: return answer; default: break }
    try BackendArrivalB8Keep.retain(next, keeper: arrivalHistoryKeeper)
    var writes: [BackendArrivalB8AtomicFiles.Write] = []
    var memoryNext = memory
    for (name, layout) in rows {
      let accounts: [String: BackendArrivalB8Records]
      if layout["_arrivalB8"].isNullish { continue }
      accounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: layout["_arrivalB8"].encodedJSON())
      guard let previous = accounts[scope.subject] else { continue }
      let part = next.scoped(to: previous.keys)
      if part == previous { continue }
      let active = part.active.values.first
      var updated: NativeRPCValue
      if let active {
        let record = try BackendArrivalHistory.record(active)
        guard record.category == .dashboard, let path = layout["projectPath"].string else { throw ArrivalFailure.invalidWire }
        updated = ArrivalBrowserHistoryRecords.inert(record.value.raw)["layout"].setting("projectPath", .string(path))
      } else { updated = layout.setting("_arrivalDeleted", .bool(true)) }
      updated = updated.setting("_arrivalB8", try BackendArrivalB8HistoryMetadata.setting(part,
        subject: scope.subject, on: layout["_arrivalB8"]))
      if ownership == .memory { memoryNext[name] = updated }
      else { writes.append(.init(name: name, before: try Data(contentsOf: directory.appendingPathComponent(name)), after: try updated.encodedJSON())) }
    }
    if ownership == .memory { memory = memoryNext }
    else if !writes.isEmpty {
      var receipts = BackendArrivalB8Records()
      receipts.verifiedRemovals = next.verifiedRemovals
      try BackendArrivalB8AtomicFiles.commit(writes, directory: directory, subject: scope.subject,
        heads: ["dashboard": receipts], applyHeads: { try arrivalB8ApplyReceiptHeads($0, subject: scope.subject) })
    } else {
      var receipts = BackendArrivalB8Records()
      receipts.verifiedRemovals = next.verifiedRemovals
      try arrivalB8ApplyReceiptHeads(["dashboard": receipts], subject: scope.subject)
    }
    arrivalNotices.yield("dashboard")
    return answer
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalHistoryScope, scope.authority.lifetime === lease.account else { throw CancellationError() }
    return try lease.withMutation { try arrivalB8PerformHistory(action) }
  }
  func arrivalB8Legacy(_ action: BackendArrivalW8Delete.OwnerAction) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalHistoryScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try scope.authority.withMutation { try arrivalB8PerformHistory(action) }
  }
  func arrivalB8Current(_ items: [CloudDeleteItem]) async throws -> [ArrivalEntry] {
    let current = try arrivalB8Receipts().records
    return try items.map { item in
      guard let entry = current.active[item.id] else { throw BackendArrivalB8Failure.changed }
      return entry
    }
  }
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    guard entry.kind == "app-history", try BackendArrivalHistory.record(entry).category == .dashboard else { return nil }
    return BackendArrivalB8Records.item(entry)
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    guard let scope = arrivalHistoryScope, scope.authority.lifetime === lease.account else { throw CancellationError() }
    return try lease.withMutation { try arrivalB8Receipts().records.marks[BackendArrivalB8Records.key(entry)] }
  }
  public func arrivalB8Removed(_ entry: ArrivalEntry, subject: String,
    authority: BackendArrivalW5Browser.Authority) throws {
    try authority.withMutation {
      guard arrivalHistoryScope?.subject == subject,
        let receipt = try arrivalB8Receipts().records.verifiedRemovals[BackendArrivalB8Records.key(entry)],
        receipt.entry == entry, receipt.committedAt > 0 else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    }
  }
  public func arrivalB8Contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) throws -> [BackendCloudContents.Item] { try arrivalB8Receipts().records.contents(deviceNames: deviceNames, projectNames: projectNames) }
  public func arrivalB8Open(_ id: String, version: String?) throws -> Data? {
    try arrivalB8Receipts().records.original(id, version: version).map { try CloudWire.canonical($0.payload) }
  }
  public func arrivalB8Use(_ id: String, version: String, fence: BackendArrivalW6Background.Fence) throws -> Bool {
    guard let scope = arrivalHistoryScope, scope.authority.lifetime === fence.account else { throw CancellationError() }
    guard try arrivalB8Receipts().records.original(id, version: version) != nil else { return false }
    // This is a W6 person path. Its own local fence surrounds the actual directory transaction.
    _ = try fence.withMutation { try arrivalB8PerformHistory(.useVersion(id, version)) }
    return true
  }
}

extension BackendDashboardStore {
  private func arrivalB8ApplyReceiptHeads(_ heads: [String: BackendArrivalB8Records], subject: String) throws {
    for (id, receipt) in heads {
      guard id == "dashboard", receipt.active.isEmpty, receipt.bins.isEmpty else { throw BackendArrivalB8Failure.changed }
      try BackendArrivalB8Keep.saveHead(receipt, keeper: arrivalHistoryKeeper, kind: "history-receipt", id: id, subject: subject)
    }
  }
}

extension BackendDashboardStore {
  public func arrivalB8Catalog(_ index: ArrivalVerifiedIndex, fence: BackendArrivalW6Background.Fence) throws {
      guard arrivalHistoryScope?.authority.lifetime === fence.account, let subject = arrivalHistoryScope?.subject else { throw CancellationError() }
      try fence.withMutation {
        try BackendArrivalB8Keep.rememberVerified(index, keeper: arrivalHistoryKeeper, subject: subject,
          accepts: { entry in
            guard entry.kind == "app-history" else { return false }
            return try BackendArrivalHistory.record(entry).category == .dashboard
          })
      }
  }
}

extension BackendDashboardStore {
  func arrivalPrepareHistory(locations: [BackendArrivalDiscovery.RootLocation], subject: String,
    authority: BackendArrivalW5Browser.Authority) throws {
    guard let scope = arrivalHistoryScope, scope.subject == subject, scope.authority === authority else { throw CancellationError() }
    _ = try arrivalB8Capture(locations: locations, device: scope.device, epoch: scope.epoch, subject: subject, authority: authority)
    arrivalLocations = locations
    arrivalLayoutNames = Set(try arrivalB8ReadAll().keys)
  }
  /// Direct selected-path reads happen before any layout enumeration, including for folder-only callers.
  func arrivalInventory(locations: [BackendArrivalDiscovery.RootLocation], subject: String,
    authority: BackendArrivalW5Browser.Authority, restricted: Bool) throws -> [ArrivalEntry] {
    try BackendRoutinesArrivalHistoryMutation.withCommit { try authority.withMutation {
      guard arrivalHistoryScope?.subject == subject, arrivalHistoryScope?.authority === authority,
        ownership == .memory || FileManager.default.fileExists(atPath: directory.path) else { throw BackendArrivalB8Failure.ownerUnavailable }
      let rows = try arrivalB8ReadAll(projectPaths: restricted ? Set(locations.map(\.path)) : nil)
      if !restricted, let names = arrivalLayoutNames, !names.isSubset(of: Set(rows.keys)) { throw BackendArrivalB8Failure.changed }
      var entries: [ArrivalEntry] = []
      for (_, layout) in rows.sorted(by: { $0.key < $1.key }) where layout["_arrivalDeleted"].bool != true {
        guard let root = locations.first(where: { $0.path == layout["projectPath"].string }),
          !layout["_arrivalB8"].isNullish else { throw BackendArrivalB8Failure.incompleteInventory }
        let record = BackendArrivalHistory.Record(category: .dashboard, id: root.rootId, projectId: root.projectId,
          value: CloudValue(.object([.init("rootId", .string(root.rootId)),
            .init("layout", layout.removing("projectPath").removing("_arrivalB8").removing("_arrivalDeleted").removing(Self.editedKey))])))
        guard let records = try JSONDecoder().decode([String: BackendArrivalB8Records].self,
          from: layout["_arrivalB8"].encodedJSON())[subject],
          let entry = records.active["app-history:" + record.recordId], entry.removed == nil,
          try Self.arrivalHistoryEquivalent(entry, record: record), records.disposition(entry) == .required else {
          throw BackendArrivalB8Failure.incompleteInventory
        }
        entries.append(entry)
      }
      return entries
    } }
  }
}

extension BackendDashboardStore {
  private static func arrivalHistoryEquivalent(_ entry: ArrivalEntry, record: BackendArrivalHistory.Record) throws -> Bool {
    let original = try BackendArrivalHistory.record(entry)
    return original.category == record.category && original.id == record.id && original.projectId == record.projectId
      && original.files == record.files && (original.value == record.value
        || CloudValue(ArrivalBrowserHistoryRecords.inert(original.value.raw)) == CloudValue(record.value.raw))
  }
}

extension BackendDashboardStore {
  var arrivalObserverCount: Int { arrivalNotices.count }
}


extension BackendDashboardStore {
    public func cloudPortableWrite(projectPath: String, value: NativeRPCValue, expecting: NativeRPCValue?, at: Double? = nil, requiringWriter: @Sendable () throws -> Void = {}) throws {
        let current = try load(projectPath: projectPath)
        let before: NativeRPCValue? = current.isNullish ? nil : current.removing("projectPath")
        guard CloudBrainRecordAdapter.equal(before, expecting) else { throw CloudFailure.versionChanged }
        try requiringWriter()
        try save(projectPath: projectPath, layout: value, editedAt: at ?? 0)
    }
    /// A reset that arrived from another Mac: placed here without announcing a new removal.
    public func cloudPortableRemove(projectPath: String, expecting: NativeRPCValue?, requiringWriter: @Sendable () throws -> Void = {}) throws {
        let current = try load(projectPath: projectPath)
        guard CloudBrainRecordAdapter.equal(current.isNullish ? nil : current.removing("projectPath"), expecting) else { throw CloudFailure.versionChanged }
        try requiringWriter()
        try clearing(projectPath: projectPath)
        BackendCloudPortableChanges.changed("dashboard-layouts")
    }
    public func cloudPortableEntries(projects: [BackendCloudBrainProjectRoot]) throws -> [String: NativeRPCValue] {
        var result: [String: NativeRPCValue] = [:]
        for project in projects {
            let value = try loadStamped(projectPath: project.path.path)
            if !value.isNullish {
                // A layout saved before edit times existed has no known age (0): it arrives where
                // missing and never overwrites a layout on another Mac.
                let at = value[Self.editedKey].number ?? 0
                result[project.projectId + "/" + project.rootId] = BackendCloudPortableRecords.entry(value.removing("projectPath").removing(Self.editedKey), at: at)
            }
        }
        return result
    }
}
