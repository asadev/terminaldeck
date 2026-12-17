import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

struct ArrivalJoin6PathOwnerTests {
  @Test func legacyConstructionDoesNotChooseAnAmbiguousArrivalOwner() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-path-owner-" + UUID().uuidString)
    let subject = CloudSubject(issuer: "https://owners.test", sub: UUID().uuidString.lowercased())
    let device = UUID().uuidString.lowercased(), outbox = B3Outbox()
    let registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json"))
    let lifetime = CloudArrivalWriteLifetime()
    let first = try BackendCloudBrainPaths(file: root.appendingPathComponent("first.json"), allowedRoots: [root],
      subject: subject, deviceId: device, outbox: outbox, verifyRestore: { _, _ in false }, registry: registry, lifetime: lifetime)
    #expect(try BackendCloudBrainPaths.arrivalRetained(subject: subject, deviceId: device) === first)
    let second = try BackendCloudBrainPaths(file: root.appendingPathComponent("second.json"), allowedRoots: [root],
      subject: subject, deviceId: device, outbox: outbox, verifyRestore: { _, _ in false }, registry: registry, lifetime: lifetime)
    try withExtendedLifetime((first, second)) {
      #expect(throws: ArrivalFailure.unavailable) {
        try BackendCloudBrainPaths.arrivalRetained(subject: subject, deviceId: device)
      }
      #expect(!FileManager.default.fileExists(atPath: root.path))
    }
  }
}
