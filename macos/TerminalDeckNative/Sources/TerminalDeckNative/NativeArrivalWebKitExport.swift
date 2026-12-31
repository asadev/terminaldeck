import CryptoKit
import Foundation
import WebKit
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Logical export borrows the actual profile transaction. It never creates a profile store,
/// derives origins from domain names, or keeps a second browser/content registry.
@MainActor
enum NativeArrivalWebKitExport {
  typealias Site = NativeArrivalB7SiteValues
  typealias Emit = @Sendable (Data) async throws -> Void
  typealias Produce = @Sendable (@escaping Emit) async throws -> Void

  enum Reason: String, Codable, Sendable {
    case exactOriginInventoryUnavailable, originUnavailable, originChanged, schemaChanged
    case generatorUnavailable, cloneUnsupported, blobRestoreUnproved, fileRestoreUnproved
    case stringNotRepresentable, readFailed, sourceUnavailable
  }

  struct NotCarried: Error, Equatable, Codable, Sendable {
    /// An exact origin, or an explicitly unresolved site name. Never a fabricated origin.
    let site: String?
    let reason: Reason
    /// Nil means the native API could not determine how many values are missing.
    let values: Int64?
  }

  struct Incomplete: Error, Equatable, Sendable {
    let sites: [NotCarried]
  }

  enum Failure: Error, Equatable, Sendable {
    case unavailable(String), identity, retired, malformed, concurrentRead, readback
  }

  struct Inventory: Sendable {
    let origins: [String]
    let unresolvedSites: [String]
    let exhaustive: Bool

    func validate() throws {
      // Swift String equality normalizes Unicode. Site/schema identities must not do that.
      guard Set(origins.map { Data($0.utf8) }).count == origins.count,
        origins.allSatisfy({ BackendBrowserPasswords.origin($0) == $0 }) else {
        throw Failure.malformed
      }
    }
  }

  /// Public WebKit reports domains/types, not exact origins. Only an actually empty native
  /// site-data cut proves zero; nonempty records must stay unresolved, including inactive sites.
  static func nativeInventory(_ store: WKWebsiteDataStore) async throws -> Inventory {
    let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([
      WKWebsiteDataTypeCookies, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
      WKWebsiteDataTypeScreenTime
    ])
    let records = await store.dataRecords(ofTypes: types)
    try Task.checkCancellation()
    return nativeInventory(unresolvedSites: records.map(\.displayName))
  }

  static func nativeInventory(unresolvedSites: [String]) -> Inventory {
    .init(origins: [], unresolvedSites: Array(Set(unresolvedSites)).sorted(), exhaustive: unresolvedSites.isEmpty)
  }

  struct OriginalIdentity: Sendable {
    let sourceID: String
    let originalID: String
    let keyEpoch: Int
  }

  /// The caller's retained owner supplies admission/original custody, not a fake WebKit source.
  /// `retain` must consume produce to EOF, durably author/adopt the real original in the existing
  /// owner, and use the SAME G05 content instance. The exporter independently reads its bytes.
  /// `inventory` must say nonexhaustive when only history, cookies or dataRecords are available.
  struct Binding: Sendable {
    let browser: NativeCompositionBrowser
    let bridge: NativeBrowserDataBridge
    let content: BackendArrivalOriginalContent
    let authority: BackendArrivalW5Browser.Authority
    let profileID: String
    let revision: String
    let originalIdentity: OriginalIdentity
    let currentRevision: @MainActor @Sendable () throws -> String
    let inventory: @MainActor @Sendable (WKWebsiteDataStore) async throws -> Inventory
    let retain: @MainActor @Sendable (String, String, @escaping Produce) async throws -> ArrivalPinnedRangeStage.Original
    let retainBinary: RetainBinary
    /// Releases only this capture's uncommitted stages; never stops shared account content.
    let abandon: @MainActor @Sendable () async throws -> Void
    let notCarried: @MainActor @Sendable (NotCarried) async throws -> Void
  }

  // A scoped dependency handoff, never a reservation or an authorization on its own.
  // G28 is acquired below even when a caller has installed this value.
  @TaskLocal static var binding: Binding?

