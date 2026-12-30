import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

public struct BackendBrowserCaptureBounds: Sendable {
    public let maxBodyBytes: Int
    public let maxTotalBytes: Int
    public let maxEntries: Int
    public init(limits: NativeRPCValue = .object([])) {
        maxBodyBytes = BackendBrowserScrapingIO.integer(limits["maxBodyBytes"], default: 2 * 1_024 * 1_024, min: 1, max: 64 * 1_024 * 1_024)
        maxTotalBytes = BackendBrowserScrapingIO.integer(limits["maxTotalBytes"], default: 256 * 1_024 * 1_024, min: 1, max: 4 * 1_024 * 1_024 * 1_024)
        maxEntries = BackendBrowserScrapingIO.integer(limits["maxEntries"], default: 20_000, min: 1, max: 200_000)
    }
}

/// An observed response is not a claim that every response was observed. Missing
/// status/size/body remain missing until the legacy manifest needs its 0 marker.
public struct BackendBrowserNetworkResponse: Sendable {
    public let url: URL
    public let method: String?
    public let kind: String
    public let status: Int?
    public let mimeType: String?
    public let bytes: Int?
    public let headers: [String: String]
    public let body: Data?
    public let bodyFailure: String?
    public let source: String
    public init(url: URL, method: String? = nil, kind: String, status: Int? = nil,
                mimeType: String? = nil, bytes: Int? = nil, headers: [String: String] = [:], body: Data? = nil,
                bodyFailure: String? = nil, source: String) {
        self.url = url; self.method = method; self.kind = kind; self.status = status; self.mimeType = mimeType
        self.bytes = bytes; self.headers = headers; self.body = body; self.bodyFailure = bodyFailure; self.source = source
    }
}

