import Foundation
import CoreServices
import Darwin
import TerminalDeckNativeCore

public struct BackendRoutinesStoredRoutine: Sendable, Equatable {
    public let id: String, file: String, routine: BackendRoutinesRoutine?, warnings: [String], problems: [String]
    public var ok: Bool { routine != nil }
    public init(id: String, file: String, routine: BackendRoutinesRoutine, warnings: [String] = []) { self.id = id; self.file = file; self.routine = routine; self.warnings = warnings; problems = [] }
    public init(id: String, file: String, problems: [String]) { self.id = id; self.file = file; routine = nil; warnings = []; self.problems = problems }
    public var wire: NativeRPCValue {
        var fields: [(String, NativeRPCValue)] = [("ok", .bool(ok)), ("id", .string(id)), ("file", .string(file))]
        if let routine { fields += [("routine", routine.wire), ("warnings", .array(warnings.map(NativeRPCValue.string)))] }
        else { fields.append(("problems", .array(problems.map(NativeRPCValue.string)))) }
        return BackendRoutinesValues.object(fields)
    }
}

public struct BackendRoutinesTextResult: Sendable, Equatable {
    public let text: String?, file: String?, error: String?
    public var ok: Bool { error == nil }
    public init(text: String, file: String) { self.text = text; self.file = file; error = nil }
    public init(error: String) { text = nil; file = nil; self.error = error }
    public var wire: NativeRPCValue {
        if let error { return BackendRoutinesValues.object([("ok", .bool(false)), ("error", .string(error))]) }
        return BackendRoutinesValues.object([("ok", .bool(true)), ("text", .string(text ?? "")), ("file", .string(file ?? ""))])
    }
}

