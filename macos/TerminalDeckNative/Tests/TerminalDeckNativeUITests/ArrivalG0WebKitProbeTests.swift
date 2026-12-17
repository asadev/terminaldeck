import Foundation
import Network
import Testing
import WebKit

// Written fixtures only. These tests are intentionally not part of the scratch
// program invocation. Every WebKit store is ephemeral and every origin loopback.
@Suite(.serialized)
@MainActor
final class ArrivalG0WebKitProbeTests {
  private enum Failure: Error { case source, server, navigation, result, evidence }

  // Read the instrument's actual codec rather than maintain a second codec that
  // could agree with itself while the standalone probe silently loses data.
  private static func script() throws -> String {
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { root.deleteLastPathComponent() }
    let source = try String(contentsOf: root.appendingPathComponent("Scratch/ArrivalG0WebKitProbe/Probe.swift"), encoding: .utf8)
    guard let start = source.range(of: "static let javaScript = #\"\"\"\n"),
      let end = source.range(of: "\n\"\"\"#", range: start.upperBound..<source.endIndex) else { throw Failure.source }
    return String(source[start.upperBound..<end.lowerBound])
  }

  @MainActor
  private final class HTTP {
    let listener: NWListener
    private var ready: CheckedContinuation<Void, Error>?
    private(set) var origin = ""

    init() throws {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      listener = try NWListener(using: parameters)
      listener.newConnectionHandler = { connection in
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, error in
          guard error == nil else { connection.cancel(); return }
          let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 15\r\nConnection: close\r\n\r\n<!doctype html>"
          connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
      }
    }

    func start() async throws {
      try await withCheckedThrowingContinuation { continuation in
        ready = continuation
        listener.stateUpdateHandler = { [weak self] state in
          MainActor.assumeIsolated {
            guard let self, let pending = self.ready else { return }
            switch state {
            case .ready:
              self.ready = nil
              guard let port = self.listener.port else { pending.resume(throwing: Failure.server); return }
              self.origin = "http://127.0.0.1:\(port.rawValue)"
              pending.resume()
            case .failed, .cancelled:
              self.ready = nil
              pending.resume(throwing: Failure.server)
            default: break
            }
          }
        }
        listener.start(queue: .main)
      }
    }
    func close() { listener.cancel() }
  }

  @MainActor
  private final class Page: NSObject, WKNavigationDelegate {
    let view: WKWebView
    private var pending: CheckedContinuation<Void, Error>?
    private let allowed: Set<String>

