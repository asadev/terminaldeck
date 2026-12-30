import Foundation
import Darwin
import TerminalDeckNativeCore

public enum BackendAGSCodec {
    public static func value<T: Encodable>(_ value: T) throws -> NativeRPCValue { try .parseJSON(JSONEncoder().encode(value)) }
    public static func decode<T: Decodable>(_ type: T.Type, _ value: NativeRPCValue) throws -> T {
        do { return try JSONDecoder().decode(type, from: value.encodedJSON()) }
        catch { throw NativeRPCError.invalidArguments("The settings record is incomplete or has an invalid field.") }
    }
    public static func preserveMaskedEnvironment(_ submitted: [String: String], previous: [String: String]) throws -> [String: String] {
        var result = submitted
        for (name, value) in submitted where value == "••••••••" {
            guard let old = previous[name] else { throw NativeRPCError.invalidArguments("A masked environment value has no saved value. Enter it again.") }
            result[name] = old
        }
        return result
    }
    public static func maskedDefaults(_ defaults: AGSDefaults) throws -> NativeRPCValue {
        let secrets = Array(defaults.providers.values.flatMap { $0.environment.values })
        var value = try self.value(defaults)
        value = value.setting("providers", .object(try defaults.providers.keys.sorted().map { .init($0, try masked(defaults.providers[$0]!)) }))
        value = value.setting("hooks", .array(try defaults.hooks.map { hook in
            var safe = try self.value(hook)
            if let address = hook.webhook {
                safe = safe.setting("webhook", .string("••••••••"))
                    .setting("webhookHost", URL(string: address)?.host.map(NativeRPCValue.string) ?? .null)
            }
            for name in ["command"] where !safe[name].isNullish { safe = safe.setting(name, masking(safe[name], secrets: secrets)) }
            return safe
        }))
        return value
    }
    public static func masked(_ settings: AGSAgentSettings) throws -> NativeRPCValue {
        var value = try self.value(settings)
        value = value.setting("environment", .object(settings.environment.keys.sorted().map { .init($0, .string("••••••••")) }))
        value = value.setting("hooks", .array(try settings.hooks.map { hook in
            var safe = try self.value(hook)
            for name in ["command", "matcher"] where !safe[name].isNullish { safe = safe.setting(name, masking(safe[name], secrets: Array(settings.environment.values))) }
            return safe
        }))
        return value
    }
    public static func restoreMaskedHooks(_ submitted: [AGSCLIHook], previous: AGSAgentSettings) throws -> [AGSCLIHook] {
        try submitted.map { hook in
            var hook = hook
            if let old = previous.hooks.first(where: { $0.id == hook.id }) {
                if hook.command == masking(.string(old.command), secrets: Array(previous.environment.values)).string { hook.command = old.command }
                if let matcher = old.matcher, hook.matcher == masking(.string(matcher), secrets: Array(previous.environment.values)).string { hook.matcher = matcher }
            }
            guard !hook.command.contains("••••••••"), hook.matcher?.contains("••••••••") != true else { throw NativeRPCError.invalidArguments("A hook contains a masked value. Keep its saved command or enter a complete replacement.") }
            return hook
        }
    }
    public static func restoreMaskedAppHooks(_ submitted: [AGSAppHook], previous: AGSDefaults) throws -> [AGSAppHook] {
        let secrets = Array(previous.providers.values.flatMap { $0.environment.values })
        return try submitted.map { hook in
            var hook = hook
            if let old = previous.hooks.first(where: { $0.id == hook.id }) {
                if hook.webhook == "••••••••" { hook.webhook = old.webhook }
                if let command = old.command, hook.command == masking(.string(command), secrets: secrets).string { hook.command = command }
            }
            guard hook.command?.contains("••••••••") != true, hook.webhook?.contains("••••••••") != true else { throw NativeRPCError.invalidArguments("A hook contains a masked value. Keep its saved action or enter a complete replacement.") }
            return hook
        }
    }
    /// A setting value shorter than this is left readable (#528): a "1" or "true" is not a
    /// secret, and hiding it dots out every "1" in a command or a hook reply. The same
    /// length the shared rule takes from an environment (BackendSharedRedact.secretsFromEnv).
    public static let minimumMaskedLength = 8
    public static func masking(_ value: NativeRPCValue, secrets: [String]) -> NativeRPCValue {
        if let text = value.string {
            return .string(secrets.filter { $0.utf16.count >= minimumMaskedLength }.sorted { $0.count > $1.count }.reduce(text) { $0.replacingOccurrences(of: $1, with: "••••••••") })
        }
        if let fields = value.fields { return .object(fields.map { .init($0.key, masking($0.value, secrets: secrets)) }) }
        if let entries = value.elements { return .array(entries.map { masking($0, secrets: secrets) }) }; return value
    }
}
/// Retained in the same encrypted AGS record as the admitted original. A field
/// keeps its original identity/parents when only another field changes.
public struct BackendAGSArrivalFieldOriginals: Codable, Equatable, Sendable {
    public struct Field: Codable, Equatable, Sendable {
        public let originalId: String
        public let parents: [String]
        public let entryVersion: String
        public let value: BackendArrivalAISettings.Field
        public let materialReferences: [String]
    }
    public let entry: ArrivalEntry
    public let fields: [String: Field]
    public let material: [String: BackendArrivalKeys.Sealed]
    /// First admission records a new local observation, never a supposed lost
    /// historical author/time. Imported entries retain their authentic metadata.
    public let provenance: String
}

public struct BackendAGSArrivalAcceptance: Codable, Equatable, Sendable {
    public let entry: ArrivalEntry
    public let material: [String: BackendArrivalKeys.Sealed]
    public let document: BackendAGSArrivalDocument?
}

