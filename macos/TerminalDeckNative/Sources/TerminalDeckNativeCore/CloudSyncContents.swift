import Foundation

/// "See what is in your Cloud" (owner, 13 Nov): what this Mac's sync store already knows about every item of the
/// account, read in one pass from local state only. Nothing here asks the network or reads content: every record
/// keeps its author device and the service's commit time (`records`, `op_receipts`), so the history of each item,
/// what is still going up, what waits here and what could not be used are all on this Mac already.
///
/// The ONE fact that was not recorded is when this Mac received a pack: `pack_arrivals` keeps that time per feed
/// position (written where a pack is applied, `noteArrival`). Ids and devices stay raw here; the page's model turns
/// them into names and never shows an id.
public struct CloudSyncContents: Sendable, Equatable {
    /// One version of an item: which device wrote it and when (the service's commit time when known, else the time
    /// the device stamped it).
    public struct Change: Sendable, Equatable {
        public let deviceId: String
        public let at: Int64
        public init(deviceId: String, at: Int64) { self.deviceId = deviceId; self.at = at }
    }
    /// Where the item's newest version stands on this Mac.
    public enum Standing: String, Sendable, Equatable {
        /// In Cloud and on this Mac.
        case inCloud
        /// Made on this Mac, still going up.
        case sending
        /// Made on this Mac, refused or held back on the send side (`reason`).
        case notSent
        /// From another device, kept on this Mac but not used yet (`reason`).
        case waitingHere
    }
    /// The identity of an item as its adapter names it. Raw: never shown.
    public struct Key: Sendable, Hashable {
        public let domain: String
        public let sourceId: String
        public let recordId: String
        public let projectId: String?
        public init(domain: String, sourceId: String, recordId: String, projectId: String?) {
            self.domain = domain; self.sourceId = sourceId; self.recordId = recordId; self.projectId = projectId
        }
    }
    public struct Item: Sendable, Equatable {
        public let key: Key
        /// Newest first, one entry per version (the parts of one version count once).
        public let changes: [Change]
        public let standing: Standing
        /// The sync core's reason word for `notSent` and `waitingHere`.
        public let reason: String?
        /// The item's size in bytes when its record says so.
        public let bytes: Int64?
        /// Proof 2 (13 Nov): the feed position of the newest version Cloud took (nil while it is not in Cloud). A device
        /// whose reported read position is at or past it has this version.
        public let seq: CloudSequence?
        public init(key: Key, changes: [Change], standing: Standing, reason: String? = nil, bytes: Int64? = nil, seq: CloudSequence? = nil) {
            self.key = key; self.changes = changes; self.standing = standing; self.reason = reason; self.bytes = bytes; self.seq = seq
        }
    }
    /// One pack in the account's feed that this Mac holds: who sent it, when it was committed, when it arrived here.
    public struct Pack: Sendable, Equatable {
        public let deviceId: String
        public let at: Int64
        /// This Mac's clock when the pack was applied here; nil for this Mac's own packs and packs from before the
        /// arrival time was recorded.
        public let arrivedAt: Int64?
        /// Distinct items of the pack, at most `keyLimit` of them (enough to name a pack of one).
        public let keys: [Key]
        /// Distinct items per domain.
        public let count: [String: Int]
        public init(deviceId: String, at: Int64, arrivedAt: Int64?, keys: [Key], count: [String: Int]) {
            self.deviceId = deviceId; self.at = at; self.arrivedAt = arrivedAt; self.keys = keys; self.count = count
        }
        public static let keyLimit = 3
    }
    /// Records this Mac could not send, by reason.
    public struct NotSent: Sendable, Equatable {
        public let reason: String
        public let count: Int
        public let since: Int64
        public init(reason: String, count: Int, since: Int64) { self.reason = reason; self.count = count; self.since = since }
    }
    public let thisDevice: String
    public let items: [Item]
    /// Newest first.
    public let packs: [Pack]
    public let held: [CloudHeldDevice]
    public let refused: [CloudRefusedPack]
    public let notSent: [NotSent]
    /// Records of this Mac still going up.
    public let queued: Int
    public init(thisDevice: String, items: [Item] = [], packs: [Pack] = [], held: [CloudHeldDevice] = [], refused: [CloudRefusedPack] = [],
                notSent: [NotSent] = [], queued: Int = 0) {
        self.thisDevice = thisDevice; self.items = items; self.packs = packs; self.held = held; self.refused = refused
        self.notSent = notSent; self.queued = queued
    }
    public static let empty = CloudSyncContents(thisDevice: "")
    /// 15 Dec 2026 (SYNC-DRAIN.md, Part 3): a real read always names this Mac. `.empty` is "not read": it must never be
    /// taken for "nothing is in the Cloud".
    public var wasRead: Bool { !thisDevice.isEmpty }
}

