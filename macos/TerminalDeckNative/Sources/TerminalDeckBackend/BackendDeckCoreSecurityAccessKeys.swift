import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// Source-compatible remote/access-keys.json. Views never contain hashes or signing secrets.
public actor BackendDeckCoreSecurityAccessKeys {
    public static let fileName = "access-keys.json"
    public static let keyPrefix = "ak_"
    public static let maximumKeys = 50
    public static let maximumName = 60
    public static let maximumFolders = 20
    public let file: URL
    private let now: @Sendable () -> Double
    // The synchronous cell is the actor's actual state, not a copied grant table.
    // Ordinary key edits and Arrival commits enter this SAME exclusion.
    private let arrivalState = BackendArrivalB10KeyState()
    private var state: NativeRPCValue {
        get { arrivalState.read() }
        set { arrivalState.replace(newValue) }
    }
    private var loaded = false
    private var problem: String?
    /// U1: the file on disk was not (fully) read; `keptCopy` holds its exact bytes when they could be kept.
    private var unread = false, keptCopy: URL?
    private var lastFlush: Double = 0
    private var dirty = false
    private var listeners: [UUID: @Sendable () -> Void] = [:]
    private var authorityListeners: [UUID: @Sendable (Set<String>, Bool) -> Void] = [:]
    public init(directory: URL, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        file = directory.appendingPathComponent(Self.fileName); self.now = now
    }
    /// Explicit load lets app composition decide when the keys are read.
    public func load() {
        guard !loaded else { return }; loaded = true
        do {
            guard let data = try BackendAccountFiles.boundedRead(file, maximum: 4 * 1024 * 1024) else { return }
            let raw = try NativeRPCValue.parseJSON(data)
            guard raw.fields != nil, raw["v"].number == 1 else { throw NativeRPCError.malformed("not a version-1 key file") }
            let stored = raw["keys"].elements ?? []
            let keys = stored.compactMap(Self.storedKey).prefix(Self.maximumKeys)
            let port = raw["port"].number
            state = .object([.init("v", .number(1)), .init("internet", .bool(raw["internet"].bool == true)),
                             .init("port", port != nil && port!.rounded(.towardZero) == port! ? .number(port!) : .null), .init("keys", .array(Array(keys))),
                             .init("cloudLocalRemovedNames", .array((raw["cloudLocalRemovedNames"].elements ?? []).filter { $0.string != nil })),
                             .init("cloudRemovedKeys", .array((raw["cloudRemovedKeys"].elements ?? []).filter { $0["name"].string != nil && $0["at"].number != nil })),
                             .init("cloudRevokedCredentials", Self.revokedList(raw["cloudRevokedCredentials"].elements ?? []))])
            // U1: a key that no longer reads costs only that key; the file's exact bytes are kept before a save drops it.
            if keys.count != stored.count {
                let copy = DamagedFile.keepCopy(of: file, now: Date(timeIntervalSince1970: now() / 1000))
                problem = "Some saved access keys could not be read, so they do not work. " + DamagedFile.sentence("The access key file", copy: copy)
                unread = copy == nil
            }
        } catch {
            // U1: copy, never move, the unreadable source; nothing automatic (the port at every start, "last used")
            // is saved over it, so the next start reads it again. Only the person's own key change replaces it,
            // and only once its exact bytes are kept.
            keptCopy = DamagedFile.keepCopy(of: file, now: Date(timeIntervalSince1970: now() / 1000)); unread = true
            problem = "The saved access keys could not be read, so none of them work right now. " + DamagedFile.sentence("The access key file", copy: keptCopy)
        }
    }
    private func ready() { if !loaded { load() } }
    private var records: [NativeRPCValue] { state["keys"].elements ?? [] }
    public func loadProblem() -> String? { ready(); return problem }
    public func list() -> [NativeRPCValue] { ready(); return records.sorted { ($0["createdAt"].number ?? 0) > ($1["createdAt"].number ?? 0) }.map(Self.view) }
    public func get(id: String) -> NativeRPCValue? { ready(); return records.first { $0["id"].string == id }.map(Self.view) }
    public func internet() -> Bool { ready(); return state["internet"].bool == true }
    public func port() -> Int? { ready(); guard let n = state["port"].number, n >= Double(Int.min), n < Double(Int.max) else { return nil }; return Int(n) }
    public func create(_ input: NativeRPCValue, agentDoor: Bool = false) throws -> NativeRPCValue {
        ready()
        let chosenName = try Self.cleanName(input["name"])
        let level = try Self.level(input["level"])
        let folders = try Self.cleanFolders(input["folders"])
        guard !agentDoor || (level == "full" && folders.isNullish && input["askFirst"].bool == false && input["crmOnly"].bool != true) else {
            throw Self.refused("The agent door requires an unrestricted full-control key.")
        }
        if let index = records.firstIndex(where: { $0["name"].string == chosenName && ($0["cloudAwaitingLink"].bool == true || $0["cloudArrived"].bool == true) }) {
            // fix9 C34/C65: the key made here takes the choices made for it now (level, Ask first, folders, CRM), checked
            // like any new key; the travelled tasks and agent door stay only while the door's own rules still hold.
            let fresh = try newRecord(input, agentDoor: agentDoor)
            let travelled = records[index]
            // A key that came with its credential keeps it: the app that uses it on the other Mac goes on working.
            var linked = Self.holding(travelled, [fresh.0["hash"].string].compactMap { $0 } + Self.credentials(travelled)).removing("cloudArrived")
            for field in ["level", "askFirst", "folders"] { linked = linked.setting(field, fresh.0[field]) }
            linked = fresh.0["crmOnly"].bool == true ? linked.setting("crmOnly", .bool(true)) : linked.removing("crmOnly")
            if agentDoor { linked = linked.setting("agentDoor", .bool(true)).setting("tasks", .bool(true)) }
            if !Self.doorRulesHold(linked) { linked = linked.removing("agentDoor") }
            if Self.portableChoices(linked) != Self.portableChoices(travelled) { linked = linked.setting("settingsUpdatedAt", .number(now())) }
            var next = records; next[index] = linked
            try save(replacing: state.setting("keys", .array(next)))
            return .object([.init("key", .string(fresh.1)), .init("view", Self.view(linked))])
        }
        guard records.count < Self.maximumKeys else { throw Self.refused("There are already 50 keys. Revoke one you no longer use first.") }
        let (made, secret) = try newRecord(input, agentDoor: agentDoor)
        // fix11 D17: a name revoked (or renamed away) everywhere and made again here is a change of choices: its time
        // travels, so the Mac that revoked it takes this key instead of keeping the old name blocked for good.
        let key = Self.datedRemoval(made["name"].string, in: state["cloudRemovedKeys"].elements ?? []) != nil
            ? made.setting("settingsUpdatedAt", made["createdAt"]) : made
        state = state.setting("cloudLocalRemovedNames", .array((state["cloudLocalRemovedNames"].elements ?? []).filter { $0.string != key["name"].string })).setting("keys", .array(records + [key])); try save()
        return .object([.init("key", .string(secret)), .init("view", Self.view(key))])
    }
    private func newRecord(_ input: NativeRPCValue, agentDoor: Bool) throws -> (NativeRPCValue, String) {
        let name = try Self.cleanName(input["name"]), level = try Self.level(input["level"])
        let folders = try Self.cleanFolders(input["folders"])
        let secret = Self.keyPrefix + BackendRemoteTrustStorage.base64URL(try BackendRemoteTrustStorage.random(32))
        let made = now()
        var key = NativeRPCValue.object([.init("id", .string(UUID().uuidString.lowercased())), .init("name", .string(name)), .init("level", .string(level)),
            .init("askFirst", .bool(input["askFirst"].bool != false)), .init("folders", folders),
            .init("tasks", .bool(agentDoor)), .init("hash", .string(Self.hash(secret))), .init("createdAt", .number(made)),
            // 16 Dec 2026 (Duet, item 5): keys made from now on get the short list; older keys keep the full one.
            .init("compact", .bool(true)),
            .init("lastUsedAt", .null), .init("lastApp", .null), .init("lastVia", .null),
            .init("notify", .object([.init("mode", .string("wait")), .init("url", .null), .init("secret", .null)]))])
        if input["crmOnly"].bool == true { key = key.setting("crmOnly", .bool(true)) }
        if agentDoor { key = key.setting("agentDoor", .bool(true)) }
        // fix9 C27: making a key is not a change of its choices; settingsUpdatedAt is stamped by the first real change.
        return (key, secret)
    }
    func confirmAgentDoor(_ request: NativeRPCValue) throws -> [String] {
        let id = try BackendConnectedAgentKeyPolicy.confirmedAgentDoorID(request)
        return try setEverythingHootCan(id: id, on: request["agentDoor"])
    }
    /// 26 Dec: "Everything Hoot can do", one switch. On sets everything a key needs to stand in for Hoot in one write:
    /// Full control, no Ask first, tasks, every folder and the door mark. Off takes only the mark away.
    /// Answers what really changed.
    @discardableResult
    public func setEverythingHootCan(id: String, on: NativeRPCValue) throws -> [String] {
        guard let on = on.bool else { throw Self.refused("Choose on or off.") }
        ready()
        let matches = records.filter { $0["id"].string == id }
        guard matches.count == 1, let key = matches.first,
              records.filter({ $0["hash"] == key["hash"] }).count == 1, key["crmOnly"].bool != true else {
            throw Self.refused("Choose one live key of a connected AI app.")
        }
        var next = key, changed: [String] = []
        func set(_ field: String, _ value: NativeRPCValue, unless already: Bool) {
            guard !already else { return }
            next = next.setting(field, value); changed.append(field)
        }
        if on {
            set("level", .string("full"), unless: key["level"].string == "full")
            set("askFirst", .bool(false), unless: key["askFirst"].bool == false)
            set("tasks", .bool(true), unless: key["tasks"].bool == true)
            set("folders", .null, unless: key["folders"].isNullish)
            set("agentDoor", .bool(true), unless: key["agentDoor"].bool == true)
        } else if key["agentDoor"].bool == true {
            next = key.removing("agentDoor"); changed = ["agentDoor"]
        }
        guard !changed.isEmpty else { return [] }
        _ = try change(id) { _ in next }
        return changed
    }
    /// The keys that stand in for Hoot now, by the caller's own rule (`standsInForHoot`): the mark alone is not enough.
    public func idsStandingInForHoot() -> Set<String> {
        ready()
        return Set(records.filter {
            $0["agentDoor"].bool == true && $0["level"].string == "full" && $0["askFirst"].bool == false
                && $0["folders"].isNullish && $0["crmOnly"].bool != true
        }.compactMap { $0["id"].string })
    }

    public func rename(id: String, name: NativeRPCValue) throws -> NativeRPCValue {
        let chosen = try Self.cleanName(name)
        ready(); let old = records.first { $0["id"].string == id }?["name"].string
        guard let old, old != chosen else { return try change(id) { $0.setting("name", .string(chosen)) } }
        // fix9 C32: a renamed key's old name is gone on purpose, like a revoked one, so the other Mac's copy of the
        // old name never comes back here as a dead key; the new name is wanted again.
        // fix11 D17: the old name is kept with its time and marked renamed. It is never sent as a removal (that would
        // revoke the other Mac's working key); the key carries its old name instead, so the other Mac renames its own
        // key in place and keeps its credential, and a key made with the old name after this time comes back.
        let removed = state["cloudLocalRemovedNames"].elements ?? []
        let before = state
        let gone = (state["cloudRemovedKeys"].elements ?? []).filter { $0["name"].string != old } + [Self.renamedEntry(old, at: now())]
        state = state.setting("cloudLocalRemovedNames", .array(removed.filter { $0.string != chosen } + (removed.contains(.string(old)) ? [] : [.string(old)])))
            .setting("cloudRemovedKeys", .array(Array(gone.suffix(Self.maximumRemovedKeys))))
        do { return try change(id) { $0.setting("name", .string(chosen)).setting("renamedFrom", .string(old)) } } catch { state = before; throw error }
    }
    public func setLevel(id: String, level: NativeRPCValue) throws -> NativeRPCValue { let level = try Self.level(level); return try change(id) { $0.setting("level", .string(level)) } }
    public func setAskFirst(id: String, askFirst: NativeRPCValue) throws -> NativeRPCValue {
        try change(id) {
            guard $0["crmOnly"].bool != true else { throw Self.refused("This integration key has its own approval rules.") }
            return $0.setting("askFirst", .bool(askFirst.bool != false))
        }
    }
    public func setCompact(id: String, on: NativeRPCValue) throws -> NativeRPCValue {
        let compact = on.bool == true
        return try change(id) { key in
            guard (key["compact"].bool == true) != compact else { return key }
            return key.setting("compact", .bool(compact))
        }
    }
    public func setFolders(id: String, folders: NativeRPCValue) throws -> NativeRPCValue { try change(id) { try $0.setting("folders", Self.cleanFolders(folders)) } }
    public func setTasks(id: String, on: NativeRPCValue) throws -> NativeRPCValue {
        try change(id) {
            guard $0["crmOnly"].bool != true else { throw Self.refused("This integration key has its own task grant.") }
            return $0.setting("tasks", .bool(on.bool == true))
        }
    }
    public func revoke(id: String) throws -> Bool {
        ready(); let next = records.filter { $0["id"].string != id }
        guard next.count != records.count else { return false }
        let removed = records.first { $0["id"].string == id }?["name"] ?? .null
        let names = (state["cloudLocalRemovedNames"].elements ?? []) + [removed]
        // fix9 join C67: a revoke inside the app (his button or an AI's tool) travels as a dated removal, so the key
        // with this name goes on every Mac; one made again later (after this time) stays.
        var gone = state["cloudRemovedKeys"].elements ?? []
        if let name = removed.string {
            gone = gone.filter { $0["name"].string != name } + [.object([.init("name", .string(name)), .init("at", .number(now()))])]
        }
        // The key's credentials are named too, so no Mac that has them goes on accepting them, not even when the name
        // is made again before that Mac hears of the revoke.
        let dead = records.filter { $0["id"].string == id }.flatMap(Self.credentials)
        let revoked = Self.revokedList((state["cloudRevokedCredentials"].elements ?? []) + dead.map { Self.revokedEntry($0, at: now()) })
        // Saved first: a file that cannot be written leaves the key in the list (it would be back after the next start),
        // and its running calls are stopped either way.
        try saveChoice(state.setting("cloudLocalRemovedNames", .array(names)).setting("cloudRemovedKeys", .array(Array(gone.suffix(Self.maximumRemovedKeys))))
            .setting("cloudRevokedCredentials", revoked).setting("keys", .array(next)))
        return true
    }
    /// Revoking a key or switching the internet address: memory follows the file, never the other way round. When the
    /// file cannot be written the choice is refused with the reason, and the calls it was meant to stop are still stopped.
    private func saveChoice(_ next: NativeRPCValue) throws {
        let wasUnread = unread
        do { try save(replacing: next) } catch {
            unread = wasUnread; dirty = true
            let ids = Set((next["keys"].elements ?? []).compactMap { $0["id"].string })
            for listener in authorityListeners.values { listener(ids, next["internet"].bool == true) }
            throw error
        }
    }
    /// How many dated removals a Mac keeps and sends (the oldest go first).
    static let maximumRemovedKeys = 200
    public func setInternet(_ on: NativeRPCValue) throws -> Bool { ready(); try saveChoice(state.setting("internet", .bool(on.bool == true))); return on.bool == true }
    public func setPort(_ port: Int) throws { ready(); guard (1...65535).contains(port), state["port"].number != Double(port) else { return }; state = state.setting("port", .number(Double(port))); try save(announce: false, byPerson: false) }
    public func setNotify(id: String, input: NativeRPCValue) throws -> NativeRPCValue {
        guard let mode = input["mode"].string, ["off", "wait", "webhook"].contains(mode) else { throw Self.refused("Choose how this app hears about its sessions: off, waiting, or a webhook.") }
        var minted: String?
        let view = try change(id) { key in
            var notify = key["notify"].setting("mode", .string(mode))
            if mode == "webhook" {
                let supplied = input["url"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = supplied.flatMap({ $0.isEmpty ? nil : $0 }) ?? notify["url"].string else { throw Self.refused("Give the web address to post notifications to.") }
                if let problem = Self.webhookURLProblem(url) { throw Self.refused(problem) }
                let secret: String
                if let existing = notify["secret"].string { secret = existing }
                else { secret = try Self.newWebhookSecret(); minted = secret }
                notify = notify.setting("url", .string(url)).setting("secret", .string(secret))
            }
            return key.setting("notify", notify)
        }
        return .object([.init("view", view), .init("secret", minted.map(NativeRPCValue.string) ?? .null)])
    }
    public func rotateWebhookSecret(id: String) throws -> NativeRPCValue {
        let secret = try Self.newWebhookSecret()
        let view = try change(id) { $0.setting("notify", $0["notify"].setting("secret", .string(secret))) }
        return .object([.init("view", view), .init("secret", .string(secret))])
    }
    public func notifySettings(id: String) -> NativeRPCValue? { ready(); return records.first { $0["id"].string == id }?["notify"] }
    public func match(_ offered: String?) -> NativeRPCValue? {
        ready(); guard let offered, offered.hasPrefix(Self.keyPrefix) else { return nil }
        let digest = Data(SHA256.hash(data: Data(offered.utf8)))
        var found: NativeRPCValue?
        for key in records {
            for hash in [key["hash"].string ?? ""] + Self.arrivedHashes(key) {
                let matches = BackendRemoteTrustStorage.equal(digest, Self.unhex(hash))
                if matches && found == nil { found = key }
            }
        }
        return found.map(Self.view)
    }
    nonisolated func permitsLeadDelivery(id: String) -> Bool {
        guard let key = arrivalState.read()["keys"].elements?.first(where: { $0["id"].string == id }),
              key["crmOnly"].bool != true else { return false }
        let caller = BackendDeckCoreSecurityCaller(kind: .key, tiers: Self.tiersFor(key["level"].string ?? "look"),
            keyID: id, askFirst: key["askFirst"].bool, folders: key["folders"].elements?.compactMap(\.string),
            agentDoor: key["agentDoor"].bool == true)
        return BackendMCPTool.permitsAgentDoorBranch(caller)
    }

    public func caller(id: String, nameAtArrival: String) -> BackendDeckCoreSecurityCaller {
        caller(id: id, nameAtArrival: nameAtArrival, via: nil)
    }
    public func caller(id: String, nameAtArrival: String, via: String?) -> BackendDeckCoreSecurityCaller {
        guard via == nil || via == "internet" || via == "this-mac" else {
            return .init(kind: .key, tiers: [], keyID: id, keyName: nameAtArrival)
        }
        ready()
        guard let key = records.first(where: { $0["id"].string == id }) else {
            return .init(kind: .key, tiers: [], keyID: id, keyName: nameAtArrival)
        }
        let commit = arrivalState.commit(id: id, internet: via == "internet")
        // A CRM-only key's grant lists crm_task alone (BackendDeckCoreSecurityCallers.crmOnlyTools); crm_task changes
        // tasks, so that key works at the task level whatever level it was saved with, and never asks first.
        if key["crmOnly"].bool == true {
            return .init(kind: .key, tiers: [.read, .act], keyID: id, keyName: key["name"].string, askFirst: false, tasks: true,
                         folders: key["folders"].elements?.compactMap(\.string), arrivalCommit: commit, compactList: key["compact"].bool == true)
        }
        let level = key["level"].string ?? "look", folders = key["folders"].elements?.compactMap(\.string)
        return .init(kind: .key, tiers: Self.tiersFor(level), keyID: id, keyName: key["name"].string,
                     askFirst: key["askFirst"].bool, tasks: key["tasks"].bool == true, folders: folders,
                     arrivalCommit: commit, compactList: key["compact"].bool == true, agentDoor: key["agentDoor"].bool == true)
    }
    public func noteUsed(id: String, via: String, app: String?) {
        ready(); let at = now(); let label = Self.cleanAppLabel(app)
        var changed = false
        let next = records.map { key -> NativeRPCValue in
            guard key["id"].string == id else { return key }
            changed = (label != nil && label != key["lastApp"].string) || via != key["lastVia"].string
            return key.setting("lastUsedAt", .number(at)).setting("lastVia", .string(via)).setting("lastApp", label.map(NativeRPCValue.string) ?? key["lastApp"])
        }
        state = state.setting("keys", .array(next)); dirty = true
        guard changed || at - lastFlush >= 60_000 else { return }
        do { try save(byPerson: false) } catch { dirty = true }
    }
    public func flush() throws { ready(); if dirty { try save(announce: false, byPerson: false) } }
    public func onChange(_ listener: @escaping @Sendable () -> Void) -> UUID { let id = UUID(); listeners[id] = listener; return id }
    public func removeObserver(_ id: UUID) { listeners[id] = nil; authorityListeners[id] = nil }
    /// Internal door watcher receives a snapshot synchronously after the durable change.
    public func onAuthorityChange(_ listener: @escaping @Sendable (Set<String>, Bool) -> Void) -> UUID { let id = UUID(); authorityListeners[id] = listener; return id }
    private func change(_ id: String, _ edit: (NativeRPCValue) throws -> NativeRPCValue) throws -> NativeRPCValue {
        ready(); guard let index = records.firstIndex(where: { $0["id"].string == id }) else { throw Self.refused("That key no longer exists. It may have been revoked.") }
        let previous = state, wasUnread = unread
        var next = records; next[index] = try edit(next[index])
        if next[index] == records[index] { return Self.view(next[index]) }
        // A new signing secret is a change too: it travels (31 Dec), and the newer one wins.
        if Self.portableChoices(next[index]) != Self.portableChoices(records[index]) || next[index]["notify"]["secret"] != records[index]["notify"]["secret"] {
            next[index] = next[index].setting("settingsUpdatedAt", .number(now()))
        }
        do { try save(replacing: previous.setting("keys", .array(next))) } catch {
            unread = wasUnread; dirty = true
            throw error
        }
        return Self.view(next[index])
    }
    private func save(announce: Bool = true, byPerson: Bool = true, replacing replacement: NativeRPCValue? = nil) throws {
        if unread {
            // Kept in memory only: the unread file stays as it is until the person changes a key, and then only
            // after its exact bytes are kept beside it.
            guard byPerson else { dirty = false; return }
            guard keptCopy != nil else { throw Self.refused(problem ?? DamagedFile.sentence("The access key file", copy: nil)) }
            unread = false
        }
        lastFlush = now(); dirty = false
        try BackendAccountFiles.writeAtomic(try (replacement ?? state).encodedJSON(pretty: true) + Data([10]), to: file)
        // Publish a changed grant only after durable storage, including to
        // synchronous Arrival handoffs and queued lead deliveries.
        if let replacement { state = replacement }
        if byPerson { BackendCloudPortableChanges.changed("ai-app-settings") }
        if announce {
            let ids = Set(records.compactMap { $0["id"].string })
            for listener in authorityListeners.values { listener(ids, state["internet"].bool == true) }
            for listener in listeners.values { listener() }
        }
    }
    public nonisolated static func tiersFor(_ level: String) -> Set<BackendMCPTier> {
        switch level { case "full": return [.read, .act, .alter]; case "work": return [.read, .act]; default: return [.read] }
    }
    public nonisolated static func cleanName(_ raw: NativeRPCValue) throws -> String {
        guard let text = raw.string else { throw refused("Give the key a name, such as the app it is for.") }
        let name = clean(text)
        guard !name.isEmpty else { throw refused("Give the key a name, such as the app it is for.") }
        guard name.utf16.count <= maximumName else { throw refused("Keep the name under 60 characters.") }
        return name
    }
    public nonisolated static func cleanAppLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }; let label = clean(raw); guard !label.isEmpty else { return nil }
        return label.utf16.count > 80 ? prefixUTF16(label, 79) + "…" : label
    }
    private nonisolated static func clean(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"[\x00-\x1f\x7f]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private nonisolated static func cleanFolders(_ raw: NativeRPCValue) throws -> NativeRPCValue {
        if raw.isNullish { return .null }
        guard let values = raw.elements else { throw refused("Folders must be a list.") }
        var seen: Set<String> = []; let folders = values.compactMap(\.string).filter { $0.hasPrefix("/") && seen.insert($0).inserted }
        guard folders.count <= maximumFolders else { throw refused("A key can be limited to at most 20 folders.") }
        return folders.isEmpty ? .null : .array(folders.map(NativeRPCValue.string))
    }
    private nonisolated static func level(_ raw: NativeRPCValue) throws -> String {
        guard let level = raw.string, ["look", "work", "full"].contains(level) else { throw refused("Choose what the app may do: look, work, or full control.") }; return level
    }
    public nonisolated static func webhookURLProblem(_ raw: String) -> String? {
        guard let url = URL(string: raw), let scheme = url.scheme, url.host != nil else { return "That is not a web address." }
        if url.user != nil || url.password != nil { return "Leave the user name and password out of the address." }
        if scheme.lowercased() == "https" { return nil }
        if scheme.lowercased() == "http", ["localhost", "127.0.0.1", "[::1]", "::1"].contains(url.host?.lowercased() ?? "") { return nil }
        return "Use an https:// address. Plain http:// is only allowed to this Mac (localhost)."
    }
    private nonisolated static func storedKey(_ raw: NativeRPCValue) -> NativeRPCValue? {
        guard let id = raw["id"].string, !id.isEmpty, let hash = raw["hash"].string,
              hash.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              let level = try? level(raw["level"]), let name = try? cleanName(raw["name"]), let folders = try? cleanFolders(raw["folders"]) else { return nil }
        let n = raw["notify"]
        let url = n["url"].string.flatMap { webhookURLProblem($0) == nil ? $0 : nil }
        let secret = n["secret"].string.flatMap { $0.hasPrefix("whsec_") ? $0 : nil }
        var mode = ["off", "webhook"].contains(n["mode"].string ?? "") ? n["mode"].string! : "wait"
        if mode == "webhook" && (url == nil || secret == nil) { mode = "wait" }
        var key = NativeRPCValue.object([.init("id", .string(id)), .init("name", .string(name)), .init("level", .string(level)),
            .init("hash", .string(hash)), .init("folders", folders), .init("askFirst", .bool(raw["askFirst"].bool != false)), .init("tasks", .bool(raw["tasks"].bool == true)),
            .init("createdAt", .number(raw["createdAt"].number ?? 0)), .init("lastUsedAt", raw["lastUsedAt"].number.map(NativeRPCValue.number) ?? .null),
            .init("lastApp", cleanAppLabel(raw["lastApp"].string).map(NativeRPCValue.string) ?? .null),
            .init("lastVia", ["this-mac", "internet"].contains(raw["lastVia"].string ?? "") ? raw["lastVia"] : .null),
            .init("notify", .object([.init("mode", .string(mode)), .init("url", url.map(NativeRPCValue.string) ?? .null), .init("secret", secret.map(NativeRPCValue.string) ?? .null)]))])
        if let at = raw["settingsUpdatedAt"].number, at.isFinite, at >= 0 { key = key.setting("settingsUpdatedAt", .number(at)) }
        if raw["crmOnly"].bool == true { key = key.setting("crmOnly", .bool(true)) }
        if raw["cloudAwaitingLink"].bool == true { key = key.setting("cloudAwaitingLink", .bool(true)) }
        let more = arrivedHashes(raw).filter { isHash($0) && $0 != hash }
        if !more.isEmpty { key = key.setting("alsoHashes", .array(more.map(NativeRPCValue.string))) }
        if raw["cloudArrived"].bool == true { key = key.setting("cloudArrived", .bool(true)) }
        if raw["compact"].bool == true { key = key.setting("compact", .bool(true)) }
        if raw["agentDoor"].bool == true { key = key.setting("agentDoor", .bool(true)) }
        if let was = try? cleanName(raw["renamedFrom"]) { key = key.setting("renamedFrom", .string(was)) }
        return key
    }
    private nonisolated static func view(_ key: NativeRPCValue) -> NativeRPCValue {
        // fix9 C35/C65: a key whose settings came from another Mac has no secret here yet; the list says so plainly.
        // The mark is added only then (fix9 join): every other key keeps the released view byte for byte.
        let shown = key.removing("hash").removing("alsoHashes").removing("cloudArrived").removing("agentDoor").removing("cloudAwaitingLink").removing("settingsUpdatedAt").removing("renamedFrom").setting("crmOnly", .bool(key["crmOnly"].bool == true))
        return (key["cloudAwaitingLink"].bool == true ? shown.setting("waitingForKeyHere", .bool(true)) : shown)
            .setting("grantedScopes", .array(BackendTAGAccessScope.grantedScopes(key).map(NativeRPCValue.string)))
            .setting("notify", key["notify"].removing("secret").setting("hasSecret", .bool(key["notify"]["secret"].string != nil)))
    }
    private nonisolated static func hash(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private nonisolated static func unhex(_ text: String) -> Data { var bytes: [UInt8] = []; var at = text.startIndex; while at < text.endIndex { let end = text.index(at, offsetBy: 2, limitedBy: text.endIndex) ?? text.endIndex; if let byte = UInt8(text[at..<end], radix: 16) { bytes.append(byte) }; at = end }; return Data(bytes) }
    private nonisolated static func refused(_ message: String) -> NativeRPCError { .init(code: "key-refused", message: message) }
    private nonisolated static func newWebhookSecret() throws -> String {
        "whsec_" + (try BackendRemoteTrustStorage.random(32)).base64EncodedString()
    }
    private nonisolated static func portableChoices(_ key: NativeRPCValue) -> NativeRPCValue {
        .object(["name", "level", "askFirst", "compact", "tasks", "agentDoor", "folders", "crmOnly"].map { .init($0, key[$0]) })
            .setting("notify", key["notify"].removing("secret"))
    }
    // MARK: one key on all his Macs (30 Dec)

    /// How many credentials one key accepts, and how many revoked ones are remembered (the oldest go first).
    static let maximumCredentials = 50, maximumRevoked = 500
    private nonisolated static func isHash(_ text: String) -> Bool { text.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil }
    private nonisolated static func arrivedHashes(_ key: NativeRPCValue) -> [String] { (key["alsoHashes"].elements ?? []).compactMap(\.string) }
    /// What this key accepts: the credential made here and those of the same key on his other Macs. The secret itself is
    /// never stored on any Mac, only this one-way digest of it. A key that still waits for its credential has none.
    private nonisolated static func credentials(_ key: NativeRPCValue) -> [String] {
        key["cloudAwaitingLink"].bool == true ? [] : [key["hash"].string].compactMap { $0 } + arrivedHashes(key)
    }
    private nonisolated static func holding(_ key: NativeRPCValue, _ credentials: [String]) -> NativeRPCValue {
        guard let first = credentials.first else { return key }
        let more = credentials.dropFirst().sorted()
        let next = key.setting("hash", .string(first)).removing("cloudAwaitingLink").removing("alsoHashes")
        return more.isEmpty ? next : next.setting("alsoHashes", .array(more.map(NativeRPCValue.string)))
    }
    private nonisolated static func revokedEntry(_ hash: String, at: Double) -> NativeRPCValue {
        .object([.init("hash", .string(hash)), .init("at", .number(at))])
    }
    /// Each revoked credential once, with its earliest time, in one order: two Macs that know the same say the same.
    private nonisolated static func revokedList(_ entries: [NativeRPCValue]) -> NativeRPCValue {
        var first: [String: Double] = [:]
        for entry in entries {
            guard let hash = entry["hash"].string, isHash(hash), let at = entry["at"].number, at.isFinite, at >= 0 else { continue }
            first[hash] = min(first[hash] ?? at, at)
        }
        return .array(first.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.suffix(maximumRevoked).map { revokedEntry($0.key, at: $0.value) })
    }

    /// The keys as they travel, sealed like his passwords: names, choices and credential digests, so a key made on one
    /// Mac works on the others. 31 Dec: with it goes the secret that signs its notifications: the service that hears them knows
    /// one secret, so those of his other Macs were refused there. This Mac's link stays with this owner.
    public func cloudSettingsBytes(home: String) throws -> Data {
        ready(); guard !unread else { throw CloudFailure.unavailable }
        // fix9 C33/C66: two keys with one name (the app allows it) send the one changed last; neither stops the others.
        var newest: [String: NativeRPCValue] = [:]
        for key in records {
            guard let name = try? Self.cleanName(key["name"]) else { continue }
            if let held = newest[name], Self.clock(held) >= Self.clock(key) { continue }
            newest[name] = key
        }
        let rows = newest.values.map { key -> NativeRPCValue in
            var row = NativeRPCValue.object(["name", "level", "askFirst", "compact", "tasks", "agentDoor", "folders", "crmOnly"].map { .init($0, key[$0]) })
            for flag in ["askFirst", "compact", "tasks", "agentDoor", "crmOnly"] { row = row.setting(flag, .bool(key[flag].bool == true)) }
            // fix9 C66: a door mark whose rules no longer hold (Ask first or tasks changed since) grants nothing; it is
            // sent as off, so the receiving Mac never refuses the whole list over it.
            if !Self.doorRulesHold(key) { row = row.setting("agentDoor", .bool(false)) }
            if let folders = row["folders"].elements {
                row = row.setting("folders", .array(folders.map { .string(BackendCloudPortableIntent.export($0.string ?? "", home: home)) }))
            }
            row = row.setting("notify", key["notify"].removing("secret").removing("hasSecret"))
            // fix11 D17: a renamed key says its old name, so the other Mac renames its own key in place.
            if let was = key["renamedFrom"].string { row = row.setting("was", .string(was)) }
            // fix9 C27: only a change to a key's choices carries a time; a key that was only made carries 0, so making a
            // key never rewrites another Mac's working key of the same name.
            return row.setting("at", .number(Self.editedAt(key)))
        }
        // fix9 join C67: dated removals, for names no key here holds now.
        let removals = (state["cloudRemovedKeys"].elements ?? []).compactMap { entry -> NativeRPCValue? in
            guard let name = entry["name"].string, newest[name] == nil, let at = entry["at"].number, entry["renamed"].bool != true else { return nil }
            return .object([.init("name", .string(name)), .init("removedAt", .number(at))])
        }
        // 30 Dec: the credentials travel as one entry of their own. A version that does not know it sets that entry aside
        // and takes the rest, as it does with any row it cannot read.
        let held = newest.sorted { $0.key < $1.key }.compactMap { name, key -> NativeRPCValue? in
            let hashes = Self.credentials(key).sorted()
            guard !hashes.isEmpty else { return nil }
            let entry = NativeRPCValue.object([.init("name", .string(name)), .init("hashes", .array(hashes.map(NativeRPCValue.string)))])
            return key["notify"]["secret"].string.map { entry.setting("signing", .string($0)) } ?? entry
        }
        let revoked = Self.revokedList(state["cloudRevokedCredentials"].elements ?? [])
        let carried = held.isEmpty && revoked.elements?.isEmpty != false ? []
            : [NativeRPCValue.object([.init("credentials", .array(held)), .init("revoked", revoked)])]
        return try NativeRPCValue.array(rows.sorted { ($0["name"].string ?? "") < ($1["name"].string ?? "") }
            + removals.sorted { ($0["name"].string ?? "") < ($1["name"].string ?? "") } + carried).encodedJSON()
    }
    /// One actor transaction. A local key with that name keeps its credential and newer choices.
    public func cloudSettingsApply(_ bytes: Data, home: String, requiringWriter: @Sendable () throws -> Void = {}) throws -> CloudApplyStatus {
        try requiringWriter()
        ready(); guard !unread, let entries = try NativeRPCValue.parseJSON(bytes).elements else { throw CloudFailure.invalidRequest }
        let carried = entries.filter(Self.isCarried), rows = entries.filter { !Self.isCarried($0) }
        // Keys and dated removals travel in one list, each with its own limit. Counted together, a Mac with about fifty
        // revoked names sent a list that no other Mac applied any more.
        let dated = rows.filter { $0["removedAt"].number != nil }.count
        guard dated <= Self.maximumRemovedKeys, rows.count - dated <= Self.maximumKeys else { throw CloudFailure.invalidRequest }
        var seen = Set<String>(), incoming: [NativeRPCValue] = [], setAside = 0
        var removals: [(name: String, at: Double)] = []
        for row in rows {
            // fix9 join C67: a dated removal from another Mac.
            if let at = row["removedAt"].number {
                guard at.isFinite, at >= 0, let name = try? Self.cleanName(row["name"]) else { setAside += 1; continue }
                removals.append((name, at)); continue
            }
            // fix9 C66: one row this Mac cannot take is set aside by itself (counted, never named); the rest apply.
            guard let mapped = Self.incomingRow(row, home: home), let name = mapped["name"].string, seen.insert(name).inserted else { setAside += 1; continue }
            incoming.append(mapped)
        }
        if setAside > 0 { CloudSyncDiagnostics.shared.info("AI-app keys: \(setAside) arriving key setting(s) could not be used here and were left out; the others apply") }
        var next = records, changed = false, kept = setAside > 0
        var offers: [String: [String]] = [:], signing: [String: String] = [:]
        for entry in carried.flatMap({ $0["credentials"].elements ?? [] }) {
            guard let name = try? Self.cleanName(entry["name"]) else { continue }
            offers[name, default: []] += (entry["hashes"].elements ?? []).compactMap(\.string).filter(Self.isHash).prefix(Self.maximumCredentials)
            if let secret = entry["signing"].string, secret.hasPrefix("whsec_"), secret.utf8.count <= 128 { signing[name] = secret }
        }
        // A credential revoked on any Mac is dead here first of all, whatever else this list says.
        var revoked = Self.revokedList((state["cloudRevokedCredentials"].elements ?? []) + carried.flatMap { $0["revoked"].elements ?? [] })
        let dead = Set((revoked.elements ?? []).compactMap { $0["hash"].string })
        var emptied = Set<String>(), deadNames = Set<String>()
        for index in next.indices {
            let held = Self.credentials(next[index]), left = held.filter { !dead.contains($0) }
            guard left.count != held.count else { continue }
            // A new id: whatever still runs under the revoked credential ends with this save, as with a revoke here.
            let id = UUID().uuidString.lowercased()
            if left.isEmpty {
                next[index] = next[index].setting("hash", .string(try Self.unusedHash())).removing("alsoHashes").setting("cloudAwaitingLink", .bool(true))
                emptied.insert(id)
            } else { next[index] = Self.holding(next[index], left) }
            next[index] = next[index].setting("id", .string(id)); changed = true
        }
        /// The same key's credentials from the other Mac are accepted here too; one that belongs to another key is not.
        func adopt(_ key: NativeRPCValue, at index: Int, _ offered: [String]) -> NativeRPCValue {
            let held = Self.credentials(key)
            let elsewhere = Set(next.indices.filter { $0 != index }.flatMap { Self.credentials(next[$0]) })
            let fresh = Array(Set(offered).subtracting(held).subtracting(dead))
            let taken = fresh.filter { !elsewhere.contains($0) }.sorted().prefix(max(0, Self.maximumCredentials - held.count))
            if taken.count != fresh.count { kept = true }
            guard !taken.isEmpty else { return key }
            let grown = Self.holding(key, held + taken)
            return held.isEmpty ? grown.setting("cloudArrived", .bool(true)) : grown
        }
        var removedNames = state["cloudLocalRemovedNames"].elements ?? [], gone = state["cloudRemovedKeys"].elements ?? []
        var removalsChanged = false
        for row in incoming {
            let name = row["name"].string!, offered = offers[name] ?? []
            // Every credential this key had was revoked: an edit made on a Mac that had not heard of it brings nothing back.
            if !offered.isEmpty, dead.isSuperset(of: offered),
               !next.contains(where: { $0["name"].string == name && !Self.credentials($0).isEmpty }) {
                deadNames.insert(name); kept = true; continue
            }
            if removedNames.contains(.string(name)) {
                // fix11 D17: removed (or renamed away) here. A key of that name made or changed on another Mac after
                // this Mac's dated removal is wanted again: it is taken and the name is no longer blocked. Without a
                // dated removal (older files) the name stays blocked, as before.
                guard let removedAt = Self.datedRemoval(name, in: gone), (row["at"].number ?? 0) > removedAt else { kept = true; continue }
                removedNames.removeAll { $0 == .string(name) }; gone.removeAll { $0["name"].string == name }; removalsChanged = true
            }
            let matches = next.indices.filter { next[$0]["name"].string == name }
            let was = row["was"].string
            let olds = was.map { old in next.indices.filter { next[$0]["name"].string == old } } ?? []
            // fix9 C33: two local keys with this name: which one is meant cannot be known, so both stay as they are.
            guard matches.count <= 1 else { kept = true; continue }
            let rowAt = row["at"].number ?? 0
            let renameTarget: Int? = {
                guard matches.isEmpty, let was, was != name, olds.count == 1, !incoming.contains(where: { $0["name"].string == was }) else { return nil }
                return olds[0]
            }()
            // The same credential under the old name: it is that very key, whenever it reached this Mac.
            let sameKey = renameTarget.map { !Set(Self.credentials(next[$0])).isDisjoint(with: offered) } ?? false
            if let old = renameTarget, !sameKey, Self.clock(next[old]) > rowAt, Self.editedAt(next[old]) <= rowAt {
                // fix11 D17 (review): a key of the old name made here after that rename is another key: it keeps the
                // name chosen here, and its making time travels, so the renaming Mac takes it instead of blocking it.
                next[old] = next[old].setting("settingsUpdatedAt", .number(Self.clock(next[old]))); changed = true
            }
            var key: NativeRPCValue
            let index: Int
            if let found = matches.first {
                index = found; key = next[found]
                let localAt = Self.editedAt(key)
                if localAt > (row["at"].number ?? 0) {
                    kept = true
                    let held = adopt(key, at: index, offered)
                    if held != key { next[index] = held; changed = true }
                    continue
                }
                if localAt == (row["at"].number ?? 0) {
                    // fix9 C27: keys that were only made (or older files with no edit clock) both count 0 here, so a key
                    // made on another Mac never rewrites a working key of this Mac; only a later change of its choices does.
                    if Self.differs(key, row) { kept = true; continue }
                    // 30 Dec, joined test run: the same choices of the same time. Only a credential can be new here; the
                    // choices are not written again (a missing "off" or an edit time of 0 is no change).
                    if was == key["renamedFrom"].string {
                        let held = adopt(key, at: index, offered)
                        if held != key { next[index] = held; changed = true }
                        continue
                    }
                }
            } else if let old = renameTarget, let was, Self.clock(next[old]) <= rowAt || (sameKey && Self.editedAt(next[old]) <= rowAt) {
                // fix11 D17: renamed on another Mac: this Mac's key of the old name (made or changed before the
                // rename) takes the new name in place and keeps its own credential; the old name is kept here as
                // renamed, with the rename's time.
                index = old; key = next[index]
                if !removedNames.contains(.string(was)) { removedNames.append(.string(was)) }
                gone = gone.filter { $0["name"].string != was } + [Self.renamedEntry(was, at: rowAt)]
                removalsChanged = true
            } else {
                guard next.count < Self.maximumKeys else { throw CloudFailure.invalidRequest }
                index = next.count; key = try newRecord(row, agentDoor: row["agentDoor"].bool == true).0.setting("cloudAwaitingLink", .bool(true))
                next.append(key)
            }
            for field in ["name", "level", "askFirst", "compact", "tasks", "agentDoor", "folders", "crmOnly"] { key = key.setting(field, row[field]) }
            var notify = row["notify"]
            if let secret = signing[name] ?? key["notify"]["secret"].string { notify = notify.setting("secret", .string(secret)) }
            else if notify["mode"].string == "webhook" {
                notify = notify.setting("secret", .string(try Self.newWebhookSecret()))
            }

            key = key.setting("notify", notify).setting("settingsUpdatedAt", row["at"])
            key = was.map { key.setting("renamedFrom", .string($0)) } ?? key.removing("renamedFrom")
            key = adopt(key, at: index, offered)
            if key != next[index] { next[index] = key; changed = true }
            if index >= records.count { changed = true }
        }
        // A key whose every credential was revoked and that the other Mac no longer has is gone here too.
        next.removeAll { key in
            guard let id = key["id"].string, emptied.contains(id), key["cloudAwaitingLink"].bool == true, let name = key["name"].string else { return false }
            return deadNames.contains(name) || !incoming.contains { $0["name"].string == name }
        }
        // fix9 join C67: a key revoked on another Mac goes here too, unless it was made or changed here after that.
        for removal in removals where !incoming.contains(where: { $0["name"].string == removal.name }) {
            let matches = next.filter { $0["name"].string == removal.name }
            let newer = next.indices.filter { next[$0]["name"].string == removal.name && Self.clock(next[$0]) > removal.at }
            if !newer.isEmpty {
                // fix11 D17: made here after that revoke: the making time travels with it, so the revoking Mac takes it.
                for index in newer where Self.editedAt(next[index]) <= removal.at {
                    next[index] = next[index].setting("settingsUpdatedAt", .number(Self.clock(next[index]))); changed = true
                }
                continue
            }
            if !matches.isEmpty {
                next.removeAll { $0["name"].string == removal.name }; changed = true
                revoked = Self.revokedList((revoked.elements ?? []) + matches.flatMap(Self.credentials).map { Self.revokedEntry($0, at: removal.at) })
            }
            let known = gone.first { $0["name"].string == removal.name }?["at"].number ?? -1
            if known < removal.at {
                gone = gone.filter { $0["name"].string != removal.name } + [.object([.init("name", .string(removal.name)), .init("at", .number(removal.at))])]
                removalsChanged = true
            }
            if !removedNames.contains(.string(removal.name)) { removedNames.append(.string(removal.name)); removalsChanged = true }
        }
        if revoked != Self.revokedList(state["cloudRevokedCredentials"].elements ?? []) { removalsChanged = true }
        if changed || removalsChanged { try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try requiringWriter()
            try save(replacing: state.setting("keys", .array(next)).setting("cloudLocalRemovedNames", .array(removedNames))
                .setting("cloudRemovedKeys", .array(Array(gone.suffix(Self.maximumRemovedKeys))))
                .setting("cloudRevokedCredentials", revoked))
        } }
        return kept ? .keptBoth : changed ? .applied : .alreadyPresent
    }
    public func cloudSettingsVerify(_ bytes: Data, home: String) throws -> Bool {
        guard let wanted = try NativeRPCValue.parseJSON(bytes).elements,
            let actual = try NativeRPCValue.parseJSON(cloudSettingsBytes(home: home)).elements else { return false }
        let held = Set(records.flatMap(Self.credentials))
        let dead = Set((state["cloudRevokedCredentials"].elements ?? []).compactMap { $0["hash"].string })
        return wanted.allSatisfy { row in
            // Settled: every credential is accepted here or revoked, and no revoked one is accepted.
            if Self.isCarried(row) {
                let offered = (row["credentials"].elements ?? []).flatMap { ($0["hashes"].elements ?? []).compactMap(\.string) }
                let gone = (row["revoked"].elements ?? []).compactMap { $0["hash"].string }
                return offered.allSatisfy { held.contains($0) || dead.contains($0) } && held.isDisjoint(with: gone)
            }
            // fix9 join C67: a removal is settled when no key of that name older than it is here.
            if let at = row["removedAt"].number {
                return !records.contains { $0["name"] == row["name"] && Self.clock($0) <= at }
            }
            guard let here = actual.first(where: { $0["name"] == row["name"] }) else { return false }
            return (here["at"].number ?? 0) > (row["at"].number ?? 0) || here == row
        }
    }
    /// The one entry of the travelling list that is no key: credentials by name, and the revoked ones.
    private nonisolated static func isCarried(_ row: NativeRPCValue) -> Bool {
        row["name"].isNullish && (row["credentials"].elements != nil || row["revoked"].elements != nil)
    }
    /// The digest of a secret nobody has.
    private nonisolated static func unusedHash() throws -> String {
        hash(keyPrefix + BackendRemoteTrustStorage.base64URL(try BackendRemoteTrustStorage.random(32)))
    }
    /// The agent door grants only on an unrestricted full-control key with tasks on and Ask first off.
    private nonisolated static func doorRulesHold(_ key: NativeRPCValue) -> Bool {
        key["level"].string == "full" && key["askFirst"].bool == false && key["folders"].isNullish
            && key["tasks"].bool == true && key["crmOnly"].bool != true
    }
    /// When this key's choices were last changed by a person: 0 for a key that was only made (or an older file with no
    /// edit clock), so creation alone never outranks another Mac's key of the same name.
    private nonisolated static func editedAt(_ key: NativeRPCValue) -> Double {
        guard let at = key["settingsUpdatedAt"].number, at.isFinite, at > 0 else { return 0 }
        return at
    }
    private nonisolated static func clock(_ key: NativeRPCValue) -> Double {
        max(editedAt(key), key["createdAt"].number ?? 0)
    }
    /// fix11 D17: when this Mac removed (revoked or renamed away) a name, from its dated list; nil when not dated.
    private nonisolated static func datedRemoval(_ name: String?, in gone: [NativeRPCValue]) -> Double? {
        guard let name else { return nil }
        return gone.first { $0["name"].string == name }?["at"].number
    }
    /// A renamed-away name: dated so a key made with it later outranks it, never sent as a removal.
    private nonisolated static func renamedEntry(_ name: String, at: Double) -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("at", .number(at)), .init("renamed", .bool(true))])
    }
    private nonisolated static func differs(_ key: NativeRPCValue, _ row: NativeRPCValue) -> Bool {
        if ["askFirst", "compact", "tasks", "agentDoor", "crmOnly"].contains(where: { (key[$0].bool == true) != (row[$0].bool == true) }) { return true }
        if key["level"] != row["level"] { return true }
        if !(key["folders"].isNullish && row["folders"].isNullish), key["folders"] != row["folders"] { return true }
        return key["notify"].removing("secret") != row["notify"]
    }
    /// One arriving row checked and mapped to this Mac, or nil when this Mac cannot use it.
    private nonisolated static func incomingRow(_ row: NativeRPCValue, home: String) -> NativeRPCValue? {
        guard let name = try? cleanName(row["name"]), let level = try? level(row["level"]),
            let at = row["at"].number, at.isFinite, at >= 0,
            let mode = row["notify"]["mode"].string, ["off", "wait", "webhook"].contains(mode),
            row["notify"]["secret"].isNullish else { return nil }
        var mapped = row.setting("name", .string(name)).setting("level", .string(level))
        if let folders = row["folders"].elements {
            mapped = mapped.setting("folders", .array(folders.map { .string(BackendCloudPortableIntent.place($0.string ?? "", home: home)) }))
        }
        guard let folders = try? cleanFolders(mapped["folders"]) else { return nil }
        mapped = mapped.setting("folders", folders)
        if let url = row["notify"]["url"].string, webhookURLProblem(url) != nil { return nil }
        guard mode != "webhook" || row["notify"]["url"].string != nil else { return nil }
        // A door mark whose rules do not hold grants nothing; it arrives as off instead of refusing the row.
        if row["agentDoor"].bool == true, !doorRulesHold(mapped) { mapped = mapped.setting("agentDoor", .bool(false)) }
        // fix11 D17: an old name that does not read is left out; the row itself still applies.
        mapped = (try? cleanName(row["was"])).map { mapped.setting("was", .string($0)) } ?? mapped.removing("was")
        return mapped
    }
    nonisolated static func prefixUTF16(_ text: String, _ maximum: Int) -> String { String(decoding: text.utf16.prefix(maximum), as: UTF16.self) }
}

