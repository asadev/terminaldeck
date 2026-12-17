import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

public struct BackendBrowserProfile: Sendable, Equatable {
    public let id: String
    public var name: String
    public let createdAt: Double
    public var avatar: String
    public var isDefault: Bool { id == "default" }
    /// Kept as a compatibility field only. WebKit uses a persistent store UUID.
    public var partition: String { Self.partition(for: id) }
    public static func partition(for id: String) -> String {
        let id = BackendBrowserProfiles.normalizedID(id)
        return id == "default" ? "persist:terminaldeck-browser" : "persist:terminaldeck-browser-" + id
    }
    public static func profileID(fromPartition partition: String) -> String? {
        let prefix = "persist:terminaldeck-browser"
        if partition == prefix { return "default" }
        guard partition.hasPrefix(prefix + "-") else { return nil }
        let id = String(partition.dropFirst(prefix.count + 1))
        guard UUID(uuidString: id) != nil else { return nil }
        return id.lowercased()
    }
    public var wireValue: NativeRPCValue {
        .object([.init("id", .string(id)), .init("name", .string(name)), .init("partition", .string(partition)),
            .init("createdAt", .number(createdAt)), .init("isDefault", .bool(isDefault)), .init("avatar", .string(avatar))])
    }
    public var toolValue: NativeRPCValue { wireValue.removing("partition").removing("id").setting("profile", .string(id)) }
}

public struct BackendBrowserProfileState: Sendable {
    public let profiles: [BackendBrowserProfile]
    public let activeID: String
    public let retiringIDs: Set<String>
    public init(profiles: [BackendBrowserProfile], activeID: String, retiringIDs: Set<String> = []) {
        self.profiles = profiles; self.activeID = activeID; self.retiringIDs = retiringIDs
    }
    public var wireValue: NativeRPCValue {
        .object([.init("profiles", .array(profiles.map(\.wireValue))), .init("activeId", .string(activeID))])
    }
    public var toolProfiles: NativeRPCValue { .array(profiles.map { $0.toolValue.setting("on", .bool($0.id == activeID)) }) }
    public func resolve(_ named: String?) throws -> BackendBrowserProfile {
        guard let named, !named.isEmpty else {
            guard !retiringIDs.contains(activeID) else { throw NativeRPCError(code: "profile-retiring", message: "The active browser profile is being deleted. Choose another profile.") }
            guard let active = profiles.first(where: { $0.id == activeID }) else { throw NativeRPCError(code: "profile-missing", message: "The active browser profile is missing.") }
            return active
        }
        if let byID = profiles.first(where: { $0.id == named }) {
            guard !retiringIDs.contains(byID.id) else { throw NativeRPCError(code: "profile-retiring", message: "This browser profile is being deleted.") }; return byID
        }
        let wanted = named.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let byName = profiles.first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted }) else {
            throw NativeRPCError.invalidArguments("There is no browser profile called \(named).")
        }
        guard !retiringIDs.contains(byName.id) else { throw NativeRPCError(code: "profile-retiring", message: "This browser profile is being deleted.") }
        return byName
    }
}

