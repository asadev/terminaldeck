import Foundation
import Darwin
import TerminalDeckNativeCore

/// L5a is inert until L2g supplies these ports. It never opens a provider home, installs a hook,
/// starts a process, or changes a session on construction (in either host configuration).
public actor BackendArrivalAISettings {
  public typealias Fields = BackendArrivalAISettingsFields
  public typealias Format = Fields.Format
  public typealias Field = Fields.Field
  public typealias Binding = Fields.Binding
  public enum Scope: String, Codable, Sendable { case home, profile, project }
  public enum Role: String, Codable, Sendable { case settings, asset, rotatingAuthentication, instanceState }
  public enum Failure: Error, Equatable, Sendable {
    case incompleteInventory, duplicateIdentity, invalidRecord, settingsNotReady, verificationFailed, localCopySuppressed
  }

  /// Discovery belongs to the existing folder/profile/project owners. Enumerate every provider's
  /// default home, every app-owned profile home, project settings and all guard/skill/plugin assets.
  /// Identities come from those owners, never from a local absolute filename.
  /// Enumerate active sources only; Bin and retained-version stores are never discovery roots.
  public struct Source: Sendable {
    public let id: String
    public let provider: String
    public let profileId: String
    public let scope: Scope
    public let file: PortablePath
    public let format: Format
    public let role: Role
    public let beforeSession: Bool
    public let executable: Bool
    public let declarations: [Binding]
    public init(id: String, provider: String, profileId: String = "default", scope: Scope = .home,
                file: PortablePath, format: Format, role: Role = .settings, beforeSession: Bool = true,
                executable: Bool = false, declarations: [Binding] = []) {
      self.id = id
      self.provider = provider
      self.profileId = profileId
      self.scope = scope
      self.file = file
      self.format = format
      self.role = role
      self.beforeSession = beforeSession
      self.executable = executable
      self.declarations = declarations
    }
  }
  public struct Inventory: Sendable {
    public let sources: [Source]
    public let complete: Bool
    public init(sources: [Source], complete: Bool) { self.sources = sources; self.complete = complete }
  }

  public struct Original: Codable, Equatable, Sendable {
    public let reference: String
    public let sha256: String
    public let bytes: String
    /// Auth and device-endpoint exceptions retain the sanitized source, never forbidden bytes.
    public let sanitized: Bool
  }
  public struct Record: Codable, Equatable, Sendable {
    public let recordId: String
    public let provider: String
    public let profileId: String
    public let scope: Scope
    public let format: Format
    public let files: [PortablePath]
    public let fields: [String: Field]
    /// Sanitized template: no static key values, source endpoint, or rotating auth bytes.
    public let document: Data
    public let beforeSession: Bool
    public let executable: Bool
    public let rawBytes: Int64
    public let rawSha256: String
    public let normalizedSha256: String
    public let original: Original?
    public var secretRefs: [String] {
      let fieldRefs = fields.values.flatMap { field in field.bindings.compactMap { binding -> String? in
        if case .secret(let id) = binding.projection { return id }
        return nil
      } }
      return Array(Set(fieldRefs + (original.map { [$0.reference] } ?? []))).sorted(by: Fields.utf16Less)
    }
    public var pathFields: [PathField] {
      fields.keys.sorted(by: Fields.utf16Less).flatMap { key in
        (fields[key]?.bindings ?? []).compactMap { binding in
          if case .path(let path) = binding.projection {
            return PathField(pointer: key + binding.pointer, syntax: format == .toml ? .toml : .json, path: path)
          }
          return nil
        }
      }
    }
  }
  public struct Snapshot: Codable, Equatable, Sendable {
    public let records: [Record]
    public let complete: Bool
    public let excludedAuthenticationFiles: Int
    public let excludedAuthenticationFields: Int
    public let excludedLocalStateFiles: Int
    public init(records: [Record], complete: Bool, excludedAuthenticationFiles: Int = 0,
                excludedAuthenticationFields: Int = 0, excludedLocalStateFiles: Int = 0) {
      self.records = records
      self.complete = complete
      self.excludedAuthenticationFiles = excludedAuthenticationFiles
      self.excludedAuthenticationFields = excludedAuthenticationFields
      self.excludedLocalStateFiles = excludedLocalStateFiles
    }
    public var items: Int { records.count }
    public var assets: Int { records.filter { $0.format == .asset }.count }
    public var logicalBytes: Int64? {
      var total: Int64 = 0
      for record in records {
        let sum = total.addingReportingOverflow(record.rawBytes)
        if sum.overflow { return nil }
        total = sum.partialValue
      }
      return total
    }
  }
  public struct SecretInput: Sendable {
    public let recordId: String
    public let pointer: String
    public let bytes: Data
    public let sha256: String
  }
  public struct Asset: Sendable {
    public let secretRef: String
    public let rawBytes: Int64
    public let rawSha256: String
    public init(secretRef: String, rawBytes: Int64, rawSha256: String) {
      self.secretRef = secretRef; self.rawBytes = rawBytes; self.rawSha256 = rawSha256
    }
  }
  public enum CaptureDisposition: Sendable {
    case active
    /// A hand-deleted local file stays in the Cloud; do not read or recreate its local copy.
    case keepPublished
    /// Existing Cloud-only/Bin owners withhold this source; never republish it from disk.
    /// This is a local admission fact, not travelling deletion authority.
    case withheld
  }
  public struct CapturePorts: Sendable {
    public let inventory: @Sendable () async throws -> Inventory
    public let read: @Sendable (Source) async throws -> Data
    public let disposition: @Sendable (String) async throws -> CaptureDisposition
    /// Store through the existing locked keys owner, with stable refs for identical logical values.
    /// The bytes are never put in the ordinary settings record, logs, or error messages.
    /// These are backing objects for this one logical file, not duplicate inventory items.
    public let lock: @Sendable (SecretInput) async throws -> String
    /// The bulk/keys owner hashes and seals asset streams without materializing a large file here.
    public let asset: @Sendable (Source) async throws -> Asset
    public let paths: BackendArrivalPaths
    public init(inventory: @escaping @Sendable () async throws -> Inventory,
                read: @escaping @Sendable (Source) async throws -> Data,
                disposition: @escaping @Sendable (String) async throws -> CaptureDisposition,
                lock: @escaping @Sendable (SecretInput) async throws -> String,
                asset: @escaping @Sendable (Source) async throws -> Asset, paths: BackendArrivalPaths) {
      self.inventory = inventory; self.read = read; self.disposition = disposition; self.lock = lock; self.asset = asset; self.paths = paths
    }
  }

  /// Local deletion marks and Cloud-only copies remain with their existing owner. A missing file
  /// alone is never a delete, and these explicit marks must never be undone by arrival.
  public enum LocalState: Sendable {
    case available(record: Record?, revision: String?)
    case notOnThisDevice, onlyOnThisDevice
  }
  public struct Placement: Sendable {
    public let record: Record
    public let destination: String
    public let bytes: Data
    public let mode: UInt16
    public let expectedRevision: String?
  }
  public struct ReadBack: Sendable {
    public let bytes: Data
    public let mode: UInt16
    public init(bytes: Data, mode: UInt16) { self.bytes = bytes; self.mode = mode }
  }
  public struct AssetPlacement: Sendable {
    public let record: Record
    public let destination: String
    public let secretRef: String
    public let expectedRevision: String?
    public let mode: UInt16
  }
  public struct AssetReadBack: Sendable {
    public let rawBytes: Int64
    public let rawSha256: String
    public let mode: UInt16
    public init(rawBytes: Int64, rawSha256: String, mode: UInt16) {
      self.rawBytes = rawBytes; self.rawSha256 = rawSha256; self.mode = mode
    }
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    /// Return a snapshot of the latest local edits/stamps, with a revision covering disk bytes.
    public let current: @Sendable (String) async throws -> LocalState
    public let unlock: @Sendable (String) async throws -> Data
    public let instanceHook: @Sendable (String) async throws -> String
    /// The file owner must CAS expectedRevision, retain the replaced version for 30 days,
    /// enforce local deletion marks, make parent directories 0700, fsync + atomic rename,
    /// and persist merged field stamps with the file. A conflict throws versionChanged.
    public let commit: @Sendable (Placement) async throws -> Void
    public let readBack: @Sendable (Placement) async throws -> ReadBack
    /// Same CAS/version/fsync/local-mark rules as commit, using bulk streams. Return the digest
    /// of bytes read back at the destination, never the incoming descriptor echoed back.
    public let asset: @Sendable (AssetPlacement) async throws -> AssetReadBack
    public let readAsset: @Sendable (AssetPlacement) async throws -> AssetReadBack
    public init(paths: BackendArrivalPaths, current: @escaping @Sendable (String) async throws -> LocalState,
                unlock: @escaping @Sendable (String) async throws -> Data,
                instanceHook: @escaping @Sendable (String) async throws -> String,
                commit: @escaping @Sendable (Placement) async throws -> Void,
                readBack: @escaping @Sendable (Placement) async throws -> ReadBack,
                asset: @escaping @Sendable (AssetPlacement) async throws -> AssetReadBack,
                readAsset: @escaping @Sendable (AssetPlacement) async throws -> AssetReadBack) {
      self.paths = paths; self.current = current; self.unlock = unlock; self.instanceHook = instanceHook
      self.commit = commit; self.readBack = readBack; self.asset = asset; self.readAsset = readAsset
    }
  }
  public struct Requirement: Equatable, Sendable {
    public let recordId: String
    public let provider: String
    public let profileId: String
    public init(recordId: String, provider: String, profileId: String = "default") {
      self.recordId = recordId; self.provider = provider; self.profileId = profileId
    }
  }
  public enum Waiting: String, Codable, Sendable {
    case inventory, settings, keys, localCopySuppressed, conflict, integrity, unavailable, unsupported
  }
  public struct Status: Equatable, Sendable {
    public let generation: String?
    public let ready: Bool
    public let verified: Int
    public let waiting: [String: Waiting]
  }
  public struct PlaceResult: Sendable {
    public let verifiedRecords: [Record]
    public let waiting: [String: Waiting]
    public let status: Status
  }

  private var generation: String?
  private var requirements: [Requirement]?
  private var verified: Set<String> = []
  private var waiting: [String: Waiting] = [:]
  private var inventoryKnown = false
  private var selection = UUID()
  private var inFlight: UUID?

  public init() {}

  /// nil means unknown, [] means the catalog explicitly enumerated zero required settings.
  /// L2g calls this before making any local session construction port available.
  public func begin(generation: String, requirements: [Requirement]?) throws {
    guard !generation.isEmpty else { throw Failure.invalidRecord }
    if let requirements, Set(requirements.map(\.recordId)).count != requirements.count { throw Failure.duplicateIdentity }
    selection = UUID()
    self.generation = generation
    self.requirements = requirements
    verified = []
    waiting = [:]
    inventoryKnown = false
  }
  public func status(provider: String? = nil, profileId: String? = nil) -> Status {
    let required = requirements?.filter { (provider == nil || $0.provider == provider) && (profileId == nil || $0.profileId == profileId) }
    let ids = Set((required ?? []).map(\.recordId))
    var reasons: [String: Waiting] = [:]
    for id in ids where !verified.contains(id) { reasons[id] = waiting[id] ?? .settings }
    return Status(generation: generation, ready: generation != nil && required != nil && inventoryKnown && reasons.isEmpty,
                  verified: ids.intersection(verified).count, waiting: reasons)
  }
  public func beforeFirstLocalSession(provider: String, profileId: String = "default") throws {
    // Shared settings gate every profile's first session; a launch that needs only its own records uses status(recordIds:).
    guard status().ready, status(provider: provider, profileId: profileId).ready else { throw Failure.settingsNotReady }
  }

  public nonisolated static func capture(previous: [Record] = [], by: String, at: Int64, ports: CapturePorts) async throws -> Snapshot {
    try Task.checkCancellation()
    guard !by.isEmpty, at >= 0, at <= 9_007_199_254_740_991 else { throw Fields.Failure.invalidStamp }
    let inventory = try await ports.inventory()
    guard inventory.complete else { throw Failure.incompleteInventory }
    guard Set(inventory.sources.map(\.id)).count == inventory.sources.count,
          Set(previous.map(\.recordId)).count == previous.count,
          Set(inventory.sources.filter { !excludedAuthentication($0) && !excludedLocalState($0) }.map(\.file)).count == inventory.sources.filter({ !excludedAuthentication($0) && !excludedLocalState($0) }).count else { throw Failure.duplicateIdentity }
    var records: [Record] = [], excludedFiles = 0, excludedFields = 0, excludedLocal = 0
    var excludedIDs: Set<String> = []
    let prior = Dictionary(uniqueKeysWithValues: previous.map { ($0.recordId, $0) })
    for source in inventory.sources.sorted(by: { Fields.utf16Less($0.id, $1.id) }) {
      try Task.checkCancellation()
      try source.file.validate()
      // This check precedes read, including for an app-owned profile and a misleading source role.
      if excludedAuthentication(source) { excludedFiles += 1; excludedIDs.insert(source.id); continue }
      if excludedLocalState(source) { excludedLocal += 1; excludedIDs.insert(source.id); continue }
      guard !source.id.isEmpty, !source.provider.isEmpty, !source.profileId.isEmpty,
            source.file.segments.last != nil, (source.role == .asset) == (source.format == .asset),
            source.scope != .project || source.file.anchor == .project else { throw Failure.invalidRecord }
      if let old = prior[source.id] { try validate(old); try sameIdentity(old, source: source) }
      switch try await ports.disposition(source.id) {
      case .withheld: excludedIDs.insert(source.id); continue
      case .keepPublished:
        guard let old = prior[source.id] else { throw Failure.incompleteInventory }
        records.append(old); continue
      case .active: break
      }
      let bytes: Data
      let rawBytes: Int64
      let rawSha256: String
      let asset: Asset?
      if source.format == .asset {
        let found = try await ports.asset(source)
        guard found.rawBytes >= 0, validHash(found.rawSha256), validRef(found.secretRef) else { throw Failure.invalidRecord }
        asset = found; bytes = Data(); rawBytes = found.rawBytes; rawSha256 = found.rawSha256
      } else {
        bytes = try await ports.read(source); asset = nil; rawBytes = Int64(bytes.count); rawSha256 = hash(bytes)
      }
      let exclusionsBefore = excludedFields
      var values: [String: CloudValue] = [:], bindings: [String: [Binding]] = [:], document = Data()
      if let asset {
        let ref = asset.secretRef
        values[""] = CloudValue(.string("${TD_SECRET:" + ref + "}"))
        bindings[""] = [Binding(pointer: "", projection: .secret(ref))]
      } else {
        let parsed = try Fields.parse(bytes, format: source.format)
        guard Set(source.declarations.map(\.pointer)).count == source.declarations.count else { throw Fields.Failure.duplicateField }
        var declared = Dictionary(uniqueKeysWithValues: source.declarations.map { ($0.pointer, $0.projection) })
        if source.format == .json {
          var tree = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count).raw
          var global: [Binding] = []
          tree = try await sanitize(tree, pointer: "", key: "", source: source, ports: ports,
                              declared: &declared, bindings: &global, excluded: &excludedFields)
          let clean = try Fields.parse(CloudWire.canonical(CloudValue(tree)), format: .json)
          values = clean.values
          for binding in global {
            guard let owner = values.keys.first(where: { binding.pointer == $0 || binding.pointer.hasPrefix($0 + "/") }) else {
              throw Fields.Failure.missingBinding
            }
            bindings[owner, default: []].append(Binding(pointer: String(binding.pointer.dropFirst(owner.count)), projection: binding.projection))
          }
          document = clean.original
        } else {
          var omitted: Set<String> = []
          for (pointer, original) in parsed.values {
            let key = try Fields.components(pointer).last ?? ""
            if try Fields.components(pointer).contains(where: Fields.isRotatingAuthentication) {
              omitted.insert(pointer); excludedFields += 1; continue
            }
            let clean = try Fields.withoutAuthentication(original)
            let value = clean.value
            excludedFields += clean.excluded
            var transformed = value
            for leaf in try Fields.tokenLeaves(value) {
              let fullPointer = pointer + leaf.pointer
              let leafKey = leaf.keys.last ?? key
              let projection: Fields.Projection?
              if let declaration = declared.removeValue(forKey: fullPointer) {
                guard try Fields.isStringToken(leaf.value) else { throw Fields.Failure.missingBinding }
                if case .secret = declaration { throw Failure.invalidRecord }
                projection = declaration
              } else if let text = try Fields.tomlString(leaf.value), isPathKey(leafKey), text.hasPrefix("/") {
                projection = .path(try ports.paths.export(text))
              } else if (try Fields.components(pointer) + leaf.keys).contains(where: Fields.isStaticSecret) {
                projection = .secret(try await locked(CloudWire.canonical(leaf.value), source: source, pointer: fullPointer, ports: ports))
              } else if let text = try Fields.tomlString(leaf.value) {
                projection = try inferred(text, pointer: fullPointer, key: leafKey, source: source, paths: ports.paths)
              } else if try Fields.isStringToken(leaf.value), isPathKey(leafKey) || leafKey == "command" || leafKey == "args" {
                throw Fields.Failure.missingBinding
              } else { projection = nil }
              if let projection {
                transformed = try Fields.replacingToken(transformed, pointer: leaf.pointer, with: Fields.stringToken(placeholder(projection)))
                bindings[pointer, default: []].append(Binding(pointer: leaf.pointer, projection: projection))
              }
            }
            values[pointer] = transformed
          }
          document = try Fields.render(parsed, values: values, omitted: omitted)
        }
        guard declared.isEmpty else { throw Fields.Failure.missingBinding }
      }
      var fields: [String: Field] = [:]
      for (pointer, value) in values {
        let projections = (bindings[pointer] ?? []).sorted { Fields.utf16Less($0.pointer, $1.pointer) }
        if let old = prior[source.id]?.fields[pointer], old.value == value, old.bindings == projections { fields[pointer] = old }
        else {
          // A change made on top of a known stamp remains a descendant even if this clock moved back.
          let stamp = max(at, (prior[source.id]?.fields[pointer]?.changedAt ?? -1) + 1)
          guard stamp <= 9_007_199_254_740_991 else { throw Fields.Failure.invalidStamp }
          fields[pointer] = Field(value: value, changedAt: stamp, by: by, bindings: projections)
        }
      }
      // A shortened scan/document is never travelling deletion authority.
      fields = try Fields.merge(prior[source.id]?.fields ?? [:], fields)
      if source.format != .asset { document = try Fields.render(Fields.parse(document, format: source.format), values: fields.mapValues(\.value)) }
      let original: Original?
      if source.format == .asset { original = nil }
      else {
        let instanceLocal = bindings.values.flatMap { $0 }.contains { if case .instanceHook = $0.projection { return true }; return false }
        let sanitized = excludedFields != exclusionsBefore || instanceLocal
        let audit = sanitized ? document : bytes
        original = Original(reference: try await locked(audit, source: source, pointer: "$original", ports: ports),
                            sha256: hash(audit), bytes: String(audit.count), sanitized: sanitized)
      }
      let record = try makeRecord(id: source.id, provider: source.provider, profileId: source.profileId, scope: source.scope,
                                    format: source.format, file: source.file, fields: fields, document: document,
                                    beforeSession: source.beforeSession, executable: source.executable,
                                    rawBytes: rawBytes, rawSha256: rawSha256, original: original)
      try validate(record)
      records.append(record)
    }
    let captured = Set(records.map(\.recordId))
    for old in previous where !captured.contains(old.recordId) && !excludedIDs.contains(old.recordId) {
      if case .withheld = try await ports.disposition(old.recordId) { continue }
      try validate(old)
      records.append(old)
    }
    guard Set(records.flatMap(\.files)).count == records.count else { throw Failure.duplicateIdentity }
    return Snapshot(records: records.sorted { Fields.utf16Less($0.recordId, $1.recordId) }, complete: true,
                    excludedAuthenticationFiles: excludedFiles, excludedAuthenticationFields: excludedFields, excludedLocalStateFiles: excludedLocal)
  }

  /// Existing stores are actors. One admitted placement spans these awaits, with generation
  /// checks before writes/acknowledgements and a disk-owner CAS for concurrent external edits.
  public func place(_ snapshot: Snapshot, generation expectedGeneration: String, ports: PlacePorts) async throws -> PlaceResult {
    try await place(snapshot, generation: expectedGeneration, recordIds: nil, ports: ports)
  }

  /// Validate the exhaustive authenticated catalog even when a local launch
  /// needs only its selected homes/project. Unrelated settings remain pending.
  public func place(_ snapshot: Snapshot, generation expectedGeneration: String,
    recordIds: Set<String>?, ports: PlacePorts) async throws -> PlaceResult {
    guard generation == expectedGeneration, requirements != nil else { throw Failure.settingsNotReady }
    guard inFlight == nil else { throw CloudFailure.versionChanged }
    try Task.checkCancellation()
    let run = UUID(), selected = selection
    inFlight = run
    defer { if inFlight == run { inFlight = nil } }
    inventoryKnown = false
    guard snapshot.complete else { throw Failure.incompleteInventory }
    guard Set(snapshot.records.map(\.recordId)).count == snapshot.records.count,
          Set(snapshot.records.flatMap(\.files)).count == snapshot.records.count else { throw Failure.duplicateIdentity }
    let incomingIDs = Set(snapshot.records.map(\.recordId))
    // Requirements are the exhaustive P0 catalog, not a receiver's empty-home scan.
    guard let requirements, Set(requirements.map(\.recordId)).isSubset(of: incomingIDs),
          requirements.allSatisfy({ requirement in snapshot.records.contains(where: {
            $0.recordId == requirement.recordId && $0.provider == requirement.provider && $0.profileId == requirement.profileId && $0.beforeSession
          }) }),
          snapshot.records.filter(\.beforeSession).allSatisfy({ record in requirements.contains(where: { $0.recordId == record.recordId && $0.provider == record.provider && $0.profileId == record.profileId }) }) else {
      inventoryKnown = false
      throw Failure.incompleteInventory
    }
    if let recordIds, !recordIds.isSubset(of: incomingIDs) { throw Failure.incompleteInventory }
    let selectedIDs = recordIds ?? incomingIDs
    verified.subtract(selectedIDs)
    inventoryKnown = true
    var settled: [Record] = [], failures: [String: Waiting] = [:]
    for incoming in snapshot.records where selectedIDs.contains(incoming.recordId) {
      verified.remove(incoming.recordId)
      do {
        try Self.validate(incoming)
        let local: Record?, revision: String?
        let current = try await ports.current(incoming.recordId)
        try requireSelection(selected)
        switch current {
        case .notOnThisDevice, .onlyOnThisDevice: throw Failure.localCopySuppressed
        case .available(let record, let token): local = record; revision = token
        }
        let merged = try Self.merge(local, incoming)
        guard let file = merged.files.first else { throw Failure.invalidRecord }
        // Projection rejects traversal, symlink parents and case/reserved-name collisions.
        let destination = try ports.paths.project(file)
        let mode: UInt16 = merged.executable ? 0o700 : 0o600
        if merged.format == .asset {
          guard let ref = merged.secretRefs.first else { throw Failure.invalidRecord }
          let placement = AssetPlacement(record: merged, destination: destination, secretRef: ref, expectedRevision: revision, mode: mode)
          let checked: AssetReadBack
          if local?.fields == merged.fields { checked = try await ports.readAsset(placement) }
          else { checked = try await ports.asset(placement) }
          try requireSelection(selected)
          guard checked.rawBytes == merged.rawBytes, checked.rawSha256 == merged.rawSha256, checked.mode == mode else {
            throw Failure.verificationFailed
          }
        } else {
          let bytes = try await Self.materialize(merged, ports: ports)
          try requireSelection(selected)
          let placement = Placement(record: merged, destination: destination, bytes: bytes,
                                    mode: mode, expectedRevision: revision)
          // Receipt replay verifies what is there; it never rewrites a settled own version.
          if local?.fields != merged.fields { try await ports.commit(placement) }
          try requireSelection(selected)
          let checked = try await ports.readBack(placement)
          try requireSelection(selected)
          guard checked.bytes == bytes, checked.mode == placement.mode else { throw Failure.verificationFailed }
        }
        verified.insert(incoming.recordId)
        waiting.removeValue(forKey: incoming.recordId)
        settled.append(merged)
      } catch {
        try requireSelection(selected)
        let reason = Self.reason(error)
        failures[incoming.recordId] = reason
        waiting[incoming.recordId] = reason
      }
    }
    return PlaceResult(verifiedRecords: settled, waiting: failures, status: status())
  }

  public func status(recordIds: Set<String>) -> Status {
    let known = Set((requirements ?? []).map(\.recordId))
    var reasons: [String: Waiting] = [:]
    for id in recordIds where !verified.contains(id) { reasons[id] = waiting[id] ?? .settings }
    return .init(generation: generation,
      ready: generation != nil && requirements != nil && inventoryKnown && recordIds.isSubset(of: known) && reasons.isEmpty,
      verified: recordIds.intersection(verified).count, waiting: reasons)
  }

  private func requireSelection(_ expected: UUID) throws {
    try Task.checkCancellation()
    guard selection == expected else { throw Failure.settingsNotReady }
  }

  public nonisolated static func merge(_ local: Record?, _ incoming: Record) throws -> Record {
    try validate(incoming)
    guard let local else { return incoming }
    try validate(local)
    guard local.recordId == incoming.recordId, local.provider == incoming.provider, local.profileId == incoming.profileId,
          local.scope == incoming.scope, local.format == incoming.format, local.files == incoming.files,
          local.beforeSession == incoming.beforeSession, local.executable == incoming.executable else { throw CloudFailure.versionChanged }
    let fields = try Fields.merge(local.fields, incoming.fields)
    let document: Data
    if incoming.format == .asset { document = Data() }
    else {
      document = try Fields.render(Fields.parse(local.document, format: local.format), values: Fields.live(fields),
        omitted: Fields.removed(fields))
    }
    let rawOwner = incoming.format == .asset && fields[""] == local.fields[""] ? local : incoming
    return try makeRecord(id: incoming.recordId, provider: incoming.provider, profileId: incoming.profileId,
                          scope: incoming.scope, format: incoming.format, file: incoming.files[0], fields: fields,
                          document: document, beforeSession: incoming.beforeSession, executable: incoming.executable,
                          rawBytes: rawOwner.rawBytes, rawSha256: rawOwner.rawSha256, original: rawOwner.original)
  }

  private nonisolated static func materialize(_ record: Record, ports: PlacePorts) async throws -> Data {
    try await materialize(record, paths: ports.paths, unlock: ports.unlock, instanceHook: ports.instanceHook)
  }

  /// Stateless format projection shared with released settings delivery; no Arrival engine or catalogue is involved.
  nonisolated static func materialize(_ record: Record, paths: BackendArrivalPaths,
    unlock: @Sendable (String) async throws -> Data,
    instanceHook: @Sendable (String) async throws -> String) async throws -> Data {
    var values: [String: CloudValue] = [:]
    for (pointer, field) in record.fields where !field.isRemoved {
      try Task.checkCancellation()
      var value = field.value.raw
      var token = field.value
      for binding in field.bindings {
        let replacement: NativeRPCValue
        switch binding.projection {
        case .path(let path): replacement = .string(try paths.project(path))
        case .command(let command):
          replacement = .string(try paths.shellCommand(paths.invocation(command.tool, arguments: command.arguments), syntax: command.syntax))
        case .instanceHook(let id): replacement = .string(try await instanceHook(id))
        case .secret(let id):
          let bytes = try await unlock(id)
          let secret = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count)
          if record.format == .toml {
            token = try Fields.replacingToken(token, pointer: binding.pointer, with: secret)
            continue
          }
          replacement = secret.raw
        }
        if record.format == .toml {
          guard let text = replacement.string else { throw Failure.invalidRecord }
          token = try Fields.replacingToken(token, pointer: binding.pointer, with: Fields.stringToken(text))
        } else { value = try Fields.setting(value, pointer: binding.pointer, value: replacement) }
      }
      values[pointer] = record.format == .toml ? token : CloudValue(value)
    }
    return try Fields.render(Fields.parse(record.document, format: record.format), values: values,
      omitted: Fields.removed(record.fields))
  }

  private nonisolated static func sanitize(_ value: NativeRPCValue, pointer: String, key: String, source: Source,
                                          ports: CapturePorts, declared: inout [String: Fields.Projection],
                                          bindings: inout [Binding], excluded: inout Int, sensitive: Bool = false) async throws -> NativeRPCValue {
    let value = pointer.isEmpty ? try withoutAuthentication(value, excluded: &excluded) : value
    if let projection = declared.removeValue(forKey: pointer) {
      guard value.string != nil else { throw Fields.Failure.missingBinding }
      if case .secret = projection { throw Failure.invalidRecord }
      guard !Fields.isRotatingAuthentication(key) else { throw Fields.Failure.unsafeAuthentication }
      bindings.append(Binding(pointer: pointer, projection: projection))
      return .string(placeholder(projection))
    }
    if let text = value.string, isPathKey(key), text.hasPrefix("/") {
      let projection = Fields.Projection.path(try ports.paths.export(text))
      bindings.append(Binding(pointer: pointer, projection: projection))
      return .string(placeholder(projection))
    }
    if (sensitive || Fields.isStaticSecret(key)), value.fields == nil, value.elements == nil, !value.isNullish {
      let ref = try await locked(CloudWire.canonical(CloudValue(value)), source: source, pointer: pointer, ports: ports)
      bindings.append(Binding(pointer: pointer, projection: .secret(ref)))
      return .string(placeholder(.secret(ref)))
    }
    if let fields = value.fields {
      var output: [NativeRPCValue.Field] = []
      for field in fields {
        if Fields.isRotatingAuthentication(field.key) { excluded += 1; continue }
        output.append(.init(field.key, try await sanitize(field.value, pointer: pointer + "/" + Fields.escape(field.key), key: field.key,
                                                   source: source, ports: ports, declared: &declared, bindings: &bindings, excluded: &excluded, sensitive: sensitive || Fields.isStaticSecret(key))))
      }
      return .object(output)
    }
    if let array = value.elements {
      var output: [NativeRPCValue] = []
      for (index, child) in array.enumerated() {
        output.append(try await sanitize(child, pointer: pointer + "/" + String(index), key: key, source: source, ports: ports,
                                         declared: &declared, bindings: &bindings, excluded: &excluded, sensitive: sensitive || Fields.isStaticSecret(key)))
      }
      return .array(output)
    }
    if let text = value.string, let projection = try inferred(text, pointer: pointer, key: key, source: source, paths: ports.paths) {
      bindings.append(Binding(pointer: pointer, projection: projection))
      return .string(placeholder(projection))
    }
    return value
  }

  nonisolated static func inferred(_ text: String, pointer: String, key: String, source: Source, paths: BackendArrivalPaths) throws -> Fields.Projection? {
    if text.contains("hook-endpoint.conf") || text.contains("hook.sock") { throw Fields.Failure.missingBinding }
    let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
    if normalized == "command", pointer.contains("/hooks/"), text.contains("/") || text.contains("${CLAUDE_PROJECT_DIR}") {
      return .command(try portableCommand(text, source: source, paths: paths))
    }
    if (isPathKey(key) || normalized == "args" || normalized == "command"), text.hasPrefix("/") {
      return .path(try paths.export(text))
    }
    if normalized == "command", text.contains("/") || text.contains("${CLAUDE_PROJECT_DIR}") {
      return .command(try portableCommand(text, source: source, paths: paths))
    }
    return nil
  }
  private nonisolated static func portableCommand(_ text: String, source: Source, paths: BackendArrivalPaths) throws -> Fields.Command {
    let words = try Fields.posixWords(text)
    guard let executable = words.first, !executable.isEmpty, !executable.contains("="), !executable.contains("/") else {
      throw Fields.Failure.missingBinding
    }
    let arguments: [PortableArg] = try words.dropFirst().map { argument in
      if argument.hasPrefix("/") { return .path(try paths.export(argument)) }
      if argument.hasPrefix("~/") {
        return .path(try PortablePath(anchor: .home, segments: argument.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false).map(String.init)))
      }
      let prefix = "${CLAUDE_PROJECT_DIR}/"
      if argument.hasPrefix(prefix) {
        guard source.file.anchor == .project else { throw Fields.Failure.missingBinding }
        let parts = argument.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return .path(try PortablePath(anchor: .project, projectId: source.file.projectId, rootId: source.file.rootId, segments: parts))
      }
      guard !argument.contains("=/") else { throw Fields.Failure.missingBinding }
      return .literal(argument)
    }
    return Fields.Command(tool: ToolRef(toolId: executable), arguments: arguments)
  }
  nonisolated static func placeholder(_ projection: Fields.Projection) -> String {
    switch projection {
    case .path(let path): return path.template
    case .command: return "${TD_COMMAND}"
    case .secret(let id): return "${TD_SECRET:" + id + "}"
    case .instanceHook: return "${TD_INSTANCE_HOOK}"
    }
  }
  private nonisolated static func locked(_ bytes: Data, source: Source, pointer: String, ports: CapturePorts) async throws -> String {
    try Task.checkCancellation()
    let id = try await ports.lock(SecretInput(recordId: source.id, pointer: pointer, bytes: bytes, sha256: hash(bytes)))
    guard validRef(id) else { throw Failure.invalidRecord }
    return id
  }
  private nonisolated static func containsAuthenticationAssignment(_ text: String) -> Bool {
    Fields.assignmentKeys(text).contains(where: Fields.isRotatingAuthentication)
  }
  private nonisolated static func containsSecretAssignment(_ text: String) -> Bool {
    Fields.assignmentKeys(text).contains(where: Fields.isStaticSecret)
  }
  private nonisolated static func excludedLocalState(_ source: Source) -> Bool {
    if source.role == .instanceState { return true }
    let name = source.file.segments.last?.lowercased() ?? ""
    return ["hook-endpoint.conf", "hook.sock", "hook.token"].contains(name) || [".sock", ".socket", ".pid", ".lock"].contains { name.hasSuffix($0) }
  }
  private nonisolated static func excludedAuthentication(_ source: Source) -> Bool {
    if source.role == .rotatingAuthentication { return true }
    let name = source.file.segments.last?.lowercased() ?? ""
    switch source.provider.lowercased() {
    case "codex": return name == "auth.json"
    case "claude": return name == ".credentials.json"
    case "gemini": return ["oauth_creds.json", "google_accounts.json"].contains(name)
    default: return false
    }
  }
  private nonisolated static func sameIdentity(_ old: Record, source: Source) throws {
    guard old.provider == source.provider, old.profileId == source.profileId, old.scope == source.scope,
          old.files == [source.file], old.format == source.format else { throw CloudFailure.versionChanged }
  }
  nonisolated static func makeRecord(id: String, provider: String, profileId: String, scope: Scope, format: Format,
                                            file: PortablePath, fields: [String: Field], document: Data, beforeSession: Bool,
                                            executable: Bool, rawBytes: Int64, rawSha256: String, original: Original?) throws -> Record {
    let normalized = try normalizedHash(fields)
    return Record(recordId: id, provider: provider, profileId: profileId, scope: scope, format: format, files: [file], fields: fields,
                  document: document, beforeSession: beforeSession, executable: executable, rawBytes: rawBytes,
                  rawSha256: rawSha256, normalizedSha256: normalized, original: original)
  }
  public nonisolated static func validate(_ record: Record) throws {
    guard !record.recordId.isEmpty, !record.provider.isEmpty, !record.profileId.isEmpty, record.files.count == 1,
          record.rawBytes >= 0, validHash(record.rawSha256),
          try normalizedHash(record.fields) == record.normalizedSha256 else { throw Failure.invalidRecord }
    if let original = record.original {
      guard validRef(original.reference), validHash(original.sha256), let count = Int64(original.bytes), count >= 0,
            String(count) == original.bytes, original.sanitized || (original.sha256 == record.rawSha256 && count == record.rawBytes) else { throw Failure.invalidRecord }
    }
    try record.files[0].validate()
    guard !record.files[0].segments.isEmpty, record.scope != .project || record.files[0].anchor == .project else { throw Failure.invalidRecord }
    let probe = Source(id: record.recordId, provider: record.provider, profileId: record.profileId, scope: record.scope,
                       file: record.files[0], format: record.format)
    guard !excludedAuthentication(probe), !excludedLocalState(probe) else { throw Fields.Failure.unsafeAuthentication }
    for (pointer, field) in record.fields {
      try Fields.validate(field)
      if field.isRemoved {
        guard record.format != .asset else { throw Failure.invalidRecord }
        continue
      }
      try validateBindings(field, format: record.format)
      if record.format != .asset {
        let key = try Fields.components(pointer).last ?? ""
        if record.format == .toml {
          for leaf in try Fields.tokenLeaves(field.value) {
            let sensitive = (try Fields.components(pointer) + leaf.keys).contains(where: Fields.isStaticSecret)
            if !field.bindings.contains(where: { $0.pointer == leaf.pointer }), sensitive, !BackendCloudAISettingsSealed.whole {
              throw Failure.invalidRecord
            }
            guard !leaf.keys.contains(where: Fields.isRotatingAuthentication) else { throw Fields.Failure.unsafeAuthentication }
          }
        } else {
          let sensitive = try Fields.components(pointer).dropLast().contains(where: Fields.isStaticSecret)
          try sanitizedValue(field.value.raw, key: key, pointer: "", bindings: field.bindings, format: record.format, sensitive: sensitive)
        }
      }
    }
    if record.format == .asset {
      guard record.document.isEmpty, record.original == nil, record.fields.count == 1, let field = record.fields[""], field.bindings.count == 1,
            field.bindings[0].pointer.isEmpty, case .secret(let id) = field.bindings[0].projection, validRef(id),
            field.value == CloudValue(.string(placeholder(.secret(id)))) else { throw Failure.invalidRecord }
    } else {
      guard record.original != nil || BackendCloudAISettingsSealed.whole else { throw Failure.invalidRecord }
      let parsed = try Fields.parse(record.document, format: record.format)
      guard parsed.values == Fields.live(record.fields) else { throw Failure.invalidRecord }
      for pointer in record.fields.keys {
        guard !(try Fields.components(pointer)).contains(where: Fields.isRotatingAuthentication) else { throw Fields.Failure.unsafeAuthentication }
      }
    }
  }
  private nonisolated static func validateBindings(_ field: Field, format: Format) throws {
    for binding in field.bindings {
      switch binding.projection {
      case .path(let path): try path.validate()
      case .secret(let id): guard validRef(id) else { throw Failure.invalidRecord }
      case .instanceHook(let id): guard !id.isEmpty, !id.contains("\0") else { throw Failure.invalidRecord }
      case .command(let command):
        guard !command.tool.toolId.isEmpty, command.syntax == .posixArgv || command.syntax == .powershellArgv else { throw Failure.invalidRecord }
      }
      let expected = NativeRPCValue.string(placeholder(binding.projection))
      if format == .toml {
        let leaf = try Fields.tokenLeaves(field.value).first(where: { $0.pointer == binding.pointer })
        guard let leaf, try Fields.tomlString(leaf.value) == expected.string else { throw Failure.invalidRecord }
      } else {
        var current = field.value.raw
        for part in try Fields.components(binding.pointer) {
          if let array = current.elements {
            guard let index = Int(part), array.indices.contains(index) else { throw Failure.invalidRecord }
            current = array[index]
          } else { current = current[part] }
        }
        guard current == expected else { throw Failure.invalidRecord }
      }
    }
    for binding in field.bindings where field.bindings.contains(where: { $0.pointer != binding.pointer && $0.pointer.hasPrefix(binding.pointer + "/") }) {
      throw Failure.invalidRecord
    }
  }
  private nonisolated static func sanitizedValue(_ value: NativeRPCValue, key: String, pointer: String,
                                                bindings: [Binding], format: Format, sensitive: Bool = false) throws {
    if Fields.isRotatingAuthentication(key) { throw Fields.Failure.unsafeAuthentication }
    if bindings.contains(where: { $0.pointer == pointer }) { return }
    if (sensitive || Fields.isStaticSecret(key)), value.fields == nil, value.elements == nil, !value.isNullish, !BackendCloudAISettingsSealed.whole { throw Failure.invalidRecord }
    if format == .toml {
      let token = String(decoding: try Fields.tomlBytes(CloudValue(value)), as: UTF8.self)
      guard !containsAuthenticationAssignment(token), !containsSecretAssignment(token) else { throw Fields.Failure.unsafeAuthentication }
      return
    }
    if let fields = value.fields {
      for field in fields {
        try sanitizedValue(field.value, key: field.key, pointer: pointer + "/" + Fields.escape(field.key), bindings: bindings, format: format, sensitive: sensitive || Fields.isStaticSecret(key))
      }
    }
    if let elements = value.elements {
      for (index, child) in elements.enumerated() {
        try sanitizedValue(child, key: "", pointer: pointer + "/" + String(index), bindings: bindings, format: format, sensitive: sensitive || Fields.isStaticSecret(key))
      }
    }
  }
  private struct NormalizedField: Encodable {
    let value: CloudValue
    let bindings: [Binding]
    let removed: Bool?
  }
  private nonisolated static func normalizedHash(_ fields: [String: Field]) throws -> String {
    hash(try CloudWire.canonical(fields.mapValues { NormalizedField(value: $0.value, bindings: $0.bindings, removed: $0.removed) }))
  }
  private nonisolated static func validHash(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private nonisolated static func validRef(_ value: String) -> Bool {
    !value.isEmpty && !value.contains(where: { "{}\0\r\n".contains($0) })
  }
  private nonisolated static func isPathKey(_ key: String) -> Bool {
    let key = key.lowercased().filter { $0.isLetter || $0.isNumber }
    return ["cwd", "workingdirectory", "path", "script", "executable", "configdir", "directory", "identityfile"].contains(key) || key.hasSuffix("path") || key.hasSuffix("file") || key.hasSuffix("directory")
  }
  nonisolated static func withoutAuthentication(_ value: NativeRPCValue, excluded: inout Int) throws -> NativeRPCValue {
    if let fields = value.fields {
      var output: [NativeRPCValue.Field] = []
      for field in fields {
        if Fields.isRotatingAuthentication(field.key) { excluded += 1; continue }
        output.append(.init(field.key, try withoutAuthentication(field.value, excluded: &excluded)))
      }
      return .object(output)
    }
    if let array = value.elements {
      var output: [NativeRPCValue] = []
      for child in array { output.append(try withoutAuthentication(child, excluded: &excluded)) }
      return .array(output)
    }
    return value
  }
  private nonisolated static func hash(_ data: Data) -> String { BackendCloudBrainMemoryHash.bytes(data) }
  private nonisolated static func reason(_ error: Error) -> Waiting {
    if let error = error as? CloudFailure {
      switch error {
      case .secretsLocked, .gateClosed: return .keys
      case .versionChanged, .idReused: return .conflict
      case .checksumMismatch: return .integrity
      case .unsupportedFormat: return .unsupported
      default: return .unavailable
      }
    }
    if let error = error as? Failure {
      switch error {
      case .localCopySuppressed: return .localCopySuppressed
      case .verificationFailed, .invalidRecord, .duplicateIdentity: return .integrity
      case .incompleteInventory: return .inventory
      case .settingsNotReady: return .settings
      }
    }
    if error is Fields.Failure || error is ArrivalPathFailure { return .unsupported }
    return .unavailable
  }
}

