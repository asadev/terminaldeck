import Foundation
import Darwin
import TerminalDeckNativeCore

public struct BackendBrowserDownloadDestination: Sendable, Equatable {
    public var machineId: String
    public var machineName: String
    public var folder: String
    public init(machineId: String = "", machineName: String = "", folder: String = "") {
        self.machineId = machineId; self.machineName = machineName; self.folder = folder
    }
    public var wireValue: NativeRPCValue { .object([
        .init("machineId", .string(machineId)), .init("machineName", .string(machineName)), .init("folder", .string(folder))
    ]) }
    public static func read(_ value: NativeRPCValue) throws -> Self {
        _ = try value.requireObject("download destination")
        func text(_ key: String) throws -> String {
            value[key].isNullish ? "" : try value[key].requireString(key)
        }
        let result = try Self(machineId: text("machineId"), machineName: text("machineName"), folder: text("folder"))
        guard ![result.machineId, result.machineName, result.folder].contains(where: {
            $0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
        }) else { throw NativeRPCError.invalidArguments("A download destination cannot contain control characters.") }
        if result.machineId.isEmpty, !result.folder.isEmpty { _ = try BackendBrowserDownloadsStorage.validPath(result.folder) }
        return result
    }
}

/// Obtained from the app's live tab/session binding, never from tool arguments.
/// Stored binding metadata is still reauthorized against current live grants.
public struct BackendBrowserDownloadBinding: Sendable, Equatable {
    public let tabID: String
    public let profileID: String
    public let sessionID: String?
    public let machineID: String
    public let origin: URL?
    public init(tabID: String, profileID: String, sessionID: String? = nil, machineID: String = "", origin: URL? = nil) {
        self.tabID = tabID; self.profileID = profileID; self.sessionID = sessionID; self.machineID = machineID; self.origin = origin
    }
    public var wireValue: NativeRPCValue { .object([
        .init("tabID", .string(tabID)), .init("profileID", .string(profileID)),
        .init("sessionID", sessionID.map(NativeRPCValue.string) ?? .null),
        .init("machineID", .string(machineID)), .init("origin", origin.map { .string($0.absoluteString) } ?? .null)
    ]) }
    static func read(_ raw: NativeRPCValue) -> Self? {
        guard let tab = raw["tabID"].string, let profile = raw["profileID"].string, !tab.isEmpty, !profile.isEmpty else { return nil }
        return Self(tabID: tab, profileID: profile, sessionID: raw["sessionID"].string, machineID: raw["machineID"].string ?? "",
                    origin: raw["origin"].string.flatMap(URL.init(string:)))
    }
}

public struct BackendBrowserDownloadRow: Sendable, Equatable {
    public enum State: String, Sendable { case downloading, delivering, done, cancelled, failed }
    public var id: String
    public var name: String
    public var url: String
    public var bytes: Int64
    public var received: Int64
    public var state: State
    public var path: String
    public var onMachine: String
    public var onMachineName: String
    public var message: String
    public var startedAt: Double
    public var digest: String
    public var binding: BackendBrowserDownloadBinding?
    public var wireValue: NativeRPCValue { .object([
        .init("id", .string(id)), .init("name", .string(name)), .init("url", .string(url)),
        .init("bytes", .number(Double(bytes))), .init("received", .number(Double(received))),
        .init("state", .string(state.rawValue)), .init("path", .string(path)),
        .init("onMachine", .string(onMachine)), .init("onMachineName", .string(onMachineName)),
        .init("message", .string(message)), .init("startedAt", .number(startedAt)), .init("digest", .string(digest)),
        .init("binding", binding?.wireValue ?? .null)
    ]) }
    static func read(_ raw: NativeRPCValue, closedMessage: String) -> Self? {
        guard let id = raw["id"].string, !id.isEmpty else { return nil }
        let state = State(rawValue: raw["state"].string ?? "") ?? .failed
        let moving = state == .downloading || state == .delivering
        func count(_ key: String) -> Int64 {
            let value = max(0, raw[key].number ?? 0)
            return value >= Double(Int64.max) ? Int64.max : Int64(value)
        }
        return Self(id: id, name: raw["name"].string ?? "", url: raw["url"].string ?? "",
                    bytes: count("bytes"), received: count("received"), state: moving ? .failed : state,
                    path: raw["path"].string ?? "", onMachine: raw["onMachine"].string ?? "",
                    onMachineName: raw["onMachineName"].string ?? "", message: moving ? closedMessage : raw["message"].string ?? "",
                    startedAt: max(0, raw["startedAt"].number ?? 0), digest: raw["digest"].string ?? "", binding: BackendBrowserDownloadBinding.read(raw["binding"]))
    }
}

public struct BackendBrowserDownloadsView: Sendable {
    public let destination: BackendBrowserDownloadDestination
    public let defaultFolder: String
    public let items: [BackendBrowserDownloadRow]
    /// Optional extension to the old wire contract; a disk failure is visible.
    public let persistenceMessage: String
    public var wireValue: NativeRPCValue { .object([
        .init("destination", destination.wireValue), .init("defaultFolder", .string(defaultFolder)),
        .init("items", .array(items.map(\.wireValue))), .init("persistenceMessage", .string(persistenceMessage))
    ]) }
}

public struct BackendBrowserDownloadsAccess: Sendable {
    public enum Operation: String, Sendable { case restore, list, inspect, start, receive, cancel, clear, open, reveal, destination, folder, deliver }
    public let operation: Operation
    public let tier: BackendMCPTier
    public let row: BackendBrowserDownloadRow?
    public let binding: BackendBrowserDownloadBinding?
    public let destination: BackendBrowserDownloadDestination?
    public init(_ operation: Operation, tier: BackendMCPTier, row: BackendBrowserDownloadRow? = nil,
                binding: BackendBrowserDownloadBinding? = nil, destination: BackendBrowserDownloadDestination? = nil) {
        self.operation = operation; self.tier = tier; self.row = row; self.binding = binding ?? row?.binding; self.destination = destination
    }
}

public struct BackendBrowserDownloadOperationReply: Sendable {
    public let ok: Bool
    public let message: String
    public init(ok: Bool, message: String = "") { self.ok = ok; self.message = message }
    public var wireValue: NativeRPCValue { .object([.init("ok", .bool(ok)), .init("message", .string(message))]) }
}

public struct BackendBrowserDownloadDelivery: Sendable {
    public let downloadID: String
    public let source: URL
    public let destination: BackendBrowserDownloadDestination
    public let digest: String
    public let binding: BackendBrowserDownloadBinding?
    public let cancellation: BackendMCPCancellation
    /// Read the actual completed inode through its retained parent descriptor.
    /// The supplied transport must use this instead of reopening source.path.
    public let openSource: @Sendable () throws -> FileHandle
}

public enum BackendBrowserDownloadDeliveryOutcome: Sendable {
    /// The injected transport must confirm actual remote placement before this.
    case delivered(path: String)
    case failed(message: String)
}

public struct BackendBrowserDownloadsDependencies: Sendable {
    public typealias Authorization = @Sendable (NativeRPCContext, BackendBrowserDownloadsAccess) async throws -> Void
    public let authorize: Authorization
    public let open: @Sendable (URL) async throws -> BackendBrowserDownloadOperationReply
    public let reveal: @Sendable (URL) async throws -> BackendBrowserDownloadOperationReply
    public let chooseFolder: @Sendable (URL) async throws -> String
    public let deliver: (@Sendable (BackendBrowserDownloadDelivery) async throws -> BackendBrowserDownloadDeliveryOutcome)?
    public init(authorize: @escaping Authorization,
                open: @escaping @Sendable (URL) async throws -> BackendBrowserDownloadOperationReply,
                reveal: @escaping @Sendable (URL) async throws -> BackendBrowserDownloadOperationReply,
                chooseFolder: @escaping @Sendable (URL) async throws -> String,
                deliver: (@Sendable (BackendBrowserDownloadDelivery) async throws -> BackendBrowserDownloadDeliveryOutcome)? = nil) {
        self.authorize = authorize; self.open = open; self.reveal = reveal; self.chooseFolder = chooseFolder; self.deliver = deliver
    }
}