public actor BackendBrowserScrapingStore {
    public let paths: BackendBrowserScrapingPaths
    private let changed: @Sendable (String) async -> Void
    private var settings: NativeRPCValue?
    private var arrivalBinding: ArrivalBinding?
    private var arrivalToken: UUID?
    private var arrivalInFlight = 0
    private var sourceWriterBusy = false
    private var sourceWriterWaiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWriterFence: CloudArrivalWriteLifetime?
    private var arrivalObservers: [UUID: Observation] = [:]
    private var arrivalContent: ArrivalContent?
    private var arrivalKeeper: ArrivalKeeperView?
    private var arrivalDrainers: [CheckedContinuation<Void, Never>] = []
    private var arrivalListeners: [UUID: AsyncThrowingStream<String, Error>.Continuation] = [:]
    private struct Capture: Sendable {
        let profile: String; let id: String; let directory: URL; let startURL: String; let started: Double
        let bounds: BackendBrowserCaptureBounds; let bodyKinds: Set<String>; let visibility: String
        var counts: [String: Int] = ["entries": 0, "bodies": 0, "lost": 0, "tooLarge": 0, "overBudget": 0,
                                    "unfinished": 0, "failed": 0, "notRequested": 0, "bytes": 0]
        var overflow = 0; var denied = 0
        var files: Set<String> = []
    }
    private var captures: [UUID: Capture] = [:]
    private var batches: [String: [String: Int]] = [:]
    private var blockAt: [String: Double] = [:]
    public init(dataRoot: URL, changed: @escaping @Sendable (String) async -> Void) {
        paths = .init(dataRoot: dataRoot); self.changed = changed
    }
    private func arrivalB7Notify(_ profile: String) async {
        for listener in arrivalListeners.values { listener.yield("app-history") }
        await changed(profile)
    }
    private func arrivalB7Changes() -> AsyncThrowingStream<String, Error> {
        let id = UUID()
        let pair = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        arrivalListeners[id] = pair.continuation
        pair.continuation.onTermination = { [weak self] _ in Task { await self?.arrivalB7RemoveListener(id) } }
        return pair.stream
    }
    private func arrivalB7RemoveListener(_ id: UUID) { arrivalListeners[id] = nil }
    /// The source owns all of these roots. ENOENT is zero; read failures and live/capped work fail.
    /// Existing nonempty archives need original run revisions and arrived file-receipt linkage,
    /// which the current capture-summary/ledger format does not contain. They are never empty.
    public func arrivalB7HistoryInventory() throws -> BackendArrivalHistory.Inventory {
        guard captures.isEmpty else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        try readableRoot()
        let rootInfo = try FileManager.default.attributesOfItem(atPath: paths.dataRoot.path)
        guard rootInfo[.type] as? FileAttributeType == .typeDirectory else { throw BackendArrivalB7Failure.damagedOwner }
        for name in ["browser-captures", "scrape/runs", "scrape/blocks"] {
            let root = try paths.checked(paths.dataRoot.appendingPathComponent(name))
            let contents: [URL]
            do { contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { continue }
            for item in contents {
                _ = try paths.checked(item)
                throw BackendArrivalB7Failure.unavailable("scrape.originalRunRevisionsAndLinkedFileReceipts")
            }
        }
        return .init(entries: [], coverage: [.init(category: .scrape, items: 0, complete: true)])
    }
    public nonisolated func arrivalB7HistoryOwner(authority: BackendArrivalW5Browser.Authority) -> BackendArrivalB7HistoryOwner {
        .init(categories: [.scrape], inventory: {
            try await authority.check()
            return try await self.arrivalB7HistoryInventory()
        }, filesVerified: { _ in throw BackendArrivalB7Failure.unavailable("scrape.authenticatedBinding") },
        mergeRetaining: { _ in throw BackendArrivalB7Failure.unavailable("scrape.authenticatedBinding") },
        verify: { _ in throw BackendArrivalB7Failure.unavailable("scrape.authenticatedBinding") },
        removal: { _ in throw BackendArrivalB7Failure.unavailable("scrape.authenticatedBinding") },
        changes: { try await authority.check(); return await self.arrivalB7Changes() })
    }
    public static var emptySettings: NativeRPCValue {
        .object([.init("requests", .object([])), .init("capture", .object([.init("on", .null), .init("keepMB", .null)])),
            .init("assets", .object([.init("upgrade", .object([.init("on", .null), .init("from", .string("")), .init("to", .string(""))])),
                                    .init("ledger", .object([.init("on", .null), .init("refetch", .null)]))])),
            .init("checks", .object([.init("coverage", .object([.init("on", .null), .init("pattern", .string(""))])), .init("screenshotOnBlock", .null)]))])
    }
    private func loadSettings() throws {
        guard settings == nil else { return }
        let url = try paths.checked(paths.dataRoot.appendingPathComponent("browser-scraping.json"))
        if FileManager.default.fileExists(atPath: url.path) {
            settings = try NativeRPCValue.parseJSON(BackendBrowserScrapingIO.read(url, maxBytes: 4_194_304))["profiles"].requireObject("scraping profiles")
        } else { settings = .object([]) }
        // An earlier version saved rules WebKit cannot carry out. One of them stopped every page of its profile.
        for profile in settings!.fields ?? [] {
            for rule in profile.value["requests"].fields ?? [] where !BackendWebKitProfileArmingRulePlan.canApply(rule.value.string, to: rule.key) {
                let current = settings![profile.key]
                settings = settings!.setting(profile.key, current.setting("requests", current["requests"].removing(rule.key)))
            }
        }
        // Read the former block toggle into this SAME settings object only
        // where the newer checkbox has no answer. Never maintain a second live
        // store, rewrite the legacy file or create a website profile for it.
        let legacy = try paths.checked(paths.dataRoot.appendingPathComponent("scrape/block-capture.json"))
        if FileManager.default.fileExists(atPath: legacy.path) {
            let raw = try NativeRPCValue.parseJSON(BackendBrowserScrapingIO.read(legacy, maxBytes: 1_048_576))
            for field in raw.fields ?? [] where field.value.bool != nil {
                guard (try? BackendBrowserScrapingPaths.component(field.key)) != nil else { continue }
                let prior = settings![field.key]
                if prior["checks"]["screenshotOnBlock"].isNullish {
                    settings = settings!.setting(field.key, Self.deepMerge(prior, .object([.init("checks", .object([.init("screenshotOnBlock", field.value)]))])))
                }
            }
        }
    }
    public func config(_ profile: String) throws -> NativeRPCValue {
        _ = try BackendBrowserScrapingPaths.component(profile); try loadSettings()
        let value = Self.deepMerge(Self.emptySettings, settings?[profile] ?? .missing)
        return value.setting("capture", value["capture"].setting("directory", .string(try paths.capture(profile).path)))
            .setting("capabilities", .object([.init("metadataCapture", .bool(true)), .init("allResponseBodies", .bool(false)),
                .init("requestInterception", .bool(false)), .init("placeholderFulfillment", .bool(false)),
                .init("limitation", .string("WebKit resource timing observes a subset of completed resources. It cannot expose all response bodies or pause/fulfill HTTP requests."))]))
    }
    public func blockCapture(_ profile: String) throws -> Bool { try config(profile)["checks"]["screenshotOnBlock"].bool ?? true }
    private static func deepMerge(_ current: NativeRPCValue, _ patch: NativeRPCValue) -> NativeRPCValue {
        var result = current
        for field in patch.fields ?? [] {
            result = result.setting(field.key, field.value.fields == nil ? field.value : deepMerge(result[field.key], field.value))
        }
        return result
    }
    public func setConfig(_ profile: String, patch: NativeRPCValue) async throws -> NativeRPCValue {
        _ = try BackendBrowserScrapingPaths.component(profile); try loadSettings(); _ = try patch.requireObject("scraping patch")
        for field in patch.fields ?? [] where !["requests", "capture", "assets", "checks"].contains(field.key) {
            throw BackendBrowserScrapingError.invalid("Unknown scraping setting: \(field.key).")
        }
        let current = Self.deepMerge(Self.emptySettings, settings?[profile] ?? .missing)
        var next = Self.deepMerge(current, patch)
        let kinds = Set(["image", "media", "font", "stylesheet", "script", "xhr", "fetch"])
        var requests = NativeRPCValue.object([])
        for field in next["requests"].fields ?? [] {
            guard kinds.contains(field.key) else { throw BackendBrowserScrapingError.invalid("Unknown request kind: \(field.key).") }
            if field.value.isNullish { continue }
            let action = field.value.string
            guard let action, ["allow", "block"].contains(action) else { throw BackendBrowserScrapingError.invalid("WebKit request actions are allow or block; fulfillment is unsupported.") }
            guard BackendWebKitProfileArmingRulePlan.canApply(action, to: field.key) else {
                throw BackendBrowserScrapingError.unsupported("This browser cannot block only \(field.key) requests, so that rule was not saved. Images, media, fonts, stylesheets and scripts can be blocked.")
            }
            requests = requests.setting(field.key, .string(action))
        }
        next = next.setting("requests", requests)
        for path in [["capture", "on"], ["assets", "upgrade", "on"], ["assets", "ledger", "on"], ["assets", "ledger", "refetch"], ["checks", "coverage", "on"], ["checks", "screenshotOnBlock"]] {
            let value = path.reduce(next) { $0[$1] }
            guard value.isNullish || value.bool != nil else { throw BackendBrowserScrapingError.invalid(path.joined(separator: ".") + " must be boolean or null.") }
        }
        if !next["capture"]["keepMB"].isNullish {
            let number = BackendBrowserScrapingIO.integer(next["capture"]["keepMB"], default: 256, min: 1, max: 4_096)
            next = next.setting("capture", next["capture"].setting("keepMB", .number(Double(number))))
        }
        for text in [next["assets"]["upgrade"]["from"], next["assets"]["upgrade"]["to"], next["checks"]["coverage"]["pattern"]] {
            guard let value = text.string, value.count <= 512 else { throw BackendBrowserScrapingError.invalid("Rewrite and coverage patterns must be strings of at most 512 characters.") }
        }
        let pattern = next["checks"]["coverage"]["pattern"].string ?? ""
        if !pattern.isEmpty { try BackendBrowserScrapingRegex.validate(pattern) }
        let previous = settings!
        settings = previous.setting(profile, next)
        do {
            try BackendBrowserScrapingIO.write(.object([.init("version", .number(1)), .init("profiles", settings!)]),
                                              to: paths.dataRoot.appendingPathComponent("browser-scraping.json"), paths: paths)
        } catch { settings = previous; throw error }
        await arrivalB7Notify(profile); return try config(profile)
    }
    public func ownRun(_ runID: String, profile: String) throws -> URL {
        guard !sourceWriterBusy else { throw ArrivalBrowserHistoryFailure.busy }
        sourceWriterBusy = true
        defer { leaveSourceWriter() }
        return try ownRunDirectory(runID, profile: profile)
    }
    private func ownRunDirectory(_ runID: String, profile: String) throws -> URL {
        let directory = try paths.run(runID), ownerURL = try paths.checked(directory.appendingPathComponent("profile"), createParent: true)
        _ = try BackendBrowserScrapingPaths.component(profile)
        if FileManager.default.fileExists(atPath: ownerURL.path) {
            let prior = String(data: try BackendBrowserScrapingIO.read(ownerURL, maxBytes: 1_024), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard prior == profile else { throw BackendBrowserScrapingError.denied("This scraping run belongs to a different profile.") }
        } else {
            try arrivalWillWrite()
            try Data((profile + "\n").utf8).write(to: ownerURL, options: .withoutOverwriting)
        }
        return directory
    }
    public func runs(_ profile: String) throws -> [URL] {
        _ = try BackendBrowserScrapingPaths.component(profile)
        let root = try paths.checked(paths.dataRoot.appendingPathComponent("scrape/runs", isDirectory: true))
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { directory in
            _ = try paths.checked(directory)
            guard let data = try? BackendBrowserScrapingIO.read(directory.appendingPathComponent("profile"), maxBytes: 1_024),
                  let owner = String(data: data, encoding: .utf8) else { return false }
            return owner.trimmingCharacters(in: .whitespacesAndNewlines) == profile
        }
    }
    public func startCapture(profile: String, runID: String, pageURL: String, bounds: BackendBrowserCaptureBounds,
                             bodyKinds: Set<String>, visibility: String) throws -> UUID {
        guard !sourceWriterBusy else { throw ArrivalBrowserHistoryFailure.busy }
        sourceWriterBusy = true
        defer { leaveSourceWriter() }
        let directory = try paths.checked(paths.capture(profile, runID))
        guard !FileManager.default.fileExists(atPath: directory.path) else {
            throw NativeRPCError(code: "capture-exists", message: "Use a new capture run ID; an existing manifest is never overwritten.")
        }
        try arrivalWillWrite()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID()
        captures[id] = Capture(profile: profile, id: runID, directory: directory, startURL: pageURL,
                               started: BackendBrowserScrapingIO.now(), bounds: bounds, bodyKinds: bodyKinds, visibility: visibility)
        return id
    }
    public func denyObservation(_ captureID: UUID) { if captures[captureID] != nil { captures[captureID]!.denied += 1 } }
    public func record(_ captureID: UUID, response: BackendBrowserNetworkResponse) throws {
        guard arrivalBinding == nil else { throw BackendArrivalB7Failure.unavailable("scrape.asyncWriterRequired") }
        guard !sourceWriterBusy else { throw ArrivalBrowserHistoryFailure.busy }
        sourceWriterBusy = true
        defer { leaveSourceWriter() }
        _ = try recordLocal(captureID, response: response)
    }
    public func record(_ captureID: UUID, response: BackendBrowserNetworkResponse) async throws {
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        guard let (run, entry, bodyPath) = try recordLocal(captureID, response: response) else { return }
        let manifest = run.directory.appendingPathComponent("capture.jsonl")
        let body = bodyPath.isEmpty ? [] : [run.directory.appendingPathComponent(bodyPath)]
        _ = try await arrivalAuthored(runID: run.id, profile: run.profile, stream: "capture", event: entry,
          linked: [manifest] + body, sources: [manifest] + body)
    }
    private func recordLocal(_ captureID: UUID, response: BackendBrowserNetworkResponse) throws -> (Capture, NativeRPCValue, String)? {
        guard var run = captures[captureID] else { throw NativeRPCError(code: "capture-closed", message: "This capture is closed.") }
        guard run.counts["entries", default: 0] < run.bounds.maxEntries else { run.overflow += 1; captures[captureID] = run; return nil }
        try arrivalWillWrite()
        let sequence = run.counts["entries", default: 0] + 1
        var bodyState = "not-requested", bodyPath = "", message = ""
        if run.bodyKinds.contains(response.kind) {
            if let body = response.body {
                if body.count > run.bounds.maxBodyBytes { bodyState = "too-large"; message = "Response exceeds the per-body bound of \(run.bounds.maxBodyBytes) bytes." }
                else if run.counts["bytes", default: 0] + body.count > run.bounds.maxTotalBytes { bodyState = "over-budget"; message = "Capture reached its total byte budget of \(run.bounds.maxTotalBytes)." }
                else {
                    bodyPath = "bodies/\(sequence).body"
                    let file = try paths.checked(run.directory.appendingPathComponent(bodyPath), createParent: true)
                    try body.write(to: file, options: .withoutOverwriting)
                    bodyState = "saved"; run.counts["bytes", default: 0] += body.count
                }
            } else { bodyState = "lost"; message = response.bodyFailure ?? "WebKit did not expose this response body through a public API." }
        }
        let safeHeaders = Set(["content-type", "content-length", "content-disposition", "content-encoding", "content-range", "etag", "last-modified", "link", "x-total-count", "x-total-results"])
        let headers = response.headers.compactMap { key, value -> NativeRPCValue.Field? in
            safeHeaders.contains(key.lowercased()) ? .init(key.lowercased(), .string(String(value.prefix(400)))) : nil
        }
        let entry = NativeRPCValue.object([.init("n", .number(Double(sequence))), .init("url", .string(response.url.absoluteString)),
            .init("method", .string(response.method ?? "")), .init("kind", .string(response.kind)),
            .init("status", .number(Double(response.status ?? 0))), .init("mimeType", .string(response.mimeType ?? "")),
            .init("bytes", .number(Double(response.body?.count ?? response.bytes ?? 0))), .init("bodyState", .string(bodyState)),
            .init("bodyPath", .string(bodyPath)), .init("headers", .object(headers)), .init("message", .string(message)),
            .init("at", .number(BackendBrowserScrapingIO.now())), .init("observationSource", .string(response.source)),
            .init("statusMeasured", .bool(response.status != nil)), .init("bytesMeasured", .bool(response.body != nil || response.bytes != nil))])
        do { try BackendBrowserScrapingIO.append(entry, to: run.directory.appendingPathComponent("capture.jsonl"), paths: paths) }
        catch {
            // A written body without a manifest is not a recorded success.
            if !bodyPath.isEmpty { try? FileManager.default.removeItem(at: run.directory.appendingPathComponent(bodyPath)) }
            throw error
        }
        run.counts["entries", default: 0] += 1
        let countKey = ["saved": "bodies", "too-large": "tooLarge", "over-budget": "overBudget", "lost": "lost", "not-requested": "notRequested"][bodyState] ?? "failed"
        run.files.insert("capture.jsonl")
        if !bodyPath.isEmpty { run.files.insert(bodyPath) }
        run.counts[countKey, default: 0] += 1; captures[captureID] = run
        return (run, entry, bodyPath)
    }
    private func captureValue(_ run: Capture, endURL: String, title: String, ended: Double?) -> NativeRPCValue {
        let dropped = run.counts["lost", default: 0] + run.counts["tooLarge", default: 0] + run.counts["overBudget", default: 0] + run.overflow
        var shortfalls: [String] = []
        if dropped > 0 { shortfalls.append("\(dropped) observations lacked bodies or exceeded the capture bounds.") }
        if run.denied > 0 { shortfalls.append("\(run.denied) observations were excluded by origin/profile grants.") }
        if run.visibility != "explicit-fetch" { shortfalls.append("WebKit resource timing is partial metadata; full traffic and response bodies are not exposed.") }
        let empty = run.counts["entries", default: 0] == 0
        var value = NativeRPCValue.object(run.counts.keys.sorted().map { .init($0, .number(Double(run.counts[$0]!))) })
        value = value.merging(.object([.init("dir", .string(run.directory.path)), .init("manifest", .string(run.directory.appendingPathComponent("capture.jsonl").path)),
            .init("page", .object([.init("armedUrl", .string(run.startURL)), .init("stoppedUrl", .string(endURL)), .init("title", .string(title))])),
            .init("startedAt", .number(run.started)), .init("endedAt", ended.map(NativeRPCValue.number) ?? .null),
            .init("incomplete", .bool(!shortfalls.isEmpty)), .init("shortfall", .string(shortfalls.joined(separator: " "))),
            .init("empty", .bool(empty)), .init("emptyReason", .string(empty ? "No resources were observed during this capture. Load a page after arming; unobservable traffic is not counted." : "")),
            .init("dropped", .number(Double(run.overflow))), .init("excludedByGrants", .number(Double(run.denied))),
            .init("visibility", .string(run.visibility)), .init("unobserved", .null)]))
        return value
    }
    public func captureSnapshot(_ id: UUID) throws -> NativeRPCValue {
        guard let run = captures[id] else { throw NativeRPCError(code: "capture-closed", message: "This capture is closed.") }
        return captureValue(run, endURL: "", title: "", ended: nil)
    }
    public func stopCapture(_ id: UUID, pageURL: String, title: String, termination: NativeRPCValue = .object([])) async throws -> NativeRPCValue {
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        guard let run = captures[id] else { throw NativeRPCError(code: "capture-closed", message: "There is no capture to stop.") }
        try arrivalWillWrite()
        var value = captureValue(run, endURL: pageURL, title: title, ended: BackendBrowserScrapingIO.now())
        for field in termination.fields ?? [] where ["retiredBecause", "tabClosed", "revoked", "finalMetadataRead"].contains(field.key) {
            value = value.setting(field.key, field.value)
        }
        try BackendBrowserScrapingIO.write(value, to: run.directory.appendingPathComponent("capture-summary.json"), paths: paths)
        captures[id] = nil
        let summary = run.directory.appendingPathComponent("capture-summary.json")
        _ = try await arrivalAuthored(runID: run.id, profile: run.profile, stream: "capture", event: value,
          linked: [summary] + run.files.sorted().map { run.directory.appendingPathComponent($0) },
          sources: [summary] + run.files.sorted().map { run.directory.appendingPathComponent($0) })
        await arrivalB7Notify(run.profile); return value
    }
    public func status(_ profile: String, workers: NativeRPCValue) throws -> NativeRPCValue {
        let captureRoot = try paths.checked(paths.capture(profile)), runFolders = FileManager.default.fileExists(atPath: captureRoot.path)
            ? try FileManager.default.contentsOfDirectory(at: captureRoot, includingPropertiesForKeys: nil) : []
        var capturesValue: NativeRPCValue = .null, recorded = 0.0, bytes = 0.0, dropped = 0.0, open = false, reasons: [String] = []
        for directory in runFolders {
            _ = try paths.checked(directory)
            let summaryURL = directory.appendingPathComponent("capture-summary.json")
            guard let data = try? BackendBrowserScrapingIO.read(summaryURL, maxBytes: 1_048_576), let summary = try? NativeRPCValue.parseJSON(data) else { open = true; continue }
            recorded += summary["entries"].number ?? 0; bytes += summary["bytes"].number ?? 0
            dropped += (summary["lost"].number ?? 0) + (summary["tooLarge"].number ?? 0) + (summary["overBudget"].number ?? 0) + (summary["dropped"].number ?? 0)
            if let reason = summary["shortfall"].string, !reason.isEmpty { reasons.append(reason) }
        }
        if !runFolders.isEmpty {
            capturesValue = .object([.init("recorded", open ? .null : .number(recorded)), .init("bytes", open ? .null : .number(bytes)),
                .init("dropped", open ? .null : .number(dropped)), .init("droppedReason", .string(reasons.joined(separator: " "))), .init("scope", .string("observed WebKit metadata only"))])
        }
        var ledgerEntries: Int? = nil, lastCheck: NativeRPCValue = .null
        for run in try runs(profile) {
            if let rows = try? BackendBrowserScrapingIO.lines(run.appendingPathComponent("ledger.jsonl")) {
                ledgerEntries = (ledgerEntries ?? 0) + Set(rows.compactMap { $0["url"].string }).count
            }
            for check in (try? BackendBrowserScrapingIO.lines(run.appendingPathComponent("coverage.jsonl"))) ?? [] {
                if (check["at"].number ?? 0) > (lastCheck["at"].number ?? 0) { lastCheck = check }
            }
        }
        let batch = batches[profile]
        var assetFacts: NativeRPCValue = .null
        if batch != nil || ledgerEntries != nil {
            assetFacts = .object(["fetched", "upgraded", "fellBack", "skipped"].map { .init($0, batch?[$0].map { .number(Double($0)) } ?? .null) })
                .setting("ledgerEntries", ledgerEntries.map { .number(Double($0)) } ?? .null)
        }
        let rows = workers["workers"].elements ?? []
        return .object([.init("workers", .array(rows.map { row in .object([.init("id", row["profileId"]), .init("profileId", row["profileId"]),
            .init("state", .string(row["busy"].bool == true ? "busy" : "idle")), .init("requests", .null),
            .init("lastAt", (row["lastReleasedAt"].number ?? 0) == 0 ? .null : row["lastReleasedAt"])]) })),
            .init("capture", capturesValue), .init("assets", assetFacts), .init("lastCheck", lastCheck == .null ? .null :
                .object([.init("url", lastCheck["url"]), .init("stated", lastCheck["stated"]), .init("got", lastCheck["captured"]), .init("at", lastCheck["at"])]))])
    }
    public func noteBatch(_ profile: String, tally: NativeRPCValue) async {
        var prior = batches[profile] ?? ["fetched": 0, "upgraded": 0, "fellBack": 0, "skipped": 0]
        for key in prior.keys { prior[key, default: 0] += Int(tally[key].number ?? 0) }
        batches[profile] = prior; await arrivalB7Notify(profile)
    }
    public func clearCapture(_ profile: String) async throws -> NativeRPCValue {
        guard arrivalBinding == nil else { throw BackendArrivalB7Failure.unavailable("scrape.clearOriginalCallerAndScope") }
        _ = try BackendBrowserScrapingPaths.component(profile)
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        guard !captures.values.contains(where: { $0.profile == profile }) else { throw NativeRPCError(code: "capture-active", message: "Stop this profile's active captures before clearing them.") }
        try arrivalWillWrite()
        let root = try paths.checked(paths.capture(profile)); var removed = 0
        if FileManager.default.fileExists(atPath: root.path) {
            for directory in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                _ = try paths.checked(directory); try FileManager.default.removeItem(at: directory); removed += 1
            }
        }
        await arrivalB7Notify(profile)
        return .object([.init("ok", .bool(true)), .init("count", .number(Double(removed))), .init("cleared", .number(Double(removed))),
            .init("message", .string(removed == 0 ? "There was nothing captured for this profile." : "\(removed) capture runs cleared.")), .init("empty", .bool(removed == 0))])
    }
    public func clearLedgers(_ profile: String) async throws -> NativeRPCValue {
        guard arrivalBinding == nil else { throw BackendArrivalB7Failure.unavailable("scrape.clearOriginalCallerAndScope") }
        _ = try BackendBrowserScrapingPaths.component(profile)
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        try arrivalWillWrite()
        var removed = 0
        for run in try runs(profile) {
            let ledger = try paths.checked(run.appendingPathComponent("ledger.jsonl"))
            if FileManager.default.fileExists(atPath: ledger.path) { try FileManager.default.removeItem(at: ledger); removed += 1 }
        }
        batches[profile] = nil; await arrivalB7Notify(profile)
        return .object([.init("ok", .bool(true)), .init("count", .number(Double(removed))), .init("cleared", .number(Double(removed))),
            .init("message", .string(removed == 0 ? "This profile has no ledger to empty." : "\(removed) ledgers emptied. Asset files remain in place.")),
            .init("assetsDeleted", .bool(false)), .init("empty", .bool(removed == 0))])
    }
    public func appendRun(_ runID: String, profile: String, file: String, value: NativeRPCValue) throws {
        guard arrivalBinding == nil else { throw BackendArrivalB7Failure.unavailable("scrape.asyncWriterRequired") }
        guard !sourceWriterBusy else { throw ArrivalBrowserHistoryFailure.busy }
        sourceWriterBusy = true
        defer { leaveSourceWriter() }
        _ = try appendLocalRun(runID, profile: profile, file: file, value: value)
    }
    public func appendRun(_ runID: String, profile: String, file: String, value: NativeRPCValue) async throws {
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        let (directory, destination) = try appendLocalRun(runID, profile: profile, file: file, value: value)
        let asset = value["path"].string.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        _ = try await arrivalAuthored(runID: runID, profile: profile, stream: file == "ledger.jsonl" ? "ledger" : "coverage",
          event: value, linked: [destination] + (asset.map { [$0] } ?? []),
          sources: [destination, directory.appendingPathComponent("profile")])
    }
    private func appendLocalRun(_ runID: String, profile: String, file: String, value: NativeRPCValue) throws -> (URL, URL) {
        guard ["ledger.jsonl", "coverage.jsonl"].contains(file) else { throw BackendBrowserScrapingError.invalid("Unknown run record.") }
        let directory = try ownRunDirectory(runID, profile: profile)
        let destination = directory.appendingPathComponent(file)
        try arrivalWillWrite()
        try BackendBrowserScrapingIO.append(value, to: destination, paths: paths)
        return (directory, destination)
    }
    public func readRun(_ runID: String, profile: String, file: String) throws -> [NativeRPCValue] {
        guard ["ledger.jsonl", "coverage.jsonl"].contains(file) else { throw BackendBrowserScrapingError.invalid("Unknown run record.") }
        let directory = try paths.run(runID)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let owner = try String(contentsOf: paths.checked(directory.appendingPathComponent("profile")), encoding: .utf8)
        guard owner.trimmingCharacters(in: .whitespacesAndNewlines) == profile else { throw BackendBrowserScrapingError.denied("This scraping run belongs to a different profile.") }
        let url = try paths.checked(directory.appendingPathComponent(file))
        return FileManager.default.fileExists(atPath: url.path) ? try BackendBrowserScrapingIO.lines(url) : []
    }
    /// The caller already authorized the page and profile before taking a shot.
    /// Never solve challenges or write a screenshot into another profile.
    public func recordBlock(profile: String, evidence: NativeRPCValue, png: Data?, note: String) async throws -> NativeRPCValue? {
        try await enterSourceWriter()
        defer { leaveSourceWriter() }
        let now = BackendBrowserScrapingIO.now()
        guard now - (blockAt[profile] ?? 0) >= 60_000 else { return nil }
        guard let verdict = Self.blockVerdict(evidence) else { return nil }
        let root = try paths.blocks(profile), id = UUID().uuidString
        try arrivalWillWrite()
        let sidecar = try paths.checked(root.appendingPathComponent(id + ".json"), createParent: true)
        var picture = "", failure = note
        if let png {
            guard png.count <= 32 * 1_024 * 1_024 else { throw BackendBrowserScrapingError.invalid("Block screenshot exceeds 32 MiB.") }
            let destination = try paths.checked(root.appendingPathComponent(id + ".png"), createParent: true)
            try png.write(to: destination, options: .withoutOverwriting); picture = destination.path
        } else if failure.isEmpty { failure = "WebKit could not take a screenshot." }
        let value = NativeRPCValue.object([.init("at", .number(now)), .init("path", .string(picture)), .init("sidecar", .string(sidecar.path)),
            .init("evidence", evidence), .init("verdict", verdict), .init("note", .string(failure))])
        try BackendBrowserScrapingIO.write(value, to: sidecar, paths: paths)
        try BackendBrowserScrapingIO.append(value, to: root.appendingPathComponent("blocks.jsonl"), paths: paths)
        blockAt[profile] = now
        let log = root.appendingPathComponent("blocks.jsonl")
        let pictureURLs = picture.isEmpty ? [] : [URL(fileURLWithPath: picture)]
        _ = try await arrivalAuthored(runID: id, profile: profile, stream: "block", event: value,
          linked: [sidecar] + pictureURLs, sources: [sidecar, log] + pictureURLs)
        await arrivalB7Notify(profile); return value
    }
    public static func blockVerdict(_ evidence: NativeRPCValue) -> NativeRPCValue? {
        let status = Int(evidence["httpStatus"].number ?? 0), url = ((evidence["finalUrl"].string ?? "") + " " + (evidence["requestedUrl"].string ?? "")).lowercased()
        let text = (evidence["text"].string ?? "").lowercased()
        let markers = ["verify you are human", "are you a robot", "unusual traffic", "rate limit exceeded", "access denied", "checking your browser", "enable javascript and cookies to continue", "select all squares", "was made by a human", "i am not a robot", "complete the following challenge"]
        let urlMarkers = ["/cdn-cgi/challenge-platform/", "__cf_chl", "challenges.cloudflare.com", "/_incapsula_resource", "/_sec/cp_challenge", "geo.captcha-delivery.com", "/px/captcha", "/distil_r_captcha", "/recaptcha/api2/"]
        let reason: String?
        if !evidence["failed"].isNullish, let code = evidence["failed"]["code"].number, code != 0 {
            reason = "Navigation failed: " + (evidence["failed"]["description"].string ?? String(Int(code)))
        }
        else if [401, 403, 407, 429, 451, 503].contains(status) { reason = "HTTP \(status)" }
        else if let marker = urlMarkers.first(where: { url.contains($0) }) { reason = "Challenge URL contains \(marker)." }
        else if (evidence["textLength"].number ?? Double(text.count)) <= 2_000,
                let marker = markers.first(where: { text.contains($0) }) { reason = "Page text contains \(marker)." }
        else { reason = nil }
        return reason.map { .object([.init("blocked", .bool(true)), .init("signals", .array([.string($0)])), .init("reason", .string($0)), .init("source", .string("observed-page"))]) }
    }
    public func blocks(_ profile: String, limit: Int, since: Double) throws -> NativeRPCValue {
        let rows = try blockRecords(profile)
        return .object([.init("blocks", .array(Array(rows.filter { ($0["at"].number ?? 0) >= since }.sorted { ($0["at"].number ?? 0) > ($1["at"].number ?? 0) }.prefix(max(1, min(limit, 200))))))])
    }
    /// Facades must authorize the profile and each record's page origin before
    /// exposing these private sidecars. Unassigned legacy-root rows are absent.
    public func blockRecords(_ profile: String) throws -> [NativeRPCValue] {
        let file = try paths.checked(paths.blocks(profile).appendingPathComponent("blocks.jsonl"))
        return FileManager.default.fileExists(atPath: file.path) ? try BackendBrowserScrapingIO.lines(file) : []
    }
}

extension BackendBrowserScrapingStore {
  /// These ports bind the already authenticated account, secret keeper and registered file owner.
  /// They are deliberately required: constructing the legacy store performs no Arrival IO.
  public struct ArrivalBinding: Sendable {
    public let id: UUID
    public let subject: String
    public let deviceID: String
    public let keyEpoch: Int
    public let authority: BackendArrivalW5Browser.Authority
    public let seal: @Sendable (Data) async throws -> BackendArrivalKeys.Sealed
    public let open: @Sendable (BackendArrivalKeys.Sealed) async throws -> Data
    public let partitions: @Sendable (BackendArrivalB10Scope?) throws -> [String?]
    public let project: @Sendable (String, String) throws -> String?
    public let link: @Sendable (URL, String?) async throws -> ArrivalFile
    public let delivered: @Sendable (ArrivalFile) async throws -> Bool
    /// Re-resolve the original RPC/grant, choices and expected head inside this owner's commit.
    /// This must use the retained serving authority, never caller-supplied grant assertions.
    public let finalCheck: @Sendable (ArrivalEntry?, BackendArrivalB10Scope?) throws -> Void
    public let computerName: @Sendable (String) async throws -> String

    public init(id: UUID = UUID(), subject: String, deviceID: String, keyEpoch: Int,
      authority: BackendArrivalW5Browser.Authority,
      seal: @escaping @Sendable (Data) async throws -> BackendArrivalKeys.Sealed,
      open: @escaping @Sendable (BackendArrivalKeys.Sealed) async throws -> Data,
      partitions: @escaping @Sendable (BackendArrivalB10Scope?) throws -> [String?],
      project: @escaping @Sendable (String, String) throws -> String?,
      link: @escaping @Sendable (URL, String?) async throws -> ArrivalFile,
      delivered: @escaping @Sendable (ArrivalFile) async throws -> Bool,
      finalCheck: @escaping @Sendable (ArrivalEntry?, BackendArrivalB10Scope?) throws -> Void,
      computerName: @escaping @Sendable (String) async throws -> String) {
      self.id = id; self.subject = subject; self.deviceID = deviceID; self.keyEpoch = keyEpoch
      self.authority = authority; self.seal = seal; self.open = open; self.partitions = partitions
      self.project = project; self.link = link; self.delivered = delivered; self.finalCheck = finalCheck
      self.computerName = computerName
    }
  }

  /// The file identity and receipt come from its registered owner, never from a filename.
  /// The receipt is serialized as fields because ArrivalPlacementReceipt is a runtime capability.
  public struct ArrivalFile: Codable, Equatable, Sendable {
    public let entry: ArrivalEntry
    public let receiptRecord: String
    public let receiptVersion: String
    public let receiptHash: String
    public let receiptNormalizedHash: String?
    public init(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original, receipt: ArrivalPlacementReceipt) throws {
      try entry.validate()
      try ArrivalBrowserHistoryRecords.receipt(receipt, entry: entry)
      guard entry.removed == nil, entry.path != nil else { throw BackendArrivalB7Failure.invalidContent }
      self.entry = entry; self.original = original; receiptRecord = receipt.recordId; receiptVersion = receipt.versionId
      receiptHash = receipt.rawSha256; receiptNormalizedHash = receipt.normalizedSha256
      try validate(project: entry.projectId)
    }
    public var receipt: ArrivalPlacementReceipt {
      .init(recordId: receiptRecord, versionId: receiptVersion, rawSha256: receiptHash,
        normalizedSha256: receiptNormalizedHash)
    }
    public let original: ArrivalPinnedRangeStage.Original
    fileprivate func validate(project: String?) throws {
      try entry.validate()
      try ArrivalBrowserHistoryRecords.receipt(receipt, entry: entry)
      guard entry.projectId == project, entry.path != nil, entry.removed == nil,
        !original.sourceId.isEmpty, !original.originalId.isEmpty,
        original.rawBytes == entry.rawBytes.value,
        original.rawSha256 == entry.rawSha256, original.storageClass == entry.storageClass,
        original.keyEpoch == entry.keyEpoch else {
        throw BackendArrivalB7Failure.invalidContent
      }
    }
  }

  private struct ArchiveValue: Codable, Equatable, Sendable {
    let profileID: String
    let runID: String
    let stream: String
    let event: CloudValue
    let links: [ArrivalFile]
    let priorOriginalsKnown: Bool
  }
  private struct Version: Codable, Sendable {
    let entry: ArrivalEntry
    let readable: CloudValue
    var keptUntil: Int64?
    var publication: ArrivalIndexAnswer? = nil
    var proofs = BackendArrivalB7Originals()
  }
  private struct Action: Codable, Equatable, Sendable {
    var pending: BackendArrivalW8Delete.PendingPublication
    var held: BackendArrivalKeys.Sealed
    let expectedKeys: [String]
    let heads: [String: String]
    var items: [CloudDeleteItem]
    let actor: CloudDeleteActor
    var accepted: ArrivalIndexPublished?
    var keptUntil: Int64?
    var received = false
  }
  private struct RemovalReceipt: Codable, Sendable {
    let entry: ArrivalEntry
    let generation: ArrivalCounter
    let committedAt: Int64
  }
  /// Metadata belongs to this loose-file store; raw bytes stay in the retained secret/content
  /// owners. This envelope is not a second raw archive, scheduler or account graph.
  private struct Owner: Codable, Sendable {
    let subject: String
    let project: String?
    var coverageEpoch: String? = nil
    var versions: [Version] = []
    var heads: [String: String] = [:]
    var removals: [String: ArrivalEntry] = [:]
    var marks: [String: CloudDeleteMark] = [:]
    var actions: [Action] = []
    var received: [ArrivalEntry] = []
    var removalReceipts: [RemovalReceipt] = []
    var sources: [String: String] = [:]
    var recordSources: [String: [String]] = [:]
    var pendingFiles: [FileRemoval] = []
  }
  private struct FileRemoval: Codable, Equatable, Sendable {
    let relative: String
    let digest: String
    let rows: [String]?
    let resultDigest: String?
  }
  private struct Cut: Sendable {
    var owner: Owner
    let disk: Data?
    let epoch: String
  }
  private struct Observation: Sendable {
    let binding: UUID
    let projects: Set<String?>
    let continuation: AsyncThrowingStream<String, Error>.Continuation
  }

  /// Called only by the enabled/entitled production assembly. It installs references, no scan.
  @discardableResult
  public func arrivalBind(_ binding: ArrivalBinding) throws -> UUID {
    try CloudArrivalWire.uuid(binding.subject)
    try CloudArrivalWire.uuid(binding.deviceID)
    guard binding.keyEpoch > 0, arrivalBinding == nil else { throw BackendArrivalB7Failure.retired }
    try binding.authority.lifetime.check()
    arrivalBinding = binding
    arrivalToken = binding.id
    arrivalWriterFence = CloudArrivalWriteLifetime()
    arrivalKeeper = ArrivalKeeperView(owner: self, bindingID: binding.id)
    return binding.id
  }

  public func arrivalHistory(content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalB7HistoryOwner {
    let binding = try requireArrival()
    guard binding.authority.lifetime === lifetime else { throw BackendArrivalB7Failure.retired }
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    let ranges = ArrivalContent(content)
    arrivalContent = ranges
    return arrivalOwner(binding: binding, content: ranges, scope: nil)
  }

  private nonisolated func arrivalOwner(binding: ArrivalBinding, content: ArrivalContent,
    scope: BackendArrivalB10Scope?) -> BackendArrivalB7HistoryOwner {
    BackendArrivalB7HistoryOwner(categories: [.scrape], inventory: {
      try await self.arrivalInventory(binding: binding, content: content, scope: scope)
    }, filesVerified: { record in
      try await self.arrivalFiles(record, binding: binding, content: content, scope: scope)
    }, mergeRetaining: { restoration in
      try await self.arrivalMerge(restoration.entry, binding: binding, content: content, scope: scope)
    }, verify: { restoration in
      try await self.arrivalVerify(restoration.entry, binding: binding, content: content, scope: scope)
    }, removal: { _ in
      throw BackendArrivalB7Failure.unavailable("scrape.manualRemovalOutsideJoin")
    }, changes: {
      try await self.arrivalObserve(binding: binding, scope: scope)
    }).withArrivalScope { selected in
      guard selected.subject == binding.subject else { throw BackendArrivalB7Failure.retired }
      // Selection is resolved before constructing any inventory callback, and again on each use.
      _ = try Self.selected(binding, scope: selected)
      return self.arrivalOwner(binding: binding, content: content, scope: selected)
    }
  }

  private func requireArrival(_ id: UUID? = nil) throws -> ArrivalBinding {
    guard let binding = arrivalBinding, arrivalToken == binding.id,
      id == nil || id == binding.id else { throw BackendArrivalB7Failure.unavailable("scrape.authenticatedBinding") }
    try binding.authority.lifetime.check()
    try Task.checkCancellation()
    return binding
  }
  private static func selected(_ binding: ArrivalBinding, scope: BackendArrivalB10Scope?) throws -> [String?] {
    if let scope {
      guard scope.subject == binding.subject else { throw BackendArrivalB7Failure.retired }
      // There is no folder/provider partition in these run records. Refuse before owner IO.
      guard scope.folders == nil, scope.providers == nil else {
        throw BackendArrivalB7Failure.unavailable("scrape.folderOrProviderPartition")
      }
    }
    let partitions = try binding.partitions(scope)
    guard Set(partitions).count == partitions.count else { throw BackendArrivalB7Failure.damagedOwner }
    if scope?.projects != nil, partitions.isEmpty { throw BackendArrivalB7Failure.unavailable("scrape.noOwnedPartitionInScope") }
    for project in partitions {
      if let project { try CloudArrivalWire.stableId(project) }
      if let allowed = scope?.projects {
        guard let project, allowed.contains(project) else { throw BackendArrivalB7Failure.invalidContent }
      }
    }
    return partitions
  }
  private func ownerFile(_ project: String?) throws -> URL {
    let component = project.map { "project-" + CloudSyncBytes.hash(Data($0.utf8)) } ?? "account"
    return try paths.checked(paths.dataRoot.appendingPathComponent("scrape/arrival/" + component + ".json"))
  }
  private func readableRoot() throws {
    _ = try paths.checked(paths.dataRoot)
    try BackendBrowserScrapingPaths.rejectSymlinks(paths.dataRoot)
    let attrs = try FileManager.default.attributesOfItem(atPath: paths.dataRoot.path)
    guard attrs[.type] as? FileAttributeType == .typeDirectory else { throw BackendArrivalB7Failure.damagedOwner }
    let fd = Darwin.open(paths.dataRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    Darwin.close(fd)
  }
  private func pointer(_ project: String?) throws -> Data? {
    let file = try ownerFile(project)
    do { return try Data(contentsOf: file) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain &&
      (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { return nil }
  }
  private func load(_ project: String?, binding: ArrivalBinding, scope: BackendArrivalB10Scope? = nil) async throws -> Cut {
    _ = try requireArrival(binding.id)
    guard try Self.selected(binding, scope: scope).contains(project) else { throw BackendArrivalB7Failure.invalidContent }
    try binding.finalCheck(nil, scope)
    try readableRoot()
    let epoch = try sourceEpoch()
    guard let disk = try pointer(project) else {
      return .init(owner: Owner(subject: binding.subject, project: project), disk: nil, epoch: epoch)
    }
    let reference = try JSONDecoder().decode(BackendArrivalKeys.Sealed.self, from: disk)
    let bytes = try await binding.open(reference)
    _ = try requireArrival(binding.id)
    try binding.finalCheck(nil, scope)
    guard reference.rawBytes == Int64(bytes.count), reference.rawSha256 == CloudSyncBytes.hash(bytes),
      try pointer(project) == disk, try sourceEpoch() == epoch else { throw BackendArrivalB7Failure.staleRevision }
    var owner = try JSONDecoder().decode(Owner.self, from: bytes)
    guard owner.subject == binding.subject, owner.project == project else { throw BackendArrivalB7Failure.retired }
    var seen: Set<String> = []
    for version in owner.versions {
      let record = try Self.archive(version.entry)
      guard record.projectId == project, version.entry.removed == nil,
        version.readable == CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)),
        seen.insert(Self.versionKey(version.entry)).inserted else { throw BackendArrivalB7Failure.damagedOwner }
    }
    for (record, version) in owner.heads {
      guard owner.versions.contains(where: { $0.entry.recordId == record && $0.entry.versionId == version }) else {
        throw BackendArrivalB7Failure.damagedOwner
      }
    }
    for action in owner.actions { try action.pending.validate() }
    // Completed recipes can be forgotten on the next real write. A read never opens Bin bytes.
    owner.pendingFiles.removeAll { removal in
      guard let file = try? sourceURL(removal.relative) else { return false }
      if let result = removal.resultDigest { return (try? BackendBrowserScrapingIO.fingerprint(file).digest) == result }
      return !FileManager.default.fileExists(atPath: file.path)
    }
    return .init(owner: owner, disk: disk, epoch: epoch)
  }

  private func save(_ cut: Cut, binding: ArrivalBinding, scope: BackendArrivalB10Scope?,
    expected: ArrivalEntry? = nil, expectedEntries: [ArrivalEntry] = [], lease: BackendArrivalW8Delete.Lease? = nil) async throws {
    let bytes = try JSONEncoder().encode(cut.owner)
    let sealed = try await binding.seal(bytes)
    guard sealed.rawBytes == Int64(bytes.count), sealed.rawSha256 == CloudSyncBytes.hash(bytes),
      try await binding.open(sealed) == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    let pointerBytes = try JSONEncoder().encode(sealed)
    let destination = try ownerFile(cut.owner.project)
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    let commit = {
      try self.atomicOwnerWrite(pointerBytes, to: destination, expected: cut.disk, removals: cut.owner.pendingFiles) {
        _ = try self.requireArrival(binding.id)
        try self.readableRoot()
        guard try Self.selected(binding, scope: scope).contains(cut.owner.project),
          try self.pointer(cut.owner.project) == cut.disk, try self.sourceEpoch() == cut.epoch else {
          throw BackendArrivalB7Failure.staleRevision
        }
        try BackendArrivalW3Keys.ownerMutationCheck?()
        try binding.finalCheck(expected, scope)
        for (relative, fingerprint) in cut.owner.sources {
          let file = try self.sourceURL(relative)
          if FileManager.default.fileExists(atPath: file.path) {
            let measured = try BackendBrowserScrapingIO.fingerprint(file).digest
            let recipe = cut.owner.pendingFiles.first { $0.relative == relative }
            guard measured == fingerprint || measured == recipe?.digest else { throw BackendArrivalB7Failure.staleRevision }
          }
        }
        if let expected { try lease?.require([expected]) }
        try lease?.require(expectedEntries)
        for entry in expectedEntries { try binding.finalCheck(entry, scope) }
      }
    }
    // The actor is the actual store writer. A nonblocking cross-process reservation protects
    // its CAS too; neither this reservation nor an authority lock is held across an await.
    guard let fence = arrivalWriterFence else { throw CancellationError() }
    guard lease == nil || lease?.account === binding.authority.lifetime else { throw CancellationError() }
    if let lease {
      try BackendArrivalW3Keys.$keeperLease.withValue(lease) {
        try BackendArrivalW3Keys.$additionalOwnerFences.withValue(BackendArrivalW3Keys.additionalOwnerFences + [fence]) {
          try BackendArrivalW3Keys.withCurrentOwnerMutation(commit)
        }
      }
    } else {
      // The browser authority already deduplicates its actual S15 account/attachment pair.
      // Do not wrap it in a second keeper lease over those same lifetimes.
      try binding.authority.withMutation {
        try fence.withMutation {
          try commit()
        }
      }
    }
    guard let back = try pointer(cut.owner.project), back == pointerBytes,
      try await binding.open(JSONDecoder().decode(BackendArrivalKeys.Sealed.self, from: back)) == bytes else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
    _ = try requireArrival(binding.id)
  }
  private func atomicOwnerWrite(_ bytes: Data, to destination: URL, expected: Data?, removals: [FileRemoval],
    finalCheck: () throws -> Void = {}) throws {
    _ = try paths.checked(destination, createParent: true)
    let reservation = try paths.checked(paths.dataRoot.appendingPathComponent("scrape/writer.lock"), createParent: true)
    let fd = Darwin.open(reservation.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ArrivalBrowserHistoryFailure.busy }
    defer { flock(fd, LOCK_UN) }
    try finalCheck()
    let actual: Data?
    do { actual = try Data(contentsOf: destination) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain &&
      (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { actual = nil }
    guard actual == expected else { throw BackendArrivalB7Failure.staleRevision }
    let temporary = destination.deletingLastPathComponent().appendingPathComponent("stage-" + UUID().uuidString)
    var installed = false
    defer { if !installed { try? FileManager.default.removeItem(at: temporary) } }
    let temporaryFD = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
    guard temporaryFD >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    let handle = FileHandle(fileDescriptor: temporaryFD, closeOnDealloc: true)
    do { try handle.write(contentsOf: bytes); try handle.synchronize(); try handle.close() }
    catch { try? handle.close(); throw error }
    guard Darwin.rename(temporary.path, destination.path) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
    installed = true
    // The directory entry for the retained envelope must be durable before the first removal.
    try synchronizeDirectory(destination.deletingLastPathComponent())
    // The committed envelope pins exact originals before any raw app-owned copy is removed.
    // A crash leaves these recipes durable; the same pending action repairs them idempotently.
    for removal in removals {
      let file = try sourceURL(removal.relative)
      if FileManager.default.fileExists(atPath: file.path) {
        let current = try BackendBrowserScrapingIO.fingerprint(file).digest
        if let rows = removal.rows, let result = removal.resultDigest {
          if current != result {
            guard current == removal.digest else { throw BackendArrivalB7Failure.staleRevision }
            let stage = file.deletingLastPathComponent().appendingPathComponent(".rewrite-" + UUID().uuidString)
            var moved = false
            defer { if !moved { try? FileManager.default.removeItem(at: stage) } }
            guard try filteredLog(file, removing: Set(rows), to: stage) == result else { throw BackendArrivalB7Failure.staleRevision }
            guard Darwin.rename(stage.path, file.path) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
            moved = true
            guard try BackendBrowserScrapingIO.fingerprint(file).digest == result else { throw ArrivalBrowserHistoryFailure.verificationFailed }
          }
        } else {
          guard current == removal.digest else { throw BackendArrivalB7Failure.staleRevision }
          try FileManager.default.removeItem(at: file)
          guard !FileManager.default.fileExists(atPath: file.path) else { throw BackendArrivalB7Failure.damagedOwner }
        }
        let parent = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
        let synced = Darwin.fsync(parent)
        Darwin.close(parent)
        guard synced == 0 else { throw BackendArrivalB7Failure.damagedOwner }
      }
    }
    let directory = Darwin.open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(directory) }
    guard Darwin.fsync(directory) == 0, try Data(contentsOf: destination) == bytes else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
  }

  private static func archive(_ entry: ArrivalEntry) throws -> BackendArrivalHistory.Record {
    let record = try BackendArrivalHistory.record(entry)
    guard record.category == .scrape else { throw BackendArrivalB7Failure.invalidContent }
    let value = try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value))
    _ = try BackendBrowserScrapingPaths.component(value.profileID)
    _ = try BackendBrowserScrapingPaths.component(value.runID)
    guard record.id == ArrivalBrowserHistoryRecords.identity(["scrape", value.profileID, value.runID, value.stream]),
      ["ledger", "coverage", "capture", "block"].contains(value.stream),
      record.files == value.links.map(\.entry.recordId), Set(record.files).count == record.files.count else {
      throw BackendArrivalB7Failure.invalidContent
    }
    for link in value.links { try link.validate(project: record.projectId) }
    return record
  }
  private static func links(_ record: BackendArrivalHistory.Record) throws -> [ArrivalFile] {
    try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value)).links
  }
  private func arrivalFiles(_ record: BackendArrivalHistory.Record, binding: ArrivalBinding,
    content: ArrivalContent, scope: BackendArrivalB10Scope?) async throws -> Bool {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    _ = try requireArrival(binding.id)
    guard record.category == .scrape, try Self.selected(binding, scope: scope).contains(record.projectId) else {
      throw BackendArrivalB7Failure.invalidContent
    }
    try await binding.authority.check()
    try binding.finalCheck(nil, scope)
    let links = try Self.links(record)
    guard links.map(\.entry.recordId) == record.files else { return false }
    for link in links {
      try link.validate(project: record.projectId)
      try binding.finalCheck(nil, scope)
      guard try await binding.delivered(link) else { return false }
      let original = link.original
      var offset: Int64 = 0, digest = SHA256()
      while offset < original.rawBytes {
        try binding.finalCheck(nil, scope)
        let part = try await content.read(original, offset, CloudArrivalBundle.readBufferBytes)
        guard !part.isEmpty, part.count <= CloudArrivalBundle.readBufferBytes,
          Int64(part.count) <= original.rawBytes - offset else { return false }
        _ = try requireArrival(binding.id)
        try binding.finalCheck(nil, scope)
        digest.update(data: part); offset += Int64(part.count)
      }
      guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == original.rawSha256 else { return false }
    }
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    try binding.finalCheck(nil, scope)
    return true
  }

  /// Only an actual writer calls this with the run ID and source observation it just committed.
  /// Legacy rows are never admitted by parsing a directory name or reconstructing an old author.
  private func arrivalAuthored(runID: String, profile: String, stream: String,
    event: NativeRPCValue, linked: [URL] = [], sources: [URL] = []) async throws -> ArrivalEntry? {
    guard let binding = arrivalBinding else { return nil }
    _ = try requireArrival(binding.id)
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    let project = try binding.project(profile, runID)
    defer { arrivalNotify(project) }
    var sourcePrints: [String: String] = [:]
    for source in sources {
      try synchronizeSource(source)
      sourcePrints[String(source.path.dropFirst(paths.dataRoot.path.count + 1))] = try BackendBrowserScrapingIO.fingerprint(source).digest
    }
    var cut = try await load(project, binding: binding)
    let identity = ArrivalBrowserHistoryRecords.identity(["scrape", profile, runID, stream])
    let recordID = BackendArrivalHistory.Record(category: .scrape, id: identity, projectId: project, value: CloudValue(.null)).recordId
    guard cut.owner.marks[recordID] == nil, cut.owner.removals[recordID] == nil else {
      throw ArrivalBrowserHistoryFailure.localCopySuppressed
    }
    var files: [ArrivalFile] = []
    for url in linked {
      let file = try await binding.link(url, project)
      try file.validate(project: project)
      let measured = try BackendBrowserScrapingIO.fingerprint(url)
      guard measured.bytes == file.entry.rawBytes.value, String(measured.digest.dropFirst(7)) == file.entry.rawSha256 else {
        throw ArrivalBrowserHistoryFailure.verificationFailed
      }
      if stream == "ledger", event["path"].string == url.path, let expected = event["digest"].string {
        guard expected == measured.digest, event["bytes"].number == Double(measured.bytes) else {
          throw ArrivalBrowserHistoryFailure.verificationFailed
        }
      }
      guard try await binding.delivered(file) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      files.append(file)
    }
    let priorVersions = cut.owner.versions.filter { $0.entry.recordId == recordID }
    var priorOriginalsKnown = true
    if let previous = priorVersions.last {
      priorOriginalsKnown = try JSONDecoder().decode(ArchiveValue.self,
        from: CloudSyncCanonical.encode(Self.archive(previous.entry).value)).priorOriginalsKnown
    } else if ["ledger", "coverage"].contains(stream),
      let source = sources.first(where: { $0.lastPathComponent == stream + ".jsonl" }) {
      let bytes = try BackendBrowserScrapingIO.fingerprint(source).bytes
      priorOriginalsKnown = bytes == Int64(try event.encodedJSON().count + 1)
    }
    let value = ArchiveValue(profileID: profile, runID: runID, stream: stream, event: CloudValue(event),
      links: files, priorOriginalsKnown: priorOriginalsKnown)
    let record = BackendArrivalHistory.Record(category: .scrape, id: identity, projectId: project,
      value: try ArrivalBrowserHistoryRecords.value(value), files: files.map(\.entry.recordId))
    if let current = cut.owner.versions.last(where: { $0.entry.recordId == record.recordId }),
      try BackendArrivalHistory.record(current.entry) == record { return current.entry }
    let sourceTime = event["at"].number ?? event["endedAt"].number ?? event["startedAt"].number
    guard let sourceTime else { throw BackendArrivalB7Failure.unavailable("scrape.originalObservationTime") }
    guard try CloudSyncCanonical.encode(record).count <= CloudArrivalWire.maximumManifestBytes else {
      throw BackendArrivalB7Failure.unavailable("scrape.bulkLinkedFileManifest")
    }
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(),
      parents: cut.owner.heads[record.recordId].map { [$0] } ?? [],
      deviceId: binding.deviceID, modifiedAt: BackendArrivalB7Originals.sourceStamp(sourceTime), keyEpoch: binding.keyEpoch))
    cut.owner.versions.append(.init(entry: entry,
      readable: CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)), keptUntil: nil))
    cut.owner.heads[entry.recordId] = entry.versionId
    for source in sources {
      _ = try paths.checked(source)
      let fingerprint = try BackendBrowserScrapingIO.fingerprint(source)
      let relative = String(source.path.dropFirst(paths.dataRoot.path.count + 1))
      guard sourcePrints[relative] == fingerprint.digest else { throw BackendArrivalB7Failure.staleRevision }
      cut.owner.sources[relative] = fingerprint.digest
      cut.owner.recordSources[entry.recordId] = Array(Set((cut.owner.recordSources[entry.recordId] ?? []) + [relative])).sorted()
    }
    guard let ranges = arrivalContent else { throw BackendArrivalB7Failure.unavailable("scrape.sharedOriginalContent") }
    let payload = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let retained = try await ranges.retain(entry) { offset, maximum in
      guard offset >= 0, offset <= Int64(payload.count), maximum > 0 else { throw BackendArrivalB7Failure.invalidContent }
      return payload.subdata(in: Int(offset)..<min(payload.count, Int(offset) + maximum))
    }
    try await ranges.register(entry, retained)
    try await save(cut, binding: binding, scope: nil, expected: entry)
    await arrivalB7Notify(profile)
    return entry
  }

  private func arrivalInventory(binding: ArrivalBinding, content: ArrivalContent,
    scope: BackendArrivalB10Scope?) async throws -> BackendArrivalHistory.Inventory {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    _ = try requireArrival(binding.id)
    let partitions = try Self.selected(binding, scope: scope)
    try await binding.authority.check()
    try readableRoot()
    guard captures.isEmpty else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    var entries: [ArrivalEntry] = []
    var cuts: [Cut] = []
    var committedDisks: [(String?, Data?)] = []
    for project in partitions {
      let cut = try await load(project, binding: binding, scope: scope)
      if scope != nil, cut.owner.coverageEpoch != cut.epoch {
        throw BackendArrivalB7Failure.unavailable("scrape.partitionCoverageNotAdmitted")
      }
      cuts.append(cut)
      guard cut.owner.pendingFiles.allSatisfy({ removal in
        guard let file = try? sourceURL(removal.relative) else { return false }
        if let result = removal.resultDigest { return (try? BackendBrowserScrapingIO.fingerprint(file).digest) == result }
        return !FileManager.default.fileExists(atPath: file.path)
      }) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      for version in cut.owner.versions where cut.owner.heads[version.entry.recordId] != nil && cut.owner.marks[version.entry.recordId] == nil {
        let record = try Self.archive(version.entry)
        let provenance = try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value))
        guard provenance.priorOriginalsKnown else {
          throw BackendArrivalB7Failure.unavailable("scrape.legacyOriginalProvenance")
        }
        // Pending publication references never expire from a local clock or a missing source.
        guard try await arrivalFiles(record, binding: binding, content: content, scope: scope) else {
          throw ArrivalBrowserHistoryFailure.verificationFailed
        }
        entries.append(version.entry)
      }
    }
    // A source record without authentic stored admission metadata is unknown, not complete zero.
    // Restricted calls never inspect the account's loose roots to make this determination.
    if scope == nil {
      var sources: [String: String] = [:]
      for cut in cuts {
        for (path, digest) in cut.owner.sources {
          guard sources[path] == nil || sources[path] == digest else { throw BackendArrivalB7Failure.damagedOwner }
          sources[path] = digest
        }
      }
      try arrivalRequireNoUnadmittedRows(sources)
      for var cut in cuts {
        if cut.owner.coverageEpoch != cut.epoch {
          cut.owner.coverageEpoch = cut.epoch
          try await save(cut, binding: binding, scope: nil)
          committedDisks.append((cut.owner.project, try pointer(cut.owner.project)))
        } else { committedDisks.append((cut.owner.project, cut.disk)) }
      }
    } else { committedDisks = cuts.map { ($0.owner.project, $0.disk) } }
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    for cut in cuts {
      guard try sourceEpoch() == cut.epoch else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    }
    for (project, disk) in committedDisks {
      guard try pointer(project) == disk else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    }
    try binding.finalCheck(nil, scope)
    return .init(entries: entries, coverage: [.init(category: .scrape, items: entries.count, complete: true)])
  }

  private func arrivalRequireNoUnadmittedRows(_ sources: [String: String]) throws {
    for name in ["browser-captures", "scrape/runs", "scrape/blocks"] {
      let root = try paths.checked(paths.dataRoot.appendingPathComponent(name))
      let children: [URL]
      do { children = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) }
      catch let error as NSError where error.domain == NSCocoaErrorDomain &&
        (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { continue }
      var queue = children
      while let url = queue.popLast() {
        _ = try paths.checked(url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if attrs[.type] as? FileAttributeType == .typeDirectory {
          let contents = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
          // An unexplained nonempty root or even an unassigned run folder is not complete zero.
          if contents.isEmpty {
            let prefix = String(url.path.dropFirst(paths.dataRoot.path.count + 1)) + "/"
            guard sources.keys.contains(where: { $0.hasPrefix(prefix) }) else {
              throw BackendArrivalB7Failure.unavailable("scrape.legacyOriginalProvenance")
            }
          }
          queue += contents
        } else {
          let relative = String(url.path.dropFirst(paths.dataRoot.path.count + 1))
          guard let expected = sources[relative], try BackendBrowserScrapingIO.fingerprint(url).digest == expected else {
            throw BackendArrivalB7Failure.unavailable("scrape.legacyOriginalProvenanceOrChangedFile")
          }
        }
      }
    }
    // Missing source bytes never remove a retained original or authorize a travelling deletion.
    // Raw history and file receipts above remain readable through their retained owners.
  }

  private func arrivalMerge(_ entry: ArrivalEntry, binding: ArrivalBinding, content: ArrivalContent,
    scope: BackendArrivalB10Scope?) async throws -> ArrivalPlacementReceipt {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    try await enterSourceWriter()
    defer { leaveSourceWriter() }
    let record = try Self.archive(entry)
    guard entry.removed == nil, try Self.selected(binding, scope: scope).contains(record.projectId) else {
      throw BackendArrivalB7Failure.invalidContent
    }
    guard try await arrivalFiles(record, binding: binding, content: content, scope: scope) else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
    var cut = try await load(record.projectId, binding: binding, scope: scope)
    guard cut.owner.marks[entry.recordId] == nil else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    if let removal = cut.owner.removals[entry.recordId], !entry.parents.contains(removal.versionId) {
      throw ArrivalBrowserHistoryFailure.localCopySuppressed
    }
    if let old = cut.owner.versions.first(where: { $0.entry.recordId == entry.recordId && $0.entry.versionId == entry.versionId }) {
      guard old.entry == entry else { throw BackendArrivalB7Failure.staleRevision }
    } else {
      cut.owner.versions.append(.init(entry: entry,
        readable: CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)), keptUntil: nil))
      let current = cut.owner.versions.first { $0.entry.recordId == entry.recordId && $0.entry.versionId == cut.owner.heads[entry.recordId] }
      if let current {
        if try BackendArrivalB9KeeperTransactions.preferred(entry, over: current.entry, known: cut.owner.versions.map(\.entry)) {
          cut.owner.heads[entry.recordId] = entry.versionId
        }
      } else {
        cut.owner.heads[entry.recordId] = entry.versionId
      }
      cut.owner.removals[entry.recordId] = nil
      try await save(cut, binding: binding, scope: scope, expected: entry)
    }
    let raw = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let original = try await content.retain(entry) { offset, maximum in
      guard offset >= 0, offset <= Int64(raw.count), maximum > 0 else { throw BackendArrivalB7Failure.invalidContent }
      return raw.subdata(in: Int(offset)..<min(raw.count, Int(offset) + maximum))
    }
    try await content.register(entry, original)
    guard try await arrivalVerify(entry, binding: binding, content: content, scope: scope) else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
    arrivalNotify(record.projectId)
    await arrivalB7Notify(try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value)).profileID)
    return BackendArrivalB9KeeperTransactions.receipt(entry)
  }
  private func arrivalVerify(_ entry: ArrivalEntry, binding: ArrivalBinding, content: ArrivalContent,
    scope: BackendArrivalB10Scope?) async throws -> Bool {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    let record = try Self.archive(entry)
    guard entry.removed == nil, try Self.selected(binding, scope: scope).contains(record.projectId) else { return false }
    let back = try await load(record.projectId, binding: binding, scope: scope)
    guard back.owner.marks[entry.recordId] == nil,
      let saved = back.owner.versions.first(where: { $0.entry == entry }),
      saved.readable == CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)) else { return false }
    return try await arrivalFiles(record, binding: binding, content: content, scope: scope)
  }
  private func arrivalRemove(_ entry: ArrivalEntry, binding: ArrivalBinding, scope: BackendArrivalB10Scope?,
    verified: (ArrivalCounter, Int64)? = nil, lease suppliedLease: BackendArrivalW8Delete.Lease? = nil) async throws {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    try entry.validate()
    guard entry.kind == BackendArrivalHistory.kind, entry.payloadType == BackendArrivalHistory.payloadType else {
      throw BackendArrivalB7Failure.invalidContent
    }
    try ArrivalBrowserHistoryRecords.removal(entry)
    let removal = try BackendArrivalW8Delete.intent(entry)
    let computer = try await binding.computerName(removal.mac)
    var cut = try await load(entry.projectId, binding: binding, scope: scope)
    let fact = cut.owner.removalReceipts.first { $0.entry == entry }
    let context = verified ?? fact.map { ($0.generation, $0.committedAt) }
    guard let (generation, committedAt) = context, generation.value > 0 else { throw BackendArrivalW8Delete.Failure.invalidHistory }
    let until = try BackendArrivalW8Delete.retentionEnd(committedAt)
    guard fact != nil || cut.owner.versions.contains(where: { $0.entry.recordId == entry.recordId }) || cut.owner.received.contains(entry) else {
      throw BackendArrivalB7Failure.unavailable("scrape.originalRemovalRouting")
    }
    if let fact {
      guard fact.generation == generation, fact.committedAt == committedAt else { throw BackendArrivalW8Delete.Failure.changed }
    }
    let current = cut.owner.versions.first { $0.entry.recordId == entry.recordId && $0.entry.versionId == cut.owner.heads[entry.recordId] }
    if let current {
      let currentWasIncluded = cut.owner.removalReceipts.contains { fact in
        fact.entry.recordId == entry.recordId && fact.entry.removed?.group == removal.group &&
          fact.entry.parents.contains(current.entry.versionId) && fact.generation == generation && fact.committedAt == committedAt
      }
      guard entry.parents.contains(current.entry.versionId) || currentWasIncluded else { throw BackendArrivalB7Failure.staleRevision }
      guard let content = arrivalContent,
        try await arrivalFiles(Self.archive(current.entry), binding: binding, content: content, scope: scope) else {
        throw ArrivalBrowserHistoryFailure.verificationFailed
      }
    }
    if !cut.owner.received.contains(entry) {
      cut.owner.removals[entry.recordId] = entry
      let held = cut.owner.versions.filter { $0.entry.recordId == entry.recordId }
      let raw = try JSONEncoder().encode(held)
      let seal = try await binding.seal(raw)
      guard try await binding.open(seal) == raw else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [entry], intent: removal)
      let earlier = cut.owner.actions.flatMap(\.items).first { $0.id == entry.recordId }
      let item = try current.map { try Self.item($0.entry) } ?? earlier ?? CloudDeleteItem(id: entry.recordId,
        kind: Self.arrivalKeeperRoute, name: "Scrape history", place: entry.recordId)
      let actor = CloudDeleteActor(by: removal.by, mac: removal.mac, macName: computer,
        session: removal.session, agent: removal.agent, at: removal.at, group: removal.group)
      cut.owner.actions.append(.init(pending: pending, held: seal, expectedKeys: held.map { Self.versionKey($0.entry) }.sorted(),
        heads: cut.owner.heads.filter { $0.key == entry.recordId }, items: [item], actor: actor, accepted: nil, keptUntil: until, received: true))
      if removal.scope == .everywhere {
        cut.owner.heads[entry.recordId] = nil
        try queueRawRemoval([entry.recordId], in: &cut.owner)
        cut.owner.versions.removeAll { $0.entry.recordId == entry.recordId }
      } else { cut.owner.marks[entry.recordId] = .init(place: entry.recordId, mark: .onlyOnThisMac, at: committedAt) }
      cut.owner.received.append(entry)
      if fact == nil { cut.owner.removalReceipts.append(.init(entry: entry, generation: generation, committedAt: committedAt)) }
    }
    try await save(cut, binding: binding, scope: scope, expected: entry,
      lease: suppliedLease ?? BackendArrivalB9KeeperTransactions.lease)
    arrivalNotify(entry.projectId)
    await arrivalB7Notify("")
  }

}