extension BackendArrivalAISettings.Record {
  private enum CodingKeys: String, CodingKey {
    case recordId, provider, profileId, scope, format, files, fields, document, beforeSession, executable
    case rawBytes, rawSha256, normalizedSha256, secretRefs, pathFields, original
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(recordId, forKey: .recordId)
    try c.encode(provider, forKey: .provider)
    try c.encode(profileId, forKey: .profileId)
    try c.encode(scope, forKey: .scope)
    try c.encode(format, forKey: .format)
    try c.encode(files, forKey: .files)
    try c.encode(fields, forKey: .fields)
    try c.encode(document, forKey: .document)
    try c.encode(beforeSession, forKey: .beforeSession)
    try c.encode(executable, forKey: .executable)
    try c.encode(String(rawBytes), forKey: .rawBytes)
    try c.encode(rawSha256, forKey: .rawSha256)
    try c.encode(normalizedSha256, forKey: .normalizedSha256)
    try c.encodeIfPresent(original, forKey: .original)
    try c.encode(secretRefs, forKey: .secretRefs)
    try c.encode(pathFields, forKey: .pathFields)
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let count = try c.decode(String.self, forKey: .rawBytes)
    guard let bytes = Int64(count), bytes >= 0, String(bytes) == count else { throw BackendArrivalAISettings.Failure.invalidRecord }
    self.init(recordId: try c.decode(String.self, forKey: .recordId), provider: try c.decode(String.self, forKey: .provider),
              profileId: try c.decode(String.self, forKey: .profileId), scope: try c.decode(BackendArrivalAISettings.Scope.self, forKey: .scope),
              format: try c.decode(BackendArrivalAISettings.Format.self, forKey: .format), files: try c.decode([PortablePath].self, forKey: .files),
              fields: try c.decode([String: BackendArrivalAISettings.Field].self, forKey: .fields), document: try c.decode(Data.self, forKey: .document),
              beforeSession: try c.decode(Bool.self, forKey: .beforeSession), executable: try c.decode(Bool.self, forKey: .executable),
              rawBytes: bytes, rawSha256: try c.decode(String.self, forKey: .rawSha256), normalizedSha256: try c.decode(String.self, forKey: .normalizedSha256), original: try c.decodeIfPresent(BackendArrivalAISettings.Original.self, forKey: .original))
    guard try c.decode([String].self, forKey: .secretRefs) == secretRefs,
          try c.decode([PathField].self, forKey: .pathFields) == pathFields else { throw BackendArrivalAISettings.Failure.invalidRecord }
    try BackendArrivalAISettings.validate(self)
  }
}

