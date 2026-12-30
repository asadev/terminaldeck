import XCTest
import Foundation
import CryptoKit
@testable import TerminalDeckNativeCore

private final class ProjectHeadsHTTP: URLProtocol, @unchecked Sendable {
  struct Capture: Sendable {
    let method: String, path: String
    let body: Data
  }
  static let lock = NSLock()
  nonisolated(unsafe) static var requests: [String: [Capture]] = [:]
  static let serverGeneration = "55555555-5555-4555-8555-555555555555"
  static func captured(_ run: String) -> [Capture] { lock.withLock { requests[run] ?? [] } }
  static func clear(_ run: String) { _ = lock.withLock { requests.removeValue(forKey: run) } }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    do {
      guard let url = request.url, url.host?.hasSuffix(".test") == true,
        let run = request.value(forHTTPHeaderField: "X-Project-Heads-Run"),
        let method = request.httpMethod,
        request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-only-access",
        request.value(forHTTPHeaderField: "X-TD-Device") == CloudSyncFixtureAuth.device,
        let time = request.value(forHTTPHeaderField: "X-TD-Time"),
        let id = request.value(forHTTPHeaderField: "X-TD-Request"),
        let signature = request.value(forHTTPHeaderField: "X-TD-Signature") else { throw CloudFailure.invalidRequest }
      var body = request.httpBody ?? Data()
      if let stream = request.httpBodyStream {
        stream.open(); defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
          let read = stream.read(&buffer, maxLength: buffer.count)
          guard read >= 0 else { throw CloudFailure.invalidRequest }
          if read == 0 { break }
          body.append(contentsOf: buffer.prefix(read))
        }
      }
      let path = url.path + (url.query.map { "?" + $0 } ?? "")
      let message = "TD-CLOUD-1\n\(method)\n\(path)\n\(time)\n\(id)\n\(CloudSyncBytes.hash(body))"
      let proof = try P256.Signing.ECDSASignature(rawRepresentation: CloudSyncBytes.unbase64(signature))
      guard CloudSyncFixtureAuth.key.publicKey.isValidSignature(proof, for: Data(message.utf8)) else { throw CloudFailure.checksumMismatch }
      Self.lock.withLock { Self.requests[run, default: []].append(.init(method: method, path: path, body: body)) }
      let status: Int, bytes: Data
      if url.path == "/v1/project-heads", url.host == "heads-missing.test" {
        struct Failure: Encodable { let error: CloudErrorDetail }
        status = 404
        bytes = try CloudSyncCanonical.encode(Failure(error: .init(code: "not_found", message: "Fixture catalogue absent.", retryable: false, requestId: id)))
      } else if url.path == "/v1/project-heads", method == "GET" {
        status = 200
        bytes = try CloudSyncCanonical.encode(CloudProjectHeadPage(generation: Self.serverGeneration,
          through: CloudSequence(9_007_199_254_740_993), items: [], next: nil))
      } else if url.path.hasPrefix("/v1/project-heads/"), method == "POST" {
        status = 200; bytes = Data("{}".utf8)
      } else if url.path == "/v1/changes", method == "GET" {
        status = 200
        bytes = try CloudSyncCanonical.encode(CloudChangePage(segments: [], headSeq: .zero, nextAfter: .zero, hasMore: false))
      } else { throw CloudFailure.invalidRequest }
      client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: bytes)
      client?.urlProtocolDidFinishLoading(self)
    } catch { client?.urlProtocol(self, didFailWithError: error) }
  }
  override func stopLoading() {}
}