/// The Mac's authoritative downloads ledger. The WebKit adapter supplies real
/// transport events; this actor owns naming, state, integrity and destinations.
public actor BackendBrowserDownloads {
    public static let maximumRows = 100
    public static let eventChannel = "browser:downloads"
    public struct TransportTicket: Sendable {
        public let id: String
        public let stagingURL: URL
        public let plannedURL: URL
        fileprivate let nonce: UUID
    }
    private struct Active: Sendable {
        let nonce: UUID
        let context: NativeRPCContext
        let destination: BackendBrowserDownloadDestination
        let reservation: BackendBrowserDownloadsStorage.Reservation
        let cancel: @Sendable () async -> Void
    }
    private struct Subscriber: Sendable {
        let context: NativeRPCContext
        let continuation: AsyncThrowingStream<BackendBrowserDownloadsView, any Error>.Continuation
    }
    private let root: URL
    private let defaultFolder: URL
    private let applicationName: String
    private let dependencies: BackendBrowserDownloadsDependencies
    private var loaded = false
    private var loading = false
    private var rows: [BackendBrowserDownloadRow] = []
    private var arrivalOriginals = BackendArrivalB7Originals()
    private var arrivalCoverageComplete = true
    private var arrivalHashes: [String: String] = [:]
    private var arrivalMetadata: [BackendArrivalBrowserDownloadOriginals.Metadata] = []
    private var arrivalRetainedRows: [BackendBrowserDownloadRow] = []
    private var arrivalManifests: [BackendArrivalBrowserDownloadOriginals.Manifest] = []
    private var arrivalSubject: String?
    private var arrivalSourceID = UUID().uuidString.lowercased()
    private var arrivalRetiredProfiles: Set<String> = []
    /// Review P2-M3: a finished file is hashed once per change of the file itself (size, times,
    /// inode), not on every Cloud look. Memory only; a restart hashes each file once again.
    private var cloudDigests: [String: (identity: BackendBrowserDownloadsStorage.FileIdentity, digest: String)] = [:]
    /// Whole-file hash passes made for the Cloud (the tests' before/after measure).
    private(set) var cloudHashedFiles = 0
    private var arrivalBinding: BackendArrivalBrowserDownloadOriginals.OwnerBinding?
    private var arrivalContentPort: BackendArrivalBrowserDownloadOriginals.ContentPort?
    private let arrivalExclusion = BackendArrivalB1FileAuthority.Exclusion()
    private var arrivalWork: UUID?
    private var arrivalPins: [UUID: (authority: BackendArrivalW5Browser.Authority, task: Task<ArrivalPinnedRangeStage.Original, Error>)] = [:]
    private var arrivalReceiveTask: Task<ArrivalPlacementReceipt, Error>?
    private var arrivalDrained: [CheckedContinuation<Void, Never>] = []
    private var destination = BackendBrowserDownloadDestination()
    private var active: [String: Active] = [:]
    private var landed: [String: BackendBrowserDownloadsStorage.LandedFile] = [:]
    private var reserved: [String: Set<String>] = [:]
    private var deliveries: [String: (cancellation: BackendMCPCancellation, task: Task<Void, Never>)] = [:]
    private var subscribers: [UUID: Subscriber] = [:]
    private var persistenceMessage = ""
    private var progressPending = false

    /// Explicit roots and inert construction. This does not read app data,
    /// Downloads, credentials, live WKWebViews or global process state.
    public init(dataRoot: URL, defaultFolder: URL, applicationName: String, dependencies: BackendBrowserDownloadsDependencies) throws {
        guard dataRoot.isFileURL, defaultFolder.isFileURL, !applicationName.isEmpty else { throw NativeRPCError.invalidArguments("Downloads need explicit file roots and the app's name.") }
        root = try BackendBrowserDownloadsStorage.validPath(dataRoot.path)
        self.defaultFolder = try BackendBrowserDownloadsStorage.validPath(defaultFolder.path)
        self.applicationName = applicationName; self.dependencies = dependencies
    }

    public func restore(context: NativeRPCContext) async throws {
        try await authorize(context, .init(.restore, tier: .read))
        guard !loaded else { return }
        guard !loading else { throw NativeRPCError(code: "download-loading", message: "Download history is already loading.") }
        loading = true; defer { loading = false }
        do {
            if let snapshot = try BackendBrowserDownloadsStorage.readSnapshot(root: root,
                closedMessage: "\(applicationName) closed while this was moving.") {
                try applyArrivalSnapshot(snapshot)
            }
        } catch { arrivalCoverageComplete = false; persistenceMessage = "Download history could not be restored: \(error.localizedDescription)" }
        loaded = true
        await publish()
    }

    public func view(context: NativeRPCContext) async throws -> BackendBrowserDownloadsView {
        try requireLoaded()
        try await authorize(context, .init(.list, tier: .read, destination: destination))
        var visible: [BackendBrowserDownloadRow] = []
        for row in rows {
            do { try await authorize(context, .init(.inspect, tier: .read, row: row)); visible.append(row) }
            catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
        // Destination paths are themselves private state. List authorization
        // must cover them, and inspect additionally gates each row's binding.
        return .init(destination: destination, defaultFolder: defaultFolder.path, items: Array(visible.prefix(Self.maximumRows)) + visible.dropFirst(Self.maximumRows).filter { $0.state == .downloading || $0.state == .delivering }, persistenceMessage: persistenceMessage)
    }

    public func updates(context: NativeRPCContext) async throws -> AsyncThrowingStream<BackendBrowserDownloadsView, any Error> {
        let initial = try await view(context: context)
        let id = UUID()
        let pair = AsyncThrowingStream<BackendBrowserDownloadsView, any Error>.makeStream(bufferingPolicy: .bufferingNewest(8))
        subscribers[id] = .init(context: context, continuation: pair.continuation)
        pair.continuation.yield(initial)
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return pair.stream
    }
    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    public func row(_ id: String, context: NativeRPCContext) async throws -> BackendBrowserDownloadRow {
        try requireLoaded()
        guard let row = rows.first(where: { $0.id == id }) else { throw NativeRPCError(code: "download-missing", message: "That download is not in the list any more.") }
        try await authorize(context, .init(.inspect, tier: .read, row: row))
        return row
    }

    public func setDestination(_ next: BackendBrowserDownloadDestination, context: NativeRPCContext) async throws -> BackendBrowserDownloadsView {
        try requireLoaded()
        let next = try BackendBrowserDownloadDestination.read(next.wireValue)
        try await authorize(context, .init(.destination, tier: .alter, destination: next))
        try requireLoaded()
        if !next.machineId.isEmpty, dependencies.deliver == nil {
            throw NativeRPCError(code: "download-delivery-unavailable", message: "The native app has no supplied file delivery transport for another machine.")
        }
        if next.machineId.isEmpty {
            let dir = try BackendBrowserDownloadsStorage.directory(next.folder.isEmpty ? defaultFolder : URL(fileURLWithPath: next.folder), create: true)
            Darwin.close(dir)
        }
        destination = next; save(); await publish()
        return try await view(context: context)
    }

    public func chooseFolder(context: NativeRPCContext, attended: Bool) async throws -> String {
        try requireLoaded()
        guard attended else { throw NativeRPCError(code: "not-permitted-unattended", message: "The folder chooser needs a person at this Mac. Name the folder instead.") }
        try await authorize(context, .init(.folder, tier: .alter, destination: destination))
        let current = destination.machineId.isEmpty && !destination.folder.isEmpty ? URL(fileURLWithPath: destination.folder) : defaultFolder
        let chosen = try await dependencies.chooseFolder(current)
        try Task.checkCancellation()
        if !chosen.isEmpty { _ = try BackendBrowserDownloadsStorage.validPath(chosen) }
        return chosen
    }

    public func openDownloadsFolder(context: NativeRPCContext) async throws -> BackendBrowserDownloadOperationReply {
        try requireLoaded()
        try await authorize(context, .init(.open, tier: .act, destination: destination))
        let folder = destination.machineId.isEmpty && !destination.folder.isEmpty ? URL(fileURLWithPath: destination.folder) : defaultFolder
        let fd = try BackendBrowserDownloadsStorage.directory(folder, create: false); Darwin.close(fd)
        return try await dependencies.open(folder)
    }

    /// Only a trusted live-tab adapter may mint this transport capability. The
    /// nonce and staging URL never appear in tool/channel responses or events.
    public func begin(context: NativeRPCContext, binding: BackendBrowserDownloadBinding, suggested: String, source: URL?,
                      expected: Int64, cancel: @escaping @Sendable () async -> Void) async throws -> TransportTicket {
        try requireLoaded()
        guard !binding.tabID.isEmpty, !binding.profileID.isEmpty else { throw NativeRPCError.invalidArguments("A download needs its real tab and browser profile binding.") }
        let id = "dl-" + UUID().uuidString.lowercased()
        let bound = destination
        let folder = bound.machineId.isEmpty && !bound.folder.isEmpty ? URL(fileURLWithPath: bound.folder) : defaultFolder
        var row = BackendBrowserDownloadRow(id: id, name: BrowserDownloadNaming.name(suggested), url: source?.absoluteString ?? "",
                    bytes: max(0, expected), received: 0, state: .downloading, path: "", onMachine: "", onMachineName: "",
                    message: "", startedAt: Date().timeIntervalSince1970 * 1000, digest: "", binding: binding)
        try await authorize(context, .init(.start, tier: .act, row: row, destination: bound))
        try requireLoaded()
        do {
            let held = try BackendBrowserDownloadsStorage.Reservation(folder: folder, suggested: suggested, taken: reserved[folder.path] ?? [])
            reserved[folder.path, default: []].insert(held.finalName)
            let nonce = UUID()
            active[id] = Active(nonce: nonce, context: context, destination: bound, reservation: held, cancel: cancel)
            // A final path is not advertised before it contains a complete file.
            rows.insert(row, at: 0); trim(); save(); await publish()
            return TransportTicket(id: id, stagingURL: held.stageURL, plannedURL: folder.appendingPathComponent(held.finalName), nonce: nonce)
        } catch {
            row.state = .failed; row.message = "That folder could not be written to: \(error.localizedDescription)"
            rows.insert(row, at: 0); trim(); save(); await publish(); await cancel(); throw error
        }
    }

    /// WebKit reports download redirects before or after choosing a destination.
    /// A live-tab adapter supplies identity; the proposed URL is checked against
    /// exact-origin/profile and destination grants before WebKit follows it.
    public func authorizeRedirect(context: NativeRPCContext, binding: BackendBrowserDownloadBinding, url: URL) async throws {
        try requireLoaded()
        let proposed = BackendBrowserDownloadRow(id: "", name: "", url: url.absoluteString, bytes: 0, received: 0,
            state: .downloading, path: "", onMachine: "", onMachineName: "", message: "", startedAt: 0, digest: "", binding: binding)
        try await authorize(context, .init(.receive, tier: .act, row: proposed, destination: destination))
    }

    public func progress(_ ticket: TransportTicket, received: Int64, expected: Int64) async throws {
        let held = try await receive(ticket)
        guard active[ticket.id]?.nonce == held.nonce else { return }
        patch(ticket.id) { $0.received = max(0, received); $0.bytes = max(0, expected) }
        // A fast download ticks many times a second, and every published view
        // re-checks each row's grant. Subscribers get the newest numbers at most
        // four times a second; any other change publishes at once and carries them.
        guard !progressPending else { return }
        progressPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            await self?.publishProgress()
        }
    }
    private func publishProgress() async {
        guard progressPending else { return }
        await publish()
    }

    public func finish(_ ticket: TransportTicket) async throws {
        let held = try await receive(ticket)
        guard active[ticket.id]?.nonce == held.nonce else { return }
        do {
            let staged = try BackendBrowserDownloadsStorage.readableFile(ticket.stagingURL).receipt
            if var row = rows.first(where: { $0.id == ticket.id }) {
                row.path = ticket.plannedURL.path; row.name = ticket.plannedURL.lastPathComponent
                row.received = staged.size; row.state = held.destination.machineId.isEmpty ? .done : .delivering
                try rememberSavedFile(staged, row: row, route: .download,
                    fields: row.wireValue.setting("destination", held.destination.wireValue),
                    modifiedAt: BackendArrivalB7Originals.sourceStamp(row.startedAt), unknownHistory: false,
                    publishedURL: ticket.plannedURL)
                try persistArrivalSnapshot()
            }
            let receipt = try withOrdinaryArrivalMutation {
                try held.reservation.commit(taken: reserved[held.reservation.folder.path] ?? [])
            }
            release(held); active[ticket.id] = nil; landed[ticket.id] = receipt
            patch(ticket.id) {
                $0.path = receipt.url.path; $0.name = receipt.name; $0.received = receipt.size
                if $0.bytes == 0 { $0.bytes = receipt.size }
                $0.state = held.destination.machineId.isEmpty ? .done : .delivering
            }
            if let row = rows.first(where: { $0.id == ticket.id }) {
                try rememberSavedFile(receipt, row: row, route: .download, fields: row.wireValue.setting("destination", held.destination.wireValue),
                    modifiedAt: try BackendArrivalB7Originals.sourceStamp(row.startedAt), unknownHistory: false)
            }
            try persistArrivalSnapshot()
            if arrivalBinding != nil { try await pinArrivalManifest(id: ticket.id) }
            if held.destination.machineId.isEmpty { save(); await publish(); return }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.sealAndDeliver(ticket.id, receipt: receipt, held: held)
            }
            deliveries[ticket.id] = (BackendMCPCancellation(), task)
            save(); await publish()
        } catch {
            active[ticket.id] = nil; release(held)
            patch(ticket.id) { $0.state = .failed; $0.message = error.localizedDescription; if $0.path.isEmpty { $0.path = held.reservation.stageURL.path } }
            // A failed final placement retains the private payload for recovery.
            save(); await publish(); throw error
        }
    }

    public func fail(_ ticket: TransportTicket, message: String, cancelled: Bool = false) async {
        guard let held = active[ticket.id], held.nonce == ticket.nonce else { return }
        active[ticket.id] = nil; release(held); held.reservation.cleanup()
        patch(ticket.id) { $0.state = cancelled ? .cancelled : .failed; $0.message = cancelled ? "Stopped." : message; $0.path = "" }
        save(); await publish()
    }

    public func cancel(_ id: String, context: NativeRPCContext) async throws -> BackendBrowserDownloadsView {
        let row = try await row(id, context: context)
        try await authorize(context, .init(.cancel, tier: .act, row: row))
        if let held = active.removeValue(forKey: id) {
            // Wait for the real transport's cancellation before removing its
            // staging entry, so WebKit cannot leave a fresh file behind it.
            await held.cancel(); held.reservation.cleanup(); release(held)
            patch(id) { $0.state = .cancelled; $0.message = "Stopped." }
            save(); await publish()
        } else if let delivery = deliveries[id], row.state == .delivering {
            delivery.cancellation.cancel(); delivery.task.cancel()
            patch(id) { $0.state = .cancelled; $0.message = "Delivery stopped. The local file was kept." }
            save(); await publish()
        }
        return try await view(context: context)
    }

    public func clear(context: NativeRPCContext) async throws -> BackendBrowserDownloadsView {
        try requireLoaded()
        try await authorize(context, .init(.clear, tier: .alter))
        let visible = try await view(context: context)
        try requireLoaded()
        let ids = Set(visible.items.filter { $0.state != .downloading && $0.state != .delivering }.map(\.id))
        if arrivalBinding != nil { try await captureArrivalAttempts() }
        let archived = rows.filter { ids.contains($0.id) }
        arrivalRetainedRows.removeAll { ids.contains($0.id) }
        arrivalRetainedRows += archived
        rows.removeAll { ids.contains($0.id) }
        for id in ids { landed[id] = nil }
        save(); await publish()
        return try await view(context: context)
    }

    public func open(_ id: String, context: NativeRPCContext) async throws -> BackendBrowserDownloadOperationReply {
        let selected = try await row(id, context: context)
        let file = try localFile(selected)
        let tier: BackendMCPTier = Self.opensAsData(path: selected.path, executable: file.executable) ? .act : .alter
        try await authorize(context, .init(.open, tier: tier, row: selected))
        try verifyLocalFile(selected, receipt: file.receipt)
        let afterConsent = try localFile(selected)
        if tier == .act, !Self.opensAsData(path: selected.path, executable: afterConsent.executable) {
            try await authorize(context, .init(.open, tier: .alter, row: selected))
            try verifyLocalFile(selected, receipt: afterConsent.receipt)
        }
        return try await dependencies.open(file.receipt.url)
    }

    public func reveal(_ id: String, context: NativeRPCContext) async throws -> BackendBrowserDownloadOperationReply {
        let selected = try await row(id, context: context)
        let file = try localFile(selected)
        try await authorize(context, .init(.reveal, tier: .act, row: selected))
        try verifyLocalFile(selected, receipt: file.receipt)
        return try await dependencies.reveal(file.receipt.url)
    }

    public func opensAsData(_ selected: BackendBrowserDownloadRow, context: NativeRPCContext) async throws -> Bool {
        try await authorize(context, .init(.inspect, tier: .read, row: selected))
        guard let file = try? localFile(selected) else { return false }
        return Self.opensAsData(path: selected.path, executable: file.executable)
    }

    public static func opensAsData(path: String, executable: Bool) -> Bool {
        let extensions: Set<String> = [
            "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "svg", "ico", "avif",
            "mp3", "m4a", "aac", "wav", "aiff", "flac", "ogg", "opus", "mp4", "m4v", "mov", "webm", "mkv", "avi",
            "pdf", "txt", "md", "rtf", "csv", "tsv", "json", "xml", "yaml", "yml", "log", "epub",
            "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt", "ods", "odp", "pages", "numbers", "key",
            "ttf", "otf", "woff", "woff2", "zip", "gz", "tgz", "bz2", "xz", "tar", "7z", "rar"
        ]
        return !executable && extensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased())
    }

    private func localFile(_ row: BackendBrowserDownloadRow) throws -> (receipt: BackendBrowserDownloadsStorage.LandedFile, executable: Bool) {
        guard row.onMachine.isEmpty else { throw NativeRPCError(code: "download-remote", message: "That file is on \(row.onMachineName.isEmpty ? "another machine" : row.onMachineName).") }
        guard row.state != .downloading, row.state != .delivering, !row.path.isEmpty else {
            throw NativeRPCError(code: "download-unfinished", message: "Wait for this download to finish before opening or showing it.")
        }
        let current = try BackendBrowserDownloadsStorage.readableFile(URL(fileURLWithPath: row.path))
        if let original = landed[row.id] { try verifyLocalFile(row, receipt: original) }
        return current
    }

    private func verifyLocalFile(_ row: BackendBrowserDownloadRow, receipt: BackendBrowserDownloadsStorage.LandedFile) throws {
        let fd = try receipt.open(); Darwin.close(fd)
        let current = try BackendBrowserDownloadsStorage.readableFile(URL(fileURLWithPath: row.path)).receipt
        guard current.device == receipt.device, current.inode == receipt.inode, current.url.path == receipt.url.path,
              rows.first(where: { $0.id == row.id })?.path == row.path else {
            throw NativeRPCError(code: "download-changed", message: "The downloaded file changed while permission was being checked.")
        }
    }

    private func receive(_ ticket: TransportTicket) async throws -> Active {
        try requireLoaded()
        guard let held = active[ticket.id], held.nonce == ticket.nonce, let row = rows.first(where: { $0.id == ticket.id }) else {
            throw NativeRPCError(code: "download-ended", message: "This download is no longer active.")
        }
        do { try await authorize(held.context, .init(.receive, tier: .act, row: row, destination: held.destination)); try requireLoaded(); return held }
        catch {
            guard active[ticket.id]?.nonce == held.nonce else { throw error }
            active[ticket.id] = nil
            patch(ticket.id) { $0.state = .failed; $0.message = "The browser or file destination grant was revoked." }
            await held.cancel(); held.reservation.cleanup(); release(held); save(); await publish(); throw error
        }
    }

    private func sealAndDeliver(_ id: String, receipt: BackendBrowserDownloadsStorage.LandedFile, held: Active) async {
        let hashing = Task.detached(priority: .utility) { try receipt.digest() }
        let digest: String
        do { digest = try await withTaskCancellationHandler { try await hashing.value } onCancel: { hashing.cancel() } }
        catch {
            if rows.first(where: { $0.id == id })?.state != .cancelled { patch(id) { $0.state = .failed; $0.message = error.localizedDescription } }
            deliveries[id] = nil; save(); await publish(); return
        }
        if rows.contains(where: { $0.id == id }) { patch(id) { $0.digest = digest }; save(); await publish() }
        guard !held.destination.machineId.isEmpty else { deliveries[id] = nil; return }
        guard let row = rows.first(where: { $0.id == id }), row.state == .delivering,
              let transport = dependencies.deliver, let transfer = deliveries[id], !transfer.cancellation.isCancelled else { deliveries[id] = nil; return }
        defer { deliveries[id] = nil }
        do {
            try await authorize(held.context, .init(.deliver, tier: .alter, row: row, destination: held.destination))
            try Task.checkCancellation()
            let outcome = try await transport(.init(downloadID: id, source: receipt.url, destination: held.destination,
                                                   digest: digest, binding: row.binding, cancellation: transfer.cancellation,
                                                   openSource: { FileHandle(fileDescriptor: try receipt.open(), closeOnDealloc: true) }))
            try Task.checkCancellation()
            guard !transfer.cancellation.isCancelled else { throw CancellationError() }
            switch outcome {
            case .failed(let message): throw NativeRPCError(code: "download-delivery", message: message)
            case .delivered(let remotePath):
                guard !remotePath.isEmpty, !remotePath.contains("\0") else { throw NativeRPCError(code: "download-delivery", message: "That machine did not say where it put the file.") }
                // Recheck grants after transfer and before the only deletion.
                try await authorize(held.context, .init(.deliver, tier: .alter, row: row, destination: held.destination))
                try Task.checkCancellation()
                var leftBehind = ""
                do {
                    if arrivalBinding != nil { try await pinArrivalManifest(id: id) }
                    guard arrivalManifests.first(where: { $0.id == id })?.original != nil else {
                        throw BackendArrivalBrowserDownloadOriginals.Failure.pendingReadback
                    }
                    try withOrdinaryArrivalMutation { try receipt.removeOwnedCopy() }
                } catch { leftBehind = "A copy is still on this machine, at \(receipt.url.path)." }
                patch(id) { $0.state = .done; $0.path = remotePath; $0.onMachine = held.destination.machineId; $0.onMachineName = held.destination.machineName; $0.message = leftBehind }
                landed[id] = nil
            }
        } catch {
            if rows.first(where: { $0.id == id })?.state != .cancelled {
                patch(id) { $0.state = .failed; $0.message = error.localizedDescription; $0.path = receipt.url.path; $0.onMachine = ""; $0.onMachineName = "" }
            }
        }
        save(); await publish()
    }

    private func authorize(_ context: NativeRPCContext, _ request: BackendBrowserDownloadsAccess) async throws {
        try Task.checkCancellation(); try await dependencies.authorize(context, request); try Task.checkCancellation()
    }
    private func requireLoaded() throws {
        guard arrivalWork == nil else { throw BackendArrivalBrowserDownloadOriginals.Failure.busy }
        guard loaded else { throw NativeRPCError(code: "download-not-started", message: "Restore download history explicitly before opening the browser.") } }
    /// Exhaustive owner rows; a denied row or a damaged/capped ledger is failed coverage, not zero.
    public func arrivalB7Snapshot(context: NativeRPCContext) async throws -> [BackendBrowserDownloadRow] {
        try requireLoaded()
        guard arrivalCoverageComplete, persistenceMessage.isEmpty else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        let cut = rows
        try await authorize(context, .init(.list, tier: .read, destination: destination))
        for row in cut { try await authorize(context, .init(.inspect, tier: .read, row: row)) }
        guard rows == cut else { throw BackendArrivalB7Failure.staleRevision }
        return cut
    }
    public func arrivalB7OriginalEntries() throws -> [ArrivalEntry] {
        try requireLoaded()
        guard arrivalCoverageComplete, persistenceMessage.isEmpty,
            !arrivalManifests.contains(where: \.pending) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        return try validatedOriginalCut()
    }
    public func arrivalB7Remember(_ entry: ArrivalEntry) throws {
        let record = try BackendArrivalBrowser.record(entry)
        guard [.download, .screenshot].contains(record.recordType) else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        try requireLoaded()
        let prior = arrivalMetadata
        try rememberMetadata(entry)
        do { try persistArrivalSnapshot() }
        catch { arrivalMetadata = prior; throw error }
    }

    /// Returns pinned complete-file facts from this owner. A path is never an immutable handle.
    public func arrivalB7Content(_ id: String) throws -> BackendArrivalBrowser.FileContent {
        guard let row = rows.first(where: { $0.id == id }), row.state == .done, row.onMachine.isEmpty else {
            throw BackendArrivalB7Failure.unavailable("download.completedLocalBytes")
        }
        let receipt = try localFile(row).receipt
        let digest = try receipt.digest()
        landed[id] = receipt
        let hash = String(digest.dropFirst("sha256:".count))
        arrivalHashes[id] = hash
        return .init(bytes: receipt.size, sha256: hash)
    }
    public func arrivalB7Read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) async throws -> Data {
        try requireLoaded()
        guard let binding = arrivalBinding, let port = arrivalContentPort,
            let manifest = arrivalManifests.first(where: { $0.entry == entry }),
            !manifest.pending, let original = manifest.original,
            offset.value >= 0, offset.value <= entry.rawBytes.value, maximum > 0 else { throw BackendArrivalB7Failure.staleRevision }
        try binding.authority.withMutation { try binding.check(entry) }
        let count = Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), entry.rawBytes.value - offset.value))
        if count == 0 { return Data() }
        let bytes = try await port.read(original, offset.value, count)
        try binding.authority.withMutation { try binding.check(entry) }
        guard arrivalBinding?.content === binding.content, !bytes.isEmpty, bytes.count <= count else { throw BackendArrivalB7Failure.staleRevision }
        return bytes
    }

    private func trim() {
        // Active transports are never evicted: their only visible row must
        // survive even when more than 100 downloads start at once.
        // Presentation is capped in view(); the real retained ledger is exhaustive for arrival.
        // Erasing older rows here made an apparently complete Cloud inventory lose history.
        let kept = Set(rows.map(\.id))
        landed = landed.filter { kept.contains($0.key) }
    }
    /// A name is held only while its download moves. A landed file is then found by
    /// the on-disk check; a stopped or failed one frees its name, so downloading the
    /// same file again does not get a "(2)" beside nothing.
    private func release(_ held: Active) {
        let folder = held.reservation.folder.path
        reserved[folder]?.remove(held.reservation.finalName)
        if reserved[folder]?.isEmpty == true { reserved[folder] = nil }
    }
    private func patch(_ id: String, _ change: (inout BackendBrowserDownloadRow) -> Void) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }; change(&rows[index])
    }
    private func save() {
        guard loaded else { return }
        do { try persistArrivalSnapshot(); persistenceMessage = "" }
        catch { persistenceMessage = "Download history could not be saved: \(error.localizedDescription)" }
    }

    private func publish() async {
        progressPending = false
        for (id, subscriber) in subscribers {
            do {
                let current = try await view(context: subscriber.context)
                guard subscribers[id] != nil else { continue }
                if case .dropped = subscriber.continuation.yield(current) {
                    subscriber.continuation.finish(throwing: NativeRPCError(code: "download-event-overflow", message: "Read the current downloads list and reconnect its event stream.")); subscribers[id] = nil
                }
            } catch { subscriber.continuation.finish(throwing: error); subscribers[id] = nil }
        }
    }
}