extension CloudSyncStore {
    static let arrivalsTable = "CREATE TABLE IF NOT EXISTS pack_arrivals (seq TEXT PRIMARY KEY, arrivedAt INTEGER NOT NULL)"
    /// The one fact recorded for the Cloud contents page: when this Mac applied the pack at `seq`. First time wins.
    func noteArrival(_ seq: CloudSequence, at: Int64 = CloudSyncBytes.now()) throws {
        try execute(Self.arrivalsTable)
        try execute("INSERT OR IGNORE INTO pack_arrivals(seq,arrivedAt) VALUES (?,CAST(? AS INTEGER))", [Data(seq.rawValue.utf8), Data(String(at).utf8)])
    }

    /// Kinds of which the page shows totals only (the diary and the other memory tables, whose numbers come from the memory
    /// store, and the pieces of project folders): their newest records say all that is needed.
    static let contentsTotalsOnly: Set<String> = ["brain/memory/i02", "brain/memory/i03", "brain/memory/i04", "brain/memory/i05",
                                                  CloudBrainFilesFormat.domain("I26")]
    static let contentsTotalsWindow = 1_000
    /// 15 Dec 2026: AI files are many (13,000 on the MacBook) and each change is a record of its own, so 20,000 records did
    /// not reach the older ones: 3,400 files that are in the Cloud would have left the list once the queue had gone up.
    static let contentsWideWindow = 100_000
    static let contentsWide: Set<String> = [CloudBootFilesFormat.domain]
    /// How many of a kind's newest records are read. `limit` is the caller's window; a small one (tests) stays small.
    static func contentsWindow(_ domain: String, limit: Int) -> Int {
        if contentsTotalsOnly.contains(domain) { return max(0, min(limit, contentsTotalsWindow)) }
        return max(0, contentsWide.contains(domain) && limit >= 20_000 ? max(limit, contentsWideWindow) : limit)
    }

    /// Everything the contents page and the phones' copy are made of, from this store alone.
    ///
    /// 15 Dec 2026 (MacBook; SYNC-DRAIN.md, Part 2): `limit` is a window for EACH kind (newest first). It was one window of
    /// 20,000 records over the whole store: a long queue of AI files filled it, so his agents, tasks, projects, settings,
    /// artifacts and notes were not read at all and the phone showed 0 of each. Only the fields needed are taken, inside
    /// SQLite: no record's content comes into memory (before, 312 MB of it were decoded per read). What is still going up is
    /// read apart, so it never takes the place of what is in the Cloud. Each statement is short: the sync core, which no
    /// longer runs this itself (`CloudSyncEngine.contents`), waits for one of them at most.
    func contents(thisDevice: String, held: [CloudHeldDevice], limit: Int = 20_000) throws -> CloudSyncContents {
        try execute(Self.arrivalsTable)
        func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }
        func int(_ data: Data) -> Int64? { data.isEmpty ? nil : Int64(text(data)) }
        // Nothing moved since the last read: the same answer, without reading (the open page asks every three seconds).
        let token = try rows("""
          SELECT (SELECT max(rowid) FROM records),(SELECT max(rowid) FROM op_receipts),(SELECT count(*) FROM outbox WHERE state='queued'),
            (SELECT count(*) FROM outbox WHERE state='parked'),(SELECT count(*) FROM parked_sends),(SELECT count(*) FROM parked_ops),
            (SELECT max(rowid) FROM pack_arrivals),(SELECT total(attempts) FROM parked_sends),(SELECT total(attempts) FROM parked_ops)
          """)[0] + [Data(thisDevice.utf8), Data(String(limit).utf8)]
        if let same = contentsMemo.answer(token) {
            return .init(thisDevice: thisDevice, items: same.items, packs: same.packs, held: held, refused: try refusedRows(), notSent: same.notSent, queued: same.queued)
        }

        // What is not in Cloud yet: this Mac's own refusals, and records kept here but not used.
        var parkedSend: [String: String] = [:], parkedHere: [String: String] = [:]
        var notSent: [String: (count: Int, since: Int64)] = [:]
        for row in try rows("SELECT o.opId,coalesce(p.reason,'refused'),coalesce(p.parkedAt,0) FROM outbox o LEFT JOIN parked_sends p ON p.opId=o.opId WHERE o.state='parked'") {
            let reason = text(row[1])
            parkedSend[text(row[0])] = reason
            let since = int(row[2]) ?? 0
            let old = notSent[reason] ?? (0, since)
            notSent[reason] = (old.count + 1, min(old.since == 0 ? since : old.since, since == 0 ? old.since : since))
        }
        for row in try rows("SELECT opId,reason FROM parked_ops") { parkedHere[text(row[0])] = text(row[1]) }

