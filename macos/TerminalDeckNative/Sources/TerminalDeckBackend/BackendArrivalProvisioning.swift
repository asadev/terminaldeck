import Foundation
import TerminalDeckNativeCore

/// Profiles are exact signed bytes, not rewritten CMS/plist documents. The receiving Mac uses
/// portable source paths; Windows/viewers retain the same sealed bytes as Mac-only content.
public enum BackendArrivalProvisioning {
  public typealias Keys = BackendArrivalKeys
  public typealias Signing = BackendArrivalSigning
  public struct Record: Codable, Equatable, Sendable {
    public let key: Keys.Record
    public let macOnly: Bool
    public var storageClass: CloudStorageClass { .secrets }
    public var secretRefs: [String] { key.secretRefs }
    public init(key: Keys.Record) { self.key = key; macOnly = true }
    public func validate() throws {
      try key.validate()
      try Signing.validateIdentity(key.identity)
      try Signing.validateSealed(key.sealed)
      guard macOnly, key.location.category == .profile, key.location.format == .bytes,
        let name = key.location.file.segments.last,
        name.lowercased().hasSuffix(".mobileprovision") || name.lowercased().hasSuffix(".provisionprofile") else {
        throw Signing.Failure.invalidRecord
      }
    }
    public func payload() throws -> CloudValue {
      try validate()
      return CloudValue(try key.payload().raw.setting("logicalValue", NativeRPCValue.parseJSON(CloudWire.canonical(self))))
    }
    public static func decode(_ payload: CloudValue) throws -> Record {
      let record = try CloudWire.decode(Record.self, from: CloudWire.canonical(CloudValue(payload.raw["logicalValue"])))
      try record.validate()
      guard try CloudWire.canonical(payload) == CloudWire.canonical(record.payload()) else { throw Signing.Failure.invalidRecord }
      return record
    }
  }
  public struct Discovery: Sendable {
    public let files: [PortablePath]
    public let waiting: [Keys.Waiting]
    public init(files: [PortablePath], waiting: [Keys.Waiting] = []) {
      self.files = files; self.waiting = waiting
    }
  }
  public struct Snapshot: Sendable {
    public let records: [Record]
    public let waiting: [Signing.Waiting]
    public var complete: Bool { waiting.isEmpty }
    public var count: Int { records.count }
    public var rawBytes: Int64 {
      get throws {
        try records.reduce(Int64(0)) { total, record in
          let result = total.addingReportingOverflow(record.key.sealed.rawBytes)
          guard !result.overflow else { throw Signing.Failure.invalidRecord }
          return result.partialValue
        }
      }
    }
  }
  public struct CapturePorts: Sendable {
    /// Metadata-only listing from the provisioning owner. Includes known configured profile
    /// roots and both conventional roots below; excludes Bin entries before any content read.
    public let discover: @Sendable () async throws -> Discovery
    public let keys: Keys.CapturePorts
    public let captured: (@Sendable (Record) async throws -> Void)?
    public init(discover: @escaping @Sendable () async throws -> Discovery, keys: Keys.CapturePorts) {
      self.discover = discover; self.keys = keys; captured = nil
    }
    public init(discover: @escaping @Sendable () async throws -> Discovery, keys: Keys.CapturePorts,
      captured: @escaping @Sendable (Record) async throws -> Void) {
      self.discover = discover; self.keys = keys; self.captured = captured
    }
  }
  public static func conventionalRoots() throws -> [PortablePath] {
    try [
      PortablePath(anchor: .home, segments: ["Library", "MobileDevice", "Provisioning Profiles"]),
      PortablePath(anchor: .home, segments: ["Library", "Developer", "Xcode", "UserData", "Provisioning Profiles"])
    ]
  }

