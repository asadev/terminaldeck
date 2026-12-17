import AppKit
import Observation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The built-in browser's bookmarks (owner, 18 Nov 2026), per browser profile, in one file beside the browser's
/// history (`browser-bookmarks.json`; `BrowserBookmarks` in Core holds the rules). The smallest store that makes the
/// star and the bar work on this Mac. Its tools share this store. Cloud sync and other-platform screens remain open seams.
@MainActor
@Observable
final class NativeBrowserBookmarksStore {
    private static var instance: NativeBrowserBookmarksStore?
    static var shared: NativeBrowserBookmarksStore {
        if let instance { return instance }
        let made = NativeBrowserBookmarksStore(); instance = made; return made
    }

    private(set) var all: [BrowserBookmark]
    /// "Always show the bookmarks bar": off, the bar shows on the New Tab page only.
    var alwaysShowBar: Bool {
        didSet { defaults?.set(alwaysShowBar, forKey: BrowserBookmarks.alwaysShowKey) }
    }
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var loadFailure: (any Error)?
    @ObservationIgnored private var writeFailure: (any Error)?
    @ObservationIgnored private var originals = BackendArrivalB7Originals()
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private var arrivalIdentity: (device: String, epoch: Int)?
    @ObservationIgnored private weak var profileGate: NativeArrivalBrowserProfileGate?
    @ObservationIgnored private var reportMutation: (@MainActor (any Error) -> Void)?
    @ObservationIgnored private var persistedDigest: String?
    @ObservationIgnored private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]

    private convenience init() {
        self.init(file: AppModel.shared.engine.configuration.dataRoot.appendingPathComponent("browser-bookmarks.json"),
            defaults: .standard)
    }

    /// Scratch file injection never replaces the shared production instance.
    init(file: URL, defaults: UserDefaults? = nil) {
        self.file = file
        self.defaults = defaults
        all = []
        alwaysShowBar = defaults?.bool(forKey: BrowserBookmarks.alwaysShowKey) ?? false
        do {
            if let data = try NativeArrivalB7OwnerFile.read(file) {
                let raw = try NativeRPCValue.parseJSON(data, maximumBytes: 64 * 1024 * 1024)
                let rows = try raw["entries"].requireArray("bookmark entries")
                let decoded = BrowserBookmarks.decode(data)
                guard decoded.count == rows.count else { throw BackendArrivalB7Failure.damagedOwner }
                for row in rows {
                    guard let profile = row["profileID"].string, BackendBrowserProfiles.validID(profile),
                        row["title"].string != nil, let at = row["addedAt"].number, at.isFinite, at >= 0,
                        row["icon"].isNullish || row["icon"].string.flatMap({ Data(base64Encoded: $0) }) != nil else {
                        throw BackendArrivalB7Failure.damagedOwner
                    }
                }
                originals = try BackendArrivalB7Originals(value: raw["arrivalOriginals"])
                for entry in originals.all {
                    guard try BackendArrivalBrowser.record(entry).recordType == .bookmark else {
                        throw BackendArrivalB7Failure.damagedOwner
                    }
                }
                all = decoded
                persistedDigest = CloudSyncBytes.hash(data)
            }
        } catch { loadFailure = error }
    }

    /// Damaged or unreadable bytes are unavailable, distinct from a missing file's explicit zero.
    func arrivalB7Snapshot() throws -> [BrowserBookmark] {
        if let loadFailure { throw loadFailure }
        if let writeFailure { throw writeFailure }
        return all
    }
    func cloudMerge(_ row: BrowserBookmark, replace: Bool, expectingHash: String? = nil) throws -> CloudApplyStatus {
        _ = try arrivalB7Snapshot()
        guard BackendBrowserProfiles.validID(row.profileID), BrowserHistory.visitable(row.url) == row.url,
            BrowserBookmarks.cleanTitle(row.title) == row.title, row.addedAt.isFinite, row.addedAt >= 0 else {
            throw CloudFailure.invalidRequest
        }
        if let old = all.first(where: { $0.profileID == row.profileID && $0.url == row.url }) {
            if old == row { return .alreadyPresent }
            guard replace, CloudSyncBytes.hash(BrowserBookmarks.encode([old])) == expectingHash else { return .keptBoth }
        }
        let before = all
        do {
            try withWriter(profile: row.profileID) {
                all.removeAll { $0.profileID == row.profileID && $0.url == row.url }; all.append(row)
            }
            try flush()
        } catch { all = before; throw error }
        for listener in listeners.values { listener.yield(()) }
        return .applied
    }
    func cloudVerify(_ row: BrowserBookmark) throws -> Bool {
        guard let bytes = try NativeArrivalB7OwnerFile.read(file) else { return false }
        return BrowserBookmarks.decode(bytes).contains(row)
    }
    func arrivalB7Originals() throws -> [ArrivalEntry] { _ = try arrivalB7Snapshot(); return originals.all }
    func arrivalB7Remember(_ entry: ArrivalEntry) throws {
        let record = try BackendArrivalBrowser.record(entry)
        guard record.recordType == .bookmark else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        _ = try arrivalB7Snapshot()
        let prior = originals
        try originals.remember(entry)
        do { try flush(expected: entry) }
        catch { originals = prior; throw error }
    }
    func arrivalB7Capture(deviceID: String, keyEpoch: Int, subject: String? = nil) throws -> [ArrivalEntry] {
        let snapshot = try arrivalB7Snapshot()
        try CloudArrivalWire.uuid(deviceID)
        let prior = originals, priorIdentity = arrivalIdentity
        do {
            if let subject { try originals.bind(subject: subject) }
            arrivalIdentity = (deviceID, keyEpoch)
            for row in snapshot {
                let fields: NativeRPCValue = .object([.init("url", .string(row.url)), .init("title", .string(row.title)),
                    .init("icon", row.icon.map { .string($0.base64EncodedString()) } ?? .null),
                    .init("addedAt", .number(row.addedAt))])
                _ = try originals.admit(.init(profileId: row.profileID, recordType: .bookmark,
                    identity: row.url, fields: CloudValue(fields)), deviceID: deviceID, keyEpoch: keyEpoch,
                    modifiedAt: try BackendArrivalB7Originals.sourceStamp(row.addedAt))
            }
            try flush()
        } catch { originals = prior; arrivalIdentity = priorIdentity; throw error }
        return originals.all
    }
    func arrivalB7Accept(_ index: ArrivalVerifiedIndex, subject: String) throws {
        _ = try arrivalB7Snapshot()
        let before = originals
        do {
            if try originals.accept(index, subject: subject) {
                try flush()
            }
        } catch { originals = before; throw error }
    }
    func arrivalB7Merge(_ entry: ArrivalEntry) throws -> ArrivalPlacementReceipt {
        let record = try BackendArrivalBrowser.record(entry)
        guard record.recordType == .bookmark, record.fields.raw["url"].string == record.identity,
            BrowserHistory.visitable(record.identity) == record.identity, entry.removed == nil else {
            throw ArrivalBrowserHistoryFailure.invalidRecord
        }
        _ = try arrivalB7Snapshot()
        // Validate the entire incoming value even if it loses. A malformed losing original
        // must not enter durable custody and become a successful placement receipt.
        let fields = record.fields.raw
        let title = try fields["title"].requireString("bookmark title")
        guard BrowserBookmarks.cleanTitle(title) == title,
              let at = fields["addedAt"].number else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        _ = try BackendArrivalB7Originals.sourceStamp(at)
        var icon: Data?
        if !fields["icon"].isNullish {
            guard let text = fields["icon"].string, let decoded = Data(base64Encoded: text) else {
                throw ArrivalBrowserHistoryFailure.invalidRecord
            }
            icon = decoded
        }
        let prior = originals, priorRows = all
        do {
            // A current local row is admitted durably before resolution, using the activated
            // owner's device/epoch and its source stamp. No old history is reconstructed.
            try admitCurrentRows()
            let known = originals.all.filter { $0.recordId == entry.recordId }
            if known.isEmpty, all.contains(where: { $0.profileID == record.profileId && $0.url == record.identity }) {
                throw BackendArrivalB7Failure.unavailable("bookmark.originalLocalRevisionBeforeReplacement")
            }
            let winner = try CloudArrivalCompatibility.resolve(known + [entry]).current
            try originals.remember(entry)
            try originals.adoptCurrent(winner)
            if winner == entry {
                all.removeAll { $0.profileID == record.profileId && $0.url == record.identity }
                all.append(.init(profileID: record.profileId, url: record.identity, title: title, icon: icon, addedAt: at))
            }
            try flush(expected: entry)
        } catch { originals = prior; all = priorRows; throw error }
        guard try arrivalB7Verify(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        for listener in listeners.values { listener.yield(()) }
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    func arrivalB7Verify(_ entry: ArrivalEntry) throws -> Bool {
        let record = try BackendArrivalBrowser.record(entry)
        guard record.recordType == .bookmark, let bytes = try NativeArrivalB7OwnerFile.read(file) else { return false }
        let raw = try NativeRPCValue.parseJSON(bytes, maximumBytes: 64 * 1024 * 1024)
        let saved = try BackendArrivalB7Originals(value: raw["arrivalOriginals"])
        guard saved.all.contains(entry) else { return false }
        let winner = try CloudArrivalCompatibility.resolve(saved.all.filter { $0.recordId == entry.recordId }).current
        if winner != entry { return true }
        guard let actual = BrowserBookmarks.decode(bytes).first(where: { $0.profileID == record.profileId && $0.url == record.identity }) else { return false }
        let fields: NativeRPCValue = .object([.init("url", .string(actual.url)), .init("title", .string(actual.title)),
            .init("icon", actual.icon.map { .string($0.base64EncodedString()) } ?? .null), .init("addedAt", .number(actual.addedAt))])
        return CloudValue(fields) == record.fields
    }
    func arrivalB7Changes() -> AsyncStream<Void> {
        let id = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.listeners[id] = nil } }
        return pair.stream
    }
    func flush() throws { try flush(expected: nil) }
    private func flush(expected: ArrivalEntry?) throws {
        if let loadFailure { throw loadFailure }
        writeTask?.cancel(); writeTask = nil
        let priorOriginals = originals
        do {
            try withWriter(profile: expected.map { try BackendArrivalBrowser.record($0).profileId }, expected: expected) {
                try requirePersistedCut()
                try admitCurrentRows()
                let value = try NativeRPCValue.parseJSON(BrowserBookmarks.encode(all))
                    .setting("arrivalOriginals", originals.value())
                let bytes = try value.encodedJSON()
                try NativeArrivalB7OwnerFile.write(bytes, to: file)
                persistedDigest = CloudSyncBytes.hash(bytes)
            }
            writeFailure = nil
        } catch { originals = priorOriginals; throw error }
    }
    private func admitCurrentRows() throws {
        if let identity = arrivalIdentity {
            for row in all {
                let fields: NativeRPCValue = .object([.init("url", .string(row.url)), .init("title", .string(row.title)),
                    .init("icon", row.icon.map { .string($0.base64EncodedString()) } ?? .null), .init("addedAt", .number(row.addedAt))])
                _ = try originals.admit(.init(profileId: row.profileID, recordType: .bookmark, identity: row.url,
                    fields: CloudValue(fields)), deviceID: identity.device, keyEpoch: identity.epoch,
                    modifiedAt: try BackendArrivalB7Originals.sourceStamp(row.addedAt))
            }
        }
    }
    private func requirePersistedCut() throws {
        let current = try NativeArrivalB7OwnerFile.read(file).map(CloudSyncBytes.hash)
        guard current == persistedDigest else { throw BackendArrivalB7Failure.staleRevision }
    }
    private func withWriter<T>(profile: String?, expected: ArrivalEntry? = nil,
        operation: () throws -> T) throws -> T {
        if let profileGate {
            let ids: [String]
            if let profile { ids = [profile] }
            else { ids = try Array(Set(all.map(\.profileID) + originals.all.map {
                try BackendArrivalBrowser.record($0).profileId
            })) }
            return try profileGate.withMutations(profileIDs: ids, expected: expected, operation: operation)
        }
        return try BackendArrivalW5Browser.withCurrentOwnerMutation(operation)
    }
    func arrivalB7UseProfileGate(_ gate: NativeArrivalBrowserProfileGate,
        report: @escaping @MainActor (any Error) -> Void = { _ in }) throws {
        guard profileGate == nil || profileGate === gate else { throw ArrivalReceiveFailure.ownerBusy }
        profileGate = gate; reportMutation = report
    }
    func arrivalB7RemoveProfileGate(_ gate: NativeArrivalBrowserProfileGate) {
        guard profileGate === gate else { return }
        profileGate = nil; reportMutation = nil
    }
    /// Commits the preimage and changed rows in one durable owner envelope. A queued debounce
    /// cannot erase the last local original before Arrival has had a chance to admit it.
    private func edit(profile: String, rows: [BrowserBookmark]) throws {
        // Keep the shipped local-only debounce until Arrival actually admits this owner.
        // Activated originals require immediate durable custody before another writer can win.
        if arrivalIdentity == nil, profileGate?.isBound != true {
            try withWriter(profile: profile) { all = rows }
            scheduleWrite()
            return
        }
        let before = all, saved = originals
        do {
            try withWriter(profile: profile) {
                try requirePersistedCut()
                try admitCurrentRows()
                all = rows
            }
            try flush()
            for listener in listeners.values { listener.yield(()) }
        } catch { all = before; originals = saved; reportMutation?(error); throw error }
    }
    func arrivalB7RequireFile(_ expected: URL) throws {
        guard file.standardizedFileURL == expected.standardizedFileURL else {
            throw BackendArrivalB7Failure.unavailable("bookmark.actualSharedOwnerRoot")
        }
    }

    func list(profile: String) -> [BrowserBookmark] {
        BrowserBookmarks.list(all, profileID: BrowserBookmarks.profileKey(profile))
    }

    func contains(profile: String, url: URL?) -> Bool {
        guard let url else { return false }
        return BrowserBookmarks.contains(all, profileID: BrowserBookmarks.profileKey(profile), url: url.absoluteString)
    }

    /// The star. true: added, false: removed, nil: not a web page (nothing changed).
    @discardableResult
    func toggle(profile: String, url: URL?, title: String, favicon: NSImage?) -> Bool? {
        guard let url else { return nil }
        let step = BrowserBookmarks.toggle(all, profileID: BrowserBookmarks.profileKey(profile), url: url.absoluteString,
                                           title: title, icon: Self.png(favicon), at: Date().timeIntervalSince1970 * 1000)
        guard step.added != nil else { return nil }
        do { try edit(profile: BrowserBookmarks.profileKey(profile), rows: step.list); return step.added }
        catch { return nil }
    }

    func remove(_ mark: BrowserBookmark) {
        do { try edit(profile: mark.profileID, rows: BrowserBookmarks.remove(all, profileID: mark.profileID, url: mark.url)) }
        catch { writeFailure = error }
    }

    func dropProfile(_ id: String) throws {
        let next = BrowserBookmarks.dropProfile(all, profileID: BrowserBookmarks.profileKey(id))
        guard next != all else { return }
        do { try edit(profile: BrowserBookmarks.profileKey(id), rows: next) }
        catch { writeFailure = error; throw error }
    }

    /// The site's icon as small PNG bytes (the bar shows it before any page is loaded).
    static func png(_ image: NSImage?) -> Data? {
        guard let image, let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func scheduleWrite() {
        for listener in listeners.values { listener.yield(()) }
        writeTask?.cancel()
        writeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)); try Task.checkCancellation() }
            catch { return }
            guard let self else { return }
            do { try self.flush() }
            catch { self.writeFailure = error; self.reportMutation?(error) }
        }
    }
}
