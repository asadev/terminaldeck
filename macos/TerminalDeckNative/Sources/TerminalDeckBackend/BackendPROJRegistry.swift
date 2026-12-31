import Foundation
import Darwin
import TerminalDeckNativeCore

/// One persisted registry. Reads do not create files or migrate the person's data.
/// Review fix F (15 Nov, Decker): where the projects' delete owner takes a removal made in the app or by its tool, so
/// it goes EVERYWHERE under the delete rule (Bin 30 days). Empty = no account bound: removed here as before.
public final class BackendPROJDeleteRuleSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var remover: (@Sendable (String) async throws -> Bool)?
    public init() {}
    public func set(_ remover: (@Sendable (String) async throws -> Bool)?) { lock.withLock { self.remover = remover } }
    var current: (@Sendable (String) async throws -> Bool)? { lock.withLock { remover } }
}

public actor BackendPROJRegistry {
    /// Review fix F: the projects' delete owner registers here (BackendCloudLeanProjects).
    public nonisolated let deleteRule = BackendPROJDeleteRuleSlot()
    struct ArrivalProjectMarkEffect: Codable, Sendable {
        let entity: String
        let before: CloudDeleteMark?
        let after: CloudDeleteMark?
    }
    private struct ArrivalMoveReceipt: Codable {
        let id: String
        let subject: String
        let repositoryId: String
        let projectId: String
        let rootId: String
        let before: String
        let after: String
        let source: String
        let destination: String
        let revision: String
        var adopted: Bool?
        var rootDestination: String?
    }
    private struct State: Codable {
        var projects: [PROJProject]
        var activeProjectID: String?
        var arrivalRoots: [String: [String: String]]? = nil
        var arrivalRootRevision: String? = nil
        var arrivalRootAuthority: Bool? = nil
        var arrivalSubject: String? = nil
        var arrivalAccounts: [String: BackendArrivalB8Records]? = nil
        var arrivalMapped: [String: String]? = nil
        var arrivalMoves: [String: ArrivalMoveReceipt]? = nil
        var arrivalProjectMarks: [String: [ArrivalProjectMarkEffect]]? = nil
        private enum CodingKeys: String, CodingKey {
            case projects, activeProjectID, arrivalRoots, arrivalRootRevision, arrivalRootAuthority, arrivalSubject, arrivalAccounts, arrivalMapped, arrivalMoves, arrivalProjectMarks
        }
        var arrivalRecords: BackendArrivalB8Records? {
            get { arrivalSubject.flatMap { arrivalAccounts?[$0] } }
            set {
                if let subject = arrivalSubject {
                    if arrivalAccounts == nil { arrivalAccounts = [:] }
                    arrivalAccounts?[subject] = newValue
                }
            }
        }
    }
    /// The saved file read project by project, so one entry that no longer reads costs only that entry (U1).
    private struct SavedFile: Decodable {
        var projects: [SavedRow]
        var activeProjectID: String?
        var arrivalRoots: [String: [String: String]]?
        var arrivalRootRevision: String?
        var arrivalRootAuthority: Bool?
        var arrivalSubject: String?
        var arrivalAccounts: [String: BackendArrivalB8Records]?
        var arrivalMapped: [String: String]?
        var arrivalMoves: [String: ArrivalMoveReceipt]?
        var arrivalProjectMarks: [String: [ArrivalProjectMarkEffect]]?
    }
    private struct SavedRow: Decodable {
        let project: PROJProject?
        init(from decoder: Decoder) throws { project = try? PROJProject(from: decoder) }
    }
    public static let maximumFileBytes = 1_048_576
    private var cloudArchive: BackendCloudBrainAgentsArchive?
    private var cloudImporting = false, cloudCaptureFailed = false
    private var cloudRootsAccount: CloudBrainAgentsAccount?
    private var cloudRoots: [String: [String: String]] = [:]
    private var cloudMapped: [String: String] = [:]
    private var cloudPublished = Set<CloudBrainProjectRoot>()
    private var arrivalKeeper: BackendCloudVersionKeeper?
    private var arrivalScope: BackendArrivalB8OwnerScope?
    private var arrivalLegacyParents: @Sendable (String) throws -> [String] = { _ in [] }
    private var arrivalCommitPolicy: (subject: String, required: @Sendable (ArrivalEntry) throws -> Bool)?
    private var arrivalMoving = false
    private var arrivalWritingPathMap = false
    private var arrivalApplyingProjectMarks = false
    private var arrivalMoveLedger: BackendCodeBackupLedger?
    private var arrivalAdoptingMove = false
    private nonisolated let arrivalNotices = BackendArrivalB8Notices()
    private nonisolated let arrivalRootValidity: BackendArrivalB8RootValidity
    private let fileURL: URL
    private let writable: Bool
    private let changeNotice: @Sendable (NativeRPCValue) async -> Void
    /// Lane A2 lean (review M2): told when a project gains its FIRST folder on this Mac by any path. Each answers
    /// false once its owner is gone and is then dropped.
    private var cloudLeanFolderWatchers: [Int: @Sendable () async -> Bool] = [:]
    private var cloudLeanNextWatcher = 0
    /// Set by `persist` when a project went from no folder to a folder; cleared when the watchers were told.
    private var cloudLeanFolderGained = false
    private var loaded = false
    private var arrivalLoadedFingerprint: String?
    /// U1: why some saved projects are missing; `blocked` when not even a copy of the file could be kept.
    private var problem: String?, blocked = false
    /// A new install has Independent only; the person's own projects come from the saved file.
    private var state = State(projects: [PROJProjects.independent], activeProjectID: nil)
    public init(fileURL: URL, writable: Bool = true, changed: @escaping @Sendable (NativeRPCValue) async -> Void = { _ in }) {
        self.fileURL = fileURL; self.writable = writable; self.changeNotice = changed
        self.arrivalRootValidity = BackendArrivalB8RootValidity(file: fileURL)
    }
    /// The registry's one change point: every save, selection, removal and lead change of this registry ends here,
    /// after `persist`. Lane A2's lean projects owner is told when a project gained its first folder, so memory that
    /// waited for it is placed whichever screen or tool added the folder (review M2).
    private func changed(_ value: NativeRPCValue) async {
        await changeNotice(value)
        guard cloudLeanFolderGained else { return }
        cloudLeanFolderGained = false
        var gone: [Int] = []
        for (number, watcher) in cloudLeanFolderWatchers.sorted(by: { $0.key < $1.key }) {
            if !(await watcher()) { gone.append(number) }
        }
        for number in gone { cloudLeanFolderWatchers[number] = nil }
    }
    /// Lane A2 lean: `watcher` runs after any change that gave a project its first folder; it answers false when its
    /// owner is gone. Display and memory placement only: it must start no work.
    public func cloudLeanWhenFolderAdded(_ watcher: @escaping @Sendable () async -> Bool) {
        cloudLeanFolderWatchers[cloudLeanNextWatcher] = watcher
        cloudLeanNextWatcher += 1
    }
    /// Where project logos live: `project-logos` beside the registry file, in the app's data folder (as the screen keeps them).
    public nonisolated var logoDirectory: URL { fileURL.deletingLastPathComponent().appendingPathComponent(BackendPROJLogos.folderName, isDirectory: true) }
    private static func text(_ value: String, maximum: Int, optional: Bool = false) -> Bool {
        value.utf8.count <= maximum && !value.contains("\0") && (optional || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private static func validate(_ project: PROJProject) throws {
        guard PROJProjects.isValidID(project.id),
              text(project.name, maximum: 256), text(project.icon, maximum: 128), text(project.colour, maximum: 64, optional: true),
              text(project.logo, maximum: 200, optional: true), !project.logo.contains("/"), !project.logo.hasPrefix("."),
              AGTSeats.isValidLead(project.lead), text(project.leadName, maximum: 200, optional: true),
              project.folders.count <= 32,
              project.folders.allSatisfy({ text($0, maximum: 4096) && $0.hasPrefix("/") }) else {
            throw NativeRPCError.invalidArguments("Use a project id up to 128 letters, numbers or dashes, starting with a lowercase letter or number; a name, icon and at most 32 full folder paths are also needed.")
        }
    }
    private func load() throws {
        guard !loaded else { return }
        do {
            if let saved = try Self.read(fileURL) {
                state = saved.state
                arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
                cloudMapped = state.arrivalMapped ?? [:]
                if saved.skipped > 0 { keepDamaged("\(saved.skipped == 1 ? "One saved project" : "\(saved.skipped) saved projects") could not be read and \(saved.skipped == 1 ? "is" : "are") left out. ") }
            }
        } catch {
            // U1: a registry that does not read at all leaves Independent only, and is kept before anything is saved.
            keepDamaged("")
        }
        loaded = true
        PROJProjects.publishRegistered(state.projects)
    }
    private func keepDamaged(_ lead: String) {
        let copy = DamagedFile.keepCopy(of: fileURL)
        problem = lead + DamagedFile.sentence("The saved project list", copy: copy); blocked = copy == nil
        NSLog("[projects] %@", problem ?? "")
    }
    /// Why some saved projects are missing, until the next save.
    public func loadProblem() -> String? { try? load(); return problem }
    /// At app start, before sessions and memory: the saved projects become the live list at once (read only;
    /// the registry itself loads the same file again later). A missing or unreadable file leaves Independent only.
    public static func publishSaved(fileURL: URL) {
        guard let saved = try? read(fileURL) else { return }
        PROJProjects.publishRegistered(saved.state.projects)
    }
    /// The saved registry, checked and normalised, with how many entries were left out because they do not
    /// read (U1: a bad entry costs only itself); nil when there is no file.
    private static func read(_ fileURL: URL) throws -> (state: State, skipped: Int)? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let bytes = try handle.read(upToCount: Self.maximumFileBytes + 1) ?? Data()
            guard bytes.count <= Self.maximumFileBytes else { throw NativeRPCError.invalidArguments("The project registry is too large to read.") }
            let saved = try JSONDecoder().decode(SavedFile.self, from: bytes)
            var decoded = State(projects: [], activeProjectID: saved.activeProjectID,
                arrivalRoots: saved.arrivalRoots, arrivalRootRevision: saved.arrivalRootRevision, arrivalRootAuthority: saved.arrivalRootAuthority,
                arrivalSubject: saved.arrivalSubject, arrivalAccounts: saved.arrivalAccounts, arrivalMapped: saved.arrivalMapped,
                arrivalMoves: saved.arrivalMoves, arrivalProjectMarks: saved.arrivalProjectMarks)
            for row in saved.projects {
                // At most 256 projects, room for Independent always left.
                guard let project = row.project, (try? Self.validate(project)) != nil, !decoded.projects.contains(where: { $0.id == project.id }),
                      project.id == PROJProjects.independentID || decoded.projects.filter({ $0.id != PROJProjects.independentID }).count < 255 else { continue }
                decoded.projects.append(project)
            }
            let skipped = saved.projects.count - decoded.projects.count
            if !decoded.projects.contains(where: { $0.id == PROJProjects.independentID }) { decoded.projects.append(PROJProjects.independent) }
            for index in decoded.projects.indices {
                decoded.projects[index].folders = Array(Set(decoded.projects[index].folders.map(PROJProjects.normalize))).sorted()
                if decoded.projects[index].colour.isEmpty {
                    decoded.projects[index].colour = decoded.projects[index].id == PROJProjects.independentID
                        ? PROJProjects.independent.colour : PROJProjects.colours[index % PROJProjects.colours.count]
                }
            }
            if let active = decoded.activeProjectID, !Self.text(active, maximum: 128) || !decoded.projects.contains(where: { $0.id == active }) {
                decoded.activeProjectID = nil
            }
            return (decoded, skipped)
        }
    }
    public func requireWritable() throws {
        guard writable else { throw NativeRPCError(code: "read-only", message: "Project settings are read-only in this app.") }
    }
    private func persist(_ supplied: State) throws {
        try arrivalRootValidity.withWrite { try persistReserved(supplied) }
    }
    private func persistReserved(_ supplied: State) throws {
        guard arrivalMoving || arrivalAdoptingMove || state.arrivalMoves?.values.allSatisfy({ $0.adopted == true }) != false else {
            throw BackendArrivalB8Failure.busy
        }
        guard arrivalApplyingProjectMarks || state.arrivalProjectMarks?.values.allSatisfy(\.isEmpty) != false else {
            throw BackendArrivalB8Failure.busy
        }
        guard arrivalMoving || !FileManager.default.fileExists(atPath: arrivalMoveJournal.path) else {
            throw BackendArrivalB8Failure.busy
        }
        guard arrivalWritingPathMap || !FileManager.default.fileExists(atPath: arrivalPathJournal.path) else {
            throw BackendArrivalB8Failure.busy
        }
        // An idle actor may hold an older projection than another instance of this registry.
        var changedAccount = false
        if problem == nil {
            if let saved = try Self.read(fileURL) {
                guard saved.skipped == 0, saved.state.projects == state.projects,
                  saved.state.arrivalRootRevision == state.arrivalRootRevision,
                  CloudSyncBytes.hash(try CloudWire.canonical(saved.state)) == arrivalLoadedFingerprint else {
                    loaded = false
                    throw BackendArrivalB8Failure.changed
                }
                changedAccount = saved.state.arrivalSubject != supplied.arrivalSubject
            } else if state.arrivalRootRevision != nil { throw BackendArrivalB8Failure.changed }
        }
        var next = supplied
        // Keep the writer's projection identical to the strict reader, including newly imported
        // definitions whose portable payload has no local colour or folder ordering.
        for index in next.projects.indices {
            next.projects[index].folders = Array(Set(next.projects[index].folders.map(PROJProjects.normalize))).sorted()
            if next.projects[index].colour.isEmpty {
                next.projects[index].colour = next.projects[index].id == PROJProjects.independentID
                    ? PROJProjects.independent.colour : PROJProjects.colours[index % PROJProjects.colours.count]
            }
        }
        try requireWritable()
        if let records = next.arrivalRecords, arrivalScope != nil { try BackendArrivalB8Keep.retain(records, keeper: arrivalKeeper) }
        var roots = next.arrivalRoots ?? state.arrivalRoots ?? [:]
        for project in next.projects where project.id != PROJProjects.independentID {
            for folder in project.folders where roots[project.id]?[folder] == nil {
                roots[project.id, default: [:]][folder] = cloudRoots[project.id]?[folder] ?? UUID().uuidString.lowercased()
            }
        }
        let changedRoots = next.projects.map { ($0.id, $0.folders) }.map { $0.0 + "\n" + $0.1.joined(separator: "\n") }
            != state.projects.map { ($0.id, $0.folders) }.map { $0.0 + "\n" + $0.1.joined(separator: "\n") }
        next.arrivalRoots = roots
        if changedRoots || changedAccount || next.projects != state.projects || roots != state.arrivalRoots
          || next.arrivalRecords?.active != state.arrivalRecords?.active || next.arrivalRootRevision == nil {
            if next.arrivalRootRevision == state.arrivalRootRevision { next.arrivalRootRevision = UUID().uuidString.lowercased() }
        }
        try requireWritable()
        if blocked { throw NativeRPCError(code: "projects-unreadable", message: problem ?? DamagedFile.sentence("The saved project list", copy: nil)) }
        guard next.projects.count <= 256 else { throw NativeRPCError.invalidArguments("The registry supports at most 256 projects.") }
        let bytes = try JSONEncoder().encode(next)
        guard bytes.count <= Self.maximumFileBytes else { throw NativeRPCError.invalidArguments("The project registry is too large to save.") }
        let directory = fileURL.deletingLastPathComponent()
        try BackendArrivalB8AtomicFiles.requireSettled(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try arrivalRootValidity.withDurableWrite {
            if let scope = arrivalScope, let records = next.arrivalRecords,
              try BackendArrivalB8Keep.head(arrivalKeeper, kind: "registry", id: "definitions", subject: scope.subject) != records {
                let before = FileManager.default.fileExists(atPath: fileURL.path) ? try Data(contentsOf: fileURL) : nil
                try BackendArrivalB8AtomicFiles.commit([.init(name: fileURL.lastPathComponent, before: before, after: bytes)],
                  directory: directory, subject: scope.subject, heads: ["registry": records],
                  applyHeads: { try arrivalB8PersistHeads($0, subject: scope.subject) })
            } else { try BackendAccountFiles.writeAtomic(bytes, to: fileURL) }
            try BackendCloudBrainMemoryHash.synchronize(fileURL)
            guard try Data(contentsOf: fileURL) == bytes else { throw CloudFailure.checksumMismatch }
        }
        arrivalNotices.yield("projects")
        let hadFolder = Set(state.projects.filter { !$0.folders.isEmpty }.map { $0.id })
        if next.projects.contains(where: { !$0.folders.isEmpty && !hadFolder.contains($0.id) }) { cloudLeanFolderGained = true }
        state = next; problem = nil
        arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(next))
        PROJProjects.publishRegistered(next.projects)
        cloudCaptureWritten()
    }
    // MARK: Cloud (lane A2). Folders travel as stable rootIds; absolute paths stay on this Mac (design D4, finding 11).
    public func cloudAttach(_ account: CloudBrainAgentsAccount) throws {
        try arrivalRootValidity.withWrite { try cloudAttachReserved(account) }
    }
    private func cloudAttachReserved(_ account: CloudBrainAgentsAccount) throws {
        if cloudArchive == nil { cloudArchive = .init(ownerDirectory: fileURL.deletingLastPathComponent(), namespace: "projects", domains: ["projects"]) }
        try cloudArchive!.attach(account)
        if cloudRootsAccount != account {
            cloudRootsAccount = account; cloudRoots = [:]; cloudPublished = []; cloudMapped = [:]
            if let value = try cloudRootsStore().read("roots.json") {
                for row in value["roots"].elements ?? [] {
                    guard let project = row["projectId"].string, let root = row["rootId"].string, UUID(uuidString: root) != nil,
                          let path = row["path"].string, path.hasPrefix("/") else { throw CloudFailure.invalidRequest }
                    cloudRoots[project, default: [:]][path] = root
                }
            }
        }
    }
    public func cloudDetach() {
        // Sign-out always detaches. When the root writer is busy, detach anyway and mark the
        // root revision invalid so no reader trusts a cut taken across this detachment.
        do { try arrivalRootValidity.withWrite { cloudDetachNow() } }
        catch { cloudDetachNow(); arrivalRootValidity.set(false) }
    }
    private func cloudDetachNow() {
        cloudArchive?.detach(); cloudRootsAccount = nil; cloudRoots = [:]; cloudPublished = []; cloudMapped = [:]
    }
    private func cloudRootsStore() throws -> BackendTaskPersistence {
        guard let account = cloudRootsAccount else { throw CloudFailure.gateClosed }
        return try .init(directory: try account.directory(owner: fileURL.deletingLastPathComponent(), namespace: "projects"), ownership: .exclusive)
    }
    /// A rootId is assigned once per (project, folder) on the Mac that first registered the folder, and learned
    /// from the shared record on every other Mac. It is never derived from the path or the device.
    private func cloudAssignRoots(_ projects: [PROJProject]) throws {
        var next = cloudRoots
        for project in projects { for folder in project.folders where next[project.id]?[folder] == nil { next[project.id, default: [:]][folder] = state.arrivalRoots?[project.id]?[folder] ?? UUID().uuidString.lowercased() } }
        if state.arrivalRootAuthority == true {
            for project in projects { for folder in project.folders {
                if let id = state.arrivalRoots?[project.id]?[folder] { next[project.id, default: [:]][folder] = id }
            } }
        }
        try cloudSaveRoots(next)
    }
    private func cloudSaveRoots(_ next: [String: [String: String]]) throws {
        guard next != cloudRoots else { return }
        let rows = next.keys.sorted().flatMap { project in (next[project] ?? [:]).keys.sorted().map { path in
            NativeRPCValue.object([.init("projectId", .string(project)), .init("rootId", .string(next[project]![path]!)), .init("path", .string(path))]) } }
        let previous = cloudRoots
        try arrivalRootValidity.withDurableWrite {
            // Set before persist's legacy capture callback; otherwise that callback recursively assigns the same roots.
            cloudRoots = next
            do {
                var updated = state
                updated.arrivalRoots = next
                updated.arrivalRootAuthority = true
                updated.arrivalRootRevision = UUID().uuidString.lowercased()
                try persist(updated)
            } catch { cloudRoots = previous; throw error }
            // The registry is authoritative first. A crashed legacy mirror cannot later replace
            // an accepted root identity; it is repaired from that registry on the next capture.
            try cloudRootsStore().write("roots.json", value: .object([.init("v", .number(1)), .init("roots", .array(rows))]))
        }
    }
    /// The built-in Independent project exists on every Mac; only a changed one is shared.
    private static func cloudRecords(_ projects: [PROJProject]) -> [CloudBrainAgentsRecord] {
        projects.filter { $0 != PROJProjects.independent }.map { .init(domain: "projects", id: $0.id, value: $0.wireValue, projectID: $0.id) }
    }
    private func cloudShape() -> CloudBrainAgentsShape {
        let roots = cloudRoots, mapped = cloudMapped, current = state.projects
        return CloudBrainAgentsShape(show: { op, payload in
            guard payload["id"].string == op.entityId, !payload.has("folders") else { throw CloudFailure.invalidRequest }
            let existing = current.first { $0.id == op.entityId }
            var folders: [String] = []
            for root in payload["roots"].elements ?? [] {
                guard let root = root.string, UUID(uuidString: root) != nil else { throw CloudFailure.invalidRequest }
                if let path = mapped[op.entityId + "\n" + root] ?? roots[op.entityId]?.first(where: { $0.value == root })?.key { folders.append(path) }
            }
            var local = payload.removing("roots").setting("folders", .array(folders.map(NativeRPCValue.string)))
            // A session lead names a process on its origin Mac; this Mac keeps its own lead.
            if payload["lead"].string?.hasPrefix("session:") == true {
                local = local.setting("lead", .string(existing?.lead ?? "")).setting("leadName", .string(existing?.leadName ?? ""))
            }
            var project = try JSONDecoder().decode(PROJProject.self, from: local.encodedJSON())
            project.folders = Array(Set(project.folders.map(PROJProjects.normalize))).sorted()
            try Self.validate(project)
            return project.wireValue
        }, share: { local in
            guard let id = local["id"].string else { throw CloudFailure.invalidRequest }
            guard let folders = local["folders"].elements else { return local }
            let ids = try folders.map { folder -> NativeRPCValue in
                guard let path = folder.string, let root = roots[id]?[path] else { throw CloudFailure.unavailable }
                return .string(root)
            }
            return local.removing("folders").setting("roots", .array(ids))
        })
    }
    private func cloudCaptureWritten() {
        guard !cloudImporting, !arrivalMoving, !arrivalWritingPathMap, cloudArchive?.attached == true else { return }
        do {
            try cloudAssignRoots(state.projects)
            try cloudArchive!.capture(Self.cloudRecords(state.projects), sourceID: "project-registry", complete: true, shape: cloudShape())
        } catch { cloudCaptureFailed = true }
    }
    private static let cloudBlocked = ["Dashboards and project logo bytes are not exported by this adapter."]
    public func cloudProjectInventory() throws -> [CloudCoverage] {
        let records = Self.cloudRecords((try Self.read(fileURL))?.state.projects ?? [])
        let failed = cloudCaptureFailed ? ["A save on this Mac could not be recorded for the Cloud yet; the next save or snapshot records it."] : []
        return [try BackendCloudBrainAgentsSupport.coverage(row: "I11", sourceID: "project-registry", records: records,
            blocked: Self.cloudBlocked + failed, attention: cloudArchive?.attention() ?? [])]
    }
    /// From the saved file (what was written), never from an unsaved in-memory change (finding 14).
    public func cloudProjectSnapshot(cut: CloudSnapshotCut) throws -> CloudBrainAgentsExport {
        try load()
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        let saved = (try Self.read(fileURL))?.state.projects ?? []
        try cloudAssignRoots(saved)
        try cloudArchive!.capture(Self.cloudRecords(saved), sourceID: "project-registry", complete: true, shape: cloudShape())
        cloudCaptureFailed = false
        return .init(operations: try cloudArchive!.ownOperations(), coverage: try cloudProjectInventory())
    }
    /// Root ids named by Cloud records, so the adapter can look their folders up in the per-device path map first.
    public func cloudWantedRoots(_ incoming: [CloudOperation]) throws -> [String] {
        var wanted = Set<String>()
        let heads = (cloudArchive?.ledger.map { ledger in ledger.keys.flatMap { ledger.heads($0) } } ?? []) + incoming
        for op in heads where op.domain == "projects" {
            for root in op.payload.raw["roots"].elements ?? [] { if let root = root.string { wanted.insert(op.entityId + "\n" + root) } }
        }
        return wanted.sorted()
    }
    public func cloudSetMappedPaths(_ paths: [String: String]) {
        do { try arrivalB8SetMappedPaths(paths) }
        catch { arrivalRootValidity.set(false) }
    }
    public func arrivalB8SetMappedPaths(_ paths: [String: String]) throws {
        let next = paths.filter { $0.value.hasPrefix("/") }
        guard next != cloudMapped else { return }
        try load()
        var updated = state
        updated.arrivalRootRevision = UUID().uuidString.lowercased()
        updated.arrivalMapped = next
        try persist(updated)
        cloudMapped = next
    }
    /// Every registered folder of this Mac with its stable rootId (tasks use it; the path map publishes it).
    public func cloudProjectRoots() throws -> [CloudBrainProjectRoot] {
        try load()
        guard problem == nil else { throw CloudFailure.unavailable }
        if writable {
            if state.arrivalRootRevision == nil || state.projects.contains(where: { project in
                project.id != PROJProjects.independentID && project.folders.contains { state.arrivalRoots?[project.id]?[$0] == nil }
            }) { try persist(state) }
            if cloudRootsAccount != nil { try cloudAssignRoots(state.projects) }
        }
        return state.projects.flatMap { project in project.folders.compactMap { folder in
            (state.arrivalRoots?[project.id]?[folder] ?? cloudRoots[project.id]?[folder]).map {
                CloudBrainProjectRoot(projectID: project.id, rootID: $0, path: folder)
            }
        } }
    }
    public func cloudUnpublishedRoots() throws -> [CloudBrainProjectRoot] { try cloudProjectRoots().filter { !cloudPublished.contains($0) } }
    public func cloudMarkPublished(_ root: CloudBrainProjectRoot) { cloudPublished.insert(root) }
    public func cloudProjectImport(_ operations: [CloudOperation]) throws -> [CloudItemResult] {
        try arrivalRootValidity.withWrite { try cloudProjectImportReserved(operations) }
    }
    private func cloudProjectImportReserved(_ operations: [CloudOperation]) throws -> [CloudItemResult] {
        try requireWritable(); try load(); guard problem == nil else { throw CloudFailure.unavailable }
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        cloudImporting = true
        defer { cloudImporting = false }
        let current = Dictionary(Self.cloudRecords(state.projects).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        let rootsByOp = cloudRootsByOperation(operations)
        let results = try cloudArchive!.importing(operations, current: { current[$0] }, shape: cloudShape(), validate: { self.cloudValidate($0) },
            write: { try self.cloudWrite($0, rootsByOp: rootsByOp) })
        return results
    }
    public func cloudProjectRefresh() throws -> Int {
        try arrivalRootValidity.withWrite { try cloudProjectRefreshReserved() }
    }
    private func cloudProjectRefreshReserved() throws -> Int {
        try requireWritable(); try load(); guard problem == nil else { throw CloudFailure.unavailable }
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        cloudImporting = true
        defer { cloudImporting = false }
        let current = Dictionary(Self.cloudRecords(state.projects).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        let rootsByOp = cloudRootsByOperation([])
        return try cloudArchive!.refresh(current: { current[$0] }, shape: cloudShape(), validate: { self.cloudValidate($0) },
            write: { try self.cloudWrite($0, rootsByOp: rootsByOp) })
    }
    /// The registry's 256-project limit refuses only the records that do not fit, never the batch (finding 15).
    private func cloudValidate(_ items: [CloudBrainAgentsProjection]) -> [String: String] {
        var count = state.projects.count, refusals: [String: String] = [:]
        for item in items where item.image != nil && !state.projects.contains(where: { $0.id == item.entityID }) {
            if count >= 256 { refusals[item.key] = "this Mac already has the most projects it can hold" } else { count += 1 }
        }
        return refusals
    }
    /// Read before the import starts: the write step must not touch the ledger while the ledger runs the import.
    private func cloudRootsByOperation(_ incoming: [CloudOperation]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        let retained: [CloudOperation] = cloudArchive?.ledger.map { Array($0.operations.values) } ?? []
        for op in retained + incoming where op.domain == "projects" {
            result[op.opId] = (op.payload.raw["roots"].elements ?? []).compactMap(\.string)
        }
        return result
    }
    private func cloudWrite(_ items: [CloudBrainAgentsProjection], rootsByOp: [String: [String]]) throws -> [String: NativeRPCValue?] {
        try arrivalRootValidity.withWrite { try cloudWriteReserved(items, rootsByOp: rootsByOp) }
    }
    private func cloudWriteReserved(_ items: [CloudBrainAgentsProjection], rootsByOp: [String: [String]]) throws -> [String: NativeRPCValue?] {
        var next = state, roots = cloudRoots
        for item in items {
            guard let image = item.image else { continue }
            let project = try JSONDecoder().decode(PROJProject.self, from: image.encodedJSON())
            if let index = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[index] = project } else { next.projects.append(project) }
            // Learn the shared rootIds for the folders this Mac mapped, so the next save shares the same roots.
            for root in rootsByOp[item.operationID] ?? [] {
                if let path = cloudMapped[project.id + "\n" + root] { roots[project.id, default: [:]][PROJProjects.normalize(path)] = root }
            }
        }
        // Atomic owner write, without select/lead callbacks or any task sweep.
        next.arrivalRoots = roots
        next.arrivalRootAuthority = true
        if next.projects != state.projects || next.arrivalRoots != state.arrivalRoots { try persist(next) }
        try cloudSaveRoots(roots)
        let after = Dictionary(Self.cloudRecords(state.projects).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(items.map { ($0.key, after[$0.key]) }, uniquingKeysWith: { first, _ in first })
    }
    public func cloudProjectRetained(_ operations: [CloudOperation]) throws -> Bool { try cloudArchive?.retained(operations) ?? false }
    public func cloudProjectVersions() throws -> [CloudOperation] { try cloudArchive?.revisions() ?? [] }
    public func cloudProjectOwnChanges(after: String?, limit: Int) throws -> [CloudOperation] { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.ownChanges(after: after, limit: limit) }
    public func cloudProjectCursor() throws -> String? { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.cursor() }
    public func cloudProjectSaveCursor(_ value: String) throws { guard cloudArchive != nil else { throw CloudFailure.gateClosed }; try cloudArchive!.saveCursor(value) }
    public func cloudProjectNotices() -> AsyncStream<Void> {
        guard cloudArchive != nil else { return AsyncStream { $0.finish() } }
        return cloudArchive!.notices()
    }
    // MARK: Cloud, lean first version (lane A2, `BackendCloudLeanProjects`). A project's folders are this Mac's own:
    // they never travel and nothing from the Cloud adds, removes or reorders one. Costs nothing while Cloud is off.
    /// Every saved project, or an error while the saved list is damaged (nothing may then count as removed).
    public func cloudLeanProjects() throws -> [PROJProject] {
        try load()
        if problem != nil { throw CloudFailure.unavailable }
        return state.projects
    }
    /// The project exactly as `cloudLeanWrite` would store it: this Mac's own folders (none for a project new here)
    /// and a colour when none came. Writes nothing.
    public func cloudLeanPlan(_ incoming: PROJProject) throws -> PROJProject {
        try requireWritable(); try load()
        if problem != nil { throw CloudFailure.unavailable }
        let existing = state.projects.first { $0.id == incoming.id }
        guard existing != nil || state.projects.count < 256 else { throw NativeRPCError.invalidArguments("This Mac already has the most projects it can hold.") }
        var project = incoming
        project.folders = existing?.folders ?? []
        if project.colour.isEmpty {
            project.colour = existing?.colour ?? PROJProjects.colours[state.projects.filter { $0.id != PROJProjects.independentID }.count % PROJProjects.colours.count]
        }
        try Self.validate(project)
        return project
    }
    /// Stores a project that arrived from the Cloud: one atomic save, no change notice, no selection change, no lead sweep.
    public func cloudLeanWrite(_ incoming: PROJProject) throws {
        let project = try cloudLeanPlan(incoming)
        var next = state
        if let index = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[index] = project } else { next.projects.append(project) }
        if next.projects != state.projects { try persist(next) }
    }
    /// Delete rule (projects "Everywhere" / an arriving removal / "Remove from this Mac"): removes the project's ENTRY
    /// from this Mac's list and nothing else. One atomic save: no change notice, no lead sweep, no session closed, no
    /// task touched, and no folder or file read, moved or deleted. This Mac's folder map for the project (its
    /// rootIds in `roots.json`) is kept, so a later put back finds the same folders.
    public func cloudDeleteEntryOnly(_ id: String) throws {
        try requireWritable(); try load()
        if problem != nil { throw CloudFailure.unavailable }
        guard id != PROJProjects.independentID else { throw CloudFailure.invalidRequest }
        var next = state
        next.projects.removeAll { $0.id == id }
        if next.activeProjectID == id { next.activeProjectID = nil }
        if next.projects != state.projects || next.activeProjectID != state.activeProjectID { try persist(next) }
    }
    /// Delete rule put back: adds the project's ENTRY again exactly as this Mac kept it (its own folder map from this
    /// Mac's Bin copy; never a folder from another device). One atomic save: no change notice, no lead sweep, no
    /// session started or closed, and no folder or file touched.
    public func cloudPutBackEntryOnly(_ incoming: PROJProject) throws {
        try requireWritable(); try load()
        if problem != nil { throw CloudFailure.unavailable }
        guard incoming.id != PROJProjects.independentID else { throw CloudFailure.invalidRequest }
        let index = state.projects.firstIndex { $0.id == incoming.id }
        guard index != nil || state.projects.count < 256 else {
            throw NativeRPCError.invalidArguments("This Mac already has the most projects it can hold.")
        }
        var project = incoming
        project.folders = Array(Set(project.folders.map(PROJProjects.normalize))).sorted()
        try Self.validate(project)
        var next = state
        if let index { next.projects[index] = project } else { next.projects.append(project) }
        if next.projects != state.projects { try persist(next) }
    }
    // MARK: Project folders (`BackendProjectFolders`): this Mac's own folders, never sent.
    /// Gives a project that has NO folder on this Mac the folder the app just made for it. Saved through the ordinary
    /// change point (the side panel, boot files and memory hear of it as of a folder he added). False, and nothing
    /// written, when the project is gone or already has a folder (his choice stands).
    public func placeFolder(projectID: String, folder: String) async throws -> Bool {
        try requireWritable(); try load()
        if problem != nil { throw CloudFailure.unavailable }
        guard projectID != PROJProjects.independentID, let index = state.projects.firstIndex(where: { $0.id == projectID }),
              state.projects[index].folders.isEmpty else { return false }
        var next = state
        next.projects[index].folders = [PROJProjects.normalize(folder)]
        try Self.validate(next.projects[index])
        try persist(next)
        await changed(try snapshot())
        return true
    }
    /// "Use another folder": the project's folder on this Mac becomes `folder`, and only it (the list is kept sorted on
    /// every save and read, so keeping other folders would let one of them show first instead of his choice). No
    /// folder on disk is touched. Two projects never share one folder.
    public func useFolder(projectID: String, folder: String) async throws -> PROJProject {
        try requireWritable(); try load()
        guard projectID != PROJProjects.independentID, let index = state.projects.firstIndex(where: { $0.id == projectID }) else {
            throw NativeRPCError.invalidArguments("Choose a project from the project list.")
        }
        let path = PROJProjects.normalize(folder)
        if let other = state.projects.first(where: { $0.id != projectID && $0.folders.contains { PROJProjects.normalize($0) == path } }) {
            throw NativeRPCError.invalidArguments("This folder is already the folder of \(other.name). Choose another one.")
        }
        var next = state, project = state.projects[index]
        project.folders = [path]
        if state.projects[index].folders.count == 1, let oldPath = state.projects[index].folders.first,
          let root = state.arrivalRoots?[projectID]?[oldPath] {
            var roots = state.arrivalRoots ?? [:]
            roots[projectID, default: [:]][path] = root
            roots[projectID]?[oldPath] = nil
            next.arrivalRoots = roots
        }
        try Self.validate(project)
        next.projects[index] = project
        try persist(next)
        await changed(try snapshot())
        return project
    }
    public func projects() throws -> [PROJProject] { try load(); return state.projects }
    public func activeProjectID() throws -> String? { try load(); return state.activeProjectID }
    public func snapshot() throws -> NativeRPCValue {
        try load()
        return .object([.init("projects", .array(state.projects.map(\.wireValue))), .init("activeProjectId", state.activeProjectID.map(NativeRPCValue.string) ?? .null)])
    }
    public func resolve(projectID: String?, folder: String?) throws -> String {
        try load(); return PROJProjects.resolve(projectID: projectID, folder: folder, projects: state.projects)
    }
    public func select(_ projectID: String?) async throws -> NativeRPCValue {
        try requireWritable(); try load()
        if let projectID, !state.projects.contains(where: { $0.id == projectID }) { throw NativeRPCError.invalidArguments("Choose a project from project_registry_list, or null for all projects.") }
        var next = state; next.activeProjectID = projectID; try persist(next)
        let result = try snapshot(); await changed(result); return result
    }
    /// Remove an empty registry entry only. A project with folders or a lead must be kept.
    public func removeEmpty(_ id: String) async throws -> NativeRPCValue {
        try requireWritable(); try load()
        guard id != PROJProjects.independentID, let project = state.projects.first(where: { $0.id == id }),
              project.folders.isEmpty, project.lead.isEmpty else {
            throw NativeRPCError.invalidArguments("Only an empty project without a lead can be removed.")
        }
        // Review fix F: through the delete rule when an account is bound (everywhere; his folders and files stay).
        if let remover = deleteRule.current, try await remover(id) {
            try load(); let value = try snapshot(); await changed(value); return value
        }
        try load()
        guard state.projects.first(where: { $0.id == id }) == project else { throw BackendArrivalB8Failure.changed }
        var next = state; next.projects.removeAll { $0.id == id }
        if next.activeProjectID == id { next.activeProjectID = nil }
        try persist(next); let value = try snapshot(); await changed(value); return value
    }
    public func save(_ project: PROJProject) async throws -> NativeRPCValue {
        try requireWritable(); try load(); try Self.validate(project)
        var next = state, normalized = project
        normalized.folders = Array(Set(project.folders.map(PROJProjects.normalize))).sorted()
        if normalized.colour.isEmpty {
            normalized.colour = state.projects.first { $0.id == project.id }?.colour
                ?? PROJProjects.colours[state.projects.filter { $0.id != PROJProjects.independentID }.count % PROJProjects.colours.count]
        }
        if let index = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[index] = normalized }
        else { next.projects.append(normalized) }
        try persist(next); let result = normalized.wireValue
        await changed(try snapshot()); return result
    }
    /// Deck Memory: one lead per project (`agent:<id>` / `session:<id>`), or nil for none.
    /// Independent never has a lead. An agent or session leads at most one project.
    public func setLead(projectID: String, lead: String?, leadName: String?) async throws -> NativeRPCValue {
        try requireWritable(); try load()
        guard projectID != PROJProjects.independentID, let index = state.projects.firstIndex(where: { $0.id == projectID }) else {
            throw NativeRPCError.invalidArguments("Choose a project from project_registry_list. Independent has no lead.")
        }
        let value = lead ?? ""
        guard AGTSeats.isValidLead(value), Self.text(leadName ?? "", maximum: 200, optional: true) else {
            throw NativeRPCError.invalidArguments("A lead is agent:<agent id>, session:<session id>, or null for none.")
        }
        var next = state
        if !value.isEmpty {
            for other in next.projects.indices where other != index && next.projects[other].lead == value {
                next.projects[other].lead = ""; next.projects[other].leadName = ""
            }
        }
        next.projects[index].lead = value
        next.projects[index].leadName = value.isEmpty ? "" : (leadName ?? "")
        try persist(next); let result = next.projects[index].wireValue
        await changed(try snapshot())
        Task { await BackendAGTLeadSeats.shared?.sweep() }   // tasks the seat holds go to whoever fills it now
        return result
    }
    /// The app's one registry, set by composition (agent removal clears a lead through it).
    private static let installedLock = NSLock()
    nonisolated(unsafe) private static var installedRegistry: BackendPROJRegistry?
    public static var installed: BackendPROJRegistry? {
        get { installedLock.withLock { installedRegistry } }
        set { installedLock.withLock { installedRegistry = newValue } }
    }
    /// A project whose lead is a saved agent that no longer exists gets no lead (the lead seat keeps its
    /// memory, so it shows as vacant with memory). Returns the projects changed.
    @discardableResult
    public func clearLeads(whereAgentIsGone gone: @Sendable (String) -> Bool) async throws -> [String] {
        try load()
        let agentIDs = state.projects.compactMap { project -> String? in
            guard project.lead.hasPrefix("agent:") else { return nil }
            let id = String(project.lead.dropFirst("agent:".count))
            return gone(id) ? id : nil
        }
        // Check the original grant even for a vacant lead; an empty projection is not authority.
        try BackendArrivalSeatEffects.withMutation(agentIDs: agentIDs) {}
        let selected = state.projects.filter { project in
            project.lead.hasPrefix("agent:") && agentIDs.contains(String(project.lead.dropFirst("agent:".count)))
        }.map(\.id)
        guard !selected.isEmpty else { return [] }
        let lease = BackendArrivalB9KeeperTransactions.lease
        let reservation: ArrivalRootReservation?
        let subject = arrivalScope?.subject
        if let lease, let scope = arrivalScope {
            guard scope.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
            reservation = try await arrivalReserveRoots(projectIds: selected,
                expectedRevision: arrivalB1RootRevision(), lifetime: lease.account)
        } else { reservation = nil }
        do {
            let commit = {
                try BackendArrivalSeatEffects.withMutation(agentIDs: agentIDs) {
                    if let lease, subject != nil {
                        guard self.arrivalScope?.fence.account === lease.account,
                          self.arrivalScope?.subject == subject else { throw BackendArrivalB8Failure.ownerUnavailable }
                    }
                    var next = self.state, changed: [String] = []
                    for index in next.projects.indices {
                        let lead = next.projects[index].lead
                        guard lead.hasPrefix("agent:"), agentIDs.contains(String(lead.dropFirst("agent:".count))) else { continue }
                        guard selected.contains(next.projects[index].id) else { throw BackendArrivalB8Failure.changed }
                        next.projects[index].lead = ""; next.projects[index].leadName = ""
                        changed.append(next.projects[index].id)
                    }
                    guard !changed.isEmpty else { return [String]() }
                    try self.persist(next)
                    return changed
                }
            }
            let changed: [String]
            if let reservation { changed = try reservation.withCommit(commit) }
            else { changed = try commit() }
            await reservation?.release()
            guard !changed.isEmpty else { return [] }
            await self.changed(try snapshot())
            Task { await BackendAGTLeadSeats.shared?.sweep() }
            return changed
        } catch {
            await reservation?.release()
            throw error
        }
    }
    @discardableResult
    public func arrivalClearAgentLead(_ id: String, entry: ArrivalEntry,
      lease: BackendArrivalW8Delete.Lease) async throws -> [String] {
        guard entry.recordId == "agent:" + id, ["seats", "agents"].contains(entry.kind) else {
            throw BackendArrivalW8Delete.Failure.invalidAuthority
        }
        var expected = BackendArrivalB9KeeperTransactions.expected
        if !expected.contains(entry) { expected.append(entry) }
        return try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) {
            try await BackendArrivalB9KeeperTransactions.$expected.withValue(expected) {
                try await self.clearLeads { $0 == id }
            }
        }
    }
    /// Filters arbitrary rows and backfills returned projectId only. Explicit IDs win.
    public func filter(_ rows: [NativeRPCValue], projectID: String?, folderKey: String = "folder") throws -> [NativeRPCValue] {
        try load()
        if let projectID, !state.projects.contains(where: { $0.id == projectID }) { throw NativeRPCError.invalidArguments("Unknown project id.") }
        return rows.compactMap { row in
            if row["projectScope"].string == "all" { return row.setting("projectName", .string("Every project")) }
            let folder = row[folderKey].string ?? row["sourceDirectory"].string ?? row["defaultProject"].string ?? row["startIn"].string ?? row["project"].string ?? row["cwd"].string ?? row["root"].string
            let explicit = row["projectIdInferred"].bool == true ? nil : row["projectId"].string ?? row["projectID"].string
            let id = PROJProjects.resolve(projectID: explicit, folder: folder, projects: state.projects)
            return projectID == nil || id == projectID ? row.setting("projectId", .string(id)).setting("projectName", .string(PROJProjects.name(for: id, projects: state.projects))) : nil
        }
    }
}