  static func capture(profileID: String, bridge: NativeBrowserDataBridge,
    content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> Site.Payload {
    try lifetime.check()
    guard let binding else {
      throw Failure.unavailable("G64.retainedProfileOriginalAndOriginBinding")
    }
    guard binding.bridge === bridge, binding.content === content,
      binding.authority.lifetime === lifetime, binding.profileID == profileID,
      binding.browser.dataBridge === bridge, BackendBrowserProfiles.validID(profileID),
      !binding.revision.isEmpty else { throw Failure.identity }
    try await binding.authority.check()
    guard binding.browser.started else { throw Failure.retired }
    return try await binding.browser.arrivalWithProfileTransaction(profileID: profileID,
      lifetime: lifetime) {
      try await binding.authority.check()
      try binding.checkRevision()
      guard binding.browser.tabs.profile(profileID) != nil else { throw Failure.identity }
      let store = binding.browser.tabs.store(for: profileID)
      guard store.isPersistent else { throw Failure.identity }
      let inventory = try await binding.inventory(store)
      try inventory.validate()
      try await binding.authority.check()
      try binding.checkRevision()
      let reader = Reader(profileID: profileID, revision: binding.revision, inventory: inventory,
        check: {
          try await binding.authority.check()
          try binding.checkRevision()
        }, page: { origin in try await Page.open(store: store, origin: origin) },
        retainBinary: binding.retainBinary, report: binding.notCarried)
      let digest = Digest()
      do {
        let original = try await binding.retain(profileID, binding.revision) { emit in
          let stream = Site.Stream(profileID: profileID, revision: binding.revision,
            frames: AsyncThrowingStream(unfolding: { try await reader.next() }))
          try await Site.encode(stream) { bytes in
            try lifetime.check()
            try await emit(bytes)
            try await digest.append(bytes)
          }
          await digest.finish()
        }
        try await reader.close()
        let expected = try await digest.result()
        try validateOriginal(original, identity: binding.originalIdentity, digest: expected)
        // Reading the persisted ranges, rather than hashing the input again, catches echo-only
        // or truncated custody implementations before an exported payload becomes usable.
        try await verifyRetained(expected: expected) { offset, maximum in
          try await binding.authority.check()
          return try await content.read(original, offset: offset, maximumBytes: maximum)
        }
        // Decoder validation is independent of the page/encoder. Drain it now under G28;
        // returning a lazy decoder alone would defer a corrupt source failure until publication.
        let checked = Site.decode(profileID: profileID, revision: binding.revision,
          read: { offset, maximum in
            try lifetime.check()
            return try await content.read(original, offset: offset, maximumBytes: maximum)
          })
        var completed = false
        for try await frame in checked {
          try await binding.authority.check()
          guard !completed else { throw Failure.readback }
          if case .complete = frame { completed = true }
        }
        guard completed else { throw Failure.readback }
        try binding.authority.withMutation { try binding.checkRevision() }
        return .logical(.init(profileID: profileID, revision: binding.revision,
          frames: Site.decode(profileID: profileID, revision: binding.revision,
            read: { offset, maximum in
              try await binding.authority.check()
              return try await content.read(original, offset: offset, maximumBytes: maximum)
            })))
      } catch {
        var cleanupFailed = false
        do { try await reader.close() } catch { cleanupFailed = true }
        do { try await binding.abandon() } catch { cleanupFailed = true }
        if cleanupFailed { throw Failure.unavailable("G64.captureStageOrPageDrain") }
        throw error
      }
    }
  }

  static func validateOriginal(_ original: ArrivalPinnedRangeStage.Original,
    identity: OriginalIdentity, digest: Digest.Result) throws {
    guard !identity.sourceID.isEmpty, !identity.originalID.isEmpty, identity.keyEpoch >= 1,
      original.sourceId == identity.sourceID, original.originalId == identity.originalID,
      original.storageClass == .secrets, original.keyEpoch == identity.keyEpoch,
      original.rawBytes == digest.bytes,
      original.rawSha256 == digest.hash.map({ String(format: "%02x", $0) }).joined() else {
      throw Failure.identity
    }
  }

  static func verifyRetained(expected: Digest.Result,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws {
    let actual = Digest()
    var offset: Int64 = 0
    while offset < expected.bytes {
      try Task.checkCancellation()
      let bytes = try await read(offset,
        Int(min(Int64(CloudArrivalBundle.readBufferBytes), expected.bytes - offset)))
      guard !bytes.isEmpty, Int64(bytes.count) <= expected.bytes - offset else { throw Failure.readback }
      try await actual.append(bytes)
      offset += Int64(bytes.count)
    }
    guard try await read(offset, 1).isEmpty else { throw Failure.readback }
    await actual.finish()
    guard try await actual.result() == expected else { throw Failure.readback }
  }

  actor Digest {
    struct Result: Equatable, Sendable { let bytes: Int64; let hash: Data }
    private var hash = SHA256()
    private var bytes: Int64 = 0
    private var finished = false
    func append(_ data: Data) throws {
      guard !finished, Int64(data.count) <= Int64.max - bytes else { throw Failure.malformed }
      hash.update(data: data)
      bytes += Int64(data.count)
    }
    func finish() { finished = true }
    func result() throws -> Result {
      guard finished else { throw Failure.readback }
      return .init(bytes: bytes, hash: Data(hash.finalize()))
    }
  }

  struct Binary: Sendable {
    let token: Int
    let bytes: Int64
  }
  typealias ReadBinary = @MainActor @Sendable (Int64, Int) async throws -> Data
  struct RetainedBinary: Sendable {
    let handle: Site.Handle
    /// Reopens the protected original's retained ranges, not the page's live buffer.
    let read: ReadBinary
  }
  typealias RetainBinary = @MainActor @Sendable (Binary, @escaping ReadBinary) async throws -> RetainedBinary

  @MainActor
  protocol PageReading: AnyObject {
    func next() async throws -> NativeRPCValue
    func binary(token: Int, offset: Int64, maximum: Int) async throws -> Data
    func releaseBinaries() async throws
    func close() async throws
  }

  /// Pull based: no producer Task, unbounded continuation buffer, live-tab dependency or size cap.
  /// Each call reads one local pair/schema/index/row. Large binary values use bounded ranges.
  @MainActor
  final class Reader {
    private let profileID: String
    private let revision: String
    private let inventory: Inventory
    private let check: @MainActor @Sendable () async throws -> Void
    private let pageFactory: @MainActor @Sendable (String) async throws -> any PageReading
    private let retainBinary: RetainBinary
    private let report: @MainActor @Sendable (NotCarried) async throws -> Void
    private var index = 0
    private var page: (any PageReading)?
    private var current: String?
    private var problems: [NotCarried] = []
    private var initialized = false
    private var reading = false
    private var ended = false

    init(profileID: String, revision: String, inventory: Inventory,
      check: @escaping @MainActor @Sendable () async throws -> Void,
      page: @escaping @MainActor @Sendable (String) async throws -> any PageReading,
      retainBinary: @escaping RetainBinary,
      report: @escaping @MainActor @Sendable (NotCarried) async throws -> Void) {
      self.profileID = profileID
      self.revision = revision
      self.inventory = inventory
      self.check = check
      pageFactory = page
      self.retainBinary = retainBinary
      self.report = report
    }

    private struct AuthorityFailure: Error { let underlying: any Error }
    private func requireCurrent() async throws {
      guard !ended else { throw CancellationError() }
      try Task.checkCancellation()
      do { try await check() }
      catch is CancellationError { throw CancellationError() }
      catch { throw AuthorityFailure(underlying: error) }
      try Task.checkCancellation()
      guard !ended else { throw CancellationError() }
    }

    private func missing(_ site: String?, _ reason: Reason, values: Int64? = nil) async throws {
      let problem = NotCarried(site: site, reason: reason, values: values)
      problems.append(problem)
      try await report(problem)
    }

    func next() async throws -> Site.Frame? {
      guard !reading else { throw Failure.concurrentRead }
      guard !ended else { return nil }
      reading = true
      defer { reading = false }
      try await requireCurrent()
      if !initialized {
        initialized = true
        try inventory.validate()
        guard BackendBrowserProfiles.validID(profileID), !revision.isEmpty else { throw Failure.identity }
        for site in inventory.unresolvedSites {
          try await missing(site, .exactOriginInventoryUnavailable)
        }
        if !inventory.exhaustive, inventory.unresolvedSites.isEmpty {
          try await missing(nil, .exactOriginInventoryUnavailable)
        }
      }
      while true {
        try await requireCurrent()
        guard let origin = current, let page else {
          if index == inventory.origins.count {
            ended = true
            if !problems.isEmpty { throw Incomplete(sites: problems) }
            return .complete
          }
          let origin = inventory.origins[index]
          index += 1
          do {
            let opened = try await pageFactory(origin)
            self.page = opened
            current = origin
            // Authorization is checked outside the native-open error classification below.
          } catch is CancellationError { throw CancellationError() }
          catch {
            try await closePage()
            try await missing(origin, .originUnavailable)
            continue
          }
          try await requireCurrent()
          return .origin(origin)

        }
        var packetTypeForFailure = ""
        do {
          let packet = try await page.next()
          packetTypeForFailure = packet["type"].string ?? ""
          try await requireCurrent()
          if packet["type"].string == "end" {
            try await closePage()
            return .endOrigin(origin)
          }
          if packet["type"].string == "missing" {
            let reason = Reason(rawValue: packet["reason"].string ?? "") ?? .readFailed
            try await missing(origin, reason, values: packet["row"].bool == true ? 1 : nil)
            try await page.releaseBinaries()
            continue
          }
          let frame = try await decode(packet, origin: origin, page: page)
          try await page.releaseBinaries()
          try await requireCurrent()
          return frame
        } catch is CancellationError { throw CancellationError() }
        catch let authority as AuthorityFailure { throw authority.underlying }
        catch let issue as NotCarried {
          try await missing(origin, issue.reason, values: issue.values)
          if !["row", "local"].contains(packetTypeForFailure) {
            try await closePage()
            return .endOrigin(origin)
          }
          try await page.releaseBinaries()
        } catch let failure as Failure {
          // Custody/authority/transport failures are not permission to skip the rest of a site.
          try await missing(origin, .sourceUnavailable)
          throw failure
        } catch {
          try await closePage()
          try await missing(origin, .readFailed)
          return .endOrigin(origin)
        }
      }
    }

    private func decode(_ packet: NativeRPCValue, origin: String,
      page: any PageReading) async throws -> Site.Frame {
      func text(_ name: String) throws -> String { try units(packet[name], site: origin) }
      func path(_ value: NativeRPCValue) throws -> Site.KeyPath {
        if value == .null { return .none }
        if value["compound"].bool == true {
          return .compound(try value["units"].requireArray("key path").map { try units($0, site: origin) })
        }
        return .string(try units(value["units"], site: origin))
      }
      switch packet["type"].string {
      case "local": return .localStorage(origin: origin, key: try text("key"), value: try text("value"))
      case "database":
        return .database(origin: origin, name: try text("database"), version: UInt64(try integer(packet["version"], maximum: 9_007_199_254_740_991)))
      case "store":
        guard let auto = packet["auto"].bool else { throw Failure.malformed }
        let next: Double?
        if auto {
          guard let value = packet["next"].number, value >= 1,
            value <= 9_007_199_254_740_992, value.rounded() == value else {
            throw NotCarried(site: origin, reason: .generatorUnavailable, values: nil)
          }
          next = value
        } else { next = nil }
        return .store(origin: origin, database: try text("database"), name: try text("store"),
          keyPath: try path(packet["keyPath"]), autoIncrement: auto, nextGeneratedKey: next)
      case "index":
        guard let unique = packet["unique"].bool, let multi = packet["multi"].bool else { throw Failure.malformed }
        return .index(origin: origin, database: try text("database"), store: try text("store"),
          value: .init(name: try text("name"), keyPath: try path(packet["keyPath"]), unique: unique, multiEntry: multi))
      case "row":
        let key = try await key(packet["key"], site: origin, page: page)
        let value = try await value(packet["value"], site: origin, page: page)
        try key.validate()
        try value.validate()
        return .row(origin: origin, database: try text("database"), store: try text("store"), value: .init(key: key, value: value))
      default: throw Failure.malformed
      }
    }

    private func binary(_ value: NativeRPCValue, page: any PageReading) async throws -> Site.Handle {
      let token = try integer(value["token"], maximum: Int64(Int.max))
      let bytes = try integer(value["bytes"], maximum: 9_007_199_254_740_991)
      let descriptor = Binary(token: Int(token), bytes: bytes)
      let sourceRead: ReadBinary = { offset, maximum in
        try await self.requireCurrent()
        guard offset >= 0, offset <= bytes, maximum > 0 else { throw Failure.malformed }
        let count = Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), bytes - offset))
        if count == 0 { return Data() }
        let data = try await page.binary(token: Int(token), offset: offset, maximum: count)
        guard data.count == count else { throw Failure.readback }
        try await self.requireCurrent()
        return data
      }
      let retained = try await retainBinary(descriptor, sourceRead)
      try retained.handle.validate()
      guard retained.handle.bytes == bytes else { throw Failure.readback }
      var offset: Int64 = 0
      var hash = SHA256()
      while offset < bytes {
        try await requireCurrent()
        let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), bytes - offset))
        let original = try await sourceRead(offset, count)
        let actual = try await retained.read(offset, count)
        guard original == actual, actual.count == count else { throw Failure.readback }
        hash.update(data: actual)
        offset += Int64(count)
      }
      guard try await retained.read(bytes, 1).isEmpty,
        hash.finalize().map({ String(format: "%02x", $0) }).joined() == retained.handle.sha256 else {
        throw Failure.readback
      }
      try await requireCurrent()
      return retained.handle
    }

    private func key(_ wire: NativeRPCValue, site: String, page: any PageReading) async throws -> Site.Key {
      switch wire["kind"].string {
      case "number": return .number(try number(wire["value"]))
      case "date": return .date(try number(wire["value"]))
      case "string": return .string(try units(wire["value"], site: site))
      case "binary": return .binary(try await binary(wire, page: page))
      case "array":
        var keys: [Site.Key] = []
        for element in try wire["value"].requireArray("key") { keys.append(try await key(element, site: site, page: page)) }
        return .array(keys)
      default: throw Failure.malformed
      }
    }

    private func value(_ wire: NativeRPCValue, site: String, page: any PageReading) async throws -> Site.Value {
      func atom(_ value: NativeRPCValue) throws -> Site.Atom {
        switch value["kind"].string {
        case "undefined": return .undefined
        case "null": return .null
        case "bool":
          guard let flag = value["value"].bool else { throw Failure.malformed }
          return .bool(flag)
        case "string": return .string(try units(value["value"], site: site))
        case "number": return .number(try value["value"].requireString("number"))
        case "bigint": return .bigint(try value["value"].requireString("bigint"))
        case "ref": return .reference(Int(try integer(value["value"], maximum: Int64(Int.max))))
        default: throw Failure.malformed
        }
      }
      var nodes: [Site.Node] = []
      for node in try wire["nodes"].requireArray("nodes") {
        switch node["kind"].string {
        case "object":
          nodes.append(.object(try node["items"].requireArray("properties").map {
            .init(name: try units($0["name"], site: site), value: try atom($0["value"]))
          }))
        case "array":
          nodes.append(.array(length: Int(try integer(node["length"], maximum: Int64(Int.max))),
            elements: try node["items"].requireArray("elements").map {
              .init(index: Int(try integer($0["index"], maximum: Int64(Int.max))), value: try atom($0["value"]))
            }))
        case "map":
          nodes.append(.map(try node["items"].requireArray("map").map { .init(key: try atom($0["key"]), value: try atom($0["value"])) }))
        case "set": nodes.append(.set(try node["items"].requireArray("set").map(atom)))
        case "date": nodes.append(.date(try node["value"].requireString("date")))
        case "regexp": nodes.append(.regexp(source: try units(node["source"], site: site), flags: try node["flags"].requireString("flags")))
        case "buffer": nodes.append(.buffer(try await binary(node, page: page)))
        case "view":
          nodes.append(.view(kind: try node["name"].requireString("view"),
            buffer: Int(try integer(node["buffer"], maximum: Int64(Int.max))),
            offset: Int(try integer(node["offset"], maximum: Int64(Int.max))),
            length: Int(try integer(node["bytes"], maximum: Int64(Int.max)))))
        case "blob": throw NotCarried(site: site, reason: .blobRestoreUnproved, values: 1)
        case "file": throw NotCarried(site: site, reason: .fileRestoreUnproved, values: 1)
        default: throw NotCarried(site: site, reason: .cloneUnsupported, values: 1)
        }
      }
      return .init(root: try atom(wire["root"]), nodes: nodes)
    }

    private func closePage() async throws {
      let old = page
      page = nil
      current = nil
      try await old?.close()
    }
    func close() async throws {
      ended = true
      try await closePage()
    }
  }

  /// The frozen String model cannot hold an unpaired UTF-16 surrogate. Refuse loss rather
  /// than Foundation's replacement-character repair; g22 needs a lossless code-unit model.
  nonisolated static func units(_ value: NativeRPCValue, site: String) throws -> String {
    let raw = try value.requireArray("UTF-16")
    let units = try raw.map { UInt16(try integer($0, maximum: 65_535)) }
    let result = String(decoding: units, as: UTF16.self)
    guard Array(result.utf16) == units else {
      throw NotCarried(site: site, reason: .stringNotRepresentable, values: nil)
    }
    return result
  }
  nonisolated static func integer(_ value: NativeRPCValue, maximum: Int64) throws -> Int64 {
    guard let number = value.number, number >= 0, number.rounded() == number,
      number < 9_223_372_036_854_775_808, number <= Double(maximum) else { throw Failure.malformed }
    return Int64(number)
  }
  static func number(_ value: NativeRPCValue) throws -> Double {
    let text = try value.requireString("number")
    switch text {
    case "Infinity": return .infinity
    case "-Infinity": return -.infinity
    case "NaN": return .nan
    case "-0": return -0.0
    default:
      guard let number = Double(text), number.isFinite else { throw Failure.malformed }
      return number
    }
  }
}