/// store.ts. The directory is the database; broken files stay visible.
public final class BackendRoutinesStore: @unchecked Sendable {
    public static let maxRoutines = 100, routineExtension = ".md"
    public let directory: URL
    public var dir: String { directory.path }
    private let lock = NSRecursiveLock()
    private var arrivalManagedRunnerAvailable = false
    private var arrivalNativeSpawnAvailable = false
    private var arrivalHistory: BackendRoutinesArrivalHistoryBinding?
    private var arrivalReports: BackendRoutines21Reports?
    private var arrivalExecutionProblem: @Sendable () -> Void = {}
    private var arrivalTasks: BackendRoutinesArrivalTaskOwner?
    private var arrivalExecutions: [String: BackendRoutinesArrivalExecution] = [:]
    private var arrivalPaths: BackendArrivalPaths?
    private var arrivalKeeper: BackendCloudVersionKeeper?
    private var arrivalScope: BackendArrivalB8OwnerScope?
    private let arrivalNotices = BackendArrivalB8Notices()
    private struct ArrivalClaim {
        let lease: BackendArrivalBackgroundLease
        let service: any BackendArrivalBackgroundLeasePort
        var activeProcesses = 0
        var runs = Set<String>()
        var uncertain = false
        var enabled = true
    }
    private var arrivalClaims: [String: ArrivalClaim] = [:]
    private var arrivalReleases: [String: Task<Void, Never>] = [:]
    private var watcher: EventStream?, debounce: DispatchWorkItem?, stopped = false
    private let watchQueue = DispatchQueue(label: "dev.terminaldeck.routines.folder", qos: .utility)
    private var snapshot: [String: Fingerprint] = [:]
    public init(directory: URL? = nil, userData: URL? = nil) {
        self.directory = directory ?? BackendRoutinesPaths.routinesDirFor(userData ?? BackendRoutinesPaths.userData)
    }
    public static func routinesDirFor(_ userData: URL) -> URL { BackendRoutinesPaths.routinesDirFor(userData) }
    public static func routineFilePath(_ dir: String, id: String) throws -> String {
        guard BackendRoutinesFormat.isValidId(id) else { throw NativeRPCError.invalidArguments("routines: `\(id)` is not a usable routine name") }
        return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(id + routineExtension).path
    }
    public func routineFilePath(_ id: String) throws -> String { try Self.routineFilePath(dir, id: id) }
    private func ensureDir() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    public func list() -> [BackendRoutinesStoredRoutine] {
        lock.lock(); defer { lock.unlock() }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [BackendRoutinesStoredRoutine] = []
        for name in names.sorted(by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) where name.hasSuffix(Self.routineExtension) {
            let id = String(name.dropLast(Self.routineExtension.count)), file = directory.appendingPathComponent(name).path
            if !BackendRoutinesFormat.isValidId(id) {
                out.append(.init(id: id, file: file, problems: ["`\(name)` is not a usable routine name. Use lowercase letters, digits and hyphens."])); continue
            }
            if out.count >= Self.maxRoutines {
                out.append(.init(id: id, file: file, problems: ["This folder holds more than \(Self.maxRoutines) routines, so this one was not loaded."])); continue
            }
            do {
                let value = try read(id)
                if value.problems == ["This routine is not in the current list."] { continue }
                out.append(value)
            }
            catch { out.append(.init(id: id, file: file, problems: ["This routine could not be read: \(error.localizedDescription)"])) }
        }
        return out
    }
    private func arrivalRawRoutine(_ id: String) throws -> BackendRoutinesRoutine? {
        let file = try routineFilePath(id)
        guard FileManager.default.fileExists(atPath: file) else { return nil }
        return BackendRoutinesFormat.parseRoutine(id, text: try readFile(URL(fileURLWithPath: file))).routine
    }
    private static func arrivalVisible(_ routine: BackendRoutinesRoutine) -> BackendRoutinesRoutine {
        var current = routine
        current.unknown[Self.arrivalKey] = nil
        current.unknown[Self.arrivalImported] = nil
        current.unknown[Self.arrivalDeleted] = nil
        current.unknownKeyOrder.removeAll { [Self.arrivalKey, Self.arrivalImported, Self.arrivalDeleted].contains($0) }
        return current
    }
    public func read(_ id: String) throws -> BackendRoutinesStoredRoutine {
        lock.lock(); defer { lock.unlock() }
        let file = try routineFilePath(id)
        let text: String
        do { text = try readFile(URL(fileURLWithPath: file)) }
        catch {
            let problem = (error as? NativeRPCError)?.code == "routine-size" ? error.localizedDescription : "This routine could not be read: \(error.localizedDescription)"
            return .init(id: id, file: file, problems: [problem])
        }
        let parsed = BackendRoutinesFormat.parseRoutine(id, text: text)
        if let routine = parsed.routine {
            if routine.unknown[Self.arrivalDeleted]?.first == "true" { return .init(id: id, file: file, problems: ["This routine is not in the current list."]) }
            return .init(id: id, file: file, routine: Self.arrivalVisible(routine), warnings: parsed.warnings)
        }
        return .init(id: id, file: file, problems: parsed.problems)
    }
    public func save(_ routine: BackendRoutinesRoutine) throws -> String {
        lock.lock(); defer { lock.unlock() }; try BackendArrivalB8AtomicFiles.requireSettled(directory); try ensureDir()
        let file = try routineFilePath(routine.id)
        var saved = routine
        let previous = try arrivalRawRoutine(routine.id)
        let migrated = try arrivalScope.map { try arrivalReceipt(routine, subject: $0.subject).migrated } ?? false
        saved.unknown[Self.arrivalKey] = nil
        saved.unknownKeyOrder.removeAll { $0 == Self.arrivalKey }
        if migrated || previous?.unknown[Self.arrivalImported]?.first == "true" {
            saved.unknown[Self.arrivalImported] = ["true"]
            if !saved.unknownKeyOrder.contains(Self.arrivalImported) { saved.unknownKeyOrder.append(Self.arrivalImported) }
        }
        try BackendAccountFiles.writeAtomic(Data(BackendRoutinesFormat.serializeRoutine(saved).utf8), to: URL(fileURLWithPath: file))
        arrivalNotices.yield("background")
        if !routine.enabled { arrivalClaims[routine.id]?.enabled = false; arrivalReleaseIfExited(routine.id) }
        return file
    }
    public func readText(_ id: String) -> BackendRoutinesTextResult {
        lock.lock(); defer { lock.unlock() }
        do {
            let file = try routineFilePath(id), text = try readFile(URL(fileURLWithPath: file))
            if BackendRoutinesFormat.parseRoutine(id, text: text).routine?.unknown[Self.arrivalDeleted]?.first == "true" {
                return .init(error: "This routine is not in the current list.")
            }
            var inHeader = true
            let visible = text.components(separatedBy: "\n").filter { line in
                if line.trimmingCharacters(in: .whitespaces) == "---" { inHeader = false }
                return !inHeader || ![Self.arrivalKey, Self.arrivalImported, Self.arrivalDeleted].contains(where: { line.hasPrefix($0 + ":") })
            }.joined(separator: "\n")
            return .init(text: visible, file: file)
        }
        catch { return .init(error: error.localizedDescription) }
    }
    public func saveText(_ id: String, text: String) throws -> String {
        lock.lock(); defer { lock.unlock() }; try BackendArrivalB8AtomicFiles.requireSettled(directory); try ensureDir()
        let file = try routineFilePath(id)
        // The app-owned custody marker survives a raw-text edit; the person's prose is unchanged.
        var written = text
        let migrated = try arrivalScope.map { try BackendArrivalB8Keep.head(arrivalKeeper, kind: "background",
          id: "routine-" + id, subject: $0.subject)?.migrated == true } ?? false
        if try migrated || arrivalRawRoutine(id)?.unknown[Self.arrivalImported]?.first == "true" {
            var lines = text.components(separatedBy: "\n")
            let divider = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "---" } ?? lines.endIndex
            for index in (0..<divider).reversed() where lines[index].hasPrefix(Self.arrivalKey + ":") || lines[index].hasPrefix(Self.arrivalImported + ":") { lines.remove(at: index) }
            let insertion = lines.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "---" } ?? lines.endIndex
            lines.insert(Self.arrivalImported + ": true", at: insertion)
            written = lines.joined(separator: "\n")
        }
        try BackendAccountFiles.writeAtomic(Data(written.utf8), to: URL(fileURLWithPath: file))
        arrivalNotices.yield("background")
        return file
    }
    public func remove(_ id: String) throws -> Bool {
        lock.lock(); defer { lock.unlock() }; let file = try routineFilePath(id)
        // Node rmSync without recursive removes a file/symlink and refuses a
        // directory. FileManager.removeItem would recursively erase a .md dir.
        return Darwin.unlink(file) == 0
    }
    private func readFile(_ file: URL) throws -> String {
        var info = stat()
        guard stat(file.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        if info.st_size > BackendRoutinesFormat.maxFileBytes {
            throw NativeRPCError(code: "routine-size", message: "This file is larger than \(BackendRoutinesFormat.maxFileBytes) bytes.")
        }
        return String(decoding: try Data(contentsOf: file), as: UTF8.self)
    }
    public func startWatching(onChange: @escaping @Sendable () -> Void, debounceMs: Double = 150) throws {
        lock.lock(); defer { lock.unlock() }
        if watcher != nil || stopped { return }
        try ensureDir(); snapshot = folderSnapshot()
        watcher = try EventStream(path: dir, queue: watchQueue) { [weak self] in
            self?.folderChanged(onChange: onChange, debounceMs: debounceMs)
        }
    }
    private func folderChanged(onChange: @escaping @Sendable () -> Void, debounceMs: Double) {
        lock.lock(); defer { lock.unlock() }; guard !stopped else { return }
        let next = folderSnapshot(); guard next != snapshot else { return }; snapshot = next
        arrivalNotices.yield("background")
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }; self.lock.lock(); defer { self.lock.unlock() }
            guard !self.stopped else { return }; self.debounce = nil; onChange()
        }
        debounce = work; watchQueue.asyncAfter(deadline: .now() + max(0, debounceMs) / 1_000, execute: work)
    }
    public func stop() {
        lock.lock(); stopped = true; debounce?.cancel(); debounce = nil
        let old = watcher; watcher = nil; lock.unlock(); old?.stop()
    }
    private struct Fingerprint: Equatable { let size: Int64, modified: Double, inode: UInt64 }
    private func folderSnapshot() -> [String: Fingerprint] {
        var result: [String: Fingerprint] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
            guard let info = try? FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path),
                  info[.type] as? FileAttributeType != .typeDirectory else { continue }
            result[name] = .init(size: (info[.size] as? NSNumber)?.int64Value ?? 0,
                modified: (info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                inode: (info[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        }
        return result
    }
    private final class EventBox: @unchecked Sendable {
        let event: @Sendable () -> Void
        init(_ event: @escaping @Sendable () -> Void) { self.event = event }
    }
    private final class EventStream: @unchecked Sendable {
        private var stream: FSEventStreamRef?
        private let box: EventBox
        init(path: String, queue: DispatchQueue, event: @escaping @Sendable () -> Void) throws {
            box = EventBox(event)
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { pointer in guard let pointer else { return nil }; _ = Unmanaged<EventBox>.fromOpaque(pointer).retain(); return pointer },
                release: { pointer in if let pointer { Unmanaged<EventBox>.fromOpaque(pointer).release() } }, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
                if let info { Unmanaged<EventBox>.fromOpaque(info).takeUnretainedValue().event() }
            }
            guard let reference = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, [path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.05,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)) else {
                throw NativeRPCError(code: "routine-watch-unavailable", message: "[routines] the routines folder could not be watched: the native event stream could not be created")
            }
            stream = reference; FSEventStreamSetDispatchQueue(reference, queue)
            guard FSEventStreamStart(reference) else { stop(); throw NativeRPCError(code: "routine-watch-unavailable", message: "[routines] the routines folder could not be watched: the native event stream could not be started") }
        }
        func stop() { guard let reference = stream else { return }; stream = nil; FSEventStreamStop(reference); FSEventStreamInvalidate(reference); FSEventStreamRelease(reference) }
        deinit { stop() }
    }
    deinit { watcher?.stop(); debounce?.cancel() }
}