/// The lock files of the project list. Closing alone gives such a lock back only when no copy of the descriptor is left,
/// and a program the app starts holds a copy until it runs: 31 Dec, measured, 6 of 100 saves that followed at once were
/// refused as "busy" while programs were starting. So the lock is given back first, then the file is closed.
enum BackendArrivalB8LockFile {
  static func open(_ url: URL) throws -> Int32 {
    let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      Darwin.close(fd); throw BackendArrivalB8Failure.ownerUnavailable
    }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); throw BackendArrivalB8Failure.busy }
    return fd
  }
  static func close(_ fd: Int32) { _ = flock(fd, LOCK_UN); Darwin.close(fd) }
}

/// The registry owns both the durable reservation and its kernel liveness lease. A claim is
/// recovered only after its process releases that lease; no thread lock spans staged work.
private final class BackendArrivalB8RootValidity: @unchecked Sendable {
  struct Claim: Codable, Equatable {
    let id: String
    let subject: String
    let projects: [String]
    let revision: String
    let policy: String
  }
  typealias MarkGuard = @Sendable ([String], () throws -> Void) throws -> Void
  typealias MarkApply = @Sendable ([BackendPROJRegistry.ArrivalProjectMarkEffect]) throws -> Void
  private let lock = NSRecursiveLock()
  private let file: URL
  private var valid = true
  private var depth = 0
  private var committing: String?
  private var heldSubject: String?
  private var scope: BackendArrivalB8OwnerScope?
  private var marks: (account: CloudBrainAgentsAccount, revision: String, guardCommit: MarkGuard, apply: MarkApply)?
  init(file: URL) { self.file = file }
  private var directory: URL { file.deletingLastPathComponent() }
  private var claimFile: URL { directory.appendingPathComponent(file.lastPathComponent + ".arrival-reservation.json") }
  private func leaseFile(_ id: String) -> URL { directory.appendingPathComponent(file.lastPathComponent + ".arrival-" + id + ".lease") }
  private func readClaim() throws -> Claim? {
    guard let bytes = try BackendAccountFiles.boundedRead(claimFile, maximum: BackendPROJRegistry.maximumFileBytes) else { return nil }
    let claim = try JSONDecoder().decode(Claim.self, from: bytes)
    guard UUID(uuidString: claim.id) != nil, !claim.projects.isEmpty,
      claim.projects == Array(Set(claim.projects)).sorted(), !claim.revision.isEmpty else { throw BackendArrivalB8Failure.changed }
    return claim
  }
  private func synchronizeDirectory() throws {
    let fd = Darwin.open(directory.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
    defer { Darwin.close(fd) }
    guard fsync(fd) == 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
  }
  private func clear(_ claim: Claim) throws {
    try FileManager.default.removeItem(at: claimFile)
    try synchronizeDirectory()
    try FileManager.default.removeItem(at: leaseFile(claim.id))
    try synchronizeDirectory()
  }
  private func recoverDeadClaim() throws {
    guard let claim = try readClaim() else { return }
    // Missing liveness metadata is damage, not evidence that its owner exited.
    guard FileManager.default.fileExists(atPath: leaseFile(claim.id).path) else { throw BackendArrivalB8Failure.changed }
    let fd = try BackendArrivalB8LockFile.open(leaseFile(claim.id))
    defer { BackendArrivalB8LockFile.close(fd) }
    try clear(claim)
  }
  private func exclusive<T>(_ operation: () throws -> T) throws -> T {
    // Older file owners take their own short synchronous lock first. Contention returns busy
    // rather than waiting with the opposite owner lock held.
    guard lock.try() else { throw BackendArrivalB8Failure.busy }
    defer { lock.unlock() }
      if depth > 0 { return try operation() }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let fd = try BackendArrivalB8LockFile.open(directory.appendingPathComponent(file.lastPathComponent + ".arrival-writer.lock"))
      defer { BackendArrivalB8LockFile.close(fd) }
      depth += 1
      defer { depth -= 1 }
      return try operation()
  }
  func set(_ value: Bool) { lock.withLock { valid = value } }
  func check() throws {
    guard lock.try() else { throw BackendArrivalB8Failure.busy }
    defer { lock.unlock() }
    if !valid { throw BackendArrivalB8Failure.changed }
  }
  func withRead<T>(_ operation: () throws -> T) throws -> T {
    guard lock.try() else { throw BackendArrivalB8Failure.busy }
    defer { lock.unlock() }
      if !valid { throw BackendArrivalB8Failure.changed }
      return try operation()
  }
  func withWrite<T>(_ operation: () throws -> T) throws -> T {
    try exclusive {
      if let claim = try readClaim(), committing != claim.id { try recoverDeadClaim() }
      return try operation()
    }
  }
  func withDurableWrite<T>(_ operation: () throws -> T) throws -> T {
    try withWrite {
      valid = false
      do {
        let value = try operation()
        valid = true
        return value
      } catch { valid = false; throw error }
    }
  }
  func bind(_ scope: BackendArrivalB8OwnerScope, operation: () throws -> Void) throws {
    try exclusive {
      try recoverDeadClaim()
      try scope.fence.withMutation {
        let previous = heldSubject; heldSubject = scope.subject
        defer { heldSubject = previous }
        try operation()
      }
      self.scope = scope
      valid = true
    }
  }
  func projectMutation<T>(projects: [String], lifetime: CloudArrivalWriteLifetime,
    operation: () throws -> T) throws -> T {
    try exclusive {
      if let claim = try readClaim(), committing != claim.id { try recoverDeadClaim() }
      if committing != nil { return try operation() }
      return try guarded(nil, lifetime: lifetime, projects: projects, operation: operation)
    }
  }
  func bindMarks(account: CloudBrainAgentsAccount, bind: () throws -> Void,
    guardCommit: @escaping MarkGuard, apply: @escaping MarkApply) throws -> String {
    try exclusive {
      try recoverDeadClaim()
      try bind()
      let revision = UUID().uuidString.lowercased()
      marks = (account, revision, guardCommit, apply)
      return revision
    }
  }
  func recoverMarks(_ effects: [BackendPROJRegistry.ArrivalProjectMarkEffect]) throws {
    try exclusive {
      guard let scope, let marks, scope.directory.pathComponents.contains(marks.account.subjectHash),
        scope.device == marks.account.deviceID else { throw BackendArrivalB8Failure.ownerUnavailable }
      try scope.fence.withMutation { try marks.apply(effects) }
    }
  }
  func requireSubject(_ subject: CloudSubject, device: String, lifetime: CloudArrivalWriteLifetime) throws {
    try withRead {
      guard let scope, let marks, scope.subject == subject.sub, scope.device == device,
        scope.fence.account === lifetime,
        marks.account.subjectHash == CloudSyncBytes.hash(Data((subject.issuer + "\n" + subject.sub).utf8)) else {
        throw ArrivalFailure.identityMismatch
      }
    }
  }
  func requireMoveSubject(_ subject: String) throws {
    try withRead {
      if heldSubject == subject { return }
      guard let scope, scope.subject == subject else { throw ArrivalFailure.identityMismatch }
      try scope.fence.withMutation {}
    }
  }
  func requireMarkAccount(_ account: CloudBrainAgentsAccount, revision: String?) throws {
    try withRead {
      guard marks?.account == account, marks?.revision == revision else { throw ArrivalFailure.identityMismatch }
    }
  }
  func unbind(_ lifetime: CloudArrivalWriteLifetime) throws {
    try exclusive {
      guard scope?.fence.account === lifetime else { return }
      try recoverDeadClaim()
      scope = nil
    }
  }
  private func guarded<T>(_ claim: Claim?, lifetime: CloudArrivalWriteLifetime,
    projects: [String], operation: () throws -> T) throws -> T {
    guard valid, let scope, scope.fence.account === lifetime, let marks,
      marks.account.deviceID == scope.device,
      scope.directory.pathComponents.contains(marks.account.subjectHash),
      claim == nil || (claim?.subject == scope.subject && claim?.policy == marks.revision) else {
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    return try BackendArrivalB1FileAuthority.withMutation(account: lifetime) {
      try scope.fence.withAttachmentMutation(account: lifetime) {
        guard try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
        let previous = heldSubject; heldSubject = scope.subject
        defer { heldSubject = previous }
        if let claim, committing == claim.id { return try operation() }
        var result: Result<T, Error>?
        try marks.guardCommit(projects) { result = Result { try operation() } }
        guard let result else { throw BackendArrivalB8Failure.ownerUnavailable }
        return try result.get()
      }
    }
  }
  func reserve(projects: [String], revision: String, lifetime: CloudArrivalWriteLifetime,
    validate: () throws -> Void) throws -> (Claim, Int32) {
    try withRead {
      guard let scope, scope.fence.account === lifetime, marks != nil else { throw BackendArrivalB8Failure.ownerUnavailable }
      try lifetime.check()
      guard try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
    }
    return try exclusive {
      try recoverDeadClaim()
      return try guarded(nil, lifetime: lifetime, projects: projects) {
        try validate()
        guard let scope, let marks else { throw BackendArrivalB8Failure.ownerUnavailable }
        let claim = Claim(id: UUID().uuidString.lowercased(), subject: scope.subject,
          projects: projects, revision: revision, policy: marks.revision)
        let fd = try BackendArrivalB8LockFile.open(leaseFile(claim.id))
        do {
          let bytes = try CloudWire.canonical(claim)
          try BackendAccountFiles.writeAtomic(bytes, to: claimFile)
          try BackendCloudBrainMemoryHash.synchronize(claimFile)
          guard try Data(contentsOf: claimFile) == bytes else { throw CloudFailure.checksumMismatch }
          return (claim, fd)
        } catch { BackendArrivalB8LockFile.close(fd); throw error }
      }
    }
  }
  func commit<T>(_ claim: Claim, lifetime: CloudArrivalWriteLifetime,
    operation: () throws -> T) throws -> T {
    try exclusive {
      guard committing == nil || committing == claim.id, try readClaim() == claim else { throw BackendArrivalB8Failure.changed }
      return try guarded(claim, lifetime: lifetime, projects: claim.projects) {
        try BackendArrivalB8AtomicFiles.requireSettled(directory)
        let raw = try Data(contentsOf: file)
        let value = try NativeRPCValue.parseJSON(raw, maximumBytes: BackendPROJRegistry.maximumFileBytes)
        guard value["arrivalRootRevision"].string == claim.revision,
          value["arrivalSubject"].string == claim.subject else { throw BackendArrivalB8Failure.changed }
        let previous = committing
        committing = claim.id
        defer { committing = previous }
        return try operation()
      }
    }
  }
  func release(_ claim: Claim) {
    do {
      try exclusive {
        if try readClaim() == claim { try clear(claim) }
      }
    } catch { set(false) }
  }
}

extension BackendPROJRegistry {
  func arrivalHasProjectScope() -> Bool { arrivalScope != nil }
  func arrivalNotifyProjectEdit() async throws { await changed(try snapshot()) }
  func arrivalProjectOwns(_ action: BackendArrivalW8Delete.OwnerAction, account: CloudArrivalWriteLifetime) throws -> Bool {
    guard let scope = arrivalScope, scope.fence.account === account else { return false }
    try scope.fence.withMutation {}
    let records = state.arrivalRecords ?? .init()
    func owned(_ item: CloudDeleteItem) -> Bool {
      let id = item.id.hasPrefix("project:") ? String(item.id.dropFirst(8)) : item.id.hasPrefix("projects:") ? String(item.id.dropFirst(9)) : item.id
      return records.keys.contains("projects:" + id)
    }
    switch action {
    case .delete(_, let entries, _, _), .restore(let entries, _, _), .catalog(let entries):
      return !entries.isEmpty && entries.allSatisfy { $0.kind == "projects" && $0.payloadType == "td-arrival-definition-2" }
    case .remove(let entry, _), .removeVerified(let entry, _, _, _): return entry.kind == "projects" && entry.payloadType == "td-arrival-definition-2"
    case .recordPublication(let pending, _), .published(let pending, _): return pending.entries.allSatisfy { $0.kind == "projects" && $0.payloadType == "td-arrival-definition-2" }
    case .bringBack(let items, _), .purge(let items): return !items.isEmpty && items.allSatisfy(owned)
    case .useVersion(let id, let version): return records.original(id.hasPrefix("project:") ? "projects:" + String(id.dropFirst(8)) : id, version: version) != nil
    case .putBack(let group): return records.bins.values.contains { $0.intent.group == group.lowercased() }
    case .notHere, .binGroups, .pending: return true
    }
  }
  func arrivalProjectMark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) throws -> CloudDeleteMark? {
    try arrivalRootValidity.withRead {
      guard let scope = arrivalScope, scope.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try lease.withMutation { state.arrivalRecords?.marks[BackendArrivalB8Records.key(entry)] }
    }
  }
  func arrivalProjectCopyIds(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease) throws -> [String] {
    guard arrivalScope?.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try lease.withMutation {
      let records = state.arrivalRecords ?? .init()
      let entries: [ArrivalEntry]
      switch action {
      case .delete(_, let expected, _, _), .restore(let expected, _, _): entries = expected
      case .remove(let entry, _), .removeVerified(let entry, _, _, _): entries = [entry]
      case .bringBack(let items, _), .purge(let items):
        entries = try items.map { item in
          let id = item.id.hasPrefix("project:") ? String(item.id.dropFirst(8)) : item.id.hasPrefix("projects:") ? String(item.id.dropFirst(9)) : item.id
          guard let entry = records.active["projects:" + id] ?? records.bins["projects:" + id]?.entry else { throw BackendArrivalB8Failure.changed }
          return entry
        }
      case .putBack(let group): entries = records.bins.values.filter { $0.intent.group == group.lowercased() }.map(\.entry)
      case .useVersion(let id, let version):
        guard let entry = records.original(id.hasPrefix("project:") ? "projects:" + String(id.dropFirst(8)) : id, version: version) else { throw BackendArrivalB8Failure.changed }
        entries = [entry]
      default: entries = []
      }
      try lease.require(entries)
      return Array(Set(entries.map(\.recordId))).sorted()
    }
  }
  func arrivalProjectRows(_ ids: [String], lease: BackendArrivalW8Delete.Lease) throws -> [PROJProject] {
    guard arrivalScope?.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try lease.withMutation {
      let records = state.arrivalRecords ?? .init()
      let entries = try ids.map { id in
        guard let entry = records.active["projects:" + id] ?? records.bins["projects:" + id]?.entry else { throw BackendArrivalB8Failure.changed }
        return entry
      }
      try lease.require(entries)
      return state.projects.filter { ids.contains($0.id) }
    }
  }

  /// W8 reaches the very same registry writer. Local folder maps are retained before an entry
  /// disappears; the existing B8 originals/keeper retain the portable definition and receipt.
  func arrivalProjectAction(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease,
    serviceNow: Int64?, marks: [CloudDeleteMark], localCopies: [String: PROJProject] = [:],
    expectedProjects: [String: PROJProject?] = [:],
    markBinding: (CloudBrainAgentsAccount, String)? = nil,
    guardCommit: @Sendable ([ArrivalProjectMarkEffect], () throws -> Void) throws -> Void) throws -> BackendArrivalW8Delete.OwnerAnswer {
    switch action {
    case .pending, .notHere, .binGroups:
      return try arrivalRootValidity.withRead {
        if let (account, revision) = markBinding { try arrivalRootValidity.requireMarkAccount(account, revision: revision) }
        guard arrivalScope?.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
        return try lease.withMutation {
          guard let saved = try Self.read(fileURL), saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
          let records = saved.state.arrivalAccounts?[arrivalScope?.subject ?? ""] ?? .init()
          switch action {
          case .pending: return .pending(records.pending)
          case .notHere:
            return .marks(records.marks.compactMap { key, mark in
              guard let entry = records.active[key] ?? records.bins[key]?.entry else { return nil }
              return .init(item: BackendArrivalB8Records.item(entry), mark: mark.mark, at: mark.at)
            })
          case .binGroups:
            let known = Array(records.active.values) + records.versions.values.flatMap { $0 }
              + records.bins.values.flatMap { [$0.entry, $0.removal] }
            func restored(_ bin: BackendArrivalB8Records.Bin) -> Bool {
              guard let current = records.active[BackendArrivalB8Records.key(bin.entry)], current.removed == nil else { return false }
              var queue = current.parents, seen = Set<String>()
              while let parent = queue.popLast() {
                if parent == bin.removal.versionId { return true }
                if seen.insert(parent).inserted, let entry = known.first(where: { $0.versionId == parent }) { queue += entry.parents }
              }
              return false
            }
            let bins = records.bins.values.filter { bin in
              if restored(bin) { return false }
              guard let now = serviceNow, let at = bin.acceptedAt else { return true }
              return now < at || now - at < CloudBinGroup.retentionMilliseconds
            }
            return .groups(Dictionary(grouping: bins, by: { $0.intent.group }).values.compactMap { rows in
              guard let first = rows.first else { return nil }
              return .init(id: first.group.id, by: first.group.by, macName: first.group.macName,
                session: first.group.session, agent: first.group.agent, at: first.group.at,
                items: rows.map { BackendArrivalB8Records.item($0.entry) })
            })
          default: throw BackendArrivalW8Delete.Failure.unexpectedAnswer
          }
        }
      }
    default: break
    }
    return try arrivalRootValidity.withWrite {
      try load()
      if let (account, revision) = markBinding { try arrivalRootValidity.requireMarkAccount(account, revision: revision) }
      guard problem == nil, let scope = arrivalScope, scope.fence.account === lease.account else { throw BackendArrivalB8Failure.ownerUnavailable }
      var answer: BackendArrivalW8Delete.OwnerAnswer?
      try lease.withMutation {
        try scope.fence.withAttachmentMutation(account: lease.account) {
          guard try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
          var desired: [String: CloudDeleteMark] = [:]
          var cleared = Set<String>()
          func entity(_ id: String) -> String {
            id.hasPrefix("project:") ? id : "project:" + (id.hasPrefix("projects:") ? String(id.dropFirst(9)) : id)
          }
          switch action {
          case .delete(let items, _, let deleteScope, let actor):
            for item in items {
              if deleteScope == .cloud { desired[entity(item.id)] = .init(place: entity(item.id), mark: .onlyOnThisMac, at: actor.at) }
              else { cleared.insert(entity(item.id)) }
            }
          case .removeVerified(let entry, let intent, _, _):
            if intent.scope == .cloud { desired[entity(entry.recordId)] = .init(place: entity(entry.recordId), mark: .onlyOnThisMac, at: intent.at) }
            else { cleared.insert(entity(entry.recordId)) }
          case .bringBack(let items, _): cleared = Set(items.map { entity($0.id) })
          case .restore(let entries, _, _): cleared = Set(entries.map { entity($0.recordId) })
          case .putBack(let group):
            cleared = Set((state.arrivalRecords?.bins.values.filter { $0.intent.group == group.lowercased() } ?? []).map { entity($0.entry.recordId) })
          default: break
          }
          let effects = Set(desired.keys).union(cleared).sorted().map { id in
            ArrivalProjectMarkEffect(entity: id, before: marks.first { $0.place == id }, after: desired[id])
          }
          try guardCommit(effects) {
            var next = state
            var records = next.arrivalRecords ?? .init()
            let previous = records
            let supplied: [ArrivalEntry]
            switch action {
            case .delete(_, let expected, _, _), .restore(let expected, _, _): supplied = expected
            case .remove(let entry, _), .removeVerified(let entry, _, _, _): supplied = [entry]
            default: supplied = []
            }
            guard supplied.allSatisfy({ $0.kind == "projects" && $0.payloadType == "td-arrival-definition-2" }) else { throw BackendArrivalW8Delete.Failure.unavailable }
            try lease.require(supplied)
            for (id, snapshot) in expectedProjects {
              guard state.projects.first(where: { $0.id == id }) == snapshot else { throw BackendArrivalB8Failure.changed }
            }
            let mapped: BackendArrivalW8Delete.OwnerAction
            func keys(_ items: [CloudDeleteItem]) -> [CloudDeleteItem] {
              items.map { item in
                let id = item.id.hasPrefix("project:") ? String(item.id.dropFirst(8)) : item.id.hasPrefix("projects:") ? String(item.id.dropFirst(9)) : item.id
                return .init(id: "projects:" + id, kind: "project", name: item.name, place: item.place)
              }
            }
            switch action {
            case .delete(let items, let expected, let scope, let actor): mapped = .delete(keys(items), expected, scope, actor)
            case .bringBack(let items, let destination): mapped = .bringBack(keys(items), destination)
            default: mapped = action
            }
            switch mapped {
            case .delete(let items, let expected, let deleteScope, let actor):
              let publication = try BackendArrivalW8Delete.publication(expected, scope: deleteScope, actor: actor)
              let pending = BackendArrivalW8Delete.PendingPublication(entries: publication.entries, intent: publication.intent)
              guard Set(items.map(\.id)) == Set(expected.map(BackendArrivalB8Records.key)) else { throw BackendArrivalB8Failure.changed }
              let group = CloudBinGroup(id: actor.group, by: actor.by, macName: actor.macName,
                session: actor.session, agent: actor.agent, at: actor.at, items: items)
              if !records.pending.contains(pending) {
                for original in expected {
                  let key = BackendArrivalB8Records.key(original)
                  guard records.active[key] == original,
                    let removal = publication.entries.first(where: { BackendArrivalB8Records.key($0) == key }) else { throw BackendArrivalB8Failure.changed }
                  guard let current = state.projects.first(where: { $0.id == original.recordId }) else { throw BackendArrivalB8Failure.changed }
                  let definition = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(original.payload))
                  let mapped = current.folders.allSatisfy { path in
                    guard let root = state.arrivalRoots?[current.id]?[path] else { return false }
                    return definition.roots.contains { $0.rootId == root }
                  }
                  guard definition.name == current.name, definition.iconRef == nil || definition.iconRef == current.icon,
                    definition.leadSeatId == (current.lead.hasPrefix("agent:") ? current.lead : nil),
                    mapped else { throw BackendArrivalB8Failure.changed }
                  records.bins[key] = .init(entry: original, removal: removal,
                    intent: try BackendArrivalW8Delete.intent(removal), group: group, acceptedAt: nil)
                  if deleteScope == .everywhere { records.active[key] = nil }
                }
                records.pending.append(pending)
              } else {
                guard expected.allSatisfy({ records.bins[BackendArrivalB8Records.key($0)]?.entry == $0 }) else { throw BackendArrivalB8Failure.changed }
              }
              answer = .group(group)
            case .bringBack(let items, let destination):
              for item in items {
                let id = String(item.id.dropFirst(9))
                guard let original = records.active[item.id] ?? records.bins[item.id]?.entry else { throw BackendArrivalB8Failure.changed }
                if destination == .cloud {
                  let restored = try BackendArrivalB8Records.definition(kind: "projects", id: id, project: original.projectId,
                    value: original.payload, device: scope.device, epoch: scope.epoch,
                    parent: records.bins[item.id]?.removal ?? original, at: serviceNow ?? CloudSyncBytes.now(), seedParents: [original.versionId])
                  guard try records.adopt(restored) else { throw BackendArrivalB8Failure.changed }
                }
              }
              answer = .items(items.map { .init(id: "project:" + String($0.id.dropFirst(9)), kind: "project", name: $0.name, place: $0.place) })
            case .putBack(let group):
              guard !records.pending.contains(where: { $0.intent.group == group.lowercased() }) else { throw BackendArrivalB8Failure.busy }
              let bins = records.bins.filter { $0.value.intent.group == group.lowercased() }
              for (key, bin) in bins where records.active[key] == nil {
                if let now = serviceNow, let accepted = bin.acceptedAt,
                  now >= accepted, now - accepted >= CloudBinGroup.retentionMilliseconds { throw BackendArrivalW8Delete.Failure.expired }
                let restored = try BackendArrivalB8Records.definition(kind: "projects", id: bin.entry.recordId, project: bin.entry.projectId,
                  value: bin.entry.payload, device: scope.device, epoch: scope.epoch,
                  parent: bin.removal, at: serviceNow ?? CloudSyncBytes.now(), seedParents: [bin.entry.versionId])
                guard try records.adopt(restored) else { throw BackendArrivalB8Failure.changed }
              }
              answer = .items(bins.values.map { BackendArrivalB8Records.item($0.entry) })
            case .restore(let entries, let latest, let group):
              try lease.require(latest)
              var restored: [ArrivalEntry] = []
              for original in entries {
                let key = BackendArrivalB8Records.key(original)
                guard let bin = records.bins[key], bin.intent.group == group.lowercased(), bin.entry == original else { throw BackendArrivalB8Failure.changed }
                if let now = serviceNow, let accepted = bin.acceptedAt,
                  now >= accepted, now - accepted >= CloudBinGroup.retentionMilliseconds { throw BackendArrivalW8Delete.Failure.expired }
                let head = latest.first { BackendArrivalB8Records.key($0) == key }
                if head?.removed == nil, head != nil { continue }
                let material = records.active[key] ?? original
                let authored = try BackendArrivalB8Records.definition(kind: "projects", id: original.recordId,
                  project: original.projectId, value: material.payload, device: scope.device, epoch: scope.epoch,
                  parent: head ?? bin.removal, at: serviceNow ?? CloudSyncBytes.now(), seedParents: [material.versionId])
                guard try records.adopt(authored) else { throw BackendArrivalB8Failure.changed }
                restored.append(authored)
              }
              answer = .entries(restored)
            case .recordPublication(let pending, let receipt):
              _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
              guard let i = records.pending.firstIndex(of: pending),
                records.pending[i].publicationReceipt == nil || records.pending[i].publicationReceipt == receipt else { throw BackendArrivalB8Failure.changed }
              records.pending[i] = .init(entries: pending.entries, intent: pending.intent, publicationReceipt: receipt)
              answer = .done
            case .published(let pending, let receipt):
              try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
              guard records.pending.first(where: { $0 == pending })?.publicationReceipt == receipt else { throw BackendArrivalB8Failure.changed }
              answer = try records.perform(mapped, device: scope.device, epoch: scope.epoch)
            case .useVersion(let id, let version):
              let key = id.hasPrefix("project:") ? "projects:" + String(id.dropFirst(8)) : id
              guard let original = records.original(key, version: version), original.kind == "projects" else { throw BackendArrivalB8Failure.changed }
              try lease.require([original])
              _ = try records.selectVersion(key, version: version, device: scope.device, epoch: scope.epoch)
              answer = .done
            case .purge(let items):
              for item in keys(items) {
                guard records.active[item.id] == nil, !records.pending.contains(where: { $0.entries.contains { BackendArrivalB8Records.key($0) == item.id } }),
                  let bin = records.bins[item.id] else { throw BackendArrivalB8Failure.changed }
                try lease.require([bin.entry])
                guard let keeper = arrivalKeeper else { throw BackendArrivalB8Failure.ownerUnavailable }
                try keeper.arrivalPurge(itemKey: "arrival-b8:" + item.id)
                records.bins[item.id] = nil
              }
              answer = .done
            case .removeVerified(let entry, _, _, _):
              if let original = records.active[BackendArrivalB8Records.key(entry)] {
                guard entry.parents.contains(original.versionId) || records.verifiedRemovals[BackendArrivalB8Records.key(entry)]?.entry == entry else { throw BackendArrivalB8Failure.changed }
              } else if state.projects.contains(where: { $0.id == entry.recordId }), records.verifiedRemovals[BackendArrivalB8Records.key(entry)]?.entry != entry {
                throw BackendArrivalB8Failure.changed
              }
              answer = try records.perform(mapped, device: scope.device, epoch: scope.epoch)
            case .catalog:
              // Verified catalog originals are retained by arrivalB8Catalog before placement.
              throw BackendArrivalW8Delete.Failure.invalidHistory
            case .remove, .notHere, .binGroups, .pending:
              answer = try records.perform(mapped, device: scope.device, epoch: scope.epoch)
            }
            var changedKeys = Set(Set(previous.active.keys).union(records.active.keys).filter {
              $0.hasPrefix("projects:") && previous.active[$0] != records.active[$0]
            })
            if case .bringBack(let items, _) = mapped { changedKeys.formUnion(items.map(\.id)) }
            for key in changedKeys where records.active[key] == nil {
              let id = String(key.dropFirst(9))
              next.projects.removeAll { $0.id == id }
              if next.activeProjectID == id { next.activeProjectID = nil }
            }
            for entry in records.active.values where changedKeys.contains(BackendArrivalB8Records.key(entry)) && entry.kind == "projects" && entry.removed == nil {
              let definition = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(entry.payload))
              var project = next.projects.first { $0.id == entry.recordId }
                ?? localCopies[entry.recordId]
                ?? PROJProject(id: entry.recordId, name: definition.name)
              project.name = definition.name
              if let icon = definition.iconRef { project.icon = icon }
              if let lead = definition.leadSeatId { project.lead = lead }
              try Self.validate(project)
              if let i = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[i] = project }
              else { next.projects.append(project) }
            }
            next.arrivalRecords = records
            if !effects.isEmpty {
              if next.arrivalProjectMarks == nil { next.arrivalProjectMarks = [:] }
              next.arrivalProjectMarks?[scope.subject] = effects
            }
            try persist(next)
          }
          if !effects.isEmpty {
            var settled = state
            settled.arrivalProjectMarks?[scope.subject] = nil
            if var records = settled.arrivalRecords {
              for effect in effects { records.marks["projects:" + String(effect.entity.dropFirst(8))] = nil }
              settled.arrivalRecords = records
            }
            arrivalApplyingProjectMarks = true
            defer { arrivalApplyingProjectMarks = false }
            try persist(settled)
          }
        }
      }
      guard let answer else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
      if case .group(let group) = answer {
        return .group(.init(id: group.id, by: group.by, macName: group.macName, session: group.session,
          agent: group.agent, at: group.at, items: group.items.map { item in
            .init(id: item.id.hasPrefix("projects:") ? "project:" + String(item.id.dropFirst(9)) : item.id,
              kind: item.kind, name: item.name, place: item.place)
          }))
      }
      return answer
    }
  }

  struct ArrivalPathMove: Codable, Sendable {
    let repository: String
    let source: String
    let relativePath: [String]
    let resource: String
  }
  func arrivalPreparePathMove(projectId: String, rootId: String,
    reservation: ArrivalRootReservation) throws -> [ArrivalPathMove]? {
    guard reservation.belongs(to: arrivalRootValidity, projects: [projectId]) else { throw BackendArrivalB8Failure.changed }
    return try reservation.withCommit {
      guard let ledger = arrivalMoveLedger else { return nil }
      guard let project = state.projects.first(where: { $0.id == projectId }),
        let source = project.folders.first(where: { state.arrivalRoots?[projectId]?[$0] == rootId }) else { return [] }
      guard FileManager.default.fileExists(atPath: source) else { return nil }
      var moves: [ArrivalPathMove] = []
      for receipt in try ledger.arrivalAliases() {
        for alias in receipt.aliases where alias.path.projectId == projectId && alias.path.rootId == rootId {
          let path = alias.path.segments.reduce(URL(fileURLWithPath: source)) { $0.appendingPathComponent($1) }
          let observed = try Self.arrivalResource(path)
          guard observed == alias.node else { throw BackendArrivalB8Failure.changed }
          if !moves.contains(where: { $0.repository == receipt.repositoryId && $0.relativePath == alias.path.segments }) {
            moves.append(.init(repository: receipt.repositoryId, source: path.path, relativePath: alias.path.segments, resource: observed))
          }
        }
      }
      return moves
    }
  }

  private struct ArrivalPathIntent: Codable {
    let subject: String
    let file: URL
    let before: Data?
    let after: Data
    let registryBefore: Data
    let revision: String
    var moves: [ArrivalMoveReceipt]?
  }
  private nonisolated var arrivalPathJournal: URL {
    fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".arrival-path-map.json")
  }
  nonisolated func arrivalWithPathStage<T>(_ operation: () throws -> T) throws -> T {
    try arrivalRootValidity.withWrite(operation)
  }
  /// The path actor supplies its real retained writer lease. The two owners commit from one
  /// write-ahead record, so a crash cannot publish a new map with an old root revision.
  func arrivalCommitPathMap(file: URL, before: Data?, after: Data, lease: BackendAccountWriterLease,
    reservation: ArrivalRootReservation, evidence: BackendArrivalPathMoveEvidence? = nil) throws {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    try reservation.withCommit {
      guard reservation.belongs(to: arrivalRootValidity, projects: []),
        !FileManager.default.fileExists(atPath: arrivalPathJournal.path) else { throw BackendArrivalB8Failure.busy }
      try arrivalValidatePathFile(file, scope: scope)
      let raw = try NativeRPCValue.parseJSON(after, maximumBytes: max(after.count, 1))
      guard let issuer = raw["subject"]["issuer"].string, let subject = raw["subject"]["sub"].string else { throw ArrivalFailure.invalidWire }
      try arrivalRootValidity.requireSubject(.init(issuer: issuer, sub: subject), device: scope.device, lifetime: scope.fence.account)
      guard try BackendAccountFiles.boundedRead(file, maximum: Int.max) == before else { throw BackendArrivalB8Failure.changed }
      let revision = UUID().uuidString.lowercased()
      var moves: [ArrivalMoveReceipt] = []
      if let evidence {
        guard reservation.belongs(to: arrivalRootValidity, projects: [evidence.projectId]),
          raw["maps"].elements?.contains(where: { $0["projectId"].string == evidence.projectId
            && $0["rootId"].string == evidence.rootId && $0["canonicalPath"].string == evidence.destination
            && $0["deviceId"].string == scope.device }) == true else { throw BackendArrivalB8Failure.changed }
        for association in evidence.associations {
          if FileManager.default.fileExists(atPath: association.source) {
            guard try Self.arrivalResource(URL(fileURLWithPath: association.source)) == association.resource else { throw BackendArrivalB8Failure.changed }
          }
          let target = association.relativePath.reduce(URL(fileURLWithPath: evidence.destination)) { $0.appendingPathComponent($1) }
          let observed = try Self.arrivalResource(target)
          if association.source == target.path {
            guard association.resource == observed else { throw BackendArrivalB8Failure.changed }
            continue
          }
          moves.append(ArrivalMoveReceipt(id: UUID().uuidString.lowercased(), subject: scope.subject,
            repositoryId: association.repository, projectId: evidence.projectId, rootId: evidence.rootId,
            before: association.resource, after: observed, source: association.source,
            destination: target.path, revision: revision, adopted: association.resource == observed, rootDestination: evidence.destination))
        }
      }
      let intent = ArrivalPathIntent(subject: scope.subject, file: file, before: before, after: after,
        registryBefore: try Data(contentsOf: fileURL), revision: revision, moves: moves)
      try BackendAccountFiles.writeAtomic(CloudWire.canonical(intent), to: arrivalPathJournal)
      try BackendCloudBrainMemoryHash.synchronize(arrivalPathJournal)
      try withExtendedLifetime(lease) { try arrivalRecoverPathMap(subject: scope.subject, heldPathFile: file) }
    }
  }
  private func arrivalValidatePathFile(_ file: URL, scope: BackendArrivalB8OwnerScope) throws {
    let accountDirectory = scope.directory.deletingLastPathComponent()
    guard file.isFileURL, file.standardizedFileURL == file, file != fileURL,
      file.path.hasPrefix(accountDirectory.path + "/"),
      file != arrivalPathJournal, file != arrivalMoveJournal else { throw ArrivalPathFailure.unsafeParent }
    _ = try BackendArrivalB2CodeOwners.directoryIdentity(file.deletingLastPathComponent())
    if FileManager.default.fileExists(atPath: file.path) {
      let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
      guard info.isRegularFile == true, info.isSymbolicLink != true else { throw ArrivalPathFailure.unsafeParent }
    }
  }
  private func arrivalRecoverPathMap(subject: String, heldPathFile: URL? = nil) throws {
    guard FileManager.default.fileExists(atPath: arrivalPathJournal.path) else { return }
    guard let scope = arrivalScope, scope.subject == subject,
      let bytes = try BackendAccountFiles.boundedRead(arrivalPathJournal, maximum: Int.max) else { throw BackendArrivalB8Failure.ownerUnavailable }
    let intent = try JSONDecoder().decode(ArrivalPathIntent.self, from: bytes)
    guard intent.subject == subject else { throw BackendArrivalB8Failure.changed }
    try arrivalValidatePathFile(intent.file, scope: scope)
    let recoveredLease: BackendAccountWriterLease? = try (heldPathFile == intent.file ? nil : BackendAccountWriterLease(file: intent.file))
    try withExtendedLifetime(recoveredLease) {
      let current = try BackendAccountFiles.boundedRead(intent.file, maximum: Int.max)
      guard current == intent.before || current == intent.after,
        let saved = try Self.read(fileURL), saved.skipped == 0 else { throw BackendArrivalB8Failure.changed }
      let before = try Data(contentsOf: fileURL)
      guard before == intent.registryBefore || saved.state.arrivalRootRevision == intent.revision else { throw BackendArrivalB8Failure.changed }
      if current != intent.after {
        try BackendAccountFiles.writeAtomic(intent.after, to: intent.file)
        try BackendCloudBrainMemoryHash.synchronize(intent.file)
      }
      guard try Data(contentsOf: intent.file) == intent.after else { throw CloudFailure.checksumMismatch }
      if saved.state.arrivalRootRevision != intent.revision {
        state = saved.state; loaded = true
        arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
        var next = state
        next.arrivalRootRevision = intent.revision
        let raw = try NativeRPCValue.parseJSON(intent.after, maximumBytes: max(intent.after.count, 1))
        let old = try intent.before.map { try NativeRPCValue.parseJSON($0, maximumBytes: max($0.count, 1)) }
        for row in raw["maps"].elements ?? [] where row["deviceId"].string == scope.device {
          let map = try JSONDecoder().decode(CloudPathMap.self, from: row.encodedJSON())
          if old?["maps"].elements?.contains(row) == true { continue }
          guard UUID(uuidString: map.rootId) != nil, let i = next.projects.firstIndex(where: { $0.id == map.projectId }),
            map.canonicalPath.hasPrefix("/"), !map.canonicalPath.contains("\0") else { throw BackendArrivalB8Failure.changed }
          _ = try Self.arrivalResource(URL(fileURLWithPath: map.canonicalPath))
          guard !next.projects.contains(where: { $0.id != map.projectId && $0.folders.contains(map.canonicalPath) }) else { throw BackendArrivalB8Failure.changed }
          let replaced = next.projects[i].folders.filter { next.arrivalRoots?[map.projectId]?[$0] == map.rootId }
          next.projects[i].folders.removeAll { replaced.contains($0) }
          if !next.projects[i].folders.contains(map.canonicalPath) { next.projects[i].folders.append(map.canonicalPath) }
          var roots = next.arrivalRoots ?? [:]
          for path in replaced { roots[map.projectId]?[path] = nil }
          roots[map.projectId, default: [:]][map.canonicalPath] = map.rootId
          next.arrivalRoots = roots
          if next.arrivalMapped == nil { next.arrivalMapped = [:] }
          next.arrivalMapped?[map.projectId + "\n" + map.rootId] = map.canonicalPath
          next.arrivalRootAuthority = true
        }
        if next.arrivalMoves == nil { next.arrivalMoves = [:] }
        for move in intent.moves ?? [] { next.arrivalMoves?[move.id] = move }
        arrivalWritingPathMap = true
        defer { arrivalWritingPathMap = false }
        try persist(next)
        cloudMapped = next.arrivalMapped ?? [:]
        cloudRoots = next.arrivalRoots ?? cloudRoots
      }
      try FileManager.default.removeItem(at: arrivalPathJournal)
      try arrivalSynchronizeRegistryDirectory()
      try arrivalFinishMoveAdoptions(subject: subject)
    }
  }
  private func arrivalSynchronizeRegistryDirectory() throws {
    let fd = Darwin.open(fileURL.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
    defer { Darwin.close(fd) }
    guard fsync(fd) == 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
  }

  private struct ArrivalMoveIntent: Codable {
    let id: String
    let subject: String
    let repository: String
    let project: String
    let root: String
    let source: String
    let destination: String
    let resource: String
    let before: Data
    let revision: String
  }
  private nonisolated var arrivalMoveJournal: URL {
    fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".arrival-move.json")
  }
  private nonisolated static func arrivalResource(_ url: URL) throws -> String {
    try BackendArrivalB2CodeOwners.directoryIdentity(url)
  }
  /// Retains the existing code owner only; binding opens no ledger and performs no recovery IO.
  public func arrivalBindMoveLedger(_ ledger: BackendCodeBackupLedger) { arrivalMoveLedger = ledger }
  /// The short same-filesystem rename uses S2's actual edit/session exclusion. Cross-volume
  /// bytes are staged and verified by the existing path restore owner, which issues the private
  /// import evidence consumed by arrivalCommitPathMap; no copy runs under an account lock here.
  func arrivalMoveRegisteredRoot(projectId: String, rootId: String, repositoryId: String,
    destination: URL, ledger: BackendCodeBackupLedger, sourceId: String,
    files: BackendArrivalB1FileAuthority, reservation: ArrivalRootReservation,
    move: @Sendable (URL, URL) throws -> Void = { source, destination in
      guard Darwin.rename(source.path, destination.path) == 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
    }) throws -> String {
    guard reservation.belongs(to: arrivalRootValidity, projects: [projectId]), let scope = arrivalScope,
      !sourceId.isEmpty,
      let project = state.projects.first(where: { $0.id == projectId }),
      let path = project.folders.first(where: { state.arrivalRoots?[projectId]?[$0] == rootId }) else { throw BackendArrivalB8Failure.changed }
    let source = URL(fileURLWithPath: path)
    let target = destination.standardizedFileURL
    guard destination.isFileURL, target.path == destination.path, target.path != source.path,
      !target.path.hasPrefix(source.path + "/"), !source.path.hasPrefix(target.path + "/"),
      !FileManager.default.fileExists(atPath: target.path) else { throw ArrivalPathFailure.unsafeParent }
    let oldResource = try Self.arrivalResource(source)
    guard try ledger.arrivalAliases().contains(where: { receipt in
      receipt.repositoryId == repositoryId && receipt.aliases.contains { alias in
        alias.node == oldResource && alias.path.projectId == projectId && alias.path.rootId == rootId && alias.path.segments.isEmpty
      }
    }) else { throw BackendArrivalB8Failure.changed }
    arrivalMoveLedger = ledger
    var id = ""
    try reservation.withCommit {
      try files.withCapture(sourceId: sourceId) {
        let before = try Data(contentsOf: fileURL)
        let intent = ArrivalMoveIntent(id: UUID().uuidString.lowercased(), subject: scope.subject,
          repository: repositoryId, project: projectId, root: rootId, source: source.path, destination: target.path,
          resource: oldResource, before: before, revision: UUID().uuidString.lowercased())
        guard try Self.arrivalResource(source) == oldResource else { throw BackendArrivalB8Failure.changed }
        try BackendAccountFiles.writeAtomic(CloudWire.canonical(intent), to: arrivalMoveJournal)
        try BackendCloudBrainMemoryHash.synchronize(arrivalMoveJournal)
        try move(source, target)
        try BackendCloudBrainMemoryHash.synchronizeDirectory(source.deletingLastPathComponent())
        try BackendCloudBrainMemoryHash.synchronizeDirectory(target.deletingLastPathComponent())
        try arrivalRecoverMove(subject: scope.subject)
        id = intent.id
      }
    }
    return id
  }
  private func arrivalRecoverMove(subject: String) throws {
    guard let bytes = try BackendAccountFiles.boundedRead(arrivalMoveJournal, maximum: Self.maximumFileBytes * 2) else { return }
    let intent = try JSONDecoder().decode(ArrivalMoveIntent.self, from: bytes)
    guard intent.subject == subject, UUID(uuidString: intent.id) != nil,
      intent.source != intent.destination else { throw BackendArrivalB8Failure.changed }
    let source = URL(fileURLWithPath: intent.source), destination = URL(fileURLWithPath: intent.destination)
    if FileManager.default.fileExists(atPath: source.path) {
      guard !FileManager.default.fileExists(atPath: destination.path), try Self.arrivalResource(source) == intent.resource,
        try Data(contentsOf: fileURL) == intent.before else { throw BackendArrivalB8Failure.changed }
      try arrivalClearMoveJournal()
      return
    }
    let resource = try Self.arrivalResource(destination)
    guard resource == intent.resource,
      let saved = try Self.read(fileURL), saved.skipped == 0 else { throw BackendArrivalB8Failure.changed }
    try BackendCloudBrainMemoryHash.synchronizeDirectory(source.deletingLastPathComponent())
    try BackendCloudBrainMemoryHash.synchronizeDirectory(destination.deletingLastPathComponent())
    if let receipt = saved.state.arrivalMoves?[intent.id] {
      guard receipt.after == resource,
        saved.state.arrivalRootRevision == receipt.revision else { throw BackendArrivalB8Failure.changed }
    } else {
      guard try Data(contentsOf: fileURL) == intent.before,
        let index = saved.state.projects.firstIndex(where: { $0.id == intent.project }),
        saved.state.projects[index].folders.contains(intent.source),
        saved.state.arrivalRoots?[intent.project]?[intent.source] == intent.root else { throw BackendArrivalB8Failure.changed }
      state = saved.state; loaded = true
      arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
      var next = state
      next.projects[index].folders = next.projects[index].folders.map { $0 == intent.source ? intent.destination : $0 }.sorted()
      next.arrivalRoots?[intent.project]?[intent.source] = nil
      next.arrivalRoots?[intent.project]?[intent.destination] = intent.root
      next.arrivalMapped = (next.arrivalMapped ?? [:]).merging([intent.project + "\n" + intent.root: intent.destination]) { _, new in new }
      next.arrivalRootRevision = intent.revision
      next.arrivalRootAuthority = true
      next.arrivalSubject = subject
      if next.arrivalMoves == nil { next.arrivalMoves = [:] }
      next.arrivalMoves?[intent.id] = ArrivalMoveReceipt(id: intent.id, subject: subject, repositoryId: intent.repository,
        projectId: intent.project, rootId: intent.root, before: intent.resource, after: resource,
        source: intent.source, destination: intent.destination, revision: intent.revision, adopted: true, rootDestination: intent.destination)
      arrivalMoving = true
      defer { arrivalMoving = false }
      try persist(next)
      cloudMapped = next.arrivalMapped ?? [:]
      cloudRoots[intent.project]?[intent.source] = nil
      cloudRoots[intent.project, default: [:]][intent.destination] = intent.root
    }
    try arrivalClearMoveJournal()
    try arrivalFinishMoveAdoptions(subject: subject)
  }
  private func arrivalFinishMoveAdoptions(subject: String) throws {
    guard let saved = try Self.read(fileURL) else { return }
    guard saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
    let pending = (saved.state.arrivalMoves ?? [:]).values.filter { $0.subject == subject && $0.adopted != true }
    guard !pending.isEmpty else { return }
    state = saved.state; loaded = true
    arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
    arrivalAdoptingMove = true
    defer { arrivalAdoptingMove = false }
    for receipt in pending {
      // A same-filesystem rename retains its existing resource identity. Cross-disk adoption is excluded.
      guard receipt.before == receipt.after else { throw BackendArrivalB8Failure.ownerUnavailable }
      var next = state
      next.arrivalMoves?[receipt.id]?.adopted = true
      try persist(next)
    }
  }

  private func arrivalClearMoveJournal() throws {
    try FileManager.default.removeItem(at: arrivalMoveJournal)
    try arrivalSynchronizeRegistryDirectory()
  }
  public nonisolated func arrivalVerifyMoveReceipt(_ receiptId: String,
    repositoryId: String, resourceIdentity: String) throws {
    try arrivalRootValidity.withRead {
      try BackendArrivalB8AtomicFiles.requireSettled(fileURL.deletingLastPathComponent())
      guard !FileManager.default.fileExists(atPath: arrivalMoveJournal.path),
        let saved = try Self.read(fileURL), saved.skipped == 0, let receipt = saved.state.arrivalMoves?[receiptId],
        receipt.id == receiptId, receipt.repositoryId == repositoryId, receipt.after == resourceIdentity,
        receipt.subject == saved.state.arrivalSubject, receipt.revision == saved.state.arrivalRootRevision,
        receipt.source != receipt.destination,
        saved.state.arrivalRoots?[receipt.projectId]?[receipt.rootDestination ?? receipt.destination] == receipt.rootId,
        saved.state.projects.contains(where: { $0.id == receipt.projectId && $0.folders.contains(receipt.rootDestination ?? receipt.destination) }),
        try Self.arrivalResource(URL(fileURLWithPath: receipt.destination)) == receipt.after else { throw BackendArrivalB8Failure.changed }
      try arrivalRootValidity.requireMoveSubject(receipt.subject)
    }
  }

  enum ArrivalProjectEdit: Sendable {
    case lean(PROJProject), restore(PROJProject), save(PROJProject), remove(String)
    var id: String {
      switch self {
      case .lean(let project), .restore(let project), .save(let project): project.id
      case .remove(let id): id
      }
    }
  }
  /// The lean keeper owns the supplied synchronous mark/original check. This registry owns
  /// comparison and the actual save: neither half suspends between comparison and commit.
  func arrivalEditProject(_ edit: ArrivalProjectEdit, expecting: PROJProject?,
    account: CloudBrainAgentsAccount?, bindingRevision: String?, lease: BackendArrivalW8Delete.Lease?,
    guardCommit: @escaping @Sendable (() throws -> Void) throws -> Void) throws {
    try arrivalRootValidity.withWrite {
      try load()
      guard problem == nil, state.projects.first(where: { $0.id == edit.id }) == expecting else {
        throw BackendArrivalB8Failure.changed
      }
      if let account { try arrivalRootValidity.requireMarkAccount(account, revision: bindingRevision) }
      let commit = { [self] () throws -> Void in
        try guardCommit {
        switch edit {
        case .lean(let project): try cloudLeanWrite(project)
        case .restore(let project): try cloudPutBackEntryOnly(project)
        case .remove(let id): try cloudDeleteEntryOnly(id)
        case .save(var project):
          try Self.validate(project)
          project.folders = Array(Set(project.folders.map(PROJProjects.normalize))).sorted()
          var next = state
          if let i = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[i] = project }
          else { next.projects.append(project) }
          try persist(next)
        }
        }
      }
      if let scope = arrivalScope {
        guard account != nil else { throw BackendArrivalB8Failure.ownerUnavailable }
        if let lease {
          guard scope.fence.account === lease.account else { throw ArrivalFailure.identityMismatch }
          try lease.withMutation {
            try scope.fence.withAttachmentMutation(account: lease.account) {
              guard try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
              try commit()
            }
          }
        } else {
          try scope.fence.withMutation {
            guard try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
            try commit()
          }
        }
      } else if let lease { try lease.withMutation { try commit() } }
      else { try commit() }
    }
  }

  /// Called by the existing lean owner while binding its SAME ledger. Account rebinding and
  /// mark reads therefore cannot cross a registry commit with an older ledger attachment.
  nonisolated func arrivalBindProjectMarks(account: CloudBrainAgentsAccount, bind: () throws -> Void,
    guardCommit: @escaping @Sendable ([String], () throws -> Void) throws -> Void,
    apply: @escaping @Sendable ([ArrivalProjectMarkEffect]) throws -> Void) throws -> String {
    try arrivalRootValidity.bindMarks(account: account, bind: bind, guardCommit: guardCommit, apply: apply)
  }

  public func arrivalReserveRoots(projectIds: [String], expectedRevision: String,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalRootReservation {
    try requireWritable()
    guard let subject = arrivalScope?.subject else { throw BackendArrivalB8Failure.ownerUnavailable }
    let ids = Array(Set(projectIds)).sorted()
    guard !ids.isEmpty, ids.allSatisfy({ PROJProjects.isValidID($0) && $0 != PROJProjects.independentID }),
      !expectedRevision.isEmpty else { throw CloudFailure.invalidRequest }
    let file = fileURL
    let (claim, descriptor) = try arrivalRootValidity.reserve(projects: ids,
      revision: expectedRevision, lifetime: lifetime) {
        try Self.arrivalValidateRoots(file: file, projects: ids, revision: expectedRevision, subject: subject)
      }
    return ArrivalRootReservation(owner: arrivalRootValidity, claim: claim, descriptor: descriptor,
      lifetime: lifetime, validate: { try Self.arrivalValidateRoots(file: file, projects: ids, revision: expectedRevision, subject: subject) })
  }
  func arrivalReservePathRoots(projectIds: [String], expectedRevision: String,
    subject: CloudSubject, device: String, lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalRootReservation {
    try arrivalRootValidity.requireSubject(subject, device: device, lifetime: lifetime)
    return try await arrivalReserveRoots(projectIds: projectIds, expectedRevision: expectedRevision, lifetime: lifetime)
  }
  func arrivalValidatePathBinding(subject: CloudSubject, device: String, lifetime: CloudArrivalWriteLifetime) throws {
    try arrivalRootValidity.requireSubject(subject, device: device, lifetime: lifetime)
  }

  private static func arrivalValidateRoots(file: URL, projects: [String], revision: String, subject: String) throws {
    try BackendArrivalB8AtomicFiles.requireSettled(file.deletingLastPathComponent())
    for suffix in [".arrival-move.json", ".arrival-path-map.json"] {
      guard !FileManager.default.fileExists(atPath: file.path + suffix) else { throw BackendArrivalB8Failure.busy }
    }
    guard let saved = try read(file), saved.skipped == 0,
      saved.state.arrivalRootRevision == revision,
      saved.state.arrivalSubject == subject,
      saved.state.arrivalProjectMarks?.values.allSatisfy(\.isEmpty) != false,
      saved.state.arrivalMoves?.values.allSatisfy({ $0.adopted == true }) != false,
      projects.allSatisfy({ id in saved.state.projects.contains { $0.id == id } }) else {
      throw BackendArrivalB8Failure.changed
    }
    for project in saved.state.projects where projects.contains(project.id) {
      for path in project.folders {
        guard let root = saved.state.arrivalRoots?[project.id]?[path], UUID(uuidString: root) != nil else {
          throw BackendArrivalB8Failure.ownerUnavailable
        }
      }
    }
  }

  public final class ArrivalRootReservation: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let owner: BackendArrivalB8RootValidity
    private let claim: BackendArrivalB8RootValidity.Claim
    private let lifetime: CloudArrivalWriteLifetime
    private let validate: @Sendable () throws -> Void
    private var descriptor: Int32?
    fileprivate init(owner: BackendArrivalB8RootValidity, claim: BackendArrivalB8RootValidity.Claim,
      descriptor: Int32, lifetime: CloudArrivalWriteLifetime, validate: @escaping @Sendable () throws -> Void) {
      self.owner = owner; self.claim = claim; self.descriptor = descriptor
      self.lifetime = lifetime; self.validate = validate
    }
    public func withCommit<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard descriptor != nil else { throw BackendArrivalB8Failure.changed }
        return try owner.commit(claim, lifetime: lifetime) {
          try validate()
          return try operation()
        }
      }
    }
    public func release() async { releaseNow() }
    private func releaseNow() {
      lock.withLock {
        guard let fd = descriptor else { return }
        owner.release(claim)
        BackendArrivalB8LockFile.close(fd)
        descriptor = nil
      }
    }
    fileprivate func belongs(to owner: BackendArrivalB8RootValidity, projects: [String]) -> Bool {
      self.owner === owner && Set(projects).isSubset(of: Set(claim.projects))
    }
    deinit { releaseNow() }
  }

  /// Actor entry for existing project writers that staged work under a G01 reservation. The
  /// reservation is acquired explicitly; dynamic scope or a matching account is not acquisition.
  public func arrivalSave(_ project: PROJProject, reservation: ArrivalRootReservation) async throws -> NativeRPCValue {
    guard reservation.belongs(to: arrivalRootValidity, projects: [project.id]) else { throw BackendArrivalB8Failure.changed }
    let result = try reservation.withCommit {
      try load(); try Self.validate(project)
      var next = state, project = project
      project.folders = Array(Set(project.folders.map(PROJProjects.normalize))).sorted()
      if project.colour.isEmpty { project.colour = state.projects.first { $0.id == project.id }?.colour ?? "" }
      if let i = next.projects.firstIndex(where: { $0.id == project.id }) { next.projects[i] = project }
      else { throw BackendArrivalB8Failure.changed }
      try persist(next)
      return project.wireValue
    }
    await changed(try snapshot())
    return result
  }

  public nonisolated func arrivalB1RootRevision() throws -> String {
    do { return try arrivalRootValidity.withRead {
      guard !FileManager.default.fileExists(atPath: arrivalMoveJournal.path) else { throw BackendArrivalB8Failure.busy }
      guard !FileManager.default.fileExists(atPath: arrivalPathJournal.path) else { throw BackendArrivalB8Failure.busy }
      try BackendArrivalB8AtomicFiles.requireSettled(fileURL.deletingLastPathComponent())
      guard let saved = try Self.read(fileURL), saved.skipped == 0,
        saved.state.arrivalProjectMarks?.values.allSatisfy(\.isEmpty) != false,
        saved.state.arrivalMoves?.values.allSatisfy({ $0.adopted == true }) != false,
        let revision = saved.state.arrivalRootRevision else { throw BackendArrivalB8Failure.ownerUnavailable }
      return revision
    } } catch is DecodingError { throw BackendArrivalB8Failure.incompleteInventory }
  }
  /// Strict saved read: no damaged-file repair and no UI cache can turn a failed list into zero.
  public func arrivalB8Known(fence: BackendArrivalW6Background.Fence) throws -> BackendArrivalDiscovery.KnownProjects {
    try arrivalRootValidity.check()
    try BackendArrivalB8AtomicFiles.requireSettled(fileURL.deletingLastPathComponent())
    if let saved = try Self.read(fileURL) {
      guard saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
      state = saved.state
      arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
      if let scope = arrivalScope {
        state.arrivalSubject = scope.subject
        if state.arrivalAccounts == nil { state.arrivalAccounts = [:] }
        // Read before the optional-chained write: reading `state` inside its own write access traps (exclusivity).
        let head = try BackendArrivalB8Keep.head(arrivalKeeper,
          kind: "registry", id: "definitions", subject: scope.subject) ?? state.arrivalAccounts?[scope.subject]
        state.arrivalAccounts?[scope.subject] = head
      }
      loaded = true
    } else {
      guard !loaded || state.projects == [PROJProjects.independent] else { throw BackendArrivalB8Failure.changed }
    }
    if state.arrivalRootRevision == nil || state.projects.contains(where: { project in
      project.id != PROJProjects.independentID && project.folders.contains { state.arrivalRoots?[project.id]?[$0] == nil }
    }) { try fence.withMutation { try persist(state) } }
    let projects = state.projects.filter { $0.id != PROJProjects.independentID }
    let records = try projects.map { project in
      let roots = (state.arrivalRoots?[project.id] ?? [:]).filter { project.folders.contains($0.key) }
      let imported: BackendArrivalProject?
      if let entry = state.arrivalRecords?.active["projects:" + project.id] {
        imported = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(entry.payload))
      } else { imported = nil }
      var declared = imported?.roots ?? []
      for (path, id) in roots {
        if !declared.contains(where: { $0.rootId == id }) {
          declared.append(.init(rootId: id, relativeName: URL(fileURLWithPath: path).lastPathComponent))
        }
      }
      return BackendArrivalProject(projectId: project.id, name: project.name,
        iconRef: imported?.iconRef == nil && project.icon == "folder" ? nil : project.icon,
        leadSeatId: project.lead.hasPrefix("agent:") ? project.lead : nil,
        roots: declared.sorted { $0.rootId < $1.rootId }, repositoryIds: imported?.repositoryIds ?? [],
        lastWorkedAt: imported?.lastWorkedAt)
    }
    let locations = projects.flatMap { project in project.folders.compactMap { path -> BackendArrivalDiscovery.RootLocation? in
      guard let root = state.arrivalRoots?[project.id]?[path] else { return nil }
      return .init(projectId: project.id, rootId: root, path: path)
    } }
    return .init(records: records, locations: locations)
  }
  public func arrivalB8Mapped(project: String, root: String) throws -> String? {
    try arrivalRootValidity.check()
    return cloudMapped[project + "\n" + root] ?? state.arrivalRoots?[project]?.first(where: { $0.value == root })?.key
  }
  public func arrivalB8Capture(device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence) throws -> BackendArrivalDiscovery.KnownProjects {
    let known = try arrivalB8Known(fence: fence)
    try arrivalRootValidity.projectMutation(projects: known.records.map(\.projectId), lifetime: fence.account) {
      var next = state
      var records = next.arrivalRecords ?? .init()
      for project in known.records {
        _ = try records.admit(kind: "projects", id: project.projectId, project: project.projectId,
          value: BackendArrivalB8Records.payload(project), device: device, epoch: epoch, at: CloudSyncBytes.now(),
          original: BackendArrivalB8Keep.original(arrivalKeeper, kind: "projects", id: project.projectId,
            payload: BackendArrivalB8Records.payload(project)), seedParents: arrivalLegacyParents(project.projectId))
      }
      next.arrivalRecords = records
      if next.arrivalRecords?.active != state.arrivalRecords?.active { try persist(next) }
    }
    return known
  }
  public func arrivalB8Revision(_ record: BackendArrivalDefinitionSource.Record) throws -> BackendArrivalDefinitionSource.Revision {
    guard let records = state.arrivalRecords else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try records.revision(record)
  }
  public func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool) throws -> ArrivalPlacementReceipt {
    let project = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(entry.payload))
    guard entry.kind == "projects", project.projectId == entry.recordId, project.projectId != PROJProjects.independentID else { throw ArrivalFailure.invalidWire }
    try load()
    return try arrivalRootValidity.projectMutation(projects: [project.projectId], lifetime: fence.account) {
      guard try required(), problem == nil, let scope = arrivalScope,
        scope.fence.account === fence.account else { throw BackendArrivalB8Failure.ownerUnavailable }
      if let policy = arrivalCommitPolicy {
        guard policy.subject == scope.subject, try policy.required(entry) else { throw BackendArrivalB8Failure.changed }
      }
      var next = state
      var records = next.arrivalRecords ?? .init()
      guard records.disposition(entry) == .required else { throw BackendArrivalB8Failure.changed }
      let won = try records.adopt(entry)
      next.arrivalRecords = records
      if !won { try persist(next); throw BackendArrivalB8Failure.changed }
      var local = next.projects.first { $0.id == project.projectId } ?? PROJProject(id: project.projectId, name: project.name)
      local.name = project.name
      if let icon = project.iconRef { local.icon = icon }
      if let lead = project.leadSeatId { local.lead = lead }
      try Self.validate(local)
      if let index = next.projects.firstIndex(where: { $0.id == project.projectId }) { next.projects[index] = local }
      else { next.projects.append(local) }
      next.arrivalRecords = records
      // An imported root identity remains known even before this Mac has a mapped directory.
      try persist(next)
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
  }
  public func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool, reservation: ArrivalRootReservation) throws -> ArrivalPlacementReceipt {
    guard reservation.belongs(to: arrivalRootValidity, projects: [entry.recordId]) else { throw BackendArrivalB8Failure.changed }
    return try reservation.withCommit { try arrivalB8Apply(entry, fence: fence, required: required) }
  }
  public nonisolated func arrivalB8Changes() -> AsyncStream<String> { arrivalNotices.stream() }
  nonisolated var arrivalProjectSubscriberCount: Int { arrivalNotices.count }
  public func arrivalB8Contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) -> [BackendCloudContents.Item] { state.arrivalRecords?.contents(deviceNames: deviceNames, projectNames: projectNames) ?? [] }
  public func arrivalB8Open(_ id: String, version: String?) throws -> Data? {
    try state.arrivalRecords?.original(id, version: version).map { try CloudWire.canonical($0.payload) }
  }
}