private extension NativeArrivalWebKitExport.Binding {
  @MainActor func checkRevision() throws {
    guard browser.started, try currentRevision() == revision else {
      throw NativeArrivalWebKitExport.Failure.retired
    }
  }
}

extension NativeArrivalWebKitExport {
  /// A blank simulated response at the exact origin avoids executing a site's own scripts or
  /// fetching its live page. This uses the supplied persistent store, never .default() or a new
  /// UUID store. Persistent-store/SW exclusion still needs the signed-app G28 proof.
  @MainActor
  final class Page: NSObject, PageReading, WKNavigationDelegate {
    private let origin: String
    private let view: WKWebView
    private var navigation: CheckedContinuation<Void, any Error>?
    private var closed = false
    private var loaded = false
    private var drainTask: Task<Void, any Error>?
    private let world = WKContentWorld.world(name: "arrival-logical-export")

    private init(store: WKWebsiteDataStore, origin: String) throws {
      guard BackendBrowserPasswords.origin(origin) == origin else { throw Failure.identity }
      self.origin = origin
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = store
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      configuration.userContentController = WKUserContentController()
      view = WKWebView(frame: .zero, configuration: configuration)
      super.init()
      view.navigationDelegate = self
    }

    static func open(store: WKWebsiteDataStore, origin: String) async throws -> Page {
      let page = try Page(store: store, origin: origin)
      do {
        try await page.load()
        let response = try await page.command("start")
        guard response["origin"].string == origin else { throw Failure.identity }
        return page
      } catch {
        do { try await page.close() }
        catch { throw Failure.unavailable("G64.openPageDrain") }
        throw error
      }
    }

