import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// All key access is injected and occurs only after explicit open/use. No
/// plaintext fallback exists. The app may adapt BackendAccountKeychainCipher
/// with the original brand identity after taking exclusive backend ownership.
public struct BackendBrowserPasswordsCipher: Sendable {
    public let available: @Sendable () throws -> Bool
    public let decrypt: @Sendable (Data) throws -> String
    public let encrypt: @Sendable (String, Bool) throws -> Data
    public init(available: @escaping @Sendable () throws -> Bool,
                decrypt: @escaping @Sendable (Data) throws -> String,
                encrypt: @escaping @Sendable (String, Bool) throws -> Data) {
        self.available = available; self.decrypt = decrypt; self.encrypt = encrypt
    }
    public static func keychain(_ cipher: BackendAccountKeychainCipher,
                                available: @escaping @Sendable () throws -> Bool) -> Self {
        Self(available: available,
            decrypt: { try cipher.decrypt($0) }, encrypt: { try cipher.encrypt($0, existingVault: $1) })
    }
}

public struct BackendBrowserLoginSummary: Sendable, Equatable {
    public let profileID: String
    public let origin: String
    public let username: String
    public let updatedAt: Double
    public var wireValue: NativeRPCValue {
        .object([.init("profileId", .string(profileID)), .init("origin", .string(origin)), .init("username", .string(username)), .init("updatedAt", .number(updatedAt))])
    }
}

public struct BackendBrowserPasswordOutcome: Sendable {
    public let ok: Bool
    public let message: String
    /// Public so the app's native password sheet (NativeCompositionBrowser) can answer.
    public init(ok: Bool, message: String) { self.ok = ok; self.message = message }
    public var wireValue: NativeRPCValue { .object([.init("ok", .bool(ok)), .init("message", .string(message))]) }
}

/// This comes from native WebKit/tab ownership, never a page-supplied URL or
/// raw remote tab identifier. documentID must change on committed navigation.
public struct BackendBrowserPasswordTab: Sendable, Equatable {
    public let tabID: String
    public let profileID: String
    public let committedURL: String
    public let documentID: String
    public let isolated: Bool
    public let agentHolding: Bool
    public let documentFromAgent: Bool
    public let hasSignInForm: Bool
    public init(tabID: String, profileID: String, committedURL: String, documentID: String,
                isolated: Bool, agentHolding: Bool, documentFromAgent: Bool, hasSignInForm: Bool) {
        self.tabID = tabID; self.profileID = profileID; self.committedURL = committedURL; self.documentID = documentID
        self.isolated = isolated; self.agentHolding = agentHolding; self.documentFromAgent = documentFromAgent; self.hasSignInForm = hasSignInForm
    }
    public var origin: String? { BackendBrowserPasswords.origin(committedURL) }
}

public struct BackendBrowserPasswordFill: Sendable, Equatable {
    public let tabID: String
    public let profileID: String
    public let origin: String
    public let documentID: String
    public let username: String
    public var wireValue: NativeRPCValue {
        .object([.init("tabId", .string(tabID)), .init("origin", .string(origin)), .init("usernames", .array([.string(username)]))])
    }
}

public struct BackendBrowserPasswordOffer: Sendable {
    public let id: UUID
    public let tabID: String
    public let login: BackendBrowserLoginSummary
    public var wireValue: NativeRPCValue { login.wireValue }
}

/// The only sinks for cleartext passwords. These callbacks must remain native
/// app-internal; no RPC, logging, MCP structured output or Node bridge.
public struct BackendBrowserPasswordsHost: Sendable {
    public let tab: @Sendable (String) async throws -> BackendBrowserPasswordTab?
    public let fill: @Sendable (BackendBrowserPasswordFill, String, Bool) async throws -> Bool
    public let copy: @Sendable (String) async throws -> Void
    public let reveal: @Sendable (URL) async throws -> Void
    public init(tab: @escaping @Sendable (String) async throws -> BackendBrowserPasswordTab?,
                fill: @escaping @Sendable (BackendBrowserPasswordFill, String, Bool) async throws -> Bool,
                copy: @escaping @Sendable (String) async throws -> Void,
                reveal: @escaping @Sendable (URL) async throws -> Void) {
        self.tab = tab; self.fill = fill; self.copy = copy; self.reveal = reveal
    }
}