final class CloudProjectHeadsTransportTests: XCTestCase, @unchecked Sendable {
  private func fixture(_ root: URL, host: String = "heads-ready.test") throws -> (CloudSyncTransport, CloudSyncBudget) {
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    let budget = CloudSyncBudget(store: store)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ProjectHeadsHTTP.self]
    config.httpAdditionalHeaders = ["X-Project-Heads-Run": root.lastPathComponent]
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://" + host + "/v1")!, environment: .test, objectHosts: ["objects.test"])
    return (try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" }, store: store,
      budget: budget, fixtureSession: URLSession(configuration: config)), budget)
  }
  private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ProjectHeadsHTTP-" + UUID().uuidString) }
  private func cleanup(_ root: URL) {
    ProjectHeadsHTTP.clear(root.lastPathComponent)
    try? FileManager.default.removeItem(at: root)
  }
  private func head(_ number: Int, sequences: [CloudSequence] = [CloudSequence(1)]) -> CloudProjectFileHead {
    .init(key: String(repeating: "0", count: 64 - String(number, radix: 16).count) + String(number, radix: 16),
      version: "66666666-6666-4666-8666-666666666666", at: 1000, deviceId: CloudSyncFixtureAuth.device, sequences: sequences)
  }

  func testMissingCatalogueLeavesTheSharedAccountBudgetOpenForNormalReads() async throws {
    let root = root(); defer { cleanup(root) }
    let (transport, budget) = try fixture(root, host: "heads-missing.test")
    let absent = try await transport.projectHeads(after: nil, generation: nil)
    XCTAssertNil(absent)
    let state = try await budget.status()
    XCTAssertNil(state.blocked)
    XCTAssertEqual(state.failures, 0)
    let normal = try await transport.changes(after: .zero, limit: 1)
    XCTAssertFalse(normal.hasMore)
    let sent = ProjectHeadsHTTP.captured(root.lastPathComponent)
    XCTAssertEqual(sent.map(\.path), ["/v1/project-heads", "/v1/changes?after=0&limit=1"], "an optional 404 neither retries nor blocks the ordinary feed")
  }

  func testPublicationSplitsAt128AndSignsExactBodiesAndPinnedReadQueries() async throws {
    let root = root(); defer { cleanup(root) }
    let (transport, _) = try fixture(root)
    let through = CloudSequence(9_007_199_254_740_993)
    let items = (1...129).map { head($0) }
    try await transport.publishProjectHeads(items, through: through)
    let after = String(repeating: "a", count: 64)
    let page = try await transport.projectHeads(after: after, generation: ProjectHeadsHTTP.serverGeneration)
    XCTAssertEqual(page?.generation, ProjectHeadsHTTP.serverGeneration)
    XCTAssertEqual(page?.through, through, "sequences above the JavaScript exact-integer range stay decimal strings")
    let sent = ProjectHeadsHTTP.captured(root.lastPathComponent)
    XCTAssertEqual(sent.map(\.method), ["POST", "POST", "POST", "POST", "GET"])
    XCTAssertEqual(sent.map(\.path), ["/v1/project-heads/begin", "/v1/project-heads/page", "/v1/project-heads/page", "/v1/project-heads/finish",
      "/v1/project-heads?after=" + after + "&generation=" + ProjectHeadsHTTP.serverGeneration])
    guard sent.count == 5 else { XCTFail("publication must finish before the pinned read"); return }
    struct Begin: Decodable { let generation: String; let through: CloudSequence }
    struct Items: Decodable { let generation: String; let items: [CloudProjectFileHead] }
    struct Finish: Decodable { let generation: String; let count: Int }
    let begin = try JSONDecoder().decode(Begin.self, from: sent[0].body)
    let first = try JSONDecoder().decode(Items.self, from: sent[1].body)
    let last = try JSONDecoder().decode(Items.self, from: sent[2].body)
    let finish = try JSONDecoder().decode(Finish.self, from: sent[3].body)
    XCTAssertNotNil(UUID(uuidString: begin.generation))
    XCTAssertEqual(begin.through, through)
    XCTAssertEqual([first.generation, last.generation, finish.generation], Array(repeating: begin.generation, count: 3))
    XCTAssertEqual(first.items.count, 128)
    XCTAssertEqual(last.items.count, 1)
    XCTAssertEqual(first.items + last.items, items)
    XCTAssertEqual(finish.count, 129)
    XCTAssertTrue(sent.last!.body.isEmpty)
  }

  func testInjectedQueryAndDuplicatePartPositionsAreRejectedBeforeAnyRequest() async throws {
    let root = root(); defer { cleanup(root) }
    let (transport, _) = try fixture(root)
    do {
      _ = try await transport.projectHeads(after: "a&generation=other", generation: ProjectHeadsHTTP.serverGeneration)
      XCTFail("query text must never change the signed route")
    } catch { XCTAssertEqual(error as? CloudFailure, .invalidRequest) }
    do {
      try await transport.publishProjectHeads([head(1, sequences: [CloudSequence(1), CloudSequence(1)])], through: CloudSequence(2))
      XCTFail("duplicate positions cannot stand for distinct file parts")
    } catch { XCTAssertEqual(error as? CloudFailure, .invalidRequest) }
    XCTAssertTrue(ProjectHeadsHTTP.captured(root.lastPathComponent).isEmpty)
  }
}