/// Native profile metadata and history. Construction neither reads nor writes.
/// The app must explicitly open its selected root, and supply exclusive writer
/// ownership plus actual WebKit data removal before enabling mutations.
public actor BackendBrowserProfiles {
    public typealias RequireWriter = @Sendable () throws -> Void
    public typealias DeleteWebsiteData = @Sendable (String) async throws -> Void
    public nonisolated let dataRoot: URL
    private let requireWriter: RequireWriter
    private let deleteWebsiteData: DeleteWebsiteData
    private let completeDeletion: @Sendable (String, Bool) async throws -> Void
    private var opened = false
    private var profiles: [BackendBrowserProfile] = [BackendBrowserProfiles.defaultProfile]
    private var activeID = "default"
    private var retiring: Set<String> = []
    private var visits: [BrowserVisit] = []
    private var arrivalOriginals = BackendBrowserOriginalCatalog()
    private var arrivalHistoryOriginals = BackendBrowserOriginalCatalog()
    private var arrivalRootIdentity: (device: dev_t, inode: ino_t)?
    private var arrivalIdentity: (device: String, epoch: Int)?
    private var profileStamp: String?
    private var historyStamp: String?
    private var streamedProfiles = false
    private var streamedHistory = false
    private var arrivalBinding: BackendBrowserArrivalBinding?
    private var cookieStamp: String?
    private var arrivalCookieCipher: BackendBrowserPasswordsCipher?
    private var arrivalCookieOriginals = BackendBrowserOriginalCatalog()
    private var arrivalCookiePartitions: [String: CookiePartition] = [:]
    private var arrivalCookiePending: [String: ArrivalCookieImport] = [:]
    private struct CookiePartition: Codable, Sendable {
        let profileID: String
        let revision: String
        let current: Set<String>
    }
    public struct ArrivalCookieImport: Codable, Sendable {
        public let entry: ArrivalEntry
        public let expectedPartition: String
    }
    private var arrivalReservations: [String: UUID] = [:]
    private var arrivalReservationWaiters: [CheckedContinuation<Void, Never>] = []
    @TaskLocal public static var arrivalReservation: UUID?
    private var completeProfiles = true
    private var completeHistory = true
    private var arrivalAdmissions: [UUID: BackendArrivalB7ProfileAdmission] = [:]
    private var arrivalListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var arrivalDrains: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// U1: why a file that did not read may not be written over (no copy of it could be kept), and what to tell the person.
    private var profilesBlocked: String?, historyBlocked: String?, loadProblem: String?
    private var pendingHistory: Task<Void, Never>?
    private var historyDirty = false
    /// Review P2-S6: profiles deleted on this Mac. Sync never brings one back (his delete rule);
    /// the Cloud and his other Macs keep their copies.
    private var removedHere: Set<String> = []
    private static let removedFile = "browser-profiles-removed.json"
    /// The list above could not be read (damaged): a profile missing here is not made again from another Mac's
    /// items until the list reads or is written anew. Its exact bytes are kept beside it (U1); nil copy = blocked.
    private var removedUnreadable = false, removedBlocked: String?
    private var lastHistoryFailure: String?
    public init(dataRoot: URL, requireWriter: @escaping RequireWriter,
                deleteWebsiteData: @escaping DeleteWebsiteData,
                completeDeletion: @escaping @Sendable (String, Bool) async throws -> Void = { _, _ in }) throws {
        try BackendBrowserProfilesFiles.validateRoot(dataRoot)
        self.dataRoot = dataRoot.standardizedFileURL
        self.requireWriter = requireWriter; self.deleteWebsiteData = deleteWebsiteData
        self.completeDeletion = completeDeletion
    }
    public func open() throws {
        guard !opened else { return }
        profilesBlocked = nil; historyBlocked = nil; loadProblem = nil
        completeProfiles = true; completeHistory = true
        arrivalOriginals = BackendBrowserOriginalCatalog()
        arrivalHistoryOriginals = BackendBrowserOriginalCatalog()
        let profilesFile = dataRoot.appendingPathComponent("browser-profiles.json"), historyFile = dataRoot.appendingPathComponent("browser-history.json")
        streamedProfiles = try BackendBrowserMetadataFile.isStream(profilesFile)
        streamedHistory = try BackendBrowserMetadataFile.isStream(historyFile)
        if streamedProfiles { try readProfileStream(profilesFile) }
        else if FileManager.default.fileExists(atPath: profilesFile.path) {
            do { try readLegacyProfiles(profilesFile) }
            catch where error is DecodingError || (error as? BackendArrivalB7Failure) == .damagedOwner {
                completeProfiles = false
                profilesBlocked = keepDamaged(profilesFile, "The saved browser profiles")
                profiles = [Self.defaultProfile]; activeID = "default"
            }
        }
        if streamedHistory { try readHistoryStream(historyFile) }
        else if FileManager.default.fileExists(atPath: historyFile.path) {
            do { try readLegacyHistory(historyFile) }
            catch where error is DecodingError || (error as? BackendArrivalB7Failure) == .damagedOwner {
                completeHistory = false
                historyBlocked = keepDamaged(historyFile, "The saved browser history")
                visits = []
            }
        }
        profileStamp = try BackendBrowserMetadataFile.fingerprint(profilesFile)
        historyStamp = try BackendBrowserMetadataFile.fingerprint(historyFile)
        removedUnreadable = false; removedBlocked = nil
        let removedURL = dataRoot.appendingPathComponent(Self.removedFile)
        if let removed = try BackendBrowserProfilesFiles.read(removedURL, maximum: 4 * 1024 * 1024) {
            do { removedHere = Set(try JSONDecoder().decode([String].self, from: removed).filter(Self.validID)) }
            catch {
                removedHere = []; removedUnreadable = true
                NSLog("[browser] %@ could not be read (%@): profiles missing on this Mac are not made again from other Macs until it reads",
                      Self.removedFile, String(describing: error))
                removedBlocked = keepDamaged(removedURL, "The list of browser profiles deleted on this Mac")
            }
        }
        opened = true
    }
    /// U1: keeps the file's exact bytes and says so; returns why nothing may be written over it when no copy could be kept.
    private func keepDamaged(_ file: URL, _ what: String) -> String? {
        let copy = DamagedFile.keepCopy(of: file), sentence = DamagedFile.sentence(what, copy: copy)
        loadProblem = [loadProblem, sentence].compactMap { $0 }.joined(separator: " ")
        return copy == nil ? sentence : nil
    }
    /// Why saved browser profiles or history may be missing, until the app opens them again.
    public func damagedFilesProblem() -> String? { loadProblem }
    public func state() throws -> BackendBrowserProfileState { try requireOpen(); return .init(profiles: profiles, activeID: activeID, retiringIDs: retiring) }
    /// A clean install's implicit default is not a local edit that may beat the account's
    /// saved default name at the initial pull. A real profiles file, including a deliberate
    /// rename back to Default, is always captured normally.
    public func cloudIsImplicitDefault(_ profile: BackendBrowserProfile) throws -> Bool {
        try requireOpen()
        return profile == Self.defaultProfile && profileStamp == nil
    }

    /// A profile deleted on this Mac (and not here now): items for it from other Macs are not placed.
    /// Throws while the deleted-profiles list is damaged: such a profile may have been deleted here.
    public func cloudRemovedHere(_ id: String) throws -> Bool {
        try requireOpen()
        if profiles.contains(where: { $0.id == id }) { return false }
        guard !removedUnreadable else { throw CloudFailure.unavailable }
        return removedHere.contains(id)
    }
    private func rememberRemoved(_ id: String) throws {
        if let removedBlocked { throw NativeRPCError(code: "browser-storage-write", message: removedBlocked) }
        let next = removedHere.union([id])
        try BackendBrowserProfilesFiles.write(try JSONEncoder().encode(next.sorted()), to: dataRoot.appendingPathComponent(Self.removedFile))
        removedHere = next; removedUnreadable = false
    }

    /// Released Cloud import uses the same metadata/history writer and its disk CAS. It never
    /// activates an Arrival account, changes the selected profile, or treats missing rows as deletes.
    public func cloudMergeProfile(_ value: NativeRPCValue, replace: Bool, expectingHash: String? = nil) throws -> CloudApplyStatus {
        try requireOpen(); try requireWriter()
        guard let id = value["id"].string, Self.validID(id), let name = value["name"].string,
            let created = value["createdAt"].number, created.isFinite, created >= 0,
            let avatar = value["avatar"].string, Self.cleanName(name, fallback: name) == name,
            Self.cleanAvatar(avatar) == avatar, !retiring.contains(id) else { throw CloudFailure.invalidRequest }
        let incoming = BackendBrowserProfile(id: id, name: name, createdAt: created, avatar: avatar)
        if let current = profiles.first(where: { $0.id == id }) {
            if current == incoming {
                if profileStamp == nil { try persist(profiles, active: activeID) }
                return .alreadyPresent
            }
            if current != Self.defaultProfile {
                guard replace, try CloudSyncBytes.hash(CloudSyncCanonical.encode(CloudValue(current.wireValue))) == expectingHash else { return .keptBoth }
            }
        }
        try persist(profiles.filter { $0.id != id } + [incoming], active: activeID)
        return .applied
    }
    public func cloudMergeVisit(_ value: NativeRPCValue, replace: Bool, expectingHash: String? = nil) throws -> CloudApplyStatus {
        guard let profile = value["profileId"].string, let url = value["url"].string,
            BrowserHistory.visitable(url) == url, let title = value["title"].string,
            BrowserHistory.cleanTitle(title) == title, let at = value["visitedAt"].number,
            at.isFinite, at >= 0, let count = value["visits"].number,
            count >= 1, count < Double(Int.max), count.rounded() == count else { throw CloudFailure.invalidRequest }
        try requireProfile(profile)
        let incoming = BrowserVisit(profileID: profile, url: url, title: title, visitedAt: at, visits: Int(count))
        if let current = visits.first(where: { $0.profileID == profile && $0.url == url }) {
            if current == incoming { return .alreadyPresent }
            guard replace, try CloudSyncBytes.hash(CloudSyncCanonical.encode(CloudValue(Self.visitValue(current)))) == expectingHash else { return .keptBoth }
        }
        try mutateHistory(profileID: profile) {
            visits.removeAll { $0.profileID == profile && $0.url == url }; visits.append(incoming)
        }
        try flushHistory()
        return .applied
    }
    public func requireProfile(_ id: String) throws {
        try requireOpen()
        guard !retiring.contains(id) else { throw NativeRPCError(code: "profile-retiring", message: "This browser profile is being deleted. New pages and operations are temporarily refused.") }
        guard profiles.contains(where: { $0.id == id }) else { throw NativeRPCError.invalidArguments("The browser profile does not exist.") }
    }
    public func create(name: String?) throws -> BackendBrowserProfile {
        try requireOpen(); try requireWriter()
        let made = BackendBrowserProfile(id: UUID().uuidString.lowercased(), name: Self.cleanName(name, fallback: "Profile \(profiles.count + 1)"),
            createdAt: Date().timeIntervalSince1970 * 1000, avatar: "")
        try persist(profiles + [made], active: activeID); return made
    }
    public func rename(id: String, name: String) throws -> BackendBrowserProfileState {
        try requireProfile(id); var next = profiles
        if let i = next.firstIndex(where: { $0.id == id }) { next[i].name = Self.cleanName(name, fallback: next[i].name) }
        try persist(next, active: activeID); return try state()
    }
    public func avatar(id: String, avatar: String) throws -> BackendBrowserProfileState {
        try requireProfile(id); var next = profiles
        if let i = next.firstIndex(where: { $0.id == id }) { next[i].avatar = Self.cleanAvatar(avatar) }
        try persist(next, active: activeID); return try state()
    }
    public func activate(id: String) throws -> BackendBrowserProfileState {
        try requireProfile(id); try persist(profiles, active: id); return try state()
    }
    public func delete(id: String) async throws -> BackendBrowserProfileState {
        try requireProfile(id); try requireWriter()
        guard id != "default" else { throw NativeRPCError.invalidArguments("The default profile cannot be deleted.") }
        retiring.insert(id)
        arrivalChanged()
        for admission in arrivalAdmissions.values where admission.profileID == id { admission.lifetime.invalidate() }
        if arrivalAdmissions.values.contains(where: { $0.profileID == id }) {
            await withCheckedContinuation { arrivalDrains[id, default: []].append($0) }
        }
        defer { retiring.remove(id) }
        // Keep a named profile if WebKit removal fails. A success must represent
        // actual data removal, rather than metadata hiding an uncleared store.
        do {
            try await deleteWebsiteData(id)
            try Task.checkCancellation()
            guard profiles.contains(where: { $0.id == id }) else { throw NativeRPCError(code: "profile-missing", message: "The deleting profile no longer exists.") }
            try rememberRemoved(id)
            try persist(profiles.filter { $0.id != id }, active: activeID == id ? "default" : activeID)
            try await completeDeletion(id, true)
            retiring.remove(id)
            return try state()
        } catch {
            try? await completeDeletion(id, false)
            throw error
        }
    }
    @discardableResult
    public func remember(profileID: String, url: String, title: String = "", at: Double = Date().timeIntervalSince1970 * 1000) throws -> Bool {
        try requireOpen()
        if profileID.isEmpty { return false } // isolated tabs never persist
        try requireProfile(profileID)
        guard BrowserHistory.visitable(url) != nil else { return false }
        try mutateHistory(profileID: profileID) {
            visits = BrowserHistory.note(visits, profileID: profileID, url: url, title: title, at: at, limit: Int.max)
        }
        return true
    }
    public func retitle(profileID: String, url: String, title: String) throws {
        try requireProfile(profileID); try requireWriter()
        let next = BrowserHistory.retitle(visits, profileID: profileID, url: url, title: title)
        if next != visits { try mutateHistory(profileID: profileID) { visits = next } }
    }
    public func history(profileID: String, query: String = "", limit: Int = 500) throws -> [BrowserVisit] {
        try requireProfile(profileID)
        let needle = BrowserHistory.needle(query)
        return Array(visits.filter { $0.profileID == profileID && BrowserHistory.matches($0, needle: needle) }
            .sorted { $0.visitedAt > $1.visitedAt }.prefix(max(0, min(5000, limit))))
    }
    public func suggest(profileID: String, typed: String) throws -> [BrowserVisit] {
        try requireProfile(profileID); return BrowserHistory.suggest(visits, profileID: profileID, typed: typed)
    }
    /// Replies with the list the sheet is showing, so an active search stays applied.
    public func forget(profileID: String, url: String, query: String = "") throws -> [BrowserVisit] {
        try requireProfile(profileID)
        try mutateHistory(profileID: profileID) { visits = BrowserHistory.forget(visits, profileID: profileID, url: url) }
        return try history(profileID: profileID, query: query)
    }
    /// A non-empty `query` clears only what that search matches, never the rest of the profile.
    public func clearHistory(profileID: String, query: String = "") throws -> [BrowserVisit] {
        try requireProfile(profileID)
        try mutateHistory(profileID: profileID) { visits = BrowserHistory.clear(visits, profileID: profileID, query: query) }
        return []
    }
    public func flushHistory() throws {
        pendingHistory?.cancel(); pendingHistory = nil
        guard opened, historyDirty else { return }
        try requireWriter()
        if let historyBlocked { lastHistoryFailure = historyBlocked; throw NativeRPCError(code: "browser-storage-unreadable", message: historyBlocked) }
        let priorOriginals = arrivalHistoryOriginals
        var written = false
        defer { if !written { arrivalHistoryOriginals = priorOriginals } }
        if let identity = arrivalIdentity {
            try arrivalCheckRoot()
            for visit in visits {
                _ = try arrivalHistoryOriginals.admit(.init(profileId: visit.profileID, recordType: .history,
                    identity: visit.url, fields: CloudValue(Self.visitValue(visit))), deviceID: identity.device,
                    keyEpoch: identity.epoch, modifiedAt: try BackendArrivalB7Originals.sourceStamp(visit.visitedAt))
            }
        }
        do {
            let target = dataRoot.appendingPathComponent("browser-history.json")
            try withBrowserMutation(entries: arrivalHistoryOriginals.all) {
                try arrivalFinalCheck(profiles: Set(visits.map(\.profileID)), entries: arrivalHistoryOriginals.all)
                if arrivalIdentity != nil || streamedHistory || !arrivalHistoryOriginals.all.isEmpty {
                    try BackendBrowserMetadataFile.write(target, expected: .some(historyStamp), finalCheck: {
                        try self.arrivalBinding?.validateInsideMutation(entries: self.arrivalHistoryOriginals.all)
                        try self.arrivalFinalCheck(profiles: Set(self.visits.map(\.profileID)), entries: self.arrivalHistoryOriginals.all)
                    }) { writer in
                        try writer.append("history", Data())
                        for visit in visits { try writer.append("visit", Self.visitValue(visit).encodedJSON()) }
                        try arrivalHistoryOriginals.write(to: writer, prefix: "originals")
                    }
                    streamedHistory = true
                } else {
                    let raw = NativeRPCValue.object([.init("version", .number(1)), .init("entries", .array(visits.map(Self.visitValue))), .init("arrivalOriginals", try arrivalHistoryOriginals.value())])
                    try BackendBrowserProfilesFiles.write(try raw.encodedJSON(), to: target)
                }
            }
            historyStamp = try BackendBrowserMetadataFile.fingerprint(target)
            historyDirty = false; lastHistoryFailure = nil
            written = true
            arrivalChanged()
        } catch { lastHistoryFailure = "The browser history could not be saved."; throw error }
    }
    public func historyWriteFailure() -> String? { lastHistoryFailure }
    public func close() throws {
        guard retiring.isEmpty, arrivalAdmissions.isEmpty, arrivalReservations.isEmpty else { throw NativeRPCError(code: "profile-retiring", message: "Wait for profile deletion to finish before closing its metadata store.") }
        try flushHistory(); opened = false; visits = []; profiles = [Self.defaultProfile]; activeID = "default"
        arrivalBinding?.authority.invalidate(); arrivalBinding = nil
        arrivalCookieCipher = nil; arrivalCookieOriginals = BackendBrowserOriginalCatalog()
        arrivalCookiePartitions = [:]; arrivalCookiePending = [:]
        arrivalIdentity = nil
        arrivalRootIdentity = nil
        arrivalOriginals = BackendBrowserOriginalCatalog()
        arrivalHistoryOriginals = BackendBrowserOriginalCatalog()
    }
    public func arrivalB7Capture(deviceID: String, keyEpoch: Int, subject: String? = nil) throws -> [ArrivalEntry] {
        let state = try arrivalB7Profiles()
        if let subject { try arrivalOriginals.bind(subject: subject); try arrivalHistoryOriginals.bind(subject: subject) }
        arrivalIdentity = (deviceID, keyEpoch)
        guard completeHistory else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        let previous = arrivalOriginals, previousHistory = arrivalHistoryOriginals
        let previousProfileStamp = profileStamp, previousHistoryStamp = historyStamp
        do {
            for profile in state.profiles {
                _ = try arrivalOriginals.admit(.init(profileId: profile.id, recordType: .profile,
                    identity: profile.id, fields: CloudValue(profile.wireValue.removing("partition").removing("isDefault"))),
                    deviceID: deviceID, keyEpoch: keyEpoch, modifiedAt: try BackendArrivalB7Originals.sourceStamp(profile.createdAt))
            }
            let profileIDs = Set(state.profiles.map(\.id))
            guard visits.allSatisfy({ profileIDs.contains($0.profileID) }) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
            for visit in visits {
                    _ = try arrivalHistoryOriginals.admit(.init(profileId: visit.profileID, recordType: .history,
                        identity: visit.url, fields: CloudValue(Self.visitValue(visit))),
                        deviceID: deviceID, keyEpoch: keyEpoch, modifiedAt: try BackendArrivalB7Originals.sourceStamp(visit.visitedAt))
            }
            if previous.all != arrivalOriginals.all { try persist(profiles, active: activeID) }
            if previousHistory.all != arrivalHistoryOriginals.all { historyDirty = true; try flushHistory() }
        } catch {
            if profileStamp == previousProfileStamp { arrivalOriginals = previous }
            if historyStamp == previousHistoryStamp { arrivalHistoryOriginals = previousHistory }
            throw error
        }
        return arrivalOriginals.all + arrivalHistoryOriginals.all
    }

    public func arrivalB7Accept(_ index: ArrivalVerifiedIndex, subject: String) throws {
        try requireOpen()
        let before = arrivalOriginals, historyBefore = arrivalHistoryOriginals
        let previousProfileStamp = profileStamp, previousHistoryStamp = historyStamp
        do {
            let profilesChanged = try arrivalOriginals.accept(index, subject: subject)
            let historyChanged = try arrivalHistoryOriginals.accept(index, subject: subject)
            if profilesChanged { try persist(profiles, active: activeID) }
            if historyChanged { historyDirty = true; try flushHistory() }
        } catch {
            if profileStamp == previousProfileStamp { arrivalOriginals = before }
            if historyStamp == previousHistoryStamp { arrivalHistoryOriginals = historyBefore }
            throw error
        }
    }
    public func arrivalB7Merge(_ restoration: BackendArrivalBrowser.Restoration) throws -> ArrivalPlacementReceipt {
        let entry = restoration.entry, record = restoration.record
        guard record.recordType == .profile || record.recordType == .history,
            entry.removed == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        try requireOpen(); try requireWriter()
        try arrivalCheckRoot()
        guard completeProfiles, completeHistory, !retiring.contains(record.profileId) else {
            throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
        if record.recordType == .history { try requireProfile(record.profileId) }
        let previous = arrivalOriginals, previousHistory = arrivalHistoryOriginals
        let oldProfiles = profiles, oldVisits = visits
        do {
            var originals = record.recordType == .history ? arrivalHistoryOriginals : arrivalOriginals
            let known = originals.all.filter { $0.recordId == entry.recordId }
            if known.isEmpty {
                let exists = record.recordType == .profile ? profiles.contains(where: { $0.id == record.profileId })
                    : visits.contains(where: { $0.profileID == record.profileId && $0.url == record.identity })
                guard !exists else { throw BackendArrivalB7Failure.unavailable("browser.originalLocalRevisionBeforeReplacement") }
            }
            let winner = try CloudArrivalCompatibility.resolve(known + [entry]).current
            try originals.remember(entry)
            try originals.adoptCurrent(winner)
            if winner == entry {
                let fields = record.fields.raw
                if record.recordType == .profile {
                    guard record.identity == record.profileId, fields["id"].string == record.profileId, let name = fields["name"].string,
                        let created = fields["createdAt"].number, let avatar = fields["avatar"].string,
                        Self.cleanName(name, fallback: name) == name, Self.cleanAvatar(avatar) == avatar else {
                        throw ArrivalBrowserHistoryFailure.invalidRecord
                    }
                    _ = try BackendArrivalB7Originals.sourceStamp(created)
                    let profile = BackendBrowserProfile(id: record.profileId, name: name, createdAt: created, avatar: avatar)
                    profiles.removeAll { $0.id == record.profileId }; profiles.append(profile)
                } else {
                    guard let url = fields["url"].string, BrowserHistory.visitable(url) == url, url == record.identity,
                        let title = fields["title"].string, BrowserHistory.cleanTitle(title) == title,
                        fields["profileId"].string == record.profileId, let at = fields["visitedAt"].number,
                        let count = fields["visits"].number, count >= 1, count < Double(Int.max), count.rounded() == count else {
                        throw ArrivalBrowserHistoryFailure.invalidRecord
                    }
                    _ = try BackendArrivalB7Originals.sourceStamp(at)
                    visits.removeAll { $0.profileID == record.profileId && $0.url == url }
                    visits.append(.init(profileID: record.profileId, url: url, title: title, visitedAt: at, visits: Int(count)))
                }
            }
            if record.recordType == .history {
                arrivalHistoryOriginals = originals; historyDirty = true; try flushHistory()
            } else {
                arrivalOriginals = originals; try persist(profiles, active: activeID)
            }
        } catch {
            arrivalOriginals = previous; arrivalHistoryOriginals = previousHistory
            profiles = oldProfiles; visits = oldVisits
            throw error
        }
        guard try arrivalB7Verify(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    public func arrivalB7Verify(_ entry: ArrivalEntry) throws -> Bool {
        let row = try BackendArrivalBrowser.record(entry)
        let history = row.recordType == .history
        guard history || row.recordType == .profile else { return false }
        let file = dataRoot.appendingPathComponent(history ? "browser-history.json" : "browser-profiles.json")
        if try BackendBrowserMetadataFile.isStream(file) {
            return try verifyStream(entry, history: history, file: file)
        }
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        return try verifyLegacy(entry, history: history, file: file)
    }

    public func arrivalB7Changes() -> AsyncStream<Void> {
        let id = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        arrivalListeners[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.arrivalRemoveListener(id) } }
        return pair.stream
    }
    private func arrivalRemoveListener(_ id: UUID) { arrivalListeners[id] = nil }
    private func arrivalChanged() { for listener in arrivalListeners.values { listener.yield(()) } }

    /// Exhaustive retained owner rows, independent of the History sheet's page limit.
    public func arrivalB7History(profileID: String) throws -> [BrowserVisit] {
        try requireProfile(profileID)
        try arrivalCheckRoot()
        guard completeHistory, historyBlocked == nil else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        return visits.filter { $0.profileID == profileID }
    }
    public func arrivalB7Profiles() throws -> BackendBrowserProfileState {
        try requireOpen()
        try arrivalCheckRoot()
        guard completeProfiles, profilesBlocked == nil, retiring.isEmpty else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        return try state()
    }
    public func arrivalB7OriginalEntries(history: Bool) throws -> [ArrivalEntry] {
        try requireOpen()
        guard history ? completeHistory : completeProfiles else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        return history ? arrivalHistoryOriginals.all : arrivalOriginals.all
    }
    public func arrivalB7Remember(_ entry: ArrivalEntry) throws {
        let record = try BackendArrivalBrowser.record(entry)
        guard record.recordType == .profile || record.recordType == .history else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        try requireProfile(record.profileId)
        let before = record.recordType == .history ? arrivalHistoryOriginals : arrivalOriginals
        do {
            if record.recordType == .history {
                try arrivalHistoryOriginals.remember(entry)
                historyDirty = true
                try flushHistory()
            } else {
                try arrivalOriginals.remember(entry)
                try persist(profiles, active: activeID)
            }
        } catch {
            if record.recordType == .history { arrivalHistoryOriginals = before }
            else { arrivalOriginals = before }
            throw error
        }
    }
    /// Admission is owned by this real profile. Deletion revokes first, drains, then clears WebKit.
    public func arrivalB7Admit(_ profileID: String) throws -> BackendArrivalB7ProfileAdmission {
        try requireProfile(profileID)
        let admission = BackendArrivalB7ProfileAdmission(profileID: profileID)
        arrivalAdmissions[admission.id] = admission
        return admission
    }
    public func arrivalB7Release(_ admission: BackendArrivalB7ProfileAdmission) {
        guard arrivalAdmissions[admission.id] === admission else { return }
        admission.lifetime.invalidate()
        arrivalAdmissions[admission.id] = nil
        if !arrivalAdmissions.values.contains(where: { $0.profileID == admission.profileID }) {
            let waiters = arrivalDrains.removeValue(forKey: admission.profileID) ?? []
            for waiter in waiters { waiter.resume() }
        }
    }

    private func arrivalCheckRoot() throws {
        let fd = Darwin.open(dataRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackendArrivalB7Failure.unavailable("browser.ownerRoot") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
        if let original = arrivalRootIdentity {
            guard original.device == info.st_dev, original.inode == info.st_ino else {
                throw BackendArrivalB7Failure.unavailable("browser.ownerRootChanged")
            }
        } else { arrivalRootIdentity = (info.st_dev, info.st_ino) }
    }
    /// Called by the enabled native assembly with the existing account/attachment authority.
    /// Installing a resolver alone never calls this method or reads a browser/key.
    public func arrivalBindOriginalOwner(_ binding: BackendBrowserArrivalBinding) throws {
        try requireOpen()
        if let old = arrivalBinding {
            guard old.lifetime === binding.lifetime, old.authority === binding.authority, old.subject == binding.subject else { throw CancellationError() }
        }
        try binding.check(entries: [])
        try arrivalOriginals.bind(subject: binding.subject)
        try arrivalHistoryOriginals.bind(subject: binding.subject)
        arrivalIdentity = (binding.deviceID, binding.keyEpoch)
        arrivalBinding = binding
        _ = try arrivalB7Capture(deviceID: binding.deviceID, keyEpoch: binding.keyEpoch, subject: binding.subject)
    }
    public func arrivalUnbindOriginalOwner(binding: BackendBrowserArrivalBinding) async {
        guard arrivalBinding?.authority === binding.authority else { return }
        binding.authority.invalidate()
        for id in arrivalReservations.values { arrivalAdmissions[id]?.lifetime.invalidate() }
        if !arrivalReservations.isEmpty {
            await withCheckedContinuation { arrivalReservationWaiters.append($0) }
        }
        guard arrivalBinding?.authority === binding.authority else { return }
        arrivalBinding = nil; arrivalIdentity = nil
        arrivalCookieCipher = nil; arrivalCookieOriginals = BackendBrowserOriginalCatalog()
        arrivalCookiePartitions = [:]; arrivalCookiePending = [:]
    }
    /// G28's native owner holds navigation/page/script exclusion around this actual metadata
    /// reservation. All ordinary writers below see the same token, including across suspension.
    public func arrivalWithProfileReservation<T: Sendable>(profileID: String,
        lifetime: CloudArrivalWriteLifetime, operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try requireProfile(profileID)
        guard let binding = arrivalBinding, binding.lifetime === lifetime else { throw ArrivalFailure.unavailable }
        try binding.check(entries: [])
        guard arrivalReservations[profileID] == nil else { throw ArrivalBrowserHistoryFailure.busy }
        let admission = try arrivalB7Admit(profileID)
        let token = admission.id
        arrivalReservations[profileID] = token
        defer {
            if arrivalReservations[profileID] == token { arrivalReservations[profileID] = nil }
            arrivalB7Release(admission)
            if arrivalReservations.isEmpty {
                let waiting = arrivalReservationWaiters; arrivalReservationWaiters.removeAll()
                for waiter in waiting { waiter.resume() }
            }
        }
        let value = try await Self.$arrivalReservation.withValue(token, operation: operation)
        try admission.lifetime.check()
        try binding.check(entries: [])
        try requireProfile(profileID)
        return value
    }
    private func withBrowserMutation<T>(entries: [ArrivalEntry], operation: () throws -> T) throws -> T {
        if let binding = arrivalBinding { return try binding.withMutation(entries: entries, operation: operation) }
        return try BackendArrivalW5Browser.withCurrentOwnerMutation(operation)
    }
    private func arrivalFinalCheck(profiles touched: Set<String>, entries: [ArrivalEntry]) throws {
        try requireWriter()
        for id in touched {
            if let token = arrivalReservations[id] {
                guard token == Self.arrivalReservation, let admission = arrivalAdmissions[token] else { throw ArrivalBrowserHistoryFailure.busy }
                try admission.lifetime.check()
            }
        }
        if arrivalBinding != nil { try arrivalCheckRoot() }
    }
    public func arrivalOriginalEntries(lifetime: CloudArrivalWriteLifetime) async throws -> AsyncThrowingStream<ArrivalEntry, Error> {
        if let scope = BackendBrowserArrivalCaller.scope { try scope.requireUnrestricted() }
        guard let binding = arrivalBinding, binding.lifetime === lifetime else { throw ArrivalFailure.unavailable }
        try binding.check(entries: [])
        _ = try arrivalB7Capture(deviceID: binding.deviceID, keyEpoch: binding.keyEpoch, subject: binding.subject)
        let ids = Set(profiles.map(\.id))
        guard completeProfiles, completeHistory, retiring.isEmpty, visits.allSatisfy({ ids.contains($0.profileID) }) else {
            throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
        let profileIDs = Set(profiles.map { BackendArrivalBrowser.Record(profileId: $0.id, recordType: .profile, identity: $0.id, fields: CloudValue(.object([]))).recordId })
        let historyIDs = Set(visits.map { BackendArrivalBrowser.Record(profileId: $0.profileID, recordType: .history, identity: $0.url, fields: CloudValue(.object([]))).recordId })
        // Vanished records remain retained locally, but are never exposed as a Bin source.
        guard arrivalCookieCipher != nil, arrivalCookiePending.isEmpty,
            ids.isSubset(of: Set(arrivalCookiePartitions.keys)) else {
            throw BackendArrivalB7Failure.unavailable("browser.completeCookiePartitionCut")
        }
        let cookieIDs = arrivalCookiePartitions.values.filter { ids.contains($0.profileID) }
            .reduce(into: Set<String>()) { $0.formUnion($1.current) }
        let partitions = try (arrivalOriginals.partitions(allowed: profileIDs) + arrivalHistoryOriginals.partitions(allowed: historyIDs)
            + arrivalCookieOriginals.partitions(allowed: cookieIDs))
            .sorted { left, right in
                guard let a = left.first, let b = right.first else { return left.count < right.count }
                return (a.payload.raw["profileId"].string ?? "", a.recordId) < (b.payload.raw["profileId"].string ?? "", b.recordId)
            }
        let cursor = BackendBrowserOriginalCursor(partitions, lifetime: lifetime, authority: binding.authority)
        return AsyncThrowingStream(unfolding: { try await cursor.next() })
    }
    /// The account-owned cipher comes from the existing unlocked graph. This file is part of
    /// this profile actor, and keeps cookie originals encrypted rather than in profiles.json.
    public func arrivalBindCookieOriginals(cipher: BackendBrowserPasswordsCipher,
        lifetime: CloudArrivalWriteLifetime) throws {
        guard let binding = arrivalBinding, binding.lifetime === lifetime else { throw ArrivalFailure.unavailable }
        try binding.check(entries: [])
        guard try cipher.available() else { throw CloudFailure.secretsLocked }
        let file = dataRoot.appendingPathComponent("browser-cookie-originals.bin")
        var originals = BackendBrowserOriginalCatalog()
        var partitions: [String: CookiePartition] = [:]
        var pending: [String: ArrivalCookieImport] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            var header = false
            try BackendBrowserMetadataFile.read(file, cipher: cipher) { type, bytes in
                if type == "cookies" {
                    guard !header, String(data: bytes, encoding: .utf8) == binding.subject else { throw BackendArrivalB7Failure.damagedOwner }
                    header = true
                } else if type == "partition" {
                    let partition = try JSONDecoder().decode(CookiePartition.self, from: bytes)
                    guard Self.validID(partition.profileID), UUID(uuidString: partition.revision) != nil,
                        partitions.updateValue(partition, forKey: partition.profileID) == nil else { throw BackendArrivalB7Failure.damagedOwner }
                } else if type == "pending" {
                    let value = try JSONDecoder().decode(ArrivalCookieImport.self, from: bytes)
                    let row = try BackendArrivalBrowser.record(value.entry)
                    guard row.recordType == .cookie, UUID(uuidString: value.expectedPartition) != nil,
                        pending.updateValue(value, forKey: row.profileId) == nil else { throw BackendArrivalB7Failure.damagedOwner }
                } else if try !originals.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
            }
            guard header else { throw BackendArrivalB7Failure.damagedOwner }
        }
        try originals.bind(subject: binding.subject)
        for entry in originals.all {
            let row = try BackendArrivalBrowser.record(entry)
            let cookie = try Self.cookie(row)
            guard row.recordType == .cookie, cookie.identity == row.identity else { throw BackendArrivalB7Failure.damagedOwner }
        }
        for partition in partitions.values {
            guard partition.current.allSatisfy({ id in
                originals.currentEntry(recordId: id)?.payload.raw["profileId"].string == partition.profileID
            }) else { throw BackendArrivalB7Failure.damagedOwner }
        }
        for (profile, value) in pending {
            guard partitions[profile]?.revision == value.expectedPartition, originals.all.contains(value.entry) else { throw BackendArrivalB7Failure.damagedOwner }
        }
        cookieStamp = try BackendBrowserMetadataFile.fingerprint(file)
        arrivalCookieCipher = cipher; arrivalCookieOriginals = originals
        arrivalCookiePartitions = partitions; arrivalCookiePending = pending
    }
    /// Native G28 holds its navigation/page/script transaction around this reservation. Only a
    /// complete WebKit partition is admitted; a failed scan or a shorter list gives no delete.
    /// Initial cookies have unknown source modification time (0), never an invented old stamp.
    public func arrivalCaptureCookies(profileID: String, cookies: [CloudBrowserCookie], complete: Bool,
        lifetime: CloudArrivalWriteLifetime) throws -> [ArrivalEntry] {
        let binding = try requireCookieReservation(profileID, lifetime: lifetime)
        guard complete, arrivalCookiePending[profileID] == nil else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        var originals = arrivalCookieOriginals
        var current = Set<String>()
        for cookie in cookies {
            try cookie.validate()
            guard cookie.profileId == profileID else { throw ArrivalBrowserHistoryFailure.invalidRecord }
            let record = BackendArrivalBrowser.Record(profileId: profileID, recordType: .cookie,
                identity: cookie.identity, fields: try ArrivalBrowserHistoryRecords.value(cookie))
            guard current.insert(record.recordId).inserted else { throw ArrivalBrowserHistoryFailure.invalidRecord }
            _ = try originals.admit(record, deviceID: binding.deviceID, keyEpoch: binding.keyEpoch, modifiedAt: 0)
        }
        let prior = arrivalCookiePartitions[profileID]
        let unchanged = prior?.current == current && originals.all == arrivalCookieOriginals.all
        if unchanged {
            // A source scan must settle: rewriting the same cut emits another source wake.
            // Keep the original writer's policy and disk CAS check on this read-only path.
            return try binding.withMutation(entries: originals.all) {
                try requireWriter(); try arrivalCheckRoot()
                guard try BackendBrowserMetadataFile.fingerprint(dataRoot.appendingPathComponent("browser-cookie-originals.bin")) == cookieStamp else {
                    throw BackendArrivalB7Failure.staleRevision
                }
                return originals.all.filter { current.contains($0.recordId) }
            }
        }
        var partitions = arrivalCookiePartitions
        partitions[profileID] = .init(profileID: profileID, revision: unchanged ? (prior?.revision ?? UUID().uuidString.lowercased()) : UUID().uuidString.lowercased(), current: current)
        try persistCookies(originals: originals, partitions: partitions, pending: arrivalCookiePending, binding: binding)
        return originals.all.filter { current.contains($0.recordId) }
    }
    /// Runtime rollback/readback only: exactly the current partition, never its retained/Bin
    /// history. G28 owns the native reservation before calling this internal owner capability.
    public func arrivalCurrentCookieOriginals(profileID: String, lifetime: CloudArrivalWriteLifetime) throws -> [ArrivalEntry] {
        _ = try requireCookieReservation(profileID, lifetime: lifetime)
        guard let partition = arrivalCookiePartitions[profileID] else { throw ArrivalFailure.unavailable }
        return arrivalCookieOriginals.all.filter { partition.current.contains($0.recordId)
            && arrivalCookieOriginals.currentVersion(recordId: $0.recordId) == $0.versionId }
    }
    public func arrivalCookiePartitionRevision(profileID: String, lifetime: CloudArrivalWriteLifetime) throws -> String {
        _ = try requireCookieReservation(profileID, lifetime: lifetime)
        guard let partition = arrivalCookiePartitions[profileID] else { throw ArrivalFailure.unavailable }
        return partition.revision
    }
    /// Persist the pending original and its predecessor cut before native WebKit is changed.
    /// On reopen, pending refuses source completeness until native readback/rollback settles it.
    public func arrivalPrepareCookieImport(_ entry: ArrivalEntry, expectedPartition: String,
        lifetime: CloudArrivalWriteLifetime) throws {
        let row = try BackendArrivalBrowser.record(entry)
        let binding = try requireCookieReservation(row.profileId, lifetime: lifetime)
        _ = try Self.cookie(row)
        guard entry.removed == nil, arrivalCookiePending[row.profileId] == nil,
            arrivalCookiePartitions[row.profileId]?.revision == expectedPartition else { throw BackendArrivalB7Failure.staleRevision }
        var originals = arrivalCookieOriginals
        try originals.remember(entry)
        var pending = arrivalCookiePending
        pending[row.profileId] = .init(entry: entry, expectedPartition: expectedPartition)
        try persistCookies(originals: originals, partitions: arrivalCookiePartitions, pending: pending, binding: binding)
    }
    /// Readback is the complete independently reopened native partition, not an echoed digest.
    /// g68 must supply it while G28 still excludes pages and ordinary cookie writes.
    public func arrivalCommitCookieImport(_ entry: ArrivalEntry, readback: [CloudBrowserCookie],
        lifetime: CloudArrivalWriteLifetime) throws -> ArrivalPlacementReceipt {
        let row = try BackendArrivalBrowser.record(entry)
        let binding = try requireCookieReservation(row.profileId, lifetime: lifetime)
        guard let pending = arrivalCookiePending[row.profileId], pending.entry == entry,
            let partition = arrivalCookiePartitions[row.profileId], partition.revision == pending.expectedPartition else { throw BackendArrivalB7Failure.staleRevision }
        let incoming = try Self.cookie(row)
        var expected: [String: CloudBrowserCookie] = [:]
        for original in arrivalCookieOriginals.all where partition.current.contains(original.recordId)
            && arrivalCookieOriginals.currentVersion(recordId: original.recordId) == original.versionId {
            let cookie = try Self.cookie(BackendArrivalBrowser.record(original))
            expected[cookie.identity] = cookie
        }
        let known = arrivalCookieOriginals.all.filter { $0.recordId == entry.recordId }
        let winner = try CloudArrivalCompatibility.resolve(known).current
        guard winner == entry else { throw BackendArrivalB7Failure.staleRevision }
        expected[incoming.identity] = incoming
        var actual: [String: CloudBrowserCookie] = [:]
        for cookie in readback {
            try cookie.validate()
            guard cookie.profileId == row.profileId, actual.updateValue(cookie, forKey: cookie.identity) == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        }
        guard actual == expected else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        var originals = arrivalCookieOriginals
        try originals.adoptCurrent(entry)
        var partitions = arrivalCookiePartitions
        partitions[row.profileId] = .init(profileID: row.profileId, revision: UUID().uuidString.lowercased(), current: partition.current.union([entry.recordId]))
        var remaining = arrivalCookiePending; remaining[row.profileId] = nil
        try persistCookies(originals: originals, partitions: partitions, pending: remaining, binding: binding)
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    public func arrivalRollbackCookieImport(profileID: String, readback: [CloudBrowserCookie],
        lifetime: CloudArrivalWriteLifetime) throws {
        let binding = try requireCookieReservation(profileID, lifetime: lifetime)
        guard let pending = arrivalCookiePending[profileID], let partition = arrivalCookiePartitions[profileID],
            pending.expectedPartition == partition.revision else { throw BackendArrivalB7Failure.staleRevision }
        var expected: [String: CloudBrowserCookie] = [:]
        for entry in arrivalCookieOriginals.all where partition.current.contains(entry.recordId)
            && arrivalCookieOriginals.currentVersion(recordId: entry.recordId) == entry.versionId {
            let cookie = try Self.cookie(BackendArrivalBrowser.record(entry))
            expected[cookie.identity] = cookie
        }
        var actual: [String: CloudBrowserCookie] = [:]
        for cookie in readback {
            try cookie.validate()
            guard cookie.profileId == profileID, actual.updateValue(cookie, forKey: cookie.identity) == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        }
        guard expected == actual else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        var remaining = arrivalCookiePending; remaining[profileID] = nil
        // The losing incoming original remains retained; rollback changes no Cloud intent.
        try persistCookies(originals: arrivalCookieOriginals, partitions: arrivalCookiePartitions, pending: remaining, binding: binding)
    }
    /// Keeps a losing original without changing WebKit or advancing the current partition.
    public func arrivalRetainSupersededCookie(_ entry: ArrivalEntry,
        lifetime: CloudArrivalWriteLifetime) throws -> Bool {
        let row = try BackendArrivalBrowser.record(entry)
        let binding = try requireCookieReservation(row.profileId, lifetime: lifetime)
        _ = try Self.cookie(row)
        guard entry.removed == nil, arrivalCookiePending[row.profileId] == nil else { throw BackendArrivalB7Failure.staleRevision }
        let known = arrivalCookieOriginals.all.filter { $0.recordId == entry.recordId }
        guard try CloudArrivalCompatibility.resolve(known + [entry]).current != entry else { return false }
        var originals = arrivalCookieOriginals
        try originals.remember(entry)
        try persistCookies(originals: originals, partitions: arrivalCookiePartitions, pending: arrivalCookiePending, binding: binding)
        return true
    }
    public func arrivalVerifyCookieOriginal(_ entry: ArrivalEntry, readback: [CloudBrowserCookie],
        lifetime: CloudArrivalWriteLifetime) throws -> Bool {
        let row = try BackendArrivalBrowser.record(entry)
        _ = try requireCookieReservation(row.profileId, lifetime: lifetime)
        guard arrivalCookiePending[row.profileId] == nil,
            arrivalCookieOriginals.all.contains(entry), let partition = arrivalCookiePartitions[row.profileId],
            partition.current.contains(entry.recordId),
            let current = arrivalCookieOriginals.currentEntry(recordId: entry.recordId),
            try CloudArrivalCompatibility.resolve([current, entry]).current.versionId == current.versionId else { return false }
        var expected: [String: CloudBrowserCookie] = [:]
        for original in arrivalCookieOriginals.all where partition.current.contains(original.recordId)
            && arrivalCookieOriginals.currentVersion(recordId: original.recordId) == original.versionId {
            let cookie = try Self.cookie(BackendArrivalBrowser.record(original))
            expected[cookie.identity] = cookie
        }
        var actual: [String: CloudBrowserCookie] = [:]
        for cookie in readback {
            try cookie.validate()
            guard cookie.profileId == row.profileId, actual.updateValue(cookie, forKey: cookie.identity) == nil else {
                throw ArrivalBrowserHistoryFailure.invalidRecord
            }
        }
        return actual == expected
    }
    /// Reopens this owner's durable decision after a possibly committed metadata write.
    public func arrivalReloadCookieOriginals(lifetime: CloudArrivalWriteLifetime) throws {
        guard let cipher = arrivalCookieCipher else { throw CloudFailure.secretsLocked }
        try arrivalBindCookieOriginals(cipher: cipher, lifetime: lifetime)
    }
    public func arrivalPendingCookieImports(lifetime: CloudArrivalWriteLifetime) throws -> [ArrivalCookieImport] {
        guard let binding = arrivalBinding, binding.lifetime === lifetime else { throw ArrivalFailure.unavailable }
        try binding.check(entries: [])
        return Array(arrivalCookiePending.values)
    }
    private static func cookie(_ row: BackendArrivalBrowser.Record) throws -> CloudBrowserCookie {
        guard row.recordType == .cookie else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        let cookie = try JSONDecoder().decode(CloudBrowserCookie.self, from: row.fields.raw.encodedJSON())
        try cookie.validate()
        guard cookie.profileId == row.profileId, cookie.identity == row.identity else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        return cookie
    }
    private func requireCookieReservation(_ profileID: String, lifetime: CloudArrivalWriteLifetime) throws -> BackendBrowserArrivalBinding {
        try requireProfile(profileID)
        guard let binding = arrivalBinding, binding.lifetime === lifetime, arrivalCookieCipher != nil,
            let token = arrivalReservations[profileID], token == Self.arrivalReservation else { throw ArrivalFailure.unavailable }
        guard let admission = arrivalAdmissions[token] else { throw ArrivalFailure.unavailable }
        try admission.lifetime.check()
        try binding.check(entries: [])
        return binding
    }
    private func persistCookies(originals: BackendBrowserOriginalCatalog, partitions: [String: CookiePartition],
        pending: [String: ArrivalCookieImport], binding: BackendBrowserArrivalBinding) throws {
        guard let cipher = arrivalCookieCipher else { throw CloudFailure.secretsLocked }
        try binding.withMutation(entries: originals.all) {
            try requireWriter(); try arrivalCheckRoot()
            try BackendBrowserMetadataFile.write(dataRoot.appendingPathComponent("browser-cookie-originals.bin"), cipher: cipher, expected: .some(cookieStamp),
                finalCheck: { try binding.validateInsideMutation(entries: originals.all); try self.arrivalCheckRoot() }) { writer in
                try writer.append("cookies", Data(binding.subject.utf8))
                for id in partitions.keys.sorted() {
                    if let partition = partitions[id] { try writer.append("partition", JSONEncoder().encode(partition)) }
                }
                try originals.write(to: writer, prefix: "originals")
                for id in pending.keys.sorted() {
                    if let value = pending[id] { try writer.append("pending", JSONEncoder().encode(value)) }
                }
            }
            cookieStamp = try BackendBrowserMetadataFile.fingerprint(dataRoot.appendingPathComponent("browser-cookie-originals.bin"))
            arrivalCookieOriginals = originals; arrivalCookiePartitions = partitions; arrivalCookiePending = pending
        }
        arrivalChanged()
    }
    /// Q2's archive bytes are pinned by the existing protected file owner, under this same
    /// real profile reservation. g25 owns archive representation/import, g27 owns file custody.
    public func arrivalRetainProfileArchive(entry: ArrivalEntry, source: URL,
        content: BackendArrivalOriginalContent, lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original {
        let row = try BackendArrivalBrowser.record(entry)
        guard row.recordType == .siteData, row.file != nil, entry.removed == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        let binding = try requireCookieReservation(row.profileId, lifetime: lifetime)
        let token = Self.arrivalReservation
        let original = try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source, content: content, lifetime: lifetime)
        _ = try requireCookieReservation(row.profileId, lifetime: lifetime)
        guard token == Self.arrivalReservation else { throw CancellationError() }
        try binding.check(entries: [entry])
        return original
    }
    /// Reopen a registered cookie original through G08, never an arbitrary credential reference.
    /// The descriptor AND independently read bytes must match the exact current/pending entry.
    /// These values remain runtime-only, with no script, RPC, tool or Bin contribution.
    public func arrivalReadCookieOriginal(_ entry: ArrivalEntry, reference: String,
        secrets: BackendArrivalB3SecretAccess, lifetime: CloudArrivalWriteLifetime) async throws -> CloudBrowserCookie {
        let row = try BackendArrivalBrowser.record(entry)
        let binding = try requireCookieReservation(row.profileId, lifetime: lifetime)
        guard row.recordType == .cookie, entry.removed == nil,
            arrivalCookiePending[row.profileId]?.entry == entry
                || (arrivalCookiePartitions[row.profileId]?.current.contains(entry.recordId) == true
                    && arrivalCookieOriginals.currentVersion(recordId: entry.recordId) == entry.versionId
                    && arrivalCookieOriginals.all.contains(entry)) else { throw ArrivalFailure.unavailable }
        let partitionRevision = arrivalCookiePartitions[row.profileId]?.revision
        let pendingVersion = arrivalCookiePending[row.profileId]?.entry.versionId
        let material = try await secrets.material(reference: reference)
        guard material.rawBytes == entry.rawBytes.value, material.rawSha256 == entry.rawSha256 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        var data = Data()
        var offset: Int64 = 0
        var digest = SHA256()
        while offset < material.rawBytes {
            _ = try requireCookieReservation(row.profileId, lifetime: lifetime)
            let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), material.rawBytes - offset))
            let bytes = try await secrets.read(material, offset: offset, maximumBytes: maximum)
            guard bytes.count == maximum else { throw ArrivalBrowserHistoryFailure.verificationFailed }
            digest.update(data: bytes); data.append(bytes); offset += Int64(bytes.count)
        }
        _ = try requireCookieReservation(row.profileId, lifetime: lifetime)
        try binding.check(entries: [entry])
        guard partitionRevision == arrivalCookiePartitions[row.profileId]?.revision,
            pendingVersion == arrivalCookiePending[row.profileId]?.entry.versionId else { throw BackendArrivalB7Failure.staleRevision }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == entry.rawSha256,
            try JSONDecoder().decode(BackendArrivalBrowser.Record.self, from: data) == row else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        return try Self.cookie(row)
    }
    private func readLegacyProfiles(_ file: URL) throws {
        let reader = try BackendBrowserLegacyJSON(file: file)
        var read: [BackendBrowserProfile] = []
        var ids = Set<String>()
        var wanted: String?
        var original = BackendBrowserOriginalCatalog()
        var found = false
        try reader.object { name, reader in
            switch name {
            case "profiles":
                found = true
                try reader.array { reader in
                    let row = try reader.native()
                    guard let id = row["id"].string, Self.validID(id), ids.insert(id).inserted else {
                        completeProfiles = false; return
                    }
                    read.append(.init(id: id, name: Self.cleanName(row["name"].string, fallback: id == "default" ? "Default" : "Profile"),
                        createdAt: row["createdAt"].number ?? 0, avatar: Self.cleanAvatar(row["avatar"].string ?? "")))
                }
            case "activeId": wanted = try reader.native().string
            case "arrivalOriginals": if try !reader.consumeNull() { original = try BackendBrowserOriginalCatalog(legacy: reader) }
            default: _ = try reader.native()
            }
        }
        try reader.finish()
        if !found { completeProfiles = false }
        if !completeProfiles { profilesBlocked = keepDamaged(file, "The saved browser profiles") }
        if !ids.contains("default") { read.insert(Self.defaultProfile, at: 0) }
        profiles = read; activeID = wanted.flatMap { ids.contains($0) ? $0 : nil } ?? "default"
        guard try original.all.allSatisfy({ try BackendArrivalBrowser.record($0).recordType == .profile }) else { throw BackendArrivalB7Failure.damagedOwner }
        arrivalOriginals = original
    }
    private func readLegacyHistory(_ file: URL) throws {
        let reader = try BackendBrowserLegacyJSON(file: file)
        var read: [BrowserVisit] = []
        var original = BackendBrowserOriginalCatalog()
        var found = false
        try reader.object { name, reader in
            if name == "entries" {
                found = true
                try reader.array { reader in
                    let row = try reader.native()
                    guard let id = row["profileId"].string ?? row["profileID"].string, !id.isEmpty,
                        let url = BrowserHistory.visitable(row["url"].string ?? "") else { completeHistory = false; return }
                    let count = row["visits"].number ?? 1
                    read.append(.init(profileID: id, url: url, title: BrowserHistory.cleanTitle(row["title"].string ?? ""),
                        visitedAt: row["visitedAt"].number ?? 0, visits: Int(min(Double(Int.max / 2), max(1, count.rounded(.down))))))
                }
            } else if name == "arrivalOriginals" {
                if try !reader.consumeNull() { original = try BackendBrowserOriginalCatalog(legacy: reader) }
            } else { _ = try reader.native() }
        }
        try reader.finish()
        if !found { completeHistory = false }
        if !completeHistory { historyBlocked = keepDamaged(file, "The saved browser history") }
        guard try original.all.allSatisfy({ try BackendArrivalBrowser.record($0).recordType == .history }) else { throw BackendArrivalB7Failure.damagedOwner }
        visits = read.sorted { $0.visitedAt > $1.visitedAt }; arrivalHistoryOriginals = original
    }
    private func readProfileStream(_ file: URL) throws {
        var read: [BackendBrowserProfile] = []
        var ids = Set<String>()
        var active: String?
        var originals = BackendBrowserOriginalCatalog()
        try BackendBrowserMetadataFile.read(file) { type, bytes in
            if type == "profiles" {
                guard active == nil, let value = String(data: bytes, encoding: .utf8), Self.validID(value) else { throw BackendArrivalB7Failure.damagedOwner }
                active = value
            } else if type == "profile" {
                let row = try NativeRPCValue.parseJSON(bytes, maximumBytes: bytes.count)
                guard let id = row["id"].string, Self.validID(id), ids.insert(id).inserted,
                    let name = row["name"].string, let at = row["createdAt"].number, let avatar = row["avatar"].string,
                    Self.cleanName(name, fallback: name) == name, Self.cleanAvatar(avatar) == avatar else { throw BackendArrivalB7Failure.damagedOwner }
                _ = try BackendArrivalB7Originals.sourceStamp(at)
                read.append(.init(id: id, name: name, createdAt: at, avatar: avatar))
            } else if try !originals.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
        }
        guard let active, ids.contains(active), ids.contains("default") else { throw BackendArrivalB7Failure.damagedOwner }
        guard try originals.all.allSatisfy({ try BackendArrivalBrowser.record($0).recordType == .profile }) else { throw BackendArrivalB7Failure.damagedOwner }
        profiles = read; activeID = active; arrivalOriginals = originals
    }
    private func readHistoryStream(_ file: URL) throws {
        var read: [BrowserVisit] = []
        var identities = Set<String>()
        var header = false
        var originals = BackendBrowserOriginalCatalog()
        try BackendBrowserMetadataFile.read(file) { type, bytes in
            if type == "history" {
                guard !header, bytes.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }; header = true
            } else if type == "visit" {
                let row = try NativeRPCValue.parseJSON(bytes, maximumBytes: bytes.count)
                guard let profile = row["profileId"].string, Self.validID(profile),
                    let url = row["url"].string, BrowserHistory.visitable(url) == url,
                    let title = row["title"].string, BrowserHistory.cleanTitle(title) == title,
                    let at = row["visitedAt"].number, let count = row["visits"].number,
                    count >= 1, count < Double(Int.max), count.rounded() == count,
                    identities.insert(ArrivalBrowserHistoryRecords.identity([profile, url])).inserted else { throw BackendArrivalB7Failure.damagedOwner }
                _ = try BackendArrivalB7Originals.sourceStamp(at)
                read.append(.init(profileID: profile, url: url, title: title, visitedAt: at, visits: Int(count)))
            } else if try !originals.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
        }
        guard header else { throw BackendArrivalB7Failure.damagedOwner }
        guard try originals.all.allSatisfy({ try BackendArrivalBrowser.record($0).recordType == .history }) else { throw BackendArrivalB7Failure.damagedOwner }
        visits = read; arrivalHistoryOriginals = originals
    }
    private func verifyLegacy(_ entry: ArrivalEntry, history: Bool, file: URL) throws -> Bool {
        let row = try BackendArrivalBrowser.record(entry)
        let reader = try BackendBrowserLegacyJSON(file: file)
        var originals = BackendBrowserOriginalCatalog()
        var found = false
        var rows = false
        try reader.object { key, reader in
            if key == (history ? "entries" : "profiles") {
                rows = true
                try reader.array { reader in
                    let value = try reader.native()
                    if CloudValue(history ? value : value.removing("partition").removing("isDefault")) == row.fields { found = true }
                }
            } else if key == "arrivalOriginals" {
                if try !reader.consumeNull() { originals = try BackendBrowserOriginalCatalog(legacy: reader) }
            } else { _ = try reader.native() }
        }
        try reader.finish()
        guard rows, originals.all.contains(entry) else { return false }
        return originals.currentVersion(recordId: entry.recordId) != entry.versionId || found
    }
    private func verifyStream(_ entry: ArrivalEntry, history: Bool, file: URL) throws -> Bool {
        let row = try BackendArrivalBrowser.record(entry)
        var originals = BackendBrowserOriginalCatalog()
        var found = false
        var header = false
        try BackendBrowserMetadataFile.read(file) { type, bytes in
            if type == (history ? "visit" : "profile") {
                let value = try NativeRPCValue.parseJSON(bytes, maximumBytes: bytes.count)
                if CloudValue(history ? value : value.removing("partition").removing("isDefault")) == row.fields { found = true }
            } else if type == (history ? "history" : "profiles") {
                guard !header, history ? bytes.isEmpty : Self.validID(String(decoding: bytes, as: UTF8.self)) else { throw BackendArrivalB7Failure.damagedOwner }
                header = true
            } else if try !originals.read(type: type, data: bytes, prefix: "originals") { throw BackendArrivalB7Failure.damagedOwner }
        }
        guard header, originals.all.contains(entry) else { return false }
        return originals.currentVersion(recordId: entry.recordId) != entry.versionId || found
    }
    private func requireOpen() throws {
        guard opened else { throw NativeRPCError(code: "browser-not-open", message: "Open the browser profile store explicitly before using it.") }
    }
    private func persist(_ next: [BackendBrowserProfile], active: String) throws {
        try requireWriter()
        if let profilesBlocked { throw NativeRPCError(code: "browser-storage-unreadable", message: profilesBlocked) }
        let priorOriginals = arrivalOriginals
        var written = false
        defer { if !written { arrivalOriginals = priorOriginals } }
        if let identity = arrivalIdentity {
            try arrivalCheckRoot()
            for profile in next {
                _ = try arrivalOriginals.admit(.init(profileId: profile.id, recordType: .profile,
                    identity: profile.id, fields: CloudValue(profile.wireValue.removing("partition").removing("isDefault"))),
                    deviceID: identity.device, keyEpoch: identity.epoch,
                    modifiedAt: Int64(Date().timeIntervalSince1970 * 1000))
            }
        }
        let priorRows = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
        let nextIDs = Set(next.map(\.id))
        var touched = Set(next.filter { priorRows[$0.id] != $0 }.map(\.id))
        touched.formUnion(profiles.filter { !nextIDs.contains($0.id) }.map(\.id))
        if activeID != active { touched.formUnion([activeID, active]) }
        let mutations = arrivalOriginals.all.filter { touched.contains($0.payload.raw["profileId"].string ?? "") }
        try withBrowserMutation(entries: mutations) {
            try arrivalFinalCheck(profiles: touched, entries: mutations)
            let target = dataRoot.appendingPathComponent("browser-profiles.json")
            if arrivalIdentity != nil || streamedProfiles || !arrivalOriginals.all.isEmpty {
                try BackendBrowserMetadataFile.write(target, expected: .some(profileStamp), finalCheck: {
                    try self.arrivalBinding?.validateInsideMutation(entries: mutations)
                    try self.arrivalFinalCheck(profiles: touched, entries: mutations)
                }) { writer in
                    try writer.append("profiles", Data(active.utf8))
                    for profile in next { try writer.append("profile", profile.wireValue.encodedJSON()) }
                    try arrivalOriginals.write(to: writer, prefix: "originals")
                }
                streamedProfiles = true
            } else {
                let value = try BackendBrowserProfileState(profiles: next, activeID: active).wireValue.setting("version", .number(1))
                    .setting("arrivalOriginals", arrivalOriginals.value())
                try BackendBrowserProfilesFiles.write(try value.encodedJSON(pretty: true), to: target)
            }
        }
        profileStamp = try BackendBrowserMetadataFile.fingerprint(dataRoot.appendingPathComponent("browser-profiles.json"))
        profiles = next; activeID = active
        written = true
        arrivalChanged()
    }
    private func mutateHistory(profileID: String, operation: () throws -> Void) throws {
        let before = visits
        let dirty = historyDirty
        do {
            try arrivalBinding?.check(entries: arrivalHistoryOriginals.all)
            try arrivalFinalCheck(profiles: [profileID], entries: arrivalHistoryOriginals.all)
            // No suspension occurs before flush's acquired writer commit. Transient model
            // changes stay private to this actor turn and are rolled back if that commit fails.
            try operation()
            if arrivalIdentity != nil { historyDirty = true; try flushHistory() }
            else { scheduleHistory() }
        } catch { visits = before; historyDirty = dirty; throw error }
    }
    private func scheduleHistory() {
        historyDirty = true
        guard pendingHistory == nil else { return }
        pendingHistory = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)); try Task.checkCancellation() } catch { return }
            await self?.scheduledHistoryWrite()
        }
    }
    private func scheduledHistoryWrite() { pendingHistory = nil; do { try flushHistory() } catch { lastHistoryFailure = "The browser history could not be saved." } }
    private static let defaultProfile = BackendBrowserProfile(id: "default", name: "Default", createdAt: 0, avatar: "")
    public static func normalizedID(_ id: String) -> String { id.isEmpty ? "default" : id }
    public static func validID(_ id: String) -> Bool {
        id == "default" || id.range(of: #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#, options: .regularExpression) != nil
    }
    private static func cleanName(_ value: String?, fallback: String) -> String {
        let flat = (value ?? "").replacingOccurrences(of: #"[\x00-\x1f\x7f]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.isEmpty ? fallback : String(flat.prefix(40))
    }
    private static func cleanAvatar(_ value: String) -> String {
        let clean = value.replacingOccurrences(of: #"[\x00-\x1f\x7f]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.unicodeScalars.first.map(String.init) ?? ""
    }
    public static func visitValue(_ visit: BrowserVisit) -> NativeRPCValue {
        .object([.init("profileId", .string(visit.profileID)), .init("url", .string(visit.url)), .init("title", .string(visit.title)),
            .init("visitedAt", .number(visit.visitedAt)), .init("visits", .number(Double(visit.visits)))])
    }
}

/// Constants-only path construction; no profile or remote identifier becomes a
/// path. O_NOFOLLOW refuses symlink targets, and rename keeps writes atomic.
enum BackendBrowserProfilesFiles {
    static func validateRoot(_ root: URL) throws {
        guard root.isFileURL, root.path.hasPrefix("/"), !root.path.contains("\0") else { throw NativeRPCError.invalidArguments("Browser storage needs an explicit absolute app data root.") }
    }
    static func read(_ file: URL, maximum: Int) throws -> Data? {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw NativeRPCError(code: "browser-storage-read", message: "The browser storage file could not be opened safely.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size >= 0, metadata.st_size <= maximum else {
            throw NativeRPCError(code: "browser-storage-size", message: "The browser storage file is not a supported regular file.")
        }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw NativeRPCError(code: "browser-storage-size", message: "The browser storage file exceeds its size limit.") }
        return data
    }
    static func write(_ data: Data, to file: URL, secret: Bool = false) throws {
        guard data.count <= 64 * 1024 * 1024 else { throw BackendArrivalB7Failure.unavailable("browser.largeOwnerEnvelope") }
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw NativeRPCError(code: "browser-storage-write", message: "The browser storage file could not be created safely.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temporary) }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0, fchmod(fd, 0o600) == 0, rename(temporary.path, file.path) == 0 else {
            throw NativeRPCError(code: "browser-storage-write", message: "The browser storage file could not be saved.")
        }
        let directoryFD = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directoryFD >= 0 else { throw NativeRPCError(code: "browser-storage-write", message: "The browser storage directory could not be synchronized.") }
        defer { Darwin.close(directoryFD) }
        guard fsync(directoryFD) == 0, try read(file, maximum: max(data.count, 1)) == data else {
            throw ArrivalBrowserHistoryFailure.verificationFailed
        }
    }
}

/// The revision ledger is still inside its actual browser owner. Partitioning its encoding by
/// logical record avoids making the sum of all profiles/history a wire-manifest-sized object.
/// Each partition retains B7's original receipt and current-head representation unchanged.
struct BackendBrowserOriginalCatalog: Sendable {
  private var records: [String: BackendArrivalB7Originals] = [:]
  private var subject: String?

  init() {}
  init(value: NativeRPCValue) throws {
    if value.isNullish { return }
    let legacy = try BackendArrivalB7Originals(value: value)
    subject = value["boundSubject"].string
    let entries = value["entries"].elements ?? []
    let accepted = value["accepted"].elements ?? []
    for id in Set(legacy.all.map(\.recordId)) {
      var partition = value.setting("entries", .array(entries.filter { $0["recordId"].string == id }))
        .setting("accepted", .array(accepted.filter { $0["entry"]["recordId"].string == id }))
      if let head = value["current"][id].string { partition = partition.setting("current", .object([.init(id, .string(head))])) }
      else { partition = partition.removing("current") }
      records[id] = try BackendArrivalB7Originals(value: partition)
    }
  }
  var all: [ArrivalEntry] { records.keys.sorted().flatMap { records[$0]?.all ?? [] } }
  mutating func bind(subject: String) throws {
    guard !subject.isEmpty, self.subject == nil || self.subject == subject else {
      throw BackendArrivalB7Failure.unavailable("browser.originalOwnerAccountMapping")
    }
    for id in records.keys { try records[id]?.bind(subject: subject) }
    self.subject = subject
  }
  func original(recordId: String, payload: CloudValue) -> ArrivalEntry? { records[recordId]?.original(recordId: recordId, payload: payload) }
  func currentVersion(recordId: String) -> String? { records[recordId]?.currentVersion(recordId: recordId) }
  func currentEntry(recordId: String) -> ArrivalEntry? {
    guard let ledger = records[recordId], let version = ledger.currentVersion(recordId: recordId) else { return nil }
    return ledger.all.first { $0.versionId == version }
  }
  mutating func remember(_ entry: ArrivalEntry) throws {
    var ledger = records[entry.recordId] ?? BackendArrivalB7Originals()
    if let subject { try ledger.bind(subject: subject) }
    try ledger.remember(entry)
    records[entry.recordId] = ledger
  }
  mutating func adoptCurrent(_ entry: ArrivalEntry) throws {
    guard var ledger = records[entry.recordId] else { throw BackendArrivalB7Failure.staleRevision }
    try ledger.adoptCurrent(entry)
    records[entry.recordId] = ledger
  }
  mutating func admit(_ record: BackendArrivalBrowser.Record, deviceID: String, keyEpoch: Int,
    modifiedAt: Int64) throws -> ArrivalEntry {
    var ledger = records[record.recordId] ?? BackendArrivalB7Originals()
    if let subject { try ledger.bind(subject: subject) }
    let entry = try ledger.admit(record, deviceID: deviceID, keyEpoch: keyEpoch, modifiedAt: modifiedAt)
    records[record.recordId] = ledger
    return entry
  }
  mutating func accept(_ index: ArrivalVerifiedIndex, subject: String) throws -> Bool {
    try bind(subject: subject)
    var changed = false
    for id in records.keys {
      if try records[id]?.accept(index, subject: subject) == true { changed = true }
    }
    return changed
  }
  /// Compatibility for the old envelope only. Activated writers use write(to:) below.
  func value() throws -> NativeRPCValue {
    var ledger = BackendArrivalB7Originals()
    if let subject { try ledger.bind(subject: subject) }
    // Do not flatten accepted receipts into a new ledger: that would silently lose publication
    // provenance. This route is used only before admission, when the catalog is genuinely empty.
    guard records.isEmpty else { throw BackendArrivalB7Failure.unavailable("browser.streamedOriginalsRequired") }
    return try ledger.value()
  }
  func write(to writer: BackendBrowserMetadataFile.Writer, prefix: String) throws {
    if let subject { try writer.append(prefix + ".subject", Data(subject.utf8)) }
    for id in records.keys.sorted() {
      guard let ledger = records[id] else { throw BackendArrivalB7Failure.damagedOwner }
      try writer.append(prefix + ".record", JSONEncoder().encode(ledger))
    }
  }
  mutating func read(type: String, data: Data, prefix: String) throws -> Bool {
    if type == prefix + ".subject" {
      guard self.subject == nil, let subject = String(data: data, encoding: .utf8), !subject.isEmpty else {
        throw BackendArrivalB7Failure.damagedOwner
      }
      try bind(subject: subject)
      return true
    }
    if type == prefix + ".record" {
      // One logical record may itself have many original revisions. No list or byte cap is
      // applied; frame length is checked against the actual regular file before allocating.
      let value = try NativeRPCValue.parseJSON(data, maximumBytes: data.count)
      let ledger = try BackendArrivalB7Originals(value: value)
      guard let id = ledger.all.first?.recordId, ledger.all.allSatisfy({ $0.recordId == id }),
        records[id] == nil, value["boundSubject"].string == subject else { throw BackendArrivalB7Failure.damagedOwner }
      records[id] = ledger
      return true
    }
    return false
  }
  func partitions(allowed: Set<String>? = nil) throws -> [[ArrivalEntry]] {
    var rows: [(String, String, [ArrivalEntry])] = []
    for (id, ledger) in records {
      if let allowed, !allowed.contains(id) { continue }
      let entries = ledger.all
      guard let first = entries.first else { throw BackendArrivalB7Failure.damagedOwner }
      let profile: String
      if first.kind == BackendArrivalBrowser.kind { profile = try BackendArrivalBrowser.record(first).profileId }
      else {
        let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self,
          BackendArrivalBrowserPasswords.record(first), source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword)
        profile = value.profileId
      }
      rows.append((profile, id, entries))
    }
    return rows.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { $0.2 }
  }
}