/// Compatible encrypted browser-logins.bin with v1 upgrade and v2 integrity
/// verification over ordered, uncleaned entries. Every public result is a
/// summary or boolean. Private entries never cross the native RPC seam.
public actor BackendBrowserPasswords {
    private struct Login: Sendable {
        let summary: BackendBrowserLoginSummary
        let password: String
        var cloudValue: BackendCloudBrowserPassword {
            .init(profileId: summary.profileID, origin: summary.origin, username: summary.username,
                password: password, updatedAt: summary.updatedAt)
        }
        var value: NativeRPCValue {
            // Keep source field order: JSON.stringify(entries) is the digest.
            .object([.init("profileId", .string(summary.profileID)), .init("origin", .string(summary.origin)),
                .init("username", .string(summary.username)), .init("password", .string(password)), .init("updatedAt", .number(summary.updatedAt))])
        }
    }
    public enum Fault: String, Sendable { case none, tampered, unreadable }
    public nonisolated let file: URL
    private var cipher: BackendBrowserPasswordsCipher
    private let requireWriter: BackendBrowserProfiles.RequireWriter
    private let host: BackendBrowserPasswordsHost
    private let requireProfile: @Sendable (String) async throws -> Void
    private var cloudFile: URL?
    private var activeFile: URL { cloudFile ?? file }
    private var fileStamp: String?
    private var streamed = false
    private var arrivalBinding: BackendBrowserArrivalBinding?
    private var arrivalKeeper: BackendProjectSecretFilesSavedDeleteOwner?
    private var opened = false
    private var entries: [Login] = []
    private var fault: Fault = .none
    private var pending: (offer: BackendBrowserPasswordOffer, login: Login, expected: BackendCloudBrowserPassword?)?
    private var forms: [String: BackendBrowserPasswordTab] = [:]
    private var revision: UInt64 = 0
    private var arrivalOriginals = BackendBrowserOriginalCatalog()
    private var arrivalIdentity: (device: String, epoch: Int)?
    private var arrivalOperations: [ObjectIdentifier: Int] = [:]
    private var arrivalWaiters: [ObjectIdentifier: [CheckedContinuation<Void, Never>]] = [:]
    private var arrivalListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    public init(dataRoot: URL, cipher: BackendBrowserPasswordsCipher, host: BackendBrowserPasswordsHost,
                requireWriter: @escaping BackendBrowserProfiles.RequireWriter,
                requireProfile: @escaping @Sendable (String) async throws -> Void) throws {
        try BackendBrowserProfilesFiles.validateRoot(dataRoot)
        file = dataRoot.standardizedFileURL.appendingPathComponent("browser-logins.bin")
        self.cipher = cipher; self.host = host; self.requireWriter = requireWriter; self.requireProfile = requireProfile
    }
    public func open(upgradeLegacy: Bool = true) throws {
        guard !opened else { return }
        arrivalOriginals = BackendBrowserOriginalCatalog()
        fileStamp = try BackendBrowserMetadataFile.fingerprint(activeFile)
        streamed = try BackendBrowserMetadataFile.isStream(activeFile)
        if streamed {
            do { try readPasswordStream(); opened = true }
            catch { entries = []; fault = .unreadable; opened = true }
            return
        }
        guard let raw = try BackendBrowserLegacyJSON.cipherInput(activeFile) else { opened = true; return }
        var legacy = false
        do {
            let text = try decryptBlob(raw)
            let decoded = try readLegacyPassword(text)
            entries = decoded.0; arrivalOriginals = decoded.1; legacy = decoded.2
            opened = true
        } catch LegacyPasswordFailure.tampered {
            entries = []; fault = .tampered; opened = true
        } catch {
            entries = []; fault = .unreadable; opened = true
        }
        // An upgrade is an opt-in write, guarded by the same owner as saving.
        // Failure keeps the original bytes and readable entries, with no fake
        // "upgraded" state. The next explicit save can carry them forward.
        if legacy && upgradeLegacy && !entries.isEmpty { _ = try? persist(entries) }
    }
    func cloudNeedsRecovery() throws -> Bool { try open(upgradeLegacy: false); return fault != .none }
    func cloudAdopt(file restored: URL, cipher replacement: BackendBrowserPasswordsCipher) throws {
        try requireWriter()
        let alreadyExists = FileManager.default.fileExists(atPath: restored.path)
        try open(upgradeLegacy: false)
        let previous = fault == .none ? entries : []
        arrivalBinding?.authority.invalidate()
        arrivalBinding = nil; arrivalKeeper = nil
        arrivalIdentity = nil; cloudFile = restored; cipher = replacement; opened = false; entries = []; fault = .none
        pending = nil; forms = [:]; revision &+= 1
        try open(upgradeLegacy: false)
        guard fault == .none else { throw CloudFailure.secretsLocked }
        if !alreadyExists, !previous.isEmpty { guard try persist(previous).ok else { throw CloudFailure.unavailable } }
    }
    /// A cancellable logical change signal: save, compared removal and clear, never password bytes.
    public func arrivalChanges() -> AsyncStream<Void> {
        let id = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        arrivalListeners[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeArrivalListener(id) } }
        return pair.stream
    }
    private func removeArrivalListener(_ id: UUID) { arrivalListeners[id] = nil }
    private func arrivalChanged() { for listener in arrivalListeners.values { listener.yield(()) } }

    /// Comparison and mutation are one actor turn, after profile admission. Replacing a newer
    /// locally saved password between an export and a Cloud removal is therefore refused.
    public func arrivalRemoveCompared(_ expected: BackendCloudBrowserPassword,
        lifetime: CloudArrivalWriteLifetime) async throws -> Bool {
        try expected.validate()
        try open(upgradeLegacy: false)
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        try await requireProfile(expected.profileId)
        try lifetime.check()
        return try CloudArrivalWriteLifetime.$current.withValue(lifetime) { try comparedRemoval(expected) }
    }
    /// Released Cloud uses the same compared writer without constructing an Arrival lifetime.
    public func cloudRemoveCompared(_ expected: BackendCloudBrowserPassword) async throws -> Bool {
        try expected.validate()
        try open(upgradeLegacy: false)
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        try await requireProfile(expected.profileId)
        try Task.checkCancellation()
        return try comparedRemoval(expected)
    }
    private func comparedRemoval(_ expected: BackendCloudBrowserPassword) throws -> Bool {
        try requireOpen()
        guard fault == .none else { throw CloudFailure.secretsLocked }
        guard let index = entries.firstIndex(where: { $0.summary.profileID == expected.profileId
            && $0.summary.origin == expected.origin && $0.summary.username == expected.username }) else { return true }
        let current = entries[index]
        guard current.password == expected.password, current.summary.updatedAt == expected.updatedAt else { return false }
        var next = entries
        next.remove(at: index)
        return try persist(next).ok
    }
    private func arrivalEnter() -> ObjectIdentifier? {
        guard let authority = BackendArrivalW5Browser.mutationAuthority ?? arrivalBinding?.authority else { return nil }
        let id = ObjectIdentifier(authority)
        arrivalOperations[id, default: 0] += 1
        return id
    }
    private func arrivalLeave(_ id: ObjectIdentifier?) {
        guard let id else { return }
        arrivalOperations[id, default: 1] -= 1
        if arrivalOperations[id] == 0 {
            arrivalOperations[id] = nil
            let waiting = arrivalWaiters.removeValue(forKey: id) ?? []
            for waiter in waiting { waiter.resume() }
        }
    }
    public func arrivalB7Drain(_ authority: BackendArrivalW5Browser.Authority) async {
        authority.invalidate()
        let id = ObjectIdentifier(authority)
        guard arrivalOperations[id, default: 0] > 0 else { return }
        await withCheckedContinuation { arrivalWaiters[id, default: []].append($0) }
    }
    /// Original entries stay inside the encrypted login envelope, including replaced versions.
    public func arrivalB7Remember(_ entry: ArrivalEntry) throws {
        _ = try BackendArrivalBrowserPasswords.record(entry)
        try requireOpen()
        let prior = arrivalOriginals
        try arrivalOriginals.remember(entry)
        if prior.all == arrivalOriginals.all { return }
        do {
            guard try persist(entries).ok else { throw CloudFailure.secretsLocked }
        } catch { arrivalOriginals = prior; throw error }
    }
    public func arrivalB7Adopt(_ entry: ArrivalEntry) throws {
        let record = try BackendArrivalBrowserPasswords.record(entry)
        let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
            source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
        try requireOpen()
        guard entries.contains(where: { $0.summary.profileID == value.profileId && $0.summary.origin == value.origin
            && $0.summary.username == value.username && $0.summary.updatedAt == value.updatedAt && $0.password == value.password }) else {
            throw ArrivalBrowserHistoryFailure.verificationFailed
        }
        let before = arrivalOriginals
        do {
            try arrivalOriginals.remember(entry)
            try arrivalOriginals.adoptCurrent(entry)
            guard try persist(entries).ok else { throw CloudFailure.secretsLocked }
        } catch { arrivalOriginals = before; throw error }
    }
    public func arrivalB7Capture(profiles: [String], deviceID: String, keyEpoch: Int, subject: String? = nil) async throws -> [ArrivalEntry] {
        try open(upgradeLegacy: false)
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        guard fault == .none else { throw CloudFailure.secretsLocked }
        let cut = revision
        for id in profiles { try await requireProfile(id) }
        guard revision == cut, Set(profiles).count == profiles.count,
            entries.allSatisfy({ profiles.contains($0.summary.profileID) }) else {
            throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
        let previous = arrivalOriginals
        if let subject { try arrivalOriginals.bind(subject: subject) }
        arrivalIdentity = (deviceID, keyEpoch)
        do {
            for login in entries {
                let value = BackendCloudBrowserPassword(profileId: login.summary.profileID, origin: login.summary.origin,
                    username: login.summary.username, password: login.password, updatedAt: login.summary.updatedAt)
                let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source,
                    value.identity, .browserPassword, value)
                if arrivalOriginals.original(recordId: value.identity, payload: record.payload) != nil { continue }
                let parents = arrivalOriginals.currentVersion(recordId: value.identity) == nil ? []
                    : arrivalOriginals.all.filter { $0.recordId == value.identity }.map(\.versionId)
                let entry = try BackendArrivalBrowserPasswords.entry(record, versionId: UUID().uuidString.lowercased(),
                    parents: parents, originDeviceId: deviceID, modifiedAt: try BackendArrivalB7Originals.sourceStamp(value.updatedAt), keyEpoch: keyEpoch)
                try arrivalOriginals.remember(entry)
                try arrivalOriginals.adoptCurrent(entry)
            }
            if previous.all != arrivalOriginals.all {
                guard try persist(entries).ok else { throw CloudFailure.secretsLocked }
            }
        } catch { arrivalOriginals = previous; throw error }
        return arrivalOriginals.all
    }
    public func arrivalB7Accept(_ index: ArrivalVerifiedIndex, subject: String) throws {
        try requireOpen()
        let before = arrivalOriginals
        do {
            if try arrivalOriginals.accept(index, subject: subject) {
                guard try persist(entries).ok else { throw CloudFailure.secretsLocked }
            }
        } catch { arrivalOriginals = before; throw error }
    }
    public func arrivalB7VerifyOriginal(_ entry: ArrivalEntry) async throws -> Bool {
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let cut = revision
        let binding = arrivalBinding
        let record = try BackendArrivalBrowserPasswords.record(entry)
        let wanted = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
            source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
        try await requireProfile(wanted.profileId)
        guard revision == cut else { throw BackendArrivalB7Failure.staleRevision }
        try binding?.check(entries: [entry])
        if try BackendBrowserMetadataFile.isStream(activeFile) {
            var saved = BackendBrowserOriginalCatalog()
            var found = false
            var header = false
            try BackendBrowserMetadataFile.read(activeFile, cipher: cipher) { type, bytes in
                if type == "passwords" {
                    guard !header, bytes.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }; header = true
                } else if type == "login" {
                    let value = try JSONDecoder().decode(BackendCloudBrowserPassword.self, from: bytes)
                    try value.validate()
                    if value == wanted { found = true }
                } else if try !saved.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
            }
            guard header, saved.all.contains(entry) else { return false }
            return saved.currentVersion(recordId: entry.recordId) != entry.versionId || found
        }
        guard let ciphertext = try BackendBrowserLegacyJSON.cipherInput(activeFile) else { return false }
        let decoded = try readLegacyPassword(decryptBlob(ciphertext))
        guard decoded.1.all.contains(entry) else { return false }
        return decoded.1.currentVersion(recordId: entry.recordId) != entry.versionId || decoded.0.contains {
            $0.summary.profileID == wanted.profileId && $0.summary.origin == wanted.origin
                && $0.summary.username == wanted.username && $0.summary.updatedAt == wanted.updatedAt && $0.password == wanted.password
        }
    }
    public func arrivalB7Originals() throws -> [ArrivalEntry] {
        try requireOpen()
        guard fault == .none else { throw CloudFailure.secretsLocked }
        return arrivalOriginals.all
    }
    public func available() throws -> Bool { (try? cipher.available()) == true }
    public func storeState() throws -> NativeRPCValue {
        try requireOpen()
        return .object([.init("available", .bool(try available())), .init("path", .string(activeFile.path)),
            .init("exists", .bool(FileManager.default.fileExists(atPath: activeFile.path))), .init("fault", .string(fault.rawValue)),
            .init("message", .string(fault == .tampered ? Self.tamperedMessage : fault == .unreadable ? Self.unreadableMessage : ""))])
    }
    public func summaries(profileID: String) async throws -> [BackendBrowserLoginSummary] {
        try requireOpen(); try await requireProfile(profileID)
        return entries.filter { $0.summary.profileID == profileID }.map(\.summary).sorted {
            $0.origin == $1.origin ? $0.username.localizedCompare($1.username) == .orderedAscending : $0.origin.localizedCompare($1.origin) == .orderedAscending
        }
    }
    public func forget(profileID: String, origin: String, username: String) async throws -> BackendBrowserPasswordOutcome {
        try requireOpen()
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let cut = revision
        try await requireProfile(profileID)
        guard cut == revision else { throw BackendArrivalB7Failure.staleRevision }
        return try persist(entries.filter { !($0.summary.profileID == profileID && $0.summary.origin == origin && $0.summary.username == username) })
    }
    public func forgetAll() throws -> BackendBrowserPasswordOutcome {
        try requireOpen(); try requireWriter()
        if arrivalBinding == nil, !streamed, arrivalOriginals.all.isEmpty {
            return try BackendArrivalW5Browser.withCurrentOwnerMutation {
                if FileManager.default.fileExists(atPath: activeFile.path) { try FileManager.default.removeItem(at: activeFile) }
                entries = []; fault = .none; pending = nil; forms = [:]; revision &+= 1
                arrivalChanged()
                return .init(ok: true, message: "Cleared.")
            }
        }
        // Clearing admitted live values must not unlink the retained-original catalog.
        guard fault == .none else { throw CloudFailure.secretsLocked }
        let outcome = try persist([])
        if outcome.ok { pending = nil; forms = [:] }
        return .init(ok: outcome.ok, message: outcome.ok ? "Cleared." : outcome.message)
    }
    public func reveal() async throws -> Bool {
        try requireOpen()
        guard FileManager.default.fileExists(atPath: activeFile.path) else { return false }
        try await host.reveal(activeFile); return true
    }
    /// Native UI only. Channel registration below rejects remote/session/page
    /// callers. MCP deliberately has no copy action.
    public func copy(profileID: String, origin: String, username: String) async throws -> Bool {
        try requireOpen(); try await requireProfile(profileID)
        guard let login = entries.first(where: { $0.summary.profileID == profileID && $0.summary.origin == origin && $0.summary.username == username }) else { return false }
        try await host.copy(login.password); return true
    }
    public func pendingOffer() throws -> BackendBrowserPasswordOffer? { try requireOpen(); return pending?.offer }
    public func answer(keep: Bool, expectedOffer: UUID) throws -> BackendBrowserPasswordOutcome {
        try requireOpen()
        guard let current = pending, current.offer.id == expectedOffer else { return .init(ok: false, message: "The offered login changed. Nothing was saved.") }
        pending = nil
        if !keep { return .init(ok: true, message: "Not saved.") }
        let key = current.login.summary
        let actual = entries.first { $0.summary.profileID == key.profileID && $0.summary.origin == key.origin && $0.summary.username == key.username }?.cloudValue
        guard actual == current.expected else { return .init(ok: false, message: "The saved login changed. Nothing was saved.") }
        let next = entries.filter { !($0.summary.profileID == key.profileID && $0.summary.origin == key.origin && $0.summary.username == key.username) } + [current.login]
        return try persist(next)
    }
    /// Called only by the native isolated-world WKScriptMessageHandler after
    /// top-frame/security-origin verification. No caller-provided origin.
    public func offerFromPage(tabID: String, documentID: String, username: String, password: String) async throws -> BackendBrowserPasswordOffer? {
        try requireOpen()
        guard let tab = try await host.tab(tabID), !tab.isolated, tab.documentID == documentID, let origin = tab.origin else { return nil }
        try await requireProfile(tab.profileID)
        guard let still = try await host.tab(tabID), still.documentID == documentID, still.origin == origin, still.profileID == tab.profileID, !still.isolated else { return nil }
        let cleanPassword = Self.cleanField(password), user = Self.cleanField(username)
        guard !cleanPassword.isEmpty, !entries.contains(where: { $0.summary.profileID == tab.profileID && $0.summary.origin == origin && $0.summary.username == user && $0.password == cleanPassword }) else { return nil }
        let login = Login(summary: .init(profileID: tab.profileID, origin: origin, username: user, updatedAt: Date().timeIntervalSince1970 * 1000), password: cleanPassword)
        let offer = BackendBrowserPasswordOffer(id: UUID(), tabID: tabID, login: login.summary)
        let expected = entries.first { $0.summary.profileID == tab.profileID && $0.summary.origin == origin && $0.summary.username == user }?.cloudValue
        pending = (offer, login, expected); return offer
    }
    public func formAvailable(tabID: String, documentID: String) async throws -> NativeRPCValue? {
        try requireOpen()
        guard let tab = try await host.tab(tabID), !tab.isolated, tab.hasSignInForm, tab.documentID == documentID,
              let origin = tab.origin else { forms[tabID] = nil; return nil }
        try await requireProfile(tab.profileID)
        let ranked = matches(profileID: tab.profileID, origin: origin)
        guard !ranked.isEmpty else { forms[tabID] = nil; return nil }
        forms[tabID] = tab
        let message = Self.autofillMessage(tab)
        var autoFilled = false
        if message.isEmpty, let request = try await prepareFill(tabID: tabID, username: ranked.first?.summary.username) {
            autoFilled = try await fill(request, automatic: true)
        }
        return .object([.init("origin", .string(origin)), .init("usernames", .array(ranked.map { .string($0.summary.username) })),
            .init("message", .string(message)), .init("autoFilled", .bool(autoFilled))])
    }
    public func formOffer(tabID: String) async throws -> NativeRPCValue? {
        try requireOpen()
        guard let tab = try await currentForm(tabID), let origin = tab.origin else { return nil }
        return .object([.init("origin", .string(origin)), .init("usernames", .array(matches(profileID: tab.profileID, origin: origin).map { .string($0.summary.username) }))])
    }
    public func prepareFill(tabID: String, username: String? = nil) async throws -> BackendBrowserPasswordFill? {
        try requireOpen()
        guard let tab = try await currentForm(tabID), let origin = tab.origin else { return nil }
        let candidates = matches(profileID: tab.profileID, origin: origin)
        let chosen = username == nil ? candidates.first : candidates.first(where: { $0.summary.username == username })
        guard let chosen else { return nil }
        return .init(tabID: tabID, profileID: tab.profileID, origin: origin, documentID: tab.documentID, username: chosen.summary.username)
    }
    /// Tool/UI gate authorizes an exact prepareFill result, then this operation
    /// rechecks the current document and invokes the native fill sink.
    public func fill(_ request: BackendBrowserPasswordFill, automatic: Bool = false) async throws -> Bool {
        try requireOpen()
        let currentRevision = revision
        guard let tab = try await currentForm(request.tabID), tab.profileID == request.profileID, tab.origin == request.origin,
              tab.documentID == request.documentID, !automatic || Self.autofillMessage(tab).isEmpty,
              let login = matches(profileID: request.profileID, origin: request.origin).first(where: { $0.summary.username == request.username }) else { return false }
        try Task.checkCancellation()
        guard revision == currentRevision else { return false }
        return try await host.fill(request, login.password, !automatic)
    }
    public func documentChanged(tabID: String) { forms[tabID] = nil }
    public func tabClosed(tabID: String) { forms[tabID] = nil; if pending?.offer.tabID == tabID { pending = nil } }
    /// Internal logical Cloud projection. Never a tool or browser-script result.
    func cloudExport(profileID: String) async throws -> [BackendCloudBrowserPassword] {
        try open(upgradeLegacy: false)
        try await requireProfile(profileID)
        try requireOpen()
        guard fault == .none else { throw CloudFailure.secretsLocked }
        return entries.filter { $0.summary.profileID == profileID }.map {
            .init(profileId: $0.summary.profileID, origin: $0.summary.origin, username: $0.summary.username,
                  password: $0.password, updatedAt: $0.summary.updatedAt)
        }
    }
    func cloudMerge(_ value: BackendCloudBrowserPassword) async throws -> CloudApplyStatus {
        try value.validate()
        try open(upgradeLegacy: false)
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let cut = revision
        try await requireProfile(value.profileId)
        try requireOpen()
        guard cut == revision else { throw BackendArrivalB7Failure.staleRevision }
        guard fault == .none else { throw CloudFailure.secretsLocked }
        if let old = entries.first(where: { $0.summary.profileID == value.profileId && $0.summary.origin == value.origin && $0.summary.username == value.username }) {
            if old.password == value.password,
                BackendArrivalW5Browser.importedEntry == nil || old.summary.updatedAt == value.updatedAt { return .alreadyPresent }
            if let incoming = BackendArrivalW5Browser.importedEntry,
                let local = arrivalOriginals.original(recordId: value.identity,
                    payload: try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, value.identity,
                        .browserPassword, BackendCloudBrowserPassword(profileId: old.summary.profileID, origin: old.summary.origin,
                            username: old.summary.username, password: old.password, updatedAt: old.summary.updatedAt)).payload) {
                let known = arrivalOriginals.all.filter { $0.recordId == local.recordId }
                if try CloudArrivalCompatibility.resolve(known + [incoming]).current == incoming {
                    var next = entries
                    guard let index = next.firstIndex(where: { $0.summary == old.summary }) else { throw BackendArrivalB7Failure.staleRevision }
                    next[index] = Login(summary: .init(profileID: value.profileId, origin: value.origin,
                        username: value.username, updatedAt: value.updatedAt), password: value.password)
                    guard try persist(next).ok else { throw CloudFailure.unavailable }
                    return .applied
                }
            }
            return .keptBoth
        }
        let login = Login(summary: .init(profileID: value.profileId, origin: value.origin, username: value.username, updatedAt: value.updatedAt), password: value.password)
        guard try persist(entries + [login]).ok else { throw CloudFailure.unavailable }
        return .applied
    }
    public func close() { arrivalBinding?.authority.invalidate(); arrivalBinding = nil; arrivalKeeper = nil; arrivalIdentity = nil; arrivalOriginals = BackendBrowserOriginalCatalog(); entries = []; pending = nil; forms = [:]; opened = false; fault = .none; revision &+= 1 }
    public func arrivalBindOriginalOwner(_ binding: BackendBrowserArrivalBinding,
        keeper: BackendProjectSecretFilesSavedDeleteOwner) async throws {
        guard keeper.sourceId == BackendCloudBrowserPasswordsDomain.source, keeper.domain == .browserPassword else { throw CloudFailure.invalidRequest }
        try open(upgradeLegacy: false)
        guard fault == .none else { throw CloudFailure.secretsLocked }
        if let old = arrivalBinding {
            guard old.lifetime === binding.lifetime, old.authority === binding.authority, old.subject == binding.subject, arrivalKeeper === keeper else { throw CancellationError() }
        }
        try binding.check(entries: [])
        let cut = revision
        for profile in Set(entries.map({ $0.summary.profileID })) { try await requireProfile(profile) }
        try await keeper.arrivalReady()
        if let scope = BackendBrowserArrivalCaller.scope { try scope.requireUnrestricted() }
        let retained = try await keeper.arrivalKnown()
        try binding.check(entries: [])
        guard revision == cut else { throw BackendArrivalB7Failure.staleRevision }
        if let old = arrivalBinding {
            guard old.lifetime === binding.lifetime, old.authority === binding.authority, arrivalKeeper === keeper else { throw CancellationError() }
        }
        try arrivalOriginals.bind(subject: binding.subject)
        // B3 may already have admitted this logical source before the browser attachment.
        // Reuse its authentic head, rather than minting a competing first revision here.
        for logical in retained {
            let entry = try BackendArrivalBrowserPasswords.entry(logical.record, versionId: logical.identity.versionId,
                parents: logical.identity.parents, originDeviceId: logical.identity.originDeviceId,
                modifiedAt: logical.identity.modifiedAt, keyEpoch: logical.keyEpoch)
            let hadHead = arrivalOriginals.currentVersion(recordId: entry.recordId) != nil
            try arrivalOriginals.remember(entry)
            if !hadHead { try arrivalOriginals.adoptCurrent(entry) }
        }
        arrivalIdentity = (binding.deviceID, binding.keyEpoch)
        arrivalKeeper = keeper; arrivalBinding = binding
        // Admit the current local originals before an ordinary writer can replace them. There
        // is no await between installing this binding and this durable first-admission cut.
        if !entries.isEmpty { guard try persist(entries).ok else { throw CloudFailure.secretsLocked } }
    }
    /// Reuse the current password owner's destination cipher for cookie metadata, after the
    /// same account/attachment admission. The native assembly never invents another vault key.
    public func arrivalOriginalsCipher(lifetime: CloudArrivalWriteLifetime) throws -> BackendBrowserPasswordsCipher {
        guard let binding = arrivalBinding, binding.lifetime === lifetime, fault == .none else { throw CloudFailure.secretsLocked }
        try binding.check(entries: [])
        guard try cipher.available() else { throw CloudFailure.secretsLocked }
        return cipher
    }
    public func arrivalUnbindOriginalOwner(binding: BackendBrowserArrivalBinding) async {
        guard arrivalBinding?.authority === binding.authority else { return }
        await arrivalB7Drain(binding.authority)
        guard arrivalBinding?.authority === binding.authority else { return }
        arrivalBinding = nil; arrivalKeeper = nil; arrivalIdentity = nil
    }
    /// S14 handoff is before receive-side removal. The SAME B3 keeper retains exact accepted
    /// originals/parents/publication first; this browser does not allocate a delete/version owner.
    public func arrivalAcceptOriginalCatalog(_ index: ArrivalVerifiedIndex, subject: String) async throws {
        guard let binding = arrivalBinding, let keeper = arrivalKeeper, binding.subject == subject,
            index.isForAccount(subject), index.scanComplete else { throw ArrivalReceiveFailure.invalidIndex }
        try binding.check(entries: [])
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let originals = arrivalOriginals.all
        try await BackendArrivalW5Browser.$mutationAuthority.withValue(binding.authority) {
            try await keeper.arrivalBrowserAcceptOriginals(originals, index: index, subject: subject,
                lifetime: binding.lifetime)
        }
        try binding.check(entries: [])
        try arrivalB7Accept(index, subject: subject)
    }
    /// Receive-side deletion takes the authentic predecessor named by the signed tombstone,
    /// never the tombstone's newly authored revision as if it were the saved password original.
    public func arrivalRemoveVerifiedPassword(_ tombstone: ArrivalEntry, index: ArrivalVerifiedIndex,
        lifetime: CloudArrivalWriteLifetime) async throws {
        guard let binding = arrivalBinding, binding.lifetime === lifetime, let keeper = arrivalKeeper,
            index.isForAccount(binding.subject), index.entries.contains(tombstone),
            let publication = index.publication, let at = publication.committedAt, at > 0 else { throw ArrivalReceiveFailure.invalidIndex }
        let intent = try BackendArrivalW8Delete.intent(tombstone)
        let candidates = arrivalOriginals.all.filter { $0.recordId == tombstone.recordId && tombstone.parents.contains($0.versionId) }
        guard !candidates.isEmpty else { throw BackendArrivalB7Failure.unavailable("browserPassword.acceptedPredecessorOriginal") }
        let original = try CloudArrivalCompatibility.resolve(candidates).current
        guard original.removed == nil else { throw BackendArrivalB7Failure.unavailable("browserPassword.acceptedPredecessorOriginal") }
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        try await arrivalAcceptOriginalCatalog(index, subject: binding.subject)
        try await BackendArrivalW5Browser.$mutationAuthority.withValue(binding.authority) {
            guard case .receipt(let receipt) = try await keeper.arrivalW8Perform(
                .removeVerified(original, intent, index.generation, at), lease: binding.authority.keeperLease),
                receipt.recordId == original.recordId, receipt.versionId == original.versionId,
                receipt.rawSha256 == original.rawSha256, receipt.normalizedSha256 == original.normalizedSha256 else {
                throw ArrivalBrowserHistoryFailure.verificationFailed
            }
        }
    }
    /// Actual password version replacement, used by the existing saved keeper's manual route.
    /// The selected bytes already belong to this owner; the new current revision descends from
    /// the expected head and is authored once here, atomically with encrypted live values.
    public func arrivalUseOriginalVersion(_ original: ArrivalEntry, expecting expected: ArrivalEntry,
        keeper: BackendProjectSecretFilesSavedDeleteOwner, modifiedAt: Int64,
        lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalEntry {
        guard let binding = arrivalBinding, binding.lifetime === lifetime, arrivalKeeper === keeper,
            modifiedAt >= 0, original.removed == nil, expected.removed == nil,
            original.recordId == expected.recordId else { throw ArrivalFailure.unavailable }
        try requireOpen()
        guard fault == .none, arrivalOriginals.all.contains(original), arrivalOriginals.all.contains(expected) else { throw CloudFailure.secretsLocked }
        let wanted = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self,
            BackendArrivalBrowserPasswords.record(original), source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
        let current = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self,
            BackendArrivalBrowserPasswords.record(expected), source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let cut = revision
        try await requireProfile(wanted.profileId)
        try binding.check(entries: [expected])
        guard revision == cut, arrivalKeeper === keeper,
            arrivalOriginals.currentVersion(recordId: expected.recordId) == expected.versionId,
            let index = entries.firstIndex(where: { $0.summary.profileID == current.profileId
                && $0.summary.origin == current.origin && $0.summary.username == current.username }),
            entries[index].password == current.password, entries[index].summary.updatedAt == current.updatedAt else {
            throw BackendArrivalB7Failure.staleRevision
        }
        let record = try BackendArrivalBrowserPasswords.record(original)
        let authored = try BackendArrivalBrowserPasswords.entry(record, versionId: UUID().uuidString.lowercased(),
            parents: [expected.versionId], originDeviceId: binding.deviceID, modifiedAt: modifiedAt, keyEpoch: binding.keyEpoch)
        var next = entries
        next[index] = Login(summary: .init(profileID: wanted.profileId, origin: wanted.origin,
            username: wanted.username, updatedAt: wanted.updatedAt), password: wanted.password)
        try BackendArrivalW5Browser.$importedEntry.withValue(authored) {
            guard try persist(next).ok else { throw CloudFailure.secretsLocked }
        }
        return authored
    }
    public func arrivalOriginalEntries(lifetime: CloudArrivalWriteLifetime) async throws -> AsyncThrowingStream<ArrivalEntry, Error> {
        if let scope = BackendBrowserArrivalCaller.scope { try scope.requireUnrestricted() }
        guard let binding = arrivalBinding, binding.lifetime === lifetime, let keeper = arrivalKeeper else { throw ArrivalFailure.unavailable }
        try binding.check(entries: [])
        try requireOpen()
        guard fault == .none else { throw CloudFailure.secretsLocked }
        let operation = arrivalEnter()
        defer { arrivalLeave(operation) }
        let cut = revision
        let profileIDs = Set(entries.map { $0.summary.profileID })
        for id in profileIDs { try await requireProfile(id) }
        try binding.check(entries: [])
        guard revision == cut else { throw BackendArrivalB7Failure.staleRevision }
        _ = try await arrivalB7Capture(profiles: Array(profileIDs).sorted(), deviceID: binding.deviceID,
            keyEpoch: binding.keyEpoch, subject: binding.subject)
        let active = Set(entries.map { BackendCloudBrowserPassword(profileId: $0.summary.profileID, origin: $0.summary.origin,
            username: $0.summary.username, password: $0.password, updatedAt: $0.summary.updatedAt).identity })
        let version = revision
        var allowed = Set<String>()
        for id in active {
            if try await keeper.arrivalDisposition(id) == .required { allowed.insert(id) }
        }
        guard revision == version, arrivalKeeper === keeper else { throw BackendArrivalB7Failure.staleRevision }
        try binding.check(entries: [])
        let cursor = BackendBrowserOriginalCursor(try arrivalOriginals.partitions(allowed: allowed), lifetime: lifetime, authority: binding.authority)
        return AsyncThrowingStream(unfolding: { try await cursor.next() })
    }
    private func withPasswordMutation<T>(entries: [ArrivalEntry], operation: () throws -> T) throws -> T {
        if let binding = arrivalBinding { return try binding.withMutation(entries: entries) { try requireWriter(); return try operation() } }
        return try BackendArrivalW5Browser.withCurrentOwnerMutation(operation)
    }
    private enum LegacyPasswordFailure: Error { case tampered }
    private func readLegacyPassword(_ text: String) throws -> ([Login], BackendBrowserOriginalCatalog, Bool) {
        var originals = BackendBrowserOriginalCatalog()
        let reader = BackendBrowserLegacyJSON(data: Data(text.utf8))
        var expected: String?
        var version: Double = 1
        var found = false
        var read: [Login] = []
        var seen = Set<String>()
        var digest = SHA256()
        digest.update(data: Data([91]))
        try reader.object { name, reader in
            switch name {
            case "version": version = try reader.native().number ?? -1
            case "digest": expected = try reader.native().string
            case "arrivalOriginals":
                if try !reader.consumeNull() { originals = try BackendBrowserOriginalCatalog(legacy: reader) }
            case "entries":
                found = true
                try reader.array { reader in
                    let row = try reader.native()
                    if !read.isEmpty { digest.update(data: Data([44])) }
                    digest.update(data: Data(row.compact.utf8))
                    guard let origin = Self.origin(row["origin"].string ?? ""), let password = row["password"].string else { throw BackendArrivalB7Failure.damagedOwner }
                    let value = BackendCloudBrowserPassword(profileId: row["profileId"].string ?? "default", origin: origin,
                        username: row["username"].string ?? "", password: password, updatedAt: row["updatedAt"].number ?? 0)
                    try value.validate()
                    guard seen.insert(value.identity).inserted else { throw BackendArrivalB7Failure.damagedOwner }
                    read.append(Login(summary: .init(profileID: value.profileId, origin: value.origin, username: value.username,
                        updatedAt: value.updatedAt), password: value.password))
                }
            default: _ = try reader.native()
            }
        }
        try reader.finish()
        guard found, version >= 1, version <= 2 else { throw BackendArrivalB7Failure.damagedOwner }
        digest.update(data: Data([93]))
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        if let expected, !expected.isEmpty, expected != actual { throw LegacyPasswordFailure.tampered }
        return (read, originals, expected?.isEmpty != false)

    }
    private func readPasswordStream() throws {
        var read: [Login] = []
        var originals = BackendBrowserOriginalCatalog()
        var identities = Set<String>()
        var header = false
        try BackendBrowserMetadataFile.read(activeFile, cipher: cipher) { type, bytes in
            if type == "passwords" {
                guard !header, bytes.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }; header = true
            } else if type == "login" {
                let value = try JSONDecoder().decode(BackendCloudBrowserPassword.self, from: bytes)
                try value.validate()
                guard identities.insert(value.identity).inserted else { throw BackendArrivalB7Failure.damagedOwner }
                read.append(Login(summary: .init(profileID: value.profileId, origin: value.origin,
                    username: value.username, updatedAt: value.updatedAt), password: value.password))
            } else if try !originals.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
        }
        guard header else { throw BackendArrivalB7Failure.damagedOwner }
        entries = read; arrivalOriginals = originals; fault = .none
    }
    private func currentForm(_ tabID: String) async throws -> BackendBrowserPasswordTab? {
        guard let announced = forms[tabID], let live = try await host.tab(tabID), !live.isolated, live.hasSignInForm,
              live.documentID == announced.documentID, live.profileID == announced.profileID, live.origin == announced.origin else { forms[tabID] = nil; return nil }
        try await requireProfile(live.profileID)
        return live
    }
    private func matches(profileID: String, origin: String) -> [Login] {
        entries.filter { $0.summary.profileID == profileID && $0.summary.origin == origin }.sorted { $0.summary.updatedAt > $1.summary.updatedAt }
    }
    private func requireOpen() throws {
        guard opened else { throw NativeRPCError(code: "password-store-not-open", message: "Open the saved-login store explicitly before using it.") }
    }
    private func persist(_ next: [Login]) throws -> BackendBrowserPasswordOutcome {
        try requireWriter()
        guard fault != .tampered else { return .init(ok: false, message: Self.tamperedMessage) }
        guard (try? cipher.available()) == true else { return .init(ok: false, message: Self.noSecureStoreMessage) }
        let priorOriginals = arrivalOriginals
        var originalsWritten = false
        defer { if !originalsWritten { arrivalOriginals = priorOriginals } }
        if let imported = BackendArrivalW5Browser.importedEntry {
            let record = try BackendArrivalBrowserPasswords.record(imported)
            let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
                source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
            guard next.contains(where: { $0.summary.profileID == value.profileId && $0.summary.origin == value.origin
                && $0.summary.username == value.username && $0.summary.updatedAt == value.updatedAt && $0.password == value.password }) else {
                throw ArrivalBrowserHistoryFailure.verificationFailed
            }
            try arrivalOriginals.remember(imported)
            try arrivalOriginals.adoptCurrent(imported)
        }
        if let identity = arrivalIdentity {
            for login in next {
                let value = BackendCloudBrowserPassword(profileId: login.summary.profileID, origin: login.summary.origin,
                    username: login.summary.username, password: login.password, updatedAt: login.summary.updatedAt)
                let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source,
                    value.identity, .browserPassword, value)
                if arrivalOriginals.original(recordId: value.identity, payload: record.payload) != nil { continue }
                let entry = try BackendArrivalBrowserPasswords.entry(record, versionId: UUID().uuidString.lowercased(),
                    parents: arrivalOriginals.currentVersion(recordId: value.identity) == nil ? []
                        : arrivalOriginals.all.filter { $0.recordId == value.identity }.map(\.versionId),
                    originDeviceId: identity.device, modifiedAt: try BackendArrivalB7Originals.sourceStamp(value.updatedAt),
                    keyEpoch: identity.epoch)
                try arrivalOriginals.remember(entry)
                try arrivalOriginals.adoptCurrent(entry)
            }
        }
        try withPasswordMutation(entries: arrivalOriginals.all) {
            if arrivalIdentity != nil || streamed || !arrivalOriginals.all.isEmpty {
                try BackendBrowserMetadataFile.write(activeFile, cipher: cipher, expected: .some(fileStamp), finalCheck: {
                    try self.requireWriter()
                    try self.arrivalBinding?.validateInsideMutation(entries: self.arrivalOriginals.all)
                }) { writer in
                    try writer.append("passwords", Data())
                    for login in next { try writer.append("login", login.value.encodedJSON()) }
                    try arrivalOriginals.write(to: writer, prefix: "originals")
                }
                streamed = true
            } else {
                let rows = NativeRPCValue.array(next.map(\.value))
                let value = NativeRPCValue.object([.init("version", .number(2)), .init("entries", rows), .init("digest", .string(Self.digest(rows))), .init("arrivalOriginals", try arrivalOriginals.value())])
                let blob = try cipher.encrypt(value.compact, FileManager.default.fileExists(atPath: activeFile.path))
                let data = Data(blob.base64EncodedString().utf8)
                // Legacy writes keep their format while no Arrival owner has been activated.
                // Once admitted, the record stream above has no whole-envelope ceiling.
                guard !blob.isEmpty, data.count <= 8 * 1024 * 1024 else { throw NativeRPCError(code: "password-store-size", message: "The encrypted saved-login store exceeds its size limit.") }
                try BackendBrowserProfilesFiles.write(data, to: activeFile, secret: true)
                guard try BackendBrowserProfilesFiles.read(activeFile, maximum: 8 * 1024 * 1024) == data else {
                    throw ArrivalBrowserHistoryFailure.verificationFailed
                }
            }
        }
        fileStamp = try BackendBrowserMetadataFile.fingerprint(activeFile)
        entries = next; fault = .none; revision &+= 1
        originalsWritten = true
        arrivalChanged()
        return .init(ok: true, message: "Saved.")
    }
    private func decryptBlob(_ raw: Data) throws -> String {
        if let text = String(data: raw, encoding: .utf8), text.range(of: #"^[A-Za-z0-9+/\r\n]+={0,2}\s*$"#, options: .regularExpression) != nil,
           let decoded = Data(base64Encoded: text, options: .ignoreUnknownCharacters), let result = try? cipher.decrypt(decoded) { return result }
        return try cipher.decrypt(raw)
    }
    private static func digest(_ rows: NativeRPCValue) -> String { SHA256.hash(data: Data(rows.compact.utf8)).map { String(format: "%02x", $0) }.joined() }
    private static func cleanField(_ value: String) -> String {
        String(value.replacingOccurrences(of: #"[\x00-\x1f\x7f]"#, with: "", options: .regularExpression).prefix(512))
    }
    public static func origin(_ raw: String) -> String? {
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        var origin = URLComponents(); origin.scheme = scheme; origin.host = host
        if let port = parts.port, !((scheme == "https" && port == 443) || (scheme == "http" && port == 80)) { origin.port = port }
        return origin.string
    }
    private static func autofillMessage(_ tab: BackendBrowserPasswordTab) -> String {
        if tab.isolated { return "This tab is Isolated, so it has no profile and no saved logins. Open the site in a normal tab to use one." }
        if tab.agentHolding || tab.documentFromAgent { return "An agent opened this page, so the saved login was not filled in automatically. Fill it yourself if you meant to sign in here." }
        return ""
    }
    public static let noSecureStoreMessage = "This machine has no secure store available, so logins cannot be saved here. Unlock its Keychain and try again."
    public static let tamperedMessage = "The saved-login file on this machine did not verify. Nothing has been used from it and nothing has been deleted. Look at the file, or forget every saved password and start again."
    public static let unreadableMessage = "There is a saved-login file here that this app cannot open. Its original encryption key may be missing or locked. The file was kept unchanged. Saving a new password will replace it."
}

extension BackendProjectSecretFilesSavedDeleteOwner {
  /// Original admission and catalog handoff share the existing keeper's reservation. A failed
  /// handoff cannot authorize removal. The retained keeper's existing writer fsyncs and checks
  /// ciphertext readback; original metadata is also compared before receipt admission.
  public func arrivalBrowserAcceptOriginals(_ originals: [ArrivalEntry], index: ArrivalVerifiedIndex,
    subject: String, lifetime: CloudArrivalWriteLifetime) async throws {
    guard sourceId == BackendCloudBrowserPasswordsDomain.source, index.isForAccount(subject),
      index.scanComplete, BackendArrivalW5Browser.mutationAuthority?.lifetime === lifetime else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    try lifetime.check()
    let selected = index.entries.filter { $0.kind == BackendArrivalBrowserPasswords.kind }
    let all = originals + selected.filter { $0.removed == nil }
    _ = try await arrivalWithWriter { [self] in
      for entry in all {
        let record = try BackendArrivalBrowserPasswords.record(entry)
        let logical = BackendArrivalW3Keys.Logical(record: record,
          identity: .init(recordId: entry.recordId, versionId: entry.versionId, parents: entry.parents,
            originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt), keyEpoch: entry.keyEpoch,
          file: try PortablePath(anchor: .deck, segments: ["keys", "logical", BackendCloudBrowserPasswordsDomain.source]))
        try await arrivalBrowserRetainAndVerify(logical, lifetime: lifetime)
      }
      try await arrivalBrowserCommitCatalog(index)
      try lifetime.check()
      return BackendArrivalSigning.Placement(recordId: sourceId, outcome: .applied)
    }
  }
  /// Native ManualAccess.useVersion reaches the same admitted keeper and actual password
  /// actor. No second keeper or tool/Bin surface is introduced by this transaction.
  public func arrivalBrowserUseVersion(_ original: ArrivalEntry, expecting expected: ArrivalEntry,
    passwords: BackendBrowserPasswords, modifiedAt: Int64, lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalEntry {
    guard sourceId == BackendCloudBrowserPasswordsDomain.source,
      BackendArrivalW5Browser.mutationAuthority?.lifetime === lifetime else { throw ArrivalFailure.unavailable }
    let value = try BackendArrivalBrowserPasswords.record(original)
    let retained = BackendArrivalW3Keys.Logical(record: value,
      identity: .init(recordId: original.recordId, versionId: original.versionId, parents: original.parents,
        originDeviceId: original.originDeviceId, modifiedAt: original.modifiedAt), keyEpoch: original.keyEpoch,
      file: try PortablePath(anchor: .deck, segments: ["keys", "logical", sourceId]))
    let result = BackendBrowserVersionResult()
    _ = try await arrivalWithWriter { [self] in
      try await arrivalBrowserRetainAndVerify(retained, lifetime: lifetime)
      let authored = try await passwords.arrivalUseOriginalVersion(original, expecting: expected, keeper: self,
        modifiedAt: modifiedAt, lifetime: lifetime)
      try await arrivalBrowserActivateVersion(authored, lifetime: lifetime)
      await result.set(authored)
      return .init(recordId: authored.recordId, outcome: .applied)
    }
    guard let authored = await result.get() else { throw ArrivalFailure.unavailable }
    return authored
  }
  private func arrivalBrowserActivateVersion(_ entry: ArrivalEntry, lifetime: CloudArrivalWriteLifetime) throws {
    guard BackendArrivalB3SecretAccess.ownerLease == ObjectIdentifier(self) else { throw ArrivalFailure.unavailable }
    let record = try BackendArrivalBrowserPasswords.record(entry)
    let original = BackendArrivalW3Keys.Logical(record: record,
      identity: .init(recordId: entry.recordId, versionId: entry.versionId, parents: entry.parents,
        originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt), keyEpoch: entry.keyEpoch,
      file: try PortablePath(anchor: .deck, segments: ["keys", "logical", sourceId]))
    try BackendArrivalW5Browser.withCurrentOwnerMutation {
      try lifetime.check()
      try keeper.arrivalAdopt(original)
      try keeper.remember(record)
      try keeper.restored(record.recordId, keepHandMark: false)
      try keeper.markDeliberate(record.recordId)
      try keeper.adoptVersion(record, entry.versionId)
      try keeper.arrivalActivate(original)
    }
  }
  private func arrivalBrowserCommitCatalog(_ index: ArrivalVerifiedIndex) throws {
    guard BackendArrivalB3SecretAccess.ownerLease == ObjectIdentifier(self) else { throw CloudFailure.unavailable }
    try BackendArrivalW5Browser.withCurrentOwnerMutation { try arrivalCatalog(index) }
  }
  private func arrivalBrowserRetainAndVerify(_ original: BackendArrivalW3Keys.Logical,
    lifetime: CloudArrivalWriteLifetime) throws {
    guard BackendArrivalB3SecretAccess.ownerLease == ObjectIdentifier(self) else { throw CloudFailure.unavailable }
    try BackendArrivalW5Browser.withCurrentOwnerMutation {
      try lifetime.check()
      try arrivalRetain(original)
      guard try keeper.arrivalFind(recordId: original.identity.recordId, version: original.identity.versionId) == original else {
        throw ArrivalBrowserHistoryFailure.verificationFailed
      }
    }
  }
}

extension BackendBrowserPasswords {
  public func arrivalOriginalEvidence(lifetime: CloudArrivalWriteLifetime) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
    try await BackendBrowserOriginalEvidence.read(sourceID: BackendCloudBrowserPasswordsDomain.source,
      kind: BackendArrivalBrowserPasswords.kind) {
      try await self.arrivalOriginalEntries(lifetime: lifetime)
    }
  }
}

/// A scoped return slot for the keeper's existing fixed-result reservation API. It is neither
/// durable state nor a production original supplier; the actual original is already on disk.
private actor BackendBrowserVersionResult {
  private var value: ArrivalEntry?
  func set(_ value: ArrivalEntry) { self.value = value }
  func get() -> ArrivalEntry? { value }
}
