import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 26 Dec 2026: random orders of events, played on two or three computers that are connected all along; then a new Mac
/// joins. The one rule: once everything has arrived, the new Mac holds the same files with the same bytes as they do.
/// What a person removed by hand on one computer is that computer's own exception. Every story comes from its number:
/// TD_PLAY_FIRST=<number> TD_PLAY_COUNT=1 plays one again; TD_PLAY_COUNT=5000 plays many.
@Suite("Project folders: random orders, a new Mac holds what the others hold")
struct ProjectFolderPlayTests {
    @Test func aNewMacHoldsWhatTheConnectedComputersHold() async throws {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["TD_PLAY_FIRST"].flatMap(UInt64.init) ?? 1, count = environment["TD_PLAY_COUNT"].flatMap(Int.init) ?? 60
        let atOnce = environment["TD_PLAY_AT_ONCE"].flatMap(Int.init) ?? 4, shown = environment["TD_PLAY_SHOW"].flatMap(Int.init) ?? 6
        let began = Date()
        var results: [PlayResult] = []
        await withTaskGroup(of: PlayResult.self) { group in
            var next = 0
            while next < min(atOnce, count) { let n = first + UInt64(next); group.addTask { await PlayStory.play(n) }; next += 1 }
            while let result = await group.next() {
                results.append(result)
                if next < count { let n = first + UInt64(next); group.addTask { await PlayStory.play(n) }; next += 1 }
            }
        }
        results.sort { $0.number < $1.number }
        var kinds: [String: [UInt64]] = [:], totals: [String: Int] = [:]
        for result in results {
            for problem in result.problems { kinds[problem.kind, default: []].append(result.number) }
            totals.merge(result.totals, uniquingKeysWith: +)
        }
        print("PLAY: \(results.count) stories from \(first), \(Int(Date().timeIntervalSince(began))) s; " + totals.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        for (kind, numbers) in kinds.sorted(by: { $0.key < $1.key }) {
            print("PLAY FOUND \(kind): \(numbers.count) files, stories \(Array(Set(numbers)).sorted().prefix(12))")
        }
        // The shortest stories of each kind, step by step.
        for (kind, numbers) in kinds.sorted(by: { $0.key < $1.key }) {
            let told = Set(numbers).compactMap { number in results.first { $0.number == number } }.sorted { ($0.told.count, $0.number) < ($1.told.count, $1.number) }
            for result in told.prefix(shown) {
                print("PLAY STORY \(result.number) (\(kind))\n" + result.told.joined(separator: "\n") + "\n" + result.problems.map { "  >> \($0.kind) \($0.text)" }.joined(separator: "\n"))
            }
        }
        #expect(kinds.isEmpty, "\(kinds.mapValues(\.count)) in \(results.count) stories; TD_PLAY_FIRST=<number> TD_PLAY_COUNT=1 plays one again")
    }
}

struct PlayResult: Sendable {
    struct Problem: Sendable { let kind: String, text: String }
    let number: UInt64
    var problems: [Problem] = []
    var totals: [String: Int] = [:]
    var told: [String] = []
}

/// SplitMix64: the same number always gives the same story.
private struct PlayDice {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
    mutating func one<T>(_ items: [T]) -> T? { items.isEmpty ? nil : items[below(items.count)] }
    mutating func device() -> String {
        let a = next(), b = next()
        let hex = String(format: "%016llx%016llx", a, b), at = Array(hex)
        func part(_ r: Range<Int>) -> String { String(at[r]) }
        return part(0..<8) + "-" + part(8..<12) + "-4" + part(13..<16) + "-8" + part(17..<20) + "-" + part(20..<32)
    }
}

/// The packs of the backlog the new Mac still waits for, as the sync engine keeps them (`backlogWaits`).
private final class PlayBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: Set<Int> = []
    func set(_ next: Set<Int>) { lock.withLock { waiting = next } }
    func done(_ sequence: Int) { lock.withLock { _ = waiting.remove(sequence) } }
    func waits(_ asked: CloudSequence?) -> Bool? {
        lock.withLock {
            guard let asked else { return !waiting.isEmpty }
            guard let n = Int(asked.rawValue), waiting.contains(n) else { return nil }
            return waiting.contains { $0 > n }
        }
    }
}