/// Pull-based: no producer task, unbounded continuation buffer or observer outliving attachment
/// stop. COW ledger snapshots preserve the whole cut even if a later ordinary write replaces it.
actor BackendBrowserOriginalCursor {
  private let partitions: [[ArrivalEntry]]
  private let lifetime: CloudArrivalWriteLifetime
  private let authority: BackendArrivalW5Browser.Authority?
  private var partition = 0
  private var offset = 0
  init(_ partitions: [[ArrivalEntry]], lifetime: CloudArrivalWriteLifetime,
    authority: BackendArrivalW5Browser.Authority?) {
    self.partitions = partitions; self.lifetime = lifetime; self.authority = authority
  }
  func next() async throws -> ArrivalEntry? {
    try Task.checkCancellation()
    try lifetime.check()
    if let authority { try await authority.check() }
    while partition < partitions.count {
      if offset < partitions[partition].count {
        let entry = partitions[partition][offset]
        offset += 1
        try lifetime.check()
        return entry
      }
      partition += 1; offset = 0
    }
    return nil
  }
}

/// An atomic, independently reopened sequence in the owner's existing file. A footer commits
/// the exact frame chain, including explicit zero-row stores. Password frames use the injected
/// account cipher; generation/index/previous hash are INSIDE that ciphertext, so rearranging,
/// truncating or splicing otherwise valid encrypted rows never yields a complete inventory.
/// This is a storage codec, not another owner, revision database, key store or transfer pump.
enum BackendBrowserMetadataFile {
  static let magic = Data("TDBROWSER3\n".utf8)
  private struct Frame: Codable {
    let generation: String
    let index: Int64
    let previous: String
    let type: String
    let payload: Data
  }
  final class Writer {
    private let handle: FileHandle
    private let cipher: BackendBrowserPasswordsCipher?
    private let existing: Bool
    private let generation = UUID().uuidString.lowercased()
    private var index: Int64 = 0
    private var previous = ""
    fileprivate init(handle: FileHandle, cipher: BackendBrowserPasswordsCipher?, existing: Bool) {
      self.handle = handle; self.cipher = cipher; self.existing = existing
    }
    func append(_ type: String, _ payload: Data) throws {
      guard type != "commit", index < Int64.max else { throw BackendArrivalB7Failure.damagedOwner }
      try frame(type, payload)
    }
    private func frame(_ type: String, _ payload: Data) throws {
      try Task.checkCancellation()
      guard index < Int64.max else { throw BackendArrivalB7Failure.damagedOwner }
      let clear = try JSONEncoder().encode(Frame(generation: generation, index: index, previous: previous, type: type, payload: payload))
      let encoded: Data
      if let cipher {
        guard let text = String(data: clear, encoding: .utf8) else { throw BackendArrivalB7Failure.damagedOwner }
        encoded = try cipher.encrypt(text, existing || index > 0)
      } else { encoded = clear }
      guard !encoded.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }
      var length = UInt64(encoded.count).bigEndian
      try withUnsafeBytes(of: &length) { try handle.write(contentsOf: Data($0)) }
      try handle.write(contentsOf: encoded)
      previous = CloudSyncBytes.hash(encoded)
      index += 1
    }
    fileprivate func finish() throws { try frame("commit", Data()) }
  }
  static func fingerprint(_ file: URL) throws -> String? {
    guard let handle = try open(file) else { return nil }
    defer { try? handle.close() }
    var digest = SHA256()
    while let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty { digest.update(data: data) }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
  static func isStream(_ file: URL) throws -> Bool {
    guard let handle = try open(file) else { return false }
    defer { try? handle.close() }
    do { return try exact(handle, count: magic.count) == magic }
    catch BackendArrivalB7Failure.damagedOwner { return false }
  }
  private static func open(_ file: URL) throws -> FileHandle? {
    let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw BackendArrivalB7Failure.unavailable("browser.ownerRead")
    }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      Darwin.close(fd); throw BackendArrivalB7Failure.damagedOwner
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }
  private static func exact(_ handle: FileHandle, count: Int) throws -> Data {
    var result = Data()
    while result.count < count {
      let chunk = try handle.read(upToCount: min(64 * 1024, count - result.count)) ?? Data()
      guard !chunk.isEmpty else { throw BackendArrivalB7Failure.damagedOwner }
      result.append(chunk)
    }
    return result
  }
  static func read(_ file: URL, cipher: BackendBrowserPasswordsCipher? = nil,
    consume: (String, Data) throws -> Void) throws {
    guard let handle = try open(file) else { throw BackendArrivalB7Failure.unavailable("browser.ownerMissing") }
    defer { try? handle.close() }
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= magic.count,
      try exact(handle, count: magic.count) == magic else { throw BackendArrivalB7Failure.damagedOwner }
    var remaining = info.st_size - Int64(magic.count)
    var generation: String?
    var index: Int64 = 0
    var previous = ""
    var committed = false
    while remaining > 0 {
      guard !committed, remaining >= 8 else { throw BackendArrivalB7Failure.damagedOwner }
      let header = try exact(handle, count: 8)
      let length = header.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
      remaining -= 8
      guard length > 0, length <= UInt64(remaining), length <= UInt64(Int.max) else { throw BackendArrivalB7Failure.damagedOwner }
      let encoded = try exact(handle, count: Int(length))
      remaining -= Int64(length)
      let clear: Data
      if let cipher { clear = Data(try cipher.decrypt(encoded).utf8) }
      else { clear = encoded }
      let row = try JSONDecoder().decode(Frame.self, from: clear)
      guard UUID(uuidString: row.generation) != nil, row.index == index, row.previous == previous,
        generation == nil || generation == row.generation else { throw BackendArrivalB7Failure.damagedOwner }
      generation = row.generation
      if row.type == "commit" {
        guard row.payload.isEmpty, remaining == 0 else { throw BackendArrivalB7Failure.damagedOwner }
        committed = true
      } else { try consume(row.type, row.payload) }
      previous = CloudSyncBytes.hash(encoded)
      guard index < Int64.max else { throw BackendArrivalB7Failure.damagedOwner }
      index += 1
    }
    guard committed, try handle.read(upToCount: 1)?.isEmpty != false else { throw BackendArrivalB7Failure.damagedOwner }
  }
  static func write(_ file: URL, cipher: BackendBrowserPasswordsCipher? = nil, expected: String?? = nil,
    finalCheck: () throws -> Void, body: (Writer) throws -> Void) throws {
    let parent = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let directory = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw BackendArrivalB7Failure.unavailable("browser.ownerRoot") }
    defer { Darwin.close(directory) }
    let name = ".browser-" + UUID().uuidString.lowercased() + ".tmp"
    let temporary = parent.appendingPathComponent(name)
    let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
    guard fd >= 0 else { throw BackendArrivalB7Failure.unavailable("browser.ownerWrite") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close(); unlinkat(directory, name, 0) }
    try handle.write(contentsOf: magic)
    let writer = Writer(handle: handle, cipher: cipher, existing: FileManager.default.fileExists(atPath: file.path))
    try body(writer)
    try writer.finish()
    guard fsync(fd) == 0 else { throw BackendArrivalB7Failure.unavailable("browser.ownerSync") }
    // Independently reopen and decrypt the staged bytes BEFORE replacing the previous cut.
    try read(temporary, cipher: cipher) { _, _ in }
    try Task.checkCancellation()
    try finalCheck()
    if let expected, try fingerprint(file) != expected { throw BackendArrivalB7Failure.staleRevision }
    try Task.checkCancellation()
    guard renameat(directory, name, directory, file.lastPathComponent) == 0, fsync(directory) == 0 else {
      throw BackendArrivalB7Failure.unavailable("browser.ownerCommit")
    }
    try read(file, cipher: cipher) { _, _ in }
  }
}