    init(store: WKWebsiteDataStore, origins: [String]) throws {
      guard !store.isPersistent, store.identifier == nil else { throw Failure.result }
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = store
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      view = WKWebView(frame: .zero, configuration: configuration)
      allowed = Set(origins)
      super.init()
      view.navigationDelegate = self
    }
    func load(_ origin: String) async throws {
      guard allowed.contains(origin), let url = URL(string: origin + "/") else { throw Failure.navigation }
      try await withCheckedThrowingContinuation { continuation in
        pending = continuation
        view.load(URLRequest(url: url))
      }
    }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
      guard let url = action.request.url, let host = url.host, let port = url.port,
        url.scheme == "http", url.path == "/", allowed.contains("http://\(host):\(port)") else {
        decisionHandler(.cancel)
        return
      }
      decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(Failure.navigation) }
    private func finish(_ error: Error?) {
      guard let continuation = pending else { return }
      pending = nil
      if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }
    func run(_ operation: String, payload: String = "") async throws -> String {
      let value = try await view.callAsyncJavaScript(ArrivalG0WebKitProbeTests.script(),
        arguments: ["args": ["operation": operation, "payload": payload]], in: nil, contentWorld: .page)
      guard let text = value as? String else { throw Failure.result }
      return text
    }
    func close() {
      view.stopLoading()
      finish(Failure.navigation)
      view.navigationDelegate = nil
    }
  }

  @MainActor
  private struct Fixture {
    let servers: [HTTP]
    let store: WKWebsiteDataStore
    let page: Page
    var origins: [String] { servers.map(\.origin) }
    static func make(seed: Bool = true) async throws -> Fixture {
      let a = try HTTP(), b = try HTTP()
      try await a.start()
      do { try await b.start() } catch { a.close(); throw error }
      let store = WKWebsiteDataStore.nonPersistent()
      let page = try Page(store: store, origins: [a.origin,b.origin])
      let fixture = Fixture(servers: [a,b], store: store, page: page)
      if seed {
        do {
          for origin in fixture.origins { try await page.load(origin); _ = try await page.run("seed") }
        } catch { fixture.close(); throw error }
      }
      return fixture
    }
    func close() { page.close(); for server in servers { server.close() } }
  }

  private static func inactiveStore() async throws -> (store: WKWebsiteDataStore, servers: [HTTP], expected: [String]) {
    let a = try HTTP(), b = try HTTP()
    try await a.start()
    do { try await b.start() } catch { a.close(); throw error }
    let store = WKWebsiteDataStore.nonPersistent()
    var page: Page? = try Page(store: store, origins: [a.origin,b.origin])
    var expected: [String] = []
    do {
      for origin in [a.origin,b.origin] {
        guard let active = page else { throw Failure.result }
        try await active.load(origin)
        _ = try await active.run("seed")
        expected.append(try await active.run("storage"))
      }
      page?.close()
      page = nil
      return (store,[a,b],expected)
    } catch {
      page?.close()
      a.close()
      b.close()
      throw error
    }
  }

  private static func object(_ text: String) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { throw Failure.result }
    return value
  }

  @Test func freshStoreIsEphemeralAndNeverShowsAWindow() async throws {
    let fixture = try await Fixture.make(seed: false)
    defer { fixture.close() }
    #expect(!fixture.store.isPersistent)
    #expect(fixture.store.identifier == nil)
    #expect(fixture.page.view.window == nil)
    #expect(fixture.page.view.configuration.websiteDataStore === fixture.store)
    #expect(Set(fixture.origins).count == 2)
  }

  @Test func twoOriginsHaveDifferentExactLocalStorageValues() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    var rows: [String] = []
    for origin in fixture.origins {
      try await fixture.page.load(origin)
      let values = try await fixture.page.run("storage")
      #expect(!values.isEmpty)
      rows.append(values)
    }
    #expect(rows[0] != rows[1])
  }

  // Six expanded cases, one declared method; counts never include helper loops.
  @Test(arguments: ["schema", "typed-keys", "clone-graph", "blob-file", "nonfinite", "localstorage-utf16"])
  func logicalSubsetRoundTripsAndReopens(_ portion: String) async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    let target = WKWebsiteDataStore.nonPersistent()
    let writer = try Page(store: target, origins: fixture.origins)
    defer { writer.close() }
    var payloads: [String] = []
    for origin in fixture.origins {
      try await fixture.page.load(origin)
      let payload = try await fixture.page.run("export")
      payloads.append(payload)
      try await writer.load(origin)
      _ = try await writer.run("import", payload: payload)
    }
    writer.close()
    let reader = try Page(store: target, origins: fixture.origins)
    defer { reader.close() }
    for (index,origin) in fixture.origins.enumerated() {
      try await reader.load(origin)
      #expect(try await reader.run("export") == payloads[index])
      let value = try Self.object(await reader.run("verify"))
      let checks = try #require(value["checks"] as? [String: Bool])
      switch portion {
      case "schema": #expect(checks["schema"] == true && checks["indexLookups"] == true && checks["inlinePaths"] == true)
      case "typed-keys": #expect(checks["typedKeys"] == true)
      case "localstorage-utf16": #expect(checks["utf16"] == true)
      case "clone-graph": #expect(checks["cycle"] == true && checks["shared"] == true && checks["holes"] == true && checks["map"] == true && checks["set"] == true)
      case "blob-file": #expect(checks["blob"] == true && checks["file"] == true && checks["buffer"] == true)
      case "nonfinite": #expect(checks["nonfinite"] == true && checks["bigint"] == true)
      default: #expect(checks.values.allSatisfy { $0 })
      }
    }
  }

  @Test func deletedHighKeysAndAbortedWriteKeepGeneratorAt101() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    for origin in fixture.origins {
      try await fixture.page.load(origin)
      let snapshot = try Self.object(await fixture.page.run("export"))
      let databases = try #require(snapshot["databases"] as? [[String: Any]])
      let corpus = try #require(databases.first { $0["name"] as? String == "corpus" })
      let stores = try #require(corpus["stores"] as? [[String: Any]])
      let generators = stores.filter { $0["autoIncrement"] as? Bool == true }
      #expect(generators.count == 2)
      for store in generators {
        #expect(store["nextKey"] as? Int == 101)
        #expect((store["records"] as? [Any])?.count == 1)
      }
      let repeated = try await fixture.page.run("verify")
      let checks = try #require(Self.object(repeated)["checks"] as? [String: Bool])
      #expect(checks["generator"] == true)
    }
  }

  @Test func inactiveRecordDisplayNamesCannotCertifyExactOrigins() async throws {
    let fixture = try await Self.inactiveStore()
    defer { for server in fixture.servers { server.close() } }
    let records = await fixture.store.dataRecords(ofTypes: [WKWebsiteDataTypeLocalStorage,WKWebsiteDataTypeIndexedDBDatabases])
    #expect(!records.isEmpty)
    let names = Set(records.map(\.displayName))
    #expect(!Set(fixture.servers.map(\.origin)).isSubset(of: names))
  }

  @Test func imageDataPreservesPixelsAndMetadataLogically() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    for origin in fixture.origins {
      try await fixture.page.load(origin)
      let host = try Self.object(await fixture.page.run("host"))
      #expect(host["stored"] as? Bool == true)
      #expect(host["width"] as? Int == 2)
      #expect(host["height"] as? Int == 1)
      #expect(host["bytes"] as? [Int] == [0,255,13,10,128,42,1,255])
      let full = try Self.object(await fixture.page.run("fullExport"))
      let unsupported = try #require(full["unsupported"] as? [[String: Any]])
      #expect(unsupported.isEmpty)
      let fresh = WKWebsiteDataStore.nonPersistent()
      let reader = try Page(store: fresh, origins: fixture.origins)
      defer { reader.close() }
      try await reader.load(origin)
      _ = try await reader.run("import", payload: try await fixture.page.run("export"))
      let restoredHost = try await reader.run("host")
      let sourceHost = try await fixture.page.run("host")
      #expect(restoredHost == sourceHost)
    }
  }

  @Test func incompleteLogicalPayloadIsRefusedBeforeRestore() async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    try await fixture.page.load(fixture.origins[0])
    var full = try Self.object(await fixture.page.run("fullExport"))
    full["unsupported"] = [["database":"corpus","store":"host","reason":"UnsupportedClone:synthetic-unknown-host"]]
    let incomplete = String(decoding: try JSONSerialization.data(withJSONObject: full), as: UTF8.self)
    let before = try await fixture.page.run("storage")
    await #expect(throws: (any Error).self) { _ = try await fixture.page.run("import", payload: incomplete) }
    #expect(try await fixture.page.run("storage") == before)
  }

  @Test func localStorageArchiveRestoresActualInactiveOriginValues() async throws {
    let fixture = try await Self.inactiveStore()
    defer { for server in fixture.servers { server.close() } }
    let origins = fixture.servers.map(\.origin)
    let bytes = try await fixture.store.fetchData(of: [WKWebsiteDataTypeLocalStorage])
    #expect(!bytes.isEmpty)
    let fresh = WKWebsiteDataStore.nonPersistent()
    try await fresh.restoreData(bytes)
    let reader = try Page(store: fresh, origins: origins)
    defer { reader.close() }
    for (index,origin) in origins.enumerated() {
      try await reader.load(origin)
      #expect(try await reader.run("storage") == fixture.expected[index])
    }
  }

  @Test(arguments: [WKWebsiteDataTypeIndexedDBDatabases, "combined", "all"])
  func opaqueArchiveCannotBeCertifiedFromSerializationAlone(_ kind: String) async throws {
    let fixture = try await Fixture.make()
    defer { fixture.close() }
    let types = kind == "all" ? WKWebsiteDataStore.allWebsiteDataTypes() :
      kind == "combined" ? Set([WKWebsiteDataTypeLocalStorage,WKWebsiteDataTypeIndexedDBDatabases]) : Set([kind])
    do {
      let bytes = try await fixture.store.fetchData(of: types)
      let fresh = WKWebsiteDataStore.nonPersistent()
      try await fresh.restoreData(bytes)
      let reader = try Page(store: fresh, origins: fixture.origins)
      defer { reader.close() }
      for origin in fixture.origins {
        try await reader.load(origin)
        let checks = try #require(Self.object(await reader.run("verify"))["checks"] as? [String: Bool])
        #expect(checks.values.allSatisfy { $0 })
        let host = try Self.object(await reader.run("host"))
        #expect(host["stored"] as? Bool == true && host["width"] as? Int == 2)
      }
    } catch {
      // Only an explicit unsupported-type error is an acceptable negative result.
      let native = error as NSError
      #expect(native.domain == WKErrorDomain)
      #expect(native.localizedDescription.contains("does not support fetching"))
    }
  }

  @Test func freshProcessEvidenceRequiresReopenedExactOriginsAndDifferentPID() async throws {
    // This fixture requires the separately compiled owned scratch instrument.
    // Missing executable/evidence fails; it never becomes an XCTest skip or pass.
    var repository = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { repository.deleteLastPathComponent() }
    let root = repository.appendingPathComponent("Scratch/ArrivalG0WebKitProbe")
    let executable = root.appendingPathComponent("probe")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path))
    let invoke: @MainActor (String) async throws -> Int32 = { mode in
      let process = Process()
      process.executableURL = executable
      process.currentDirectoryURL = root
      process.arguments = [mode]
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      return try await withCheckedThrowingContinuation { continuation in
        process.terminationHandler = { child in continuation.resume(returning: child.terminationStatus) }
        do { try process.run() }
        catch { process.terminationHandler = nil; continuation.resume(throwing: error) }
      }
    }
    try #require(await invoke("capture") == 0)
    try #require(await invoke("reopen") == 0)
    let capture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("evidence.json"))) as? [String: Any])
    let reader = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("readback.json"))) as? [String: Any])
    #expect(capture["pid"] as? Int != reader["pid"] as? Int)
    #expect(capture["syntheticProfile"] as? String == reader["syntheticProfile"] as? String)
    let rows = try #require(reader["independentReadback"] as? [[String: Any]])
    #expect(rows.count == 2)
    #expect(rows.allSatisfy { $0["exactLogicalBytesEqual"] as? Bool == true })
  }
}