extension BackendBrowserScrapingStore {
  /// Injection boundary for the same range owner. Production only constructs this from G05.
  struct ArrivalContent: Sendable {
    let retain: @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    let register: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    init(_ content: BackendArrivalOriginalContent) {
      retain = { try await content.retain(entry: $0, read: $1) }
      read = { try await content.read($0, offset: $1, maximumBytes: $2) }
      register = { try await content.registerAuthored(entry: $0, original: $1) }
    }
    init(retain: @escaping @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data,
      register: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) {
      self.retain = retain; self.read = read; self.register = register
    }
  }
  func arrivalHistory(ranges: ArrivalContent, lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalB7HistoryOwner {
    let binding = try requireArrival()
    guard binding.authority.lifetime === lifetime else { throw BackendArrivalB7Failure.retired }
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    arrivalContent = ranges
    return arrivalOwner(binding: binding, content: ranges, scope: nil)
  }
  private static func versionKey(_ entry: ArrivalEntry) -> String {
    BackendArrivalW8Delete.identity(entry) + "\n" + entry.versionId
  }
  private func arrivalBegin(_ id: UUID) throws {
    _ = try requireArrival(id)
    arrivalInFlight += 1
  }
  private func arrivalEnd() {
    arrivalInFlight -= 1
    if arrivalInFlight == 0 {
      let drainers = arrivalDrainers
      arrivalDrainers.removeAll()
      for drainer in drainers { drainer.resume() }
    }
  }
  /// Detaches only this graph. Shared ranges and real browser capture sessions are not stopped.
  public func arrivalDetach(_ id: UUID) async {
    guard arrivalToken == id else { return }
    arrivalToken = nil
    arrivalWriterFence?.invalidate()
    let owned = arrivalObservers.filter { $0.value.binding == id }
    for (key, observer) in owned {
      observer.continuation.finish(throwing: CancellationError())
      arrivalObservers[key] = nil
    }
    if arrivalInFlight > 0 { await withCheckedContinuation { arrivalDrainers.append($0) } }
    guard arrivalBinding?.id == id else { return }
    arrivalBinding = nil
    arrivalWriterFence = nil
    arrivalContent = nil
    arrivalKeeper = nil
  }
  private func arrivalObserve(binding: ArrivalBinding, scope: BackendArrivalB10Scope?) async throws -> AsyncThrowingStream<String, Error> {
    let projects = try Set(Self.selected(binding, scope: scope))
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    try binding.finalCheck(nil, scope)
    let id = UUID(), pair = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
    arrivalObservers[id] = .init(binding: binding.id, projects: projects, continuation: pair.continuation)
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.arrivalRemoveObservation(id) } }
    return pair.stream
  }
  private func arrivalRemoveObservation(_ id: UUID) { arrivalObservers[id] = nil }
  func arrivalObservationCount() -> Int { arrivalObservers.count }

  public func arrivalEvidence(lifetime: CloudArrivalWriteLifetime) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
    let binding = try requireArrival()
    guard lifetime === binding.authority.lifetime, let ranges = arrivalContent else { throw BackendArrivalB7Failure.retired }
    let projects = try Self.selected(binding, scope: nil)
    let cut: BackendArrivalHistory.Inventory
    do { cut = try await arrivalInventory(binding: binding, content: ranges, scope: nil) }
    catch is CancellationError { throw CancellationError() }
    catch {
      _ = try requireArrival(binding.id)
      return projects.map { project in
        .init(sourceId: Self.evidenceID(project), kind: BackendArrivalHistory.kind, projectId: project,
          coverage: .failed(code: "scrape.incompleteOrUnreadableOwner"))
      }
    }
    return try projects.map { project in
      let root = try ArrivalWholeSetProof.records(cut.entries.filter { $0.projectId == project })
      return .init(sourceId: Self.evidenceID(project), kind: BackendArrivalHistory.kind, projectId: project,
        coverage: .complete(items: root.count, bytes: root.bytes, root: root.root))
    }
  }
  private nonisolated static func evidenceID(_ project: String?) -> String {
    "scrape:" + (project.map { "p" + String($0.utf8.count) + ":" + $0 } ?? "account")
  }

  private static func item(_ entry: ArrivalEntry) throws -> CloudDeleteItem {
    let record = try archive(entry)
    let value = try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value))
    let name = BackendCloudContentsWords.plain(value.event.raw["title"].string) ?? "Scrape history"
    return .init(id: entry.recordId, kind: Self.arrivalKeeperRoute, name: name, place: entry.recordId)
  }
  private func arrivalManualContents(bindingID: UUID) async throws -> [BackendCloudContents.Item] {
    let binding = try requireArrival(bindingID)
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    let partitions = try Self.selected(binding, scope: nil)
    var items: [BackendCloudContents.Item] = []
    for project in partitions {
      let cut = try await load(project, binding: binding)
      for (id, version) in cut.owner.heads {
        guard let head = cut.owner.versions.first(where: { $0.entry.recordId == id && $0.entry.versionId == version }) else {
          throw BackendArrivalB7Failure.damagedOwner
        }
        let old = cut.owner.versions.filter { $0.entry.recordId == id && $0.entry.versionId != version }
        var row = BackendArrivalB9KeeperTransactions.manualItem(try Self.item(head.entry), kind: .other,
          bytes: head.entry.rawBytes.value, at: head.entry.modifiedAt)
        var versions: [BackendCloudContents.Version] = []
        for original in old {
          guard let until = original.keptUntil else { continue }
          let name = try await binding.computerName(original.entry.originDeviceId)
          _ = try requireArrival(binding.id)
          versions.append(.init(id: original.entry.versionId, at: original.entry.modifiedAt,
            device: BackendCloudContentsWords.plain(name) ?? "another device", bytes: original.entry.rawBytes.value, keptUntil: until))
        }
        row.versions = versions
        items.append(row)
      }
    }
    return items
  }
  private func arrivalOpen(_ id: String, version: String?, bindingID: UUID) async throws -> Data? {
    let binding = try requireArrival(bindingID)
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    for project in try Self.selected(binding, scope: nil) {
      let cut = try await load(project, binding: binding)
      let selected = version ?? cut.owner.heads[id]
      if let original = cut.owner.versions.first(where: { $0.entry.recordId == id && $0.entry.versionId == selected }) {
        return try CloudSyncCanonical.encode(CloudValue(.object([
          .init("original", original.entry.payload.raw), .init("readable", original.readable.raw)])))
      }
      for action in cut.owner.actions where action.items.contains(where: { $0.id == id }) {
        let held = try await heldVersions(action, binding: binding)
        if let original = held.last(where: { $0.entry.recordId == id && (version == nil || $0.entry.versionId == version) }) {
          return try CloudSyncCanonical.encode(CloudValue(.object([
            .init("original", original.entry.payload.raw), .init("readable", original.readable.raw)])))
        }
      }
    }
    return nil
  }
  /// The caller's ManualAccess is kept entirely out of Attachment.tools. The existing W8 door
  /// rejects allowBin=false before requesting this capability or any owner history.
  public func arrivalManual(allowBin: Bool) throws -> BackendArrivalComposition.ManualAccess {
    guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
    let binding = try requireArrival()
    return .init(owners: {
      [Self.arrivalKeeperRoute: try await self.keeperView(binding.id)]
    }, contents: { try await self.arrivalManualContents(bindingID: binding.id) },
    open: { try await self.arrivalOpen($0, version: $1, bindingID: binding.id) }, useVersion: { id, version in
      _ = try await self.performBound(binding.id, action: .useVersion(id, version),
        lease: binding.authority.keeperLease, throughBrowser: true)
    })
  }
}

