import XCTest
import Foundation
@testable import TerminalDeckNativeCore

private final class MigrationHistoryHTTP: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var query: String?
  static func capturedQuery() -> String? { lock.withLock { query } }
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "migration-history.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]),
      let data = try? JSONEncoder().encode(CloudDeviceList(devices: [])) else { return }
    Self.lock.withLock { Self.query = url.query }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

extension CloudSyncTransportTests {
  func testMigrationRequestsRetiredAccountRegistrationsThroughAuthenticatedDeviceRead() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-history-http-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MigrationHistoryHTTP.self]
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://migration-history.test/v1")!, environment: .test, objectHosts: ["objects.test"])
    let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" },
      store: store, budget: CloudSyncBudget(store: store), fixtureSession: URLSession(configuration: config))
    let answer = try await transport.historicalDevices()
    XCTAssertTrue(answer.devices.isEmpty)
    XCTAssertEqual(MigrationHistoryHTTP.capturedQuery(), "include=retired")
  }
}
