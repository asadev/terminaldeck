import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec 2026, memory at rest: a large private piece lies sealed once, in a small file of its own, and the delete rule's
/// holding keeps its name. Fixtures only: made-up text, scratch folders.
@Suite("fin31: private pieces are not kept in memory")
@MainActor
struct Fin31SealedPiecesTests {
    private typealias State = BackendProjectSecretFilesDeleteState
    private nonisolated static let source = "instruction-secrets"
    private static let steps = ["reading the pieces back", "writing the new form beside the old file", "reading the new form back",
                                "keeping the old file", "putting the new form in its place"]

    private struct Work {
        let disk: AppCloud2PortableHomesTests.Disk
        let files: BackendCloudLooseKeyFiles
        let owner: BackendProjectSecretFilesSavedDeleteOwner
        let list: S67List
        var keys: CloudSecretsStoreKeys { disk.keys(61) }
        var bin: URL { disk.url("A/marks/sealed-bin") }
        var holding: URL { bin.appendingPathComponent(keys.shared(Data(("delete-rule\n" + Fin31SealedPiecesTests.source).utf8)) + ".sealed") }
        var old: URL { URL(fileURLWithPath: holding.path + State.oldFormSuffix) }
        var pieces: URL { files.keptParts.root.appendingPathComponent(keys.shared(Data("loose-file-account".utf8))) }
        func path(_ name: String) -> URL { disk.url("A/home/.claude/plans/" + name) }
        func write(_ name: String, _ text: String) throws { try disk.write("A/home/.claude/plans/" + name, Data(text.utf8)) }
        func close() { try? FileManager.default.removeItem(at: disk.root) }
    }
    private static func text(_ word: String) -> String { (0..<4_000).map { word + " line \($0)\n" }.joined() }   // several pieces
    /// Three large files and a small one, and the owner around them as the app puts them together.
    private func work() async throws -> Work {
        let disk = try AppCloud2PortableHomesTests.Disk()
        for place in disk.places("A") { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
        let list = S67List(), now: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state"), paths: { try disk.paths("A") }, roots: { [] },
            sourceId: Self.source, inventoryRow: "I09", domain: .app, explicitFiles: { list.files }, requireWriter: {})
        let owner = files.deleteRuleStore(stateRoot: disk.url("A/marks"), gate: { true }, serviceClock: { now() })
        let made = Work(disk: disk, files: files, owner: owner, list: list)
        for name in ["one", "two", "three"] { try made.write(name + ".md", Self.text(name)); list.add(made.path(name + ".md").path) }
        try made.write("small.md", "a few words"); list.add(made.path("small.md").path)
        await files.use(keys: made.keys)
        return made
    }
    private func keeper(_ w: Work, at root: URL? = nil, light: Bool = true) -> State {
        let made = State(root: root ?? w.bin, source: Self.source, parts: light ? w.files.keptParts : nil)
        made.use(w.keys)
        return made
    }
    private func actor() -> CloudDeleteActor {
        .init(by: .person, mac: UUID().uuidString.lowercased(), macName: "Fixture computer", at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    }
    private func item(_ record: CloudSecretRecord) -> CloudDeleteItem { .init(id: record.recordId, kind: "saved-passwords", name: "fixture", place: Self.source) }
    private func parent(_ record: CloudSecretRecord) -> String { record.payload.raw["parent"].string ?? record.recordId }
    /// The holding as 0.23.8 leaves it: every record whole, one file with its pieces in the Bin and marked, one item only marked.
    @discardableResult private func oldHolding(_ w: Work) async throws -> [CloudSecretRecord] {
        let records = try await w.files.capture().map { try $0.whole() }
        let state = keeper(w, light: false), who = actor()
        try state.batched { for record in records { try state.remember(record) } }
        let named = { (name: String) in try #require(records.first { $0.payload.raw["path"]["segments"].elements?.last?.string == name }).recordId }
        let binned = try named("two.md"), marked = try named("small.md")
        for record in records where parent(record) == binned {
            try state.finish(state.prepare(record, item: item(record), scope: .everywhere, actor: who, binnedAt: who.at))
        }
        try state.mark(marked, .notOnThisMac, at: 5)
        return records
    }
    /// Everything a keeper holds, written out: the two forms must give the very same.
    private func view(_ state: State) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for id in state.knownIds() {
            let record = try #require(state.newest(id))
            result["newest " + id] = try CloudSecretsCanonical.encode(record)
            result["version " + id] = Data(try state.version(record).utf8)
            if let removal = state.removal(id) { result["removal " + id] = try CloudSecretsCanonical.encode(removal) }
            if let mark = try state.mark(id) { result["mark " + id] = Data("\(mark.mark.rawValue) \(mark.at)".utf8) }
        }
        for row in try state.entries(now: nil) { result["bin " + row.actor.group + row.item.id] = try CloudSecretsCanonical.encode(row.record) + Data("\(row.until)".utf8) }
        result["travels"] = Data(try state.pending().map(\.recordId).sorted().joined(separator: "\n").utf8)
        return result
    }
    private func size(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
    private func names(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
    /// The holding on disk, opened as this version opens it.
    private func onDisk(_ w: Work, _ file: URL? = nil, plain: Bool = false) throws -> State.Held {
        let decoder = JSONDecoder()
        if !plain { decoder.userInfo[CloudSecretRecord.textsKey] = w.files.keptParts.texts(w.keys) }
        return try decoder.decode(State.Held.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file ?? w.holding)), using: w.keys.local))
    }