private struct BackendAGSState: Codable, Sendable, Equatable {
    var version = 1
    var defaults = AGSDefaults()
    var profiles: [String: AGSAgentSettings] = [:]
    // Optional preserves the encrypted version-1 record on existing installs.
    var arrivalOriginals: [String: [String: BackendArrivalAISettings.OwnedOriginal]]?
    var arrivalPending: [String: [String: BackendArrivalAISettings.PendingOriginal]]?
    var arrivalFieldOriginals: [String: [String: BackendAGSArrivalFieldOriginals]]?
    var arrivalDocuments: [String: [String: BackendAGSArrivalDocument]]?
    var arrivalAccepted: [String: [String: [String: BackendAGSArrivalAcceptance]]]?
    /// fix11 D10: when the person last changed these settings on this Mac (ms), never an arrival's time. It dates
    /// this Mac's first Cloud version, so a Mac coming back cannot pass old settings off as the newest.
    var localEditedAt: Int64?
}
/// Private, typed proposal for TAG's combined transaction; never a wire value.
public struct BackendAGSProfileTransaction: Sendable {
    fileprivate let token: UUID
    fileprivate let exclusion: BackendArrivalB1FileAuthority.Exclusion
    fileprivate let persistence: BackendTaskPersistence
    fileprivate let before: Data?
    fileprivate let after: Data
    fileprivate let arrivalAuthority: BackendArrivalW4AI.Authority?
    fileprivate let keyAuthority: BackendArrivalW3Keys.MutationAuthority?
    fileprivate let accountLifetime: CloudArrivalWriteLifetime?
    fileprivate func withMutation<T>(_ operation: () throws -> T) throws -> T {
        try BackendArrivalW4AI.$mutationAuthority.withValue(arrivalAuthority) {
            try BackendArrivalW3Keys.$mutationAuthority.withValue(keyAuthority) {
                try CloudArrivalWriteLifetime.$current.withValue(accountLifetime) {
                    try BackendArrivalW4AI.withCurrentOwnerMutation(operation)
                }
            }
        }
    }
    public func publish() throws {
        try exclusion.withExclusive { try publishWithExclusion() }
    }
    private func publishWithExclusion() throws {
        try withMutation {
            let current = try persistence.readOwnedBytes("ags-settings.json")
            if persistence.ownership != .memory, current == after { return }
            guard persistence.ownership == .memory || current == before else { throw CloudFailure.versionChanged }
            try persistence.writeBytes("ags-settings.json", data: after)
        }
    }
    public func restore() throws {
        try exclusion.withExclusive { try restoreWithExclusion() }
    }
    private func restoreWithExclusion() throws {
        try withMutation {
            let current = try persistence.readOwnedBytes("ags-settings.json")
            if persistence.ownership != .memory, current == before { return }
            guard persistence.ownership == .memory || current == after else { throw CloudFailure.versionChanged }
            if let before { try persistence.writeBytes("ags-settings.json", data: before) }
            else { try persistence.remove("ags-settings.json") }
        }
    }
}
/// Reuses the app's safe-storage cipher and its exclusive private record writer.
/// Full records are encrypted; never a plaintext env sidecar or a new Keychain identity.
public actor BackendAGSStore {
    private let persistence: BackendTaskPersistence, cipher: any BackendAccountVaultCipher
    public nonisolated let arrivalSettingsExclusion = BackendArrivalB1FileAuthority.Exclusion()
    @TaskLocal private static var reservedSettingsWriter = false
    /// Only G02's synchronous withCommit callback may enter this after it has
    /// acquired this store's actual arrivalSettingsExclusion. This witness
    /// prevents a second acquisition; it does not itself acquire authority.
    public nonisolated static func withReservedSettingsWriter<T>(_ operation: () throws -> T) rethrows -> T {
        try $reservedSettingsWriter.withValue(true, operation: operation)
    }
    private nonisolated let arrivalRetention: ArrivalRetention
    private let changed: @Sendable () async -> Void
    private let supportedAppEvents: Set<String>
    private var cloudArchive: BackendCloudBrainAgentsArchive?
    private var cloudImporting = false, cloudCaptureFailed = false
    private var state = BackendAGSState(), started = false, revision: UInt64 = 0
    private var persistedBytes: Data?
    private var transaction: (token: UUID, next: BackendAGSState)?
    private var arrivalObservers: [UUID: AsyncStream<BackendArrivalW4AI.Event>.Continuation] = [:]
    public init(persistence: BackendTaskPersistence, cipher: any BackendAccountVaultCipher,
                supportedAppEvents: Set<String> = Set(AGSCapabilities.appEvents), changed: @escaping @Sendable () async -> Void = {}) {
        self.persistence = persistence; self.cipher = cipher; self.changed = changed
        self.arrivalRetention = ArrivalRetention(persistence: persistence, cipher: cipher)
        self.supportedAppEvents = supportedAppEvents
    }
    public func start() throws {
        guard !started else { return }
        let initialBytes = try persistence.readOwnedBytes("ags-settings.json")
        if let record = try initialBytes.map({ try NativeRPCValue.parseJSON($0, maximumBytes: 4 * 1024 * 1024) }) {
            guard record["version"].number == 1, let blob = record["encrypted"].string.flatMap({ Data(base64Encoded: $0) }) else { throw NativeRPCError.malformed("The private agent settings cannot be read.") }
            guard cipher.available() else { throw unavailable() }
            let plain: String
            do { plain = try cipher.decrypt(blob) } catch { throw unavailable() }
            guard plain.utf8.count <= 2 * 1024 * 1024 else { throw NativeRPCError.malformed("The private agent settings are too large.") }
            let next = try JSONDecoder().decode(BackendAGSState.self, from: Data(plain.utf8))
            // No cap on how many agents have settings (Asad, 11 Oct); the record's size is still checked above.
            guard next.version == 1 else { throw NativeRPCError.malformed("The private agent settings version is unsupported.") }
            try BackendAGSValidation.check(next.defaults)
            try requirePublishedEvents(next.defaults)
            for (id, settings) in next.profiles { try profileID(id); try BackendAGSValidation.check(settings) }
            state = next
        }
        guard try persistence.ownership == .memory || persistence.readOwnedBytes("ags-settings.json") == initialBytes else {
            throw CloudFailure.versionChanged
        }
        persistedBytes = initialBytes
        started = true
    }
    public func currentRevision() throws -> UInt64 { try requireStarted(); return revision }
    public func profile(_ id: String) throws -> AGSAgentSettings? { try requireStarted(); try profileID(id); return state.profiles[id] }
    public func defaults() throws -> AGSDefaults { try requireStarted(); return state.defaults }
    public func view(profile id: String?) throws -> NativeRPCValue {
        try requireStarted()
        if let id {
            try profileID(id)
            return .object([.init("revision", .number(Double(revision))), .init("profile", .string(id)),
                            .init("settings", try state.profiles[id].map(BackendAGSCodec.masked) ?? .null)])
        }
        return .object([.init("revision", .number(Double(revision))), .init("defaults", try BackendAGSCodec.maskedDefaults(state.defaults))])
    }
    /// Same authorized profile, with inherited public controls for planning.
    /// The editable masked record and its revision remain unchanged.
    public func controlsView(profile id: String, base: AGSAgentSettings) throws -> NativeRPCValue {
        try requireStarted(); try profileID(id)
        let profile = state.profiles[id] ?? base
        let resolved = try BackendAGSPolicy.resolve(defaults: state.defaults.providers[profile.provider], profile: profile)
        var result = try view(profile: id)
        if result["settings"].isNullish { result = result.setting("settings", try BackendAGSCodec.masked(base)) }
        let effective = NativeRPCValue.object([.init("provider", .string(resolved.provider)), .init("model", resolved.model.map(NativeRPCValue.string) ?? .null),
            .init("effort", resolved.effort.map(NativeRPCValue.string) ?? .null), .init("permissionMode", resolved.permissionMode.map(NativeRPCValue.string) ?? .null),
            .init("efficiency", try resolved.efficiency.map(BackendAGSCodec.value) ?? .null)])
        return result.setting("effective", effective)
    }
    public func saveProfile(_ id: String, settings: AGSAgentSettings, expectedRevision: UInt64) async throws {
        try requireNoTransaction()
        try requireStarted(); try profileID(id); try BackendAGSValidation.check(settings); try checkRevision(expectedRevision)
        var next = state
        next.profiles[id] = settings; next.localEditedAt = CloudSyncBytes.now(); try commit(next); await changed()
    }
    public func saveDefaults(_ defaults: AGSDefaults, expectedRevision: UInt64) async throws {
        try requireNoTransaction()
        try requirePublishedEvents(defaults)
        try requireStarted(); try BackendAGSValidation.check(defaults); try checkRevision(expectedRevision)
        var next = state; next.defaults = defaults; next.localEditedAt = CloudSyncBytes.now(); try commit(next); await changed()
    }
    /// Used by TAG import/owner delete while holding the existing profile transaction.
    public func removeProfile(_ id: String, expectedRevision: UInt64) async throws {
        try requireNoTransaction()
        try requireStarted(); try profileID(id); try checkRevision(expectedRevision)
        var next = state; next.profiles[id] = nil; next.localEditedAt = CloudSyncBytes.now(); try commit(next); await changed()
    }
    public func prepareProfileTransaction(_ id: String, settings: AGSAgentSettings, expectedRevision: UInt64) throws -> BackendAGSProfileTransaction {
        try prepareProfilesTransaction([id: settings], expectedRevision: expectedRevision)
    }
    /// One encrypted record transaction for an exact, prevalidated group.
    public func prepareProfilesTransaction(_ profiles: [String: AGSAgentSettings], expectedRevision: UInt64) throws -> BackendAGSProfileTransaction {
        try requireStarted(); try requireNoTransaction(); try checkRevision(expectedRevision); try persistence.writable()
        // One group publish carries at most one request's agents (save-many: 50 per request); not a cap on agents.
        guard !profiles.isEmpty, profiles.count <= BackendTAGAgentProfile.maximumPerCall else { throw BackendAGSValidation.bad("Save at most \(BackendTAGAgentProfile.maximumPerCall) agents' settings in one request.") }
        guard cipher.available() else { throw unavailable() }
        var next = state
        for (id, settings) in profiles {
            try profileID(id); try BackendAGSValidation.check(settings); next.profiles[id] = settings
        }
        next.localEditedAt = CloudSyncBytes.now()
        let before = try persistence.readOwnedBytes("ags-settings.json")
        guard persistence.ownership == .memory || before == persistedBytes else { throw CloudFailure.versionChanged }
        let plain = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        guard plain.utf8.count <= 2 * 1024 * 1024 else { throw BackendAGSValidation.bad("Agent settings are too large.") }
        let encrypted: Data
        do { encrypted = try cipher.encrypt(plain, existingVault: before != nil) } catch { throw unavailable() }
        let record: NativeRPCValue = .object([.init("version", .number(1)), .init("encrypted", .string(encrypted.base64EncodedString()))])
        let token = UUID(); transaction = (token, next)
        return .init(token: token, exclusion: arrivalSettingsExclusion, persistence: persistence, before: before, after: try record.encodedJSON(pretty: true),
            arrivalAuthority: BackendArrivalW4AI.mutationAuthority, keyAuthority: BackendArrivalW3Keys.mutationAuthority,
            accountLifetime: CloudArrivalWriteLifetime.current)
    }
    /// TAG calls this only after all owned files have been published. Changes
    /// remain unpublished until TAG's canonical cache is committed as well.
    public func finishProfileTransaction(_ prepared: BackendAGSProfileTransaction) throws {
        guard let pending = transaction, pending.token == prepared.token else { throw BackendAGSMCP.changed() }
        if persistence.ownership != .memory, try persistence.readOwnedBytes("ags-settings.json") != prepared.after {
            throw NativeRPCError(code: "settings-changed", message: "The prepared agent settings were not published intact.")
        }
        try arrivalSettingsExclusion.withExclusive {
            try prepared.withMutation {
                state = pending.next; revision += 1; transaction = nil
                persistedBytes = prepared.after
                cloudCaptureWritten()
            }
        }
    }
    public func cancelProfileTransaction(_ prepared: BackendAGSProfileTransaction) throws {
        guard transaction?.token == prepared.token else { throw BackendAGSMCP.changed() }
        if persistence.ownership != .memory, try persistence.readOwnedBytes("ags-settings.json") != prepared.before {
            throw NativeRPCError(code: "settings-rollback-failed", message: "Agent settings rollback did not restore the original record.")
        }
        persistedBytes = prepared.before
        transaction = nil
    }
    public func announceProfileTransaction() async { arrivalDidChange(); await changed() }
    public func arrivalObservation() -> BackendArrivalW4AI.Observation {
        let id = UUID(), stream = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
        arrivalObservers[id] = stream.continuation
        return .init(events: stream.stream, cancel: { await self.removeArrivalObserver(id) })
    }
    private func removeArrivalObserver(_ id: UUID) { arrivalObservers.removeValue(forKey: id)?.finish() }
    private func arrivalDidChange() {
        for observer in arrivalObservers.values { observer.yield(.sourceChanged("ai-settings")) }
    }
    /// Only the person's settings travel. Arrival journals belong to this Mac.
    public struct CloudSettings: Codable, Sendable, Equatable {
        public var defaults: AGSDefaults
        public var profiles: [String: AGSAgentSettings]
    }
    public func cloudSettingsNeverSaved() throws -> Bool {
        try requireStarted()
        return persistedBytes == nil && state.defaults == AGSDefaults() && state.profiles.isEmpty
    }
    /// fix11 D10: when this Mac's own settings were last changed here, for dating its first Cloud version. Settings
    /// saved before this was recorded fall back to this Mac's newest own agent-options change; nil when neither is known.
    public func cloudSettingsEditedAt() throws -> Int64? {
        try requireStarted()
        if let at = state.localEditedAt { return at }
        return (try? cloudArchive?.ownOperations())?.map(\.createdAt).max()
    }
    public func cloudSettingsBytes() throws -> Data {
        try requireStarted()
        guard transaction == nil, cipher.available() else { throw unavailable() }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return try CloudSecretsCanonical.encode(Self.homes(CloudSettings(defaults: state.defaults, profiles: state.profiles)) {
            BackendCloudPortableIntent.export($0, home: home)
        })
    }
    /// Working folders, environment values and hook commands below the person's home travel
    /// home-relative, so each Mac starts its agents in its own folders.
    static func homes(_ settings: CloudSettings, _ map: (String) -> String) -> CloudSettings {
        func agent(_ value: AGSAgentSettings) -> AGSAgentSettings {
            var value = value
            value.workingFolder = value.workingFolder.map(map)
            value.environment = value.environment.mapValues(map)
            value.hooks = value.hooks.map { hook in var hook = hook; hook.command = map(hook.command); hook.matcher = hook.matcher.map(map); return hook }
            return value
        }
        var result = settings
        result.defaults.providers = settings.defaults.providers.mapValues(agent)
        result.defaults.hooks = settings.defaults.hooks.map { hook in var hook = hook; hook.command = hook.command.map(map); return hook }
        result.profiles = settings.profiles.mapValues(agent)
        return result
    }
    /// True when everything in the arrived document is already here (local-only profiles may sit beside it).
    public func cloudSettingsContain(_ bytes: Data) throws -> Bool {
        guard let incoming = try? JSONDecoder().decode(CloudSettings.self, from: bytes) else { return false }
        let current = try JSONDecoder().decode(CloudSettings.self, from: cloudSettingsBytes())
        return incoming.defaults == current.defaults && incoming.profiles.allSatisfy { current.profiles[$0.key] == $0.value }
    }
    public func cloudSettingsApply(_ bytes: Data, expecting: String?) async throws -> CloudApplyStatus {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let incoming = Self.homes(try JSONDecoder().decode(CloudSettings.self, from: bytes)) { BackendCloudPortableIntent.place($0, home: home) }
        try BackendAGSValidation.check(incoming.defaults)
        try requirePublishedEvents(incoming.defaults)
        for (id, settings) in incoming.profiles { try profileID(id); try BackendAGSValidation.check(settings) }
        let current = try cloudSettingsBytes()
        if current == bytes { return .alreadyPresent }
        guard try cloudSettingsNeverSaved() || expecting == CloudSyncBytes.hash(current) else { return .keptBoth }
        var next = state
        // An agent profile only this Mac has is never removed because the other Mac lacks it.
        next.defaults = incoming.defaults; next.profiles = state.profiles.merging(incoming.profiles) { _, arrived in arrived }
        if next == state { return .alreadyPresent }
        try commit(next)
        await changed()
        return .applied
    }

    // MARK: Cloud (lane A2). Options travel without environment, hooks or working folder (those are secrets or this
    // Mac's paths). They are written only through this vault's own commit: no side file is merged at start, so a
    // deleted option stays deleted (finding 3), and a locked vault starts nothing and launches nothing (finding 4).
    public func cloudAttach(_ account: CloudBrainAgentsAccount) throws {
        if cloudArchive == nil { cloudArchive = .init(ownerDirectory: persistence.ownership == .memory ? nil : persistence.directory, namespace: "agent-options", domains: ["agent-options"]) }
        try cloudArchive!.attach(account)
    }
    public func cloudDetach() { cloudArchive?.detach() }
    private static func cloudRecords(_ state: BackendAGSState) throws -> [CloudBrainAgentsRecord] {
        var records: [CloudBrainAgentsRecord] = []
        for (kind, rows) in [("profile", state.profiles), ("default", state.defaults.providers)] {
            for id in rows.keys.sorted() {
                records.append(.init(domain: "agent-options", id: kind + ":" + id,
                    value: .object([.init("kind", .string(kind)), .init("id", .string(id)), .init("settings", try BackendAGSCodec.value(CloudBrainAgentsOptions.portable(rows[id]!)))])))
            }
        }
        return records
    }
    private func cloudCaptureWritten() {
        guard !cloudImporting, cloudArchive?.attached == true else { return }
        do { try cloudArchive!.capture(try Self.cloudRecords(state), sourceID: "agent-options", complete: true) } catch { cloudCaptureFailed = true }
    }
    private static let cloudBlocked = ["Hook, environment and working-folder values stay on this Mac; their secret parts belong to Cloud secrets."]
    /// While the vault is locked there is nothing readable to count, and the source says so.
    public func cloudOptionsInventory() throws -> [CloudCoverage] {
        guard started else {
            return [.init(sourceId: "agent-options", inventoryRow: "I10", complete: false, items: 0, bytes: 0,
                blockedReasons: ["The encrypted agent options are locked on this Mac; nothing was read or exported."])]
        }
        let failed = cloudCaptureFailed ? ["A save on this Mac could not be recorded for the Cloud yet; the next save or snapshot records it."] : []
        return [try BackendCloudBrainAgentsSupport.coverage(row: "I10", sourceID: "agent-options", records: try Self.cloudRecords(state),
            blocked: Self.cloudBlocked + failed, attention: cloudArchive?.attention() ?? [])]
    }
    public func cloudOptionsSnapshot(cut: CloudSnapshotCut) throws -> CloudBrainAgentsExport {
        try requireStarted()
        guard transaction == nil else { throw CloudFailure.versionChanged }
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        // `state` changes only after a successful commit, so it is exactly what the vault holds.
        try cloudArchive!.capture(try Self.cloudRecords(state), sourceID: "agent-options", complete: true)
        cloudCaptureFailed = false
        return .init(operations: try cloudArchive!.ownOperations(), coverage: try cloudOptionsInventory())
    }
    private func cloudShape() -> CloudBrainAgentsShape {
        CloudBrainAgentsShape(show: { op, payload in
            guard let kind = payload["kind"].string, let id = payload["id"].string, op.entityId == kind + ":" + id,
                  kind == "profile" || kind == "default", Set((payload.fields ?? []).map(\.key)) == ["kind", "id", "settings"] else { throw CloudFailure.invalidRequest }
            let settings = try BackendAGSCodec.decode(AGSAgentSettings.self, payload["settings"])
            guard CloudBrainAgentsOptions.isPortable(settings) else { throw CloudFailure.invalidRequest }
            try BackendAGSValidation.check(settings)
            if kind == "default" { guard AGSCapabilities.providers.contains(id) else { throw CloudFailure.unsupportedFormat } }
            return payload
        })
    }
    public func cloudOptionsImport(_ operations: [CloudOperation]) throws -> [CloudItemResult] {
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        // A locked vault keeps every option in history and shows none; nothing is written beside the vault.
        let writable = started && transaction == nil && cipher.available() && (try? persistence.writable()) != nil
        let current = Dictionary(try Self.cloudRecords(state).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        cloudImporting = true
        let results: [CloudItemResult]
        do {
            results = try cloudArchive!.importing(operations, current: { current[$0] }, shape: cloudShape(),
                validate: { items in writable ? [:] : Dictionary(items.map { ($0.key, "the encrypted agent options are locked on this Mac") }, uniquingKeysWith: { a, _ in a }) },
                write: { try self.cloudWrite($0) })
        } catch { cloudImporting = false; throw error }
        cloudImporting = false
        return results
    }
    /// Shows options that waited for the vault to unlock.
    public func cloudOptionsRefresh() throws -> Int {
        try requireStarted()
        guard transaction == nil, cipher.available() else { throw unavailable() }
        guard cloudArchive?.attached == true else { throw CloudFailure.gateClosed }
        let current = Dictionary(try Self.cloudRecords(state).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        cloudImporting = true; defer { cloudImporting = false }
        return try cloudArchive!.refresh(current: { current[$0] }, shape: cloudShape(), write: { try self.cloudWrite($0) })
    }
    private func cloudWrite(_ items: [CloudBrainAgentsProjection]) throws -> [String: NativeRPCValue?] {
        var next = state
        for item in items {
            guard let image = item.image, let kind = image["kind"].string, let id = image["id"].string else { continue }
            var settings = try BackendAGSCodec.decode(AGSAgentSettings.self, image["settings"])
            // This Mac's own environment, hooks and folder stay with its profile.
            let existing = kind == "profile" ? next.profiles[id] : next.defaults.providers[id]
            if let existing { settings.environment = existing.environment; settings.hooks = existing.hooks; settings.workingFolder = existing.workingFolder }
            try BackendAGSValidation.check(settings)
            if kind == "profile" { try profileID(id); next.profiles[id] = settings } else { next.defaults.providers[id] = settings }
        }
        if next != state { try commit(next) }
        let after = Dictionary(try Self.cloudRecords(state).map { ($0.key, $0.value.raw) }, uniquingKeysWith: { first, _ in first })
        return Dictionary(items.map { ($0.key, after[$0.key]) }, uniquingKeysWith: { first, _ in first })
    }
    public func cloudOptionsRetained(_ operations: [CloudOperation]) throws -> Bool { try cloudArchive?.retained(operations) ?? false }
    public func cloudOptionsVersions() throws -> [CloudOperation] { try cloudArchive?.revisions() ?? [] }
    public func cloudOptionsOwnChanges(after: String?, limit: Int) throws -> [CloudOperation] { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.ownChanges(after: after, limit: limit) }
    public func cloudOptionsCursor() throws -> String? { guard let cloudArchive else { throw CloudFailure.gateClosed }; return try cloudArchive.cursor() }
    public func cloudOptionsSaveCursor(_ value: String) throws { guard cloudArchive != nil else { throw CloudFailure.gateClosed }; try cloudArchive!.saveCursor(value) }
    public func cloudOptionsNotices() -> AsyncStream<Void> {
        guard cloudArchive != nil else { return AsyncStream { $0.finish() } }
        return cloudArchive!.notices()
    }
    public func arrivalOriginal(subject: String, recordID: String) throws -> BackendArrivalAISettings.OwnedOriginal? {
        try requireStarted()
        try CloudArrivalWire.uuid(subject)
        guard state.arrivalPending?[subject]?[recordID] == nil else { throw BackendArrivalAISettings.Failure.settingsNotReady }
        return state.arrivalOriginals?[subject]?[recordID]
    }

    public func arrivalCurrentSettings(subject: String, recordID: String, destination: URL,
        withCapture: @Sendable (String, () throws -> Void) throws -> Void) throws -> BackendArrivalAISettings.LocalState {
        var result: BackendArrivalAISettings.LocalState?
        try withCapture(recordID) {
            result = try arrivalCurrentSettingsLocked(subject: subject, recordID: recordID, destination: destination)
        }
        guard let result else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
        return result
    }
    private func arrivalCurrentSettingsLocked(subject: String, recordID: String, destination: URL) throws -> BackendArrivalAISettings.LocalState {
        let original = try arrivalOriginal(subject: subject, recordID: recordID)
        let bytes = try BackendAccountFiles.boundedRead(destination, maximum: 8 * 1024 * 1024)
        guard let bytes else {
            guard original == nil else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
            return .available(record: nil, revision: nil)
        }
        let hash = CloudSecretsCrypto.hash(bytes)
        guard let original, original.diskSHA256 == hash else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
        return .available(record: original.record, revision: hash)
    }

    public func arrivalRememberOriginal(_ original: BackendArrivalAISettings.OwnedOriginal,
        subject: String, authority: BackendArrivalW4AI.Authority, expectedRevision: UInt64) throws {
        try requireStarted(); try requireNoTransaction(); try checkRevision(expectedRevision)
        guard subject == authority.subject else { throw ArrivalFailure.identityMismatch }
        try CloudArrivalWire.uuid(subject)
        if let previous = state.arrivalOriginals?[subject]?[original.record.recordId] {
            guard previous == original else { throw CloudFailure.versionChanged }
            return
        }
        // Legacy supplied originals may lack per-field custody. Preserve their
        // provenance without inventing secret descriptors; the active adapter
        // admits associations through arrivalAdmit before publishing.
        var next = state
        if next.arrivalOriginals == nil { next.arrivalOriginals = [:] }
        next.arrivalOriginals?[subject, default: [:]][original.record.recordId] = original
        try authority.withMutation { try commit(next) }
    }

    /// Caller holds the real B1 placement exclusion/account lock; the attachment
    /// guard and the disk/owner CAS are acquired at this synchronous final write.
    /// `retain` is the same actual kind keeper transaction, never a no-op callback.
    public func arrivalCommit(_ placement: BackendArrivalAISettings.Placement, originalEntry: ArrivalEntry,
        authority: BackendArrivalW4AI.Authority,
        withPlacement: @Sendable (ArrivalEntry, URL, () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt,
        retain: @escaping @Sendable (BackendArrivalAISettings.OwnedOriginal) throws -> Void) throws {
        try requireStarted(); try requireNoTransaction()
        try BackendArrivalAISettings.validate(placement.record)
        guard originalEntry.recordId == placement.record.recordId, originalEntry.kind == "ai-settings" else {
            throw BackendArrivalAISettings.Failure.invalidRecord
        }
        let destination = URL(fileURLWithPath: placement.destination)
        _ = try withPlacement(originalEntry, destination) {
            try authority.withAttachmentMutation(under: authority.lifetime) {
                let bytes = try BackendAccountFiles.boundedRead(destination, maximum: 8 * 1024 * 1024)
                let hash = bytes.map { CloudSecretsCrypto.hash($0) }
                let id = placement.record.recordId
                let known = state.arrivalOriginals?[authority.subject]?[id]
                let original = try BackendArrivalAISettings.OwnedOriginal(record: placement.record,
                    entry: originalEntry, diskSHA256: CloudSecretsCrypto.hash(placement.bytes))
                let accepted = state.arrivalAccepted?[authority.subject]?[id]?[originalEntry.versionId]
                if let known, known.entry != originalEntry {
                    guard accepted?.entry == originalEntry else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
                }
                let pending = state.arrivalPending?[authority.subject]?[id]
                if let pending {
                    guard pending.original == original, pending.expectedSHA256 == placement.expectedRevision,
                        hash == placement.expectedRevision || hash == original.diskSHA256 else { throw CloudFailure.versionChanged }
                } else {
                    guard hash == placement.expectedRevision else { throw CloudFailure.versionChanged }
                    if let bytes {
                        guard let known, known.diskSHA256 == CloudSecretsCrypto.hash(bytes) else {
                            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
                        }
                        try retain(known)
                    }
                    var prepared = state
                    if prepared.arrivalPending == nil { prepared.arrivalPending = [:] }
                    prepared.arrivalPending?[authority.subject, default: [:]][id] = .init(original: original, expectedSHA256: placement.expectedRevision)
                    // The immutable original and recovery intent are durable
                    // before an interrupted write can change the physical file.
                    try commit(prepared)
                }
                if hash != original.diskSHA256 {
                    try BackendAccountFiles.writeAtomic(placement.bytes, to: destination)
                }
                guard chmod(destination.path, mode_t(placement.mode)) == 0,
                    try BackendAccountFiles.boundedRead(destination, maximum: 8 * 1024 * 1024) == placement.bytes else {
                    throw CloudFailure.checksumMismatch
                }
                var next = state
                if next.arrivalOriginals == nil { next.arrivalOriginals = [:] }
                next.arrivalOriginals?[authority.subject, default: [:]][id] = original
                next.arrivalPending?[authority.subject]?[id] = nil
                if let accepted {
                    let previous = state.arrivalFieldOriginals?[authority.subject]?[id]
                    var fields: [String: BackendAGSArrivalFieldOriginals.Field] = [:]
                    for (pointer, value) in placement.record.fields {
                        if let old = previous?.fields[pointer], old.value == value { fields[pointer] = old }
                        else {
                            let refs = value.bindings.compactMap { binding -> String? in
                                if case .secret(let ref) = binding.projection { return ref }; return nil
                            }.sorted()
                            fields[pointer] = .init(originalId: originalEntry.versionId,
                                parents: previous?.fields[pointer].map { [$0.originalId] } ?? originalEntry.parents,
                                entryVersion: originalEntry.versionId, value: value, materialReferences: refs)
                        }
                    }
                    if next.arrivalFieldOriginals == nil { next.arrivalFieldOriginals = [:] }
                    next.arrivalFieldOriginals?[authority.subject, default: [:]][id] = .init(entry: originalEntry,
                        fields: fields, material: accepted.material, provenance: "imported-original")
                    if let document = accepted.document {
                        if next.arrivalDocuments == nil { next.arrivalDocuments = [:] }
                        next.arrivalDocuments?[authority.subject, default: [:]][id] = document
                    }
                }
                try commit(next)
                return .init(recordId: originalEntry.recordId, versionId: originalEntry.versionId,
                    rawSha256: originalEntry.rawSha256, normalizedSha256: originalEntry.normalizedSha256)
            }
        }
    }

    /// Receiver-verified metadata is durably available before physical placement.
    /// This never changes the current local original or treats a descriptor as
    /// proof of physical bytes. The final writer consumes exactly this entry.
    public func arrivalAcceptMetadata(entry: ArrivalEntry, material: [String: BackendArrivalKeys.Sealed],
        projection: BackendArrivalDeclaredFields.Projection?, authority: BackendArrivalW4AI.Authority) throws {
        try requireStarted(); try requireNoTransaction()
        let record = try BackendAGSCodec.arrivalSettingsRecord(entry)
        guard Set(material.keys) == Set(record.secretRefs), material.allSatisfy({ $0.key == $0.value.reference }) else {
            throw BackendArrivalAISettings.Failure.invalidRecord
        }
        let document = projection.map { BackendAGSArrivalDocument(entryVersion: entry.versionId,
            ordinary: $0.ordinary, protectedFields: $0.protectedFields) }
        let accepted = BackendAGSArrivalAcceptance(entry: entry, material: material, document: document)
        if let previous = state.arrivalAccepted?[authority.subject]?[entry.recordId]?[entry.versionId] {
            guard previous == accepted else { throw CloudFailure.idReused }; return
        }
        var next = state
        if next.arrivalAccepted == nil { next.arrivalAccepted = [:] }
        next.arrivalAccepted?[authority.subject, default: [:]][entry.recordId, default: [:]][entry.versionId] = accepted
        try authority.withMutation { try commit(next) }
    }

    public func arrivalEntries(subject: String) throws -> [ArrivalEntry] {
        try requireStarted(); try CloudArrivalWire.uuid(subject)
        guard state.arrivalPending?[subject]?.isEmpty != false else { throw BackendArrivalAISettings.Failure.settingsNotReady }
        return (state.arrivalOriginals?[subject] ?? [:]).values.map(\.entry).sorted { $0.recordId < $1.recordId }
    }
    public func arrivalAssociations(subject: String, recordID: String) throws -> BackendAGSArrivalFieldOriginals? {
        try requireStarted(); try CloudArrivalWire.uuid(subject)
        return state.arrivalFieldOriginals?[subject]?[recordID]
    }

    public func arrivalDocument(subject: String, recordID: String) throws -> BackendAGSArrivalDocument? {
        try requireStarted(); try CloudArrivalWire.uuid(subject)
        return state.arrivalDocuments?[subject]?[recordID]
    }

    /// Admission and association persistence share the actual AGS writer/CAS.
    /// Only opaque sealed descriptors are stored here; no secret scalar is put
    /// into the portable settings record or into an ordinary keeper.
    public func arrivalAdmit(_ original: BackendArrivalAISettings.OwnedOriginal,
        material: [String: BackendArrivalKeys.Sealed], subject: String,
        authority: BackendArrivalW4AI.Authority, expectedRevision: UInt64,
        imported: Bool, document: BackendAGSArrivalDocument? = nil,
        finalCommit: @Sendable (() throws -> Void) throws -> Void = { try $0() }) throws {
        try requireStarted(); try requireNoTransaction(); try checkRevision(expectedRevision)
        guard subject == authority.subject else { throw ArrivalFailure.identityMismatch }
        try CloudArrivalWire.uuid(subject)
        guard try BackendAGSCodec.arrivalSettingsRecord(original.entry) == original.record,
            Set(material.keys) == Set(original.record.secretRefs),
            material.allSatisfy({ $0.key == $0.value.reference }) else { throw BackendArrivalAISettings.Failure.invalidRecord }
        let id = original.record.recordId
        guard state.arrivalPending?[subject]?[id] == nil else { throw BackendArrivalAISettings.Failure.settingsNotReady }
        let previous = state.arrivalOriginals?[subject]?[id]
        let associations = state.arrivalFieldOriginals?[subject]?[id]
        if let previous, previous.entry.versionId == original.entry.versionId {
            guard previous == original else { throw CloudFailure.idReused }
            if let associations {
                guard associations.material == material else { throw CloudFailure.idReused }
                if let document {
                    if let existing = state.arrivalDocuments?[subject]?[id] {
                        guard existing == document else { throw CloudFailure.idReused }; return
                    }
                } else { return }
            }
        } else if let previous {
            guard original.entry.parents.contains(previous.entry.versionId) else { throw CloudFailure.versionChanged }
            try arrivalRetainOriginal(previous, subject: subject, authority: authority)
        }
        var fields: [String: BackendAGSArrivalFieldOriginals.Field] = [:]
        for (pointer, value) in original.record.fields {
            let refs = value.bindings.compactMap { binding -> String? in
                if case .secret(let reference) = binding.projection { return reference }; return nil
            }.sorted()
            if let old = associations?.fields[pointer], old.value == value {
                fields[pointer] = old
            } else {
                fields[pointer] = .init(originalId: original.entry.versionId,
                    parents: associations?.fields[pointer].map { [$0.originalId] } ?? original.entry.parents,
                    entryVersion: original.entry.versionId, value: value, materialReferences: refs)
            }
        }
        var next = state
        if next.arrivalOriginals == nil { next.arrivalOriginals = [:] }
        if next.arrivalFieldOriginals == nil { next.arrivalFieldOriginals = [:] }
        if let document {
            guard document.entryVersion == original.entry.versionId else { throw ArrivalFailure.identityMismatch }
            if next.arrivalDocuments == nil { next.arrivalDocuments = [:] }
            next.arrivalDocuments?[subject, default: [:]][id] = document
        }
        next.arrivalOriginals?[subject, default: [:]][id] = original
        next.arrivalFieldOriginals?[subject, default: [:]][id] = .init(entry: original.entry,
            fields: fields, material: material, provenance: imported ? "imported-original" : "first-local-observation")
        try finalCommit { try authority.withMutation { try commit(next) } }
    }

    /// First local observation is durable once. A rescan of identical content
    /// returns the same entry; a real edit descends from the retained original.
    public func arrivalSettingsEntry(_ record: BackendArrivalAISettings.Record,
        diskSHA256: String, material: [String: BackendArrivalKeys.Sealed],
        authority: BackendArrivalW4AI.Authority, keyEpoch: Int, at: Int64,
        projection: BackendArrivalDeclaredFields.Projection? = nil,
        finalCommit: @Sendable (() throws -> Void) throws -> Void = { try $0() }) throws -> ArrivalEntry {
        try requireStarted()
        let old = try arrivalOriginal(subject: authority.subject, recordID: record.recordId)
        if let old, old.record == record, old.diskSHA256 == diskSHA256,
            state.arrivalFieldOriginals?[authority.subject]?[record.recordId] != nil,
            projection == nil || state.arrivalDocuments?[authority.subject]?[record.recordId] != nil { return old.entry }
        let entry: ArrivalEntry
        if let old, old.record == record, old.diskSHA256 == diskSHA256 { entry = old.entry }
        else {
            entry = try BackendAGSCodec.arrivalSettingsEntry(record, versionId: UUID().uuidString.lowercased(),
                parents: old.map { [$0.entry.versionId] } ?? [], deviceId: authority.deviceId,
                keyEpoch: keyEpoch, at: max(at, old?.entry.modifiedAt ?? 0))
        }
        try arrivalAdmit(.init(record: record, entry: entry, diskSHA256: diskSHA256), material: material,
            subject: authority.subject, authority: authority, expectedRevision: revision, imported: false,
            document: projection.map { .init(entryVersion: entry.versionId, ordinary: $0.ordinary, protectedFields: $0.protectedFields) },
            finalCommit: finalCommit)
        return entry
    }

    public func arrivalPrepareAsset(_ original: BackendArrivalAISettings.OwnedOriginal,
        expectedSHA256: String?, authority: BackendArrivalW4AI.Authority,
        finalCommit: @Sendable (() throws -> Void) throws -> Void = { try $0() }) throws {
        try requireStarted(); try requireNoTransaction()
        guard original.record.format == .asset,
            try BackendAGSCodec.arrivalSettingsRecord(original.entry) == original.record else {
            throw BackendArrivalAISettings.Failure.invalidRecord
        }
        let id = original.record.recordId
        // An interrupted final write needs the custody owner's settlement, not
        // a guessed new/hand-deleted distinction or an automatic overwrite.
        guard state.arrivalPending?[authority.subject]?[id] == nil else {
            throw BackendArrivalAISettings.Failure.settingsNotReady
        }
        if let previous = state.arrivalOriginals?[authority.subject]?[id] {
            guard previous.diskSHA256 == expectedSHA256 else { throw CloudFailure.versionChanged }
            try arrivalRetainOriginal(previous, subject: authority.subject, authority: authority)
        } else if expectedSHA256 != nil { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
        var next = state
        if next.arrivalPending == nil { next.arrivalPending = [:] }
        next.arrivalPending?[authority.subject, default: [:]][id] = .init(original: original, expectedSHA256: expectedSHA256)
        try finalCommit { try authority.withMutation { try commit(next) } }
    }

    public func arrivalCommitAsset(_ original: BackendArrivalAISettings.OwnedOriginal,
        material: [String: BackendArrivalKeys.Sealed], authority: BackendArrivalW4AI.Authority,
        withCommit: @Sendable (() throws -> Void) throws -> Void,
        publish: @escaping @Sendable () throws -> BackendArrivalAISettings.AssetReadBack) throws {
        try requireStarted(); try requireNoTransaction()
        let id = original.record.recordId, subject = authority.subject
        guard let pending = state.arrivalPending?[subject]?[id], pending.original == original,
            Set(material.keys) == Set(original.record.secretRefs),
            material.allSatisfy({ $0.key == $0.value.reference }),
            let field = original.record.fields[""], original.record.format == .asset else {
            throw BackendArrivalAISettings.Failure.invalidRecord
        }
        try withCommit {
            // G02 has acquired this exact account; acquire only W4's attachment
            // and the paired key attachment, never recursively its account lock.
            try authority.withAttachmentMutation(under: authority.lifetime) {
                try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount {
                    let readback = try publish()
                    guard readback.rawBytes == original.record.rawBytes,
                        readback.rawSha256 == original.diskSHA256,
                        readback.mode == (original.record.executable ? 0o700 : 0o600) else { throw CloudFailure.checksumMismatch }
                    let old = state.arrivalFieldOriginals?[subject]?[id]?.fields[""]
                    var next = state
                    if next.arrivalOriginals == nil { next.arrivalOriginals = [:] }
                    if next.arrivalFieldOriginals == nil { next.arrivalFieldOriginals = [:] }
                    let refs = original.record.secretRefs
                    let associated = old?.value == field ? old : .init(originalId: original.entry.versionId,
                        parents: old.map { [$0.originalId] } ?? original.entry.parents,
                        entryVersion: original.entry.versionId, value: field, materialReferences: refs)
                    guard let associated else { throw BackendArrivalAISettings.Failure.invalidRecord }
                    next.arrivalFieldOriginals?[subject, default: [:]][id] = .init(entry: original.entry,
                        fields: ["": associated], material: material, provenance: "imported-original")
                    next.arrivalOriginals?[subject, default: [:]][id] = original
                    next.arrivalPending?[subject]?[id] = nil
                    try commit(next)
                }
            }
        }
    }

    /// The synchronous loser callback used by B5 runs in the real file writer's
    /// final exclusion. Its immutable encrypted receipt belongs to this AGS
    /// owner, not to an alternate raw-content store or a detached task.
    public nonisolated func arrivalRetainOriginal(_ original: BackendArrivalAISettings.OwnedOriginal,
        subject: String, authority: BackendArrivalW4AI.Authority) throws {
        guard subject == authority.subject else { throw ArrivalFailure.identityMismatch }
        try authority.withMutation { try arrivalRetention.retain(original, subject: subject) }
    }
    public nonisolated func arrivalRetainedOriginal(subject: String, recordID: String, versionID: String) throws
        -> BackendArrivalAISettings.OwnedOriginal? {
        try arrivalRetention.read(subject: subject, recordID: recordID, versionID: versionID)
    }

    public nonisolated func arrivalRetainedAssociations(subject: String, recordID: String, versionID: String) throws
        -> BackendAGSArrivalFieldOriginals? {
        try arrivalRetention.associations(subject: subject, recordID: recordID, versionID: versionID)
    }

    private final class ArrivalRetention: @unchecked Sendable {
        private let lock = NSLock()
        private let persistence: BackendTaskPersistence
        private let cipher: any BackendAccountVaultCipher
        init(persistence: BackendTaskPersistence, cipher: any BackendAccountVaultCipher) {
            self.persistence = persistence; self.cipher = cipher
        }
        private func name(_ subject: String, _ id: String, _ version: String) throws -> String {
            try CloudArrivalWire.uuid(subject); try CloudArrivalWire.recordId(id); try CloudArrivalWire.uuid(version)
            return "ags-arrival-" + CloudSyncBytes.hash(Data((subject + "\0" + id + "\0" + version).utf8)) + ".json"
        }
        private struct Envelope: Codable {
            let subject: String
            let original: BackendArrivalAISettings.OwnedOriginal
            let associations: BackendAGSArrivalFieldOriginals?
            let document: BackendAGSArrivalDocument?
        }
        func retain(_ original: BackendArrivalAISettings.OwnedOriginal, subject: String) throws {
            try lock.withLock {
                let file = try name(subject, original.record.recordId, original.entry.versionId)
                let writer = try BackendAccountWriterLease(file: persistence.file(file))
                try withExtendedLifetime(writer) {
                    if let existing = try readUnlocked(subject: subject, recordID: original.record.recordId, versionID: original.entry.versionId) {
                        guard existing == original else { throw CloudFailure.idReused }; return
                    }
                    let current = try currentState()
                    let associations = current?.arrivalFieldOriginals?[subject]?[original.record.recordId]
                    let document = current?.arrivalDocuments?[subject]?[original.record.recordId]
                    let payload = try JSONEncoder().encode(Envelope(subject: subject, original: original,
                        associations: associations?.entry == original.entry ? associations : nil,
                        document: document?.entryVersion == original.entry.versionId ? document : nil))
                    let encrypted = try cipher.encrypt(String(decoding: payload, as: UTF8.self), existingVault: true)
                    try persistence.write(file, value: .object([.init("encrypted", .string(encrypted.base64EncodedString()))]))
                    guard try readUnlocked(subject: subject, recordID: original.record.recordId, versionID: original.entry.versionId) == original else {
                        throw CloudFailure.checksumMismatch
                    }
                }
            }
        }
        func read(subject: String, recordID: String, versionID: String) throws -> BackendArrivalAISettings.OwnedOriginal? {
            try lock.withLock { try readUnlocked(subject: subject, recordID: recordID, versionID: versionID) }
        }
        private func currentState() throws -> BackendAGSState? {
            guard let value = try persistence.read("ags-settings.json") else { return nil }
            guard value["version"].number == 1,
                let encrypted = value["encrypted"].string.flatMap({ Data(base64Encoded: $0) }) else { throw CloudFailure.checksumMismatch }
            return try JSONDecoder().decode(BackendAGSState.self, from: Data(cipher.decrypt(encrypted).utf8))
        }
        func associations(subject: String, recordID: String, versionID: String) throws -> BackendAGSArrivalFieldOriginals? {
            try lock.withLock { try envelope(subject: subject, recordID: recordID, versionID: versionID)?.associations }
        }
        private func readUnlocked(subject: String, recordID: String, versionID: String) throws -> BackendArrivalAISettings.OwnedOriginal? {
            try envelope(subject: subject, recordID: recordID, versionID: versionID)?.original
        }
        private func envelope(subject: String, recordID: String, versionID: String) throws -> Envelope? {
            guard let value = try persistence.read(try name(subject, recordID, versionID)) else { return nil }
            guard let encrypted = value["encrypted"].string.flatMap({ Data(base64Encoded: $0) }), cipher.available() else {
                throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
            }
            let bytes = Data(try cipher.decrypt(encrypted).utf8)
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            let original = envelope.original
            guard envelope.subject == subject, original.record.recordId == recordID, original.entry.versionId == versionID,
                try BackendAGSCodec.arrivalSettingsRecord(original.entry) == original.record else { throw CloudFailure.checksumMismatch }
            guard envelope.associations == nil || envelope.associations?.entry == original.entry,
                envelope.document == nil || envelope.document?.entryVersion == original.entry.versionId else {
                throw CloudFailure.checksumMismatch
            }
            return envelope
        }
    }

    private func requireNoTransaction() throws {
        guard transaction == nil else { throw NativeRPCError(code: "settings-saving", message: "The combined agent profile save is still running. Try again after it finishes.") }
    }
    private func requirePublishedEvents(_ defaults: AGSDefaults) throws {
        guard defaults.hooks.allSatisfy({ !$0.enabled || supportedAppEvents.contains($0.event) }) else {
            throw NativeRPCError(code: "unavailable", message: "This host does not publish that hook event yet. Keep the hook disabled until its actual producer is installed.")
        }
    }
    private func commit(_ next: BackendAGSState) throws {
        if Self.reservedSettingsWriter { try commitWithSettingsExclusion(next) }
        else { try arrivalSettingsExclusion.withExclusive { try commitWithSettingsExclusion(next) } }
    }
    private func commitWithSettingsExclusion(_ next: BackendAGSState) throws {
        try persistence.writable()
        guard cipher.available() else { throw unavailable() }
        let plain = String(decoding: try JSONEncoder().encode(next), as: UTF8.self)
        guard plain.utf8.count <= 2 * 1024 * 1024 else { throw BackendAGSValidation.bad("Agent settings are too large.") }
        let exists = try persistence.read("ags-settings.json") != nil
        let blob: Data
        do { blob = try cipher.encrypt(plain, existingVault: exists) } catch { throw unavailable() }
        let record = NativeRPCValue.object([.init("version", .number(1)), .init("encrypted", .string(blob.base64EncodedString()))])
        let encoded = try record.encodedJSON(pretty: true)
        try BackendArrivalW4AI.withCurrentOwnerMutation {
            guard try persistence.ownership == .memory || persistence.readOwnedBytes("ags-settings.json") == persistedBytes else {
                throw CloudFailure.versionChanged
            }
            try persistence.writeBytes("ags-settings.json", data: encoded)
            guard try persistence.ownership == .memory || persistence.readOwnedBytes("ags-settings.json") == encoded else {
                throw CloudFailure.checksumMismatch
            }
            persistedBytes = encoded
            state = next; revision += 1
            cloudCaptureWritten()
        }
        arrivalDidChange()
    }
    private func checkRevision(_ expected: UInt64) throws { guard expected == revision else { throw NativeRPCError(code: "settings-changed", message: "Agent settings changed while approval was open. Read them again before saving.") } }
    private func profileID(_ id: String) throws { guard id.range(of: #"^[a-z0-9][a-z0-9-]{0,39}$"#, options: .regularExpression) != nil else { throw BackendAGSValidation.bad("Choose an existing task-agent identifier.") } }
    private func requireStarted() throws { guard started else { throw NativeRPCError(code: "unavailable", message: "Agent settings have not started.") } }
    private func unavailable() -> NativeRPCError { .init(code: "secure-store-unavailable", message: "The app's secure store is unavailable. Agent settings were kept unchanged.") }
}

extension BackendAGSCodec {
    /// The body is independently canonicalized at decoding; a raw-input echo
    /// cannot verify a projected document. Physical bytes retain their own hash
    /// and encrypted original reference inside the format-owner Record.
    public static func arrivalSettingsRecord(_ entry: ArrivalEntry) throws -> BackendArrivalAISettings.Record {
        try entry.validate()
        guard entry.kind == "ai-settings", entry.payloadType == "ai-settings-2", entry.removed == nil else {
            throw BackendArrivalAISettings.Failure.invalidRecord
        }
        let bytes = try CloudWire.canonical(entry.payload)
        guard entry.rawBytes.value == Int64(bytes.count), entry.rawSha256 == CloudSyncBytes.hash(bytes) else {
            throw CloudFailure.checksumMismatch
        }
        let record = try JSONDecoder().decode(BackendArrivalAISettings.Record.self, from: bytes)
        try BackendArrivalAISettings.validate(record)
        guard record.recordId == entry.recordId, record.files.first == entry.path,
            record.files.first?.projectId == entry.projectId, record.files.first?.rootId == entry.rootId,
            record.normalizedSha256 == entry.normalizedSha256 else { throw ArrivalFailure.identityMismatch }
        return record
    }
    public static func arrivalSettingsEntry(_ record: BackendArrivalAISettings.Record,
        versionId: String, parents: [String], deviceId: String, keyEpoch: Int, at: Int64) throws -> ArrivalEntry {
        try BackendArrivalAISettings.validate(record)
        let encoded = try CloudWire.canonical(record)
        let payload = try CloudWire.decode(CloudValue.self, from: encoded, maximumBytes: encoded.count)
        let entry = try ArrivalEntry(kind: "ai-settings", recordId: record.recordId,
            projectId: record.files.first?.projectId, rootId: record.files.first?.rootId,
            versionId: versionId, parents: parents, originDeviceId: deviceId, modifiedAt: at,
            storageClass: .brain, keyEpoch: keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
            path: record.files.first, payloadType: "ai-settings-2", payload: payload,
            rawBytes: ArrivalCounter(Int64(encoded.count)), rawSha256: CloudSyncBytes.hash(encoded),
            normalizedSha256: record.normalizedSha256, slices: [])
        guard try arrivalSettingsRecord(entry) == record else { throw CloudFailure.checksumMismatch }
        return entry
    }
}

public struct BackendAGSArrivalDocument: Codable, Equatable, Sendable {
    public let entryVersion: String
    public let ordinary: Data
    public let protectedFields: [String: BackendArrivalKeys.Sealed]
    public init(entryVersion: String, ordinary: Data, protectedFields: [String: BackendArrivalKeys.Sealed]) {
        self.entryVersion = entryVersion; self.ordinary = ordinary; self.protectedFields = protectedFields
    }
}