/// The native assembly supplies its already retained authority and synchronous mark/choice/CAS
/// guard. The browser actor supplies the actual edit exclusion; this value supplies no lock,
/// account graph, grant registry or alternative keeper. A tool carries its original serving scope.
public struct BackendBrowserArrivalBinding: Sendable {
  public let subject: String
  public let deviceID: String
  public let keyEpoch: Int
  public let lifetime: CloudArrivalWriteLifetime
  public let authority: BackendArrivalW5Browser.Authority
  private let finalCheck: @Sendable ([ArrivalEntry]) throws -> Void
  public init(subject: String, deviceID: String, keyEpoch: Int,
    lifetime: CloudArrivalWriteLifetime, authority: BackendArrivalW5Browser.Authority,
    finalCheck: @escaping @Sendable ([ArrivalEntry]) throws -> Void) throws {
    guard !subject.isEmpty, keyEpoch > 0, authority.lifetime === lifetime else { throw CancellationError() }
    try CloudArrivalWire.uuid(deviceID)
    self.subject = subject; self.deviceID = deviceID; self.keyEpoch = keyEpoch
    self.lifetime = lifetime; self.authority = authority; self.finalCheck = finalCheck
  }
  public func check(entries: [ArrivalEntry]) throws { try withMutation(entries: entries) {} }
  /// Internal writer call sites below visibly hold withMutation through rename/fsync/readback.
  /// This check carries no inherited bypass marker and cannot authorize a later async writer.
  func validateInsideMutation(entries: [ArrivalEntry]) throws { try finalCheck(entries) }
  public func withMutation<T>(entries: [ArrivalEntry], operation: () throws -> T) throws -> T {
    try authority.withMutation {
      if let scope = BackendBrowserArrivalCaller.scope {
        guard scope.subject == subject else { throw CancellationError() }
        return try scope.withCurrentGrant { try finalCheck(entries); return try operation() }
      }
      try finalCheck(entries)
      return try operation()
    }
  }
}