    private func load() async throws {
      guard let url = URL(string: origin + "/") else { throw Failure.identity }
      try await withTaskCancellationHandler {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { continuation in
          navigation = continuation
          view.loadSimulatedRequest(URLRequest(url: url), responseHTML:
            "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; script-src 'none'; worker-src 'none'; connect-src 'none'\"><title></title>")
        }
        try Task.checkCancellation()
      } onCancel: {
        Task { @MainActor in self.cancelNavigation() }
      }
    }

    private func cancelNavigation() {
      view.stopLoading()
      finishNavigation(CancellationError())
    }
    private func finishNavigation(_ error: (any Error)?) {
      guard let waiting = navigation else { return }
      navigation = nil
      if let error { waiting.resume(throwing: error) }
      else { loaded = true; waiting.resume() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishNavigation(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finishNavigation(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finishNavigation(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finishNavigation(Failure.unavailable("G64.webProcess")) }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
      let allowed = !closed && !loaded && action.targetFrame?.isMainFrame == true
        && action.request.url?.absoluteString == origin + "/"
      decisionHandler(allowed ? .allow : .cancel)
    }

    private func command(_ operation: String, extra: [String: Any] = [:], cleanup: Bool = false) async throws -> NativeRPCValue {
      guard !closed else { throw Failure.retired }
      if !cleanup { try Task.checkCancellation() }
      var args = extra
      args["operation"] = operation
      args["origin"] = origin
      let result: Any?
      if cleanup {
        result = try await view.callAsyncJavaScript(Self.script, arguments: ["request": args], in: nil, contentWorld: world)
      } else {
        result = try await withTaskCancellationHandler {
          try await view.callAsyncJavaScript(Self.script, arguments: ["request": args], in: nil, contentWorld: world)
        } onCancel: {
          Task { @MainActor in self.beginDrain() }
        }
      }
      guard let text = result as? String, let bytes = text.data(using: .utf8) else { throw Failure.malformed }
      // No application-imposed JSON byte ceiling; binary payloads never use this path.
      // Idle load (31 Dec): a page's saved text comes as one number per letter; it is read away from the main thread.
      let value = try await Task.detached(priority: .utility) {
        try NativeRPCValue.fromFoundation(JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]))
      }.value
      if !cleanup { try Task.checkCancellation() }
      guard value["error"].bool != true else {
        throw NotCarried(site: origin, reason: Reason(rawValue: value["reason"].string ?? "") ?? .readFailed, values: nil)
      }
      return value
    }
    func next() async throws -> NativeRPCValue { try await command("next") }
    func binary(token: Int, offset: Int64, maximum: Int) async throws -> Data {
      guard maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes,
        offset >= 0, offset <= 9_007_199_254_740_991 else { throw Failure.malformed }
      let packet = try await command("binary", extra: ["token": token, "offset": offset, "maximum": maximum])
      let values = try packet["bytes"].requireArray("binary range")
      guard values.count == maximum else { throw Failure.readback }
      return Data(try values.map { UInt8(try integer($0, maximum: 255)) })
    }
    func releaseBinaries() async throws { _ = try await command("release") }
    private func beginDrain() {
      guard loaded, drainTask == nil, !closed else { return }
      drainTask = Task { _ = try await self.command("close", cleanup: true) }
    }
    func close() async throws {
      guard !closed else { return }
      // Cleanup must still run after task/account cancellation. It only aborts this page's own
      // temporary generator transaction and closes this page's own database connections.
      defer {
        closed = true
        cancelNavigation()
        view.navigationDelegate = nil
        drainTask = nil
      }
      beginDrain()
      try await drainTask?.value
    }

    // Fresh implementation of the supported logical APIs, informed by g0's observed facts.
    // It is private to an isolated content world in an owned blank page; no RPC/script escape.
    static let script = #"""
const key = '__arrivalLogicalReader';
if (!globalThis[key]) {
  const u = s => Array.from({length:s.length}, (_,i) => s.charCodeAt(i));
  const num = n => Object.is(n,-0) ? '-0' : String(n);
  const kp = p => p === null ? null : ({compound:Array.isArray(p), units:Array.isArray(p) ? p.map(u) : u(p)});
  const pending = new Set(), connections = new Set(), opening = new Set();
  let ranges = [], iterator, stopped = false, changed = false;
  const requestValue = r => new Promise((resolve,reject) => {
    r.onsuccess = () => resolve(r.result);
    r.onerror = () => reject(r.error);
  });
  async function database(name, version) {
    return await new Promise((resolve,reject) => {
      const r = indexedDB.open(name, version);
      let finished, refused = false;
      const drained = new Promise(ok => { finished = ok; });
      opening.add(drained);
      const settle = () => { opening.delete(drained); finished(); };
      r.onupgradeneeded = () => { refused = true; r.transaction.abort(); reject({arrival:'schemaChanged'}); };
      r.onblocked = () => { refused = true; reject({arrival:'schemaChanged'}); };
      r.onerror = () => { settle(); reject({arrival:'readFailed'}); };
      r.onsuccess = () => {
        const db = r.result;
        settle();
        if (stopped || refused) { db.close(); reject({arrival:'readFailed'}); return; }
        connections.add(db);
        db.onversionchange = () => { changed = true; db.close(); };
        resolve(db);
      };
    });
  }
  async function readonly(db, store, perform) {
    const tx = db.transaction(store, 'readonly');
    pending.add(tx);
    let result;
    const done = new Promise((resolve,reject) => {
      tx.oncomplete = () => { pending.delete(tx); resolve(result); };
      tx.onabort = () => { pending.delete(tx); reject({arrival:'readFailed'}); };
      tx.onerror = () => {};
    });
    try { result = await perform(tx.objectStore(store)); }
    catch (e) { try { tx.abort(); } catch (_) {} await done.catch(()=>{}); throw e; }
    return await done;
  }
  // The request changes the generator only in an aborted transaction. Its success callback
  // aborts synchronously; waiting until a later await could commit an accidental inserted row.
  async function generator(db, store) {
    return await new Promise((resolve,reject) => {
      const tx = db.transaction(store, 'readwrite');
      pending.add(tx);
      let generated, succeeded = false;
      tx.onabort = () => {
        pending.delete(tx);
        if (succeeded && typeof generated === 'number') resolve(generated);
        else reject({arrival:'generatorUnavailable'});
      };
      tx.oncomplete = () => { pending.delete(tx); reject({arrival:'generatorUnavailable'}); };
      tx.onerror = () => {};
      try {
        const r = tx.objectStore(store).add({});
        r.onsuccess = () => { generated = r.result; succeeded = true; tx.abort(); };
        r.onerror = e => { e.preventDefault(); tx.abort(); };
      } catch (_) { tx.abort(); }
    });
  }
  function range(value) {
    const token = ranges.length;
    ranges.push(value);
    return {token, bytes:value.byteLength};
  }
  function typedKey(value) {
    if (typeof value === 'number') return {kind:'number',value:num(value)};
    if (typeof value === 'string') return {kind:'string',value:u(value)};
    if (value instanceof Date) return {kind:'date',value:num(value.getTime())};
    if (value instanceof ArrayBuffer) return {kind:'binary',...range(value)};
    if (ArrayBuffer.isView(value)) {
      return {kind:'binary',...range(value.buffer.slice(value.byteOffset,value.byteOffset+value.byteLength))};
    }
    if (Array.isArray(value)) return {kind:'array',value:value.map(typedKey)};
    throw {arrival:'cloneUnsupported'};
  }
  function clone(value) {
    const nodes = [], seen = new Map();
    function atom(v) {
      if (v === undefined) return {kind:'undefined'};
      if (v === null) return {kind:'null'};
      switch (typeof v) {
      case 'boolean': return {kind:'bool',value:v};
      case 'number': return {kind:'number',value:num(v)};
      case 'bigint': return {kind:'bigint',value:String(v)};
      case 'string': return {kind:'string',value:u(v)};
      }
      if (seen.has(v)) return {kind:'ref',value:seen.get(v)};
      const id = nodes.length;
      seen.set(v,id);
      nodes.push(null);
      let n;
      const tag = Object.prototype.toString.call(v);
      if (tag === '[object Date]') n = {kind:'date',value:num(v.getTime())};
      else if (tag === '[object RegExp]') n = {kind:'regexp',source:u(v.source),flags:v.flags};
      else if (tag === '[object ArrayBuffer]') {
        if (v.resizable) throw {arrival:'cloneUnsupported'};
        n = {kind:'buffer',...range(v)};
      } else if (ArrayBuffer.isView(v)) {
        const buffer = atom(v.buffer);
        n = {kind:'view',name:tag.slice(8,-1),buffer:buffer.value,offset:v.byteOffset,bytes:v.byteLength};
      } else if (tag === '[object File]') throw {arrival:'fileRestoreUnproved'};
      else if (tag === '[object Blob]') throw {arrival:'blobRestoreUnproved'};
      else if (tag === '[object Map]') n = {kind:'map',items:Array.from(v, ([k,w])=>({key:atom(k),value:atom(w)}))};
      else if (tag === '[object Set]') n = {kind:'set',items:Array.from(v,atom)};
      else if (Array.isArray(v)) {
        const names = Object.keys(v);
        if (names.some(k => !/^(0|[1-9][0-9]*)$/.test(k) || Number(k) >= v.length)) throw {arrival:'cloneUnsupported'};
        n = {kind:'array',length:v.length,items:names.map(k=>({index:Number(k),value:atom(v[k])}))};
      } else if (tag === '[object Object]') {
        n = {kind:'object',items:Object.keys(v).map(k=>({name:u(k),value:atom(v[k])}))};
      } else throw {arrival:'cloneUnsupported'};
      nodes[id] = n;
      return {kind:'ref',value:id};
    }
    const root = atom(value);
    return {root,nodes};
  }
  const sameInventory = (a,b) => JSON.stringify(a.map(x=>[u(x.name),x.version]).sort()) === JSON.stringify(b.map(x=>[u(x.name),x.version]).sort());
  async function* exportOrigin() {
    if (typeof indexedDB.databases !== 'function') throw {arrival:'schemaChanged'};
    const before = await indexedDB.databases();
    if (before.some(x=>typeof x.name !== 'string' || !Number.isSafeInteger(x.version) || x.version < 1)) throw {arrival:'schemaChanged'};
    const local = [];
    for (let i=0;i<localStorage.length;i++) {
      const k = localStorage.key(i);
      if (k === null) throw {arrival:'readFailed'};
      local.push(k);
    }
    for (const k of local) {
      const v = localStorage.getItem(k);
      if (v === null) throw {arrival:'readFailed'};
      yield {type:'local',key:u(k),value:u(v)};
    }
    for (const meta of before.sort((a,b)=>a.name<b.name?-1:a.name>b.name?1:0)) {
      if (stopped || changed) throw {arrival:'schemaChanged'};
      const db = await database(meta.name, meta.version);
      try {
        const name = u(db.name);
        yield {type:'database',database:name,version:db.version};
        for (const store of Array.from(db.objectStoreNames)) {
          let schema = await readonly(db,store, async s => ({keyPath:kp(s.keyPath), auto:s.autoIncrement,
            indexes:Array.from(s.indexNames, n => { const i=s.index(n); return {type:'index',database:name,store:u(store),name:u(n),keyPath:kp(i.keyPath),unique:i.unique,multi:i.multiEntry}; })}));
          let next = null;
          if (schema.auto) {
            try { next = await generator(db,store); }
            catch (_) { yield {type:'missing',reason:'generatorUnavailable',row:false}; continue; }
          }
          yield {type:'store',database:name,store:u(store),keyPath:schema.keyPath,auto:schema.auto,next};
          for (const i of schema.indexes) yield i;
          let after, first = true;
          while (true) {
            if (stopped || changed) throw {arrival:'schemaChanged'};
            const row = await readonly(db, store, async s => {
              const cursor = await requestValue(s.openCursor(first ? undefined : IDBKeyRange.lowerBound(after,true)));
              return cursor ? {key:cursor.primaryKey,value:cursor.value} : null;
            });
            if (row === null) break;
            after = row.key; first = false;
            try { yield {type:'row',database:name,store:u(store),key:typedKey(row.key),value:clone(row.value)}; }
            catch (e) { ranges = []; yield {type:'missing',reason:e.arrival || 'cloneUnsupported',row:true}; }
          }
        }
      } finally { db.close(); connections.delete(db); }
    }
    if (changed || !sameInventory(before,await indexedDB.databases())) throw {arrival:'schemaChanged'};
    if (local.length !== localStorage.length || local.some(k=>localStorage.getItem(k) === null)) throw {arrival:'readFailed'};
  }
  globalThis[key] = {
    async run(r) {
      if (r.operation === 'close') {
        stopped = true;
        const aborted = [];
        for (const tx of pending) {
          aborted.push(new Promise(resolve => { tx.addEventListener('abort',resolve,{once:true}); tx.addEventListener('complete',resolve,{once:true}); }));
          try { tx.abort(); } catch (_) {}
        }
        for (const db of connections) db.close();
        await Promise.all(aborted);
        // IDBOpenDBRequest has no public cancel operation. A blocked open must settle and
        // close, even after its export promise rejects, before G28 may release this page.
        await Promise.all(Array.from(opening));
        connections.clear(); ranges = [];
        if (iterator) await iterator.return();
        return {closed:true};
      }
      if (stopped) throw {arrival:'readFailed'};
      if (r.operation === 'start') {
        if (iterator) throw {arrival:'readFailed'};
        iterator = exportOrigin();
        return {origin:location.origin};
      }
      if (r.operation === 'release') { ranges = []; return {released:true}; }
      if (r.operation === 'binary') {
        const b = ranges[r.token];
        if (!(b instanceof ArrayBuffer) || !Number.isSafeInteger(r.offset) || !Number.isSafeInteger(r.maximum) || r.offset<0 || r.maximum<1 || r.offset+r.maximum>b.byteLength) throw {arrival:'readFailed'};
        return {bytes:Array.from(new Uint8Array(b,r.offset,r.maximum))};
      }
      if (r.operation !== 'next' || !iterator) throw {arrival:'readFailed'};
      const step = await iterator.next();
      return step.done ? {type:'end'} : step.value;
    }
  };
}
try {
  if (location.origin !== request.origin) return JSON.stringify({error:true,reason:'originChanged'});
  return JSON.stringify(await globalThis[key].run(request));
} catch (e) {
  // Exception text can contain a key/value. Only fixed reason codes cross the native boundary.
  const allowed = ['originChanged','schemaChanged','generatorUnavailable','cloneUnsupported','blobRestoreUnproved','fileRestoreUnproved','readFailed'];
  return JSON.stringify({error:true,reason:allowed.includes(e?.arrival) ? e.arrival : 'readFailed'});
}
"""#
  }
}