extension BackendBrowserScrapingStore: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
  public nonisolated static let arrivalKeeperRoute = "scrape-history"
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    guard entry.kind == BackendArrivalHistory.kind, entry.payloadType == BackendArrivalHistory.payloadType else { return nil }
    let binding = try requireArrival()
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    let cut = try await load(entry.projectId, binding: binding)
    guard let original = cut.owner.versions.first(where: { $0.entry.recordId == entry.recordId &&
      $0.entry.versionId == cut.owner.heads[entry.recordId] }) else {
      if cut.owner.removalReceipts.contains(where: { $0.entry == entry }) {
        return .init(id: entry.recordId, kind: Self.arrivalKeeperRoute, name: "Scrape history", place: entry.recordId)
      }
      return nil
    }
    return try Self.item(original.entry)
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    let binding = try requireArrival()
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    guard lease.account === binding.authority.lifetime else { throw CancellationError() }
    try lease.check()
    let cut = try await load(entry.projectId, binding: binding)
    return try lease.withMutation {
      _ = try requireArrival(binding.id)
      try lease.require([entry])
      try binding.finalCheck(entry, nil)
      guard try pointer(entry.projectId) == cut.disk else { throw BackendArrivalB7Failure.staleRevision }
      return cut.owner.marks[entry.recordId]
    }
  }

  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try await performKeeper(action, lease: lease, throughBrowser: false)
  }
  private func performKeeper(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease, throughBrowser: Bool) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    let binding = try requireArrival()
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    try await enterSourceWriter()
    defer { leaveSourceWriter() }
    guard lease.account === binding.authority.lifetime else { throw CancellationError() }
    try lease.check()
    try await binding.authority.check()
    let writerLease = throughBrowser ? nil : lease
    switch action {
    case .delete(let items, let entries, let scope, let actor):
      guard !entries.isEmpty, !items.isEmpty,
        Set(items.map(\.id)) == Set(entries.map(\.recordId)), Set(items.map(\.id)).count == items.count,
        actor.mac == binding.deviceID,
        actor.by != .ai || actor.session?.isEmpty == false else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      let prepared = try BackendArrivalW8Delete.publication(entries, scope: scope, actor: actor)
      let pending = BackendArrivalW8Delete.PendingPublication(entries: prepared.entries, intent: prepared.intent)
      let projects = Set(entries.map(\.projectId))
      for project in projects {
        var cut = try await load(project, binding: binding)
        let selected = entries.filter { $0.projectId == project }
        if let old = cut.owner.actions.first(where: { $0.pending == pending }) {
          guard old.expectedKeys == selected.map(Self.versionKey).sorted() else { throw BackendArrivalW8Delete.Failure.changed }
          try await save(cut, binding: binding, scope: nil, expectedEntries: selected, lease: writerLease)
          continue
        }
        for entry in selected {
          guard cut.owner.versions.contains(where: { $0.entry == entry }),
            let item = items.first(where: { $0.id == entry.recordId }),
            BackendCloudDeletePage.key(try Self.item(entry)) == BackendCloudDeletePage.key(item) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
        }
        for id in Set(selected.map(\.recordId)) {
          guard let head = cut.owner.heads[id], selected.contains(where: { $0.recordId == id && $0.versionId == head }) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
        }
        let ids = Set(selected.map(\.recordId))
        let held = cut.owner.versions.filter { ids.contains($0.entry.recordId) }
        let raw = try JSONEncoder().encode(held)
        let seal = try await binding.seal(raw)
        guard try await binding.open(seal) == raw else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        cut.owner.actions.append(.init(pending: pending, held: seal,
          expectedKeys: selected.map(Self.versionKey).sorted(), heads: cut.owner.heads.filter { ids.contains($0.key) }, items: items.filter { item in selected.contains(where: { $0.recordId == item.id }) },
          actor: actor, accepted: nil, keptUntil: nil))
        for entry in selected {
          guard let removal = prepared.entries.first(where: { $0.recordId == entry.recordId && $0.projectId == entry.projectId }) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
          cut.owner.removals[entry.recordId] = removal
          if scope == .everywhere { cut.owner.heads[entry.recordId] = nil }
          else { cut.owner.marks[entry.recordId] = .init(place: entry.recordId, mark: .onlyOnThisMac, at: actor.at) }
        }
        if scope == .everywhere {
          try queueRawRemoval(ids, in: &cut.owner)
          // Bin payloads remain separately sealed and are not opened by current inventory/tools.
          cut.owner.versions.removeAll { ids.contains($0.entry.recordId) }
        }
        try await save(cut, binding: binding, scope: nil, expectedEntries: selected, lease: writerLease)
      }
      for project in try Self.selected(binding, scope: nil) { arrivalNotify(project) }
      await arrivalB7Notify("")
      return .group(.init(id: actor.group, by: actor.by, macName: actor.macName,
        session: actor.session, agent: actor.agent, at: actor.at, items: items))
    case .removeVerified(let entry, let intent, let generation, let committedAt):
      // This exact tuple is supplied by W8 only after its verified catalog/history handoff.
      guard try BackendArrivalW8Delete.intent(entry) == intent else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      try await arrivalRemove(entry, binding: binding, scope: nil, verified: (generation, committedAt), lease: lease)
      return .receipt(BackendArrivalB9KeeperTransactions.receipt(entry))
    case .remove:
      throw BackendArrivalW8Delete.Failure.invalidHistory
    case .recordPublication(let pending, let receipt), .published(let pending, let receipt):
      let isAcknowledgement: Bool
      if case .published = action { isAcknowledgement = true } else { isAcknowledgement = false }
      _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
      if isAcknowledgement { try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt) }
      var matched = false
      for project in Set(pending.entries.map(\.projectId)) {
        var cut = try await load(project, binding: binding)
        guard let index = cut.owner.actions.firstIndex(where: { $0.pending == pending }) else {
          throw BackendArrivalW8Delete.Failure.changed
        }
        matched = true
        guard cut.owner.actions[index].pending.publicationReceipt == nil ||
          cut.owner.actions[index].pending.publicationReceipt == receipt else { throw BackendArrivalW8Delete.Failure.changed }
        cut.owner.actions[index].pending = .init(entries: pending.entries, intent: pending.intent, publicationReceipt: receipt)
        if isAcknowledgement {
          cut.owner.actions[index].accepted = receipt
          cut.owner.actions[index].keptUntil = try BackendArrivalW8Delete.retentionEnd(receipt.committedAt)
        }
        try await save(cut, binding: binding, scope: nil, expectedEntries: pending.entries, lease: writerLease)
      }
      guard matched else { throw BackendArrivalW8Delete.Failure.changed }
      return .done
    case .pending:
      var pending: [BackendArrivalW8Delete.PendingPublication] = []
      for project in try Self.selected(binding, scope: nil) {
        var cut = try await load(project, binding: binding)
        if !cut.owner.pendingFiles.isEmpty {
          try await save(cut, binding: binding, scope: nil, lease: writerLease)
          cut = try await load(project, binding: binding)
          cut.owner.pendingFiles.removeAll()
          try await save(cut, binding: binding, scope: nil, lease: writerLease)
        }
        for action in cut.owner.actions where action.accepted == nil && !action.received {
          if !pending.contains(action.pending) { pending.append(action.pending) }
        }
      }
      return .pending(pending)
    case .notHere:
      var rows: [CloudNotHereItem] = []
      for project in try Self.selected(binding, scope: nil) {
        let cut = try await load(project, binding: binding)
        for mark in cut.owner.marks.values {
          guard let original = cut.owner.versions.first(where: { $0.entry.recordId == mark.place }) else { continue }
          rows.append(.init(item: try Self.item(original.entry), mark: mark.mark, at: mark.at))
        }
      }
      return .marks(rows)
    case .binGroups:
      var groups: [CloudBinGroup] = []
      for project in try Self.selected(binding, scope: nil) {
        let cut = try await load(project, binding: binding)
        for action in cut.owner.actions {
          let actor = action.actor
          groups.append(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
            agent: actor.agent, at: actor.at, items: action.items))
        }
      }
      return .groups(BackendCloudDeletePage.merge(groups))
    case .bringBack(let items, let destination):
      var restored: [CloudDeleteItem] = []
      for project in try Self.selected(binding, scope: nil) {
        var cut = try await load(project, binding: binding)
        let selected = items.filter { cut.owner.marks[$0.id] != nil }
        guard !selected.isEmpty else { continue }
        for item in selected {
          guard (destination == .cloud && cut.owner.marks[item.id]?.mark == .onlyOnThisMac) ||
            (destination == .thisMac && cut.owner.marks[item.id]?.mark == .notOnThisMac) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
          if destination == .cloud, cut.owner.marks[item.id]?.mark == .onlyOnThisMac {
            guard let original = cut.owner.versions.first(where: { $0.entry.recordId == item.id && $0.entry.versionId == cut.owner.heads[item.id] }) else {
              throw BackendArrivalW8Delete.Failure.changed
            }
            let removed = cut.owner.actions.flatMap(\.pending.entries).filter { $0.recordId == item.id }
            let fresh = try restoredEntry(original.entry, latest: removed, binding: binding)
            try await arrivalRequireFiles(fresh, binding: binding)
            try await arrivalRegister(fresh)
            cut.owner.versions.append(.init(entry: fresh, readable: original.readable, keptUntil: nil))
            cut.owner.heads[item.id] = fresh.versionId
          }
          cut.owner.marks[item.id] = nil
          if destination == .cloud { cut.owner.removals[item.id] = nil }
        }
        try await save(cut, binding: binding, scope: nil, lease: writerLease)
        restored += selected
      }
      for project in try Self.selected(binding, scope: nil) { arrivalNotify(project) }
      await arrivalB7Notify("")
      return .items(restored)
    case .putBack(let group):
      try CloudArrivalWire.uuid(group)
      var restored: [CloudDeleteItem] = []
      var found = false
      for project in try Self.selected(binding, scope: nil) {
        var cut = try await load(project, binding: binding)
        let actions = cut.owner.actions.filter { $0.actor.group == group }
        guard !actions.isEmpty else { continue }
        found = true
        var changed = false
        for action in actions {
          let held = try await heldVersions(action, binding: binding)
          for item in action.items where cut.owner.heads[item.id] == nil {
            guard let head = action.heads[item.id],
              let original = held.first(where: { $0.entry.recordId == item.id && $0.entry.versionId == head }) else {
              throw BackendArrivalW8Delete.Failure.changed
            }
            let fresh = try restoredEntry(original.entry, latest: cut.owner.received.filter { $0.recordId == item.id } +
              action.pending.entries.filter { $0.recordId == item.id }, binding: binding)
            try await arrivalRequireFiles(fresh, binding: binding)
            try await arrivalRegister(fresh)
            cut.owner.versions.append(.init(entry: fresh, readable: original.readable, keptUntil: nil))
            cut.owner.heads[item.id] = fresh.versionId
            cut.owner.marks[item.id] = nil
            cut.owner.removals[item.id] = nil
            restored.append(item)
            changed = true
          }
        }
        if changed { try await save(cut, binding: binding, scope: nil, lease: writerLease) }
      }
      guard found else { throw BackendArrivalW8Delete.Failure.changed }
      for project in try Self.selected(binding, scope: nil) { arrivalNotify(project) }
      await arrivalB7Notify("")
      return .items(restored)
    case .restore(let entries, let latest, let group):
      var restored: [ArrivalEntry] = []
      for original in try Self.preferredOriginals(entries) {
        let record = try Self.archive(original)
        guard original.removed == nil else { throw BackendArrivalW8Delete.Failure.invalidHistory }
        let current = latest.filter { $0.recordId == original.recordId && $0.projectId == original.projectId }
        guard !current.contains(where: { $0.removed == nil || $0.removed?.group != group }) else { continue }
        var cut = try await load(record.projectId, binding: binding)
        let fresh = try restoredEntry(original, latest: current, binding: binding)
        // W8 supplies verified retained entries. This is the owner authoring a new inert revision,
        // while retaining the original entry intact; no past author or stamp is reconstructed.
        if !cut.owner.versions.contains(where: { $0.entry == original }) {
          cut.owner.versions.append(.init(entry: original, readable: CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)), keptUntil: nil))
        }
        try await arrivalRequireFiles(fresh, binding: binding)
        try await arrivalRegister(fresh)
        cut.owner.versions.append(.init(entry: fresh, readable: CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)), keptUntil: nil))
        cut.owner.heads[original.recordId] = fresh.versionId
        cut.owner.marks[original.recordId] = nil
        cut.owner.removals[original.recordId] = nil
        try await save(cut, binding: binding, scope: nil, expectedEntries: current + [original], lease: writerLease)
        restored.append(fresh)
      }
      for project in try Self.selected(binding, scope: nil) { arrivalNotify(project) }
      await arrivalB7Notify("")
      return .entries(restored)
    case .useVersion(let id, let version):
      for project in try Self.selected(binding, scope: nil) {
        var cut = try await load(project, binding: binding)
        guard let chosen = cut.owner.versions.first(where: { $0.entry.recordId == id && $0.entry.versionId == version }),
          let current = cut.owner.versions.first(where: { $0.entry.recordId == id && $0.entry.versionId == cut.owner.heads[id] }) else { continue }
        let fresh = try restoredEntry(chosen.entry, latest: [current.entry], binding: binding)
        try await arrivalRequireFiles(fresh, binding: binding)
        try await arrivalRegister(fresh)
        cut.owner.versions.append(.init(entry: fresh, readable: chosen.readable, keptUntil: nil))
        cut.owner.heads[id] = fresh.versionId
        try await save(cut, binding: binding, scope: nil, expected: current.entry, lease: writerLease)
        for project in try Self.selected(binding, scope: nil) { arrivalNotify(project) }
        await arrivalB7Notify("")
        return .done
      }
      throw BackendArrivalW8Delete.Failure.changed
    case .purge(let items):
      let ids = Set(items.map(\.id))
      guard !ids.isEmpty, items.allSatisfy({ $0.kind == Self.arrivalKeeperRoute }) else {
        throw BackendArrivalW8Delete.Failure.invalidAuthority
      }
      for project in try Self.selected(binding, scope: nil) {
        var cut = try await load(project, binding: binding)
        var actions: [Action] = []
        for var retained in cut.owner.actions {
          guard retained.accepted != nil || retained.received,
            retained.items.contains(where: { ids.contains($0.id) }) else { actions.append(retained); continue }
          let keep = retained.items.filter { !ids.contains($0.id) }
          if keep.isEmpty { continue }
          let held = try await heldVersions(retained, binding: binding).filter { version in
            keep.contains(where: { $0.id == version.entry.recordId })
          }
          let raw = try JSONEncoder().encode(held)
          let seal = try await binding.seal(raw)
          guard try await binding.open(seal) == raw else { throw ArrivalBrowserHistoryFailure.verificationFailed }
          retained.held = seal
          retained.items = keep
          actions.append(retained)
        }
        // Current and ordinary versions, unresolved actions and shared raw objects remain.
        cut.owner.actions = actions
        try await save(cut, binding: binding, scope: nil, lease: writerLease)
      }
      return .done
    case .catalog(let entries):
      for entry in entries where entry.kind == BackendArrivalHistory.kind && entry.payloadType == BackendArrivalHistory.payloadType {
        try entry.validate()
      }
      // A naked list is not authenticated publication time or deletion authority.
      return .done
    }
  }
  private func heldVersions(_ action: Action, binding: ArrivalBinding) async throws -> [Version] {
    let bytes = try await binding.open(action.held)
    guard action.held.rawBytes == Int64(bytes.count), action.held.rawSha256 == CloudSyncBytes.hash(bytes) else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
    return try JSONDecoder().decode([Version].self, from: bytes)
  }
  private func restoredEntry(_ original: ArrivalEntry, latest: [ArrivalEntry], binding: ArrivalBinding) throws -> ArrivalEntry {
    let record = try Self.archive(original)
    let parents = Array(Set(latest.map(\.versionId) + [original.versionId])).sorted()
    return try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(), parents: parents,
      deviceId: binding.deviceID, modifiedAt: BackendArrivalB7Originals.sourceStamp(BackendBrowserScrapingIO.now()), keyEpoch: binding.keyEpoch))
  }
  private func sourceURL(_ relative: String) throws -> URL {
    guard ["browser-captures/", "scrape/runs/", "scrape/blocks/"].contains(where: { relative.hasPrefix($0) }),
      !relative.split(separator: "/").contains(".."), !relative.hasPrefix("/"), !relative.contains("\0") else {
      throw BackendArrivalB7Failure.invalidContent
    }
    return try paths.checked(paths.dataRoot.appendingPathComponent(relative))
  }
  private func queueRawRemoval(_ ids: Set<String>, in owner: inout Owner) throws {
    let shared = Set(owner.recordSources.filter { !ids.contains($0.key) && owner.heads[$0.key] != nil }.values.flatMap { $0 })
    for relative in Set(ids.flatMap { owner.recordSources[$0] ?? [] }) {
      guard let hash = owner.sources[relative] else { throw BackendArrivalB7Failure.damagedOwner }
      let file = try sourceURL(relative)
      if shared.contains(relative) {
        // This aggregate is a local lookup projection. Portable file custody is disjoint:
        // each block retains its own exact sidecar and picture, never another block's log.
        guard relative.hasSuffix("/blocks.jsonl") else { continue }
        let rows = try owner.versions.filter { ids.contains($0.entry.recordId) }.map { version in
          let record = try Self.archive(version.entry)
          let archive = try JSONDecoder().decode(ArchiveValue.self, from: CloudSyncCanonical.encode(record.value))
          return CloudSyncBytes.hash(try CloudSyncCanonical.encode(archive.event))
        }
        let result = try filteredLog(file, removing: Set(rows), to: nil)
        owner.pendingFiles.removeAll { $0.relative == relative }
        owner.pendingFiles.append(.init(relative: relative, digest: hash, rows: rows.sorted(), resultDigest: result))
        owner.sources[relative] = result
      } else if !owner.pendingFiles.contains(where: { $0.relative == relative }) {
        owner.pendingFiles.append(.init(relative: relative, digest: hash, rows: nil, resultDigest: nil))
      }
    }
  }
  /// Reads one JSONL record at a time and preserves every surviving source byte. There is no
  /// total file/row-count cap and a malformed row refuses the rewrite instead of being dropped.
  private func filteredLog(_ source: URL, removing: Set<String>, to output: URL?) throws -> String {
    _ = try paths.checked(source)
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    let destination: FileHandle?
    if let output {
      _ = try paths.checked(output)
      let outputFD = Darwin.open(output.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
      guard outputFD >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
      destination = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
    } else { destination = nil }
    defer { try? destination?.close() }
    var pending = Data(), hash = SHA256()
    func consume(_ line: Data, newline: Bool) throws {
      if !line.isEmpty {
        let value = try NativeRPCValue.parseJSON(line)
        if removing.contains(CloudSyncBytes.hash(try CloudSyncCanonical.encode(CloudValue(value)))) { return }
      }
      let bytes = line + (newline ? Data([10]) : Data())
      try destination?.write(contentsOf: bytes)
      hash.update(data: bytes)
    }
    while true {
      try Task.checkCancellation()
      let part = try input.read(upToCount: 64 * 1024) ?? Data()
      if part.isEmpty { break }
      pending.append(part)
      while let end = pending.firstIndex(of: 10) {
        let line = Data(pending[..<end])
        pending.removeSubrange(...end)
        try consume(line, newline: true)
      }
    }
    if !pending.isEmpty { try consume(pending, newline: false) }
    try destination?.synchronize()
    try destination?.close()
    return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
  }

  // The coordinator owns attribution, original RPC and person-only Bin gating. No standalone
  // unscoped legacy mutation is added by adopting the released owner protocols.
  public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) async throws -> CloudBinGroup { throw BackendArrivalW8Delete.Failure.missingWriterLease }
  public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] { throw BackendArrivalW8Delete.Failure.missingWriterLease }
  public func notHere() async throws -> [CloudNotHereItem] { throw BackendArrivalW8Delete.Failure.missingWriterLease }
  public func binGroups() async throws -> [CloudBinGroup] { throw BackendArrivalW8Delete.Failure.manualOnly }
  public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] { throw BackendArrivalW8Delete.Failure.manualOnly }
  public func deleteForGood(_ items: [CloudDeleteItem]) async throws { throw BackendArrivalW8Delete.Failure.manualOnly }
  public func canDeleteEverywhere() async -> Bool {
    do { let binding = try requireArrival(); try await binding.authority.check(); _ = try requireArrival(binding.id); return true }
    catch { return false }
  }
}

