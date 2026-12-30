import Foundation
import TerminalDeckNativeCore

public struct BackendAPIAccountAccess: Sendable {
    public var find: @Sendable (String, NativeRPCContext) async throws -> BackendAccountProfile?
    public var list: @Sendable (NativeRPCContext) async throws -> [BackendAccountProfile]
    public var create: @Sendable (String, String, String, NativeRPCContext) async throws -> BackendAccountProfile
    public var rename: @Sendable (String, String, NativeRPCContext) async throws -> BackendAccountProfile
    public var remove: @Sendable (String, NativeRPCContext) async throws -> NativeRPCValue
    public init(find: @escaping @Sendable (String, NativeRPCContext) async throws -> BackendAccountProfile?,
                list: @escaping @Sendable (NativeRPCContext) async throws -> [BackendAccountProfile],
                create: @escaping @Sendable (String, String, String, NativeRPCContext) async throws -> BackendAccountProfile,
                rename: @escaping @Sendable (String, String, NativeRPCContext) async throws -> BackendAccountProfile,
                remove: @escaping @Sendable (String, NativeRPCContext) async throws -> NativeRPCValue) {
        self.find = find; self.list = list; self.create = create; self.rename = rename; self.remove = remove
    }
}

/// 18 Oct (#89, #527): the open sessions running as an account, by title, and whether a launch with it is starting.
public struct BackendAccountUse: Sendable, Equatable {
    public var sessions: [String]
    public var starting: Bool
    public init(sessions: [String], starting: Bool = false) { self.sessions = sessions; self.starting = starting }
    public var isEmpty: Bool { sessions.isEmpty && !starting }
    public func refusal(_ subject: String) -> String { CodingAIAccountInUse.refusal(subject, sessions: sessions, starting: starting) }
}