extension BackendRoutinesStore {
  /// Complete, pinned and non-mutating. The UI's cap and unreadable-as-empty convention are not coverage.
  public func arrivalB8List() throws -> [BackendRoutinesStoredRoutine] {
    try lock.withLock {
      guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
      try BackendArrivalB8AtomicFiles.requireSettled(directory)
      guard FileManager.default.fileExists(atPath: dir) else { return [] }
      let names = try FileManager.default.contentsOfDirectory(atPath: dir).sorted()
      var rows: [BackendRoutinesStoredRoutine] = []
      var originals: [String: Data] = [:]
      for name in names where name.hasSuffix(Self.routineExtension) {
        let id = String(name.dropLast(Self.routineExtension.count))
        guard BackendRoutinesFormat.isValidId(id) else { throw BackendArrivalB8Failure.incompleteInventory }
        let file = directory.appendingPathComponent(name)
        guard try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
          try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw BackendArrivalB8Failure.incompleteInventory }
        let bytes = try Data(contentsOf: file)
        originals[name] = bytes
        let parsed = BackendRoutinesFormat.parseRoutine(id, text: String(decoding: bytes, as: UTF8.self))
        guard let routine = parsed.routine else { throw BackendArrivalB8Failure.incompleteInventory }
        if routine.unknown[Self.arrivalDeleted]?.first == "true" { continue }
        rows.append(.init(id: id, file: file.path, routine: routine, warnings: parsed.warnings))
      }
      guard try FileManager.default.contentsOfDirectory(atPath: dir).sorted() == names else { throw BackendArrivalB8Failure.changed }
      for (name, original) in originals {
        guard try Data(contentsOf: directory.appendingPathComponent(name)) == original else { throw BackendArrivalB8Failure.changed }
      }
      return rows
    }
  }

}


