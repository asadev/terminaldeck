import Foundation
import CoreServices
import TerminalDeckNativeCore

/// One native event stream/status refresh per folder. Arrival membership is
/// independent of RPC/UI reference counts and is never an inventory supplier.
public actor BackendFileWatchService {
    typealias StreamFactory = @Sendable ([String], @escaping @Sendable () -> Void) throws -> @Sendable () -> Void
    private let files: BackendFilesystemService
    private let git: BackendGitService
    private let registry: NativeChannelRegistry
    private let streamFactory: StreamFactory
    private final class Group: Sendable {
        let id = UUID()
        let root: String
        init(root: String) { self.root = root }
    }
    private struct Watch {
        let group: Group
        var owners: [String: (context: NativeRPCContext, refs: Int)] = [:]
        var arrivals: Set<UUID> = []
        var initialize: Task<NativeRPCValue, Error>?
        var stopStream: (@Sendable () -> Void)?
        var paths: Set<String> = []
        var refresh: Task<Void, Never>?
        var dirty = false
        var last: NativeRPCValue?
        var occupied: Bool { !owners.isEmpty || !arrivals.isEmpty }
    }
    private struct Delivery {
        let observer: UUID
        let task: Task<Void, Never>
    }
    private struct Arrival {
        let ownerId: UUID
        let context: NativeRPCContext
        var roots: [String: UUID] = [:]
        var ready = false
        var acquisition: Task<Void, Error>?
        var drain: Task<Void, Never>?
        var observers: [UUID: @Sendable (String, NativeRPCValue) async -> Void] = [:]
        var deliveries: [UUID: Delivery] = [:]
    }
    private var groups: [String: Watch] = [:]
    private var arrivals: [UUID: Arrival] = [:]
    private var observers: [UUID: @Sendable (String, NativeRPCValue) async -> Void] = [:]

    public init(files: BackendFilesystemService, git: BackendGitService, registry: NativeChannelRegistry) {
        self.files = files; self.git = git; self.registry = registry
        streamFactory = { paths, event in
            let stream = try Stream(paths: paths, event: event)
            return { stream.stop() }
        }
    }
    // Tests replace only the OS event port; authorization, Git, membership and
    // callback lifetime still run through this actual owner.
    init(files: BackendFilesystemService, git: BackendGitService, registry: NativeChannelRegistry,
         streamFactory: @escaping StreamFactory) {
        self.files = files; self.git = git; self.registry = registry; self.streamFactory = streamFactory
    }

    public func watchGit(cwd: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        let root = try await git.authority.authorize(cwd, context: context).path
        let shared = groups[root] != nil
        let group = ensureGroup(root, context: context)
        let old = groups[root]?.owners[context.ownerID]
        groups[root]?.owners[context.ownerID] = (context, (old?.refs ?? 0) + 1)
        do {
            let initial = try await initialized(root, id: group.id)
            let first: NativeRPCValue
            if shared { first = try await git.status(cwd: root, context: context) } else { first = initial }
            try Task.checkCancellation()
            guard groups[root]?.group.id == group.id,
                  groups[root]?.owners[context.ownerID] != nil else { throw CancellationError() }
            return first
        } catch {
            unwatch(root: root, id: group.id, ownerID: context.ownerID)
            throw error
        }
    }

    /// ownerId identifies the attachment, not an RPC owner or an execution lease.
    /// Only the supplied roots are acquired; views currently open are irrelevant.
    public func arrivalAcquire(roots: [URL], ownerId: UUID) async throws -> UUID {
        try Task.checkCancellation()
        let token = UUID()
        arrivals[token] = Arrival(ownerId: ownerId,
            context: NativeRPCContext(caller: .internalEngine, ownerID: "arrival-watch:" + token.uuidString))
        let acquisition = Task { try await acquireArrival(roots, token: token) }
        arrivals[token]?.acquisition = acquisition
        do {
            try await withTaskCancellationHandler {
                try await acquisition.value
                try Task.checkCancellation()
            } onCancel: {
                acquisition.cancel()
                Task { await self.arrivalRelease(token) }
            }
            guard arrivals[token]?.ready == true, arrivals[token]?.drain == nil else { throw CancellationError() }
            return token
        } catch {
            await arrivalRelease(token)
            throw error
        }
    }

    private func acquireArrival(_ roots: [URL], token: UUID) async throws {
        for url in roots {
            try checkArrival(token)
            guard url.isFileURL else { throw NativeRPCError.invalidArguments("A watch root must be a file URL") }
            guard let context = arrivals[token]?.context else { throw CancellationError() }
            let root = try await git.authority.authorize(url.path, context: context).path
            try checkArrival(token)
            if arrivals[token]?.roots[root] != nil { continue }
            let shared = groups[root] != nil
            let group = ensureGroup(root, context: context)
            groups[root]?.arrivals.insert(token)
            arrivals[token]?.roots[root] = group.id
            let initial = try await initialized(root, id: group.id)
            let first: NativeRPCValue
            if shared { first = try await git.status(cwd: root, context: context) } else { first = initial }
            try checkArrival(token)
            // A real plain folder may gain a repository later. Failed Git or
            // unreadable roots are not successful empty inventory evidence.
            guard first["repo"].bool == true ||
                  (first["reason"].string == "not-a-repo" && first["canInit"].bool == true) else {
                throw NativeRPCError(code: "file-watch", message: "Repository watch status is unavailable")
            }
            if first["repo"].bool == true {
                try await validateArrivalMetadata(root, id: group.id, context: context)
                try checkArrival(token)
            }
            guard groups[root]?.group.id == group.id,
                  groups[root]?.arrivals.contains(token) == true else { throw CancellationError() }
        }
        try checkArrival(token)
        arrivals[token]?.ready = true
    }

    private func validateArrivalMetadata(_ root: String, id: UUID, context: NativeRPCContext) async throws {
        // metadataDirectories intentionally tolerates failed common-dir discovery
        // for the UI. An Arrival lease must cover both actual Git directories.
        let outcome = try await git.workspaceCommand(cwd: root,
            arguments: ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"],
            context: context, writing: false)
        try Task.checkCancellation()
        let paths = outcome.stdout.split(separator: "\n").map(String.init)
        guard outcome.ok, !outcome.missing, !outcome.timedOut, paths.count == 2,
              paths.allSatisfy({ $0.hasPrefix("/") }), let watch = groups[root], watch.group.id == id,
              Set(paths).isSubset(of: watch.paths) else {
            throw NativeRPCError(code: "file-watch", message: "Repository metadata watch coverage is unavailable")
        }
    }

    private func checkArrival(_ token: UUID) throws {
        try Task.checkCancellation()
        guard let lease = arrivals[token], lease.drain == nil else { throw CancellationError() }
    }

    /// Arrival callbacks must use this overload, rather than a global/UI observer.
    /// Release cancels queued deliveries and waits for callbacks already entered.
    public func observeGit(arrivalToken token: UUID,
        _ callback: @escaping @Sendable (String, NativeRPCValue) async -> Void) throws -> UUID {
        try checkArrival(token)
        guard arrivals[token]?.ready == true else { throw CancellationError() }
        let id = UUID()
        arrivals[token]?.observers[id] = callback
        return id
    }

    /// Call from the lifecycle owner, outside the callback being drained.
    public func arrivalRelease(_ token: UUID) async {
        guard let task = beginRelease(token) else { return }
        await task.value
    }

    private func beginRelease(_ token: UUID) -> Task<Void, Never>? {
        guard var lease = arrivals[token] else { return nil }
        if let drain = lease.drain { return drain }
        lease.ready = false
        lease.observers.removeAll()
        lease.acquisition?.cancel()
        let deliveries = lease.deliveries.values.map(\.task)
        for task in deliveries { task.cancel() }
        var stages: [Task<Void, Never>] = []
        var initializers: [Task<NativeRPCValue, Error>] = []
        for (root, id) in lease.roots where groups[root]?.group.id == id {
            groups[root]?.arrivals.remove(token)
            if let removed = removeEmpty(root, id: id) {
                if let refresh = removed.refresh { stages.append(refresh) }
                if let initialize = removed.initialize { initializers.append(initialize) }
            }
        }
        let acquisition = lease.acquisition
        let drain = Task { [weak self] in
            // Cleanup intentionally ignores acquisition errors, while its caller
            // receives the original failure. Never wait under a blocking lock.
            _ = try? await acquisition?.value
            for task in initializers { _ = try? await task.value }
            for task in stages { await task.value }
            for task in deliveries { await task.value }
            await self?.finishedRelease(token)
        }
        lease.drain = drain
        arrivals[token] = lease
        return drain
    }
    private func finishedRelease(_ token: UUID) { arrivals[token] = nil }

    private func ensureGroup(_ root: String, context: NativeRPCContext) -> Group {
        if let watch = groups[root] { return watch.group }
        let group = Group(root: root)
        var watch = Watch(group: group)
        watch.initialize = Task { try await initialize(root, id: group.id, context: context) }
        groups[root] = watch
        return group
    }
    private func initialized(_ root: String, id: UUID) async throws -> NativeRPCValue {
        guard let watch = groups[root], watch.group.id == id, let task = watch.initialize else { throw CancellationError() }
        return try await task.value
    }
    private func initialize(_ root: String, id: UUID, context: NativeRPCContext) async throws -> NativeRPCValue {
        let first = try await git.status(cwd: root, context: context)
        let directories = try await git.metadataDirectories(cwd: root, context: context)
        try Task.checkCancellation()
        guard groups[root]?.group.id == id, groups[root]?.occupied == true else { throw CancellationError() }
        let stop = try streamFactory([root] + directories) { [weak self] in
            Task { await self?.changed(root, id: id) }
        }
        groups[root]?.last = first
        groups[root]?.paths = Set([root] + directories)
        groups[root]?.stopStream = stop
        return first
    }

    public func unwatch(cwd: String, ownerID: String) {
        let canonical = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
        for root in Array(groups.keys) where root == cwd || root == canonical {
            if let id = groups[root]?.group.id { unwatch(root: root, id: id, ownerID: ownerID) }
        }
    }
    private func unwatch(root: String, id: UUID, ownerID: String) {
        guard groups[root]?.group.id == id, var owner = groups[root]?.owners[ownerID] else { return }
        owner.refs -= 1
        groups[root]?.owners[ownerID] = owner.refs > 0 ? owner : nil
        _ = removeEmpty(root, id: id)
    }
    private func removeEmpty(_ root: String, id: UUID) -> Watch? {
        guard let watch = groups[root], watch.group.id == id, !watch.occupied else { return nil }
        groups[root] = nil
        watch.initialize?.cancel(); watch.refresh?.cancel(); watch.stopStream?()
        return watch
    }
    public func removeOwner(_ ownerID: String) async {
        for root in Array(groups.keys) {
            guard let id = groups[root]?.group.id else { continue }
            groups[root]?.owners[ownerID] = nil
            _ = removeEmpty(root, id: id)
        }
        await files.removeOwner(ownerID)
    }
    public func observeGit(_ callback: @escaping @Sendable (String, NativeRPCValue) async -> Void) -> UUID {
        let id = UUID(); observers[id] = callback; return id
    }
    public func removeObserver(_ id: UUID) {
        observers[id] = nil
        for token in Array(arrivals.keys) {
            arrivals[token]?.observers[id] = nil
            if let lease = arrivals[token] {
                for delivery in lease.deliveries.values where delivery.observer == id { delivery.task.cancel() }
            }
        }
    }
    public func stop() {
        for token in Array(arrivals.keys) { _ = beginRelease(token) }
        for watch in groups.values { watch.initialize?.cancel(); watch.refresh?.cancel(); watch.stopStream?() }
        groups.removeAll(); observers.removeAll()
    }
    public var count: Int { groups.count }
    private func changed(_ root: String, id: UUID) {
        guard groups[root]?.group.id == id else { return }
        groups[root]?.dirty = true
        guard groups[root]?.refresh == nil else { return }
        groups[root]?.refresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await self?.refresh(root, id: id)
        }
    }
    private func refresh(_ root: String, id: UUID) async {
        guard let watch = groups[root], watch.group.id == id else { return }
        groups[root]?.dirty = false
        await files.invalidate(root: root)
        var status: NativeRPCValue?
        for (ownerID, owner) in watch.owners {
            do {
                _ = try await git.authority.authorize(root, context: owner.context)
                if status == nil { status = try await git.status(cwd: root, context: owner.context) }
            } catch {
                if groups[root]?.group.id == id { groups[root]?.owners[ownerID] = nil }
            }
        }
        var authorizedArrivals: Set<UUID> = []
        for token in watch.arrivals {
            guard let context = arrivals[token]?.context, arrivals[token]?.drain == nil,
                  groups[root]?.group.id == id, groups[root]?.arrivals.contains(token) == true else { continue }
            do {
                _ = try await git.authority.authorize(root, context: context)
                if status == nil { status = try await git.status(cwd: root, context: context) }
                authorizedArrivals.insert(token)
            } catch {
                // Losing a read is not a deletion or an empty source. Keep the
                // lease for exact release; its consumer must rescan authoritatively.
                continue
            }
        }
        guard groups[root]?.group.id == id, !Task.isCancelled else { return }
        if removeEmpty(root, id: id) != nil { return }
        for ownerID in groups[root]?.owners.keys.map({ $0 }) ?? [] {
            try? await registry.publish("fs:changed", arguments: [.string(root)], ownerID: ownerID)
            guard groups[root]?.group.id == id, !Task.isCancelled else { return }
        }
        if let status {
            // File content can change without changing Git's porcelain status.
            // Arrival gets that invalidation too; it is not retained-byte proof.
            deliverArrival(root, id: id, status: status, authorized: authorizedArrivals)
            if status != groups[root]?.last {
                groups[root]?.last = status
                for ownerID in groups[root]?.owners.keys.map({ $0 }) ?? [] {
                    try? await registry.publish("git:status-changed", arguments: [.string(root), status], ownerID: ownerID)
                    guard groups[root]?.group.id == id, !Task.isCancelled else { return }
                }
                for (observerID, observer) in Array(observers) {
                    guard observers[observerID] != nil, groups[root]?.group.id == id, !Task.isCancelled else { continue }
                    await observer(root, status)
                }
            }
        }
        guard groups[root]?.group.id == id else { return }
        groups[root]?.refresh = nil
        if groups[root]?.dirty == true { changed(root, id: id) }
    }
    private func deliverArrival(_ root: String, id: UUID, status: NativeRPCValue, authorized: Set<UUID>) {
        for token in authorized {
            guard let lease = arrivals[token], lease.ready, lease.drain == nil else { continue }
            for (observerID, callback) in lease.observers {
                let deliveryID = UUID()
                let task = Task { [weak self] in
                    guard let self else { return }
                    if await self.canDeliver(token, observer: observerID, root: root, group: id), !Task.isCancelled {
                        await callback(root, status)
                    }
                    await self.delivered(token, id: deliveryID)
                }
                arrivals[token]?.deliveries[deliveryID] = Delivery(observer: observerID, task: task)
            }
        }
    }
    private func canDeliver(_ token: UUID, observer: UUID, root: String, group: UUID) -> Bool {
        guard let lease = arrivals[token] else { return false }
        return lease.ready && lease.drain == nil && lease.observers[observer] != nil &&
            lease.roots[root] == group && groups[root]?.group.id == group
    }
    private func delivered(_ token: UUID, id: UUID) { arrivals[token]?.deliveries[id] = nil }

    private final class EventBox: @unchecked Sendable {
        let event: @Sendable () -> Void
        init(_ event: @escaping @Sendable () -> Void) { self.event = event }
    }
    private final class Stream: @unchecked Sendable {
        private let queue = DispatchQueue(label: "dev.terminaldeck.native.file-events", qos: .utility)
        private var reference: FSEventStreamRef?
        private let box: EventBox
        init(paths: [String], event: @escaping @Sendable () -> Void) throws {
            box = EventBox(event)
            var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
                retain: { pointer in
                    guard let pointer else { return nil }
                    _ = Unmanaged<EventBox>.fromOpaque(pointer).retain(); return pointer
                }, release: { pointer in
                    if let pointer { Unmanaged<EventBox>.fromOpaque(pointer).release() }
                }, copyDescription: nil)
            let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
                if let info { Unmanaged<EventBox>.fromOpaque(info).takeUnretainedValue().event() }
            }
            guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context, paths as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.25,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)) else {
                throw NativeRPCError(code: "file-watch", message: "The native filesystem event stream could not be created")
            }
            reference = stream
            FSEventStreamSetDispatchQueue(stream, queue)
            guard FSEventStreamStart(stream) else { stop(); throw NativeRPCError(code: "file-watch", message: "The native filesystem event stream could not be started") }
        }
        func stop() {
            guard let stream = reference else { return }
            reference = nil; FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        }
        deinit { stop() }
    }
}