extension BackendBrowserDownloads {
    public nonisolated static func cloudValidateFile(_ value: BackendCloudBrowserData.Value) throws {
        guard value.kind == .download, let row = BackendBrowserDownloadRow.read(value.metadata.raw, closedMessage: ""),
            row.id == value.id, row.state == .done, row.digest == value.hash,
            row.path.isEmpty, row.onMachine.isEmpty, row.binding?.profileID == value.profileID,
            BrowserDownloadNaming.name(row.name) == row.name else { throw CloudFailure.invalidRequest }
    }
    /// Activation is explicit and additive. Construction/restore/off/free/old-host paths do not
    /// discover an account or construct G05/G06. The Native supplier passes the G73 instance.
    public func arrivalAttach(_ binding: BackendArrivalBrowserDownloadOriginals.Binding) throws {
        try arrivalAttachOwner(.init(binding))
    }
    func arrivalAttachOwner(_ binding: BackendArrivalBrowserDownloadOriginals.OwnerBinding) throws {
        try requireLoaded()
        guard arrivalPins.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.busy }
        guard !binding.subject.isEmpty, binding.keyEpoch > 0, !binding.roots.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        try CloudArrivalWire.uuid(binding.deviceID)
        if let subject = arrivalSubject, subject != binding.subject { throw BackendArrivalBrowserDownloadOriginals.Failure.wrongAccount }
        if let existing = arrivalBinding {
            guard existing.content === binding.content, existing.authority === binding.authority,
                existing.subject == binding.subject else { throw BackendArrivalBrowserDownloadOriginals.Failure.wrongAccount }
            return
        }
        try binding.authority.withMutation { try binding.check(nil) }
        let fileBinding = BackendArrivalB1FileAuthority.Binding(roots: binding.roots, exclusion: arrivalExclusion,
            account: binding.authority.lifetime, attachment: binding.authority.attached,
            check: { try binding.check(nil) })
        try binding.files.registerArrivalOwner(sourceId: arrivalSourceID, binding: fileBinding)
        arrivalBinding = binding; arrivalContentPort = binding.port
        let priorSubject = arrivalSubject
        let priorOriginals = arrivalOriginals
        arrivalSubject = binding.subject
        do {
            try arrivalOriginals.bind(subject: binding.subject)
            try persistArrivalSnapshot()
        } catch {
            arrivalSubject = priorSubject; arrivalOriginals = priorOriginals
            arrivalBinding = nil; arrivalContentPort = nil
            throw error
        }
    }

    /// A late stop may detach only its own authority. Durable originals/publication facts remain.
    public func arrivalDetach(_ authority: BackendArrivalW5Browser.Authority) async {
        guard arrivalBinding?.authority === authority else { return }
        authority.invalidate()
        // G73 retains the shared content/stage. Cancel only the pin/receive tasks minted by
        // this owner; ordinary browser downloads and unrelated stages keep their own lifecycle.
        arrivalBinding = nil; arrivalContentPort = nil
        for pin in arrivalPins.values where pin.authority === authority { pin.task.cancel() }
        arrivalReceiveTask?.cancel()
        if arrivalWork != nil || !arrivalPins.isEmpty {
            await withCheckedContinuation { arrivalDrained.append($0) }
        }
    }

    /// Native screenshot routes use this owner writer instead of writing a file behind its
    /// reservation. The supplied PNG/PDF is already a native capture result, never a transfer package.
    public func arrivalSaveScreenshot(bytes: Data, destination: URL, binding: BackendBrowserDownloadBinding,
        route: BackendArrivalBrowserDownloadOriginals.SaveRoute, fields: CloudValue,
        modifiedAt: Int64, context: NativeRPCContext) async throws -> (id: String, url: URL) {
        try requireLoaded()
        guard route != .download, BackendBrowserProfiles.validID(binding.profileID), modifiedAt >= 0, modifiedAt <= 9_007_199_254_740_991 else { throw BackendArrivalBrowserDownloadOriginals.Failure.invalidRoute }
        _ = try BackendBrowserDownloadsStorage.validPath(destination.path)
        let id = "shot-" + UUID().uuidString.lowercased()
        var row = BackendBrowserDownloadRow(id: id, name: destination.lastPathComponent, url: binding.origin?.absoluteString ?? "",
            bytes: Int64(bytes.count), received: Int64(bytes.count), state: .done, path: destination.path,
            onMachine: "", onMachineName: "", message: "", startedAt: Double(modifiedAt), digest: "", binding: binding)
        try await authorize(context, .init(.receive, tier: .read, row: row))
        try requireLoaded()
        let reservation = try withOrdinaryArrivalMutation {
            let held = try BackendBrowserDownloadsStorage.Reservation(folder: destination.deletingLastPathComponent(),
                suggested: destination.lastPathComponent, taken: [])
            do {
                let fd = openat(held.stageFD, "payload", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
                defer { Darwin.close(fd) }
                try BackendBrowserDownloadsStorage.write(fd, bytes: bytes, offset: 0)
                guard fsync(fd) == 0 else { throw ArrivalReceiveFailure.diskIO }
                return held
            } catch { held.cleanup(); throw error }
        }
        row.path = reservation.folder.appendingPathComponent(reservation.finalName).path; row.name = reservation.finalName
        let stage = try BackendBrowserDownloadsStorage.readableFile(reservation.stageURL).receipt
        try rememberSavedFile(stage, row: row, route: route, fields: fields.raw, modifiedAt: modifiedAt,
            unknownHistory: false, publishedURL: URL(fileURLWithPath: row.path))
        try persistArrivalSnapshot()
        let landed = try withOrdinaryArrivalMutation { try reservation.commit(taken: []) }
        row.path = landed.url.path; row.name = landed.name
        try rememberSavedFile(landed, row: row, route: route, fields: fields.raw, modifiedAt: modifiedAt, unknownHistory: false)
        try persistArrivalSnapshot()
        if arrivalBinding != nil { try await pinArrivalManifest(id: id) }
        return (id, landed.url)
    }

    /// Adopts an already-saved original supplied by its real native owner. New captures use
    /// arrivalSaveScreenshot so their file publication and original journal share this writer.
    @discardableResult
    public func arrivalSavedScreenshot(source: URL, binding: BackendBrowserDownloadBinding,
        route: BackendArrivalBrowserDownloadOriginals.SaveRoute, fields: CloudValue,
        modifiedAt: Int64, context: NativeRPCContext) async throws -> String {
        try requireLoaded()
        guard route != .download, BackendBrowserProfiles.validID(binding.profileID), modifiedAt >= 0, modifiedAt <= 9_007_199_254_740_991 else { throw BackendArrivalBrowserDownloadOriginals.Failure.invalidRoute }
        let id = "shot-" + UUID().uuidString.lowercased()
        let receipt = try BackendBrowserDownloadsStorage.readableFile(source).receipt
        let row = BackendBrowserDownloadRow(id: id, name: receipt.name, url: binding.origin?.absoluteString ?? "",
            bytes: receipt.size, received: receipt.size, state: .done, path: source.path, onMachine: "", onMachineName: "",
            message: "", startedAt: Double(modifiedAt), digest: "", binding: binding)
        try await authorize(context, .init(.receive, tier: .read, row: row))
        try requireLoaded()
        try rememberSavedFile(receipt, row: row, route: route, fields: fields.raw,
            modifiedAt: modifiedAt, unknownHistory: false)
        try persistArrivalSnapshot()
        if arrivalBinding != nil { try await pinArrivalManifest(id: id) }
        return id
    }

    /// The ledger keeps retired profile originals. Retirement does not delete a file or create
    /// travelling intent. The real profile owner has already settled its own navigation lease.
    public func arrivalRetireProfile(_ profileID: String) throws {
        try requireLoaded()
        guard BackendBrowserProfiles.validID(profileID), arrivalBinding != nil else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        arrivalRetiredProfiles.insert(profileID)
        try persistArrivalSnapshot()
    }

    public func arrivalAccept(_ index: ArrivalVerifiedIndex, subject: String) throws {
        try requireLoaded()
        guard let binding = arrivalBinding, binding.subject == subject, index.isForAccount(subject), index.scanComplete,
            let publication = index.publication, publication.generation == index.generation,
            publication.inventory == index.inventory, publication.committedAt != nil else { throw BackendArrivalBrowserDownloadOriginals.Failure.invalidReceipt }
        let before = try completeArrivalSnapshot()
        do {
            for entry in arrivalOriginals.all where !arrivalMetadata.contains(where: { $0.entry.recordId == entry.recordId && $0.entry.versionId == entry.versionId }) {
                try rememberMetadata(entry)
            }
            for position in arrivalMetadata.indices {
                let original = arrivalMetadata[position].entry
                guard let accepted = index.entries.first(where: { $0.recordId == original.recordId && $0.versionId == original.versionId }) else { continue }
                var originals = BackendArrivalB7Originals()
                try originals.remember(original); try originals.remember(accepted)
                arrivalMetadata[position].entry = accepted; arrivalMetadata[position].accepted = publication
            }
            for position in arrivalManifests.indices {
                guard let original = arrivalManifests[position].entry,
                    let accepted = index.entries.first(where: { $0.recordId == original.recordId && $0.versionId == original.versionId }) else { continue }
                // remember() validates every immutable original fact while allowing accepted slices.
                var originals = BackendArrivalB7Originals()
                try originals.remember(original); try originals.remember(accepted)
                arrivalManifests[position].entry = accepted
                arrivalManifests[position].accepted = publication
            }
            try persistArrivalSnapshot()
        } catch { try applyArrivalSnapshot(before); throw error }
    }

    /// Reads only G05's locked copy; a changed live file or changed destination staging can never
    /// substitute bytes for this original. This API has no Bin/history selector or manual access.
    public func arrivalRead(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) async throws -> Data {
        try await arrivalB7Read(entry, offset: offset, maximum: maximum)
    }

    func arrivalCheckSource(content: BackendArrivalOriginalContent, lifetime: CloudArrivalWriteLifetime) async throws {
        try requireLoaded()
        guard let binding = arrivalBinding, binding.content === content,
            binding.authority.lifetime === lifetime else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        try await binding.authority.check()
        guard arrivalBinding?.authority === binding.authority else { throw CancellationError() }
    }

    func arrivalOriginalEntries(content: BackendArrivalOriginalContent, lifetime: CloudArrivalWriteLifetime) async throws -> [ArrivalEntry] {
        try requireLoaded()
        guard let binding = arrivalBinding, binding.content === content, binding.authority.lifetime === lifetime,
            arrivalCoverageComplete, persistenceMessage.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        return try await arrivalOriginalEntries(lifetime: lifetime)
    }

    func arrivalOriginalEntries(lifetime: CloudArrivalWriteLifetime) async throws -> [ArrivalEntry] {
        try requireLoaded()
        guard let binding = arrivalBinding, binding.authority.lifetime === lifetime, arrivalCoverageComplete, persistenceMessage.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        try await binding.authority.check()
        try await captureArrivalAttempts()
        try recoverPendingLocalFiles(binding)
        let ids = arrivalManifests.map(\.id)
        for id in ids { try await pinArrivalManifest(id: id) }
        try await binding.authority.check()
        guard arrivalBinding?.authority === binding.authority, !arrivalManifests.contains(where: \.pending) else { throw BackendArrivalBrowserDownloadOriginals.Failure.incompleteInventory }
        return try validatedOriginalCut()
    }

    private func validatedOriginalCut() throws -> [ArrivalEntry] {
        let cut = try originalCut()
        for entry in cut where try BackendArrivalBrowser.record(entry).file != nil {
            guard arrivalManifests.contains(where: { $0.entry == entry && $0.original != nil && !$0.pending }) else { throw BackendArrivalBrowserDownloadOriginals.Failure.incompleteInventory }
        }
        return cut
    }

    private func originalCut() throws -> [ArrivalEntry] {
        var entries: [String: ArrivalEntry] = [:]
        for entry in arrivalOriginals.all + arrivalMetadata.map(\.entry) + arrivalManifests.compactMap(\.entry) {
            let key = BackendArrivalBrowserDownloadOriginals.key(entry)
            if let old = entries[key], old != entry {
                var originals = BackendArrivalB7Originals(); try originals.remember(old); try originals.remember(entry)
            }
            entries[key] = entry
        }
        return entries.keys.sorted().compactMap { entries[$0] }
    }

    private func rememberMetadata(_ entry: ArrivalEntry) throws {
        let metadata = BackendArrivalBrowserDownloadOriginals.Metadata(entry: entry, accepted: nil)
        try metadata.validate()
        if let existing = arrivalMetadata.first(where: { $0.entry.recordId == entry.recordId && $0.entry.versionId == entry.versionId }) {
            var originals = BackendArrivalB7Originals(); try originals.remember(existing.entry); try originals.remember(entry)
            return
        }
        arrivalMetadata.append(metadata)
    }

    private func rememberSavedFile(_ file: BackendBrowserDownloadsStorage.LandedFile,
        row: BackendBrowserDownloadRow, route: BackendArrivalBrowserDownloadOriginals.SaveRoute,
        fields: NativeRPCValue, modifiedAt: Int64, unknownHistory: Bool, publishedURL: URL? = nil) throws {
        guard let profile = row.binding?.profileID, BackendBrowserProfiles.validID(profile) else { throw BackendArrivalBrowserDownloadOriginals.Failure.incompleteInventory }
        let identity = try BackendBrowserDownloadsStorage.FileIdentity(file)
        let digest = try file.digest()
        var savedRow = row; savedRow.digest = digest
        patch(row.id) { $0.digest = digest }
        let originalIdentity = try NativeRPCValue.parseJSON(JSONEncoder().encode(identity))
        let metadata = fields.setting("download", savedRow.wireValue).setting("originalFileIdentity", originalIdentity).setting("saveRoute", .string(route.rawValue))
            .setting("fileSha256", .string(String(digest.dropFirst("sha256:".count))))
            .setting("historicalProvenanceUnknown", .bool(unknownHistory))
        if let index = arrivalManifests.firstIndex(where: { $0.id == row.id }) {
            var existing = arrivalManifests[index]
            if existing.pending, existing.entry == nil, let prior = existing.identity {
                guard prior.device == identity.device, prior.inode == identity.inode, prior.bytes == identity.bytes,
                    existing.fields.raw["fileSha256"] == metadata["fileSha256"] else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
                existing.localPath = file.url.path; existing.stagingPath = nil; existing.identity = identity; existing.fields = CloudValue(metadata); existing.pending = false
                try withOrdinaryArrivalMutation { arrivalManifests[index] = existing }
                return
            }
            guard existing.identity == identity, existing.route == route else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
            return
        }
        let manifest = BackendArrivalBrowserDownloadOriginals.Manifest(id: row.id, revision: UUID().uuidString.lowercased(),
            route: route, profileID: profile, fields: CloudValue(metadata), modifiedAt: modifiedAt,
            historicalProvenanceUnknown: unknownHistory, localPath: (publishedURL ?? file.url).path, stagingPath: publishedURL == nil ? nil : file.url.path, identity: identity,
            entry: nil, original: nil, inert: false, pending: publishedURL != nil, accepted: nil)
        try withOrdinaryArrivalMutation { arrivalManifests.append(manifest) }
    }

    private func captureArrivalAttempts() async throws {
        guard let binding = arrivalBinding else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        for row in rows + arrivalRetainedRows {
            if arrivalManifests.contains(where: { $0.id == row.id }) { continue }
            let currentMetadata = try originalCut().filter { entry in
                let record = try BackendArrivalBrowser.record(entry)
                return record.identity == row.id && record.file == nil
            }
            if !currentMetadata.isEmpty {
                let current = try CloudArrivalCompatibility.resolve(currentMetadata).current
                if (try? inertArrivalRow(current, destination: nil)) == row { continue }
            }
            if !row.path.isEmpty, row.onMachine.isEmpty, row.state == .done {
                let file = try localFile(row).receipt
                try rememberSavedFile(file, row: row, route: .download, fields: row.wireValue,
                    modifiedAt: try BackendArrivalB7Originals.sourceStamp(row.startedAt), unknownHistory: true)
            } else {
                // A pre-ledger remote delivery has no retained local bytes. It cannot be called
                // complete from a pathname/digest alone. Failed/cancelled attempts are metadata.
                guard row.onMachine.isEmpty, row.path.isEmpty,
                    let profile = row.binding?.profileID else { throw BackendArrivalBrowserDownloadOriginals.Failure.incompleteInventory }
                let record = BackendArrivalBrowser.Record(profileId: profile, recordType: .download, identity: row.id,
                    fields: CloudValue(row.wireValue.setting("inert", .bool(true))))
                try withOrdinaryArrivalMutation {
                    let payload = try ArrivalBrowserHistoryRecords.value(record)
                    if !currentMetadata.isEmpty, try CloudArrivalCompatibility.resolve(currentMetadata).current.payload == payload { return }
                    let parents: [String]
                    if currentMetadata.isEmpty { parents = [] }
                    else { parents = [try CloudArrivalCompatibility.resolve(currentMetadata).current.versionId] }
                    let entry = try BackendArrivalBrowser.entry(record,
                        revision: .init(id: UUID().uuidString.lowercased(), parents: parents, deviceId: binding.deviceID,
                            modifiedAt: BackendArrivalB7Originals.sourceStamp(row.startedAt), keyEpoch: binding.keyEpoch))
                    try rememberMetadata(entry)
                }
            }
        }
        try persistArrivalSnapshot()
    }

    private func recoverPendingLocalFiles(_ binding: BackendArrivalBrowserDownloadOriginals.OwnerBinding) throws {
        for index in arrivalManifests.indices where arrivalManifests[index].pending && arrivalManifests[index].entry == nil {
            var manifest = arrivalManifests[index]
            guard let prior = manifest.identity, let hash = manifest.fields.raw["fileSha256"].string else { throw BackendArrivalBrowserDownloadOriginals.Failure.pendingReadback }
            let url = URL(fileURLWithPath: manifest.localPath)
            let record = BackendArrivalBrowser.Record(profileId: manifest.profileID, recordType: manifest.route.type,
                identity: manifest.id, fields: manifest.fields,
                file: try PortablePath(anchor: .deck, segments: ["browser-files", manifest.profileID, manifest.id, manifest.revision, url.lastPathComponent]))
            let entry = try BackendArrivalBrowser.entry(record, revision: .init(id: manifest.revision, parents: [],
                deviceId: binding.deviceID, modifiedAt: manifest.modifiedAt, keyEpoch: binding.keyEpoch), content: .init(bytes: prior.bytes, sha256: hash))
            try withOrdinaryArrivalMutation(entry: entry) {
                let file = try BackendBrowserDownloadsStorage.recoverPublication(target: url,
                    staging: manifest.stagingPath.map { URL(fileURLWithPath: $0) }, identity: prior, hash: hash)
                let current = try BackendBrowserDownloadsStorage.FileIdentity(file)
                guard current.device == prior.device, current.inode == prior.inode, current.bytes == prior.bytes,
                    try file.digest() == "sha256:" + hash else { throw BackendArrivalBrowserDownloadOriginals.Failure.pendingReadback }
                manifest.identity = current; manifest.pending = false; manifest.stagingPath = nil
                arrivalManifests[index] = manifest
                if manifest.route == .download {
                    patch(manifest.id) { $0.state = .done; $0.path = file.url.path; $0.name = file.name; $0.received = file.size; $0.message = "" }
                }
                try BackendBrowserDownloadsStorage.writeSnapshot(completeArrivalSnapshot(), root: root)
            }
        }
    }

    private func pinArrivalManifest(id: String) async throws {
        guard let binding = arrivalBinding, let port = arrivalContentPort,
            let index = arrivalManifests.firstIndex(where: { $0.id == id }) else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        var manifest = arrivalManifests[index]
        guard !manifest.pending else { throw BackendArrivalBrowserDownloadOriginals.Failure.pendingReadback }
        if let entry = manifest.entry, manifest.original != nil {
            try binding.authority.withMutation { try binding.check(entry) }
            return
        }
        let source = URL(fileURLWithPath: manifest.localPath)
        guard binding.roots.contains(where: { source.path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) else { throw ArrivalReceiveFailure.unsafePath }
        let entry: ArrivalEntry
        if let existing = manifest.entry { entry = existing }
        else {
            guard let hash = manifest.fields.raw["fileSha256"].string, let identity = manifest.identity else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
            let portable = try PortablePath(anchor: .deck, segments: ["browser-files", manifest.profileID, manifest.id, manifest.revision, source.lastPathComponent])
            let record = BackendArrivalBrowser.Record(profileId: manifest.profileID, recordType: manifest.route.type,
                identity: manifest.id, fields: manifest.fields, file: portable)
            entry = try BackendArrivalBrowser.entry(record, revision: .init(id: manifest.revision, parents: [],
                deviceId: binding.deviceID, modifiedAt: manifest.modifiedAt, keyEpoch: binding.keyEpoch),
                content: .init(bytes: identity.bytes, sha256: hash))
            try binding.authority.withMutation { try binding.check(entry) }
            manifest.entry = entry
            arrivalManifests[index] = manifest
            try persistArrivalSnapshot()
        }
        try binding.authority.withMutation { try binding.check(entry) }
        let file = try BackendBrowserDownloadsStorage.readableFile(source).receipt
        guard try manifest.identity?.matches(file) == true else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
        let token = UUID()
        let task = Task { try await port.retain(entry, source, binding.authority.lifetime) }
        arrivalPins[token] = (binding.authority, task)
        defer { arrivalPins[token] = nil; resumeArrivalDrain() }
        let original = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try BackendArrivalBrowserDownloadOriginals.validate(original, entry: entry)
        guard arrivalBinding?.authority === binding.authority,
            let current = arrivalManifests.firstIndex(where: { $0.id == id && $0.revision == manifest.revision }),
            arrivalManifests[current].entry == entry else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
        try binding.files.registerArrivalOwner(sourceId: original.sourceId,
            binding: .init(roots: binding.roots, exclusion: arrivalExclusion,
                account: binding.authority.lifetime, attachment: binding.authority.attached,
                check: { try binding.check(entry) }))
        try withOrdinaryArrivalMutation(entry: entry) { arrivalManifests[current].original = original }
        try persistArrivalSnapshot()
    }

    private func resumeArrivalDrain() {
        guard arrivalWork == nil, arrivalPins.isEmpty else { return }
        let waiting = arrivalDrained; arrivalDrained.removeAll()
        for continuation in waiting { continuation.resume() }
    }

    private func withOrdinaryArrivalMutation<T>(entry: ArrivalEntry? = nil, _ operation: () throws -> T) throws -> T {
        guard arrivalCoverageComplete else { throw BackendArrivalBrowserDownloadOriginals.Failure.incompleteInventory }
        if let binding = arrivalBinding {
            var value: T?
            try binding.files.withCapture(sourceId: arrivalSourceID) {
                value = try binding.withMutation(entry: entry, operation)
            }
            guard let value else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
            return value
        }
        return try arrivalExclusion.withExclusive { try BackendArrivalW5Browser.withCurrentOwnerMutation(operation) }
    }

    private func arrivalSnapshot() -> BackendBrowserDownloadsStorage.Snapshot {
        var snapshot = BackendBrowserDownloadsStorage.Snapshot()
        snapshot.destination = destination; snapshot.rows = rows; snapshot.retainedRows = arrivalRetainedRows
        snapshot.manifests = arrivalManifests; snapshot.metadataOriginals = arrivalMetadata; snapshot.subject = arrivalSubject
        snapshot.sourceID = arrivalSourceID; snapshot.retiredProfiles = arrivalRetiredProfiles
        return snapshot
    }
    private func completeArrivalSnapshot() throws -> BackendBrowserDownloadsStorage.Snapshot {
        var snapshot = arrivalSnapshot(); snapshot.legacyOriginals = try arrivalOriginals.value(); return snapshot
    }
    private func applyArrivalSnapshot(_ snapshot: BackendBrowserDownloadsStorage.Snapshot) throws {
        destination = snapshot.destination; rows = snapshot.rows; arrivalRetainedRows = snapshot.retainedRows
        arrivalOriginals = try BackendArrivalB7Originals(value: snapshot.legacyOriginals)
        arrivalManifests = snapshot.manifests; arrivalMetadata = snapshot.metadataOriginals; arrivalSubject = snapshot.subject
        arrivalSourceID = snapshot.sourceID; arrivalRetiredProfiles = snapshot.retiredProfiles
    }
    private func persistArrivalSnapshot() throws {
        let snapshot = try completeArrivalSnapshot()
        try withOrdinaryArrivalMutation { try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root) }
    }
}