extension BackendRoutinesStore {
  private static let arrivalKey = "arrival-b8"
  private static let arrivalImported = "arrival-b8-imported"
  private static let arrivalDeleted = "arrival-b8-deleted"
  public func arrivalB8Bind(_ scope: BackendArrivalB8OwnerScope) throws {
    try lock.withLock {
      try scope.fence.withMutation {
        arrivalKeeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
        _ = try arrivalKeeper?.database()
        try BackendArrivalB8AtomicFiles.recover(directory: directory, subject: scope.subject,
          applyHeads: { try arrivalApplyHeads($0, subject: scope.subject) })
        arrivalScope = scope
      }
    }
  }
  private func arrivalReceipt(_ routine: BackendRoutinesRoutine, subject: String) throws -> BackendArrivalB8Records {
    try BackendArrivalB8Keep.head(arrivalKeeper, kind: "background", id: "routine-" + routine.id, subject: subject) ?? .init()
  }
  private func arrivalWithReceipt(_ routine: BackendRoutinesRoutine, records: BackendArrivalB8Records,
    subject: String, imported: Bool, deferHead: Bool = false) throws -> BackendRoutinesRoutine {
    var next = Self.arrivalVisible(routine)
    var records = records
    records.migrated = records.migrated || imported
    try BackendArrivalB8Keep.retain(records, keeper: arrivalKeeper)
    if !deferHead { try BackendArrivalB8Keep.saveHead(records, keeper: arrivalKeeper, kind: "background", id: "routine-" + routine.id, subject: subject) }
    if records.migrated {
      next.unknown[Self.arrivalImported] = ["true"]
      next.unknownKeyOrder.append(Self.arrivalImported)
    }
    if routine.unknown[Self.arrivalDeleted]?.first == "true" {
      next.unknown[Self.arrivalDeleted] = ["true"]
      next.unknownKeyOrder.append(Self.arrivalDeleted)
    }
    return next
  }
  private func arrivalApplyHeads(_ heads: [String: BackendArrivalB8Records], subject: String) throws {
    for (id, records) in heads {
      try BackendArrivalB8Keep.saveHead(records, keeper: arrivalKeeper, kind: "background", id: "routine-" + id, subject: subject)
    }
  }
  public func arrivalB8Definitions(paths: BackendArrivalPaths) throws -> [BackendArrivalBackgroundDefinition] {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      arrivalPaths = paths
      let all = try arrivalB8List()
      let heads = try BackendArrivalB8Keep.heads(arrivalKeeper, kind: "background", subject: scope.subject)
      if !FileManager.default.fileExists(atPath: dir), !heads.isEmpty { throw BackendArrivalB8Failure.ownerUnavailable }
      let present = Set(all.map(\.id))
      try scope.fence.withMutation {
        for (id, stored) in heads where id.hasPrefix("routine-") && !present.contains(String(id.dropFirst("routine-".count))) {
          var head = stored
          if let entry = head.active.values.first, head.bins[BackendArrivalB8Records.key(entry)] == nil {
            let key = BackendArrivalB8Records.key(entry)
            if head.marks[key] == nil {
              head.marks[key] = .init(place: key, mark: .notOnThisMac, at: CloudSyncBytes.now())
              try BackendArrivalB8Keep.saveHead(head, keeper: arrivalKeeper, kind: "background", id: id, subject: scope.subject)
            }
          }
        }
      }
      return try all.map { row in try scope.fence.withMutation {
        guard var routine = row.routine else { throw BackendArrivalB8Failure.incompleteInventory }
        let original = try arrivalRawRoutine(routine.id) ?? routine
        var receipts = try arrivalReceipt(routine, subject: scope.subject)
        receipts.migrated = receipts.migrated || original.unknown[Self.arrivalImported]?.first == "true"
        let itemKey = "background:routine-" + routine.id
        if receipts.marks[itemKey]?.mark == .notOnThisMac { receipts.marks[itemKey] = nil }
        routine.unknown[Self.arrivalKey] = nil
        routine.unknown[Self.arrivalImported] = nil
        routine.unknown[Self.arrivalDeleted] = nil
        routine.unknownKeyOrder.removeAll { $0 == Self.arrivalKey || $0 == Self.arrivalImported || $0 == Self.arrivalDeleted }
        let portable = try paths.export(routine.folder)
        var wire = routine.wire.removing("folder")
        // A stopped imported definition is an inert projection of its original desired enabled state.
        if receipts.migrated, !routine.enabled,
          let held = receipts.active["background:routine-" + routine.id],
          let desired = held.payload.raw["schedule"]["routine"]["enabled"].bool {
          wire = wire.setting("enabled", .bool(desired))
        }
        let definition = try BackendArrivalBackgroundDefinition(itemId: "routine-" + routine.id, name: routine.name,
          platform: "macos", program: ToolRef(toolId: "routines"), args: [], cwd: portable,
          schedule: CloudValue(.object([.init("owner", .string("routine")), .init("routine", wire)])))
        let entry = try receipts.admit(kind: "background", id: definition.itemId,
          value: BackendArrivalB8Records.payload(definition), device: scope.device, epoch: scope.epoch, at: CloudSyncBytes.now(),
          original: BackendArrivalB8Keep.original(arrivalKeeper, kind: "background", id: definition.itemId,
            payload: BackendArrivalB8Records.payload(definition)))
        if let held = arrivalClaims[routine.id], held.lease.definitionHash != entry.rawSha256 {
          arrivalClaims[routine.id]?.enabled = false
          arrivalReleaseIfExited(routine.id)
        }
        let updated = try arrivalWithReceipt(original, records: receipts, subject: scope.subject,
          imported: receipts.migrated)
        if updated != original { _ = try save(updated) }
        guard entry.rawSha256 == BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition)) else { throw BackendArrivalB8Failure.changed }
        return definition
      } }
    }
  }
  public func arrivalB8Revision(_ record: BackendArrivalDefinitionSource.Record) throws -> BackendArrivalDefinitionSource.Revision {
    try lock.withLock {
      guard let scope = arrivalScope, record.recordId.hasPrefix("routine-"),
        let routine = try arrivalRawRoutine(String(record.recordId.dropFirst("routine-".count))) else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try arrivalReceipt(routine, subject: scope.subject).revision(record)
    }
  }
  public func arrivalB8Apply(_ entry: ArrivalEntry, paths: BackendArrivalPaths,
    fence: BackendArrivalW6Background.Fence) throws -> ArrivalPlacementReceipt {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      let definition = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: CloudWire.canonical(entry.payload))
      guard entry.kind == "background", definition.itemId == entry.recordId,
        definition.schedule?.raw["owner"].string == "routine",
        let id = definition.schedule?.raw["routine"]["id"].string, definition.itemId == "routine-" + id else { throw ArrivalFailure.invalidWire }
      let captured = definition.schedule?.raw["routine"] ?? .null
      let (draft, triggers) = try Self.arrivalB8Draft(captured, folder: try paths.project(definition.cwd))
      guard var routine = BackendRoutinesFormat.routineFromDraft(id, draft: draft).routine,
        routine.triggers == triggers else { throw ArrivalFailure.invalidWire }
      routine.projectIdInferred = definition.schedule?.raw["routine"]["projectIdInferred"].bool == true
      // Exactness: apart from the local folder and the deliberate stop, the rebuilt routine must re-encode to the
      // captured definition byte for byte. A field the draft reader cannot carry is refused, never dropped.
      // Compared as canonical bytes: the captured object arrives key-sorted (CloudValue decoding), the rebuilt
      // wire is in field order, and NativeRPCValue equality is order-sensitive.
      guard try CloudWire.canonical(CloudValue(routine.wire.removing("folder").removing("enabled")))
        == CloudWire.canonical(CloudValue(captured.removing("enabled"))) else {
        throw ArrivalFailure.invalidWire
      }
      let existing = try arrivalRawRoutine(id)
      var receipts = try existing.map { try arrivalReceipt($0, subject: scope.subject) } ?? .init()
      return try fence.withMutation {
        guard scope.fence.account === fence.account, try scope.required("background"), receipts.disposition(entry) == .required,
          arrivalClaims[id] == nil else { throw BackendArrivalB8Failure.changed }
        let won = try receipts.adopt(entry)
        receipts.migrated = true
        if !won {
          try BackendArrivalB8Keep.retain(receipts, keeper: arrivalKeeper)
          try BackendArrivalB8Keep.saveHead(receipts, keeper: arrivalKeeper, kind: "background", id: entry.recordId, subject: scope.subject)
          throw BackendArrivalB8Failure.changed
        }
        routine = try arrivalWithReceipt(routine, records: receipts, subject: scope.subject, imported: true, deferHead: true)
        let file = URL(fileURLWithPath: try routineFilePath(id))
        let before = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        try BackendArrivalB8AtomicFiles.commit([.init(name: file.lastPathComponent, before: before,
          after: Data(BackendRoutinesFormat.serializeRoutine(routine).utf8))], directory: directory,
          subject: scope.subject, heads: [id: receipts], applyHeads: { try arrivalApplyHeads($0, subject: scope.subject) })
        guard try arrivalRawRoutine(id) == routine else { throw CloudFailure.checksumMismatch }
        arrivalPaths = paths
        arrivalNotices.yield("background")
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
      }
    }
  }
  public func arrivalB8Activate(_ definition: BackendArrivalBackgroundDefinition, request: String,
    claims: any BackendArrivalBackgroundLeasePort) async throws -> BackendArrivalBackground.Outcome {
    // The compatible five-field port cannot authorize imported execution: it has no expiry or fence.
    // Enabled native composition calls arrivalRestoreV2 with the coordinator's already acquired permit.
    guard definition.schedule?.raw["owner"].string == "routine" else { throw BackendArrivalB8Failure.changed }
    return .waiting(.ownershipUnavailable)
  }
  public func arrivalB8Permit(_ request: BackendRoutinesRunRequest) async throws -> BackendArrivalB8RoutinePermit? {
    try lock.withLock {
      guard let current = try arrivalRawRoutine(request.routine.id),
        current.unknown[Self.arrivalDeleted]?.first != "true" else { throw BackendArrivalB8Failure.changed }
      let migrated: Bool
      if let scope = arrivalScope { migrated = try arrivalReceipt(current, subject: scope.subject).migrated }
      else { migrated = current.unknown[Self.arrivalImported]?.first == "true" }
      guard !migrated, current.unknown[Self.arrivalImported]?.first != "true" else { throw BackendArrivalB8Failure.accountClaimUnavailable }
      return nil
    }
  }
  private func arrivalReleaseIfExited(_ id: String) {
    guard let held = arrivalClaims[id], !held.enabled, held.activeProcesses == 0, arrivalReleases[id] == nil else { return }
    arrivalReleases[id] = Task { [weak self] in
      do {
        try await held.service.release(held.lease)
        self?.lock.withLock {
          if self?.arrivalClaims[id]?.lease == held.lease { self?.arrivalClaims[id] = nil }
          self?.arrivalReleases[id] = nil
        }
      } catch { self?.lock.withLock { self?.arrivalReleases[id] = nil } }
    }
  }
  public func arrivalB8Changes() -> AsyncStream<String> { arrivalNotices.stream() }
}

