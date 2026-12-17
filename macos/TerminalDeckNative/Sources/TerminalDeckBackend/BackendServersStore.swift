import Foundation
import TerminalDeckNativeCore

public struct BackendServersStoragePolicy: Sendable {
    public let mayRead: Bool
    public let mayWrite: Bool
    public init(mayRead: Bool, mayWrite: Bool) { self.mayRead = mayRead; self.mayWrite = mayWrite }
    func requireRead() throws { guard mayRead else { throw NativeRPCError(code: "unavailable", message: "The native server store has not been given permission to read this data root.") } }
    func requireWrite() throws { guard mayWrite else { throw NativeRPCError(code: "unavailable", message: "The native server store has not taken exclusive ownership from the existing backend.") } }
}

public enum BackendServersCredentialKind: String, Codable, Sendable { case password, key, none, sshConfig = "ssh-config" }
public struct BackendServersHostKeyRecord: Codable, Equatable, Sendable {
    public var algorithm: String
    public var fingerprint: String
    public var firstSeenAt: Double
    public init(algorithm: String, fingerprint: String, firstSeenAt: Double) { self.algorithm = algorithm; self.fingerprint = fingerprint; self.firstSeenAt = firstSeenAt }
}
public struct BackendServersStoredServer: Codable, Equatable, Sendable {
    public var id: String, name: String, address: String, username: String
    public var projectId: String?
    public var port: Int
    public var credential: BackendServersCredentialKind
    public var hostKey: BackendServersHostKeyRecord?
    public var addedAt: Double, lastConnectedAt: Double?
    public var startIn: String?
    public var drivesWindows: Bool
    public var aiKeyIDs: [String]?
    /// Added from the person's own SSH settings: ssh reads their config and
    /// key files at connect time. The app keeps only this name, never a key.
    public var sshAlias: String?
    /// Look only: nothing on this server may be changed through this app.
    public var lookOnly: Bool?
    /// Show only these apps (container names). nil = show every app.
    public var shownApps: [String]?
    public init(id: String, name: String, address: String, port: Int = 22, username: String,
                credential: BackendServersCredentialKind = .none, hostKey: BackendServersHostKeyRecord? = nil,
                addedAt: Double = 0, lastConnectedAt: Double? = nil, startIn: String? = nil, drivesWindows: Bool = true, aiKeyIDs: [String]? = nil,
                sshAlias: String? = nil, lookOnly: Bool? = nil, projectId: String? = nil) {
        self.id = id; self.name = name; self.address = address; self.port = port; self.username = username
        self.credential = credential; self.hostKey = hostKey; self.addedAt = addedAt; self.lastConnectedAt = lastConnectedAt
        self.startIn = startIn; self.drivesWindows = drivesWindows
        self.aiKeyIDs = aiKeyIDs
        self.sshAlias = sshAlias; self.lookOnly = lookOnly
        let explicit = projectId?.trimmingCharacters(in: .whitespacesAndNewlines)
        // No server name means a project by itself (11 Oct: two server names of the builder's own Mac did).
        self.projectId = explicit?.isEmpty == false ? explicit : nil
    }
    public var projectIdInferred: Bool { projectId == nil }
    public var resolvedProjectId: String { PROJProjects.resolve(projectID: projectId, folder: startIn) }
    public var isLookOnly: Bool { lookOnly == true }
    public var wireValue: NativeRPCValue {
        var value = NativeRPCValue.object([.init("projectId", .string(resolvedProjectId)), .init("id", .string(id)), .init("name", .string(name)), .init("address", .string(address)),
            .init("port", .number(Double(port))), .init("username", .string(username)), .init("credential", .string(credential.rawValue)),
            .init("hostKey", hostKey.map { .object([.init("algorithm", .string($0.algorithm)), .init("fingerprint", .string($0.fingerprint)), .init("firstSeenAt", .number($0.firstSeenAt))]) } ?? .null),
            .init("addedAt", .number(addedAt)), .init("lastConnectedAt", lastConnectedAt.map(NativeRPCValue.number) ?? .null),
            .init("startIn", startIn.map(NativeRPCValue.string) ?? .null), .init("drivesWindows", .bool(drivesWindows))])
        if projectIdInferred { value = value.setting("projectIdInferred", .bool(true)) }
        return value
    }
}
public struct BackendServersNewServer: Sendable {
    public var name: String, address: String, username: String
    public var port: Int?
    public var projectId: String?
    public init(name: String, address: String, port: Int? = nil, username: String, projectId: String? = nil) { self.name = name; self.address = address; self.port = port; self.username = username; self.projectId = projectId }
}