    // MARK: At rest, and one change

    @Test func noLargePieceIsKeptTwiceAndAChangeWritesOnlyItsOwnFilesPieces() async throws {
        let w = try await work(); defer { w.close() }
        await w.owner.use(keys: w.keys)
        let first = try await w.owner.capture()
        let large = first.filter { $0.kept != nil }
        #expect(large.count > 10)
        #expect(large.allSatisfy { $0.payload.raw["data"].string == nil })           // no bytes in memory
        for record in large { #expect(await w.owner.lastExchanged(record.recordId)?.kept != nil) }
        let content = try first.map { try CloudSecretsCanonical.encode($0).count }.reduce(0, +)
        #expect(size(w.holding) > 0 && size(w.holding) < content / 4)
        #expect(!FileManager.default.fileExists(atPath: w.old.path))                 // a new holding has no old form
        func stamps() throws -> [String: UInt64] {
            try Dictionary(uniqueKeysWithValues: names(w.pieces).filter { $0.contains("-") && $0.last?.isNumber == true }.map { name in
                var info = stat()
                guard lstat(w.pieces.appendingPathComponent(name).path, &info) == 0 else { throw CloudFailure.unavailable }
                return (name, UInt64(info.st_ino))
            })
        }
        let before = try stamps()
        try w.write("one.md", Self.text("another"))
        let second = try await w.owner.capture(), after = try stamps()
        #expect(before.allSatisfy { after[$0.key] == $0.value })                     // no other piece was written again
        let changed = second.filter { record in !first.contains(record) && record.payload.raw["n"].number != nil }
        #expect(!changed.isEmpty && after.count - before.count == changed.count)
        #expect(Set(changed.map(parent)).count == 1)
        #expect(size(w.holding) < content / 4)
        // Opened again: the same records, still without their bytes.
        await w.owner.use(keys: nil)
        let again = keeper(w)
        for record in second { #expect(again.newest(record.recordId) == record && (record.kept == nil) == (again.newest(record.recordId)?.kept == nil)) }
    }
    @Test func nothingReadableIsWritten() async throws {
        let w = try await work(); defer { w.close() }
        try await oldHolding(w)
        let state = keeper(w)
        let word = Data("three line 7".utf8), coded = Data(Data(Self.text("three").utf8).base64EncodedString().prefix(64).utf8)
        #expect(state.notice == nil)
        for folder in [w.bin, w.pieces] {
            for name in try names(folder) {
                let bytes = try Data(contentsOf: folder.appendingPathComponent(name))
                #expect(bytes.range(of: word) == nil && bytes.range(of: coded) == nil)
            }
        }
    }

    // MARK: What travels

    @Test func aLightRecordTravelsAsTheVerySameBytesOrNotAtAll() async throws {
        let w = try await work(); defer { w.close() }
        let light = try #require(try await w.files.capture().first { $0.kept != nil }), whole = try light.whole()
        #expect(whole.kept == nil && whole.payload.raw["data"].string != nil)
        #expect(light == whole && whole == light)
        #expect(try CloudSecretsCanonical.encode(light) == CloudSecretsCanonical.encode(whole))
        #expect(try CloudWire.canonical(light) == CloudWire.canonical(whole))
        // Another text, or another field: not the same record.
        let other = CloudSecretRecord(sourceId: whole.sourceId, recordId: whole.recordId, domain: whole.domain, payload: .init(whole.payload.raw.setting("data", .string("AAAA"))))
        let moved = CloudSecretRecord(sourceId: whole.sourceId, recordId: whole.recordId, domain: whole.domain, payload: .init(whole.payload.raw.setting("n", .number(99))))
        #expect(light != other && light != moved)
        // The field of the light form means nothing in what arrives.
        let raw = try NativeRPCValue.parseJSON(CloudSecretsCanonical.encode(whole)).setting("kept", .array([.string("x"), .string("y")]))
        #expect(try CloudWire.decode(CloudSecretRecord.self, from: raw.encodedJSON()).kept == nil)
        // Its piece gone or changed: it is refused, never sent with a hole.
        let piece = w.pieces.appendingPathComponent(try #require(light.kept).slot), bytes = try Data(contentsOf: piece)
        try FileManager.default.removeItem(at: piece)
        #expect(throws: (any Error).self) { try CloudSecretsCanonical.encode(light) }
        try AES.GCM.seal(Data("another".utf8), using: w.keys.local).combined!.write(to: piece)
        #expect(throws: (any Error).self) { try CloudSecretsCanonical.encode(light) }
        try bytes.write(to: piece)
        #expect(try CloudSecretsCanonical.encode(light) == CloudSecretsCanonical.encode(whole))
    }
    @Test func aPieceThatWentAwayIsMadeAgainFromItsFileAndNeverHoldsAChangeBack() async throws {
        let w = try await work(); defer { w.close() }
        await w.owner.use(keys: w.keys)
        let first = try await w.owner.capture()
        let lost = try #require(first.first { $0.kept != nil }), piece = w.pieces.appendingPathComponent(try #require(lost.kept).slot)
        try FileManager.default.removeItem(at: piece)
        let second = try await w.owner.capture()
        #expect(second.count == first.count && FileManager.default.fileExists(atPath: piece.path))
        #expect(try second.first { $0.recordId == lost.recordId }?.whole().payload.raw["data"].string != nil)
        // The piece of the replaced value is gone when the new value comes.
        await w.owner.use(keys: nil)
        let state = keeper(w)
        try FileManager.default.removeItem(at: piece)
        let newer = try CloudSecretRecord(sourceId: lost.sourceId, recordId: lost.recordId, domain: lost.domain,
            payload: .init(#require(second.first { $0.recordId == lost.recordId }).payload.raw.setting("data", .string("bmV3"))))
        try state.remember(newer)
        #expect(state.newest(lost.recordId) == newer)
    }

    // MARK: The move from the old form

    @Test func theMoveKeepsEverythingAndTheOldFileUntouched() async throws {
        let w = try await work(); defer { w.close() }
        try await oldHolding(w)
        let before = try Data(contentsOf: w.holding), old = try view(keeper(w, light: false))
        #expect(try onDisk(w).lightForm == nil)
        #expect(old.keys.contains { $0.hasPrefix("bin ") } && old.keys.contains { $0.hasPrefix("mark ") })
        let state = keeper(w)
        #expect(try view(state) == old)
        #expect(state.notice == nil)
        #expect(try Data(contentsOf: w.old) == before)                               // the way back, byte for byte
        #expect(try onDisk(w).lightForm != nil)
        #expect(size(w.holding) < before.count)
        #expect(try onDisk(w).newest.values.contains { $0.kept != nil })
        #expect(try names(w.bin).allSatisfy { !$0.hasSuffix(".new-form") && !$0.hasSuffix(".naming") })
        // The next start moves nothing.
        let after = try Data(contentsOf: w.holding)
        #expect(try view(keeper(w)) == old)
        #expect(try Data(contentsOf: w.holding) == after)
    }
    @Test func aFailureAtAnyStepLeavesTheOldFormInUse() async throws {
        for failing in Self.steps {
            let w = try await work(); defer { w.close() }
            try await oldHolding(w)
            let before = try Data(contentsOf: w.holding), old = try view(keeper(w, light: false)), said = Lines()
            let state = State.$moveStep.withValue({ step in said.add(step); if step == failing { throw CloudFailure.unavailable } }) { keeper(w) }
            #expect(said.all.last == failing)
            #expect(try view(state) == old)
            #expect(try Data(contentsOf: w.holding) == before)
            #expect(!FileManager.default.fileExists(atPath: w.old.path))
            #expect(try !names(w.bin).contains { $0.hasSuffix(".new-form") })
            // It goes on in the old form (a new mark is written whole), and the next start moves it.
            try state.mark("made-up", .notOnThisMac, at: 9)
            #expect(try onDisk(w).lightForm == nil)
            #expect(try onDisk(w, plain: true).newest.values.allSatisfy { $0.payload.raw["n"].number == nil || $0.payload.raw["data"].string != nil })
            let next = keeper(w)
            #expect(try onDisk(w).lightForm != nil)
            #expect(try view(next) == old && next.mark("made-up") != nil)
        }
        #expect(Self.steps.count == 5)
    }
    @Test func aStopInTheMiddleIsSafeAtEveryStep() async throws {
        let w = try await work(); defer { w.close() }
        try await oldHolding(w)
        let old = try view(keeper(w, light: false)), bin = w.bin, root = w.disk.root, said = Lines()
        // The folder as it lies on the disk at the moment each step begins, and after the last one.
        func copy(_ name: String) -> URL { root.appendingPathComponent("stopped-" + name.replacingOccurrences(of: " ", with: "-")) }
        State.$moveStep.withValue({ step in
            said.add(step)
            try FileManager.default.copyItem(at: bin, to: root.appendingPathComponent("stopped-" + step.replacingOccurrences(of: " ", with: "-")))
        }) { _ = keeper(w) }
        #expect(said.all == Self.steps)
        try FileManager.default.copyItem(at: bin, to: copy("after"))
        for step in Self.steps + ["after"] {
            let folder = copy(step), file = folder.appendingPathComponent(w.holding.lastPathComponent)
            #expect(FileManager.default.fileExists(atPath: file.path))               // never a moment without a holding
            // 0.23.8 opened on it: everything is there. Then this version.
            if step != "after" { #expect(try view(keeper(w, at: folder, light: false)) == old) }
            #expect(try view(keeper(w, at: folder)) == old)
            #expect(try onDisk(w, file).lightForm != nil)
        }
    }

    // MARK: The Bin

    @Test func theBinHoldsItsOwnBytes() async throws {
        let w = try await work(); defer { w.close() }
        await w.owner.use(keys: w.keys)
        let first = try await w.owner.capture(), bytes = try Data(contentsOf: w.path("three.md"))
        let named = try #require(first.first { $0.payload.raw["path"]["segments"].elements?.last?.string == "three.md" })
        let wanted = try #require(try await w.owner.items().first { $0.id == named.recordId })
        let group = try await w.owner.deleteItems([wanted], scope: .everywhere, by: .init(by: .person, mac: UUID().uuidString.lowercased(),
            macName: "Fixture computer", at: Int64(Date().timeIntervalSince1970 * 1000), group: UUID().uuidString.lowercased()))
        #expect(!FileManager.default.fileExists(atPath: w.path("three.md").path))
        let held = try onDisk(w, plain: true)                                        // as 0.23.8 reads it
        let parts = first.filter { parent($0) == wanted.id }
        #expect(held.bin.count == parts.count && held.removals.count == parts.count)
        for part in parts { #expect(held.bin.values.contains { $0.record == part && $0.record.kept == nil }) }
        for removal in try await w.owner.captureRemovals() { try await w.owner.validateRemoval(removal); #expect(removal.removed?.kept == nil) }
        // Restarted, then put back.
        await w.owner.use(keys: nil); await w.owner.use(keys: w.keys)
        #expect(try await w.owner.binGroups().map(\.id) == [group.id])
        #expect(try await w.owner.putBackGroup(group.id).map(\.id) == [wanted.id])
        #expect(try Data(contentsOf: w.path("three.md")) == bytes)
        #expect(try await w.owner.binGroups().isEmpty)
    }
    @Test func whatIsGoneFromTheBinForGoodIsNotInTheOldFileEither() async throws {
        let w = try await work(); defer { w.close() }
        try await oldHolding(w)
        let state = keeper(w)
        #expect(FileManager.default.fileExists(atPath: w.old.path))
        try state.forgetBin([])                                                      // nothing went: the way back stays
        #expect(FileManager.default.fileExists(atPath: w.old.path))
        try state.forgetBin(state.entries(now: nil).map(\.item))
        #expect(!FileManager.default.fileExists(atPath: w.old.path))
        #expect(try keeper(w).entries(now: nil).isEmpty)
    }

    // MARK: Going back, and the end of the old file

    @Test func the0238AppReadsTheNewFormAndNothingIsLostWhenThisOneComesBack() async throws {
        let w = try await work(); defer { w.close() }
        let records = try await oldHolding(w), old = try view(keeper(w, light: false))
        _ = keeper(w)
        // What it understands of the file: every mark, Bin row, removal and file record; a large piece only without its bytes.
        let read = try onDisk(w, plain: true)
        #expect(read.skipped == 0 && read.newest.count == records.count)
        #expect(read.bin.count > 1 && read.bin.values.allSatisfy { row in records.contains(row.record) && row.record.kept == nil })
        #expect(read.newest.values.filter { $0.payload.raw["n"].number == nil }.allSatisfy { records.contains($0) })
        // It writes the file again (a new mark), without the names of the pieces; this version finds each piece again.
        var written = read
        written.lightForm = nil                                                      // it does not know this field either
        written.localMarks?["made-up"] = .init(place: "made-up", mark: .notOnThisMac, at: 9)
        try AES.GCM.seal(JSONEncoder().encode(written), using: w.keys.local).combined!.write(to: w.holding)
        #expect(try onDisk(w).newest.values.allSatisfy { $0.kept == nil })
        let back = keeper(w)
        #expect(try back.mark("made-up") != nil)
        #expect(try view(back) == old)
        #expect(try onDisk(w).newest.values.contains { $0.kept != nil })
    }
    @Test func theOldFormIsWrittenAgainWholeWhenTheFolderAsksForIt() async throws {
        let w = try await work(); defer { w.close() }
        try await oldHolding(w)
        let old = try view(keeper(w, light: false))
        let state = keeper(w)
        try state.mark("made-up", .notOnThisMac, at: 9)
        try Data().write(to: w.bin.appendingPathComponent(State.wholeFormFile))
        let whole = keeper(w)
        #expect(try onDisk(w).lightForm == nil && !FileManager.default.fileExists(atPath: w.old.path))
        #expect(try view(whole) == old)
        let earlier = keeper(w, light: false)                                        // 0.23.8, with everything of today
        #expect(try view(earlier) == old && earlier.mark("made-up") != nil)
        try whole.mark("another", .notOnThisMac, at: 9)
        #expect(try onDisk(w).lightForm == nil)                                      // and it stays so
    }
    @Test func theOldFileGoesAfterAWeekAndALaterBuildOrThirtyDays() async throws {
        let day: Int64 = 86_400_000
        for (later, days, gone) in [(false, Int64(8), false), (true, 6, false), (true, 8, true), (false, 31, true)] {
            let w = try await work(); defer { w.close() }
            try await oldHolding(w)
            _ = keeper(w)
            #expect(FileManager.default.fileExists(atPath: w.old.path))
            let next = State(root: w.bin, source: Self.source, parts: w.files.keptParts), at = Int64(Date().timeIntervalSince1970 * 1000) + days * day
            if later { next.build = "a later build" }
            next.wall = { at }
            next.use(w.keys)
            #expect(FileManager.default.fileExists(atPath: w.old.path) == !gone)
        }
    }
    /// The other kinds have no pieces: their holding is written and read as before.
    @Test func aHoldingWithoutPiecesStaysInItsForm() async throws {
        let w = try await work(); defer { w.close() }
        let state = State(root: w.bin, source: "api")
        state.use(w.keys)
        try state.remember(.init(sourceId: "api", recordId: "one", domain: "apiKey", payload: .init(.object([.init("data", .string(Self.text("made-up")))]))))
        let file = w.bin.appendingPathComponent(w.keys.shared(Data("delete-rule\napi".utf8)) + ".sealed")
        let held = try onDisk(w, file)
        #expect(held.lightForm == nil && held.newest["one"]?.kept == nil && held.newest["one"]?.payload.raw["data"].string == Self.text("made-up"))
    }
}

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    var all: [String] { lock.withLock { lines } }
    func add(_ line: String) { lock.withLock { lines.append(line) } }
}