extension BackendRoutinesStore: BackendArrivalB8DeleteOwner {
  private func arrivalB8AllReceipts() throws -> (rows: [String: BackendRoutinesRoutine], records: BackendArrivalB8Records) {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    try BackendArrivalB8AtomicFiles.requireSettled(directory)
    guard FileManager.default.fileExists(atPath: dir) else {
      guard try BackendArrivalB8Keep.heads(arrivalKeeper, kind: "background", subject: scope.subject).isEmpty else { throw BackendArrivalB8Failure.ownerUnavailable }
      return ([:], .init())
    }
    var rows: [String: BackendRoutinesRoutine] = [:]
    var records = BackendArrivalB8Records()
    let heads = try BackendArrivalB8Keep.heads(arrivalKeeper, kind: "background", subject: scope.subject)
    for head in heads.values { try records.merge(head) }
    for name in try FileManager.default.contentsOfDirectory(atPath: dir).sorted() where name.hasSuffix(Self.routineExtension) {
      let id = String(name.dropLast(Self.routineExtension.count))
      guard BackendRoutinesFormat.isValidId(id),
        let routine = BackendRoutinesFormat.parseRoutine(id, text: try readFile(directory.appendingPathComponent(name))).routine else {
        throw BackendArrivalB8Failure.incompleteInventory
      }
      rows[id] = routine
      if heads["routine-" + id] == nil { try records.merge(arrivalReceipt(routine, subject: scope.subject)) }
    }
    return (rows, records)
  }
  private func arrivalB8PerformDefinitions(_ action: BackendArrivalW8Delete.OwnerAction) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    let (rows, original) = try arrivalB8AllReceipts()
    var next = original
    let answer: BackendArrivalW8Delete.OwnerAnswer
    if case .useVersion(let id, let version) = action {
      _ = try next.selectVersion(id, version: version, device: scope.device, epoch: scope.epoch)
      answer = .done
    } else { answer = try next.perform(action, device: scope.device, epoch: scope.epoch) }
    switch action { case .pending, .notHere, .binGroups: return answer; default: break }
    var writes: [BackendArrivalB8AtomicFiles.Write] = []
    var disabled: [String] = []
    var heads: [String: BackendArrivalB8Records] = [:]
    let heldHeads = try BackendArrivalB8Keep.heads(arrivalKeeper, kind: "background", subject: scope.subject)
    let ids = Set(rows.keys).union(heldHeads.keys.filter { $0.hasPrefix("routine-") }.map { String($0.dropFirst("routine-".count)) })
    for id in ids.sorted() {
      let before: BackendArrivalB8Records
      var previous: BackendRoutinesRoutine
      if let row = rows[id] { previous = row; before = try arrivalReceipt(row, subject: scope.subject) }
      else {
        before = heldHeads["routine-" + id] ?? .init()
        guard let entry = before.active.values.first ?? before.bins.values.first?.entry, let paths = arrivalPaths else { continue }
        let definition = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: CloudWire.canonical(entry.payload))
        let draft = try Self.arrivalB8Draft(definition.schedule?.raw["routine"] ?? .null, folder: try paths.project(definition.cwd)).draft
        guard var row = BackendRoutinesFormat.routineFromDraft(id, draft: draft).routine else { throw ArrivalFailure.invalidWire }
        row.projectIdInferred = definition.schedule?.raw["routine"]["projectIdInferred"].bool == true
        previous = row
      }
      guard !before.keys.isEmpty else { continue }
      let records = next.scoped(to: before.keys)
      if records == before { continue }
      var projected = previous
      if records.active == before.active {
        projected = previous
      } else if let entry = records.active.values.first {
        let definition = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: CloudWire.canonical(entry.payload))
        guard definition.schedule?.raw["owner"].string == "routine", let paths = arrivalPaths else {
          throw BackendArrivalB8Failure.ownerUnavailable
        }
        let draft = try Self.arrivalB8Draft(definition.schedule?.raw["routine"] ?? .null, folder: try paths.project(definition.cwd)).draft
        guard var routine = BackendRoutinesFormat.routineFromDraft(id, draft: draft).routine else { throw ArrivalFailure.invalidWire }
        routine.projectIdInferred = definition.schedule?.raw["routine"]["projectIdInferred"].bool == true
        projected = routine
        projected.unknown[Self.arrivalKey] = previous.unknown[Self.arrivalKey]
        projected.unknown[Self.arrivalDeleted] = nil
      } else {
        projected.enabled = false
        projected.unknown[Self.arrivalDeleted] = ["true"]
        if !projected.unknownKeyOrder.contains(Self.arrivalDeleted) { projected.unknownKeyOrder.append(Self.arrivalDeleted) }
      }
      projected = try arrivalWithReceipt(projected, records: records, subject: scope.subject,
        imported: records.migrated, deferHead: true)
      heads[id] = records
      let file = URL(fileURLWithPath: try routineFilePath(id))
      writes.append(.init(name: file.lastPathComponent, before: FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil,
        after: Data(BackendRoutinesFormat.serializeRoutine(projected).utf8)))
      if !projected.enabled { disabled.append(id) }
    }
    if !writes.isEmpty {
      try BackendArrivalB8AtomicFiles.commit(writes, directory: directory, subject: scope.subject, heads: heads,
        applyHeads: { try arrivalApplyHeads($0, subject: scope.subject) })
    }
    for id in disabled { arrivalClaims[id]?.enabled = false; arrivalReleaseIfExited(id) }
    arrivalNotices.yield("background")
    return answer
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try scope.withMutation(lease, kind: "background") { try arrivalB8PerformDefinitions(action) }
    }
  }
  func arrivalB8Legacy(_ action: BackendArrivalW8Delete.OwnerAction) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try scope.fence.withMutation { try arrivalB8PerformDefinitions(action) }
    }
  }
  func arrivalB8Current(_ items: [CloudDeleteItem]) async throws -> [ArrivalEntry] {
    try lock.withLock {
      let records = try arrivalB8AllReceipts().records
      return try items.map { item in
        guard let entry = records.active[item.id] else { throw BackendArrivalB8Failure.changed }
        return entry
      }
    }
  }
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    guard entry.kind == "background", entry.recordId.hasPrefix("routine-") else { return nil }
    return BackendArrivalB8Records.item(entry)
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try scope.withMutation(lease, kind: "background") { try arrivalB8AllReceipts().records.marks[BackendArrivalB8Records.key(entry)] }
    }
  }
  public func arrivalB8Contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) throws -> [BackendCloudContents.Item] { try lock.withLock { try arrivalB8AllReceipts().records.contents(deviceNames: deviceNames, projectNames: projectNames) } }
  public func arrivalB8Open(_ id: String, version: String?) throws -> Data? {
    try lock.withLock { try arrivalB8AllReceipts().records.original(id, version: version).map { try CloudWire.canonical($0.payload) } }
  }
  public func arrivalB8Use(_ id: String, version: String, fence: BackendArrivalW6Background.Fence) throws {
    try lock.withLock {
      guard arrivalScope?.fence.account === fence.account else { throw CancellationError() }
      _ = try fence.withMutation { try arrivalB8PerformDefinitions(.useVersion(id, version)) }
    }
  }
}