extension BackendBrowserDownloads {
    /// The completed-file owner lends a stable, independently hashed file to the released
    /// sync adapter. Private staging, running downloads and remote-only paths are never read.
    public static let cloudMissingOriginal = "Some browser download originals are unavailable on this Mac. Their Cloud copies are kept; other browser data still travels."
    public func cloudFiles(context: NativeRPCContext) async throws -> BackendCloudBrowserData.Capture {
        let cut = try await arrivalB7Snapshot(context: context)
        var items: [BackendCloudBrowserData.Item] = [], missing = false
        let rowIDs = Set(cut.map(\.id))
        cloudDigests = cloudDigests.filter { rowIDs.contains($0.key) }
        for row in cut {
            let profile = row.binding?.profileID ?? "default"
            var portable = row
            portable.path = ""; portable.onMachine = ""; portable.onMachineName = ""
            portable.binding = .init(tabID: "cloud-restored", profileID: profile)
            if row.state != .done {
                items.append(.init(kind: .downloadRecord, profile: .object([.init("id", .string(profile))]),
                    id: row.id, material: .bytes(try CloudSyncCanonical.encode(CloudValue(portable.wireValue))), metadata: portable.wireValue))
                continue
            }
            do {
                // Remote delivery lends only this owner's retained local original, never
                // an arbitrary source-machine path or a claim that unavailable bytes arrived.
                let source: URL
                if row.onMachine.isEmpty { source = URL(fileURLWithPath: row.path) }
                else if let manifest = arrivalManifests.first(where: { $0.id == row.id && !$0.pending }) {
                    source = URL(fileURLWithPath: manifest.localPath)
                } else { throw BackendArrivalB7Failure.unavailable("download.completedLocalBytes") }
                let held: BackendBrowserDownloadsStorage.LandedFile
                if row.onMachine.isEmpty { held = try localFile(row).receipt }
                else { held = try BackendBrowserDownloadsStorage.readableFile(source).receipt }
                if !row.onMachine.isEmpty {
                    guard let original = arrivalManifests.first(where: { $0.id == row.id })?.identity,
                        try original.matches(held) else { throw BackendArrivalB7Failure.staleRevision }
                }
                let identity = try BackendBrowserDownloadsStorage.FileIdentity(held)
                let digest: String
                if let known = cloudDigests[row.id], known.identity == identity { digest = known.digest }
                else { digest = try held.digest(); cloudHashedFiles += 1; cloudDigests[row.id] = (identity, digest) }
                portable.digest = String(digest.dropFirst("sha256:".count))
                items.append(.init(kind: .download, profile: .object([.init("id", .string(profile))]),
                    id: row.id, material: .file(source), metadata: portable.wireValue))
            } catch is CancellationError { throw CancellationError() }
            catch { missing = true }
        }
        return .init(items: items, problems: missing ? [Self.cloudMissingOriginal] : [])
    }
    public nonisolated static func cloudValidateRecord(_ value: BackendCloudBrowserData.Value) throws {
        guard value.kind == .downloadRecord, let row = BackendBrowserDownloadRow.read(value.metadata.raw, closedMessage: ""),
            row.id == value.id, row.state != .done, row.path.isEmpty, row.onMachine.isEmpty,
            row.binding?.profileID == value.profileID else { throw CloudFailure.invalidRequest }
    }
    public func cloudMergeRecord(_ value: BackendCloudBrowserData.Value, replace: Bool,
        context: NativeRPCContext) async throws -> CloudApplyStatus {
        try Self.cloudValidateRecord(value)
        guard let incoming = BackendBrowserDownloadRow.read(value.metadata.raw,
            closedMessage: "This download was interrupted on another Mac.") else { throw CloudFailure.invalidRequest }
        try await authorize(context, .init(.receive, tier: .alter, row: incoming))
        try requireLoaded()
        if let current = rows.first(where: { $0.id == incoming.id }) {
            if current == incoming { return .alreadyPresent }
            if current.state == .done || !replace { return .keptBoth }
        }
        let before = rows
        do {
            try withOrdinaryArrivalMutation {
                rows.removeAll { $0.id == incoming.id }; rows.insert(incoming, at: 0)
                try BackendBrowserDownloadsStorage.writeSnapshot(completeArrivalSnapshot(), root: root)
            }
        } catch { rows = before; throw error }
        await publish()
        return .applied
    }
    public func cloudVerifyRecord(_ value: BackendCloudBrowserData.Value) throws -> Bool {
        guard let incoming = BackendBrowserDownloadRow.read(value.metadata.raw,
            closedMessage: "This download was interrupted on another Mac."),
            let snapshot = try BackendBrowserDownloadsStorage.readSnapshot(root: root) else { return false }
        return snapshot.rows.contains(incoming)
    }
    public func cloudMergeFile(_ value: BackendCloudBrowserData.Value, source: URL,
        context: NativeRPCContext) async throws -> CloudApplyStatus {
        try requireLoaded()
        try Self.cloudValidateFile(value)
        guard value.kind == .download, let row = BackendBrowserDownloadRow.read(value.metadata.raw, closedMessage: ""),
            row.id == value.id,
            row.state == .done, row.digest == value.hash, row.path.isEmpty, row.onMachine.isEmpty else {
            throw CloudFailure.invalidRequest
        }
        try await authorize(context, .init(.receive, tier: .alter, row: row))
        try requireLoaded()
        if let existing = rows.first(where: { $0.id == row.id }) {
            if existing.state == .done, !existing.path.isEmpty, existing.onMachine.isEmpty {
                if (try? localFile(existing).receipt.digest()) == "sha256:" + value.hash { return .alreadyPresent }
                // A disappeared or changed local copy never authorizes a replacement. The
                // ledger's original destination survives restart; Cloud keeps its own bytes.
                return .keptBoth
            }
            if existing.binding?.tabID != "cloud-restored" || !existing.path.isEmpty { return .keptBoth }
        }
        // Reuse the ordinary download destination and exclusive publication, never the
        // sender's filesystem path or its remote delivery/session binding.
        let stage = try BackendBrowserDownloadsStorage.Reservation(folder: defaultFolder,
            suggested: row.name, taken: reserved[defaultFolder.path] ?? [])
        defer { stage.cleanup() }
        try FileManager.default.copyItem(at: source, to: stage.stageURL)
        let outcome: CloudApplyStatus = try withOrdinaryArrivalMutation {
            let landed = try stage.commit(taken: reserved[defaultFolder.path] ?? [])
            guard try landed.digest() == "sha256:" + value.hash else { throw CloudFailure.checksumMismatch }
            let prior = rows
            var local = row
            local.name = landed.name; local.path = landed.folder.appendingPathComponent(landed.name).path
            local.binding = .init(tabID: "cloud-restored", profileID: value.profileID)
            local.message = ""; local.received = value.bytes; local.bytes = value.bytes
            rows.removeAll { $0.id == local.id }; rows.insert(local, at: 0)
            do { try BackendBrowserDownloadsStorage.writeSnapshot(completeArrivalSnapshot(), root: root) }
            catch { rows = prior; try? landed.removeOwnedCopy(); throw error }
            return .applied
        }
        await publish()
        return outcome
    }
    public func cloudVerifyFile(_ value: BackendCloudBrowserData.Value) throws -> Bool {
        guard let incoming = BackendBrowserDownloadRow.read(value.metadata.raw, closedMessage: ""),
            incoming.id == value.id,
            let snapshot = try BackendBrowserDownloadsStorage.readSnapshot(root: root),
            let row = snapshot.rows.first(where: { $0.id == incoming.id }), row.state == .done,
            row.onMachine.isEmpty, !row.path.isEmpty else { return false }
        return try localFile(row).receipt.digest() == "sha256:" + value.hash
    }