extension BackendArrivalAISettings {
  /// Installed only by the real B1 file owner for an exact original/target.
  /// It rechecks revision, marks and choices at its final synchronous write.
  /// If it holds the account lock, it enters W4.withAttachmentMutation before work.
  public typealias FileMutation = @Sendable (URL, Data?, () throws -> Void) throws -> Void
  @TaskLocal public static var fileMutation: FileMutation?
  @TaskLocal private static var reservedFileMutation: FileMutation?

  /// G02 owns the reservation, including the ordinary writer/session exclusion.
  /// This scope only carries that reservation to the final synchronous writer.
  /// A grant is the original serving authority's capability, never a new grant.
  public nonisolated static func withReservedFileMutation<T: Sendable>(
    files: BackendArrivalB1FileAuthority, sourceId: String, entry: ArrivalEntry,
    destination: URL, expected: Data?, paths: BackendArrivalPaths, authority: BackendArrivalW4AI.Authority,
    grant: BackendArrivalB10Scope? = nil,
    operation: @Sendable () async throws -> T
  ) async throws -> T {
    try await authority.check()
    try entry.validate()
    guard entry.kind == "ai-settings", entry.removed == nil,
      destination.isFileURL, destination.path == destination.standardizedFileURL.path,
      grant == nil || grant?.subject == authority.subject else { throw ArrivalFailure.identityMismatch }
    if let grant { try grant.withCurrentGrant {} }
    guard let path = entry.path, try paths.project(path) == destination.path else { throw ArrivalFailure.identityMismatch }
    let keys = BackendArrivalW3Keys.mutationAuthority
    if let keys, keys.account !== authority.lifetime { throw ArrivalFailure.identityMismatch }
    let reservation = try await files.reserveArrivalOwner(sourceId: sourceId, entry: entry, lifetime: authority.lifetime)
    do {
      let commit: FileMutation = { target, previous, work in
        guard target.standardizedFileURL == destination, previous == expected else { throw CloudFailure.versionChanged }
        try reservation.withCommit {
          // The account is acquired by G02. Only acquire the two attachment
          // fences here; neither S15's presence nor a preflight is acquisition.
          try withFileAttachments(authority: authority, keys: keys, grant: grant) {
            guard try paths.project(path) == destination.path else { throw ArrivalFailure.identityMismatch }
            try requireFileBytes(at: destination, expected: expected)
            try work()
          }
        }
      }
      let result = try await $reservedFileMutation.withValue(commit) {
        try await authority.call(operation)
      }
      await reservation.release()
      return result
    } catch {
      await reservation.release()
      throw error
    }
  }