extension BackendRoutinesStore {
  public func arrivalB8ReadDefinitions(paths: BackendArrivalPaths, projects: Set<String>? = nil,
    folders: [String]? = nil) throws -> [BackendArrivalBackgroundDefinition] {
    try lock.withLock {
      try arrivalB8List().filter { row in
        guard let routine = row.routine else { return true }
        if let projects, !projects.contains(routine.projectID) { return false }
        if let folders {
          let path = try paths.project(paths.export(routine.folder))
          if !folders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
        }
        return true
      }.map { row in
        guard var routine = row.routine else { throw BackendArrivalB8Failure.incompleteInventory }
        routine.unknown[Self.arrivalKey] = nil
        routine.unknown[Self.arrivalImported] = nil
        routine.unknown[Self.arrivalDeleted] = nil
        routine.unknownKeyOrder.removeAll { [Self.arrivalKey, Self.arrivalImported, Self.arrivalDeleted].contains($0) }
        return try .init(itemId: "routine-" + routine.id, name: routine.name, platform: "macos",
          program: ToolRef(toolId: "routines"), args: [], cwd: paths.export(routine.folder),
          schedule: CloudValue(.object([.init("owner", .string("routine")), .init("routine", routine.wire.removing("folder"))])))
      }
    }
  }
}

extension BackendRoutinesStore {
  public func arrivalB8Mark(_ entry: ArrivalEntry) throws -> CloudDeleteMark? {
    try lock.withLock {
      guard let scope = arrivalScope, let id = entry.payload.raw["schedule"]["routine"]["id"].string,
        let routine = try arrivalRawRoutine(id) else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try arrivalReceipt(routine, subject: scope.subject).marks[BackendArrivalB8Records.key(entry)]
    }
  }
}