        struct Building {
            let key: CloudSyncContents.Key
            var changes: [String: CloudSyncContents.Change] = [:]
            var bytes: Int64?, seq: CloudSequence?
            var standing = CloudSyncContents.Standing.inCloud, reason: String?
        }
        var at: [CloudSyncContents.Key: Int] = [:], building: [Building] = []
        var packs: [String: (device: String, at: Int64, items: [Int])] = [:]
        var parkedSeen: Set<String> = []
        // Any version still waiting decides the standing: the newest version is not settled while one waits.
        let rank: [CloudSyncContents.Standing: Int] = [.inCloud: 0, .sending: 1, .notSent: 2, .waitingHere: 3]
        /// One version of one item, with what its record says about where it stands.
        func add(_ line: CloudSyncContentsLine, _ standing: CloudSyncContents.Standing, reason: String? = nil, seq: String? = nil, committedAt: Int64? = nil) {
            let when = committedAt ?? line.createdAt
            let index: Int
            if let known = at[line.key] { index = known } else { index = building.count; at[line.key] = index; building.append(Building(key: line.key)) }
            // The parts of one version share their author and stamp: one change.
            building[index].changes[line.device + "|" + String(line.createdAt)] = .init(deviceId: line.device, at: when)
            if building[index].bytes == nil { building[index].bytes = line.bytes }
            if rank[standing]! > rank[building[index].standing]! { building[index].standing = standing; building[index].reason = reason }
            guard let seq else { return }
            if let position = try? CloudSequence(rawValue: seq), building[index].seq.map({ position > $0 }) ?? true { building[index].seq = position }
            packs[seq, default: (line.device, when, [])].items.append(index)
        }

        // Still going up, newest first. A queued record keeps its whole content, so what was read of it is kept for the next read.
        let waiting = try rows("SELECT opId FROM outbox WHERE state='queued' ORDER BY rowid DESC LIMIT \(max(0, limit))").map { $0[0] }
        let queued = try queuedCount()
        var lines = contentsMemo.queued()
        let fresh = waiting.filter { lines[text($0)] == nil }
        for (opId, line, _, _) in try contentsLines(fresh) { lines[opId] = line }
        let still = Set(waiting.map(text))
        lines = lines.filter { still.contains($0.key) }
        contentsMemo.keep(queued: lines)
        for opId in waiting.map(text) { if let line = lines[opId] { add(line, .sending) } }

        // Everything else, each kind for itself. This Mac's own copy that was left out of the queue (14 Dec, M2: an AI app's
        // own bin or cache file, `CloudSyncStore.leaveOut`) was never sent: it is not in the Cloud, so it is not listed.
        //
        // 31 Dec (the open page's load): the newest records of a kind are read through an index of their own. Without it every
        // read sorted all records of the kind (1.1 million pieces of project folders, to show totals of 1,000) and looked up
        // each one in the queue: 8 s of processor, at every change while the page was open. What a record that has its place in
        // the Cloud says never changes, so it is taken out of the record once, not at every read.
        try execute("CREATE INDEX IF NOT EXISTS record_entities_newest ON record_entities(domain)")
        var settled = contentsMemo.settled(), kept: [String: CloudSyncContentsMemo.Settled] = [:]
        for domain in try rows("""
          WITH RECURSIVE kinds(domain) AS (SELECT min(domain) FROM record_entities
            UNION ALL SELECT (SELECT min(e.domain) FROM record_entities e WHERE e.domain>kinds.domain) FROM kinds WHERE kinds.domain IS NOT NULL)
          SELECT domain FROM kinds WHERE domain IS NOT NULL
          """).map({ $0[0] }) {
            let window = Self.contentsWindow(text(domain), limit: limit)
            let ids = try rows("""
              SELECT e.opId FROM record_entities e INDEXED BY record_entities_newest WHERE e.domain=?
                AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.opId=e.opId AND o.state IN ('queued','left-out'))
              ORDER BY e.rowid DESC LIMIT \(window)
              """, [domain]).map { $0[0] }
            let names = ids.map(text)
            for (opId, line, seq, committedAt) in try contentsLines(zip(ids, names).filter { settled[$0.1] == nil }.map(\.0)) {
                settled[opId] = .init(line: line, seq: seq, committedAt: committedAt)
            }
            for opId in names {
                guard let found = settled[opId] else { continue }
                let line = found.line, seq = found.seq, committedAt = found.committedAt
                if seq != nil { kept[opId] = found }
                if let reason = parkedHere[opId] { parkedSeen.insert(opId); add(line, .waitingHere, reason: reason, seq: seq, committedAt: committedAt) }
                else if let reason = parkedSend[opId] { add(line, .notSent, reason: reason, seq: seq, committedAt: committedAt) }
                else { add(line, .inCloud, seq: seq, committedAt: committedAt) }
            }
        }
        contentsMemo.keep(settled: kept)
        // A record parked for an identity conflict never entered `records`: it is shown from its parked copy.
        for (opId, reason) in parkedHere where !parkedSeen.contains(opId) {
            guard let row = try rows("SELECT bytes FROM parked_ops WHERE opId=?", [Data(opId.utf8)]).first,
                  let op = try? JSONDecoder().decode(CloudOperation.self, from: row[0]) else { continue }
            add(CloudSyncContentsLine(op), .waitingHere, reason: reason)
        }