  nonisolated static func withFileAttachments<T>(authority: BackendArrivalW4AI.Authority,
    keys: BackendArrivalW3Keys.MutationAuthority?, grant: BackendArrivalB10Scope?,
    _ operation: () throws -> T) throws -> T {
    if let keys, keys.account !== authority.lifetime { throw ArrivalFailure.identityMismatch }
    if let grant {
      guard grant.subject == authority.subject else { throw ArrivalFailure.identityMismatch }
      return try grant.withCurrentGrant {
        try withFileAttachments(authority: authority, keys: keys, grant: nil, operation)
      }
    }
    return try BackendArrivalW3Keys.$mutationAuthority.withValue(nil) {
      try authority.withAttachmentMutation(under: authority.lifetime) {
        try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
          try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
        }
      }
    }
  }

  private nonisolated static func requireFileBytes(at file: URL, expected: Data?) throws {
    let actual = try BackendAccountFiles.boundedRead(file, maximum: Int.max)
    guard actual == expected else { throw CloudFailure.versionChanged }
  }

  public nonisolated static func withCurrentFileMutation<T>(at destination: URL, expected: Data?,
    _ operation: () throws -> T) throws -> T {
    if let reserved = reservedFileMutation {
      // A malformed adapter must not report success without invoking the writer,
      // or invoke it twice after the first irreversible filesystem operation.
      var result: Result<T, Error>?
      try reserved(destination, expected) {
        guard result == nil else { throw CloudFailure.versionChanged }
        do { result = .success(try operation()) }
        catch { result = .failure(error); throw error }
      }
      guard let result else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
      return try result.get()
    }
    if BackendArrivalW4AI.mutationAuthority == nil && BackendArrivalW3Keys.mutationAuthority == nil {
      let lease = try BackendAccountWriterLease(file: destination)
      return try withExtendedLifetime(lease) { try BackendArrivalW4AI.withCurrentOwnerMutation(operation) }
    }
    guard let owner = fileMutation else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    var answer: Result<T, Error>?
    try owner(destination, expected) {
      guard answer == nil else { throw CloudFailure.versionChanged }
      do { answer = .success(try BackendArrivalW4AI.withCurrentOwnerMutation(operation)) }
      catch { answer = .failure(error); throw error }
    }
    guard let answer else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    return try answer.get()
  }

  /// Uses the existing file-source walker over the current owners' declared
  /// homes and registered roots. No active-profile filter, home discovery,
  /// text-only asset filter, log suffix filter or retained-version root.
  public nonisolated static func ownedInventory(homes: [BackendCloudBrainProviderHome],
    projects: [BackendCloudBrainProjectRoot], paths: BackendArrivalPaths,
    declarations: @Sendable (Source, URL) throws -> [Binding]) throws -> Inventory {
    guard Set(homes.map { $0.provider + "\0" + $0.profileId }).count == homes.count,
      Set(projects.map { $0.projectId + "\0" + $0.rootId }).count == projects.count else { throw Failure.duplicateIdentity }
    var found: [Source] = []
    var identities = Set<String>()
    var files = Set<PortablePath>()
    let settings: [String: [String: Format]] = [
      "claude": ["settings.json": .json, "settings.local.json": .json],
      "codex": ["config.toml": .toml, "hooks.json": .json],
      "gemini": ["settings.json": .json],
      "agents": [:]
    ]
    let additionalAssets: [String: [String]] = [
      "claude": ["rules/**", "commands/**", "plugins/**"],
      "codex": ["agents/**", "rules/**", "plugins/**"],
      "gemini": ["commands/**", "extensions/**", "agents/**"],
      "agents": []
    ]
    func walk(source: BackendCloudBrainFilesSource, provider: String, profile: String,
      scope: Scope, formats: [String: Format]) throws {
      let cut = BackendCloudBrainFilesWalk.run(source)
      guard cut.reliable, cut.blocked.isEmpty else { throw Failure.incompleteInventory }
      for relative in cut.files {
        try Task.checkCancellation()
        let file = source.root.appendingPathComponent(relative)
        let portable = try paths.export(file.path)
        guard try paths.project(portable) == file.path else { throw Failure.incompleteInventory }
        let id = "file/" + source.sourceId + "/" + relative
        guard identities.insert(id).inserted, files.insert(portable).inserted else { throw Failure.duplicateIdentity }
        let format = formats[relative] ?? .asset
        let executable = FileManager.default.isExecutableFile(atPath: file.path)
        let candidate = Source(id: id, provider: provider, profileId: profile, scope: scope,
          file: portable, format: format, role: format == .asset ? .asset : .settings,
          beforeSession: true, executable: executable)
        found.append(.init(id: id, provider: provider, profileId: profile, scope: scope,
          file: portable, format: format, role: candidate.role, beforeSession: candidate.beforeSession,
          executable: executable, declarations: try declarations(candidate, file)))
      }
    }
    for home in homes {
      guard let known = BackendCloudBrainInstructions.homeIncludes[home.provider],
        let formats = settings[home.provider], let assets = additionalAssets[home.provider] else { throw Failure.incompleteInventory }
      let source = BackendCloudBrainFilesSource(
        sourceId: "home/" + home.provider + "/" + BackendCloudBrainFilesNames.token(home.profileId), root: home.home,
        include: known + Array(formats.keys) + assets, exclude: BackendCloudBrainFilesNames.locks,
        optional: false, projection: .archiveOnly("owner inventory"))
      try walk(source: source, provider: home.provider, profile: home.profileId,
        scope: home.profileId == BackendAccountProfile.systemID(home.provider) ? .home : .profile, formats: formats)
    }
    for project in projects {
      guard UUID(uuidString: project.rootId) != nil else { throw Failure.incompleteInventory }
      for provider in ["claude", "codex", "gemini", "agents"] {
        let prefix = "." + provider + "/"
        let formats = Dictionary(uniqueKeysWithValues: (settings[provider] ?? [:]).map { (prefix + $0.key, $0.value) })
        let instructions = BackendCloudBrainInstructions.projectIncludes.filter { $0.hasPrefix(prefix) }
        let assets = (additionalAssets[provider] ?? []).map { prefix + $0 }
        let rules = provider == "claude" ? ["CLAUDE.md"] : provider == "codex" ? ["AGENTS.md"] : provider == "gemini" ? ["GEMINI.md"] : []
        let source = BackendCloudBrainFilesSource(sourceId: "project/" + project.rootId.lowercased() + "/" + provider,
          root: project.path, include: instructions + rules + Array(formats.keys) + assets,
          exclude: BackendCloudBrainFilesNames.locks, optional: false, projection: .archiveOnly("owner inventory"))
        try walk(source: source, provider: provider, profile: "project", scope: .project, formats: formats)
      }
    }
    return .init(sources: found.sorted { Fields.utf16Less($0.id, $1.id) }, complete: true)
  }

  /// Adapters retain this whole value in the existing encrypted settings owner.
  /// The immutable entry, parents, author, stamps and material references survive
  /// replay. No version is derived from the clock or from a local filename.
  public struct PendingOriginal: Codable, Equatable, Sendable {
    public let original: OwnedOriginal
    public let expectedSHA256: String?
    public init(original: OwnedOriginal, expectedSHA256: String?) {
      self.original = original
      self.expectedSHA256 = expectedSHA256
    }
  }
  public struct OwnedOriginal: Codable, Equatable, Sendable {
    public let record: Record
    public let entry: ArrivalEntry
    public let diskSHA256: String
    /// nil is retained unknown provenance from an older store, not a fabricated
    /// first author. Imported associations are carried unchanged in AGS custody.
    public let fieldOriginals: [String: FieldOriginal]?
    public let assetOriginal: AssetOriginal?
    public let contentOriginal: ArrivalPinnedRangeStage.Original?
    public init(record: Record, entry: ArrivalEntry, diskSHA256: String,
      fieldOriginals: [String: FieldOriginal]? = nil, assetOriginal: AssetOriginal? = nil,
      contentOriginal: ArrivalPinnedRangeStage.Original? = nil) throws {
      try BackendArrivalAISettings.validate(record)
      try entry.validate()
      guard entry.kind == "ai-settings", entry.recordId == record.recordId,
        diskSHA256.count == 64, diskSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw Failure.invalidRecord
      }
      self.record = record
      self.entry = entry
      self.diskSHA256 = diskSHA256
      if let fieldOriginals {
        guard Set(fieldOriginals.keys).isSubset(of: Set(record.fields.keys)) else { throw Failure.invalidRecord }
        for (pointer, original) in fieldOriginals {
          guard let field = record.fields[pointer] else { throw Failure.invalidRecord }
          try original.validate(field: field)
        }
      }
      self.fieldOriginals = fieldOriginals
      if let assetOriginal {
        guard record.format == .asset, record.secretRefs == [assetOriginal.reference],
          assetOriginal.pinned.rawBytes == record.rawBytes,
          assetOriginal.pinned.rawSha256 == record.rawSha256,
          assetOriginal.pinned.storageClass == .secrets, assetOriginal.pinned.keyEpoch > 0,
          !assetOriginal.pinned.sourceId.isEmpty, !assetOriginal.pinned.originalId.isEmpty else { throw Failure.invalidRecord }
      }
      self.assetOriginal = assetOriginal
      if let contentOriginal {
        guard contentOriginal.rawBytes == entry.rawBytes.value, contentOriginal.rawSha256 == entry.rawSha256,
          contentOriginal.storageClass == entry.storageClass, contentOriginal.keyEpoch == entry.keyEpoch,
          !contentOriginal.sourceId.isEmpty, !contentOriginal.originalId.isEmpty else { throw Failure.invalidRecord }
      }
      self.contentOriginal = contentOriginal
    }

    private enum CodingKeys: String, CodingKey { case record, entry, diskSHA256, fieldOriginals, assetOriginal, contentOriginal }
    public init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      try self.init(record: values.decode(Record.self, forKey: .record),
        entry: values.decode(ArrivalEntry.self, forKey: .entry),
        diskSHA256: values.decode(String.self, forKey: .diskSHA256),
        fieldOriginals: values.decodeIfPresent([String: FieldOriginal].self, forKey: .fieldOriginals),
        assetOriginal: values.decodeIfPresent(AssetOriginal.self, forKey: .assetOriginal),
        contentOriginal: values.decodeIfPresent(ArrivalPinnedRangeStage.Original.self, forKey: .contentOriginal))
    }
  }

  public struct AssetOriginal: Codable, Equatable, Sendable {
    public let reference: String
    public let pinned: ArrivalPinnedRangeStage.Original
    public init(reference: String, pinned: ArrivalPinnedRangeStage.Original) {
      self.reference = reference; self.pinned = pinned
    }
  }

  public struct FieldOriginal: Codable, Equatable, Sendable {
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public let fieldSHA256: String
    public init(versionId: String, parents: [String], originDeviceId: String,
      modifiedAt: Int64, fieldSHA256: String) {
      self.versionId = versionId; self.parents = parents; self.originDeviceId = originDeviceId
      self.modifiedAt = modifiedAt; self.fieldSHA256 = fieldSHA256
    }
    fileprivate func validate(field: Field) throws {
      try CloudArrivalWire.uuid(versionId)
      try CloudArrivalWire.uuid(originDeviceId)
      for parent in parents { try CloudArrivalWire.uuid(parent) }
      guard Set(parents).count == parents.count, !parents.contains(versionId), modifiedAt >= 0,
        modifiedAt <= 9_007_199_254_740_991,
        fieldSHA256 == CloudSecretsCrypto.hash(try CloudWire.canonical(field)) else { throw Failure.invalidRecord }
    }
  }

  /// Only a genuinely new local admission uses this operation. The version and
  /// parents are supplied by the real author, never minted by a scan or a clock.
  public nonisolated static func localOriginal(record: Record, entry: ArrivalEntry,
    diskSHA256: String, previous: OwnedOriginal?, assetOriginal: AssetOriginal? = nil,
    contentOriginal: ArrivalPinnedRangeStage.Original? = nil) throws -> OwnedOriginal {
    if let previous {
      guard previous.record.recordId == record.recordId, previous.record.provider == record.provider,
        previous.record.profileId == record.profileId, previous.record.files == record.files,
        previous.record.scope == record.scope, previous.record.format == record.format,
        previous.record.beforeSession == record.beforeSession, previous.record.executable == record.executable,
        entry.parents.contains(previous.entry.versionId), entry.versionId != previous.entry.versionId else {
        throw CloudFailure.versionChanged
      }
    } else {
      guard entry.parents.isEmpty else { throw Failure.invalidRecord }
    }
    var originals: [String: FieldOriginal] = [:]
    for (pointer, field) in record.fields {
      if previous?.record.fields[pointer] == field {
        // A legacy field without retained provenance cannot be reconstructed
        // from its current value. Leave that field's association unknown.
        if let old = previous?.fieldOriginals?[pointer] { originals[pointer] = old }
      } else {
        originals[pointer] = .init(versionId: entry.versionId, parents: entry.parents,
          originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt,
          fieldSHA256: CloudSecretsCrypto.hash(try CloudWire.canonical(field)))
      }
    }
    return try .init(record: record, entry: entry, diskSHA256: diskSHA256,
      fieldOriginals: originals.isEmpty ? nil : originals, assetOriginal: assetOriginal, contentOriginal: contentOriginal)
  }
}