extension BackendBrowserScrapingStore {
  private func sourceEpoch() throws -> String {
    let file = try paths.checked(paths.dataRoot.appendingPathComponent("scrape/source-epoch"))
    let data: Data
    do { data = try Data(contentsOf: file) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain &&
      (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { return "unobserved" }
    guard let epoch = String(data: data, encoding: .utf8), UUID(uuidString: epoch) != nil else {
      throw BackendArrivalB7Failure.damagedOwner
    }
    return epoch
  }
  /// A source invalidation token, never a record/version identity or timestamp. Real writers
  /// maintain it even while Cloud is off, so a later activation cannot reuse stale coverage.
  private func arrivalWillWrite() throws {
    let file = try paths.checked(paths.dataRoot.appendingPathComponent("scrape/source-epoch"))
    let expected: Data?
    do { expected = try Data(contentsOf: file) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain &&
      (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError) { expected = nil }
    try atomicOwnerWrite(Data(UUID().uuidString.lowercased().utf8), to: file, expected: expected, removals: [])
  }
  private func arrivalRegister(_ entry: ArrivalEntry) async throws {
    guard let content = arrivalContent else { throw BackendArrivalB7Failure.unavailable("scrape.sharedOriginalContent") }
    let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let original = try await content.retain(entry) { offset, maximum in
      guard offset >= 0, offset <= Int64(bytes.count), maximum > 0 else { throw BackendArrivalB7Failure.invalidContent }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
    try await content.register(entry, original)
  }
  /// The existing catalog callback supplies the receiver's verified account capability. No
  /// caller timestamp, unverified list or current-value recapture can acknowledge an original.
  public func arrivalAccept(_ index: ArrivalVerifiedIndex) async throws {
    let binding = try requireArrival()
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    try await enterSourceWriter()
    defer { leaveSourceWriter() }
    guard index.isForAccount(binding.subject), index.scanComplete,
      let publication = index.publication, let committedAt = publication.committedAt,
      publication.generation == index.generation, publication.inventory == index.inventory else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    for project in try Self.selected(binding, scope: nil) where index.projectId == nil || project == index.projectId {
      var cut = try await load(project, binding: binding)
      for entry in index.entries where entry.projectId == project && entry.removed != nil &&
        entry.kind == BackendArrivalHistory.kind && entry.payloadType == BackendArrivalHistory.payloadType {
        let intent = try BackendArrivalW8Delete.intent(entry)
        if publication.deleteIntent?.group == intent.group,
          cut.owner.versions.contains(where: { $0.entry.recordId == entry.recordId }) || cut.owner.received.contains(entry),
          !cut.owner.removalReceipts.contains(where: { $0.entry == entry }) {
          cut.owner.removalReceipts.append(.init(entry: entry, generation: index.generation, committedAt: committedAt))
        }
      }
      var originals = BackendArrivalB7Originals()
      try originals.bind(subject: binding.subject)
      for version in cut.owner.versions { try originals.remember(version.entry) }
      _ = try originals.accept(index, subject: binding.subject)
      let accepted = originals.all.filter { index.entries.contains($0) }
      let acceptedHeads = Set(accepted.filter { cut.owner.heads[$0.recordId] == $0.versionId }.map(\.recordId))
      for i in cut.owner.versions.indices {
        let previous = cut.owner.versions[i]
        let old = previous.entry
        if let entry = accepted.first(where: { $0.recordId == old.recordId && $0.versionId == old.versionId }) {
          var proofs = previous.proofs
          try proofs.bind(subject: binding.subject)
          try proofs.remember(old)
          _ = try proofs.accept(index, subject: binding.subject)
          let until: Int64?
          if cut.owner.heads[old.recordId] == old.versionId { until = nil }
          else if let kept = previous.keptUntil { until = kept }
          else if acceptedHeads.contains(old.recordId) { until = try BackendArrivalW8Delete.retentionEnd(committedAt) }
          else { until = nil }
          cut.owner.versions[i] = .init(entry: entry, readable: previous.readable, keptUntil: until,
            publication: publication, proofs: proofs)
        }
      }
      // Pending actions have no deadline. Current/raw records are never aged out by this path.
      cut.owner.versions.removeAll { version in
        version.entry.versionId != cut.owner.heads[version.entry.recordId] &&
          version.keptUntil.map { $0 <= committedAt } == true
      }
      cut.owner.actions.removeAll { $0.keptUntil.map { $0 <= committedAt } == true }
      try await save(cut, binding: binding, scope: nil)
    }
  }
}

extension BackendBrowserScrapingStore {
  private func enterSourceWriter() async throws {
    try Task.checkCancellation()
    if !sourceWriterBusy { sourceWriterBusy = true; return }
    await withCheckedContinuation { sourceWriterWaiters.append($0) }
    do { try Task.checkCancellation() }
    catch { leaveSourceWriter(); throw error }
  }
  private func leaveSourceWriter() {
    if sourceWriterWaiters.isEmpty { sourceWriterBusy = false }
    else { sourceWriterWaiters.removeFirst().resume() }
  }
}

extension BackendBrowserScrapingStore {
  private func synchronizeSource(_ source: URL) throws {
    _ = try paths.checked(source)
    let handle = try FileHandle(forWritingTo: source)
    do { try handle.synchronize(); try handle.close() } catch { try? handle.close(); throw error }
    let parent = Darwin.open(source.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(parent) }
    guard Darwin.fsync(parent) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
  }
  private func arrivalRemoveScoped(_ entry: ArrivalEntry, binding: ArrivalBinding,
    scope: BackendArrivalB10Scope?) async throws {
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    try await enterSourceWriter()
    defer { leaveSourceWriter() }
    try await arrivalRemove(entry, binding: binding, scope: scope)
  }
}

extension BackendBrowserScrapingStore {
  private func synchronizeDirectory(_ directory: URL) throws {
    _ = try paths.checked(directory)
    let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(fd) }
    guard Darwin.fsync(fd) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
  }
}

extension BackendBrowserScrapingStore {
  private func arrivalNotify(_ project: String?) {
    for observer in arrivalObservers.values where observer.projects.contains(project) {
      observer.continuation.yield("app-history")
    }
  }
  private func arrivalRequireFiles(_ entry: ArrivalEntry, binding: ArrivalBinding) async throws {
    guard let content = arrivalContent,
      try await arrivalFiles(Self.archive(entry), binding: binding, content: content, scope: nil) else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
  }
}

extension BackendBrowserScrapingStore {
  /// A revocable view of this actor, with no separate state, keeper or authority. Keeping its
  /// object identity stable also preserves W8's same-owner/ambiguous-route checks.
  private final class ArrivalKeeperView: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
    private let readOwner: @Sendable () -> BackendBrowserScrapingStore?
    let bindingID: UUID
    init(owner: BackendBrowserScrapingStore, bindingID: UUID) {
      readOwner = { [weak owner] in owner }
      self.bindingID = bindingID
    }
    private func owner() throws -> BackendBrowserScrapingStore {
      guard let owner = readOwner() else { throw BackendArrivalB7Failure.retired }
      return owner
    }
    func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
      lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
      try await owner().performBound(bindingID, action: action, lease: lease)
    }
    func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
      try await owner().itemBound(bindingID, entry: entry)
    }
    func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
      try await owner().markBound(bindingID, entry: entry, lease: lease)
    }
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) async throws -> CloudBinGroup { throw BackendArrivalW8Delete.Failure.missingWriterLease }
    func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] { throw BackendArrivalW8Delete.Failure.missingWriterLease }
    func notHere() async throws -> [CloudNotHereItem] { throw BackendArrivalW8Delete.Failure.missingWriterLease }
    func binGroups() async throws -> [CloudBinGroup] { throw BackendArrivalW8Delete.Failure.manualOnly }
    func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] { throw BackendArrivalW8Delete.Failure.manualOnly }
    func deleteForGood(_ items: [CloudDeleteItem]) async throws { throw BackendArrivalW8Delete.Failure.manualOnly }
    func canDeleteEverywhere() async -> Bool {
      guard let owner = readOwner() else { return false }
      return await owner.canDeleteBound(bindingID)
    }
  }
  private func keeperView(_ id: UUID) throws -> ArrivalKeeperView {
    _ = try requireArrival(id)
    guard let arrivalKeeper else { throw BackendArrivalB7Failure.retired }
    return arrivalKeeper
  }
  private func performBound(_ id: UUID, action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease, throughBrowser: Bool = false) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    _ = try requireArrival(id)
    return try await performKeeper(action, lease: lease, throughBrowser: throughBrowser)
  }
  private func itemBound(_ id: UUID, entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    _ = try requireArrival(id)
    return try await arrivalW8Item(entry)
  }
  private func markBound(_ id: UUID, entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    _ = try requireArrival(id)
    return try await arrivalW8Mark(entry, lease: lease)
  }
  private func canDeleteBound(_ id: UUID) async -> Bool {
    do { _ = try requireArrival(id); return await canDeleteEverywhere() } catch { return false }
  }
}

