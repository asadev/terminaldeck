import CryptoKit
import Foundation
import Darwin
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

// SwiftPM can buffer a whole test bundle's console output. This optional metadata-only
// append lets the owned runner observe clocks and counts while long measurements run.
private func headsProgress(_ text: String) {
    print(text)
    fflush(nil) // Flush test-runner events too, so completed checks remain visible during a long replay.
    guard let path = ProcessInfo.processInfo.environment["TD_FOLDERS3_PROGRESS"] else { return }
    let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return }
    defer { close(fd) }
    let bytes = Array((text + "\n").utf8)
    _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
}

private struct HeadsTestFixture: Sendable {
    static let subject = CloudSubject(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111")
    struct Clock: Sendable { let ms: Int64 = 1_900_000_000_000 }
    let base: URL
    let deviceA: String
    let deviceB = UUID().uuidString.lowercased()
    let clock = Clock()
    init(deviceA: String = UUID().uuidString.lowercased()) throws {
        self.deviceA = deviceA
        let scratch = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .resolvingSymlinksInPath().appendingPathComponent(".folders3-fixtures", isDirectory: true)
        base = scratch.appendingPathComponent("f-" + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }
    func close() { try? FileManager.default.removeItem(at: base) }
}

private struct HeadsIdentity: Sendable {
    let device: String
    let seed: UInt8
    func key() throws -> P256.Signing.PrivateKey { try .init(rawRepresentation: Data(repeating: seed, count: 32)) }
    func sign(_ bytes: Data) throws -> String { CloudSyncBytes.base64(try key().signature(for: bytes).rawRepresentation) }
    func jwk() throws -> CloudPublicJWK {
        let raw = [UInt8](try key().publicKey.x963Representation)
        return .init(kty: "EC", crv: "P-256", x: CloudSyncBytes.base64(Data(raw[1..<33])), y: CloudSyncBytes.base64(Data(raw[33..<65])))
    }
}

private actor HeadsTrust: CloudDeviceTrustPort {
    var keys: [String: CloudPublicJWK] = [:]
    init(_ identities: [HeadsIdentity]) throws {
        for identity in identities { keys[identity.device] = try identity.jwk() }
    }
    func trustedSigningKey(deviceId: String) -> CloudPublicJWK? { keys[deviceId] }
}

private enum HeadsFixtureFailure: Error { case wrongFile(Int), unexpectedFile(Int), noPlacementBoundary, badRequest }

private struct HeadsLayout: Sendable {
    let keys: [String]
    let roots: [String: URL]
    let count: Int
    let keptDeletes: Int
    let newerCount: Int
    func path(_ index: Int) -> String { keys[index % 4] + "/notes/group-\(index % 64)/file-\(index).txt" }
    func destination(_ index: Int) -> URL { roots[keys[index % 4]]!.appendingPathComponent("notes/group-\(index % 64)/file-\(index).txt") }
    func bytes(_ index: Int) -> Data { Data(("file \(index): " + String(repeating: "fixture ", count: 64)).utf8) }
    func expected(_ index: Int) -> Data {
        (keptDeletes..<(keptDeletes + newerCount)).contains(index) ? Data("newer local \(index)".utf8) : bytes(index)
    }
    func verify(absentDeletes: Int) throws {
        for index in 0..<count {
            guard (try? Data(contentsOf: destination(index))) == expected(index) else { throw HeadsFixtureFailure.wrongFile(index) }
        }
        for index in count..<(count + absentDeletes) {
            guard !FileManager.default.fileExists(atPath: destination(index).path) else { throw HeadsFixtureFailure.unexpectedFile(index) }
        }
    }
}

/// Records the actual placement boundary, before the engine starts ordinary history replay.
/// The synthetic service never reads the app's real folders or contacts a Cloud account.
private actor HeadsPlacementProof {
    let layout: HeadsLayout
    let absentDeletes: Int
    let readsPerSecond: Double
    var began = Date()
    var seconds: TimeInterval?
    var readsAtPlacement = 0
    init(layout: HeadsLayout, absentDeletes: Int, readsPerSecond: Double) {
        self.layout = layout; self.absentDeletes = absentDeletes; self.readsPerSecond = readsPerSecond
    }
    func start() { began = Date() }
    func check(downloads: Int) throws {
        guard seconds == nil else { return }
        let elapsed = Date().timeIntervalSince(began)
        try layout.verify(absentDeletes: absentDeletes)
        seconds = elapsed; readsAtPlacement = downloads
        headsProgress("APP-FOLDERS3 HEADS PLACED: \(layout.count) files, 4 projects, \(layout.count + layout.keptDeletes + absentDeletes) history packages, \(layout.newerCount) newer local files preserved, \(layout.keptDeletes + absentDeletes) old deletes harmless; \(elapsed) seconds (\(elapsed / 60) minutes); \(downloads) signed package downloads; synthetic network at \(readsPerSecond) reads/second plus 80ms latency")
    }
    func result() -> (seconds: TimeInterval?, reads: Int) { (seconds, readsAtPlacement) }
}

private struct HeadsServiceSeed: Sendable {
    let entries: [CloudChangeEntry]
    let objects: [String: Data]
    let objectSequences: [String: String]
    let catalogue: [CloudProjectFileHead]
}

private actor HeadsMemoryService: CloudSyncEnginePorts, CloudSyncObjectIO {
    let localDevice: String
    let pace: CloudSyncTransferPacer
    let latency: Duration
    let measuredRate: Double
    var entries: [CloudChangeEntry] = []
    var objects: [String: Data] = [:]
    var objectSequences: [String: String] = [:]
    var catalogue: [CloudProjectFileHead] = []
    var selected = Set<String>()
    var downloadedSelected = Set<String>()
    var downloads = 0, changesCalls = 0, catalogueCalls = 0, published = 0
    var lastPublishedItems: [CloudProjectFileHead] = []
    // fix9: a renamed list (a new publication elsewhere) and a refused publication.
    var generationName = "fixture-generation"
    /// The position the list was made at; nil: the end of the feed.
    var listedThrough: Int?
    func listEnds(at position: Int) { listedThrough = position }
    var publishFailure: CloudFailure?
    var publishAttempts = 0
    func renameGeneration() { generationName = UUID().uuidString.lowercased() }
    func failPublications(_ failure: CloudFailure?) { publishFailure = failure }
    var lastPublishedThrough: CloudSequence?
    var active = 0, peak = 0, oldDownloadsBeforePlacement = 0
    var historyBegan = false
    var proof: HeadsPlacementProof?
    var streams: [AsyncThrowingStream<CloudEvent, Error>.Continuation] = []
    init(localDevice: String, paced: Bool, readsPerSecond: Double = CloudSyncServicePace.bulkReadsPerSecond, seed: HeadsServiceSeed? = nil) {
        self.localDevice = localDevice
        measuredRate = readsPerSecond
        pace = paced ? .init(perSecond: readsPerSecond) : .instant()
        latency = paced ? .milliseconds(80) : .zero
        if let seed {
            entries = seed.entries; objects = seed.objects
            objectSequences = seed.objectSequences; catalogue = seed.catalogue
        }
    }
    func exportSeed() -> HeadsServiceSeed {
        .init(entries: entries, objects: objects, objectSequences: objectSequences, catalogue: catalogue)
    }
    func seed(_ segment: CloudSegment, peer: String, head: CloudProjectFileHead?) throws {
        let d = segment.descriptor, sequence = CloudSequence(UInt64(entries.count + 1))
        objects[d.segmentId] = try CloudSyncBytes.unbase64(segment.ciphertext)
        objectSequences[d.segmentId] = sequence.rawValue
        entries.append(.init(seq: sequence, storageClass: .brain, segmentId: d.segmentId, requestId: d.requestId,
            purpose: .brain, domains: d.domains, keyEpoch: d.keyEpoch, sha256: d.sha256, bytes: d.bytes,
            opCount: d.opCount, format: d.format, signature: d.signature, deviceId: peer,
            createdAt: CloudSyncBytes.now(), getUrl: URL(string: "https://heads.test/" + d.segmentId)!))
        if let head { catalogue.append(head) }
    }
    func finishCatalogue(proof: HeadsPlacementProof? = nil) {
        catalogue.sort { $0.key < $1.key }
        selected = Set(catalogue.flatMap(\.sequences).map(\.rawValue))
        self.proof = proof
    }
    func corruptCatalogue() {
        guard let first = catalogue.first else { return }
        catalogue[0] = .init(key: first.key, version: UUID().uuidString.lowercased(), at: first.at,
            deviceId: first.deviceId, sequences: first.sequences)
    }
    func metrics() -> (downloads: Int, changes: Int, catalogues: Int, peak: Int, oldBeforePlacement: Int) {
        (downloads, changesCalls, catalogueCalls, peak, oldDownloadsBeforePlacement)
    }
    func projectHeads(after: String?, generation: String?) async throws -> CloudProjectHeadPage? {
        try await pace.take()
        catalogueCalls += 1
        guard generation == nil || generation == generationName else { throw CloudFailure.versionChanged }
        let start = after.flatMap { cursor in catalogue.firstIndex { $0.key > cursor } } ?? (after == nil ? 0 : catalogue.count)
        let end = min(catalogue.count, start + 128)
        let page = Array(catalogue[start..<end])
        return .init(generation: generationName, through: .init(UInt64(listedThrough ?? entries.count)), items: page,
            next: end < catalogue.count ? page.last?.key : nil)
    }
    func publishProjectHeads(_ items: [CloudProjectFileHead], through: CloudSequence) throws {
        publishAttempts += 1
        if let publishFailure { throw publishFailure }
        published += 1; lastPublishedItems = items; lastPublishedThrough = through
    }
    // The rest of what the real transport is asked for (`CloudSyncEnginePorts`).
    func onWake(_ handler: @escaping @Sendable () async -> Void) {}
    func currentDeviceId() -> String { localDevice }
    /// The packs that may go, as said by this Mac; a service that does not take them (every other test) answers 404.
    var takesNames = false, names: [CloudSpaceNames] = []
    func takeNames() { takesNames = true }
    func nameSpace(_ page: CloudSpaceNames) throws -> CloudSpaceAnswer {
        guard takesNames else { throw CloudFailure.remote(.init(code: "not_found", message: "Not found.", retryable: false, requestId: "r")) }
        names.append(page)
        return .init(next: nil, named: page.packs.count, refused: 0)
    }
    func publication() -> (count: Int, items: [CloudProjectFileHead], through: CloudSequence?) {
        (published, lastPublishedItems, lastPublishedThrough)
    }
    func changes(after: CloudSequence, limit: Int) async throws -> CloudChangePage {
        // Discovery may inspect all descriptors first. No object is downloaded by discovery.
        try await pace.take()
        changesCalls += 1
        let offset = min(entries.count, Int(after.rawValue) ?? 0), end = min(entries.count, offset + limit)
        let page = Array(entries[offset..<end])
        return .init(segments: page, headSeq: .init(UInt64(entries.count)), nextAfter: page.last?.seq ?? after, hasMore: end < entries.count)
    }
    func download(_ url: URL, maximumBytes: Int) async throws -> Data {
        guard url.host == "heads.test", let bytes = objects[url.lastPathComponent], bytes.count <= maximumBytes,
            let sequence = objectSequences[url.lastPathComponent] else { throw HeadsFixtureFailure.badRequest }
        if !historyBegan, !selected.contains(sequence), downloadedSelected == selected {
            // Descriptor discovery may already have advanced the ordinary cursor. The first
            // obsolete object is the reliable boundary between selected heads and later history.
            historyBegan = true
            try await proof?.check(downloads: downloads)
        }
        try await pace.take()
        downloads += 1
        if downloads % 4096 == 0 { headsProgress("APP-FOLDERS3 PROGRESS: \(measuredRate) reads/s, \(downloads) package reads") }
        if selected.contains(sequence) { downloadedSelected.insert(sequence) }
        else if !historyBegan { oldDownloadsBeforePlacement += 1 }
        active += 1; peak = max(peak, active)
        defer { active -= 1 }
        if latency > .zero { try await Task.sleep(for: latency) }
        return bytes
    }
    func events() -> AsyncThrowingStream<CloudEvent, Error> {
        AsyncThrowingStream { stream in
            streams.append(stream)
            stream.yield(.init(v: 1, type: "hello", id: UUID().uuidString, payload: .init(.object([]))))
        }
    }
    func stop() { for stream in streams { stream.finish() }; streams = [] }
    func capabilities() -> CloudGate { .init(features: []) }
    func devices() -> CloudDeviceList { .init(devices: [], receiverDeviceId: nil) }
    func state() -> CloudRemoteState {
        .init(headSeq: .init(UInt64(entries.count)), checkpoint: nil, devicesVersion: .zero, vaultState: .unset,
            vaultEpoch: 1, vaultVersion: .zero, capabilities: .init(features: []),
            budget: .init(day: "fixture", requestsLeft: 1_000_000, writesLeft: 1_000_000, bytesLeft: 1_000_000_000))
    }
    func applied(brainSeq: CloudSequence, secretsSeq: CloudSequence, checkpointId: String?) async throws -> CloudAppliedReceipt {
        try await pace.take()
        return .init(brainSeq: brainSeq, secretsSeq: secretsSeq)
    }
    func checkpoint() -> CloudCheckpoint? { nil }
    func commit(_ segment: CloudSegment) throws -> CloudReceipt { throw CloudFailure.unsupportedFormat }
    func registerDevice(_ request: CloudDeviceRegistration) throws -> CloudDeviceRegistrationReceipt { throw CloudFailure.unsupportedFormat }
    func upload(_ bytes: Data, ticket: CloudBlobTicket) throws { throw CloudFailure.unsupportedFormat }
    func prepareBlobs(_ items: [CloudBlobUpload]) throws -> [CloudBlobTicket] { throw CloudFailure.unsupportedFormat }
    func finalizeBlobs(_ items: [CloudBlobFinalize]) throws -> [CloudBlobResult] { throw CloudFailure.unsupportedFormat }
    func readBlobs(ids: [String]) throws -> [CloudBlobDownload] { throw CloudFailure.unsupportedFormat }
    func publishCheckpoint(_ request: CloudCheckpointRequest) throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func verifyCheckpoint(id: String, inventoryDigest: String, counts: CloudCounts) throws -> [String] { throw CloudFailure.unsupportedFormat }
    func takeLease(_ request: CloudLeaseRequest) throws -> CloudLease { throw CloudFailure.unsupportedFormat }
    func releaseLease(resourceId: String, generation: CloudSequence) throws { throw CloudFailure.unsupportedFormat }
}

@Suite("Project files: newest signed packages arrive first")
struct ProjectHeadsTransferTests {
    fileprivate func content() throws -> CloudSyncContent {
        try .init(subject: HeadsTestFixture.subject.sub, epoch: 1, keyProvider: { _ in Data(0..<32) })
    }
    fileprivate func signed(_ operation: CloudOperation, by peer: HeadsIdentity) async throws -> CloudSegment {
        let id = UUID().uuidString.lowercased(), request = UUID().uuidString.lowercased()
        let envelope = try await content().seal(CloudSyncPack.encode([operation]), blobId: id,
            storageClass: .brain, purpose: .brain, epoch: 1, codec: .identity)
        let bytes = try CloudSyncCanonical.encode(envelope)
        let unsigned = CloudSegmentDescriptor(segmentId: id, requestId: request, storageClass: .brain, purpose: .brain,
            domains: ["project-folders"], keyEpoch: 1, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count),
            opCount: 1, format: "td-ops-1", signature: "")
        let signature = try peer.sign(unsigned.syncSigningBytes(subject: HeadsTestFixture.subject.sub))
        return .init(descriptor: .init(segmentId: id, requestId: request, storageClass: .brain, purpose: .brain,
            domains: ["project-folders"], keyEpoch: 1, sha256: unsigned.sha256, bytes: unsigned.bytes,
            opCount: 1, format: "td-ops-1", signature: signature), ciphertext: CloudSyncBytes.base64(bytes))
    }
    fileprivate func operation(layout: HeadsLayout, index: Int, peer: HeadsIdentity, storeID: String,
                           at: Int64, version: String, parent: String? = nil, archive: Bool = false) throws -> CloudOperation {
        let key = "file/projects/" + layout.path(index), body = layout.bytes(index), parents = parent.map { [$0] } ?? []
        let payload: CloudValue
        if archive {
            payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(CloudBrainFilesArchiveMarker(
                storeId: storeID, inventoryRow: "I26", key: key, version: version,
                resourceHash: BackendCloudBrainMemoryHash.bytes(body), parents: parents)))
        } else {
            payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(CloudBrainMemoryPart(
                storeId: storeID, inventoryRow: "I26", key: key, version: version,
                resourceHash: BackendCloudBrainMemoryHash.bytes(body), bytes: String(body.count), index: 0, count: 1,
                parents: parents, data: body.base64EncodedString())))
        }
        let suffix = archive ? "\narchive" : "\n0", id = BackendCloudBrainMemoryHash.operationId(version + suffix)
        return .init(v: 1, opId: id, originDevice: peer.device, domain: "project-folders",
            entityId: BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + suffix), revision: id,
            parents: parents.map { BackendCloudBrainMemoryHash.operationId($0 + suffix) }, kind: archive ? .archive : .put,
            source: .init(sourceId: "projects", recordId: key), createdAt: at, payload: payload,
            payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload)))
    }
    fileprivate func layout(_ f: HeadsTestFixture, count: Int, keptDeletes: Int = 0, newerCount: Int = 0) throws -> HeadsLayout {
        let keys = (0..<4).map { CloudProjectFoldersRules.key(projectId: "project-\($0)") }
        let roots = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, f.base.appendingPathComponent("new-mac/project-\($0.offset)")) })
        for root in roots.values { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        return .init(keys: keys, roots: roots, count: count, keptDeletes: keptDeletes, newerCount: newerCount)
    }
    fileprivate func receiver(_ f: HeadsTestFixture, layout: HeadsLayout) async throws -> BackendCloudFolder {
        let owner = try BackendCloudFolder(deviceId: f.deviceB, folder: f.base.appendingPathComponent("unused"),
            stateRoot: f.base.appendingPathComponent("owner-state"), kind: .projectFolders, roots: .init(many: layout.roots),
            everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { f.clock.ms })
        try await owner.markCloudRead()
        return owner
    }
    fileprivate func engine(_ f: HeadsTestFixture, service: HeadsMemoryService, owner: BackendCloudFolder,
                        trusted: Bool = true, through wire: (any CloudTransportPort)? = nil) async throws -> CloudSyncEngine {
        let local = HeadsIdentity(device: f.deviceB, seed: 7), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let store = try CloudSyncStore(root: f.base.appendingPathComponent("sync"), subject: HeadsTestFixture.subject)
        try store.set("baseline", "feed")
        let sync = try CloudSyncEngine(store: store, transport: wire ?? service, objects: service, content: content(),
            budget: .init(store: store), subject: HeadsTestFixture.subject.sub, deviceId: f.deviceB,
            epoch: 1, brainDomains: ["project-folders"], signer: { try local.sign($0) },
            trust: HeadsTrust(trusted ? [local, peer] : [local]))
        try await sync.register(adapter: owner)
        await owner.setProjectBacklogWaits { sequence in try? await sync.backlogWaits(after: sequence, domain: "project-folders") }
        return sync
    }
    fileprivate func seed(_ operation: CloudOperation, sequence: Int, head: Bool, peer: HeadsIdentity,
                      service: HeadsMemoryService) async throws {
        let decoded = try CloudProjectFileHead.part(operation)
        let part = try #require(decoded)
        let item = head ? CloudProjectFileHead(key: part.key, version: part.version, at: part.at,
            deviceId: part.deviceId, sequences: [.init(UInt64(sequence))]) : nil
        try await service.seed(signed(operation, by: peer), peer: peer.device, head: item)
    }

    /// The shape of his Mac on 22 Dec (31,548 files, 32,000 packages, 512 newer files of his, 452 old deletes) at a tenth of
    /// its size. In full size the placement took 923 to 3,056 s against 900: how busy the disk was. What makes it slow is
    /// counted now, never timed: saves, downloads and pages read. TD_CLOUD_FULL_SIZE=1 runs the full size (the slow one needs
    /// about an hour), with the same counts.
    private struct Replay {
        let full = ProcessInfo.processInfo.environment["TD_CLOUD_FULL_SIZE"] == "1"
        var count: Int { full ? 31_548 : 3_154 }
        var deletes: Int { full ? 226 : 23 }
        var newer: Int { full ? 512 : 51 }
        var packages: Int { count + 2 * deletes }
        var pages: Int { (packages + 127) / 128 }
    }
    // One immutable, authenticated source snapshot; receiving Macs have independent files and state.
    private static let replaySource = Task {
        let peer = HeadsIdentity(device: UUID().uuidString.lowercased(), seed: 8)
        return (peer, try await ProjectHeadsTransferTests().replaySeed(peer: peer))
    }

    @Test func projectFilesUseOnlyNewestPackagesBeforeHistoryAndFinishIdle() async throws {
        let (peer, seed) = try await Self.replaySource.value
        try await replay(readsPerSecond: 48, peer: peer, seed: seed)
    }

    @Test func projectFilesAtTodaysRateFinishIdle() async throws {
        let (peer, seed) = try await Self.replaySource.value
        try await replay(readsPerSecond: 10, peer: peer, seed: seed)
    }

    private func replaySeed(peer: HeadsIdentity) async throws -> HeadsServiceSeed {
        let f = try HeadsTestFixture(deviceA: peer.device); defer { f.close() }
        let shape = Replay(), layout = try layout(f, count: shape.count, keptDeletes: shape.deletes, newerCount: shape.newer)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false)
        let oldAt = f.clock.ms - 86_400_000, storeID = UUID().uuidString.lowercased()
        var versions: [Int: String] = [:]
        for sequence in 1...shape.packages {
            let n = sequence - 1, archive = n >= layout.count
            let index = archive ? (n - layout.count < shape.deletes ? n - layout.count : n - shape.deletes) : n
            let version = UUID().uuidString.lowercased()
            let operation = try operation(layout: layout, index: index, peer: peer, storeID: storeID,
                at: oldAt + Int64(n), version: version, parent: archive ? versions[index] ?? UUID().uuidString.lowercased() : nil,
                archive: archive)
            if n < shape.deletes { versions[n] = version }
            try await seed(operation, sequence: sequence, head: archive || n >= shape.deletes, peer: peer, service: service)
            if sequence % 4096 == 0 { headsProgress("APP-FOLDERS3 FIXTURE: \(sequence) signed source packages prepared") }
        }
        headsProgress("APP-FOLDERS3 FIXTURE READY: \(shape.packages) signed source packages; both measured Macs use the same immutable source snapshot")
        return await service.exportSeed()
    }

    private func replay(readsPerSecond: Double, peer: HeadsIdentity, seed: HeadsServiceSeed) async throws {
        let f = try HeadsTestFixture(deviceA: peer.device); defer { f.close() }
        let shape = Replay(), layout = try layout(f, count: shape.count, keptDeletes: shape.deletes, newerCount: shape.newer)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: true, readsPerSecond: readsPerSecond, seed: seed)
        let oldAt = f.clock.ms - 86_400_000
        for index in 0..<(shape.deletes + shape.newer) {
            let url = layout.destination(index)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try layout.expected(index).write(to: url)
            let at = index < shape.deletes ? oldAt - 60_000 : f.clock.ms
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)], ofItemAtPath: url.path)
        }
        let proof = HeadsPlacementProof(layout: layout, absentDeletes: shape.deletes, readsPerSecond: readsPerSecond)
        await service.finishCatalogue(proof: proof)
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        try await owner.headsFixtureCountSaves()
        await proof.start()
        headsProgress("APP-FOLDERS3 CLOCK START: \(readsPerSecond) reads/s, \(Date())")
        _ = try await sync.pull()
        let placement = await proof.result(), metrics = await service.metrics()
        #expect(placement.seconds != nil, "Every file must be checked before old history starts")
        #expect(placement.reads == shape.count + shape.deletes)
        #expect(metrics.oldBeforePlacement == 0)
        #expect(metrics.downloads == shape.packages, "Already verified current packages must not be downloaded a second time")
        #expect(metrics.peak >= 1 && metrics.peak <= 8)
        if readsPerSecond == 48 { #expect(metrics.peak > 1) } // At 10/s, 80ms reads need not overlap.
        // The list and the feed are read in pages, never once per file.
        #expect(metrics.catalogues <= shape.pages + 2, "\(metrics.catalogues) pages of the list")
        #expect(metrics.changes <= 3 * shape.pages + 8, "\(metrics.changes) pages of the feed")
        // Per file placed: 6 saves as its package is taken in (the 5 of any waiting package, and that it is the current one) and
        // 4 to place it (`aFirstReadMakesAtMostFourSavesPerFile`). His own newer files and the old deletes are few and may take
        // up to 40 each. One more save for every file is over the limit.
        let saves = try await owner.headsFixtureSaves(), placed = shape.count - shape.deletes - shape.newer
        #expect(saves > placed)
        #expect(saves <= 10 * placed + 40 * (shape.newer + 2 * shape.deletes) + 40, "\(saves) saves for \(shape.count) files")
        try layout.verify(absentDeletes: shape.deletes)
        let pending = try await owner.headsFixturePendingCounts()
        #expect(pending.history == 0 && pending.arrivals == 0)
        let before = await service.metrics().changes
        await sync.startEvents()
        let deadline = Date().addingTimeInterval(45)
        var stableSince: Date?, stableReads: Int?, idleReached = false
        while Date() < deadline {
            let reads = await service.metrics().changes, invariant = await sync.debugSyncInvariant()
            if reads > before && invariant.idle && invariant.broken == nil {
                if stableReads != reads { stableReads = reads; stableSince = Date() }
                if let stableSince, Date().timeIntervalSince(stableSince) >= 0.5 { idleReached = true; break }
            } else { stableSince = nil; stableReads = nil }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(idleReached, "Automatic startup must settle with no repeated reads")
        let invariant = await sync.debugSyncInvariant()
        #expect(invariant.idle && invariant.broken == nil)
        let quiet = await service.metrics()
        try await Task.sleep(for: .milliseconds(500))
        #expect(await service.metrics().changes == quiet.changes)
        #expect(await service.metrics().downloads == quiet.downloads)
        await sync.stop()
        headsProgress("APP-FOLDERS3 HEADS IDLE: \(readsPerSecond) reads/s, \(saves) saves, all \(shape.count) files rechecked after \(shape.packages) authenticated packages; no newer local bytes changed; no old delete removed a file; automatic startup idle and read-quiet")
    }

    /// 26 Dec: ten files deleted before this Mac joined, and a list of current files made before the deletes, between them,
    /// or after them, or no list at all (0 = before all ten; nil = none). Not one of the ten may be in the folder.
    @Test(arguments: [nil, 0, 8, 10] as [Int?]) func filesDeletedBeforeTheJoinNeverComeBackWhateverTheListsAge(deletesListed: Int?) async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 40), peer = HeadsIdentity(device: f.deviceA, seed: 8), deleted = 30..<40
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        let at = f.clock.ms - 86_400_000, listedDeletes = deleted.lowerBound + (deletesListed ?? 0)
        var versions: [String] = []
        for index in 0..<40 {
            versions.append(UUID().uuidString.lowercased())
            let put = try operation(layout: layout, index: index, peer: peer, storeID: storeID, at: at + Int64(index), version: versions[index])
            try await seed(put, sequence: index + 1, head: deletesListed != nil && !(deleted.lowerBound..<listedDeletes).contains(index), peer: peer, service: service)
        }
        for index in deleted {
            let removal = try operation(layout: layout, index: index, peer: peer, storeID: storeID, at: at + 60_000 + Int64(index),
                version: UUID().uuidString.lowercased(), parent: versions[index], archive: true)
            try await seed(removal, sequence: index + 11, head: deletesListed != nil && index < listedDeletes, peer: peer, service: service)
        }
        await service.finishCatalogue()
        await service.listEnds(at: 40 + (deletesListed ?? 10))
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        await owner.setDeleteRuleAnnounced { _ in false }
        for _ in 0..<3 { _ = try await sync.pull() }
        #expect(deleted.filter { FileManager.default.fileExists(atPath: layout.destination($0).path) } == [])
        for index in 0..<30 { #expect((try? Data(contentsOf: layout.destination(index))) == layout.bytes(index)) }
        #expect(try await owner.notHere().isEmpty)
        let pending = try await owner.headsFixturePendingCounts()
        #expect(pending.history == 0 && pending.arrivals == 0)
        await sync.stop()
    }

    @Test func mismatchedCatalogueFallsBackToSignedFeedWithoutPlacingItsClaim() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false)
        let operation = try operation(layout: layout, index: 0, peer: peer, storeID: UUID().uuidString.lowercased(),
            at: f.clock.ms - 60_000, version: UUID().uuidString.lowercased())
        try await seed(operation, sequence: 1, head: true, peer: peer, service: service)
        await service.finishCatalogue(); await service.corruptCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        #expect(await service.metrics().catalogues == 1)
        #expect(await sync.debugSyncInvariant().idle)
        await sync.stop()
    }

    @Test func catalogueCannotGrantTrustToAnUntrustedDevice() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false)
        let operation = try operation(layout: layout, index: 0, peer: peer, storeID: UUID().uuidString.lowercased(),
            at: f.clock.ms - 60_000, version: UUID().uuidString.lowercased())
        try await seed(operation, sequence: 1, head: true, peer: peer, service: service)
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner, trusted: false)
        _ = try await sync.pull()
        #expect(!FileManager.default.fileExists(atPath: layout.destination(0).path))
        #expect(await service.metrics().downloads == 0)
        await sync.stop()
    }

    @Test func ordinarySignedHistoryPublishesOnlyTheVerifiedNewestFileHead() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        let olderVersion = UUID().uuidString.lowercased(), latestVersion = UUID().uuidString.lowercased()
        let old = try operation(layout: layout, index: 0, peer: peer, storeID: storeID,
            at: f.clock.ms - 120_000, version: olderVersion)
        let latest = try operation(layout: layout, index: 0, peer: peer, storeID: storeID,
            at: f.clock.ms - 60_000, version: latestVersion, parent: olderVersion)
        // Start without any service catalogue: the ordinary signed feed is the only source.
        try await seed(old, sequence: 1, head: false, peer: peer, service: service)
        try await seed(latest, sequence: 2, head: false, peer: peer, service: service)
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        let publication = await service.publication()
        let decoded = try CloudProjectFileHead.part(latest)
        let part = try #require(decoded)
        #expect(publication.count == 1)
        #expect(publication.through == CloudSequence(2))
        #expect(publication.items == [CloudProjectFileHead(key: part.key, version: latestVersion, at: latest.createdAt,
            deviceId: peer.device, sequences: [CloudSequence(2)])])
        let core = try await owner.core()
        let current = try await core.currentVersion(sourceId: "projects", relative: layout.path(0))
        #expect(current?.version == latestVersion)
        let attributes = try FileManager.default.attributesOfItem(atPath: layout.destination(0).path)
        let modified = attributes[.modificationDate] as? Date
        let pending = try await owner.headsFixturePendingCounts()
        #expect(pending.history == 0 && pending.arrivals == 0)
        _ = try await sync.pull()
        #expect(await service.publication().count == 1)
        #expect(try await core.currentVersion(sourceId: "projects", relative: layout.path(0)) == current)
        #expect(try FileManager.default.attributesOfItem(atPath: layout.destination(0).path)[.modificationDate] as? Date == modified)
        try layout.verify(absentDeletes: 0)
        await sync.stop()
    }

    /// fix9 C00: a refused publication waits its back-off; before, the whole list was read and sent after every fetch.
    @Test func fix9ARefusedPublicationWaitsItsBackOff() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false)
        let operation = try operation(layout: layout, index: 0, peer: peer, storeID: UUID().uuidString.lowercased(),
            at: f.clock.ms - 60_000, version: UUID().uuidString.lowercased())
        try await seed(operation, sequence: 1, head: false, peer: peer, service: service)
        await service.finishCatalogue()
        await service.failPublications(.remote(.init(code: "too_large", message: "Too large.", retryable: false, requestId: "r")))
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        _ = try await sync.pull()
        #expect(await service.publishAttempts == 1)
        _ = try await sync.pull()
        _ = try await sync.pull()
        #expect(await service.publishAttempts == 1, "no new attempt before the back-off ends")
        await service.failPublications(nil)
        await sync.debugAllowProjectHeadsPublish()
        _ = try await sync.pull()
        #expect(await service.publishAttempts == 2)
        #expect(await service.publication().count == 1)
        await sync.stop()
    }

    /// fix9 C76: after this run's first list, only the heads that changed go up.
    @Test func fix9OnlyChangedHeadsArePublishedAgain() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 2), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        let first = UUID().uuidString.lowercased()
        let a = try operation(layout: layout, index: 0, peer: peer, storeID: storeID, at: f.clock.ms - 120_000, version: UUID().uuidString.lowercased())
        let b = try operation(layout: layout, index: 1, peer: peer, storeID: storeID, at: f.clock.ms - 120_000, version: first)
        try await seed(a, sequence: 1, head: false, peer: peer, service: service)
        try await seed(b, sequence: 2, head: false, peer: peer, service: service)
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        _ = try await sync.pull()
        #expect(await service.publication().items.count == 2)
        let newer = try operation(layout: layout, index: 1, peer: peer, storeID: storeID, at: f.clock.ms - 60_000,
            version: UUID().uuidString.lowercased(), parent: first)
        try await seed(newer, sequence: 3, head: false, peer: peer, service: service)
        await sync.debugAllowProjectHeadsPublish()
        _ = try await sync.pull()
        let publication = await service.publication()
        let decoded = try CloudProjectFileHead.part(newer)
        let part = try #require(decoded)
        #expect(publication.count == 2)
        #expect(publication.items.map(\.key) == [part.key], "only the changed file's head")
        #expect(publication.items.first?.version == part.version)
        await sync.stop()
    }

    /// fix9 C01: a Mac already past a new list (nothing of project folders set aside) reads one page of it, no feed
    /// windows and no signature checks.
    @Test func fix9ACaughtUpMacReadsOnePageOfANewList() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false)
        let operation = try operation(layout: layout, index: 0, peer: peer, storeID: UUID().uuidString.lowercased(),
            at: f.clock.ms - 60_000, version: UUID().uuidString.lowercased())
        try await seed(operation, sequence: 1, head: true, peer: peer, service: service)
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        let before = await service.metrics()
        await service.renameGeneration()
        await sync.projectFilesJoined()
        _ = try await sync.pull()
        let after = await service.metrics()
        #expect(after.catalogues == before.catalogues + 1)
        #expect(after.changes == before.changes + 1, "only the ordinary feed read")
        #expect(after.downloads == before.downloads)
        await sync.stop()
    }

    /// fix9 C02: discovery gives way to this Mac's own work at the slice and goes on next turn from where it stopped.
    @Test func fix9DiscoveryGivesWayToOwnWorkAndGoesOn() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        var parent: String?
        for sequence in 1...3 {
            let version = UUID().uuidString.lowercased()
            let operation = try operation(layout: layout, index: 0, peer: peer, storeID: storeID,
                at: f.clock.ms - 180_000 + Int64(sequence) * 1_000, version: version, parent: parent)
            try await seed(operation, sequence: sequence, head: sequence == 3, peer: peer, service: service)
            parent = version
        }
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        await sync.debugRequestSend()
        _ = try await sync.debugPull(slice: 0)
        #expect(await sync.debugPullRequested, "the rest is asked for at once")
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        // Before, the first fetch finished discovery in one step and the list was not read again.
        #expect(await service.metrics().catalogues == 2, "the second turn went on with the same list")
        await sync.stop()
    }

    /// fix11 C15: the placement of the newest project files gives way to this Mac's own work like discovery does,
    /// and the next turn goes on with the same list: every file placed once.
    @Test func fix11PlacementGivesWayToOwnWorkAndGoesOn() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 3), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        for index in 0..<3 {
            let operation = try operation(layout: layout, index: index, peer: peer, storeID: storeID,
                at: f.clock.ms - 120_000 + Int64(index) * 1_000, version: UUID().uuidString.lowercased())
            try await seed(operation, sequence: index + 1, head: true, peer: peer, service: service)
        }
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        // Project folders off first: the three packages wait for their kind, the feed is read to its end.
        await sync.hold(domains: ["project-folders"])
        _ = try await sync.pull()
        await sync.takeAgain(domains: ["project-folders"])
        await sync.debugRequestSend()
        _ = try await sync.debugPull(slice: 0)
        let placedFirst = (0..<3).filter { FileManager.default.fileExists(atPath: layout.destination($0).path) }.count
        #expect(placedFirst >= 1 && placedFirst < 3, "one turn placed \(placedFirst) of 3, then gave way")
        #expect(await sync.debugPullRequested, "the rest is asked for at once")
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        await sync.stop()
    }

    @Test func switchingProjectFilesBackOnUsesTheNewestCatalogue() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try layout(f, count: 1), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        let previous = UUID().uuidString.lowercased()
        let old = try operation(layout: layout, index: 0, peer: peer, storeID: storeID,
            at: f.clock.ms - 120_000, version: previous)
        let latest = try operation(layout: layout, index: 0, peer: peer, storeID: storeID,
            at: f.clock.ms - 60_000, version: UUID().uuidString.lowercased(), parent: previous)
        try await seed(old, sequence: 1, head: false, peer: peer, service: service)
        try await seed(latest, sequence: 2, head: true, peer: peer, service: service)
        await service.finishCatalogue()
        let owner = try await receiver(f, layout: layout), sync = try await engine(f, service: service, owner: owner)
        await sync.hold(domains: ["project-folders"])
        _ = try await sync.pull()
        #expect(!FileManager.default.fileExists(atPath: layout.destination(0).path))
        #expect(await service.metrics().downloads == 0)
        await sync.takeAgain(domains: ["project-folders"])
        _ = try await sync.pull()
        try layout.verify(absentDeletes: 0)
        #expect(await service.metrics().catalogues == 1)
        #expect(try await owner.headsFixturePendingCounts().history == 0)
        await sync.stop()
    }
}