/// Source servers/store.ts. Construction is inert. The explicitly supplied root
/// is the servers directory, not the profile parent, and all writes are atomic.
public final class BackendServersStore: @unchecked Sendable {
    public static let fileName = "servers.json", maximumServers = 64, defaultPort = 22
    public let file: URL
    private let dataRoot: URL, policy: BackendServersStoragePolicy
    private let serverAccessEnabled: Bool
    private let arrivalCredentialOwner: BackendServersCredentials?
    private let now: @Sendable () -> Double, makeID: @Sendable () -> String
    private let lock = NSRecursiveLock()
    private var cache: [BackendServersStoredServer]?
    private var arrivalRecords = BackendArrivalB8Records()
    private var arrivalKeeper: BackendCloudVersionKeeper?
    private var arrivalScope: BackendArrivalB8OwnerScope?
    private var arrivalAccounts: [String: BackendArrivalB8Records] = [:]
    private let arrivalNotices = BackendArrivalB8Notices()
    private var denies: [String]?
    /// U1: what the last read of servers.json could not understand; `blocked` when not even a copy could be kept.
    private var problem: String?, blocked = false
    /// Why some saved servers may be missing, until the next successful write.
    public func loadProblem() -> String? { lock.withLock { _ = try? load(); return problem } }
    public convenience init(dataRoot: URL, policy: BackendServersStoragePolicy,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() }) {
        self.init(dataRoot: dataRoot, policy: policy, now: now, makeID: makeID,
                  serverAccessEnabled: BackendDockerMCPServerKeyScope.enabled)
    }
    public init(dataRoot: URL, policy: BackendServersStoragePolicy,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                makeID: @escaping @Sendable () -> String = { UUID().uuidString.lowercased() },
                serverAccessEnabled: Bool, credentialOwner: BackendServersCredentials? = nil) {
        arrivalCredentialOwner = credentialOwner
        self.dataRoot = dataRoot; self.policy = policy; self.now = now; self.makeID = makeID
        self.serverAccessEnabled = serverAccessEnabled
        file = dataRoot.appendingPathComponent(Self.fileName)
    }
    convenience init(dataRoot: URL, policy: BackendServersStoragePolicy, credentialOwner: BackendServersCredentials) {
        self.init(dataRoot: dataRoot, policy: policy, serverAccessEnabled: BackendDockerMCPServerKeyScope.enabled,
          credentialOwner: credentialOwner)
    }
    static func clean(_ text: String?, limit: Int) -> String {
        guard let text else { return "" }
        let flat = String(text.unicodeScalars.filter { $0.value >= 32 && $0.value != 127 }).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(decoding: flat.utf16.prefix(limit), as: UTF16.self)
    }
    public static func addressProblem(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "An address is needed — the name or number this server answers on." }
        if value.utf16.count > 255 { return "That address is too long to be a real one." }
        if value.contains(where: \.isWhitespace) { return "An address cannot contain a space." }
        if value.contains("@") { return "Put only the address here — the part after the @ — and the username in its own box." }
        if value.contains("/") { return "Put only the address here, with no web address around it." }
        return nil
    }
    public static func normaliseAddress(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
    }
    public static func readServers(_ raw: NativeRPCValue) -> [BackendServersStoredServer] {
        var output: [BackendServersStoredServer] = []
        for row in raw["servers"].elements ?? [] {
            guard row.fields != nil else { continue }
            let id = clean(row["id"].string, limit: 64), address = normaliseAddress(clean(row["address"].string, limit: 255))
            guard !id.isEmpty, addressProblem(address) == nil else { continue }
            let rawPort = row["port"].number ?? 22
            let port = rawPort.isFinite && rawPort.rounded() == rawPort && (1...65535).contains(rawPort) ? Int(rawPort) : 22
            let mark = clean(row["hostKey"]["fingerprint"].string, limit: 128)
            let hostKey: BackendServersHostKeyRecord? = mark.hasPrefix("SHA256:") ? .init(algorithm: clean(row["hostKey"]["algorithm"].string, limit: 64), fingerprint: mark, firstSeenAt: row["hostKey"]["firstSeenAt"].number ?? 0) : nil
            let name = clean(row["name"].string, limit: 64), folder = clean(row["startIn"].string, limit: 4096)
            output.append(.init(id: id, name: name.isEmpty ? address : name, address: address, port: port,
                username: clean(row["username"].string, limit: 64), credential: BackendServersCredentialKind(rawValue: row["credential"].string ?? "") ?? .none,
                hostKey: hostKey, addedAt: row["addedAt"].number ?? 0, lastConnectedAt: row["lastConnectedAt"].number,
                startIn: folder.isEmpty ? nil : folder, drivesWindows: row["drivesWindows"].bool != false,
                aiKeyIDs: row["aiKeyIDs"] == .missing ? nil : readAIKeyIDs(row["aiKeyIDs"]),
                sshAlias: row["sshAlias"].string.flatMap { BackendDockerMCPServerSSHConfig.validAlias($0) ? $0 : nil },
                lookOnly: row["lookOnly"].bool == true ? true : nil,
                projectId: row["projectIdInferred"].bool == true ? nil : row["projectId"].string))
            if let names = row["shownApps"].elements {
                output[output.count - 1].shownApps = BackendServersShownApps.clean(names.compactMap(\.string))
            }
        }
        return output
    }
    private func read(_ url: URL, maximum: Int) -> NativeRPCValue {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), let size = attrs[.size] as? NSNumber,
              size.intValue <= maximum, let bytes = try? Data(contentsOf: url), let raw = try? NativeRPCValue.parseJSON(bytes, maximumBytes: maximum) else { return .null }
        return raw
    }
    private func load() throws -> [BackendServersStoredServer] {
        try policy.requireRead()
        if let cache { return cache }
        let raw = read(dataRoot.appendingPathComponent("window-denies.json"), maximum: 65536)
        var ids: [String] = []
        for item in raw["denied"].elements ?? [] {
            guard let rawID = item.string else { continue }
            let id = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.utf16.count <= 200, !ids.contains(id), ids.count < 64 else { continue }
            ids.append(id)
        }
        denies = ids
        let saved = read(file, maximum: Int.max)
        if let metadata = saved["arrivalB8"].fields {
            arrivalAccounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: NativeRPCValue.object(metadata).encodedJSON())
            if let scope = arrivalScope { arrivalRecords = arrivalAccounts[scope.subject] ?? .init() }
        }
        var list = Self.readServers(saved)
        // U1: a file that does not read, or a row skipped from it, is kept as a .damaged copy before the next
        // write replaces it; without that copy nothing is written and the next read tries again.
        if FileManager.default.fileExists(atPath: file.path), (saved["servers"].elements?.count ?? -1) != list.count {
            let copy = DamagedFile.keepCopy(of: file)
            problem = DamagedFile.sentence("The saved server list", copy: copy); blocked = copy == nil
        } else { problem = nil; blocked = false }
        for index in list.indices {
            if !list[index].drivesWindows && !ids.contains(list[index].id) {
                // Backfill is best effort, exactly like applyWindowDenies. The
                // record's refusal holds even if the durable copy cannot write.
                if ids.count < 64 { ids.append(list[index].id) }
            }
            if ids.contains(list[index].id) { list[index].drivesWindows = false }
        }
        if ids != denies { try? writeDenies(ids) }
        if !blocked { cache = list }
        Self.mirrorShownApps(list); return list
    }
    private func persist(_ list: [BackendServersStoredServer]) throws {
        try BackendArrivalServerTokenWriter.withMutation { try persistInsideGate(list) }
    }
    private func persistInsideGate(_ list: [BackendServersStoredServer]) throws {
        try policy.requireWrite()
        if blocked { throw NativeRPCError(code: "servers-unreadable", message: problem ?? DamagedFile.sentence("The saved server list", copy: nil)) }
        if let scope = arrivalScope {
            try BackendArrivalB8Keep.retain(arrivalRecords, keeper: arrivalKeeper)
            arrivalAccounts[scope.subject] = arrivalRecords
        }
        let value: NativeRPCValue = .object([.init("version", .number(1)), .init("servers", .array(list.map { row in
            var value = row.wireValue
            if serverAccessEnabled { value = value.setting("aiKeyIDs", .array((row.aiKeyIDs ?? []).map(NativeRPCValue.string))) }
            if let alias = row.sshAlias { value = value.setting("sshAlias", .string(alias)) }
            if row.isLookOnly { value = value.setting("lookOnly", .bool(true)) }
            if let names = row.shownApps { value = value.setting("shownApps", .array(names.map(NativeRPCValue.string))) }
            return value
        }))])
        try BackendArrivalB8AtomicFiles.requireSettled(dataRoot)
        let bytes = try value.encodedJSON()
        if let scope = arrivalScope,
          try BackendArrivalB8Keep.head(arrivalKeeper, kind: "servers", id: "definitions", subject: scope.subject) != arrivalRecords {
            let before = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
            try BackendArrivalB8AtomicFiles.commit([.init(name: file.lastPathComponent, before: before, after: bytes)],
              directory: dataRoot, subject: scope.subject, heads: ["servers": arrivalRecords],
              applyHeads: { try arrivalB8PersistHeads($0, subject: scope.subject) })
        } else { try BackendRemoteServeSecretFile.write(directory: dataRoot, file: file, contents: bytes) }
        guard try Data(contentsOf: file) == bytes else { throw CloudFailure.checksumMismatch }
        cache = list; problem = nil
        arrivalNotices.yield("servers")
        Self.mirrorShownApps(list)
    }
    private static func mirrorShownApps(_ list: [BackendServersStoredServer]) {
        BackendServersShownApps.shared.replaceAll(Dictionary(list.map { ($0.id, $0.shownApps) }, uniquingKeysWith: { first, _ in first }))
    }
    private func writeDenies(_ ids: [String]) throws {
        try BackendArrivalServerTokenWriter.withMutation { try writeDeniesInsideGate(ids) }
    }
    private func writeDeniesInsideGate(_ ids: [String]) throws {
        try policy.requireWrite()
        try BackendRemoteServeSecretFile.write(directory: dataRoot, file: dataRoot.appendingPathComponent("window-denies.json"),
            contents: NativeRPCValue.object([.init("version", .number(1)), .init("denied", .array(ids.map(NativeRPCValue.string)))]).encodedJSON())
        denies = ids
    }
    public func list(projectId: String? = nil) throws -> [BackendServersStoredServer] { try lock.withLock { try load().filter { projectId == nil || $0.resolvedProjectId == projectId } } }
    public func get(_ id: String) throws -> BackendServersStoredServer? { try lock.withLock { try load().first { $0.id == id } } }
    public func add(_ candidate: BackendServersNewServer, creatorKeyID: String? = nil,
                    sshAlias: String? = nil, lookOnly: Bool = false) throws -> BackendServersStoredServer {
        try lock.withLock {
            let address = Self.normaliseAddress(Self.clean(candidate.address, limit: 255))
            if let issue = Self.addressProblem(address) { throw NativeRPCError.invalidArguments(issue) }
            let username = Self.clean(candidate.username, limit: 64)
            guard !username.isEmpty else { throw NativeRPCError.invalidArguments("A username is needed — the name you sign in to this server with.") }
            var list = try load()
            let name = Self.clean(candidate.name, limit: 64), port = candidate.port ?? 22
            let record = BackendServersStoredServer(id: makeID(), name: name.isEmpty ? address : name, address: address,
                port: (1...65535).contains(port) ? port : 22, username: username, addedAt: now(), drivesWindows: !lookOnly,
                aiKeyIDs: try (serverAccessEnabled ? validatedAIKeyIDs(creatorKeyID.map { [$0] } ?? []) : nil),
                sshAlias: sshAlias, lookOnly: lookOnly ? true : nil, projectId: PROJProjects.resolve(projectID: candidate.projectId, folder: nil))
            if let sshAlias {
                guard BackendDockerMCPServerSSHConfig.validAlias(sshAlias) else { throw NativeRPCError.invalidArguments("Choose one SSH settings name without spaces or symbols.") }
                guard !list.contains(where: { $0.sshAlias == sshAlias }) else { throw NativeRPCError.invalidArguments("\(sshAlias) is already added.") }
            }
            list.append(record)
            try BackendArrivalServerTokenWriter.withMutation {
                try persist(list)
                // Look only starts with window driving off; turning it on is the owner's choice.
                if lookOnly, !(denies ?? []).contains(record.id), (denies ?? []).count < 64 { try writeDenies((denies ?? []) + [record.id]) }
            }
            return record
        }
    }
    /// Cloud saved passwords (lane V): the server a saved sign-in from the person's other Mac belongs to, added
    /// under THE SAME id so the sign-in can be kept under it. Add-only: an id already here is left exactly as it
    /// is. The fields pass the same rules as a server typed by hand. Everything that is a permission of THIS Mac
    /// starts closed and never travels: no AI app key may use the server, and sessions there may not drive
    /// windows here (durably denied) until the person allows it on this Mac. Look only is kept when the other
    /// Mac had it, never lowered. Nothing calls this while Cloud is off.
    func cloudAddIfAbsent(id: String, name: String, address: String, port: Int, username: String, projectId: String?,
                          lookOnly: Bool, hostKey: (algorithm: String, fingerprint: String)?, sshAlias: String? = nil) throws {
        try lock.withLock {
            guard !id.isEmpty, id == Self.clean(id, limit: 64) else { throw NativeRPCError.invalidArguments("That server cannot be added here.") }
            var list = try load()
            guard !list.contains(where: { $0.id == id }) else { return }
            // Keys travel (15 Nov): a server that signs in through his SSH settings keeps its settings name.
            if let sshAlias {
                guard BackendDockerMCPServerSSHConfig.validAlias(sshAlias), !list.contains(where: { $0.sshAlias == sshAlias }) else {
                    throw NativeRPCError.invalidArguments("That server cannot be added here.")
                }
            }
            let address = Self.normaliseAddress(Self.clean(address, limit: 255))
            if let issue = Self.addressProblem(address) { throw NativeRPCError.invalidArguments(issue) }
            let username = Self.clean(username, limit: 64)
            guard !username.isEmpty else { throw NativeRPCError.invalidArguments("A username is needed — the name you sign in to this server with.") }
            let name = Self.clean(name, limit: 64), mark = Self.clean(hostKey?.fingerprint, limit: 128)
            let pinned: BackendServersHostKeyRecord? = mark.hasPrefix("SHA256:")
                ? .init(algorithm: Self.clean(hostKey?.algorithm, limit: 64), fingerprint: mark, firstSeenAt: now()) : nil
            let record = BackendServersStoredServer(id: id, name: name.isEmpty ? address : name, address: address,
                port: (1...65535).contains(port) ? port : Self.defaultPort, username: username, hostKey: pinned, addedAt: now(),
                drivesWindows: false, aiKeyIDs: serverAccessEnabled ? [] : nil, sshAlias: sshAlias, lookOnly: lookOnly ? true : nil,
                projectId: PROJProjects.resolve(projectID: projectId, folder: nil))
            list.append(record)
            let commit = {
                try self.persist(list)
                if !(self.denies ?? []).contains(id), (self.denies ?? []).count < 64 { try self.writeDenies((self.denies ?? []) + [id]) }
            }
            try BackendArrivalServerTokenWriter.withMutation(commit)
        }
    }
    private func update(_ id: String, _ change: (inout BackendServersStoredServer) -> Void) throws -> Bool {
        var list = try load(); guard let index = list.firstIndex(where: { $0.id == id }) else { return false }
        change(&list[index]); try persist(list); return true
    }
    private static func readAIKeyIDs(_ value: NativeRPCValue) -> [String] {
        var ids: [String] = []
        for item in value.elements ?? [] {
            guard let id = item.string, validAIKeyID(id), !ids.contains(id), ids.count < 128 else { continue }
            ids.append(id)
        }
        return ids
    }
    private static func validAIKeyID(_ id: String) -> Bool {
        !id.isEmpty && id.utf16.count <= 200 && !id.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
    private func validatedAIKeyIDs(_ ids: [String]) throws -> [String] {
        guard ids.count <= 128, ids.allSatisfy(Self.validAIKeyID) else { throw NativeRPCError.invalidArguments("Choose valid AI app key IDs for this server.") }
        return Array(Set(ids)).sorted()
    }
    /// Call only from the owner UI or the shared core's approved scope handler.
    public func setAIKeyAccess(_ id: String, keyIDs: [String]) throws -> Bool {
        try lock.withLock { let ids = try validatedAIKeyIDs(keyIDs); return try update(id) { $0.aiKeyIDs = ids } }
    }
    public func grantAIKeyAccess(_ id: String, keyID: String) throws -> Bool {
        try lock.withLock {
            guard let row = try load().first(where: { $0.id == id }) else { return false }
            let ids = try validatedAIKeyIDs(Array(Set((row.aiKeyIDs ?? []) + [keyID])))
            return try update(id) { $0.aiKeyIDs = ids }
        }
    }
    /// Owner UI, or an approved change. Nothing else lowers this protection.
    public func setLookOnly(_ id: String, _ value: Bool) throws -> Bool {
        try lock.withLock {
            guard try update(id, { $0.lookOnly = value ? true : nil }) else { return false }
            // Choosing Look only also stops sessions there driving windows here.
            if value { _ = try setDrivesWindows(id, allowed: false) }
            return true
        }
    }
    public func rename(_ id: String, name: String) throws -> Bool { try lock.withLock { let name = Self.clean(name, limit: 64); return name.isEmpty ? false : try update(id) { $0.name = name } } }
    public func setStartIn(_ id: String, path: String?) throws -> Bool { try lock.withLock { let value = Self.clean(path, limit: 4096); return try update(id) { $0.startIn = value.isEmpty ? nil : value } } }
    /// Show only these apps; nil or every-known-name means show all.
    public func setShownApps(_ id: String, names: [String]?) throws -> Bool {
        try lock.withLock { try update(id) { $0.shownApps = names.map(BackendServersShownApps.clean) } }
    }
    public func drivesWindows(_ id: String) throws -> Bool { try get(id)?.drivesWindows == true }
    public func setDrivesWindows(_ id: String, allowed: Bool) throws -> Bool {
        try lock.withLock {
            guard try get(id) != nil else { return false }
            var ids = denies ?? []
            if allowed { ids.removeAll { $0 == id } } else if !ids.contains(id), ids.count < 64 { ids.append(id) }
            try writeDenies(ids)
            guard try update(id, { $0.drivesWindows = allowed }) else { return false }; return allowed
        }
    }
    public func setCredentialKind(_ id: String, credential: BackendServersCredentialKind) throws -> Bool {
        try lock.withLock {
            return try BackendArrivalServerTokenWriter.withMutation { try update(id) { $0.credential = credential } }
        }
    }
    public func rememberHostKey(_ id: String, algorithm: String, fingerprint: String) throws -> Bool {
        try lock.withLock {
            guard let record = try get(id), record.hostKey == nil else { return false }
            return try update(id) { $0.hostKey = .init(algorithm: Self.clean(algorithm, limit: 64), fingerprint: Self.clean(fingerprint, limit: 128), firstSeenAt: now()) }
        }
    }
    public func forgetHostKey(_ id: String) throws -> Bool { try lock.withLock { try update(id) { $0.hostKey = nil } } }
    public func markConnected(_ id: String) throws -> Bool { try lock.withLock { try update(id) { $0.lastConnectedAt = now() } } }
    public func forget(_ id: String) throws -> Bool {
        try lock.withLock {
            let list = try load(), next = list.filter { $0.id != id }; guard next.count != list.count else { return false }
            try persist(next); try writeDenies((denies ?? []).filter { $0 != id }); return true
        }
    }
}


