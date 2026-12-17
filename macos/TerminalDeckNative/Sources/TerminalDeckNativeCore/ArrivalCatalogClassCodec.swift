import Foundation

/// Untrusted canonical Entry lines for the account catalogue. The signed publication, including
/// all zero/failed inventory partitions, stays with the caller. EOF is not an inventory proof.
/// Additional working memory is one manifest line plus one bounded read; the returned arrays
/// necessarily retain the decoded entries required by G72.
public enum ArrivalCatalogClassCodec {
  public enum Failure: Error, Equatable, Sendable {
    /// ArrivalEntry has inline metadata; ArrivalIndexMember names only a descriptor. Neither
    /// declares how an Entry binds an opaque protected original to signed inventory partitions.
    /// Do not strip an original's fields or manufacture a count-only replacement here.
    case protectedReferenceFormatUnavailable
  }

  public static func encode(ordinaryEntries: [ArrivalEntry], protectedReferenceEntries: [ArrivalEntry],
    emit: @escaping @Sendable (Data) async throws -> Void) async throws {
    try Task.checkCancellation()
    // Refuse before emitting even an ordinary prefix. A receiver must never mistake a shortened
    // mixed catalogue for a successful cut while the protected reference format is unavailable.
    guard protectedReferenceEntries.isEmpty else { throw Failure.protectedReferenceFormatUnavailable }
    var previous: [String]?
    for entry in ordinaryEntries {
      try Task.checkCancellation()
      try validate(entry, previous: &previous)
      // Preflight every line, so invalid late metadata cannot leave a seemingly successful prefix.
      _ = try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    }
    for entry in ordinaryEntries {
      try Task.checkCancellation()
      var line = try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      line.append(10)
      try await emit(line)
      try Task.checkCancellation()
    }
    try Task.checkCancellation()
  }

  public static func decode(read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws
    -> (ordinaryEntries: [ArrivalEntry], protectedReferenceEntries: [ArrivalEntry]) {
    var entries: [ArrivalEntry] = []
    var previous: [String]?
    var line = Data()
    var offset: Int64 = 0
    while true {
      try Task.checkCancellation()
      let bytes = try await read(offset, CloudArrivalBundle.readBufferBytes)
      try Task.checkCancellation()
      guard bytes.count <= CloudArrivalBundle.readBufferBytes,
        offset <= Int64.max - Int64(bytes.count) else { throw ArrivalFailure.invalidLayout }
      if bytes.isEmpty { break }
      offset += Int64(bytes.count)
      for byte in bytes {
        if byte == 10 {
          try Task.checkCancellation()
          let entry = try CloudArrivalWire.decode(ArrivalEntry.self, from: line,
            maximumBytes: CloudArrivalWire.maximumManifestBytes)
          guard try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes) == line else {
            throw ArrivalFailure.invalidWire
          }
          try validate(entry, previous: &previous)
          entries.append(entry)
          line.removeAll(keepingCapacity: true)
        } else {
          guard line.count < CloudArrivalWire.maximumManifestBytes else { throw ArrivalFailure.invalidLayout }
          line.append(byte)
        }
      }
    }
    guard line.isEmpty else { throw ArrivalFailure.invalidLayout }
    try Task.checkCancellation()
    // No complete flag, verified index, publication receipt or placement capability is issued.
    // In particular an empty stream is not evidence that a source successfully scanned to zero.
    return (entries, [])
  }

  private static func validate(_ entry: ArrivalEntry, previous: inout [String]?) throws {
    guard entry.storageClass == .brain else { throw Failure.protectedReferenceFormatUnavailable }
    try preflightSize(entry)
    try entry.validate()
    let key = [entry.kind, entry.projectId ?? "", entry.recordId, entry.versionId]
    if let previous {
      guard previous.lexicographicallyPrecedes(key, by: {
        $0.utf16.lexicographicallyPrecedes($1.utf16)
      }) else { throw ArrivalFailure.invalidLayout }
    }
    previous = key
  }

  /// The retained canonical encoder checks its byte limit after serialization. Bound its input
  /// first so an invalid multi-GB inline value cannot cause a multi-GB temporary allocation.
  /// This is a lower bound on JSON size; the canonical writer still enforces the exact 1 MiB cap.
  private static func preflightSize(_ entry: ArrivalEntry) throws {
    var remaining = CloudArrivalWire.maximumManifestBytes
    func charge(_ count: Int) throws {
      guard count <= remaining else { throw ArrivalFailure.invalidLayout }
      remaining -= count
    }
    func string(_ value: String) throws {
      try charge(value.utf8.count)
      try charge(2)
    }
    func value(_ node: NativeRPCValue, depth: Int) throws {
      // Match NativeRPCValue's existing canonical-parser depth limit, counting the Entry root.
      guard depth <= 64 else { throw ArrivalFailure.invalidWire }
      try charge(1)
      switch node {
      case .null, .bool, .number:
        break
      case .string(let text):
        try string(text)
      case .array(let elements):
        for element in elements { try value(element, depth: depth + 1) }
      case .object(let fields):
        for field in fields {
          try string(field.key)
          try value(field.value, depth: depth + 1)
        }
      case .bytes, .missing:
        throw ArrivalFailure.invalidWire
      }
    }
    for text in [entry.kind, entry.recordId, entry.versionId, entry.originDeviceId,
      entry.payloadType, entry.rawSha256] { try string(text) }
    for text in [entry.projectId, entry.rootId, entry.normalizedSha256] {
      if let text { try string(text) }
    }
    for parent in entry.parents { try string(parent) }
    for platform in entry.platforms { try string(platform.rawValue) }
    if let path = entry.path {
      for segment in path.segments { try string(segment) }
    }
    for slice in entry.slices {
      try string(slice.bundleId)
      try string(slice.sha256)
    }
    try value(entry.payload.raw, depth: 1)
    if let removal = entry.removed {
      for text in [removal.intentId, removal.by] { try string(text) }
      for text in [removal.scope, removal.mac, removal.session, removal.agent, removal.group] {
        if let text { try string(text) }
      }
      if let place = removal.place { try value(place.raw, depth: 2) }
    }
  }
}