public enum BackendBrowserArrivalCaller {
  @TaskLocal public static var scope: BackendArrivalB10Scope?
}

extension BackendBrowserProfiles {
  /// Only this real sub-owner's partition; native assembly unions the other registered browser
  /// sources. It must not label this profile/cookie/history fact as all browser-kind coverage.
  public func arrivalOriginalEvidence(lifetime: CloudArrivalWriteLifetime) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
    try await BackendBrowserOriginalEvidence.read(sourceID: "browser-profile-history-cookies", kind: BackendArrivalBrowser.kind) {
      try await self.arrivalOriginalEntries(lifetime: lifetime)
    }
  }
}

enum BackendBrowserOriginalEvidence {
  static func read(sourceID: String, kind: String,
    stream: @Sendable () async throws -> AsyncThrowingStream<ArrivalEntry, Error>) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
    let coverage: BackendArrivalDelegatedEvidence.Coverage
    do {
      var entries: [ArrivalEntry] = []
      for try await entry in try await stream() { entries.append(entry) }
      // Reuse the existing canonical whole-set proof. A different ad hoc digest would not be
      // comparable with catalog evidence even if it happened to hash the same owner rows.
      let proof = try ArrivalWholeSetProof.records(entries)
      coverage = .complete(items: proof.count, bytes: proof.bytes, root: proof.root)
    } catch is CancellationError { throw CancellationError() }
    catch { coverage = .failed(code: "browser-original-owner-unavailable") }
    let facts = [BackendArrivalDelegatedEvidence.Fact(sourceId: sourceID, kind: kind, projectId: nil, coverage: coverage)]
    try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: [sourceID])
    return facts
  }
}