/// One storage cell for the retained access-key actor. Grant handoff and every actor state
/// replacement serialize here; no actor hop, blocking lock across await or shadow revision.
private final class BackendArrivalB10KeyState: @unchecked Sendable {
  private let lock = NSLock()
  private var state: NativeRPCValue = .object([.init("v", .number(1)), .init("internet", .bool(false)),
    .init("port", .null), .init("keys", .array([]))])

  func read() -> NativeRPCValue { lock.withLock { state } }
  func replace(_ value: NativeRPCValue) { lock.withLock { state = value } }

  func commit(id: String, internet: Bool) -> BackendArrivalB10GrantCommit {
    let expected = lock.withLock { projection(id) }
    return .init { [self] operation in
      try lock.withLock {
        guard let expected, projection(id) == expected, !internet || state["internet"].bool == true else {
          throw NativeRPCError(code: "scope-changed", message: "The access key was revoked or its grant changed.")
        }
        try operation()
      }
    }
  }

  private func projection(_ id: String) -> NativeRPCValue? {
    guard let key = state["keys"].elements?.first(where: { $0["id"].string == id }) else { return nil }
    // Usage/webhook bookkeeping is not a grant change. All permission-bearing fields,
    // including the CRM restriction and the credential digest, remain bound internally.
    return .object(["id", "hash", "alsoHashes", "name", "level", "askFirst", "tasks", "folders", "crmOnly", "compact", "agentDoor"].map {
      .init($0, key[$0])
    })
  }
}
