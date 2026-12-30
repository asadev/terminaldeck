import Foundation
import XCTest
@testable import TerminalDeckNativeCore

private final class AdmissionHTTP: URLProtocol, @unchecked Sendable {
  struct State { var held: [AdmissionHTTP] = []; var peakReads = 0 }
  static let lock = NSLock()
  nonisolated(unsafe) static var states: [String: State] = [:]
  var run: String { request.value(forHTTPHeaderField: "X-Fixture-Run") ?? "missing" }
  var reading: Bool { request.httpMethod == "GET" }
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "admission.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard request.value(forHTTPHeaderField: "X-TD-Device") == CloudSyncFixtureAuth.device,
      request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-only-access" else {
      client?.urlProtocol(self, didFailWithError: CloudFailure.invalidRequest); return
    }
    Self.lock.withLock {
      var state = Self.states[run] ?? .init()
      state.held.append(self)
      state.peakReads = max(state.peakReads, state.held.filter(\.reading).count)
      Self.states[run] = state
    }
  }
  override func stopLoading() { Self.lock.withLock { Self.states[run]?.held.removeAll { $0 === self } } }
  static func counts(_ run: String) -> (reads: Int, writes: Int, peak: Int) {
    lock.withLock {
      let state = states[run] ?? .init()
      return (state.held.filter(\.reading).count, state.held.filter { !$0.reading }.count, state.peakReads)
    }
  }
  static func releaseReads(_ run: String) {
    let held: [AdmissionHTTP] = lock.withLock {
      let values = states[run]?.held.filter(\.reading) ?? []
      states[run]?.held.removeAll(where: \.reading)
      return values
    }
    for item in held {
      item.client?.urlProtocol(item, didReceive: HTTPURLResponse(url: item.request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "1"])!, cacheStoragePolicy: .notAllowed)
      item.client?.urlProtocol(item, didLoad: Data([7]))
      item.client?.urlProtocolDidFinishLoading(item)
    }
  }
}

final class CloudSyncTransportAdmissionTests: XCTestCase, @unchecked Sendable {
  func testTwoRealTransportReadsAtATimeAsTheServiceAllowsQueueSeparatelyFromBlockedUploadAndCancelCleanly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("admission-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let run = root.lastPathComponent
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AdmissionHTTP.self]; config.httpMaximumConnectionsPerHost = 10
    config.httpAdditionalHeaders = ["X-Fixture-Run": run]
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://admission.test/v1")!, environment: .test, objectHosts: ["admission.test"])
    let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" },
      store: store, budget: CloudSyncBudget(store: store), fixtureSession: URLSession(configuration: config))
    let bytes = Data([1]), uploadID = UUID().uuidString.lowercased(), blobID = UUID().uuidString.lowercased()
    try store.set("prepared-upload:" + uploadID, CloudBlobUpload(uploadId: uploadID, blobId: blobID,
      storageClass: .brain, purpose: .brain, keyEpoch: 1, bytes: 1, sha256: CloudSyncBytes.hash(bytes), md5: CloudSyncBytes.md5(bytes)))
    let ticket = CloudBlobTicket(uploadId: uploadID, blobId: blobID, putUrl: URL(string: "https://admission.test/v1/transfers/upload")!,
      headers: ["content-type": "application/octet-stream", "content-md5": CloudSyncBytes.md5(bytes)], ticket: "fixture", expiresAt: CloudSyncBytes.now() + 60_000, alreadyPresent: false)
    let upload = Task { try await transport.upload(bytes, ticket: ticket) }
    var reads: [Task<Data, Error>] = []
    for index in 0..<8 { reads.append(Task { try await transport.download(URL(string: "https://admission.test/v1/transfers/read-\(index)")!, maximumBytes: 1) }) }
    let deadline = Date().addingTimeInterval(3)
    while AdmissionHTTP.counts(run).reads < 2 || AdmissionHTTP.counts(run).writes < 1 {
      if Date() >= deadline { break }; try await Task.sleep(for: .milliseconds(5))
    }
    let active = AdmissionHTTP.counts(run)
    let cancelled = Task { try await transport.download(URL(string: "https://admission.test/v1/transfers/cancelled")!, maximumBytes: 1) }
    let stopped = Task { try await transport.download(URL(string: "https://admission.test/v1/transfers/stopped")!, maximumBytes: 1) }
    try await Task.sleep(for: .milliseconds(30))
    let queued = AdmissionHTTP.counts(run)
    cancelled.cancel()
    do { _ = try await cancelled.value; XCTFail("cancelled admission succeeded") } catch { XCTAssertTrue(error is CancellationError) }
    await transport.stop()
    upload.cancel() // The fixture owns this deliberately held PUT task.
    do { _ = try await stopped.value; XCTFail("stopped waiter succeeded") } catch { XCTAssertTrue(error is CancellationError) }
    for read in reads { _ = await read.result }
    _ = await upload.result
    // fix11 C34: the service allows 2 transfers per device; the old bound of 8 made it refuse the rest.
    XCTAssertEqual(active.reads, 2)
    XCTAssertEqual(active.writes, 1, "the blocked upload has independent capacity")
    XCTAssertEqual(queued.reads, 2, "excess reads wait rather than reject or exceed the bound")
    XCTAssertEqual(queued.peak, 2)
  }
}