extension BackendServersStore {
  /// A saved-list read that never repairs, backfills grants, consults Bin, or hides a failed row.
  public func arrivalB8Saved() throws -> [BackendServersStoredServer] {
    try lock.withLock {
      try policy.requireRead()
      try BackendArrivalB8AtomicFiles.requireSettled(dataRoot)
      guard FileManager.default.fileExists(atPath: file.path) else { return [] }
      let bytes = try Data(contentsOf: file)
      let raw = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
      guard let rows = raw["servers"].elements else { throw BackendArrivalB8Failure.incompleteInventory }
      let parsed = Self.readServers(raw)
      guard parsed.count == rows.count, Set(parsed.map(\.id)).count == parsed.count else { throw BackendArrivalB8Failure.incompleteInventory }
      for (index, row) in rows.enumerated() {
        guard row["id"].string == parsed[index].id, row["username"].string == parsed[index].username,
          let port = row["port"].number, port.rounded() == port, (1...65535).contains(port),
          let address = row["address"].string, Self.addressProblem(address) == nil,
          row["id"].string?.isEmpty == false, row["username"].string?.isEmpty == false else {
          throw BackendArrivalB8Failure.incompleteInventory
        }
      }
      if !raw["arrivalB8"].isNullish {
        arrivalAccounts = try JSONDecoder().decode([String: BackendArrivalB8Records].self, from: raw["arrivalB8"].encodedJSON())
        if let scope = arrivalScope { arrivalRecords = arrivalAccounts[scope.subject] ?? .init() }
      }
      if let scope = arrivalScope {
        arrivalRecords = try BackendArrivalB8Keep.head(arrivalKeeper, kind: "servers", id: "definitions", subject: scope.subject)
          ?? arrivalAccounts[scope.subject] ?? .init()
      }
      return parsed
    }
  }
  static func arrivalProjection(_ row: BackendServersStoredServer, credentialRefs: [String]? = nil,
    identityOnly: Bool = false) throws -> BackendArrivalServer {
    if row.credential != .none, !identityOnly, credentialRefs?.isEmpty != false {
      // S4 exposes URL custody, not an existing server logical-record reference lookup.
      // Missing that real binding is unavailable; an empty refs list must not claim complete credentials.
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    // Local AI grants/window permissions and ciphertext credentials stay with their actual owners.
    var settings = NativeRPCValue.object([.init("username", .string(row.username)),
      .init("credential", .string(row.credential.rawValue)), .init("lookOnly", .bool(row.isLookOnly))])
    if let project = row.projectId { settings = settings.setting("projectId", .string(project)) }
    if let alias = row.sshAlias { settings = settings.setting("sshAlias", .string(alias)) }
    if let folder = row.startIn { settings = settings.setting("startIn", .string(folder)) }
    if let host = row.hostKey { settings = settings.setting("hostKey", try NativeRPCValue.parseJSON(JSONEncoder().encode(host))) }
    return .init(serverId: row.id, name: row.name, host: row.address, port: row.port,
      settings: CloudValue(settings), credentialRefs: credentialRefs ?? [])
  }
  public func arrivalB8Capture(device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence, credentialReferences: [String: [String]]? = nil) throws -> [BackendArrivalServer] {
    guard credentialReferences?.values.allSatisfy({ $0.isEmpty }) != false else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try arrivalB8CaptureInsideGate(device: device, epoch: epoch, fence: fence, credentialReferences: credentialReferences)
  }
  func arrivalB8Capture(subject: String, device: String, epoch: Int, fence: BackendArrivalW6Background.Fence,
    credentialSnapshot: BackendServersCredentials.ArrivalReferenceSnapshot) throws -> [BackendArrivalServer] {
    try lock.withLock {
      guard let credentials = arrivalCredentialOwner, credentialSnapshot.complete,
        arrivalScope?.subject == subject else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try credentials.arrivalWithReferences(credentialSnapshot, subject: subject, account: fence.account) {
        let refs = Dictionary(grouping: credentialSnapshot.references, by: \.serverId)
          .mapValues { Array(Set($0.map(\.reference))).sorted() }
        return try arrivalB8CaptureInsideGate(device: device, epoch: epoch, fence: fence, credentialReferences: refs)
      }
    }
  }
  private func arrivalB8CaptureInsideGate(device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence, credentialReferences: [String: [String]]?) throws -> [BackendArrivalServer] {
    try lock.withLock {
      let saved = try arrivalB8Saved()
      let projections = try saved.map { try Self.arrivalProjection($0, credentialRefs: credentialReferences?[$0.id]) }
      try BackendArrivalServerTokenWriter.withFence(fence) {
        let old = arrivalRecords
        do {
          let ids = Set(projections.map(\.serverId))
          for (key, entry) in arrivalRecords.active where entry.kind == "servers" && !ids.contains(entry.recordId) {
            if arrivalRecords.marks[key] == nil { arrivalRecords.marks[key] = .init(place: key, mark: .notOnThisMac, at: CloudSyncBytes.now()) }
          }
          for projection in projections {
            _ = try arrivalRecords.admit(kind: "servers", id: projection.serverId,
              value: BackendArrivalB8Records.payload(projection), device: device, epoch: epoch, at: CloudSyncBytes.now(),
              original: BackendArrivalB8Keep.original(arrivalKeeper, kind: "servers", id: projection.serverId,
                payload: BackendArrivalB8Records.payload(projection)))
          }
          if arrivalRecords != old { try persist(saved) }
        } catch { arrivalRecords = old; throw error }
      }
      return projections
    }
  }
  public func arrivalB8Revision(_ record: BackendArrivalDefinitionSource.Record) throws -> BackendArrivalDefinitionSource.Revision {
    try lock.withLock { try arrivalRecords.revision(record) }
  }
  public func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool) throws -> ArrivalPlacementReceipt {
    try arrivalB8ApplyInsideGate(entry, fence: fence, required: required, credentialKind: nil)
  }
  func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool,
    credentialSnapshot: BackendServersCredentials.ArrivalReferenceSnapshot) throws -> ArrivalPlacementReceipt {
    try lock.withLock {
      guard let credentials = arrivalCredentialOwner, let subject = arrivalScope?.subject,
        !credentialSnapshot.complete else { throw BackendArrivalB8Failure.ownerUnavailable }
      let value = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(entry.payload))
      guard Set(value.credentialRefs).count == value.credentialRefs.count,
        credentialSnapshot.saved.count == 1, let credential = credentialSnapshot.saved[value.serverId],
        credentialSnapshot.references.allSatisfy({ $0.serverId == value.serverId }),
        Set(credentialSnapshot.references.map(\.reference)) == Set(value.credentialRefs) else { throw BackendArrivalB8Failure.changed }
      return try credentials.arrivalWithReferences(credentialSnapshot, subject: subject, account: fence.account) {
        try arrivalB8ApplyInsideGate(entry, fence: fence, required: required, credentialKind: credential.kind)
      }
    }
  }
  private func arrivalB8ApplyInsideGate(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool, credentialKind: BackendServersCredentialKind?) throws -> ArrivalPlacementReceipt {
    try lock.withLock {
      var list = try arrivalB8Saved()
      let saved = list
      let projection = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(entry.payload))
      guard entry.kind == "servers", projection.serverId == entry.recordId,
        Self.addressProblem(projection.host) == nil, (1...65535).contains(projection.port),
        let username = projection.settings.raw["username"].string, !username.isEmpty else { throw ArrivalFailure.invalidWire }
      let declaredKind = BackendServersCredentialKind(rawValue: projection.settings.raw["credential"].string ?? "none")
      guard let declaredKind else { throw ArrivalFailure.invalidWire }
      if projection.credentialRefs.isEmpty {
        guard declaredKind == .none else { throw BackendArrivalB8Failure.ownerUnavailable }
      } else {
        guard credentialKind == declaredKind, declaredKind == .password || declaredKind == .key else {
          throw BackendArrivalB8Failure.ownerUnavailable
        }
      }
      return try BackendArrivalServerTokenWriter.withFence(fence) {
        guard arrivalScope?.fence.account === fence.account, try required(), arrivalRecords.disposition(entry) == .required else { throw BackendArrivalB8Failure.changed }
        let old = arrivalRecords
        var next = old
        let won = try next.adopt(entry)
        if !won {
          do { arrivalRecords = next; try persist(saved) }
          catch { arrivalRecords = old; throw error }
          throw BackendArrivalB8Failure.changed
        }
        let index = list.firstIndex { $0.id == projection.serverId }
        var row = index.map { list[$0] } ?? BackendServersStoredServer(id: projection.serverId,
          name: projection.name, address: projection.host, username: username, drivesWindows: false,
          aiKeyIDs: serverAccessEnabled ? [] : nil)
        row.name = projection.name
        row.address = projection.host
        row.port = projection.port
        row.username = username
        row.credential = declaredKind
        row.projectId = projection.settings.raw["projectId"].string
        row.sshAlias = nil
        row.startIn = projection.settings.raw["startIn"].string
        if let alias = projection.settings.raw["sshAlias"].string {
          guard BackendDockerMCPServerSSHConfig.validAlias(alias) else { throw ArrivalFailure.invalidWire }
          row.sshAlias = alias
        }
        // A remote host key is retained as historical settings; it never authorizes trusting a changed live key.
        if projection.settings.raw["lookOnly"].bool == true { row.lookOnly = true }
        if let index { list[index] = row } else { list.append(row) }
        do {
          arrivalRecords = next
          try persist(list)
        } catch { arrivalRecords = old; throw error }
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
      }
    }
  }
  public func arrivalB8Changes() -> AsyncStream<String> { arrivalNotices.stream() }
  public func arrivalB8Contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) -> [BackendCloudContents.Item] { lock.withLock { arrivalRecords.contents(deviceNames: deviceNames, projectNames: projectNames) } }
  public func arrivalB8Open(_ id: String, version: String?) throws -> Data? {
    try lock.withLock { try arrivalRecords.original(id, version: version).map { try CloudWire.canonical($0.payload) } }
  }
  public func arrivalB8Mark(_ entry: ArrivalEntry) -> CloudDeleteMark? {
    lock.withLock { arrivalRecords.marks[BackendArrivalB8Records.key(entry)] }
  }
}


