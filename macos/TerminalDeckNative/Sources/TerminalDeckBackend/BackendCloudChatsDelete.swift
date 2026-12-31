import Foundation
import TerminalDeckNativeCore

/// Sessions in the Cloud, step 1: deleting a chat under the delete rule (owner, 15 Nov: "kept until I delete it").
/// Only from the Your Cloud page's "Sessions and chats" (its existing rows and bin buttons) or an AI's `cloud.delete`;
/// no button anywhere else, and closing a session never deletes its chat.
/// - One scope, "Everywhere": the chat leaves the Cloud and every device's lists, into the Bin for 30 days (the
///   service's `POST /v1/chats/bin`); it is never uploaded again by itself. The AI's own history file on the Mac that
///   ran it is not touched (it is the AI's working file, and its session may still be open there).
/// - The Bin: this owner keeps the removals made from this Mac (name, who, when) so the Bin shows them with "Put back"
///   and "Put back all"; the service removes a binned chat 30 days after it was binned. "Remove now" (`deleteForGood`)
///   is the person's alone. No AI tool reaches the Bin (the delete rule's contract).
public actor BackendCloudChatsDeleteOwner: CloudDeleteOwning {
    /// The delete rule's kind word for a chat (`CloudDeleteItem.kind`): id = the service's session ref, place = the
    /// session id when it is this Mac's own (so this Mac stops copying it at once).
    public static let kind = "chat"
    public typealias Bin = @Sendable (_ ref: String, _ session: String?, _ action: String) async -> Bool
    /// fix11 C12: the account's chats in the Cloud's Bin, wherever they were binned (`GET /v1/chats/bin`); nil = that
    /// list could not be read (offline, or a service without it yet): this Mac's own removals are shown, as before.
    public typealias Binned = @Sendable () async -> [BackendCloudChatsBinned]?
    let bin: Bin
    let binned: Binned
    let file: URL?
    let clock: @Sendable () -> Int64
    public private(set) var groups: [CloudBinGroup]
    /// The last list read from the service and when (read again after two minutes, or at once after a press here).
    private var binnedRead: (at: Int64, rows: [BackendCloudChatsBinned])?
    // The raw adapter shares this actor and this journal with readable-chat deletion.
    var rawState = BackendArrivalRawChatState()
    var rawJournalInvalid = false
    var rawCustody: BackendArrivalRawChatCustody?
    var rawPublications: BackendArrivalRawChatPublications?
    var rawBinding: BackendArrivalRawChatBinding?
    var rawObservation: BackendArrivalW4AI.Observation?
    var rawObservationTask: Task<Void, Never>?
    var rawObservers: [UUID: (UUID, AsyncStream<BackendArrivalW4AI.Event>.Continuation)] = [:]
    var rawOperations: [UUID: (UUID, @Sendable () -> Void, Task<Void, Never>)] = [:]

    public init(bin: @escaping Bin, file: URL?, clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                binned: @escaping Binned = { nil }) {
        self.bin = bin
        self.binned = binned
        self.file = file
        self.clock = clock
        groups = []
        guard let file else { return }
        do {
            let persistence = try BackendTaskPersistence(directory: file.deletingLastPathComponent())
            guard let data = try persistence.readOwnedBytes(file.lastPathComponent, maximumBytes: Int.max) else { return }
            if let legacy = try? JSONDecoder().decode([CloudBinGroup].self, from: data) {
                groups = legacy
            } else if let saved = try? JSONDecoder().decode(BackendArrivalRawChatSaved.self, from: data), saved.format == 1 {
                groups = saved.groups
                rawState = saved.raw
            } else if (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                // An unreadable raw journal is never overwritten by the legacy list. Raw activation refuses.
                rawJournalInvalid = true
            }
            // Anything else keeps the legacy owner's old empty-list fallback.
        } catch {
            // The file exists but cannot be read safely: it may hold raw custody metadata.
            rawJournalInvalid = true
        }
    }
    func save() {
        guard let file, !rawJournalInvalid else { return }
        do {
            if rawState.subject != nil { try rawSaveState(rawState) }
            else {
                let persistence = try BackendTaskPersistence(directory: file.deletingLastPathComponent(), ownership: .exclusive)
                try persistence.writeBytes(file.lastPathComponent, data: JSONEncoder().encode(groups))
            }
        } catch {
            // A legacy write failure must not quarantine readable input: the next save retries it.
            if rawState.subject != nil { rawJournalInvalid = true }
        }
    }
    /// The service sweeps a binned chat after 30 days; its Bin row goes with it.
    func sweep() {
        let now = clock()
        let kept = groups.filter { now - $0.at < CloudBinGroup.retentionMilliseconds }
        if kept.count != groups.count { groups = kept; save() }
    }
    func forget(_ items: [CloudDeleteItem]) {
        let keys = Set(items.map(BackendCloudDeletePage.key))
        groups = groups.compactMap { group in
            let left = group.items.filter { !keys.contains(BackendCloudDeletePage.key($0)) }
            return left.isEmpty ? nil : CloudBinGroup(id: group.id, by: group.by, macName: group.macName, session: group.session,
                                                      agent: group.agent, at: group.at, items: left, era: group.era)
        }
        save()
    }

    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
        let chats = items.filter { $0.kind == Self.kind }
        guard !chats.isEmpty, chats.count == items.count else { throw CloudFailure.invalidRequest }
        var binned: [CloudDeleteItem] = []
        for item in chats where await bin(item.id, item.place, "bin") { binned.append(item) }
        guard !binned.isEmpty else { throw CloudFailure.unavailable }
        let group = CloudBinGroup(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent,
                                  at: actor.at, items: (groups.first { $0.id == actor.group }?.items ?? []) + binned)
        groups.removeAll { $0.id == actor.group }
        groups.append(group)
        save()
        binnedRead = nil
        return group
    }
    public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        var restored: [CloudDeleteItem] = []
        for item in items where item.kind == Self.kind {
            if await bin(item.id, item.place, "restore") { restored.append(item) }
        }
        forget(restored)
        if !restored.isEmpty { binnedRead = nil }
        return restored
    }
    /// Nothing is ever "Not on this Mac": a chat is in the Cloud or in the Bin.
    public func notHere() async throws -> [CloudNotHereItem] { [] }
    /// This Mac's own removals (who, when, which session or agent) and every other chat in the account's Bin.
    public func binGroups() async throws -> [CloudBinGroup] {
        sweep()
        return groups + (await elsewhereGroups())
    }
    /// fix11 review 2: this Mac's own removals alone, never a call to the service. The side panel's status line reads
    /// this (it loops while the panel is shown); the account's whole Bin is read only for the Bin page.
    public func ownBinGroups() -> [CloudBinGroup] {
        sweep()
        return groups
    }
    public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
        guard let found = try await binGroups().first(where: { $0.id == group }) else { return [] }
        return try await bringBack(found.items, to: .cloud)
    }
    public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
        var removed: [CloudDeleteItem] = []
        for item in items where item.kind == Self.kind {
            if await bin(item.id, item.place, "remove") { removed.append(item) }
        }
        forget(removed)
        if !removed.isEmpty { binnedRead = nil }
        if removed.count != items.count { throw CloudFailure.unavailable }
    }

    /// fix11 C12 (spec F: "Removed on MacBook Pro · Yesterday 18:02 · 3 items · Put back all"): the chats in the Cloud's
    /// Bin that this Mac's own list does not hold, one group per device and minute of the removal. Put back and Remove
    /// now act on them through the same `POST /v1/chats/bin` (it works for any chat of the account).
    func elsewhereGroups() async -> [CloudBinGroup] {
        let now = clock()
        var rows = binnedRead?.rows ?? []
        if binnedRead.map({ now - $0.at >= 120_000 }) ?? true {
            // Not read (the uploader logs why once): the last list read, or this Mac's own removals only, asked again
            // after the same two minutes (never on every look).
            if let fresh = await binned() { rows = fresh }
            binnedRead = (now, rows)
        }
        let mine = Set(groups.flatMap(\.items).map(\.id))
        var made: [String: CloudBinGroup] = [:]
        for row in rows where !mine.contains(row.ref) && now - row.binnedAt < CloudBinGroup.retentionMilliseconds {
            let mac = BackendCloudContentsWords.plain(row.byName)
            let id = "chats-elsewhere|" + (mac ?? "") + "|" + String(row.binnedAt / 60_000)
            let item = CloudDeleteItem(id: row.ref, kind: Self.kind, name: BackendCloudContentsWords.plain(row.name) ?? "Session")
            let previous = made[id]
            made[id] = CloudBinGroup(id: id, by: row.byAI == true ? .ai : .person, macName: mac ?? "another device",
                                     at: max(previous?.at ?? 0, row.binnedAt), items: (previous?.items ?? []) + [item])
        }
        return made.values.sorted { $0.at == $1.at ? $0.id < $1.id : $0.at > $1.at }
    }
}