extension BackendRoutinesStore {
  public func arrivalB8Catalog(_ index: ArrivalVerifiedIndex, fence: BackendArrivalW6Background.Fence) throws {
    try lock.withLock {
      guard arrivalScope?.fence.account === fence.account, let subject = arrivalScope?.subject else { throw CancellationError() }
      try fence.withMutation {
        try BackendArrivalB8Keep.rememberVerified(index, keeper: arrivalKeeper, subject: subject,
          accepts: { entry in entry.kind == "background" && entry.recordId.hasPrefix("routine-") })
      }
    }
  }
}

extension BackendRoutinesStore {
  /// Only the actual service assembly selects this after resolving its original launch primitive.
  func arrivalB8SetNativeSpawnAvailable(_ available: Bool) { lock.withLock { arrivalNativeSpawnAvailable = available } }
}

extension BackendRoutinesStore {
  /// The captured routine wire (`BackendRoutinesRoutine.wire`) rewritten into the draft reader's own field names:
  /// the wire says `triggers`, `folder`, `quietForMs`, `expectEveryMs`; `routineFromDraft` reads `when`, `in`,
  /// `quietFor`, `expectEvery`. The local folder replaces the captured one and the routine arrives stopped.
  /// Callers that need exactness re-encode the result and compare; nothing here approximates silently.
  static func arrivalB8Draft(_ captured: NativeRPCValue, folder: String) throws -> (draft: NativeRPCValue, triggers: [BackendRoutinesTrigger]) {
    let triggers = try arrivalB8Triggers(captured["triggers"])
    var draft = captured.removing("triggers").removing("folder").removing("quietForMs").removing("expectEveryMs")
      .setting("when", .array(triggers.map { .string(BackendRoutinesFormat.serializeTrigger($0)) }))
      .setting("in", .string(folder)).setting("enabled", .bool(false))
    // `agentId` on the wire is derived: it reads "@hoot" when the routine has no `agent-id:` line at all. Fed back,
    // the draft reader would write that default as an explicit header. The explicit header, when there is one,
    // travels in `unknown` (in its own place), so the agent is taken from there only; the exactness check refuses
    // a wire whose `agentId` disagrees with it.
    draft = draft.removing("agentId")
    if let quiet = captured["quietForMs"].number { draft = draft.setting("quietFor", .string(BackendRoutinesFormat.serializeDuration(quiet))) }
    if let every = captured["expectEveryMs"].number { draft = draft.setting("expectEvery", .string(BackendRoutinesFormat.serializeDuration(every))) }
    return (draft, triggers)
  }
  /// Exact inverse of `BackendRoutinesTrigger.wire`. Anything that does not re-encode to the same bytes is refused,
  /// so an imported routine never gains, loses or approximates a trigger.
  static func arrivalB8Triggers(_ value: NativeRPCValue) throws -> [BackendRoutinesTrigger] {
    guard let items = value.elements else { throw ArrivalFailure.invalidWire }
    return try items.map { item in
      let trigger: BackendRoutinesTrigger
      switch item["kind"].string {
      case "session-finished": trigger = .sessionFinished
      case "session-failed": trigger = .sessionFailed
      case "task-created": trigger = .taskCreated
      case "task-finished": trigger = .taskFinished
      case "git-change": trigger = .gitChange
      case "manual": trigger = .manual
      case "session-idle":
        guard let after = item["afterMs"].number else { throw ArrivalFailure.invalidWire }
        trigger = .sessionIdle(afterMs: after)
      case "alert": trigger = .alert(severity: item["severity"].string, alertKind: item["alertKind"].string)
      case "file-change":
        guard let glob = item["glob"].string else { throw ArrivalFailure.invalidWire }
        trigger = .fileChange(glob: glob)
      case "schedule":
        let schedule = item["schedule"]
        switch schedule["kind"].string {
        case "every":
          guard let interval = schedule["intervalMs"].number else { throw ArrivalFailure.invalidWire }
          trigger = .schedule(.every(intervalMs: interval))
        case "at":
          guard let minutes = schedule["minutes"].number, let whole = Int(exactly: minutes) else { throw ArrivalFailure.invalidWire }
          var days: [Int]?
          if !schedule["days"].isNullish {
            guard let list = schedule["days"].elements else { throw ArrivalFailure.invalidWire }
            days = try list.map { day in
              guard let number = day.number, let value = Int(exactly: number) else { throw ArrivalFailure.invalidWire }
              return value
            }
          }
          trigger = .schedule(.at(minutes: whole, days: days))
        default: throw ArrivalFailure.invalidWire
        }
      default: throw ArrivalFailure.invalidWire
      }
      guard trigger.wire == item else { throw ArrivalFailure.invalidWire }
      return trigger
    }
  }
}

extension BackendRoutinesStore {
  func arrivalSetReports(_ reports: BackendRoutines21Reports, problem: @escaping @Sendable () -> Void) {
    lock.withLock { arrivalReports = reports; arrivalExecutionProblem = problem }
  }
  func arrivalBindTasks(_ tasks: BackendRoutinesArrivalTaskOwner?) { lock.withLock { arrivalTasks = tasks } }
  func arrivalSetManagedRunnerAvailable(_ available: Bool) { lock.withLock { arrivalManagedRunnerAvailable = available } }