    /// Received metadata has no transport ticket, delivery task, WebKit object or outgoing queue.
    /// The unchanged source entry is retained; only the local readable row is made inert.
    public func arrivalMergeMetadata(_ entry: ArrivalEntry, context: NativeRPCContext) async throws -> ArrivalPlacementReceipt {
        try requireLoaded()
        let record = try BackendArrivalBrowser.record(entry)
        guard let binding = arrivalBinding, entry.removed == nil, record.file == nil,
            record.recordType == .download else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        var row = try inertArrivalRow(entry, destination: nil)
        try await authorize(context, .init(.receive, tier: .alter, row: row))
        try requireLoaded()
        let prior = try completeArrivalSnapshot()
        do {
            return try withOrdinaryArrivalMutation(entry: entry) {
                try rememberMetadata(entry)
                let candidates = try originalCut().filter { $0.recordId == entry.recordId }
                if try CloudArrivalCompatibility.resolve(candidates).current.versionId == entry.versionId {
                    row.path = ""; row.onMachine = ""; row.onMachineName = ""
                    rows.removeAll { $0.id == row.id }; rows.insert(row, at: 0)
                }
                // Already inside this owner's file exclusion; do not acquire it recursively.
                try BackendBrowserDownloadsStorage.writeSnapshot(completeArrivalSnapshot(), root: root)
                guard let disk = try BackendBrowserDownloadsStorage.readSnapshot(root: root),
                    disk.metadataOriginals.contains(where: { $0.entry == entry }) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
                try binding.check(entry)
                return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
            }
        } catch { try applyArrivalSnapshot(prior); throw error }
    }