public actor BackendAPIAccountService {
    public struct Credentials: Sendable {
        public let read: @Sendable (BackendAPIAccountRecord) throws -> String?
        public let write: @Sendable (String, BackendAPIAccountRecord, [URL], Bool) throws -> Void
        public let remove: @Sendable (BackendAPIAccountRecord) throws -> Void
        public init(read: @escaping @Sendable (BackendAPIAccountRecord) throws -> String?,
                    write: @escaping @Sendable (String, BackendAPIAccountRecord, [URL], Bool) throws -> Void,
                    remove: @escaping @Sendable (BackendAPIAccountRecord) throws -> Void) {
            self.read = read; self.write = write; self.remove = remove
        }
        public static let native = Self(read: { try BackendAPIAccountKeychain.cloudRead($0) },
            write: { try BackendAPIAccountKeychain.write($0, record: $1, trustedExecutables: $2, onlyIfAbsent: $3) },
            remove: { try BackendAPIAccountKeychain.remove($0) })
    }
    private let credentials: Credentials
    public static let channels: Set<String> = ["profiles:api:list", "profiles:api:add", "profiles:api:update", "profiles:api:check", "profiles:api:remove"]
    private let configuration: BackendAccountConfiguration
    private let access: BackendAPIAccountAccess
    private let authorize: @Sendable (NativeRPCContext) throws -> Void
    private let inUse: @Sendable (String) async -> BackendAccountUse
    private var mutating = Set<String>()
    /// What a Remove pressed in the app still has to say about Codex's own login, by account.
    private var codexNotes: [String: String] = [:]
    /// Accounts whose unreadable settings were already reported.
    private var leftOut = Set<String>()
    /// 0.23.6: see `cloudContextNow()`. nil = the fixed engine context (no session host).
    private var cloudCaller: (@Sendable () throws -> NativeRPCContext)?
    public func useCloudCaller(_ caller: @escaping @Sendable () throws -> NativeRPCContext) { cloudCaller = caller }
    public init(configuration: BackendAccountConfiguration, access: BackendAPIAccountAccess,
                authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void,
                inUse: @escaping @Sendable (String) async -> BackendAccountUse = { _ in BackendAccountUse(sessions: [], starting: true) },
                credentials: Credentials = .native) {
        self.configuration = configuration; self.access = access; authorize = authorizeMutation; self.inUse = inUse
        self.credentials = credentials
    }
    /// This actor owns API metadata and key changes; profile metadata belongs
    /// to access's owner. Call only in a synchronous actor turn, after staging.
    private func commit<T>(context: NativeRPCContext, operation: () throws -> T) throws -> T {
        try BackendHOSTAccountControlAuthority.withCurrentArrivalCommit(context: context) {
            try authorize(context)
            try Task.checkCancellation()
            return try operation()
        }
    }
    private func requireFinalProfileWriter() throws {
        if BackendHOSTAccountArrivalMutation.current != nil {
            throw BackendHOSTAccountArrivalFailure.finalProfileWriterUnavailable
        }
        if let local = BackendHOSTAccountControlAuthority.localCommit,
           try local.authority.requiresArrivalCommit(local.request) {
            throw BackendHOSTAccountArrivalFailure.finalProfileWriterUnavailable
        }
    }
    private func requireCredentialCommand() throws {
        if BackendHOSTAccountArrivalMutation.current != nil {
            throw BackendHOSTAccountArrivalFailure.externalCredentialWriterUnavailable
        }
        if let local = BackendHOSTAccountControlAuthority.localCommit,
           try local.authority.requiresArrivalCommit(local.request) {
            throw BackendHOSTAccountArrivalFailure.externalCredentialWriterUnavailable
        }
    }
    public func invoke(_ channel: String, args: [NativeRPCValue], context: NativeRPCContext) async throws -> NativeRPCValue {
        if channel != "profiles:api:list" { try authorize(context) }
        let input = args.first ?? .object([])
        let mutationID = ["profiles:api:update", "profiles:api:remove"].contains(channel) ? input["id"].string : nil
        if let mutationID, !mutating.insert(mutationID).inserted { throw BackendAccountFailure("This API account is already being changed.") }
        defer { if let mutationID { mutating.remove(mutationID) } }
        switch channel {
        case "profiles:api:list":
            return .array(try await access.list(context).map { profile in
                var value = try NativeRPCValue.parseJSON(JSONEncoder().encode(profile))
                // One damaged settings file is that account's own trouble, never the whole list's.
                let record: BackendAPIAccountRecord?
                do { record = try BackendAPIAccountRecord.read(profile) }
                catch { return value.setting("authentication", .string("api-key")).setting("apiCheckState", .string("unavailable")) }
                if let record {
                    for field in record.wire.fields ?? [] { value = value.setting(field.key, field.value) }
                } else { value = value.setting("authentication", .string(BackendAPIAccountRecord.isAPIAccountID(profile.id) ? "api-key" : "subscription")) }
                return value
            })
        case "profiles:api:add":
            return try await add(input, context: context)
        case "profiles:api:update":
            let id = try input["id"].requireString("account id", nonempty: true)
            let current = try await owned(id, context: context)
            // Three reasons, three sentences: an AI told to stop sessions for an extra field would close his work for nothing.
            let extra = Set(input.fields?.map(\.key) ?? []).subtracting(["id", "kind", "baseURL", "model", "workspaceID"])
            guard !extra.contains("name") else {
                throw BackendAccountFailure("The name is not part of the API connection. Change it in Settings \u{203A} Coding AIs, and send this change without it.")
            }
            guard extra.isEmpty else {
                throw BackendAccountFailure("Only the kind, address, model and workspace ID of an API account can be changed here. Nothing was changed.")
            }
            guard (await inUse(id)).isEmpty else {
                throw BackendAccountFailure("Stop or switch this account's sessions before changing the API connection.")
            }
            guard let profile = try await access.find(id, context) else { throw BackendAccountFailure("This API account is no longer on this Mac.") }
            let kind = input["kind"].string.flatMap(BackendAPIAccountRecord.Kind.init(rawValue:)) ?? current.kind
            var record = try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: kind,
                baseURL: input.has("baseURL") ? input["baseURL"].string : current.baseURL, model: input.has("model") ? input["model"].string : current.model,
                workspaceID: input.has("workspaceID") ? input["workspaceID"].string : current.workspaceID)
            record.credentialRevision = current.credentialRevision
            if record.credentialScope != current.credentialScope {
                try requireCredentialCommand()
                // A login that could not be cleared is replaced by the next start's login, so there is nothing to tell here.
                try await BackendAPIAccountCLI.removeLogin(current, inherited: configuration.inheritedEnvironment)
            }
            try commit(context: context) {
                guard try BackendAPIAccountRecord.read(profile) == current else { throw CloudFailure.versionChanged }
                try record.save(); try BackendAPIAccountCLI.configure(record, previous: current)
                guard try BackendAPIAccountRecord.read(profile) == record else { throw CloudFailure.checksumMismatch }
            }
            return record.wire.setting("id", .string(id))
        case "profiles:api:check":
            let id = try input["id"].requireString("account id", nonempty: true)
            let before = try await owned(id, context: context)
            let outcome = try await BackendAPIAccountCheck.run(before)
            var current = try await owned(id, context: context)
            guard current == before else { return current.wire.setting("id", .string(id)) }
            current.checkState = outcome.state; current.checkDetail = outcome.detail; current.checkedAt = Date().timeIntervalSince1970 * 1000
            guard let profile = try await access.find(id, context) else { throw CloudFailure.versionChanged }
            try commit(context: context) {
                guard try BackendAPIAccountRecord.read(profile) == before else { throw CloudFailure.versionChanged }
                try current.save()
                guard try BackendAPIAccountRecord.read(profile) == current else { throw CloudFailure.checksumMismatch }
            }
            return current.wire.setting("id", .string(id))
        case "profiles:api:remove":
            try requireFinalProfileWriter()
            let id = try input["id"].requireString("account id", nonempty: true)
            let record = try await removable(id, context: context)
            // 18 Oct (#89): the refusal names the sessions; a tab whose agent has ended is not counted.
            let using = await inUse(id)
            guard using.isEmpty else { throw BackendAccountFailure(using.refusal("This API account")) }
            // Review fix 1 (Decker): a Remove pressed in the app removes it EVERYWHERE through the delete rule (in the
            // Bin 30 days, no question), so Cloud never brings it back. Without saved passwords: removed as before.
            let everywhere: Bool
            do {
                everywhere = try await BackendAPIAccountDeletion.$appRemoving.withValue(id) {
                    try await BackendCloudKeysRemovals.shared.removeEverywhere(sourceId: "api", id: id)
                }
            } catch { throw BackendAccountFailure("This API account could not be removed from your devices just now. Try again in a moment.") }
            let cloudNote = codexNotes.removeValue(forKey: id)
            if everywhere {
                let result = NativeRPCValue.object([.init("removed", .bool(true)), .init("credentialsRetained", .bool(false))])
                return cloudNote.map { result.setting("warning", .string($0)) } ?? result
            }
            let note = try await BackendAPIAccountCLI.removeLogin(record, inherited: configuration.inheritedEnvironment)
            var result = try await access.remove(id, context)
            guard result["removed"].bool == true else { throw BackendAccountFailure("The account entry was not removed; its API key was kept.") }
            if let note { result = result.setting("warning", .string(note)) }
            do { try commit(context: context) { try credentials.remove(record) } }
            catch { return result.setting("credentialsRetained", .bool(true)).setting("warning", .string("The account was removed, but Keychain could not remove its API key.")) }
            return result.setting("credentialsRetained", .bool(false))
        default: throw BackendAccountFailure("Choose a supported API-account action.")
        }
    }
    private func owned(_ id: String, context: NativeRPCContext) async throws -> BackendAPIAccountRecord {
        guard let profile = try await access.find(id, context),
              BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration),
              let record = try BackendAPIAccountRecord.read(profile), record.appName == configuration.appName else {
            throw BackendAccountFailure("Choose an API account owned by this copy of the app.")
        }
        return record
    }
    private func removable(_ id: String, context: NativeRPCContext) async throws -> BackendAPIAccountRecord {
        guard let profile = try await access.find(id, context), BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration) else {
            throw BackendAccountFailure("Choose an API account owned by this copy of the app.")
        }
        if let record = try? BackendAPIAccountRecord.read(profile) {
            guard record.appName == configuration.appName else { throw BackendAccountFailure("This API account belongs to another copy of the app.") }
            return record
        }
        guard BackendAPIAccountRecord.isAPIAccountID(id), let kind = BackendAPIAccountRecord.Kind.allCases.first(where: { $0.provider == profile.provider }) else {
            throw BackendAccountFailure("The account's API settings are unavailable.")
        }
        return try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: kind, baseURL: nil, model: nil)
    }
    private func add(_ input: NativeRPCValue, context: NativeRPCContext) async throws -> NativeRPCValue {
        try requireFinalProfileWriter()
        guard Set(input.fields?.map(\.key) ?? []).isSubset(of: ["name", "kind", "baseURL", "model", "workspaceID", "invalidCheckCredential"]),
              let kind = input["kind"].string.flatMap(BackendAPIAccountRecord.Kind.init(rawValue:)) else {
            throw BackendAccountFailure("Choose an API account kind. Enter real keys only in the app's secure field.")
        }
        let name = try input["name"].requireString("account name", nonempty: true).trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= BackendAccountProfile.maximumNameLength else { throw BackendAccountFailure("Use an account name of at most 60 characters.") }
        let check = input["invalidCheckCredential"].bool == true
        guard !check || name.lowercased().hasPrefix("check ") else { throw BackendAccountFailure("Invalid-key check accounts must have a check-prefixed name.") }
        guard !check || kind != .compatibleLocal else { throw BackendAccountFailure("A local keyless account does not take a test key.") }
        let home = configuration.accountLoginsRoot.appendingPathComponent("api-" + UUID().uuidString.lowercased())
        let provisional = BackendAccountProfile(id: "pending", name: name, provider: kind.provider, configDir: home.path,
            system: false, color: "--accent", createdAt: 0)
        _ = try BackendAPIAccountRecord(profile: provisional, appName: configuration.appName, kind: kind,
            baseURL: input["baseURL"].string, model: input["model"].string, workspaceID: input["workspaceID"].string)
        try commit(context: context) {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let internalName = "api-key-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(24))
        // 18 Oct (#219): an account that was not made leaves no empty folder behind (the start-up tidy skips api- names).
        let created: BackendAccountProfile
        do { created = try await access.create(internalName, kind.provider, home.path, context) }
        catch {
            try commit(context: context) { try FileManager.default.removeItem(at: home) }
            throw error
        }
        let profile: BackendAccountProfile
        do { profile = try await access.rename(created.id, name, context) }
        catch {
            try await undoAdd(created.id, home: home, context: context)
            throw error
        }
        let record: BackendAPIAccountRecord
        do {
            record = try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: kind,
                baseURL: input["baseURL"].string, model: input["model"].string, workspaceID: input["workspaceID"].string)
            try commit(context: context) {
                try record.save(); try BackendAPIAccountCLI.configure(record)
                guard try BackendAPIAccountRecord.read(profile) == record else { throw CloudFailure.checksumMismatch }
            }
        } catch {
            // Its own task: a request cancelled in the middle still takes its half-made account away again.
            try? await Task { try await self.undoAdd(created.id, home: home, context: context) }.value
            throw error
        }
        if check {
            let invalid = "sk-terminaldeck-invalid-check-" + UUID().uuidString.lowercased()
            try await storeNativeKey(id: profile.id, key: invalid, context: context)
        }
        return record.wire.setting("id", .string(profile.id)).setting("name", .string(profile.name))
    }
    /// An account that could not be finished leaves neither its row nor its folder.
    private func undoAdd(_ id: String, home: URL, context: NativeRPCContext) async throws {
        let removed = try await access.remove(id, context)
        guard removed["removed"].bool == true else { throw CloudFailure.unavailable }
        try commit(context: context) { try FileManager.default.removeItem(at: home) }
    }
    /// Typed, app-owned secure entry only. No RPC channel or MCP argument accepts a real key.
    public func storeNativeKey(id: String, key: String, context: NativeRPCContext) async throws {
        guard mutating.insert(id).inserted else { throw BackendAccountFailure("This API account is already being changed.") }
        defer { mutating.remove(id) }
        try authorize(context)
        var record = try await owned(id, context: context)
        guard record.requiresKey else { throw BackendAccountFailure("This local connection does not use an API key.") }
        guard (await inUse(id)).isEmpty else { throw BackendAccountFailure("Stop or switch this account's sessions before replacing its API key.") }
        guard !record.baseURL.contains(key), !record.accountID.contains(key), record.model?.contains(key) != true else {
            throw BackendAccountFailure("Keep the API key separate from the account name, endpoint and model.")
        }
        let executables = [Bundle.main.executableURL, configuration.helperExecutable,
            configuration.helperExecutable.deletingLastPathComponent().appendingPathComponent("TerminalDeckSessionHostHelper")].compactMap { $0 }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
        let before = record
        try commit(context: context) {
            guard try BackendAPIAccountRecord.fromReference(record.reference) == before else {
                throw CloudFailure.versionChanged
            }
            try credentials.write(key, record, executables, false)
            record.credentialRevision += 1; record.checkState = nil; record.checkedAt = nil; try record.save()
            guard try BackendAPIAccountRecord.fromReference(record.reference) == record,
                  try credentials.read(record) == key else { throw CloudFailure.checksumMismatch }
        }
    }
}