/// fix11 C12: one chat in the account's Bin as the service lists it (`GET /v1/chats/bin` answers
/// `{"chats":[{"ref","name","binnedAt","binnedBy","machineName",...}],"more":false}`, only while the service's
/// CLOUD_CHATS_BIN_LIST is 'on'): names and times only, never a chat's text.
public struct BackendCloudChatsBinned: Sendable, Equatable, Decodable {
    /// The service's chat ref (the same ref `POST /v1/chats/bin` takes).
    public let ref: String
    public let name: String?
    /// Service milliseconds.
    public let binnedAt: Int64
    /// The shown name of the device whose press (or whose AI) binned it (the service's `binnedBy`; when that is not
    /// known, the chat's own machine, `machineName`); nil = neither is known.
    public let byName: String?
    /// The service does not send it yet: nil reads as a person's press.
    public let byAI: Bool?
    public init(ref: String, name: String?, binnedAt: Int64, byName: String? = nil, byAI: Bool? = nil) {
        self.ref = ref; self.name = name; self.binnedAt = binnedAt; self.byName = byName; self.byAI = byAI
    }
    enum CodingKeys: String, CodingKey { case ref, name, binnedAt, binnedBy, machineName, byAI }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ref = try c.decode(String.self, forKey: .ref)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        binnedAt = try c.decode(Int64.self, forKey: .binnedAt)
        let binnedBy = try c.decodeIfPresent(String.self, forKey: .binnedBy)
        let machine = try c.decodeIfPresent(String.self, forKey: .machineName)
        byName = BackendCloudContentsWords.plain(binnedBy) ?? BackendCloudContentsWords.plain(machine)
        byAI = try c.decodeIfPresent(Bool.self, forKey: .byAI)
    }
}