/// Incremental legacy JSON migration. Only one row/value is materialized by the parser at a
/// time; the owner keeps its normal model, rather than a second envelope-sized JSON tree.
/// The old Safe Storage cipher necessarily supplies one decrypted String; the JSON decoder
/// still handles its metadata record by record and all subsequent writes use framed storage.
final class BackendBrowserLegacyJSON {
  private let read: (Int) throws -> Data
  private var buffer = Data()
  private var offset = 0
  private var ended = false
  private var handle: FileHandle?
  init(file: URL) throws {
    let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw BackendArrivalB7Failure.unavailable("browser.legacyOwnerRead") }
    var metadata = stat()
    guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
      Darwin.close(fd); throw BackendArrivalB7Failure.damagedOwner
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    self.handle = handle
    read = { try handle.read(upToCount: $0) ?? Data() }
  }
  init(data: Data) {
    // A local cursor captured by this synchronous, non-Sendable parser never crosses an actor.
    var position = 0
    read = { maximum in
      let end = min(data.count, position + maximum)
      defer { position = end }
      return data.subdata(in: position..<end)
    }
  }
  deinit { try? handle?.close() }
  private func peek() throws -> UInt8? {
    if offset == buffer.count, !ended {
      buffer = try read(64 * 1024); offset = 0; ended = buffer.isEmpty
    }
    return offset < buffer.count ? buffer[offset] : nil
  }
  private func next() throws -> UInt8? {
    guard let value = try peek() else { return nil }
    offset += 1
    return value
  }
  private func space() throws {
    while let byte = try peek(), [UInt8(9), 10, 13, 32].contains(byte) { offset += 1 }
  }
  private func expect(_ byte: UInt8) throws {
    try space()
    guard try next() == byte else { throw BackendArrivalB7Failure.damagedOwner }
  }
  func consumeNull() throws -> Bool {
    try space()
    guard try peek() == 110 else { return false }
    guard try native() == .null else { throw BackendArrivalB7Failure.damagedOwner }
    return true
  }
  func finish() throws { try space(); guard try peek() == nil else { throw BackendArrivalB7Failure.damagedOwner } }
  func object(_ field: (String, BackendBrowserLegacyJSON) throws -> Void) throws {
    try expect(123)
    var seen = Set<String>()
    try space()
    if try peek() == 125 { offset += 1; return }
    while true {
      let name = try JSONDecoder().decode(String.self, from: value())
      guard seen.insert(name).inserted else { throw BackendArrivalB7Failure.damagedOwner }
      try expect(58)
      try field(name, self)
      try space()
      guard let end = try next() else { throw BackendArrivalB7Failure.damagedOwner }
      if end == 125 { return }
      guard end == 44 else { throw BackendArrivalB7Failure.damagedOwner }
    }
  }
  func array(_ element: (BackendBrowserLegacyJSON) throws -> Void) throws {
    try expect(91)
    try space()
    if try peek() == 93 { offset += 1; return }
    while true {
      try element(self)
      try space()
      guard let end = try next() else { throw BackendArrivalB7Failure.damagedOwner }
      if end == 93 { return }
      guard end == 44 else { throw BackendArrivalB7Failure.damagedOwner }
    }
  }
  func value() throws -> Data {
    try space()
    guard let first = try next() else { throw BackendArrivalB7Failure.damagedOwner }
    var data = Data([first])
    if first == 123 || first == 91 || first == 34 {
      var stack: [UInt8] = first == 123 ? [125] : first == 91 ? [93] : []
      var string = first == 34
      var escaped = false
      while true {
        guard let byte = try next() else { throw BackendArrivalB7Failure.damagedOwner }
        data.append(byte)
        if string {
          if escaped { escaped = false }
          else if byte == 92 { escaped = true }
          else if byte == 34 {
            string = false
            if stack.isEmpty { return data }
          }
        } else if byte == 34 { string = true }
        else if byte == 123 { stack.append(125) }
        else if byte == 91 { stack.append(93) }
        else if byte == 125 || byte == 93 {
          guard stack.popLast() == byte else { throw BackendArrivalB7Failure.damagedOwner }
          if stack.isEmpty { return data }
        }
      }
    }
    while let byte = try peek(), ![UInt8(9), 10, 13, 32, 44, 93, 125].contains(byte) { data.append(byte); offset += 1 }
    return data
  }
  func native() throws -> NativeRPCValue {
    let data = try value()
    return try NativeRPCValue.parseJSON(data, maximumBytes: data.count)
  }
  /// Legacy cipher input is the one unavoidable monolithic allocation at the old cipher API.
  /// Reads themselves have no arbitrary file cap and never truncate to make a valid empty file.
  static func cipherInput(_ file: URL) throws -> Data? {
    let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw BackendArrivalB7Failure.unavailable("browser.legacyCipherRead")
    }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var metadata = stat()
    guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else { throw BackendArrivalB7Failure.damagedOwner }
    var data = Data()
    while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty { data.append(bytes) }
    return data
  }
}