private final class PlayStory {
    struct Pack { let sequence: Int, device: String, operations: [CloudOperation] }
    struct Version { let path: String, version: String, parents: [String], at: Int64, hash: String, archive: Bool, device: String, sequence: Int }
    final class Computer {
        let name: String, device: String, folder: URL, owner: BackendCloudFolder
        var cursor: String?, heard = 0, waiting: [[CloudOperation]] = []
        var laidAside: [String: (Data, Int64)] = [:]
        init(name: String, device: String, folder: URL, owner: BackendCloudFolder) { self.name = name; self.device = device; self.folder = folder; self.owner = owner }
    }

    let number: UInt64, base: URL, clock = CloudFolderClock(), key = CloudProjectFoldersRules.key(projectId: "project-play")
    let names: [String]
    var dice: PlayDice, result: PlayResult, computers: [Computer] = [], packs: [Pack] = [], lists: [(through: Int, heads: [String: String])] = []
    var contents: [String: [Data]] = [:], times: [Int64] = [], words = 0
    let start: Int64

    init(_ number: UInt64) {
        self.number = number
        dice = PlayDice(state: number &* 0x1_0000_0001)
        // Few files: more events meet at the same one.
        names = Array(["a.md", "b.md", "c.md"].prefix(1 + dice.below(3)))
        result = PlayResult(number: number)
        let root = ProcessInfo.processInfo.environment["TD_PLAY_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".play-fixtures", isDirectory: true)
        // The folder exists before its links are resolved: macOS writes /private/tmp as /tmp only for a folder that is there,
        // and the first stories of a fresh checkout otherwise had another spelling of their paths than all the others.
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        base = root.resolvingSymlinksInPath().appendingPathComponent("p-\(number)-" + UUID().uuidString.lowercased(), isDirectory: true)
        start = clock.ms
    }

    static func play(_ number: UInt64) async -> PlayResult {
        let story = PlayStory(number)
        defer { try? FileManager.default.removeItem(at: story.base) }
        do { try await story.run() }
        catch { story.problem("stopped", "the story itself: \(error)") }
        return story.result
    }

    func tell(_ line: String) { result.told.append("  \(clock.ms - start)ms " + line) }
    func problem(_ kind: String, _ text: String) { result.problems.append(.init(kind: kind, text: text)) }
    func count(_ what: String) { result.totals[what, default: 0] += 1 }
    func path(_ name: String) -> String { key + "/notes/" + name }
    func url(_ c: Computer, _ name: String) -> URL { c.folder.appendingPathComponent("notes/" + name) }
    func bytes(_ c: Computer, _ name: String) -> Data? { try? Data(contentsOf: url(c, name)) }
    func short(_ id: String) -> String { String(id.prefix(4)) }
    func word(_ data: Data?) -> String { data.map { "'" + String(decoding: $0, as: UTF8.self) + "'" } ?? "none" }

    func owner(_ name: String, device: String, folder: URL) throws -> BackendCloudFolder {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clock = self.clock
        return try BackendCloudFolder(deviceId: device, folder: base.appendingPathComponent(name + "/data/root"),
            stateRoot: base.appendingPathComponent(name + "/data/project-folders"), kind: .projectFolders,
            roots: CloudFolderRoots(many: [key: folder]), everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
    }
    func settle(_ owner: BackendCloudFolder) async throws { try await owner.look(); clock.advance(4_000); try await owner.look() }

    // MARK: The connected computers

    func run() async throws {
        for name in ["A", "C", "D"].prefix(2 + dice.below(2)) {
            let device = dice.device(), folder = base.appendingPathComponent(name + "/home/Work", isDirectory: true)
            let made = try owner(name, device: device, folder: folder)
            await made.setDeleteRuleGate { true }
            await made.setDeleteRuleAnnounced { _ in true }
            try await made.markCloudRead()
            computers.append(.init(name: name, device: device, folder: folder, owner: made))
        }
        tell("computers " + computers.map { "\($0.name)=\(short($0.device))" }.joined(separator: " "))
        for _ in 0..<(5 + dice.below(16)) { try await step() }
        // Everything is sent and heard, whatever it takes.
        for round in 0..<12 {
            clock.advance(round % 2 == 0 ? 120_000 : 7_200_000)
            let before = packs.count
            for c in computers { try await settle(c.owner); try await send(c) }
            for c in computers { try await hear(c, all: true) }
            if packs.count == before, round > 1 { break }
            if round == 11 { problem("restless", "the connected computers never came to rest") }
        }
        if dice.chance(50) { try await publish(computers[dice.below(computers.count)]) }
        try await join()
    }

    func step() async throws {
        let c = computers[dice.below(computers.count)], name = names[dice.below(names.count)], roll = dice.below(100)
        switch roll {
        case 0..<24: try write(c, name, new: true)
        case 24..<33: try write(c, name, new: false)
        case 33..<39: putBackAside(c, name, oldDate: true)
        case 39..<42: putBackAside(c, name, oldDate: false)
        case 42..<46: rename(c, name)
        case 46..<58: await delete(c, name, .everywhere)
        case 58..<62: await delete(c, name, .cloud)
        case 62..<66: layAside(c, name, "by hand")
        case 66..<71:
            let back = (try? await c.owner.putBack(path: path(name))) ?? false
            if back { tell("\(c.name) Bring back \(name) from the Bin") }
        case 71..<74:
            if let item = try await c.owner.notHere().first(where: { $0.item.id == path(name) }) {
                let to: CloudBringBackDestination = item.mark == .notOnThisMac ? .thisMac : .cloud
                let done = (try? await c.owner.bringBack([item.item], to: to)) != nil
                tell("\(c.name) Bring back \(name) to \(to.rawValue)\(done ? "" : " (refused)")")
            }
        case 74..<86: try await hear(c, all: dice.chance(70)); return
        case 86..<92: try await send(c); return
        case 92..<97: try await publish(c); return
        default: clock.advance(dice.chance(50) ? 7_200_000 : 86_400_000); tell("time passes"); return
        }
        clock.advance([0, 1, 5_000, 120_000, 120_000][dice.below(5)])
        guard dice.chance(88) else { return }
        try await settle(c.owner)
        if dice.chance(60) { try await send(c) }
        // Connected: most of the time everyone hears at once.
        if dice.chance(45) { for other in computers where other !== c { try await hear(other, all: true) } }
    }

    func fileTime() -> Int64 {
        switch dice.below(10) {
        case 0..<6: return clock.ms
        case 6: return start - 86_400_000
        case 7: return start
        default: return times.isEmpty ? clock.ms : min(clock.ms, times[dice.below(times.count)])
        }
    }
    func put(_ c: Computer, _ name: String, _ data: Data, _ at: Int64, _ what: String) throws {
        let to = url(c, name)
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: to)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)], ofItemAtPath: to.path)
        tell("\(c.name) \(what) \(name) \(word(data)) file time \(at - start)")
    }
    func write(_ c: Computer, _ name: String, new: Bool) throws {
        let here = bytes(c, name)
        if new {
            words += 1
            let data = Data("w\(words)".utf8)
            contents[name, default: []].append(data)
            try put(c, name, data, fileTime(), here == nil ? "makes" : "edits")
        } else if let here, let before = dice.one((contents[name] ?? []).filter({ $0 != here })) {
            try put(c, name, before, fileTime(), "undoes to")
        }
    }
    func modified(_ c: Computer, _ name: String) -> Int64 {
        let at = (try? FileManager.default.attributesOfItem(atPath: url(c, name).path)[.modificationDate]) as? Date
        return at.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? clock.ms
    }
    func layAside(_ c: Computer, _ name: String, _ how: String) {
        guard let here = bytes(c, name) else { return }
        c.laidAside[name] = (here, modified(c, name))
        try? FileManager.default.removeItem(at: url(c, name))
        tell("\(c.name) removes \(name) \(how)")
    }
    func putBackAside(_ c: Computer, _ name: String, oldDate: Bool) {
        guard bytes(c, name) == nil else { return }
        guard let (data, at) = c.laidAside[name] ?? contents[name]?.last.map({ ($0, start) }) else { return }
        try? put(c, name, data, oldDate ? at : clock.ms, "puts back")
    }
    func rename(_ c: Computer, _ name: String) {
        let from = bytes(c, name) == nil ? "away-" + name : name, to = from == name ? "away-" + name : name
        guard bytes(c, from) != nil, bytes(c, to) == nil else { return }
        try? FileManager.default.moveItem(at: url(c, from), to: url(c, to))
        tell("\(c.name) renames \(from) to \(to)")
    }
    func delete(_ c: Computer, _ name: String, _ scope: CloudDeleteScope) async {
        if let here = bytes(c, name) { c.laidAside[name] = (here, modified(c, name)) }
        do {
            _ = try await c.owner.deleteItems([.init(id: path(name), kind: CloudFileKind.projectFolders.keeperKind, name: name, place: nil)],
                scope: scope, by: .init(by: .person, mac: c.device, macName: c.name, at: clock.ms, group: UUID().uuidString.lowercased()))
            tell("\(c.name) deletes \(name) \(scope.rawValue)")
        } catch { return }
    }

    // MARK: The service

    func collect(_ c: Computer) async throws {
        let engine = try await c.owner.core()
        var operations: [CloudOperation] = []
        while let change = try await engine.localChange(after: c.cursor) { operations.append(change.operation); c.cursor = change.cursor }
        guard !operations.isEmpty else { return }
        for operation in operations { times.append(operation.createdAt) }
        // One pack, or one for each change: both happen.
        if dice.chance(50) { c.waiting.append(try await c.owner.travelOperations(operations)) }
        else { for operation in operations { c.waiting.append(try await c.owner.travelOperations([operation])) } }
    }
    func send(_ c: Computer) async throws {
        try await collect(c)
        for operations in c.waiting where !operations.isEmpty {
            packs.append(.init(sequence: packs.count + 1, device: c.device, operations: operations))
            tell("\(c.name) sends pack \(packs.count): " + (try versions(packs[packs.count - 1])).map(line).joined(separator: "; "))
        }
        c.waiting = []
    }
    func hear(_ c: Computer, all: Bool) async throws {
        let to = all ? packs.count : c.heard + dice.below(packs.count - c.heard + 1)
        guard to > c.heard else { return }
        tell("\(c.name) hears \(c.heard + 1)...\(to)")
        while c.heard < to {
            let pack = packs[c.heard]
            if pack.device != c.device, !(try await give(pack, pack.operations, to: c.owner)) { problem("unverified, connected", "\(c.name) pack \(pack.sequence)") }
            c.heard += 1
        }
    }
    func give(_ pack: Pack, _ operations: [CloudOperation], to owner: BackendCloudFolder, listed: Bool = false) async throws -> Bool {
        let prepared = try await owner.validateIncoming(operations, files: [])
        let origin = CloudImportOrigin(deviceId: pack.device, sequence: .init(UInt64(pack.sequence)))
        let receipt = listed ? try await owner.applyCurrentProjectFiles(prepared, origin: origin) : try await owner.applyPrepared(prepared, origin: origin)
        if try await owner.verify(receipt).verified { return true }
        // A pack that cannot be confirmed is read record by record, as the sync engine does (CloudSyncAdapterRefused).
        guard !listed else { return false }
        count("packs read record by record")
        var all = true
        for operation in operations {
            let receipt = try await owner.applyPrepared(try await owner.validateIncoming([operation], files: []), origin: origin)
            if !(try await owner.verify(receipt).verified) { all = false }
        }
        return all
    }
    func versions(_ pack: Pack) throws -> [Version] {
        var seen = Set<String>(), all: [Version] = []
        for operation in pack.operations where !CloudFileDeleteRecords.isAbout(operation) {
            let item = try BackendCloudFolder.describe(operation, kind: .projectFolders)
            guard seen.insert(item.version).inserted else { continue }
            all.append(.init(path: item.relative, version: item.version, parents: item.parents, at: operation.createdAt, hash: item.hash,
                archive: item.archive, device: pack.device, sequence: pack.sequence))
        }
        return all
    }
    func line(_ v: Version) -> String {
        "\((v.path as NSString).lastPathComponent) \(v.archive ? "DELETE" : "put") \(short(v.version)) on [\(v.parents.map(short).joined(separator: ","))] at \(v.at - start) hash \(short(v.hash))"
    }
    /// A computer at level publishes its list of current files; the service keeps the heads a publication leaves out.
    func publish(_ c: Computer) async throws {
        try await collect(c)
        guard c.waiting.isEmpty, c.heard == packs.count, !packs.isEmpty else { return }
        var heads = lists.last?.heads ?? [:]
        let sent = Set(try packs.flatMap { try versions($0) }.map(\.version))
        for try await page in await c.owner.currentProjectFilePages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: clock.ms, watermarks: [:])) {
            for operation in page.operations {
                guard let part = try CloudProjectFileHead.part(operation) else { continue }
                guard sent.contains(part.version) else { return }
                heads[part.key] = part.version
            }
        }
        lists.append((packs.count, heads))
        tell("\(c.name) publishes list \(lists.count) through \(packs.count): " + heads.values.map(short).sorted().joined(separator: " "))
    }

    // MARK: The new Mac

    func join() async throws {
        clock.advance(120_000)
        let device = dice.device(), folder = base.appendingPathComponent("N/home/Work", isDirectory: true), backlog = PlayBacklog()
        func open() async throws -> BackendCloudFolder {
            let made = try owner("N", device: device, folder: folder)
            await made.setDeleteRuleAnnounced { _ in true }
            await made.setProjectBacklogWaits { backlog.waits($0) }
            return made
        }
        var n = try await open()
        let list = lists.isEmpty || dice.chance(20) ? nil : dice.chance(40) ? lists.last : lists[dice.below(lists.count)]
        // What was in the service when it signed in is its backlog; the rest arrives live, in between.
        let joinedAt = dice.chance(60) ? packs.count : (list?.through ?? 0) + dice.below(packs.count - (list?.through ?? 0) + 1)
        var waiting = Array(packs.prefix(joinedAt)), live = Array(packs.dropFirst(joinedAt))
        backlog.set(Set(waiting.map(\.sequence)))
        tell("N=\(short(device)) joins at \(joinedAt) of \(packs.count) with " + (list.map { "a list through \($0.through)" } ?? "no list"))
        if let list {
            let selected = Set(list.heads.values)
            for pack in waiting {
                let chosen = try pack.operations.filter { operation in try CloudProjectFileHead.part(operation).map { selected.contains($0.version) } ?? false }
                guard !chosen.isEmpty else { continue }
                var operations = chosen
                if chosen.contains(where: { $0.kind == .archive }) { operations += try pack.operations.filter { try CloudProjectFileHead.part($0) == nil } }
                if !(try await give(pack, operations, to: n, listed: true)) { problem("unverified", "list pack \(pack.sequence)") }
                if operations == pack.operations { backlog.done(pack.sequence); waiting.removeAll { $0.sequence == pack.sequence } }
            }
        }
        while !waiting.isEmpty || !live.isEmpty {
            let fromBacklog = live.isEmpty || (!waiting.isEmpty && dice.chance(75))
            let pack = fromBacklog ? waiting.removeFirst() : live.removeFirst()
            if !(try await give(pack, pack.operations, to: n)) { problem("unverified", "pack \(pack.sequence)") }
            backlog.done(pack.sequence)
            if !fromBacklog { tell("N reads \(pack.sequence) live, the backlog still holds \(waiting.map(\.sequence))") }
            // Its first read is through once nothing of the backlog waits (CloudSyncFirstReads).
            if waiting.isEmpty { try await n.markCloudRead() }
            if dice.chance(12) { clock.advance(4_000); try await n.look() }
            if dice.chance(5) { await n.stop(); n = try await open(); tell("N starts again") }
        }
        try await n.markCloudRead()
        clock.advance(4_000); try await settle(n)
        clock.advance(7_200_000); try await settle(n)
        try await compare(n, folder, listed: list.map { Set($0.heads.values) } ?? [])
    }

    /// The rules of a connected computer, written out once more and apart from the app: one event after the other.
    static func inUse(_ history: [Version]) -> String? {
        var used: Version?
        for next in history {
            guard let now = used else { used = next; continue }
            if next.archive { if next.parents.contains(now.version) || now.archive { used = next } }
            else if now.archive || next.hash == now.hash || next.parents.contains(now.version) || next.at > now.at || (next.at == now.at && next.device >= now.device) { used = next }
        }
        return used.flatMap { $0.archive ? nil : $0.hash }
    }
    /// The two orders the Reviewer found by reading (26 Dec), named by their shape; everything else is "other".
    func shape(_ history: [Version], used: String?, listed: Set<String>) -> String {
        guard let used, let version = history.last(where: { $0.hash == used && !$0.archive }) else { return "other" }
        let byId = Dictionary(history.map { ($0.version, $0) }, uniquingKeysWith: { first, _ in first })
        func before(_ v: Version) -> [Version] {
            var all: [Version] = [], next = v.parents, seen = Set<String>()
            while let id = next.popLast() { if seen.insert(id).inserted, let v = byId[id] { all.append(v); next += v.parents } }
            return all
        }
        if version.parents.contains(where: { byId[$0]?.archive == true }) { return "order 2: put back on top of the delete" }
        let ancestors = before(version)
        for delete in history where delete.archive {
            guard let removed = delete.parents.first.flatMap({ byId[$0] }), ancestors.contains(where: { $0.version == removed.version }),
                  ([removed] + before(removed)).contains(where: { $0.hash == version.hash }) else { continue }
            return "order 1: undone after the removed version" + (listed.contains(version.version) ? ", in the list" : "")
        }
        return "other"
    }
    func compare(_ n: BackendCloudFolder, _ folder: URL, listed: Set<String>) async throws {
        let all = try packs.flatMap { try versions($0) }
        for name in names.flatMap({ [$0, "away-" + $0] }) {
            let place = path(name), history = all.filter { $0.path == place }
            guard !history.isEmpty else { continue }
            count("files")
            var views: [String?] = []
            for c in computers { views.append(try await c.owner.core().currentVersion(sourceId: CloudFileKind.projectFolders.sourceId, relative: place)?.rawHash) }
            let here = try? Data(contentsOf: folder.appendingPathComponent("notes/" + name)), hash = here.map { BackendCloudBrainMemoryHash.bytes($0) }
            let mark = try await n.localMark(path: place), binned = try await n.binnedTextForFixture(place), usedNow = Self.inUse(history)
            func found(_ kind: String, _ text: String) {
                problem(kind + " (" + shape(history, used: usedNow, listed: listed) + ")", "\(name): \(text); on N \(word(here)) mark \(mark.map(\.rawValue) ?? "none") Bin \(binned.map { "'" + $0 + "'" } ?? "none")\n"
                    + history.map { "       \($0.sequence) \(short($0.device)) " + line($0) }.joined(separator: "\n"))
            }
            // The measure is what the connected computers hold. Where they came to hold different things among themselves
            // (a pack with several events of one file, read live), it is the plain order of the events.
            let seen: String?
            if Set(views).count == 1 { seen = views[0]; count("the computers agree"); if seen != usedNow { count("they agree on something else than the order of events") } }
            else { seen = usedNow; count("the computers differ") }
            if let used = seen {
                count("in use")
                if hash == nil { found("LOST", "in use, and not here") }
                else if hash != used { found("other bytes", "in use with hash \(short(used))") }
                else if mark != nil { found("marked", "in use") }
            } else {
                count("deleted")
                let kept = computers.contains { bytes($0, name) != nil }
                if hash != nil, !(kept && mark == .onlyOnThisMac) { found(mark == .onlyOnThisMac ? "back, marked" : "back", "deleted, and here") }
            }
        }
        let own = try await CloudFolderFixture.journal(n)
        if !own.isEmpty { problem("sends", "the new Mac made \(own.count) versions of its own: " + own.map { ($0.source.recordId as NSString).lastPathComponent }.joined(separator: " ")) }
        let left = try await n.waitingForFixture()
        if left != 0 { problem("unfinished", "\(left) files still wait") }
    }
}

extension BackendCloudFolder {
    func waitingForFixture() throws -> Int { Int(try state().first("SELECT (SELECT COUNT(*) FROM folder_history)+(SELECT COUNT(*) FROM folder_arrived)")?.int(0) ?? 0) }
}