        var items: [CloudSyncContents.Item] = []
        items.reserveCapacity(building.count)
        for entry in building {
            let changes = entry.changes.values.sorted { $0.at != $1.at ? $0.at > $1.at : $0.deviceId < $1.deviceId }
            items.append(.init(key: entry.key, changes: changes, standing: entry.standing, reason: entry.reason, bytes: entry.bytes, seq: entry.seq))
        }
        items.sort { ($0.changes.first?.at ?? 0) > ($1.changes.first?.at ?? 0) }
        var arrivals: [String: Int64] = [:]
        for row in try rows("SELECT seq,arrivedAt FROM pack_arrivals") { arrivals[text(row[0])] = int(row[1]) }
        var made: [CloudSyncContents.Pack] = []
        for (seq, pack) in packs {
            var keys: [CloudSyncContents.Key] = [], count: [String: Int] = [:]
            for index in Set(pack.items).sorted() {
                let key = building[index].key
                count[key.domain, default: 0] += 1
                if keys.count < CloudSyncContents.Pack.keyLimit { keys.append(key) }
            }
            made.append(.init(deviceId: pack.device, at: pack.at, arrivedAt: pack.device == thisDevice ? nil : arrivals[seq], keys: keys, count: count))
        }
        made.sort { max($0.at, $0.arrivedAt ?? 0) > max($1.at, $1.arrivedAt ?? 0) }
        let notSentRows = notSent.map { CloudSyncContents.NotSent(reason: $0.key, count: $0.value.count, since: $0.value.since) }
            .sorted { $0.since > $1.since }
        let answer = CloudSyncContents(thisDevice: thisDevice, items: items, packs: Array(made.prefix(500)), held: held, refused: try refusedRows(),
                                       notSent: notSentRows, queued: queued)
        contentsMemo.keep(token, answer)
        return answer
    }

    /// The fields of these records that the contents need, 512 records a statement. SQLite takes them out of the record, so
    /// the content itself never comes here. A page it cannot read (a record that is not valid JSON fails the whole
    /// statement) is decoded record by record, and only the record that cannot be read is left out, as before.
    private func contentsLines(_ opIds: [Data]) throws -> [(opId: String, line: CloudSyncContentsLine, seq: String?, committedAt: Int64?)] {
        contentsMemo.opened(opIds.count)
        var made: [(opId: String, line: CloudSyncContentsLine, seq: String?, committedAt: Int64?)] = []
        made.reserveCapacity(opIds.count)
        let decoder = JSONDecoder()
        var from = 0
        while from < opIds.count {
            let page = Array(opIds[from..<min(opIds.count, from + 512)])
            from += page.count
            let marks = page.map { _ in "?" }.joined(separator: ",")
            let rest = ",e.domain,rc.seq,rc.committedAt FROM records r JOIN record_entities e ON e.opId=r.opId LEFT JOIN op_receipts rc ON rc.opId=r.opId WHERE r.opId IN (" + marks + ") ORDER BY r.rowid DESC"
            func take(_ row: [Data], _ line: CloudSyncContentsLine?) {
                guard let line else { return }
                made.append((String(decoding: row[0], as: UTF8.self), line, row[3].isEmpty ? nil : String(decoding: row[3], as: UTF8.self),
                             row[4].isEmpty ? nil : Int64(String(decoding: row[4], as: UTF8.self))))
            }
            let fields: [[Data]]
            do {
                fields = try rows("SELECT r.opId,json_extract(CAST(r.bytes AS TEXT),'$.source.sourceId','$.source.recordId','$.projectId','$.originDevice','$.createdAt','$.payload.bytes')" + rest, page)
            } catch {
                if contentsMemo.firstDamage() {
                    CloudSyncDiagnostics.shared.info("cloud contents: a kept record could not be read (" + CloudSyncDiagnostics.kind(error) + "); the others are still listed")
                }
                for row in try rows("SELECT r.opId,r.bytes" + rest, page) {
                    take(row, (try? decoder.decode(CloudOperation.self, from: row[1])).map(CloudSyncContentsLine.init))
                }
                continue
            }
            for row in fields { take(row, CloudSyncContentsLine(domain: String(decoding: row[2], as: UTF8.self), fields: row[1], decoder: decoder)) }
        }
        return made
    }
}