extension BackendPROJRegistry {
  public func arrivalB8Bind(_ scope: BackendArrivalB8OwnerScope,
    legacyParents: @escaping @Sendable (String) throws -> [String] = { _ in [] }) throws {
    try arrivalRootValidity.bind(scope) {
      arrivalKeeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
      _ = try arrivalKeeper?.database()
      arrivalScope = scope
      arrivalLegacyParents = legacyParents
      try BackendArrivalB8AtomicFiles.recover(directory: fileURL.deletingLastPathComponent(), subject: scope.subject,
        applyHeads: { try arrivalB8PersistHeads($0, subject: scope.subject) })
      try arrivalRecoverMove(subject: scope.subject)
      try arrivalFinishMoveAdoptions(subject: scope.subject)
      try arrivalRecoverPathMap(subject: scope.subject)
    }
    if let saved = try Self.read(fileURL) {
      guard saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
      state = saved.state
      arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
      loaded = true
    } else if loaded, state.projects != [PROJProjects.independent] { throw BackendArrivalB8Failure.ownerUnavailable }
    guard problem == nil else { throw BackendArrivalB8Failure.incompleteInventory }
    state.arrivalSubject = scope.subject
    if state.arrivalAccounts == nil { state.arrivalAccounts = [:] }
    // Read before the optional-chained write: reading `state` inside its own write access traps (exclusivity).
    let head = try BackendArrivalB8Keep.head(arrivalKeeper,
      kind: "registry", id: "definitions", subject: scope.subject) ?? state.arrivalAccounts?[scope.subject]
    state.arrivalAccounts?[scope.subject] = head
    if let effects = state.arrivalProjectMarks?[scope.subject], !effects.isEmpty {
      try arrivalRootValidity.withWrite {
        try arrivalRootValidity.recoverMarks(effects)
        var next = state
        next.arrivalProjectMarks?[scope.subject] = nil
        if var records = next.arrivalRecords {
          for effect in effects { records.marks["projects:" + String(effect.entity.dropFirst(8))] = nil }
          next.arrivalRecords = records
        }
        arrivalApplyingProjectMarks = true
        defer { arrivalApplyingProjectMarks = false }
        try persist(next)
      }
    }
    // Account handover itself is a durable registry cut, before any root reservation is issued.
    if CloudSyncBytes.hash(try CloudWire.canonical(state)) != arrivalLoadedFingerprint {
      try scope.fence.withMutation { try persist(state) }
    }
  }
  public func arrivalB8Unbind(lifetime: CloudArrivalWriteLifetime) throws {
    guard arrivalScope?.fence.account === lifetime else { return }
    try arrivalRootValidity.unbind(lifetime)
    arrivalScope = nil
    arrivalKeeper = nil
    arrivalCommitPolicy = nil
    state.arrivalSubject = nil
  }
  /// Supplied by the existing project mark/keeper owner; a prior async policy read is insufficient.
  /// Until that owner supplies this final synchronous capability, project writes refuse.
  public func arrivalB8InstallCommitPolicy(subject: String,
    required: @escaping @Sendable (ArrivalEntry) throws -> Bool) {
    arrivalCommitPolicy = (subject, required)
  }
  public func arrivalB8CaptureDevices(_ devices: [BackendArrivalDevice], device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence) throws {
    try fence.withMutation {
      var next = state
      var records = next.arrivalRecords ?? .init()
      for row in devices {
        _ = try records.admit(kind: "devices", id: row.deviceId, value: BackendArrivalB8Records.payload(row),
          device: device, epoch: epoch, at: CloudSyncBytes.now())
      }
      next.arrivalRecords = records
      if records.active != state.arrivalRecords?.active { try persist(next) }
    }
  }
  public func arrivalB8VerifyDevice(_ entry: ArrivalEntry, observed: BackendArrivalDevice,
    fence: BackendArrivalW6Background.Fence) throws -> ArrivalPlacementReceipt {
    guard entry.kind == "devices", observed.deviceId == entry.recordId,
      try BackendArrivalB8Records.payload(observed) == entry.payload else { throw BackendArrivalB8Failure.changed }
    return try fence.withMutation {
      var next = state
      var records = next.arrivalRecords ?? .init()
      try records.adopt(entry)
      next.arrivalRecords = records
      try persist(next)
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
  }
  public func arrivalB8Use(_ id: String, version: String, fence: BackendArrivalW6Background.Fence) throws {
    guard let scope = arrivalScope, scope.fence.account === fence.account else {
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    try arrivalRootValidity.projectMutation(projects: [id.hasPrefix("projects:") ? String(id.dropFirst(9)) : id], lifetime: fence.account) {
      var next = state
      var records = next.arrivalRecords ?? .init()
      guard let original = records.original(id, version: version),
        try scope.required("projects") else { throw BackendArrivalB8Failure.changed }
      if let policy = arrivalCommitPolicy {
        guard policy.subject == scope.subject, try policy.required(original) else { throw BackendArrivalB8Failure.changed }
      }
      let entry = try records.selectVersion(id, version: version, device: scope.device, epoch: scope.epoch)
      let definition = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(entry.payload))
      var project = next.projects.first { $0.id == entry.recordId } ?? PROJProject(id: entry.recordId, name: definition.name)
      project.name = definition.name
      if let icon = definition.iconRef { project.icon = icon }
      if let lead = definition.leadSeatId { project.lead = lead }
      try Self.validate(project)
      if let index = next.projects.firstIndex(where: { $0.id == entry.recordId }) { next.projects[index] = project }
      else { next.projects.append(project) }
      next.arrivalRecords = records
      try persist(next)
    }
  }
}

extension BackendPROJRegistry {
  public func arrivalB8ReadKnown(projects allowed: Set<String>? = nil, folders: [String]? = nil) throws -> BackendArrivalDiscovery.KnownProjects {
    try BackendArrivalB8AtomicFiles.requireSettled(fileURL.deletingLastPathComponent())
    guard let saved = try Self.read(fileURL) else { return .init(records: [], locations: []) }
    guard saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
    try arrivalRootValidity.check()
    var records: [BackendArrivalProject] = []
    var locations: [BackendArrivalDiscovery.RootLocation] = []
    for project in saved.state.projects where project.id != PROJProjects.independentID {
      if let allowed, !allowed.contains(project.id) { continue }
      let selected = project.folders.filter { path in folders.map { grants in
        grants.contains { path == $0 || path.hasPrefix($0 + "/") }
      } ?? true }
      if folders != nil, selected.isEmpty { continue }
      var roots: [BackendArrivalProject.Root] = []
      for path in selected {
        guard let id = saved.state.arrivalRoots?[project.id]?[path] else { throw BackendArrivalB8Failure.ownerUnavailable }
        roots.append(.init(rootId: id, relativeName: URL(fileURLWithPath: path).lastPathComponent))
        locations.append(.init(projectId: project.id, rootId: id, path: path))
      }
      if folders == nil, let subject = arrivalScope?.subject ?? saved.state.arrivalSubject,
        let original = try BackendArrivalB8Keep.head(arrivalKeeper, kind: "registry", id: "definitions", subject: subject)?.active["projects:" + project.id]
          ?? saved.state.arrivalAccounts?[subject]?.active["projects:" + project.id] {
        let imported = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(original.payload))
        for root in imported.roots where !roots.contains(where: { $0.rootId == root.rootId }) { roots.append(root) }
      }
      records.append(.init(projectId: project.id, name: project.name, iconRef: project.icon,
        leadSeatId: project.lead.hasPrefix("agent:") ? project.lead : nil, roots: roots.sorted { $0.rootId < $1.rootId }))
    }
    return .init(records: records, locations: locations)
  }
}

