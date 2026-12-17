import Foundation
import TerminalDeckNativeCore

/// New objects are committed before they are indexed. Their signed local journal is the
/// descriptor authority until the service's indexed-descriptor read can answer for them.
actor BackendArrivalCatalogObjects {
  struct Ports: Sendable {
    let check: @Sendable () async throws -> Void
    let local: @Sendable (String) async throws -> ArrivalDescriptorAnswer?
    let remote: @Sendable (String) async throws -> ArrivalDescriptorAnswer
    let localPart: @Sendable (ArrivalDescriptor, ArrivalPart) async throws -> Data?
    let remotePart: @Sendable (ArrivalDescriptor, Int) async throws -> Data
    let root: @Sendable (CloudStorageClass, Int) async throws -> Data
  }
  private struct Material {
    let answer: ArrivalDescriptorAnswer
    let local: Bool
  }
  private let subject: String
  private let ports: Ports
  private var descriptors: [String: Material] = [:]

  init(subject: String, ports: Ports) { self.subject = subject; self.ports = ports }

  private func descriptor(_ id: String) async throws -> Material {
    try await ports.check()
    try CloudArrivalWire.uuid(id)
    if let value = descriptors[id] { return value }
    let local = try await ports.local(id)
    let answer: ArrivalDescriptorAnswer
    if let local { answer = local } else { answer = try await ports.remote(id) }
    try await ports.check()
    try answer.validate()
    guard answer.descriptor.bundleId == id, answer.descriptor.format == CloudArrivalWire.bundleFormat else {
      throw ArrivalFailure.checksumMismatch
    }
    try CloudArrivalBundle.verifyDescriptor(answer.descriptor, subject: subject, authorKey: answer.authorSignPublicJwk)
    if let existing = descriptors[id], existing.answer.descriptorHash != answer.descriptorHash {
      throw ArrivalFailure.checksumMismatch
    }
    let value = Material(answer: answer, local: local != nil)
    descriptors[id] = value
    return value
  }

  private func bound(_ slice: ArrivalSlice, entry: ArrivalEntry, retained: Bool = false) async throws -> Material {
    try CloudArrivalWire.hash(slice.sha256)
    let value = try await descriptor(slice.bundleId)
    let descriptor = value.answer.descriptor
    guard descriptor.projectId == entry.projectId, descriptor.kind == entry.kind,
      descriptor.storageClass == entry.storageClass,
      (retained ? descriptor.keyEpoch <= entry.keyEpoch : descriptor.keyEpoch == entry.keyEpoch),
      descriptor.parts.contains(where: { $0.n == slice.partNumber }) else { throw ArrivalFailure.checksumMismatch }
    return value
  }

  private func payload(_ entry: ArrivalEntry) async throws -> Data {
    var bytes = Data(), offset: Int64 = 0
    for slice in entry.slices {
      guard slice.length.value > 0, offset <= entry.rawBytes.value - slice.length.value else { throw ArrivalFailure.invalidLayout }
      let value = try await bound(slice, entry: entry)
      let descriptor = value.answer.descriptor
      guard let part = descriptor.parts.first, descriptor.parts.count == 1, part.n == slice.partNumber else {
        throw ArrivalFailure.invalidLayout
      }
      let ciphertext: Data
      if value.local, let local = try await ports.localPart(descriptor, part) { ciphertext = local }
      else { ciphertext = try await ports.remotePart(descriptor, slice.partNumber) }
      try await ports.check()
      var root = try await ports.root(descriptor.storageClass, descriptor.keyEpoch)
      defer { root.resetBytes(in: 0..<root.count) }
      try await ports.check()
      let opened = try CloudArrivalBundle.open(ciphertext, descriptor: descriptor, subject: subject,
        rootKey: root, authorKey: value.answer.authorSignPublicJwk)
      guard opened.manifest.contains(where: { $0.entryId == entry.recordId && $0.versionId == entry.versionId &&
        $0.fileOffset.value == offset && $0.partOffset == slice.offset && $0.length == slice.length && $0.sha256 == slice.sha256 }),
        slice.offset.value <= Int64(opened.payload.count) - slice.length.value else { throw ArrivalFailure.checksumMismatch }
      let chunk = opened.payload.subdata(in: Int(slice.offset.value)..<Int(slice.offset.value + slice.length.value))
      guard CloudSyncBytes.hash(chunk) == slice.sha256 else { throw ArrivalFailure.checksumMismatch }
      bytes.append(chunk); offset += slice.length.value
    }
    guard offset == entry.rawBytes.value, CloudSyncBytes.hash(bytes) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    try await ports.check()
    return bytes
  }

  func members(_ entries: [ArrivalEntry]) async throws -> [ArrivalIndexMember] {
    var ids = Set<String>()
    for entry in entries where entry.removed == nil {
      try entry.validate()
      for slice in entry.slices { _ = try await bound(slice, entry: entry); ids.insert(slice.bundleId) }
      if entry.kind == "code", entry.payloadType == BackendArrivalW2Code.payloadType {
        var bytes = try await payload(entry)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let capture = try BackendArrivalW2Code.decode(bytes, entry: entry)
        for file in capture.files {
          try CloudArrivalWire.recordId(file.entryId)
          try CloudArrivalWire.uuid(file.versionId)
          try CloudArrivalWire.hash(file.sha256)
          guard file.storageClass == .secrets else { throw ArrivalFailure.checksumMismatch }
          var count: Int64 = 0
          for slice in file.slices {
            guard slice.partNumber == 1, slice.length.value > 0, count <= file.bytes.value - slice.length.value else { throw ArrivalFailure.invalidLayout }
            _ = try await bound(slice, entry: entry, retained: true)
            ids.insert(slice.bundleId); count += slice.length.value
          }
          guard count == file.bytes.value else { throw ArrivalFailure.invalidLayout }
        }
      }
    }
    try await ports.check()
    return try ids.sorted().map { id in
      guard let value = descriptors[id] else { throw ArrivalFailure.unavailable }
      return .init(bundleId: id, descriptorHash: value.answer.descriptorHash)
    }
  }

  private static func present(_ path: URL) throws -> Bool {
    do { _ = try FileManager.default.attributesOfItem(atPath: path.path); return true }
    catch let error as NSError where error.domain == NSCocoaErrorDomain &&
      [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return false }
  }

  static func localDescriptor(journal: CloudArrivalJournal, directory: URL, subject: String,
    deviceId: String, publicKey: CloudPublicJWK, bundleId: String) async throws -> ArrivalDescriptorAnswer? {
    try CloudArrivalWire.uuid(bundleId)
    guard try present(directory.appendingPathComponent(bundleId + "/journal.json")) else { return nil }
    let record = try await journal.record(bundleId: bundleId, account: subject)
    guard record.state == "committed", record.receipt != nil else { throw ArrivalFailure.unavailable }
    guard record.descriptor.createdBy == deviceId else { return nil }
    return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: record.descriptorHash,
      descriptor: record.descriptor, authorSignPublicJwk: publicKey)
  }

  static func localPart(journal: CloudArrivalJournal, directory: URL, descriptor: ArrivalDescriptor,
    part: ArrivalPart) async throws -> Data? {
    guard try present(directory.appendingPathComponent(descriptor.bundleId + "/part-" + String(part.n) + ".sealed")) else { return nil }
    return try await journal.read(bundleId: descriptor.bundleId, part: part)
  }
}