extension BackendBrowserScrapingStore {
  /// Internal custody integration, never a tool or Bin reader. The existing raw collector
  /// must union these roots with its other holders before reclaiming any shared ciphertext.
  public func arrivalRetainedReferences(lifetime: CloudArrivalWriteLifetime) async throws -> Set<String> {
    let binding = try requireArrival()
    try arrivalBegin(binding.id)
    defer { arrivalEnd() }
    guard lifetime === binding.authority.lifetime else { throw BackendArrivalB7Failure.retired }
    try await binding.authority.check()
    var references: Set<String> = []
    var cuts: [Cut] = []
    for project in try Self.selected(binding, scope: nil) {
      let cut = try await load(project, binding: binding)
      cuts.append(cut)
      if let disk = cut.disk { references.insert(try JSONDecoder().decode(BackendArrivalKeys.Sealed.self, from: disk).reference) }
      references.formUnion(cut.owner.actions.map(\.held.reference))
    }
    try await binding.authority.check()
    _ = try requireArrival(binding.id)
    for cut in cuts {
      guard try pointer(cut.owner.project) == cut.disk else { throw BackendArrivalB7Failure.staleRevision }
    }
    return references
  }
}

extension BackendBrowserScrapingStore {
  private static func preferredOriginals(_ entries: [ArrivalEntry]) throws -> [ArrivalEntry] {
    var winners: [String: ArrivalEntry] = [:]
    for entry in entries {
      _ = try archive(entry)
      guard entry.removed == nil else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      let key = BackendArrivalW8Delete.identity(entry)
      if let current = winners[key] {
        if try BackendArrivalB9KeeperTransactions.preferred(entry, over: current, known: entries) { winners[key] = entry }
      } else { winners[key] = entry }
    }
    return winners.keys.sorted().compactMap { winners[$0] }
  }
}
