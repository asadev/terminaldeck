import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 13 Dec (the MacBook at ~42 KB/s): a file upload had the same 120 s as any Cloud request, so the 10.7 MB file of
/// the first Code backup pack never finished and that pack held every record behind it. A file upload now gets time
/// for its size at 8 KB/s, never less than 120 s and never past its ticket.
final class CloudSyncSlowUploadTests: XCTestCase, @unchecked Sendable {
  func testFileUploadGetsTimeForItsSizeOnItsOwnSessionAndStillGoesUp() async throws {
    let now = CloudSyncBytes.now(), hour: Int64 = 3_600_000
    // The stuck Code backup file: about 23 minutes at the floor speed when its ticket allows it.
    XCTAssertEqual(CloudSyncTransport.uploadTimeLimit(bytes: 11_185_055, ticketExpiresAt: now + hour, now: now), 1366)
    // Small files keep the 120 s every request has.
    XCTAssertEqual(CloudSyncTransport.uploadTimeLimit(bytes: 44_506, ticketExpiresAt: now + hour, now: now), 120)
    // Never past the ticket (today's service gives five minutes from prepare) ...
    XCTAssertEqual(CloudSyncTransport.uploadTimeLimit(bytes: 11_185_055, ticketExpiresAt: now + 290_000, now: now), 290)
    // ... and an ended or short ticket still keeps the 120 s floor.
    XCTAssertEqual(CloudSyncTransport.uploadTimeLimit(bytes: 11_185_055, ticketExpiresAt: now - 1, now: now), 120)

    // The real transport on the fixture service.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-slow-upload-" + UUID().uuidString)
    defer { CloudSyncFullHTTP.registry.set(nil); try? FileManager.default.removeItem(at: root) }
    let subject = CloudSubject(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111")
    let server = try CloudSyncFixtureServer(root: root.appendingPathComponent("server"), device: CloudSyncFixtureAuth.device)
    CloudSyncFullHTTP.registry.set(server)
    let store = try CloudSyncStore(root: root.appendingPathComponent("mac"), subject: subject)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CloudSyncFullHTTP.self]
    config.timeoutIntervalForRequest = 60
    let endpoint = try CloudSyncEndpoint(base: URL(string: "https://cloud.test/v1")!, environment: .test, objectHosts: ["objects.test"])
    let transport = try CloudSyncTransport(fixtureEndpoint: endpoint, auth: CloudSyncFixtureAuth(), signer: { _ in "" }, store: store,
      budget: CloudSyncBudget(store: store), fixtureSession: URLSession(configuration: config))

    // An upload's own session: the size-based limit, and otherwise the shared session's settings.
    let made = await transport.uploadSession(bytes: 11_185_055, ticketExpiresAt: CloudSyncBytes.now() + hour)
    XCTAssertEqual(made.configuration.timeoutIntervalForResource, 1366, accuracy: 1)
    XCTAssertEqual(made.configuration.timeoutIntervalForRequest, 60)
    XCTAssertTrue(made.configuration.protocolClasses?.contains { ObjectIdentifier($0) == ObjectIdentifier(CloudSyncFullHTTP.self) } == true)
    made.invalidateAndCancel()

    // A file still goes up through it: prepare, the signed PUT on the upload's own session, finalize.
    let bytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let upload = CloudBlobUpload(uploadId: UUID().uuidString.lowercased(), blobId: UUID().uuidString.lowercased(), storageClass: .brain,
      purpose: .backup, keyEpoch: 1, bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes), md5: CloudSyncBytes.md5(bytes))
    let tickets = try await transport.prepareBlobs([upload])
    let ticket = try XCTUnwrap(tickets.first)
    XCTAssertFalse(ticket.alreadyPresent)
    try await transport.upload(bytes, ticket: ticket)
    let done = try await transport.finalizeBlobs([.init(uploadId: upload.uploadId, blobId: upload.blobId, ticket: ticket.ticket)])
    XCTAssertNil(done.first?.error)
    XCTAssertEqual(done.first?.blob?.blobId, upload.blobId)
    await transport.stop()
  }
}