  func arrivalActivateV2(_ definition: BackendArrivalBackgroundDefinition, request: String,
    lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit) throws -> BackendRoutinesArrivalExecution {
    let authority: any BackendArrivalBackgroundLaunchPermit = try lock.withLock {
      guard !stopped, arrivalManagedRunnerAvailable, arrivalScope != nil, arrivalTasks != nil, arrivalPaths != nil else {
        throw BackendArrivalB8Failure.ownerUnavailable
      }
      if let id = definition.schedule?.raw["routine"]["id"].string,
        let held = arrivalExecutions[id], held.lease == lease, held.entry.versionId == request { return held.permit }
      return permit
    }
    return try authority.withLaunch { try lock.withLock {
      guard !stopped, arrivalManagedRunnerAvailable, let scope = arrivalScope, let tasks = arrivalTasks, let paths = arrivalPaths else {
        throw BackendArrivalB8Failure.ownerUnavailable
      }
      try definition.validate()
      guard let id = definition.schedule?.raw["routine"]["id"].string,
        definition.itemId == "routine-" + id, definition.program.toolId == "routines",
        lease.itemId == definition.itemId, lease.deviceId == scope.device,
        UUID(uuidString: lease.leaseId) != nil, UUID(uuidString: lease.requestId) != nil,
        !lease.fence.isEmpty, lease.fence.first != "0", lease.fence.allSatisfy({ $0.isASCII && $0.isNumber }),
        lease.definitionHash == BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition)),
        let routine = try arrivalRawRoutine(id),
        let entry = try arrivalReceipt(routine, subject: scope.subject).active["background:" + definition.itemId],
        entry.removed == nil, entry.versionId == request, entry.rawSha256 == lease.definitionHash,
        entry.payload == (try BackendArrivalB8Records.payload(definition)),
        try paths.project(definition.cwd) == routine.folder else { throw BackendArrivalB8Failure.changed }
      if let held = arrivalExecutions[id] {
        guard held.lease == lease, held.entry == entry else { throw BackendArrivalB8Failure.busy }
        try held.check()
        return held
      }
      guard arrivalClaims[id] == nil else { throw BackendArrivalB8Failure.busy }
      let execution = BackendRoutinesArrivalExecution(lease: lease, permit: authority, entry: entry,
        scope: scope, store: self, tasks: tasks, reports: arrivalReports, problem: arrivalExecutionProblem)
      return try scope.fence.withMutation {
          guard try scope.required("background"), arrivalScope?.subject == scope.subject else { throw CancellationError() }
          var enabled = routine
          enabled.enabled = true
          enabled.unknown[Self.arrivalImported] = ["true"]
          if !enabled.unknownKeyOrder.contains(Self.arrivalImported) { enabled.unknownKeyOrder.append(Self.arrivalImported) }
          _ = try save(enabled)
          arrivalExecutions[id] = execution
          return execution
      }
    } }
  }
  func arrivalExecution(_ request: BackendRoutinesRunRequest) throws -> BackendRoutinesArrivalExecution? {
    try lock.withLock {
      guard let held = arrivalExecutions[request.routine.id] else { return nil }
      try arrivalWithExecution(held, request: request) {}
      return held
    }
  }
  func arrivalWithExecution<T>(_ execution: BackendRoutinesArrivalExecution, request: BackendRoutinesRunRequest,
    _ operation: () throws -> T) throws -> T {
    try lock.withLock {
      try execution.check()
      return try execution.scope.fence.withMutation {
        guard !stopped, !request.cancellation.isCancelled,
          arrivalScope?.subject == execution.scope.subject,
          arrivalScope?.fence.account === execution.scope.fence.account,
          arrivalExecutions[request.routine.id] === execution,
          try execution.scope.required("background"),
          let current = try arrivalRawRoutine(request.routine.id), current.enabled,
          Self.arrivalVisible(current) == request.routine,
          try arrivalReceipt(current, subject: execution.scope.subject).disposition(execution.entry) == .required,
          try arrivalReceipt(current, subject: execution.scope.subject).active[BackendArrivalB8Records.key(execution.entry)] == execution.entry,
          let paths = arrivalPaths,
          CloudValue(Self.arrivalVisible(current).wire.removing("folder")) == CloudValue(execution.entry.payload.raw["schedule"]["routine"]),
          try paths.export(current.folder) == JSONDecoder().decode(BackendArrivalBackgroundDefinition.self,
            from: CloudWire.canonical(execution.entry.payload)).cwd else {
          throw BackendArrivalB8Failure.changed
        }
        return try operation()
      }
    }
  }
  func arrivalFinishV2(_ execution: BackendRoutinesArrivalExecution) throws {
    try lock.withLock {
      guard let id = execution.entry.payload.raw["schedule"]["routine"]["id"].string,
        arrivalExecutions[id] === execution else { return }
      // Revocation already blocks final launches. A stale callback cannot disarm a replacement schedule.
      if let routine = try arrivalRawRoutine(id),
        let scope = arrivalScope, scope.subject == execution.scope.subject,
        try arrivalReceipt(routine, subject: scope.subject).active[BackendArrivalB8Records.key(execution.entry)] == execution.entry {
        var disabled = routine
        disabled.enabled = false
        do { try scope.fence.withMutation { _ = try save(disabled) } }
        catch is CancellationError { /* The imported marker still forbids an unfenced local fallback. */ }
      }
      arrivalExecutions[id] = nil
    }
  }
}

extension BackendRoutinesStore {
  func arrivalBindHistory(_ binding: BackendRoutinesArrivalHistoryBinding) throws {
    try lock.withLock {
      guard let scope = arrivalScope, scope.subject == binding.subject, scope.device == binding.device,
        scope.fence.account === binding.authority.lifetime else { throw BackendArrivalB8Failure.ownerUnavailable }
      try scope.fence.withMutation {
        arrivalHistory = binding
      }
    }
  }
  func arrivalHistoryBinding(lifetime: CloudArrivalWriteLifetime) throws -> BackendRoutinesArrivalHistoryBinding {
    try lock.withLock {
      try lifetime.check()
      guard !stopped, let binding = arrivalHistory, binding.authority.lifetime === lifetime,
        arrivalScope?.subject == binding.subject, arrivalScope?.fence.account === lifetime else {
        throw BackendArrivalB8Failure.ownerUnavailable
      }
      return binding
    }
  }
 }

extension BackendRoutinesStore {
  func arrivalOwnedExecutions() -> [BackendRoutinesArrivalExecution] { lock.withLock { Array(arrivalExecutions.values) } }
}