  public static func capture(known: [Record], keyEpoch: Int, ports: CapturePorts) async -> Snapshot {
    var valid: [Record] = []
    var waiting: [Signing.Waiting] = []
    for record in known {
      do { try record.validate(); valid.append(record) }
      catch { waiting.append(Signing.Waiting(file: record.key.location.file, reason: .invalidRecord)) }
    }
    do {
      let discovery = try await ports.discover()
      let locations = discovery.files.compactMap { path -> Keys.Location? in
        guard let name = path.segments.last,
          name.lowercased().hasSuffix(".mobileprovision") || name.lowercased().hasSuffix(".provisionprofile"),
          !Keys.excludedAuthentication(path) else {
          waiting.append(Signing.Waiting(file: path, reason: .invalidRecord))
          return nil
        }
        return Keys.Location(file: path, category: .profile)
      }
      let snapshot = await Keys.capture(Keys.Discovery(locations: locations, waiting: discovery.waiting, excluded: 0),
        known: valid.map(\.key), keyEpoch: keyEpoch, ports: ports.keys)
      var records: [Record] = []
      for key in snapshot.records {
        let record = valid.first(where: {
          $0.key.identity == key.identity && $0.key.location == key.location && $0.key.sealed == key.sealed
        }) ?? Record(key: key)
        do { try record.validate(); try await ports.captured?(record); records.append(record) }
        catch {
          waiting.append(Signing.Waiting(file: key.location.file,
            reason: (error as? CloudFailure) == .secretsLocked ? .locked : .invalidRecord))
          if let prior = valid.first(where: { $0.key.location.file == key.location.file }) { records.append(prior) }
        }
      }
      waiting += snapshot.waiting.map { Signing.Waiting(file: $0.file, reason: $0.reason == .locked ? .locked : .unreadable) }
      return Snapshot(records: records, waiting: waiting)
    } catch {
      waiting.append(Signing.Waiting(file: nil, reason: .ownerUnavailable))
      return Snapshot(records: valid, waiting: waiting)
    }
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let isMac: Bool
    public let disposition: @Sendable (Record) async throws -> Keys.LocalState
    public let withWriter: Signing.Writer
    /// Existing encrypted keeper, including replaced/conflicting original bytes and all metadata.
    public let retain: @Sendable (Record) async throws -> Void
    public let open: @Sendable (Keys.Sealed) async throws -> Data
    /// Atomic owner write + readback. Enforce 0700 parents/0600 files, no symlinks, preserve
    /// replaced bytes for 30 days. Choose ancestry before clocks; never clobber a newer version.
    public let commit: @Sendable (Record, Data, String) async throws -> Keys.Outcome
    public init(paths: BackendArrivalPaths, isMac: Bool = true,
      disposition: @escaping @Sendable (Record) async throws -> Keys.LocalState,
      withWriter: @escaping Signing.Writer,
      retain: @escaping @Sendable (Record) async throws -> Void,
      open: @escaping @Sendable (Keys.Sealed) async throws -> Data,
      commit: @escaping @Sendable (Record, Data, String) async throws -> Keys.Outcome) {
      self.paths = paths; self.isMac = isMac; self.disposition = disposition; self.withWriter = withWriter
      self.retain = retain; self.open = open; self.commit = commit
    }
  }
  @TaskLocal public static var currentPlacement: Record?

  public static func place(_ records: [Record], ports: PlacePorts) async -> [Signing.Placement] {
    var results: [Signing.Placement] = []
    for record in records {
      do {
        try record.validate()
        let result = try await $currentPlacement.withValue(record) {
          try await ports.withWriter {
            switch try await ports.disposition(record) {
            case .notOnThisDevice, .onlyOnThisDevice, .syncOff:
              return Signing.Placement(recordId: record.key.identity.recordId, outcome: .suppressed)
            case .required: break
            }
            try await ports.retain(record)
            guard ports.isMac else { return Signing.Placement(recordId: record.key.identity.recordId, outcome: .macOnly) }
            let destination = try ports.paths.project(record.key.location.file)
            let bytes = try await ports.open(record.key.sealed)
            guard Int64(bytes.count) == record.key.sealed.rawBytes, Signing.hash(bytes) == record.key.sealed.rawSha256 else {
              throw Signing.Failure.checksum
            }
            let applied = try await ports.commit(record, bytes, destination)
            let outcome: Signing.Outcome
            switch applied {
            case .applied: outcome = .applied
            case .alreadyPresent: outcome = .alreadyPresent
            case .suppressed: outcome = .suppressed
            case .waiting, .keptVersion: outcome = .waiting
            }
            // Keeping bytes in history is safe but is not proof that this profile is usable here.
            return Signing.Placement(recordId: record.key.identity.recordId, outcome: outcome,
              reason: outcome == .waiting ? .verificationFailed : nil)
          }
        }
        results.append(result)
      } catch CloudFailure.secretsLocked {
        results.append(Signing.Placement(recordId: record.key.identity.recordId, outcome: .waiting, reason: .locked))
      } catch BackendNativeSigningOwner.Failure.unavailable(_) {
        results.append(Signing.Placement(recordId: record.key.identity.recordId, outcome: .waiting, reason: .ownerUnavailable))
      } catch {
        results.append(Signing.Placement(recordId: record.key.identity.recordId, outcome: .waiting, reason: .verificationFailed))
      }
    }
    return results
  }
  public static func placeRemoval(_ record: Record, removal: ArrivalRemoval,
    ports: Signing.RemovalPorts<Record>) async -> Signing.Placement {
    do {
      try record.validate()
      return try await Signing.applyRemoval(record, recordId: record.key.identity.recordId, removal: removal, ports: ports)
    } catch CloudFailure.secretsLocked {
      return Signing.Placement(recordId: record.key.identity.recordId, outcome: .waiting, reason: .locked)
    } catch {
      return Signing.Placement(recordId: record.key.identity.recordId, outcome: .waiting, reason: .verificationFailed)
    }
  }
}