/// The Your Cloud page's "Sessions and chats": every session's and earlier chat's copy in the Cloud, as the page's
/// existing rows (name; its project; which machine; its date) with the bin buttons every kind has.
public enum BackendCloudChatsContents {
    public static func displayName(_ name: String?) -> String {
        guard let name = BackendCloudContentsWords.plain(name),
              name.range(of: #"(?:^|\s)(?:/|~/|[A-Za-z]:\\)"#, options: .regularExpression) == nil else { return "Chat" }
        return name
    }
    public static func items(_ rows: [BackendCloudSessionsRead.Row], names: [String: String] = [:], changes: [String: Int64] = [:]) -> [BackendCloudContents.Item] {
        rows.filter { $0.machineOn != false || $0.readable == true }.map { row in
            let ownName = row.sessionId.flatMap { names[$0] } ?? row.conversationId.flatMap { names[$0] }
            let name = displayName(ownName ?? row.name)
            let machine = BackendCloudContentsWords.plain(row.machineName) ?? "another Mac"
            let place = [row.project?.name.isEmpty == false ? row.project?.name : nil, row.closedAt != nil ? "Earlier chat" : nil].compactMap { $0 }
            var item = BackendCloudContents.Item(id: "sessions|" + row.ref, kind: .sessions, name: name,
                                                 place: place.isEmpty ? nil : place.joined(separator: " · "), changedBy: machine,
                                                 changedAt: row.sessionId.flatMap { changes[$0] } ?? Int64(row.lastUsedAt ?? row.closedAt ?? 0), presence: ["On " + machine],
                                                 onDevices: [machine], history: [], bytes: nil, entries: nil, note: nil, isText: false)
            item.canRemove = true
            item.canOpen = row.readable == true
            // Cloud file manager: Sessions and chats › project › its sessions, and "Earlier chats" inside the project.
            let project = row.project.flatMap { BackendCloudContentsWords.plain($0.name) } ?? BackendCloudManagerTree.noProject
            item.folder = [project] + (row.closedAt != nil ? [BackendCloudManagerTree.earlierChats] : [])
            item.deleteItems = [CloudDeleteItem(id: row.ref, kind: BackendCloudChatsDeleteOwner.kind, name: name,
                                                place: row.mine == true ? row.sessionId : nil)]
            return item
        }
    }
    /// The page's model with the chats added (and their count, so the kind is listed while the Cloud holds any).
    public static func adding(_ rows: [BackendCloudSessionsRead.Row], to model: BackendCloudContents,
                              names: [String: String] = [:], changes: [String: Int64] = [:]) -> BackendCloudContents {
        var made = model
        let items = items(rows, names: names, changes: changes)
        made.items.removeAll { $0.kind == .sessions }
        made.items += items
        made.items.sort { $0.changedAt != $1.changedAt ? $0.changedAt > $1.changedAt : $0.name < $1.name }
        made.counts[.sessions] = items.count
        return made
    }
}
