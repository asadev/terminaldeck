import Foundation
import TerminalDeckNativeCore

/// Issued only after this path owner's restore verifier accepted the staged root. The registry
/// consumes it synchronously; a caller-supplied verification flag cannot create this capability.
struct BackendArrivalPathMoveEvidence: Sendable {
    let projectId: String
    let rootId: String
    let destination: String
    let associations: [BackendPROJRegistry.ArrivalPathMove]
    fileprivate init(projectId: String, rootId: String, destination: String, associations: [BackendPROJRegistry.ArrivalPathMove]) {
        self.projectId = projectId; self.rootId = rootId; self.destination = destination; self.associations = associations
    }
}

/// Device paths are a Cloud-owned store, separate from the existing project registry's writer.
/// Construction is inert. The account assembly must hold its instance's data-folder ownership.
public actor BackendCloudBrainPaths: CloudPathPort {
    public typealias RestoreVerifier = @Sendable (CloudPathPlan, CloudVerification) async throws -> Bool
    private struct Pending: Codable {
        let plan: CloudPathPlan
        let generation: CloudSequence
        let createdAt: Int64
        var rootRevision: String?
        var moves: [BackendPROJRegistry.ArrivalPathMove]?
    }
    private struct Completed: Codable { let map: CloudPathMap; let receiptHash: String }
    private struct State: Codable {
        let v: Int
        let subject: CloudSubject
        var generation: CloudSequence
        var maps: [CloudPathMap]
        var operations: [CloudOperation]
        var pending: [Pending]
        var completed: [String:Completed]
        var pendingLocal: [CloudOperation]?
        var pendingLocalMaps: [String: CloudPathMap]?
    }
    private let file: URL, roots: [URL], subject: CloudSubject, deviceId: String
    private let outbox: any CloudOutboxPort
    private let verifyRestore: RestoreVerifier
    private let now: @Sendable () -> Int64
    private final class RootBinding: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (BackendPROJRegistry, CloudArrivalWriteLifetime)?
        var current: (BackendPROJRegistry, CloudArrivalWriteLifetime)? { lock.withLock { value } }
        func set(_ registry: BackendPROJRegistry, _ lifetime: CloudArrivalWriteLifetime) { lock.withLock { value = (registry, lifetime) } }
    }
    private nonisolated let rootBinding = RootBinding()
    private final class ArrivalOwners: @unchecked Sendable {
        let lock = NSLock()
        var owners: [String: [WeakOwner]] = [:]
    }
    private final class WeakOwner { weak var value: BackendCloudBrainPaths?; init(_ value: BackendCloudBrainPaths) { self.value = value } }
    private static let arrivalOwners = ArrivalOwners()
    public nonisolated static func arrivalRetained(subject: CloudSubject, deviceId: String) throws -> BackendCloudBrainPaths {
        try arrivalOwners.lock.withLock {
            let key = subject.issuer + "\n" + subject.sub + "\n" + deviceId.lowercased()
            let owners = (arrivalOwners.owners[key] ?? []).filter { $0.value != nil }
            arrivalOwners.owners[key] = owners
            guard owners.count == 1, let owner = owners.first?.value else { throw ArrivalFailure.unavailable }
            guard owner.rootBinding.current != nil else { throw ArrivalFailure.unavailable }
            return owner
        }
    }
    public nonisolated func arrivalMappingRevision() throws -> String {
        // The exact durable original map, not a clock or a path-derived identity. An unreadable
        // map cannot become verified zero coverage. Actor projection loads it before this check.
        do { return CloudSyncBytes.hash(try Data(contentsOf: file)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
            return "unmaterialized"
        }
    }
    private var state: State?
    private var lease: BackendAccountWriterLease?
    private var committing = false
    public init(file: URL, allowedRoots: [URL], subject: CloudSubject, deviceId: String, outbox: any CloudOutboxPort,
                verifyRestore: @escaping RestoreVerifier, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                registry: BackendPROJRegistry? = nil, lifetime: CloudArrivalWriteLifetime? = nil) throws {
        guard file.isFileURL, !allowedRoots.isEmpty, allowedRoots.allSatisfy(\.isFileURL), UUID(uuidString: deviceId) != nil,
              UUID(uuidString: subject.sub) != nil, !subject.issuer.isEmpty else { throw CloudFailure.invalidRequest }
        guard (registry == nil) == (lifetime == nil) else { throw CloudFailure.unsafeConfiguration }
        self.file = file; roots = allowedRoots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        self.subject = subject; self.deviceId = deviceId; self.outbox = outbox; self.verifyRestore = verifyRestore; self.now = now
        if let registry, let lifetime { rootBinding.set(registry, lifetime) }
        Self.arrivalOwners.lock.withLock {
            let key = subject.issuer + "\n" + subject.sub + "\n" + deviceId.lowercased()
            // Legacy owners keep their existing construction contract. Arrival cannot choose
            // between two live owners; the retained lookup refuses that ambiguity instead.
            let owners = (Self.arrivalOwners.owners[key] ?? []).filter { $0.value != nil }
            Self.arrivalOwners.owners[key] = owners + [WeakOwner(self)]
        }
    }
    /// Upgrade the retained legacy path owner at authenticated account activation. No second
    /// path actor, lease or store is constructed, and an in-flight old commit must drain first.
    public func arrivalBindRegistry(_ registry: BackendPROJRegistry, lifetime: CloudArrivalWriteLifetime) async throws {
        guard !committing else { throw BackendArrivalB8Failure.busy }
        committing = true
        defer { committing = false }
        try await registry.arrivalValidatePathBinding(subject: subject, device: deviceId, lifetime: lifetime)
        rootBinding.set(registry, lifetime)
    }
    private func load() throws -> State {
        if let state { return state }
        let lease = try BackendAccountWriterLease(file: file)
        let loaded: State
        if FileManager.default.fileExists(atPath: file.path) {
            loaded = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            guard loaded.v == 1, loaded.subject == subject else { throw CloudFailure.unsafeConfiguration }
        } else { loaded = .init(v: 1, subject: subject, generation: .zero, maps: [], operations: [], pending: [], completed: [:], pendingLocal: nil) }
        self.lease = lease; state = loaded; return loaded
    }
    private func persist(_ next: State, reservation: BackendPROJRegistry.ArrivalRootReservation? = nil) throws {
        let bytes = try CloudWire.canonical(next)
        let write = {
            try BackendAccountFiles.writeAtomic(bytes, to: self.file)
            try BackendCloudBrainMemoryHash.synchronize(self.file)
            guard try Data(contentsOf: self.file) == bytes else { throw CloudFailure.checksumMismatch }
        }
        if let reservation { try reservation.withCommit(write) }
        else if let (registry, _) = rootBinding.current { try registry.arrivalWithPathStage(write) }
        else { try write() }
        state = next
    }
    private func withRoots<T: Sendable>(_ projects: [String], expectedRevision: String? = nil,
      operation: @Sendable (isolated BackendCloudBrainPaths, BackendPROJRegistry.ArrivalRootReservation?) async throws -> T) async throws -> T {
        guard !committing else { throw CloudFailure.unavailable }
        committing = true
        defer { committing = false }
        let reservation: BackendPROJRegistry.ArrivalRootReservation?
        if let (registry, lifetime) = rootBinding.current {
            let revision = try expectedRevision ?? registry.arrivalB1RootRevision()
            reservation = try await registry.arrivalReservePathRoots(projectIds: projects, expectedRevision: revision,
              subject: subject, device: deviceId, lifetime: lifetime)
        } else { reservation = nil }
        do {
            let answer = try await operation(self, reservation)
            await reservation?.release()
            return answer
        } catch {
            await reservation?.release()
            throw error
        }
    }
    private func commit(_ next: State, reservation: BackendPROJRegistry.ArrivalRootReservation?,
      evidence: BackendArrivalPathMoveEvidence? = nil) async throws {
        guard let (registry, _) = rootBinding.current, let reservation else { try persist(next); return }
        guard let lease else { throw BackendArrivalB8Failure.ownerUnavailable }
        let before = try BackendAccountFiles.boundedRead(file, maximum: Int.max)
        try await registry.arrivalCommitPathMap(file: file, before: before, after: CloudWire.canonical(next),
          lease: lease, reservation: reservation, evidence: evidence)
        state = next
    }
    private func canonicalDestination(_ destination: String) throws -> URL {
        guard destination.hasPrefix("/"), !destination.contains("\0") else { throw CloudFailure.invalidRequest }
        guard let root = roots.first(where: { destination.hasPrefix($0.path + "/") }) else { throw CloudFailure.unsafeConfiguration }
        let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path)])
        let portable = try paths.export(destination)
        let projected = try paths.project(portable)
        guard projected != file.deletingLastPathComponent().path else { throw CloudFailure.unsafeConfiguration }
        return URL(fileURLWithPath: projected, isDirectory: true)
    }
    public func map(projectId: String, rootId: String, deviceId: String) async throws -> CloudPathMap? {
        try load().maps.last { $0.projectId == projectId && $0.rootId == rootId && $0.deviceId == deviceId }
    }
    public func planMapping(projectId: String, rootId: String, destination: String) async throws -> CloudPathPlan {
        try await withRoots([projectId]) { owner, reservation in
            try await owner.planMapping(projectId: projectId, rootId: rootId, destination: destination, reservation: reservation)
        }
    }
    private func planMapping(projectId: String, rootId: String, destination: String,
      reservation: BackendPROJRegistry.ArrivalRootReservation?) async throws -> CloudPathPlan {
        guard !projectId.isEmpty, projectId.utf8.count <= 256, UUID(uuidString: rootId) != nil else { throw CloudFailure.invalidRequest }
        var next = try load()
        let target = try canonicalDestination(destination)
        var directory: ObjCBool = false, conflicts: [String] = []
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &directory) {
            if !directory.boolValue { conflicts = ["There is already a file here."] }
            else if !(try FileManager.default.contentsOfDirectory(atPath: target.path)).isEmpty { conflicts = ["This folder already has files."] }
        }
        let id = UUID().uuidString.lowercased()
        let unsigned = CloudPathPlan(planId: id, projectId: projectId, rootId: rootId, destination: target.path, digest: "", conflicts: conflicts)
        let digest = BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(unsigned))
        let plan = CloudPathPlan(planId: id, projectId: projectId, rootId: rootId, destination: target.path, digest: digest, conflicts: conflicts)
        let revision: String?
        let moves: [BackendPROJRegistry.ArrivalPathMove]?
        if let (registry, _) = rootBinding.current, let reservation {
            revision = try registry.arrivalB1RootRevision()
            moves = try await registry.arrivalPreparePathMove(projectId: projectId, rootId: rootId, reservation: reservation)
        } else { revision = nil; moves = nil }
        next.pending.append(.init(plan: plan, generation: next.generation, createdAt: now(), rootRevision: revision, moves: moves))
        try persist(next, reservation: reservation)
        return plan
    }
    public func commitMapping(planDigest: String, receipt: CloudVerification) async throws -> CloudPathMap {
        let initial = try load()
        guard let project = initial.pending.first(where: { $0.plan.digest == planDigest })?.plan.projectId
          ?? initial.completed[planDigest]?.map.projectId else { throw CloudFailure.versionChanged }
        let expected = initial.pending.first(where: { $0.plan.digest == planDigest })?.rootRevision
        if rootBinding.current != nil, initial.completed[planDigest] == nil, expected == nil { throw BackendArrivalB8Failure.ownerUnavailable }
        return try await withRoots([project], expectedRevision: expected) { owner, reservation in
            try await owner.commitMapping(planDigest: planDigest, receipt: receipt, reservation: reservation)
        }
    }
    private func commitMapping(planDigest: String, receipt: CloudVerification,
      reservation: BackendPROJRegistry.ArrivalRootReservation?) async throws -> CloudPathMap {
        let initial = try load()
        let receiptHash = BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(receipt))
        if let completed = initial.completed[planDigest] {
            guard completed.receiptHash == receiptHash else { throw CloudFailure.idReused }; return completed.map
        }
        guard let pending = initial.pending.first(where: { $0.plan.digest == planDigest }), pending.generation == initial.generation,
              pending.plan.conflicts.isEmpty, receipt.verified, receipt.counts.blocked == 0 else { throw CloudFailure.versionChanged }
        let plan = pending.plan, target = try canonicalDestination(plan.destination)
        guard target.path == plan.destination, try await verifyRestore(plan, receipt) else { throw CloudFailure.checksumMismatch }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &directory), directory.boolValue else { throw CloudFailure.unavailable }
        var next = try load()
        guard next.generation == initial.generation, (try canonicalDestination(plan.destination)).path == target.path else { throw CloudFailure.versionChanged }
        let map = CloudPathMap(v: 1, deviceId: deviceId, projectId: plan.projectId, rootId: plan.rootId, logicalRoot: "project/" + plan.projectId + "/roots/" + plan.rootId,
                               localAbsolutePath: target.path, canonicalPath: target.path, aliases: [target.path], providerHomes: [:], updatedAt: pending.createdAt)
        let value = try portableValue(map)
        let id = BackendCloudBrainMemoryHash.operationId(deviceId + "\n" + plan.planId), key = map.deviceId + ":" + map.projectId + ":" + map.rootId
        let entity = BackendCloudBrainMemoryHash.uuid(key)
        let previous = next.operations.last { $0.entityId == entity }
        let op = CloudOperation(v: 1, opId: id, originDevice: deviceId, domain: "machines/paths", entityId: entity, revision: id, parents: previous.map { [$0.revision] } ?? [], kind: .put,
                                projectId: map.projectId, rootId: map.rootId, source: .init(sourceId: "paths/" + deviceId, recordId: key), createdAt: map.updatedAt,
                                payload: value, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(value)))
        let saved = try await outbox.enqueue([op], files: [])
        guard saved.operationIds == [id], (try load()).generation == initial.generation else { throw CloudFailure.versionChanged }
        next = try load(); next.maps.removeAll { $0.deviceId == deviceId && $0.projectId == map.projectId && $0.rootId == map.rootId }
        next.maps.append(map); next.operations.append(op); next.completed[planDigest] = .init(map: map, receiptHash: receiptHash); next.pending.removeAll { $0.plan.digest == planDigest }
        guard let generation = UInt64(next.generation.rawValue), generation < UInt64.max else { throw CloudFailure.invalidRequest }
        let evidence = pending.moves.map { BackendArrivalPathMoveEvidence(projectId: plan.projectId, rootId: plan.rootId,
          destination: target.path, associations: $0) }
        next.generation = .init(generation + 1); try await commit(next, reservation: reservation, evidence: evidence)
        return map
    }
    /// Incoming paths are historical facts about their named machine. They never move or overwrite project files.
    public func importMaps(_ operations: [CloudOperation]) async throws -> CloudVerification {
        if operations.isEmpty { return .init(verified: true, counts: .init(domains: 1, records: 0, files: 0, bytes: 0, blocked: 0), reasons: []) }
        return try await withRoots(Array(Set(operations.compactMap(\.projectId))).sorted()) { owner, reservation in
            try await owner.importMaps(operations, reservation: reservation)
        }
    }
    private func importMaps(_ operations: [CloudOperation], reservation: BackendPROJRegistry.ArrivalRootReservation?) async throws -> CloudVerification {
        var next = try load(), applied = 0
        for op in operations {
            guard op.v == 1, op.domain == "machines/paths", op.opId == op.revision,
                  BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(op.payload)) == op.payloadHash else { throw CloudFailure.checksumMismatch }
            if let old = next.operations.first(where: { $0.opId == op.opId }) { guard old == op else { throw CloudFailure.idReused }; continue }
            let bytes = try CloudWire.canonical(op.payload)
            let version = try JSONDecoder().decode(PathVersion.self, from: bytes).v
            if version == 2 {
                let record = try CloudWire.decode(ArrivalPathRecord.self, from: bytes,
                    allowedKeys: ["v", "deviceId", "projectId", "rootId", "path", "updatedAt"])
                try record.path.validate()
                guard record.deviceId == op.originDevice, UUID(uuidString: record.deviceId) != nil,
                      UUID(uuidString: record.rootId) != nil, record.projectId == op.projectId, record.rootId == op.rootId,
                      record.path.anchor == .project, record.path.projectId == record.projectId,
                      record.path.rootId == record.rootId, record.path.segments.isEmpty else { throw CloudFailure.invalidRequest }
                // Identity is retained; this machine's folder owner selects and verifies its own destination.
                next.operations.append(op)
            } else if version == 1 {
                let map = try CloudWire.decode(CloudPathMap.self, from: bytes,
                    allowedKeys: ["v","deviceId","projectId","rootId","logicalRoot","localAbsolutePath","canonicalPath","aliases","providerHomes","updatedAt"])
                guard map.deviceId == op.originDevice, UUID(uuidString: map.deviceId) != nil, UUID(uuidString: map.rootId) != nil,
                      map.projectId == op.projectId, map.rootId == op.rootId, map.providerHomes.isEmpty else { throw CloudFailure.invalidRequest }
                next.operations.append(op)
                // Old absolute locations are local legacy aliases only. They are never republished as v2 fields.
                if map.deviceId != deviceId, !next.maps.contains(where: { $0.deviceId == map.deviceId && $0.projectId == map.projectId && $0.rootId == map.rootId }) { next.maps.append(map) }
            } else { throw CloudFailure.unsupportedFormat }
            applied += 1
        }
        if applied > 0 { try await commit(next, reservation: reservation) }
        return .init(verified: true, counts: .init(domains: 1, records: applied, files: 0, bytes: 0, blocked: 0), reasons: [])
    }
    private struct PathVersion: Decodable { let v: Int }
    private func portableValue(_ map: CloudPathMap) throws -> CloudValue {
        let record = try ArrivalPathRecord(deviceId: map.deviceId, projectId: map.projectId, rootId: map.rootId, updatedAt: map.updatedAt)
        return try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(record))
    }

    private func portableOperation(_ op: CloudOperation, map: CloudPathMap) throws -> CloudOperation {
        let value = try portableValue(map)
        if value == op.payload { return op }
        // A legacy queued operation may already exist remotely. New bytes always need a fresh identity.
        let id = BackendCloudBrainMemoryHash.operationId(op.opId + "\nportable-v2")
        return .init(v: op.v, opId: id, originDevice: op.originDevice, domain: op.domain, entityId: op.entityId,
                     revision: id, parents: [op.revision], kind: op.kind, projectId: op.projectId, rootId: op.rootId,
                     source: op.source, createdAt: op.createdAt, payload: value,
                     payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(value)))
    }

    /// Local-only adapter for recognizing old machine locations by stable project/root identity.
    public func legacyAnchors() throws -> [BackendArrivalPaths.Anchor] {
        let maps = try load().maps
        return try maps.filter { $0.deviceId == deviceId }.map { local in
            let aliases = maps.filter { $0.projectId == local.projectId && $0.rootId == local.rootId }
                .flatMap { [$0.localAbsolutePath, $0.canonicalPath] + $0.aliases }
            return try .init(identity: PortablePath(anchor: .project, projectId: local.projectId, rootId: local.rootId),
                             localPath: local.canonicalPath, legacyAliases: Array(Set(aliases)))
        }
    }
    public func retainedOperations() throws -> [CloudOperation] { try load().operations }

    /// Publishes where an EXISTING project folder lives on this Mac (§5.3), so other devices keep the association.
    /// Reads only; never creates, moves or writes project files. Unchanged paths replay nothing.
    public func publishLocal(projectId: String, rootId: String, path: String) async throws -> CloudPathMap {
        return try await withRoots([projectId]) { owner, reservation in
            try await owner.publishLocal(projectId: projectId, rootId: rootId, path: path, reservation: reservation)
        }
    }
    private func publishLocal(projectId: String, rootId: String, path: String,
      reservation: BackendPROJRegistry.ArrivalRootReservation?) async throws -> CloudPathMap {
        guard !projectId.isEmpty, projectId.utf8.count <= 256, UUID(uuidString: rootId) != nil, path.hasPrefix("/"), !path.contains("\0") else { throw CloudFailure.invalidRequest }
        let given = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let canonical = given.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &directory), directory.boolValue else { throw CloudFailure.unavailable }
        let initial = try load()
        if let current = initial.maps.last(where: { $0.deviceId == deviceId && $0.projectId == projectId && $0.rootId == rootId }),
           current.canonicalPath == canonical.path, current.localAbsolutePath == given.path { return current }
        let key = deviceId + ":" + projectId + ":" + rootId, entity = BackendCloudBrainMemoryHash.uuid(key)
        // A retry after a failed outbox save replays the identical saved operation, never new bytes under the same id.
        if let saved = initial.pendingLocal?.first(where: { $0.entityId == entity }),
           let pendingMap = initial.pendingLocalMaps?[entity] ?? (try? CloudWire.decode(CloudPathMap.self, from: CloudWire.canonical(saved.payload))),
           pendingMap.canonicalPath == canonical.path, pendingMap.localAbsolutePath == given.path {
            return try await finishLocal(portableOperation(saved, map: pendingMap), map: pendingMap, generation: initial.generation, reservation: reservation)
        }
        let aliases = Array(Set([given.path, canonical.path])).sorted()
        let map = CloudPathMap(v: 1, deviceId: deviceId, projectId: projectId, rootId: rootId, logicalRoot: "project/" + projectId + "/roots/" + rootId,
                               localAbsolutePath: given.path, canonicalPath: canonical.path, aliases: aliases, providerHomes: [:], updatedAt: now())
        let value = try portableValue(map)
        let id = BackendCloudBrainMemoryHash.operationId(deviceId + "\nlocal\n" + key + "\n" + canonical.path + "\n" + given.path + "\n" + initial.generation.rawValue)
        let previous = initial.operations.last { $0.entityId == entity }
        let op = CloudOperation(v: 1, opId: id, originDevice: deviceId, domain: "machines/paths", entityId: entity, revision: id, parents: previous.map { [$0.revision] } ?? [], kind: .put,
                                projectId: projectId, rootId: rootId, source: .init(sourceId: "paths/" + deviceId, recordId: key), createdAt: map.updatedAt,
                                payload: value, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(value)))
        var staged = initial
        staged.pendingLocal = (staged.pendingLocal ?? []).filter { $0.entityId != entity } + [op]
        staged.pendingLocalMaps = staged.pendingLocalMaps ?? [:]
        staged.pendingLocalMaps?[entity] = map
        try persist(staged, reservation: reservation)
        return try await finishLocal(op, map: map, generation: initial.generation, reservation: reservation)
    }
    /// Durable outbox first; the local map becomes active only after its LocalReceipt (§5.2).
    private func finishLocal(_ op: CloudOperation, map: CloudPathMap, generation expected: CloudSequence,
      reservation: BackendPROJRegistry.ArrivalRootReservation?) async throws -> CloudPathMap {
        let saved = try await outbox.enqueue([op], files: [])
        guard saved.operationIds == [op.opId] else { throw CloudFailure.checksumMismatch }
        var next = try load()
        guard next.generation == expected else { throw CloudFailure.versionChanged }
        next.maps.removeAll { $0.deviceId == map.deviceId && $0.projectId == map.projectId && $0.rootId == map.rootId }
        next.maps.append(map); next.operations.append(op)
        next.pendingLocal = (next.pendingLocal ?? []).filter { $0.entityId != op.entityId }
        next.pendingLocalMaps?.removeValue(forKey: op.entityId)
        guard let generation = UInt64(next.generation.rawValue), generation < UInt64.max else { throw CloudFailure.invalidRequest }
        next.generation = .init(generation + 1); try await commit(next, reservation: reservation)
        return map
    }

    /// §5.3 runtime default for a project restored onto a new Mac: an existing configured development root wins,
    /// otherwise the app-owned Projects folder and full root identity; an occupied path gets a new sibling.
    /// Never derived from a basename match, lossy provider path encoding or a remote URL. Creates nothing.
    public nonisolated static func defaultDestination(projectName: String, rootId: String, home: URL, developmentRoot: URL?, deckRoot: URL? = nil,
                                                      occupied: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) throws -> String {
        guard UUID(uuidString: rootId) != nil, home.isFileURL, developmentRoot?.isFileURL != false, deckRoot?.isFileURL != false else { throw CloudFailure.invalidRequest }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_."))
        var cleaned = ""
        for scalar in projectName.unicodeScalars { cleaned.unicodeScalars.append(allowed.contains(scalar) ? scalar : "-") }
        var safe = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
        if safe.isEmpty { safe = "Project" }
        safe = String(safe.prefix(80))
        let parent = (developmentRoot ?? (deckRoot ?? home.appendingPathComponent("Terminal Deck", isDirectory: true)).appendingPathComponent("Projects", isDirectory: true)).appendingPathComponent(safe, isDirectory: true)
        let short = rootId.lowercased()
        let first = parent.appendingPathComponent(short, isDirectory: true).standardizedFileURL.path
        if !occupied(first) { return first }
        for n in 2...999 {
            let sibling = parent.appendingPathComponent(short + "-" + String(n), isDirectory: true).standardizedFileURL.path
            if !occupied(sibling) { return sibling }
        }
        throw CloudFailure.unavailable
    }
}