extension BackendServersStore: BackendArrivalB8DeleteOwner {
  public func arrivalB8Bind(_ scope: BackendArrivalB8OwnerScope) throws {
    try lock.withLock {
      try BackendArrivalServerTokenWriter.withFence(scope.fence) {
        arrivalKeeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
        _ = try arrivalKeeper?.database()
        arrivalScope = scope
        try BackendArrivalB8AtomicFiles.recover(directory: dataRoot, subject: scope.subject,
          applyHeads: { try arrivalB8PersistHeads($0, subject: scope.subject) })
      }
      _ = try arrivalB8Saved()
      arrivalRecords = try BackendArrivalB8Keep.head(arrivalKeeper, kind: "servers", id: "definitions", subject: scope.subject)
        ?? arrivalAccounts[scope.subject] ?? .init()
    }
  }
  private func arrivalB8ApplyRows(_ next: BackendArrivalB8Records, to saved: [BackendServersStoredServer]) throws -> [BackendServersStoredServer] {
    var list = saved.filter { arrivalRecords.active["servers:" + $0.id] == nil || next.active["servers:" + $0.id] != nil }
    for entry in next.active.values where entry.kind == "servers" && entry.removed == nil {
      let value = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(entry.payload))
      let index = list.firstIndex { $0.id == value.serverId }
      if index != nil, arrivalRecords.active["servers:" + value.serverId] == entry { continue }
      guard value.credentialRefs.isEmpty,
        value.settings.raw["credential"].string.map({ $0 == "none" }) != false else { throw BackendArrivalB8Failure.ownerUnavailable }
      guard let username = value.settings.raw["username"].string, !username.isEmpty,
        Self.addressProblem(value.host) == nil, (1...65535).contains(value.port) else { throw ArrivalFailure.invalidWire }
      var row = index.map { list[$0] } ?? BackendServersStoredServer(id: value.serverId, name: value.name,
        address: value.host, username: username, drivesWindows: false, aiKeyIDs: serverAccessEnabled ? [] : nil)
      row.name = value.name
      row.address = value.host
      row.port = value.port
      row.username = username
      row.projectId = value.settings.raw["projectId"].string
      row.startIn = value.settings.raw["startIn"].string
      if let index { list[index] = row } else { list.append(row) }
    }
    return list
  }
  private func arrivalB8PerformLocked(_ action: BackendArrivalW8Delete.OwnerAction) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    let saved = try arrivalB8Saved(), previous = arrivalRecords
    var next = previous
    let result: BackendArrivalW8Delete.OwnerAnswer
    if case .useVersion(let id, let version) = action {
      _ = try next.selectVersion(id, version: version, device: scope.device, epoch: scope.epoch)
      result = .done
    } else { result = try next.perform(action, device: scope.device, epoch: scope.epoch) }
    switch action {
    case .pending, .notHere, .binGroups: return result
    default: break
    }
    let list = try arrivalB8ApplyRows(next, to: saved)
    do { arrivalRecords = next; try persist(list) }
    catch { arrivalRecords = previous; throw error }
    return result
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try scope.withMutation(lease, kind: "servers") { try arrivalB8PerformLocked(action) }
    }
  }
  func arrivalB8Legacy(_ action: BackendArrivalW8Delete.OwnerAction) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try BackendArrivalServerTokenWriter.withFence(scope.fence) { try arrivalB8PerformLocked(action) }
    }
  }
  func arrivalB8Current(_ items: [CloudDeleteItem]) async throws -> [ArrivalEntry] {
    try lock.withLock { try items.map { item in
      guard let entry = arrivalRecords.active[item.id] else { throw BackendArrivalB8Failure.changed }
      return entry
    } }
  }
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    lock.withLock { entry.kind == "servers" ? BackendArrivalB8Records.item(entry) : nil }
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    try lock.withLock {
      guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
      return try scope.withMutation(lease, kind: "servers") { arrivalRecords.marks[BackendArrivalB8Records.key(entry)] }
    }
  }
  public func arrivalB8Use(_ id: String, version: String, fence: BackendArrivalW6Background.Fence) async throws {
    try lock.withLock {
      guard arrivalScope?.fence.account === fence.account else { throw CancellationError() }
      _ = try BackendArrivalServerTokenWriter.withFence(fence) { try arrivalB8PerformLocked(.useVersion(id, version)) }
    }
  }
}