extension BackendBrowserOriginalCatalog {
  init(legacy reader: BackendBrowserLegacyJSON) throws {
    self.init()
    var entries: [String: [NativeRPCValue]] = [:]
    var accepted: [String: [NativeRPCValue]] = [:]
    var publications: [NativeRPCValue] = []
    var current: [String: NativeRPCValue] = [:]
    var bound: NativeRPCValue = .missing
    var foundEntries = false
    try reader.object { key, reader in
      switch key {
      case "entries":
        foundEntries = true
        try reader.array { reader in
          let entry = try reader.native()
          guard let id = entry["recordId"].string else { throw BackendArrivalB7Failure.damagedOwner }
          entries[id, default: []].append(entry)
        }
      case "accepted":
        if try !reader.consumeNull() {
          try reader.array { reader in
            let row = try reader.native()
            guard let id = row["entry"]["recordId"].string else { throw BackendArrivalB7Failure.damagedOwner }
            accepted[id, default: []].append(row)
          }
        }
      case "publications":
        if try !reader.consumeNull() { try reader.array { publications.append(try $0.native()) } }
      case "current":
        if try !reader.consumeNull() { try reader.object { current[$0] = try $1.native() } }
      case "boundSubject": bound = try reader.native()
      default: throw BackendArrivalB7Failure.damagedOwner
      }
    }
    guard foundEntries, bound.isNullish || bound.string?.isEmpty == false,
      Set(accepted.keys).isSubset(of: Set(entries.keys)), Set(current.keys).isSubset(of: Set(entries.keys)) else { throw BackendArrivalB7Failure.damagedOwner }
    subject = bound.string
    for (id, values) in entries {
      var receipts: [NativeRPCValue] = []
      var headers: [NativeRPCValue] = []
      var indexes: [Int: Int] = [:]
      for receipt in accepted[id] ?? [] {
        guard let raw = receipt["publication"].number, raw >= 0, raw < Double(Int.max), raw.rounded() == raw,
          publications.indices.contains(Int(raw)) else { throw BackendArrivalB7Failure.damagedOwner }
        let old = Int(raw)
        let next: Int
        if let known = indexes[old] { next = known }
        else { next = headers.count; indexes[old] = next; headers.append(publications[old]) }
        receipts.append(receipt.setting("publication", .number(Double(next))))
      }
      var partition: NativeRPCValue = .object([.init("entries", .array(values)), .init("publications", .array(headers)), .init("accepted", .array(receipts))])
      if !bound.isNullish { partition = partition.setting("boundSubject", bound) }
      if let head = current[id] { partition = partition.setting("current", .object([.init(id, head)])) }
      records[id] = try BackendArrivalB7Originals(value: partition)
    }
  }
}
