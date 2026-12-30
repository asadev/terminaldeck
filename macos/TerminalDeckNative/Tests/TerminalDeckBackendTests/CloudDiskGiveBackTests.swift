import Darwin
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private extension BackendCloudBrainFiles {
    func spaceNow() throws -> (file: Int64, free: Int64) { try database().space() }
    /// What the giving back of Cloud space asks about these versions of the one file.
    func judged(_ contents: [Data]) throws -> [String] {
        let relative = try database().first("SELECT path FROM files WHERE source_id='notes'")?.text(0) ?? ""
        var said = try contents.map { data in
            let hash = BackendCloudBrainMemoryHash.bytes(data), agreed = try agreedVersion(sourceId: "notes", relative: relative, rawHash: hash)
            let bytes = try database().first("SELECT raw_bytes FROM resources WHERE raw_hash=?", [.text(hash)])?.int(0) ?? -1
            return "\(String(describing: agreed)) \(try chain(sourceId: "notes", relative: relative, from: [agreed?.version ?? ""], rawHash: hash)) \(Self.recordIds(version: agreed?.version ?? "", bytes: bytes).count)"
        }
        said.append("\(try versionsByFile(sourceId: "notes", after: nil, limit: 9).first?.versions as Any)")
        return said
    }
    /// The version with these bytes carries a time far ahead, and is the current one.
    func clockAhead(rawHash: String) throws {
        try database().run("UPDATE journal SET created_at=created_at+90000000000 WHERE raw_hash=?", [.text(rawHash)])
        try database().run("UPDATE files SET version=(SELECT version FROM journal WHERE raw_hash=?)", [.text(rawHash)])
    }
    func sweptRow() throws -> String? { try database().first("SELECT value FROM control WHERE key='leanSweptRowid'")?.text(0) }
}