/// The few fields of one record that the contents need.
struct CloudSyncContentsLine: Sendable, Equatable {
    let key: CloudSyncContents.Key
    let device: String
    let createdAt: Int64
    let bytes: Int64?

    init(_ op: CloudOperation) {
        key = .init(domain: op.domain, sourceId: op.source.sourceId, recordId: op.source.recordId, projectId: op.projectId)
        device = op.originDevice; createdAt = op.createdAt
        let size = op.payload.raw["bytes"]
        bytes = size.string.flatMap { Int64($0) } ?? size.number.flatMap { Int64(exactly: $0.rounded()) }
    }
    /// `fields`: the JSON list `contentsLines` asks SQLite for, in its order. nil when a name is missing.
    init?(domain: String, fields: Data, decoder: JSONDecoder) {
        struct List: Decodable {
            var source: String?, record: String?, project: String?, device: String?, createdAt: Int64?, bytes: Int64?
            init(from decoder: any Decoder) throws {
                var list = try decoder.unkeyedContainer()
                source = try list.decodeIfPresent(String.self); record = try list.decodeIfPresent(String.self)
                project = try list.decodeIfPresent(String.self); device = try list.decodeIfPresent(String.self)
                createdAt = try list.decodeIfPresent(Int64.self)
                // A size is a text or a number; anything else is no size.
                if let said = try? list.decode(String.self) { bytes = Int64(said) }
                else if let number = try? list.decode(Double.self) { bytes = Int64(exactly: number.rounded()) }
            }
        }
        guard let list = try? decoder.decode(List.self, from: fields), let source = list.source, let record = list.record,
              let device = list.device, let createdAt = list.createdAt else { return nil }
        key = .init(domain: domain, sourceId: source, recordId: record, projectId: list.project)
        self.device = device; self.createdAt = createdAt; bytes = list.bytes
    }
}

/// What the last read of the contents found out, in memory only: the answer while nothing moved, and the fields of the
/// records still going up (each is read once while it waits, not at every read).
final class CloudSyncContentsMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (token: [Data], contents: CloudSyncContents)?
    private var lines: [String: CloudSyncContentsLine] = [:]
    private var damageSaid = false
    /// What a record that has its place in the Cloud says, by its id: read from the record once.
    struct Settled: Sendable { let line: CloudSyncContentsLine, seq: String?, committedAt: Int64? }
    private var known: [String: Settled] = [:]
    private var reads = 0
    /// How long after the last read these are kept: the open page asks again within seconds; the phones' list, every ten minutes
    /// at most, reads them anew rather than holding them in memory all day.
    static let settledFor: TimeInterval = 60
    func settled() -> [String: Settled] { lock.withLock { known } }
    func keep(settled: [String: Settled]) {
        let turn = lock.withLock { known = settled; reads += 1; return reads }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + Self.settledFor) { [weak self] in self?.release(turn) }
    }
    private func release(_ turn: Int) { lock.withLock { if reads == turn { known = [:] } } }
    /// Tests: how many records were opened, and an answer as after a pause.
    private(set) var opened = 0
    func opened(_ count: Int) { lock.withLock { opened += count } }
    func forgetSettled() { lock.withLock { known = [:] } }
    /// True once per run: a record that cannot be read is said in the log one time.
    func firstDamage() -> Bool { lock.withLock { defer { damageSaid = true }; return !damageSaid } }
    func answer(_ token: [Data]) -> CloudSyncContents? { lock.withLock { last?.token == token ? last?.contents : nil } }
    func keep(_ token: [Data], _ contents: CloudSyncContents) { lock.withLock { last = (token, contents) } }
    func queued() -> [String: CloudSyncContentsLine] { lock.withLock { lines } }
    func keep(queued: [String: CloudSyncContentsLine]) { lock.withLock { lines = queued } }
}