enum BackendAPIAccountDeletion {
    @TaskLocal static var insideCleanup = false
    /// Review fix 1: the account a Remove pressed in the app is removing (its turn is already held).
    @TaskLocal static var appRemoving: String? = nil
}

/// Keys travel (Security seat, 15 Nov 2026): the API accounts' own owner for saved passwords. Same file, so the cloud
/// writer uses exactly this service's checks (owned folder, this copy's app name, nothing running as the account).
/// Nothing here returns, logs or throws a key; refusals are fixed words.
extension BackendAPIAccountService: BackendCloudKeysAPIOwner {
    private static let cloudContext = NativeRPCContext(caller: .internalEngine, ownerID: "cloud-keys-travel")
    /// 0.23.6 (Asad, 23 Nov: "Not in your Cloud yet from this Mac: API keys"): the context the saved-passwords engine
    /// reads and writes API accounts with. With the session host, every account call is checked by the app's authority,
    /// which takes only the app's own window context or an AI call's ticket (`BackendCompositionAuthority.ticket`):
    /// `.internalEngine` was refused there at every look since 15 Nov, so no API key ever reached Cloud from any Mac.
    /// The app sets its own local context here (the same one its own "save key" uses); tests keep the fixed one.
    func cloudContextNow() throws -> NativeRPCContext { try cloudCaller?() ?? Self.cloudContext }
    public func cloudAccounts() async throws -> [BackendCloudKeysAPIAccount] {
        try await access.list(try cloudContextNow()).compactMap { profile in
            guard BackendAPIAccountRecord.isAPIAccountID(profile.id), BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration) else { return nil }
            // One account whose settings are missing or damaged is left out on its own (an account absent here is never
            // taken for a deleted one: `BackendCloudKeysVanished.identityOnly`); the others keep travelling.
            guard let record = try? BackendAPIAccountRecord.read(profile), record.appName == configuration.appName else {
                if leftOut.insert(profile.id).inserted {
                    CloudSyncDiagnostics.shared.info("saved passwords (apiKey): one API account's settings file cannot be read, so only that account is left out. Remove it and add it again.")
                }
                return nil
            }
            leftOut.remove(profile.id)
            return BackendCloudKeysAPIAccount(record: record, name: profile.name)
        }
    }
    public func cloudKey(_ record: BackendAPIAccountRecord) async throws -> String? {
        do { return try credentials.read(record) }
        catch let availability as BackendAPIAccountKeychain.Availability {
            // These reasons are fixed words; a key, endpoint, account name or system error never enters the log.
            throw CloudSecretsPlainFailure(availability.detail)
        }
        catch { throw CloudFailure.secretsLocked }
    }
    private func cloudExecutables() -> [URL] {
        [Bundle.main.executableURL, configuration.helperExecutable,
         configuration.helperExecutable.deletingLastPathComponent().appendingPathComponent("TerminalDeckSessionHostHelper")].compactMap { $0 }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    public func cloudCreate(accountID: String, name: String, value: BackendCloudKeysAPIValue) async throws {
        // access.create/rename/remove await another owner and expose no final
        // callback. Refuse before any folder/profile/key change, in both builds.
        try requireFinalProfileWriter()
        guard BackendAPIAccountRecord.isAPIAccountID(accountID), let kind = BackendAPIAccountRecord.Kind(rawValue: value.kind), kind.provider == value.provider,
              kind != .compatibleLocal, mutating.insert(accountID).inserted else { throw CloudFailure.invalidRequest }
        defer { mutating.remove(accountID) }
        let context = try cloudContextNow()
        guard try await access.find(accountID, context) == nil else { throw CloudFailure.versionChanged }
        let home = configuration.accountLoginsRoot.appendingPathComponent("api-" + UUID().uuidString.lowercased())
        try commit(context: context) {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let created: BackendAccountProfile
        do { created = try await access.create(accountID, kind.provider, home.path, context) }
        catch {
            try commit(context: context) { try FileManager.default.removeItem(at: home) }
            throw CloudFailure.unavailable
        }
        func undo() async throws {
            let removed = try await access.remove(created.id, context)
            guard removed["removed"].bool == true else { throw CloudFailure.unavailable }
            try commit(context: context) { try FileManager.default.removeItem(at: home) }
        }
        guard created.id == accountID else { try await undo(); throw CloudFailure.versionChanged }
        // His name if free here; otherwise named apart by the sending Mac (a name clash is never an overwrite).
        var profile: BackendAccountProfile
        do { profile = try await access.rename(created.id, name, context) }
        catch {
            do { profile = try await access.rename(created.id, BackendCloudKeysTravel.apart(name, mac: value.from), context) }
            catch { try await undo(); throw CloudFailure.unavailable }
        }
        do {
            var record = try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: kind,
                baseURL: value.baseURL, model: value.model, workspaceID: value.workspaceID)
            try commit(context: context) {
                try record.save(); try BackendAPIAccountCLI.configure(record)
                try credentials.write(value.key, record, cloudExecutables(), true)
                record.credentialRevision += 1; try record.save()
                guard try BackendAPIAccountRecord.read(profile) == record,
                      try credentials.read(record) == value.key else { throw CloudFailure.checksumMismatch }
            }
        } catch {
            if let record = try BackendAPIAccountRecord.read(profile) {
                try commit(context: context) {
                    guard try BackendAPIAccountRecord.read(profile) == record else { throw CloudFailure.versionChanged }
                    if let key = try credentials.read(record) {
                        guard key == value.key else { throw CloudFailure.versionChanged }
                        try credentials.remove(record)
                    }
                }
            }
            try await undo()
            throw CloudFailure.unavailable
        }
    }
    /// Still the same account, only not now. The arriving record or removal waits and is tried again; never read as "changed".
    private static let cloudNotNow = BackendCloudSecretsWaiting(reason: "This API account is in use on this Mac. It changes here once its sessions have ended.")
    public func cloudRemove(accountID: String, expectingKey: String) async throws -> Bool {
        try requireFinalProfileWriter()
        // A Remove pressed in the app already holds this account's turn (review fix 1); it runs on inside it.
        let insideAppRemove = BackendAPIAccountDeletion.appRemoving == accountID
        if !insideAppRemove { guard mutating.insert(accountID).inserted else { throw Self.cloudNotNow } }
        defer { if !insideAppRemove { mutating.remove(accountID) } }
        let context = try cloudContextNow()
        guard let profile = try await access.find(accountID, context) else { return true }
        guard BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration),
              let record = try BackendAPIAccountRecord.read(profile), record.appName == configuration.appName else { return false }
        guard try credentials.read(record) == expectingKey else { return false }
        // A session running as it keeps it for now; false is only for an account that is no longer the removed one.
        guard (await inUse(accountID)).isEmpty else { throw Self.cloudNotNow }
        // Review fix 10: the account first. Refused: nothing else was touched, so it keeps its sign-in.
        let result = try await access.remove(accountID, context)
        guard result["removed"].bool == true else { throw Self.cloudNotNow }
        // The account is gone from the list here, so nothing Codex answers may keep its key behind.
        do { codexNotes[accountID] = try await BackendAPIAccountCLI.removeLogin(record, inherited: configuration.inheritedEnvironment) }
        catch { codexNotes[accountID] = BackendAPIAccountCLI.loginNotCleared }
        if !insideAppRemove { codexNotes[accountID] = nil }
        try commit(context: context) {
            guard try BackendAPIAccountRecord.read(profile) == record,
                  try credentials.read(record) == expectingKey else { throw CloudFailure.versionChanged }
            try credentials.remove(record)
            guard try credentials.read(record) == nil else { throw CloudFailure.checksumMismatch }
        }
        return true
    }
    /// Review fix 3: the key replaced in place while it is still `expectingKey` (a newer key from his other device).
    public func cloudReplaceKey(accountID: String, key: String, expectingKey: String) async throws -> Bool {
        guard mutating.insert(accountID).inserted else { throw Self.cloudNotNow }
        defer { mutating.remove(accountID) }
        let context = try cloudContextNow()
        guard let profile = try await access.find(accountID, context), BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration),
              var record = try BackendAPIAccountRecord.read(profile), record.appName == configuration.appName, record.requiresKey else { return false }
        guard try credentials.read(record) == expectingKey else { return false }
        // A session running as it keeps the old key until it ends; the arriving key waits and is tried again.
        guard (await inUse(accountID)).isEmpty else { throw Self.cloudNotNow }
        try commit(context: context) {
            guard try BackendAPIAccountRecord.read(profile) == record,
                try credentials.read(record) == expectingKey else { throw CloudFailure.versionChanged }
            try credentials.write(key, record, cloudExecutables(), false)
            record.credentialRevision += 1; record.checkState = nil; record.checkedAt = nil; try record.save()
            guard try BackendAPIAccountRecord.read(profile) == record,
                  try credentials.read(record) == key else { throw CloudFailure.checksumMismatch }
        }
        return true
    }
    /// The name and model he gave this account on another Mac, by the same writers as the settings page.
    public func cloudUpdate(accountID: String, name: String, model: String?, from: String?, expectingKey: String) async throws -> Bool {
        guard mutating.insert(accountID).inserted else { throw Self.cloudNotNow }
        defer { mutating.remove(accountID) }
        let context = try cloudContextNow()
        guard let profile = try await access.find(accountID, context), BackendAccountSignInStorage.ownsFolder(profile, configuration: configuration),
              let current = try BackendAPIAccountRecord.read(profile), current.appName == configuration.appName, current.requiresKey else { return false }
        guard try credentials.read(current) == expectingKey else { return false }
        if name != profile.name { try requireFinalProfileWriter() }
        guard (await inUse(accountID)).isEmpty else { throw Self.cloudNotNow }
        if model != current.model {
            var record = try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: current.kind,
                baseURL: current.baseURL, model: model, workspaceID: current.workspaceID)
            record.credentialRevision = current.credentialRevision
            try commit(context: context) {
                guard try BackendAPIAccountRecord.read(profile) == current else { throw CloudFailure.versionChanged }
                try record.save(); try BackendAPIAccountCLI.configure(record)
                guard try BackendAPIAccountRecord.read(profile) == record else { throw CloudFailure.checksumMismatch }
            }
        }
        if name != profile.name {
            do { _ = try await access.rename(accountID, name, context) }
            catch { _ = try await access.rename(accountID, BackendCloudKeysTravel.apart(name, mac: from), context) }
        }
        return true
    }
}