extension BackendPROJRegistry {
  public func arrivalB8HistoryRoots(authority: BackendArrivalW5Browser.Authority,
    legacyAccount: CloudBrainAgentsAccount? = nil) throws -> BackendArrivalDiscovery.KnownProjects {
    if let saved = try Self.read(fileURL) {
      guard saved.skipped == 0 else { throw BackendArrivalB8Failure.incompleteInventory }
      state = saved.state
      arrivalLoadedFingerprint = CloudSyncBytes.hash(try CloudWire.canonical(saved.state))
      if let scope = arrivalScope {
        state.arrivalSubject = scope.subject
        if state.arrivalAccounts == nil { state.arrivalAccounts = [:] }
        // Read before the optional-chained write: reading `state` inside its own write access traps (exclusivity).
        let head = try BackendArrivalB8Keep.head(arrivalKeeper,
          kind: "registry", id: "definitions", subject: scope.subject) ?? state.arrivalAccounts?[scope.subject]
        state.arrivalAccounts?[scope.subject] = head
      }
      loaded = true
    }
    try authority.withMutation {
      if let legacyAccount, let next = try arrivalLegacyRootPlan(legacyAccount) { try persist(next) }
      _ = try cloudProjectRoots()
    }
    return try arrivalB8ReadKnown()
  }
}