extension BackendServersStore {
  public func arrivalB8Catalog(_ index: ArrivalVerifiedIndex, fence: BackendArrivalW6Background.Fence) throws {
    try lock.withLock {
      guard arrivalScope?.fence.account === fence.account, let subject = arrivalScope?.subject else { throw CancellationError() }
      try BackendArrivalServerTokenWriter.withFence(fence) {
        try BackendArrivalB8Keep.rememberVerified(index, keeper: arrivalKeeper, subject: subject,
          accepts: { entry in entry.kind == "servers" })
      }
    }
  }
}

extension BackendServersStore {
  private func arrivalB8PersistHeads(_ heads: [String: BackendArrivalB8Records], subject: String) throws {
    guard Set(heads.keys) == ["servers"], let records = heads["servers"],
      records.active.values.allSatisfy({ $0.kind == "servers" }) else { throw BackendArrivalB8Failure.changed }
    try BackendArrivalB8Keep.saveHead(records, keeper: arrivalKeeper, kind: "servers", id: "definitions", subject: subject)
  }
}

extension BackendServersStore {
  func arrivalB8CapturedProjection(fence: BackendArrivalW6Background.Fence) throws -> [BackendArrivalServer] {
    try lock.withLock {
      try BackendArrivalServerTokenWriter.withFence(fence) {
        guard arrivalScope?.fence.account === fence.account else { throw BackendArrivalB8Failure.changed }
        let rows = try arrivalB8Saved()
        return try rows.map { row in
          guard let entry = arrivalRecords.active["servers:" + row.id], entry.removed == nil else { throw BackendArrivalB8Failure.changed }
          let value = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(entry.payload))
          guard try Self.arrivalProjection(row, credentialRefs: value.credentialRefs) == value else { throw BackendArrivalB8Failure.changed }
          return value
        }
      }
    }
  }
  func arrivalB8ObservedPlacement(_ expected: ArrivalEntry, fence: BackendArrivalW6Background.Fence) throws -> ArrivalPlacementReceipt {
    try lock.withLock {
      try BackendArrivalServerTokenWriter.withFence(fence) {
        guard arrivalScope?.fence.account === fence.account,
          let subject = arrivalScope?.subject else { throw BackendArrivalB8Failure.changed }
        let rows = try arrivalB8Saved()
        guard let persisted = try BackendArrivalB8Keep.head(arrivalKeeper, kind: "servers", id: "definitions", subject: subject),
          let actual = persisted.active["servers:" + expected.recordId], actual == expected,
          let row = rows.first(where: { $0.id == actual.recordId }) else { throw BackendArrivalB8Failure.changed }
        let value = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(actual.payload))
        guard row.name == value.name, row.address == value.host, row.port == value.port,
          row.username == value.settings.raw["username"].string,
          row.credential.rawValue == (value.settings.raw["credential"].string ?? "none") else { throw BackendArrivalB8Failure.changed }
        return .init(recordId: actual.recordId, versionId: actual.versionId, rawSha256: actual.rawSha256)
      }
    }
  }
}