extension BackendArrivalAISettings {
  public nonisolated static func ownedRead(_ source: Source, paths: BackendArrivalPaths,
    withCapture: @Sendable (String, () throws -> Void) throws -> Void) throws -> Data {
    var result: Data?
    try withCapture(source.id) {
      let file = try paths.project(source.file)
      guard let bytes = try BackendAccountFiles.boundedRead(URL(fileURLWithPath: file), maximum: Int.max) else {
        throw Failure.incompleteInventory
      }
      result = bytes
    }
    guard let result else { throw Failure.incompleteInventory }
    return result
  }

  public nonisolated static func ownedReadBack(_ placement: Placement, paths: BackendArrivalPaths,
    withCapture: @Sendable (String, () throws -> Void) throws -> Void) throws -> ReadBack {
    var result: ReadBack?
    try withCapture(placement.record.recordId) {
      guard let file = placement.record.files.first,
        try paths.project(file) == placement.destination,
        let bytes = try BackendAccountFiles.boundedRead(URL(fileURLWithPath: placement.destination), maximum: Int.max) else {
        throw Failure.verificationFailed
      }
      let info = try FileManager.default.attributesOfItem(atPath: placement.destination)
      guard let mode = info[.posixPermissions] as? NSNumber else { throw Failure.verificationFailed }
      result = .init(bytes: bytes, mode: mode.uint16Value)
    }
    guard let result else { throw Failure.verificationFailed }
    return result
  }
}