    public func arrivalRequireQuiescent() throws {
        try requireLoaded()
        guard active.isEmpty, deliveries.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.busy }
    }

    /// Reuse this owner's local folder and ordinary collision-safe naming. The sender's path
    /// and a remote delivery target never select a receiving Mac's filesystem destination.
    public func arrivalReceivedDestination(_ entry: ArrivalEntry) throws -> URL {
        try requireLoaded()
        let record = try BackendArrivalBrowser.record(entry)
        guard [.download, .screenshot].contains(record.recordType), record.file != nil,
            arrivalBinding != nil else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        return try withOrdinaryArrivalMutation(entry: entry) {
            if let known = arrivalManifests.first(where: { $0.entry == entry }) { return URL(fileURLWithPath: known.localPath) }
            let row = try inertArrivalRow(entry, destination: nil)
            let directory = try BackendBrowserDownloadsStorage.directory(defaultFolder, create: true)
            defer { Darwin.close(directory) }
            let name = try BackendBrowserDownloadsStorage.candidate(row.name, in: directory,
                taken: reserved[defaultFolder.path] ?? [])
            return defaultFolder.appendingPathComponent(name)
        }
    }

    /// The receiver hands over G06's accepted stage ID verbatim. G27 performs G05 registration
    /// and a second independent readback before accepting this owner's pending journal entry.
    public func arrivalPlaceReceived(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
        destination: URL, stage: ArrivalPinnedRangeStage, stageId: String,
        context: NativeRPCContext) async throws -> ArrivalPlacementReceipt {
        try requireLoaded()
        guard let binding = arrivalBinding, let content = binding.content, active.isEmpty, deliveries.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.busy }
        let record = try BackendArrivalBrowser.record(entry)
        guard entry.removed == nil, record.file != nil, [.download, .screenshot].contains(record.recordType),
            binding.roots.contains(where: { destination.path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }) else { throw ArrivalReceiveFailure.unsafePath }
        try BackendArrivalBrowserDownloadOriginals.validate(original, entry: entry)
        let row = try inertArrivalRow(entry, destination: destination)
        try await authorize(context, .init(.receive, tier: .alter, row: row))
        try requireLoaded()
        guard arrivalBinding?.authority === binding.authority, active.isEmpty, deliveries.isEmpty else { throw BackendArrivalBrowserDownloadOriginals.Failure.busy }
        let token = UUID(); arrivalWork = token
        defer {
            if arrivalWork == token { arrivalWork = nil; arrivalReceiveTask = nil }
            resumeArrivalDrain()
        }
        let expectedSnapshot = try completeArrivalSnapshot()
        var snapshot = expectedSnapshot
        let known = try originalCut().filter { $0.recordId == entry.recordId }
        // An immutable version gets its own owner-selected target. Never overwrite newer or
        // outside-owned bytes. G05 keeps the existing originals while the current pointer moves.
        guard !arrivalManifests.contains(where: { $0.localPath == destination.path && $0.entry?.rawSha256 != entry.rawSha256 }) else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
        let current = try CloudArrivalCompatibility.resolve(known.filter { $0.versionId != entry.versionId } + [entry]).current
        if current.versionId == entry.versionId, record.recordType == .download {
            snapshot.rows.removeAll { $0.id == row.id }; snapshot.rows.insert(row, at: 0)
        }
        let route = BackendArrivalBrowserDownloadOriginals.SaveRoute(rawValue: record.fields.raw["saveRoute"].string ?? "")
            ?? (record.recordType == .download ? .download : .screenshot)
        guard route.type == record.recordType else { throw BackendArrivalBrowserDownloadOriginals.Failure.invalidRoute }
        let manifest = BackendArrivalBrowserDownloadOriginals.Manifest(id: record.identity, revision: entry.versionId,
            route: route, profileID: record.profileId, fields: record.fields, modifiedAt: entry.modifiedAt,
            historicalProvenanceUnknown: record.fields.raw["historicalProvenanceUnknown"].bool ?? false,
            localPath: destination.path, identity: nil, entry: entry, original: original, inert: true, pending: true, accepted: nil)
        let fileBinding = BackendArrivalB1FileAuthority.Binding(roots: binding.roots, exclusion: arrivalExclusion,
            account: binding.authority.lifetime, attachment: binding.authority.attached,
            check: { try binding.check(entry) })
        try binding.files.registerArrivalOwner(sourceId: original.sourceId, binding: fileBinding)
        let root = self.root
        let reservedSnapshot = snapshot
        let prepare: BackendArrivalBrowserFileCustody.Prepare = { read in
            try await BackendArrivalBrowserDownloadOriginals.prepareReceived(entry: entry, destination: destination,
                root: root, binding: binding, expected: expectedSnapshot, snapshot: reservedSnapshot,
                manifest: manifest, read: read)
        }
        do {
            let transfer = Task {
              try await BackendArrivalBrowserFileCustody.withReceived(entry: entry, original: original,
                destination: destination, files: binding.files, stage: stage, lifetime: binding.authority.lifetime,
                stageId: stageId, content: content, prepare: prepare) {
                try await BackendArrivalBrowserFileCustody.place(entry: entry, original: original,
                    destination: destination, files: binding.files, stage: stage, lifetime: binding.authority.lifetime)
            }
            }
            arrivalReceiveTask = transfer
            let result = try await withTaskCancellationHandler { try await transfer.value } onCancel: { transfer.cancel() }
            guard arrivalBinding?.authority === binding.authority else { throw CancellationError() }
            if let disk = try BackendBrowserDownloadsStorage.readSnapshot(root: root) { try applyArrivalSnapshot(disk) }
            return result
        } catch {
            // Recover only the journal written by this reserved cut. A possibly committed file
            // is never erased on cancellation. Pending state refuses a complete inventory.
            if let disk = try BackendBrowserDownloadsStorage.readSnapshot(root: root) { try applyArrivalSnapshot(disk) }
            throw error
        }
    }

    public func arrivalVerify(_ entry: ArrivalEntry) throws -> Bool {
        try requireLoaded()
        guard let binding = arrivalBinding else { throw BackendArrivalBrowserDownloadOriginals.Failure.unavailable }
        return try withOrdinaryArrivalMutation(entry: entry) {
            try binding.check(entry)
            guard let disk = try BackendBrowserDownloadsStorage.readSnapshot(root: root), disk.subject == binding.subject else { return false }
            if let manifest = disk.manifests.first(where: { $0.entry == entry }) {
                guard !manifest.pending, manifest.original != nil else { return false }
                let file = try BackendBrowserDownloadsStorage.readableFile(URL(fileURLWithPath: manifest.localPath)).receipt
                return try manifest.identity?.matches(file) == true && file.size == entry.rawBytes.value && file.digest() == "sha256:" + entry.rawSha256
            }
            if disk.metadataOriginals.contains(where: { $0.entry == entry }) { return true }
            return try BackendArrivalB7Originals(value: disk.legacyOriginals).all.contains(entry)
        }
    }

    private func inertArrivalRow(_ entry: ArrivalEntry, destination: URL?) throws -> BackendBrowserDownloadRow {
        let record = try BackendArrivalBrowser.record(entry)
        let raw = record.fields.raw["download"].isNullish ? record.fields.raw : record.fields.raw["download"]
        guard var row = BackendBrowserDownloadRow.read(raw, closedMessage: "Saved download metadata."),
            row.id == record.identity, row.binding?.profileID == record.profileId else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
        row.path = destination?.path ?? ""; row.onMachine = ""; row.onMachineName = ""
        row.state = destination == nil ? (row.state == .done ? .failed : row.state) : .done
        row.message = ""; row.digest = destination == nil ? "" : "sha256:" + entry.rawSha256
        return row
    }
}