extension BackendPROJRegistry {
  /// Read the original root-id receipt through this registry's existing account persistence.
  /// It opens no archive/ledger, starts no legacy pump, and never turns an unregistered path into a root.
  private func arrivalLegacyRootPlan(_ account: CloudBrainAgentsAccount) throws -> State? {
    try load()
    if state.arrivalRootAuthority == true { return nil }
    guard problem == nil else { throw BackendArrivalB8Failure.incompleteInventory }
    let store = try BackendTaskPersistence(directory: account.directory(owner: fileURL.deletingLastPathComponent(), namespace: "projects"))
    guard let raw = try store.read("roots.json") else { return nil }
    guard let rows = raw["roots"].elements else { throw BackendArrivalB8Failure.incompleteInventory }
    var roots = state.arrivalRoots ?? [:]
    var changed = false
    var seen = Set<String>()
    for row in rows {
      guard let project = row["projectId"].string, let id = row["rootId"].string, UUID(uuidString: id) != nil,
        let path = row["path"].string, path.hasPrefix("/"), seen.insert(project + "\n" + path).inserted else {
        throw BackendArrivalB8Failure.incompleteInventory
      }
      guard state.projects.contains(where: { $0.id == project && $0.folders.contains(path) }) else { continue }
      if let original = state.arrivalRecords?.active["projects:" + project] {
        let definition = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(original.payload))
        if let existing = roots[project]?[path], existing != id, definition.roots.contains(where: { $0.rootId == existing }) {
          throw BackendArrivalB8Failure.changed
        }
      }
      if roots[project]?[path] != id { roots[project, default: [:]][path] = id; changed = true }
    }
    guard changed || state.arrivalRootAuthority != true else { return nil }
    var next = state
    next.arrivalRootAuthority = true
    next.arrivalRoots = roots
    next.arrivalRootRevision = UUID().uuidString.lowercased()
    return next
  }
  public func arrivalB8AdoptLegacyRoots(_ account: CloudBrainAgentsAccount,
    fence: BackendArrivalW6Background.Fence) throws {
    if let next = try arrivalLegacyRootPlan(account) { try fence.withMutation { try persist(next) } }
  }
}

extension BackendPROJRegistry {
  public func arrivalB8Catalog(_ index: ArrivalVerifiedIndex, fence: BackendArrivalW6Background.Fence) throws {
      guard arrivalScope?.fence.account === fence.account, let subject = arrivalScope?.subject else { throw CancellationError() }
      try fence.withMutation {
        try BackendArrivalB8Keep.rememberVerified(index, keeper: arrivalKeeper, subject: subject,
          accepts: { entry in ["projects", "devices"].contains(entry.kind) })
      }
  }
}

extension BackendPROJRegistry {
  private func arrivalB8PersistHeads(_ heads: [String: BackendArrivalB8Records], subject: String) throws {
    guard Set(heads.keys) == ["registry"], let records = heads["registry"],
      records.active.values.allSatisfy({ ["projects", "devices"].contains($0.kind) }) else { throw BackendArrivalB8Failure.changed }
    try BackendArrivalB8Keep.saveHead(records, keeper: arrivalKeeper, kind: "registry", id: "definitions", subject: subject)
  }
}