/// s69 (28 Dec): since 22 Dec neither list ever went up from the app, while every test here was green: the app puts the
/// saved passwords' event tap around the real transport, the tests did not. These build the engine as the app does.
@Suite("The two Cloud lists go through the app's event tap")
struct CloudListsThroughTheTapTests {
    private let helper = ProjectHeadsTransferTests()

    @Test func bothListsReachTheServiceAndTheListIsAskedFor() async throws {
        let f = try HeadsTestFixture(); defer { f.close() }
        let layout = try helper.layout(f, count: 2), peer = HeadsIdentity(device: f.deviceA, seed: 8)
        let service = HeadsMemoryService(localDevice: f.deviceB, paced: false), storeID = UUID().uuidString.lowercased()
        let older = UUID().uuidString.lowercased(), latest = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        try await helper.seed(helper.operation(layout: layout, index: 0, peer: peer, storeID: storeID, at: f.clock.ms - 120_000, version: older),
            sequence: 1, head: false, peer: peer, service: service)
        try await helper.seed(helper.operation(layout: layout, index: 0, peer: peer, storeID: storeID, at: f.clock.ms - 60_000, version: latest, parent: older),
            sequence: 2, head: false, peer: peer, service: service)
        try await helper.seed(helper.operation(layout: layout, index: 1, peer: peer, storeID: storeID, at: f.clock.ms - 60_000, version: other),
            sequence: 3, head: false, peer: peer, service: service)
        await service.finishCatalogue()
        await service.takeNames()
        let tap = BackendCloudSecretsEventTap(upstream: service, sink: BackendCloudSecretsEventSink())
        let owner = try await helper.receiver(f, layout: layout)
        let sync = try await helper.engine(f, service: service, owner: owner, through: tap)
        for _ in 0..<3 { _ = try await sync.pull() }
        try layout.verify(absentDeletes: 0)
        #expect(await service.metrics().catalogues >= 1, "the list of current files is asked for")
        let publication = await service.publication()
        #expect(publication.count == 1)
        #expect(Set(publication.items.map(\.version)) == [latest, other], "the list of current files goes up")
        #expect(await service.names.map(\.packs) == [[], ["1"]], "the question, then the pack with the replaced version")
        await sync.stop()
    }
}

private extension BackendCloudFolder {
    func headsFixtureCountSaves() async throws {
        try state().savesForTests = 0
        try await core().headsFixtureCountSaves()
    }
    func headsFixtureSaves() async throws -> Int { try await (state().savesForTests ?? 0) + core().headsFixtureSaves() }
    func headsFixturePendingCounts() throws -> (history: Int64, arrivals: Int64) {
        let db = try state()
        return (try db.first("SELECT COUNT(*) FROM folder_history")?.int(0) ?? 0,
                try db.first("SELECT COUNT(*) FROM folder_arrived")?.int(0) ?? 0)
    }
}

private extension BackendCloudBrainFiles {
    func headsFixtureCountSaves() throws { try database().savesForTests = 0 }
    func headsFixtureSaves() throws -> Int { try database().savesForTests ?? 0 }
}