/// s31 (26 Dec): the app's Cloud folder gives the disk back by itself. No version is lost, whatever stops it.
@Suite("Cloud: second copies give their disk space back", .serialized)
struct CloudDiskGiveBackTests {
    typealias F = CloudBrainFilesFixture
    struct Stopped: Error {}
    static let all = BackendCloudGiveBackPace(read: .max, seconds: 600)
    static func hash(_ data: Data) -> String { BackendCloudBrainMemoryHash.bytes(data) }
    static func bytes(_ count: Int, _ seed: UInt8) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) ^ seed }) }
    /// The bytes a second time on disk (never a clone).
    static func apart(_ f: F, _ a: String, _ b: String, _ data: Data) throws -> (URL, URL) {
        try f.write(a, data: data); try f.write(b, data: data)
        #expect(BackendCloudOneCopy.sameBlocks(f.url(a), f.url(b)) == false)
        return (f.url(a), f.url(b))
    }
    static func leftovers(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(BackendCloudOneCopy.prefix) }
    }

    @Test func twoCopiesOfTheSameBytesShareTheDiskAndStayTwoWholeFiles() throws {
        let f = try F(); defer { f.close() }
        let data = Self.bytes(300_000, 1), (kept, source) = try Self.apart(f, "kept/file", "copy/file", data)
        #expect(chmod(kept.path, 0o600) == 0)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: kept.path)
        #expect(try BackendCloudOneCopy.share(kept, from: source, sha256: Self.hash(data)) == .init(shared: true, read: 300_000))
        #expect(BackendCloudOneCopy.sameBlocks(kept, source) == true)
        let about = try FileManager.default.attributesOfItem(atPath: kept.path)
        #expect(about[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_000_000) && (about[.posixPermissions] as? Int) == 0o600)
        #expect(try Self.leftovers(f.url("kept")).isEmpty)
        // Again costs nothing, and a change or removal of one never touches the other.
        #expect(try BackendCloudOneCopy.share(kept, from: source, sha256: Self.hash(data)) == .init())
        let handle = try FileHandle(forWritingTo: source); try handle.write(contentsOf: Data("changed".utf8)); try handle.close()
        #expect(try Data(contentsOf: kept) == data)
        try FileManager.default.removeItem(at: source)
        #expect(try Data(contentsOf: kept) == data)
    }

    @Test func aSourceWithOtherBytesOrAVersionAlreadyGoneChangesNothing() throws {
        let f = try F(); defer { f.close() }
        let data = Self.bytes(100_000, 2)
        try f.write("kept/file", data: data); try f.write("copy/file", data: Self.bytes(100_000, 3))
        #expect(try BackendCloudOneCopy.share(f.url("kept/file"), from: f.url("copy/file"), sha256: Self.hash(data)).shared == false)
        #expect(try f.read("kept/file") == data)
        #expect(try BackendCloudOneCopy.share(f.url("kept/gone"), from: f.url("kept/file"), sha256: Self.hash(data)) == .init())
        #expect(!f.exists("kept/gone"))
        // Its 30 days end between the proof and the exchange: it does not come back.
        try f.write("copy/same", data: data)
        let result = try BackendCloudOneCopy.share(f.url("kept/file"), from: f.url("copy/same"), sha256: Self.hash(data)) { step in
            if step == .proven { try FileManager.default.removeItem(at: f.url("kept/file")) }
        }
        #expect(!result.shared && !f.exists("kept/file"))
        #expect(try Self.leftovers(f.url("kept")).isEmpty)
    }

    /// A file the system keeps compressed reads as empty once its flag is gone: such a clone never takes a version's place.
    @Test func aCompressedSourceNeverReplacesAVersionByAnEmptyFile() throws {
        let f = try F(); defer { f.close() }
        let data = Self.bytes(3_000, 33)
        try f.write("kept/file", data: data); try f.write("copy/file", data: Data())
        // The system's own form (`com.apple.decmpfs`, kind 3): the content sits in an attribute, the file itself is empty.
        var form = Data("fpmc".utf8) + Data([3, 0, 0, 0])
        withUnsafeBytes(of: UInt64(data.count).littleEndian) { form.append(contentsOf: $0) }
        form += Data([0xFF]) + data
        let source = f.url("copy/file")
        try #require(form.withUnsafeBytes { setxattr(source.path, "com.apple.decmpfs", $0.baseAddress, $0.count, 0, XATTR_SHOWCOMPRESSION) } == 0)
        try #require(chflags(source.path, UInt32(UF_COMPRESSED)) == 0)
        try #require(try Data(contentsOf: source) == data)
        for file in [source, f.url("kept/file")] { #expect((try? BackendCloudBrainMemoryHash.file(file)) == Self.hash(data)) }
        _ = try BackendCloudOneCopy.share(f.url("kept/file"), from: source, sha256: Self.hash(data))
        #expect(try f.read("kept/file") == data)
        #expect(try Self.leftovers(f.url("kept")).isEmpty)
    }

    @Test(arguments: [BackendCloudOneCopy.Step.cloned, .proven, .swapped])
    func aStopInTheMiddleLeavesAWholeFileAndTheNextPassFinishes(_ at: BackendCloudOneCopy.Step) throws {
        let f = try F(); defer { f.close() }
        let data = Self.bytes(200_000, 4), (kept, source) = try Self.apart(f, "kept/file", "copy/file", data)
        #expect(throws: Stopped.self) { try BackendCloudOneCopy.share(kept, from: source, sha256: Self.hash(data)) { if $0 == at { throw Stopped() } } }
        #expect(try Data(contentsOf: kept) == data)
        #expect(try Self.leftovers(f.url("kept")).count == 1)
        BackendCloudOneCopy.tidy(f.url("kept"))
        #expect(try Self.leftovers(f.url("kept")).count == 1, "a step that may still run is left alone")
        BackendCloudOneCopy.tidy(f.url("kept"), olderThan: 0)
        #expect(try Self.leftovers(f.url("kept")).isEmpty)
        _ = try BackendCloudOneCopy.share(kept, from: source, sha256: Self.hash(data))
        #expect(BackendCloudOneCopy.sameBlocks(kept, source) == true)
        #expect(try Data(contentsOf: kept) == data)
    }

    static func lean(_ f: F, _ machine: String, device: String) throws -> BackendCloudBrainFiles {
        let root = f.url(machine + "/copy")
        return try BackendCloudBrainFiles(inventoryRow: "I08", deviceId: device, stateRoot: f.url(machine + "/state"),
            sources: [.init(sourceId: "notes", root: root, include: ["**"], optional: false,
                            projection: .custom({ .write(root.appendingPathComponent($0.relative), $0.bytes) }))], lean: true)
    }

    /// Project folders: an arrived file was on this Mac twice. Everything that still has to go up goes up unchanged.
    @Test func retainedCopiesShareWithTheCopyOfTheFolderAndEverythingStillGoesUp() async throws {
        let f = try F(); defer { f.close() }
        let data = Self.bytes(120_000, 5)
        try f.write("a/copy/one.bin", data: data)
        let a = try Self.lean(f, "a", device: f.deviceA), b = try Self.lean(f, "b", device: f.deviceB)
        try FileManager.default.createDirectory(at: f.url("b/copy"), withIntermediateDirectories: true)
        _ = try await a.reconcile()
        let sent = try await F.local(a).operations
        _ = try await F.apply(b, sent, device: f.deviceA)
        try f.write("b/copy/small.txt", "small"); try f.write("b/copy/mine.bin", data: Self.bytes(90_000, 6))
        _ = try await b.reconcile()
        let retained = await b.retainedURL(Self.hash(data))
        #expect(BackendCloudOneCopy.sameBlocks(retained, f.url("b/copy/one.bin")) == false)
        let first = try await b.shareRetained(.init(read: 1, seconds: 600))
        #expect(!first.done && first.changed == 1, "one small step at a time")
        let rest = try await b.shareRetained(Self.all)
        #expect(rest.done && rest.changed == 0, "his own file was a clone from the start")
        #expect(BackendCloudOneCopy.sameBlocks(retained, f.url("b/copy/one.bin")) == true)
        // His next edit leaves the version that still waits to go up as it was.
        try f.write("b/copy/one.bin", data: Self.bytes(120_000, 7))
        #expect(try Data(contentsOf: retained) == data)
        _ = try await b.reconcile()
        let up = try await F.local(b).operations
        #expect(Set(up.map(\.source.recordId)) == ["file/notes/mine.bin", "file/notes/small.txt", "file/notes/one.bin"])
        #expect(try await b.shareRetained(Self.all).done)
    }

    /// Kept versions: the same names, the same dates, the same bytes, for the same 30 days.
    @Test func keptVersionsShareAndKeepTheirThirtyDays() throws {
        let f = try F(); defer { f.close() }
        let keeper = BackendCloudVersionKeeper(root: f.url("versions")), day: Int64 = 86_400_000
        let old = Self.bytes(80_000, 8), alone = Self.bytes(70_000, 9), binned = Self.bytes(60_000, 10)
        let until = try keeper.keep(kind: "projectFolders", itemKey: "projectFolders:a", name: "a", place: nil, at: 5, device: "d", content: old, now: 10)
        try keeper.keep(kind: "projectFolders", itemKey: "projectFolders:b", name: "b", place: nil, at: 5, device: "d", content: alone, now: 10)
        try keeper.store(kind: "projectFolders", sha256: Self.hash(binned), content: binned)
        try keeper.database().run("INSERT INTO bin VALUES ('projectFolders:c','projectFolders','c',NULL,'c',10,'d',60000,?,?,1)", [.text(Self.hash(binned)), .int(until)])
        for data in [old, binned] { try f.write("retained/" + Self.hash(data), data: data) }
        let listed = try keeper.versions(itemKey: "projectFolders:a")
        var after = "", changed = 0, steps = 0, done = false
        while !done {
            let one = try keeper.shareContent(kind: "projectFolders", after: after, source: { f.url("retained/" + $0) }, .init(read: 1, seconds: 600))
            after = one.after; changed += one.step.changed; done = one.step.done; steps += 1
        }
        #expect(changed == 2 && steps == 3)
        #expect(try keeper.versions(itemKey: "projectFolders:a") == listed && listed.first?.keptUntil == 10 + 30 * day)
        for data in [old, binned] {
            #expect(BackendCloudOneCopy.sameBlocks(keeper.contentURL(kind: "projectFolders", sha256: Self.hash(data)), f.url("retained/" + Self.hash(data))) == true)
        }
        // The engine's copy goes: every kept version is still whole, until its own day.
        try FileManager.default.removeItem(at: f.url("retained"))
        for data in [old, alone, binned] { #expect(keeper.content(kind: "projectFolders", sha256: Self.hash(data)) == data) }
        #expect(try keeper.sweep(before: until - 1) == 0)
        #expect(keeper.content(kind: "projectFolders", sha256: Self.hash(old)) == old)
        #expect(try keeper.sweep(before: until) == 3)
        #expect(keeper.content(kind: "projectFolders", sha256: Self.hash(old)) == nil)
    }

    /// Instruction files: pieces of placed files leave the database; what this Mac would send is the same to the byte.
    @Test func piecesOfPlacedFilesGoAndTheSameRecordsAreMadeFromTheRetainedCopy() async throws {
        let f = try F(); defer { f.close() }
        let first = Self.bytes(100_000, 11), second = Self.bytes(110_000, 12), hurt = Self.bytes(50_000, 13)
        try f.write("a/notes/big.md", data: first); try f.write("a/notes/hurt.md", data: hurt); try f.write("a/notes/empty.md", "")
        let a = try f.notes("a", device: f.deviceA)
        let into: BackendCloudBrainFilesProjection = .custom({ .write(f.url("b/notes/" + $0.relative), $0.bytes) })
        let b = try f.notes("b", device: f.deviceB, projection: into)
        _ = try await a.reconcile()
        var sent = try await F.local(a)
        _ = try await F.apply(b, sent.operations, device: f.deviceA)
        let old = sent.operations
        try f.write("a/notes/big.md", data: second); _ = try await a.reconcile()
        sent = try await F.local(a, after: sent.cursor)
        _ = try await F.apply(b, sent.operations, device: f.deviceA)
        let before = try await F.snapshot(b).operations.sorted { $0.opId < $1.opId }, full = try await b.storedPartBytes()
        #expect(full > 500_000)
        // A retained copy that is not what its name says: its pieces are the only good ones and stay.
        try hurt.dropLast().write(to: await b.retainedURL(Self.hash(hurt)))
        // Stopped inside a page: nothing of it happened.
        await #expect(throws: Stopped.self) { try await b.releasePlacedParts(Self.all) { throw Stopped() } }
        #expect(try await b.storedPartBytes() == full)
        let step = try await b.releasePlacedParts(Self.all)
        #expect(step.done && step.changed >= 2)
        let left = try await b.storedPartBytes()
        #expect(left > 0 && left < 200_000, "only the damaged one's pieces are left")
        try hurt.write(to: await b.retainedURL(Self.hash(hurt)))
        #expect(try await b.releasePlacedParts(Self.all).changed == 1)
        #expect(try await b.storedPartBytes() == 0)
        #expect(try await F.snapshot(b).operations.sorted { $0.opId < $1.opId } == before)
        // The same records again are known; changed ones under the same id are still refused.
        _ = try await F.apply(b, old, device: f.deviceA)
        await #expect(throws: (any Error).self) { _ = try await b.validateIncoming([try F.tampered(old[0])], files: []) }
        #expect(try await b.releasePlacedParts(Self.all) == .init(done: true), "nothing twice")
    }

    /// The join of 26 Dec: a version is judged by its row and its receipts. Pieces that left the database and copies that
    /// became clones change no answer: not which version he holds, not its records, not the list of older versions.
    @Test func aVersionWithoutItsPiecesIsJudgedAsBefore() async throws {
        let f = try F(); defer { f.close() }
        let first = Self.bytes(100_000, 31), second = Self.bytes(110_000, 32)
        let into: BackendCloudBrainFilesProjection = .custom({ .write(f.url("b/notes/" + $0.relative), $0.bytes) })
        let a = try f.notes("a", device: f.deviceA), b = try f.notes("b", device: f.deviceB, projection: into)
        try FileManager.default.createDirectory(at: f.url("c/copy"), withIntermediateDirectories: true)
        let c = try Self.lean(f, "c", device: UUID().uuidString.lowercased())
        var cursor: String?, sent: [[CloudOperation]] = []
        for data in [first, second] {
            try f.write("a/notes/big.md", data: data); _ = try await a.reconcile()
            let one = try await F.local(a, after: cursor)
            cursor = one.cursor; sent.append(one.operations)
            _ = try await F.apply(b, one.operations, device: f.deviceA)
            _ = try await F.apply(c, one.operations, device: f.deviceA)
        }
        for engine in [b, c] {
            let before = try await engine.judged([first, second])
            #expect(before.count == 3 && before[0].contains("\(sent[0].count)") && !before[2].contains("nil"))
            #expect(try await engine.versionsByFile(sourceId: "notes", after: nil, limit: 9).first?.versions == [sent[1].map(\.opId), sent[0].map(\.opId)])
            let gone = try await engine.releasePlacedParts(Self.all), shared = try await engine.shareRetained(Self.all)
            #expect(gone.changed + shared.changed > 0)
            _ = try await engine.compactState(freeDisk: 100 << 30, smallest: 1)
            #expect(try await engine.judged([first, second]) == before)
        }
        #expect(try await b.storedPartBytes() == 0)
    }

    /// A computer whose clock ran far ahead made v2; v3 was made from it later. v2 is still the newest by time and in use: the
    /// order is not certain, so the file is left out of the list (v3 would count as replaced).
    @Test func aVersionMadeFromTheCurrentOneLeavesTheFileOut() async throws {
        let f = try F(); defer { f.close() }
        let a = try Self.lean(f, "a", device: f.deviceA)
        for n in 1...3 { try f.write("a/copy/plan.md", "version \(n)"); _ = try await a.reconcile(); try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await a.versionsByFile(sourceId: "notes", after: nil, limit: 9).first?.versions?.count == 3)
        try await a.clockAhead(rawHash: Self.hash(Data("version 2".utf8)))
        let page = try await a.versionsByFile(sourceId: "notes", after: nil, limit: 9)
        #expect(page.count == 1 && page[0].versions == nil)
    }

    /// A file that waits for its folder keeps its pieces (they are read when the folder comes).
    @Test func aWaitingFileKeepsItsPieces() async throws {
        let f = try F(); defer { f.close() }
        try f.write("a/notes/wait.md", data: Self.bytes(60_000, 14))
        let a = try f.notes("a", device: f.deviceA), b = try f.notes("b", device: f.deviceB, projection: .custom({ _ in .waiting("no folder") }))
        _ = try await a.reconcile()
        _ = try await F.apply(b, try await F.local(a).operations, device: f.deviceA)
        let full = try await b.storedPartBytes()
        #expect(try await b.releasePlacedParts(Self.all).changed == 0)
        #expect(try await b.storedPartBytes() == full && full > 0)
        let c = try f.notes("b", device: f.deviceB, projection: .custom({ .write(f.url("b/notes/" + $0.relative), $0.bytes) }))
        #expect(try await c.reproject(all: true) == 1)
        #expect(try f.read("b/notes/wait.md") == Self.bytes(60_000, 14))
        #expect(try await c.releasePlacedParts(Self.all).changed == 1)
    }

    @Test func theDatabaseIsRewrittenOnlyWithRoomAndKeepsWhatTheDailySweepRemembers() async throws {
        let f = try F(); defer { f.close() }
        let a = try f.notes("a", device: f.deviceA), b = try Self.lean(f, "b", device: f.deviceB)
        try FileManager.default.createDirectory(at: f.url("b/copy"), withIntermediateDirectories: true)
        for n in 0..<6 { try f.write("a/notes/\(n).bin", data: Self.bytes(150_000, UInt8(20 + n))) }
        _ = try await a.reconcile()
        _ = try await F.apply(b, try await F.local(a).operations, device: f.deviceA)
        _ = try await b.sweepRetained()
        let swept = try await b.sweptRow()
        let space = try await b.spaceNow()
        #expect(space.free > 500_000 && swept == "6")
        #expect(try await b.compactState(freeDisk: 5 << 30, smallest: 100_000) == 0)
        #expect(try await b.compactState(freeDisk: nil, smallest: 100_000) == 0)
        #expect(try await b.compactState(freeDisk: 100 << 30) == 0, "too little to be worth it")
        #expect(try await b.spaceNow().file == space.file)
        #expect(try await b.compactState(freeDisk: 100 << 30, smallest: 100_000) > 500_000)
        #expect(try await b.spaceNow().free == 0)
        #expect(try await b.sweptRow() == swept)
        #expect(try await b.readiness().verified)
        for n in 0..<6 { #expect(try f.read("b/copy/\(n).bin") == Self.bytes(150_000, UInt8(20 + n))) }
    }

    @Test func aLowDiskCleansFirstAndCopiesLaterButNeverForLong() {
        typealias R = BackendCloudGiveBackRule
        let hour: Int64 = 3_600_000
        #expect(R.isLow(19_999_999_999) && !R.isLow(20_000_000_000) && !R.isLow(nil))
        #expect(R.isDue(last: nil, at: 5, low: false) && R.isDue(last: 9, at: 5, low: false), "a clock that went back")
        #expect(!R.isDue(last: 0, at: 23 * hour, low: false) && R.isDue(last: 0, at: 24 * hour, low: false))
        #expect(!R.isDue(last: 0, at: hour - 1, low: true) && R.isDue(last: 0, at: hour, low: true))
        #expect(R.looksWait(low: true, finished: false, hurried: false, since: 0, at: 60_000))
        #expect(!R.looksWait(low: false, finished: false, hurried: false, since: 0, at: 60_000))
        #expect(!R.looksWait(low: true, finished: true, hurried: false, since: 0, at: 60_000))
        #expect(!R.looksWait(low: true, finished: false, hurried: true, since: 0, at: 60_000), "Sync now")
        #expect(!R.looksWait(low: true, finished: false, hurried: false, since: 0, at: 30 * 60_000))
    }
}
