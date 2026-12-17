import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// Inert logical exports, never a copy of a live keychain. L2g supplies account-bound owners.
public enum BackendArrivalSigning {
  public typealias Identity = BackendArrivalKeys.Identity
  public typealias Sealed = BackendArrivalKeys.Sealed
  public enum Kind: String, Codable, Hashable, Sendable { case signingIdentity, certificate }
  public enum Reason: String, Sendable {
    case locked, badPassword, unreadable, invalidRecord, verificationFailed, unsafePath, ownerUnavailable
  }
  public enum Outcome: String, Sendable { case applied, alreadyPresent, suppressed, macOnly, waiting }
  public struct Placement: Sendable {
    public let recordId: String
    public let outcome: Outcome
    public let reason: Reason?
    /// Signing callers use this explicit keychain; arrival never changes the user's search list.
    public let keychain: PortablePath?
    public init(recordId: String, outcome: Outcome, reason: Reason? = nil, keychain: PortablePath? = nil) {
      self.recordId = recordId
      self.outcome = outcome
      self.reason = reason
      self.keychain = keychain
    }
  }
  public struct Waiting: Sendable {
    public let file: PortablePath?
    public let reason: Reason
    public init(file: PortablePath?, reason: Reason) { self.file = file; self.reason = reason }
  }
  public struct Candidate: Hashable, Sendable {
    public let file: PortablePath
    public let kind: Kind
    /// Multiple logical identities can belong to the SAME source keychain.
    public let certificateSha256: String
    public init(file: PortablePath, kind: Kind, certificateSha256: String) {
      self.file = file; self.kind = kind; self.certificateSha256 = certificateSha256
    }
  }
  public struct Discovery: Sendable {
    public let candidates: [Candidate]
    public let waiting: [Waiting]
    public init(candidates: [Candidate], waiting: [Waiting] = []) {
      self.candidates = candidates
      self.waiting = waiting
    }
  }
  /// PKCS#12 contains exactly this identity and its certificate chain, not every identity in a
  /// source keychain. The source owner must verify that association before returning the export.
  public struct Exported: Sendable {
    public let bytes: Data
    public let certificateDER: Data
    public let password: Data?
    public init(bytes: Data, certificateDER: Data, password: Data? = nil) {
      self.bytes = bytes; self.certificateDER = certificateDER; self.password = password
    }
  }
  public struct Record: Codable, Equatable, Sendable {
    public let identity: Identity
    public let file: PortablePath
    public let kind: Kind
    public let sealed: Sealed
    public let password: Sealed?
    public let certificateSha256: String
    /// security find-identity reports the certificate's SHA-1, never a private key fingerprint.
    public let certificateSha1: String
    public let keyEpoch: Int
    public let macOnly: Bool
    public let permissions: UInt16
    public var storageClass: CloudStorageClass { .secrets }
    public var secretRefs: [String] { [sealed.reference] + (password.map { [$0.reference] } ?? []) }
    public var candidate: Candidate { Candidate(file: file, kind: kind, certificateSha256: certificateSha256) }
    public init(identity: Identity, file: PortablePath, kind: Kind, sealed: Sealed, password: Sealed?,
      certificateSha256: String, certificateSha1: String, keyEpoch: Int) {
      self.identity = identity; self.file = file; self.kind = kind; self.sealed = sealed
      self.password = password; self.certificateSha256 = certificateSha256
      self.certificateSha1 = certificateSha1; self.keyEpoch = keyEpoch
      macOnly = true; permissions = 0o600
    }
    public func validate() throws {
      try file.validate()
      try BackendArrivalSigning.validateIdentity(identity)
      try BackendArrivalSigning.validateSealed(sealed)
      guard !file.segments.isEmpty, macOnly, permissions == 0o600, keyEpoch > 0,
        BackendArrivalSigning.hex(certificateSha256, count: 64), BackendArrivalSigning.hex(certificateSha1, count: 40),
        !BackendArrivalKeys.excludedAuthentication(file),
        (kind == .signingIdentity) == (password != nil) else { throw Failure.invalidRecord }
      if let password { try BackendArrivalSigning.validateSealed(password) }
    }
    /// This payload belongs INSIDE the secrets catalog, including the password ref and source path.
    public func payload() throws -> CloudValue {
      try validate()
      return CloudValue(.object([
        .init("category", .string(kind == .signingIdentity ? "signingIdentity" : "file")),
        .init("file", try NativeRPCValue.parseJSON(CloudWire.canonical(file))),
        .init("format", .string(kind == .signingIdentity ? "pkcs12" : "der")),
        .init("permissions", .number(Double(permissions))),
        .init("secretRefs", .array(secretRefs.map { .string($0) })),
        // Carry the typed sealed metadata as well as refs, so a fresh device can reconstruct
        // the password's size/hash without any source-local journal or guessed owner state.
        .init("logicalValue", try NativeRPCValue.parseJSON(CloudWire.canonical(self)))
      ]))
    }
    public static func decode(_ payload: CloudValue) throws -> Record {
      let record = try CloudWire.decode(Record.self, from: CloudWire.canonical(CloudValue(payload.raw["logicalValue"])))
      try record.validate()
      guard try CloudWire.canonical(payload) == CloudWire.canonical(record.payload()) else { throw Failure.invalidRecord }
      return record
    }
  }
  public struct Snapshot: Sendable {
    public let records: [Record]
    public let waiting: [Waiting]
    public var complete: Bool { waiting.isEmpty }
  }
  public struct CapturePorts: Sendable {
    /// Lists logical identities/certificates only. Bin and excluded machine identities are never listed.
    public let discover: @Sendable () async throws -> Discovery
    public let disposition: @Sendable (Candidate) async throws -> BackendArrivalKeys.Admission
    public let export: @Sendable (Candidate) async throws -> Exported
    /// Must seal through the current account's existing secrets root, not ordinary Cloud storage.
    public let seal: @Sendable (Data) async throws -> Sealed
    public let identity: @Sendable (Candidate, Sealed) async throws -> Identity
    public let captured: (@Sendable (Record) async throws -> Void)?
    public init(discover: @escaping @Sendable () async throws -> Discovery,
      disposition: @escaping @Sendable (Candidate) async throws -> BackendArrivalKeys.Admission,
      export: @escaping @Sendable (Candidate) async throws -> Exported,
      seal: @escaping @Sendable (Data) async throws -> Sealed,
      identity: @escaping @Sendable (Candidate, Sealed) async throws -> Identity) {
      self.discover = discover; self.disposition = disposition; self.export = export
      self.seal = seal; self.identity = identity
      captured = nil
    }
    public init(discover: @escaping @Sendable () async throws -> Discovery,
      disposition: @escaping @Sendable (Candidate) async throws -> BackendArrivalKeys.Admission,
      export: @escaping @Sendable (Candidate) async throws -> Exported,
      seal: @escaping @Sendable (Data) async throws -> Sealed,
      identity: @escaping @Sendable (Candidate, Sealed) async throws -> Identity,
      captured: @escaping @Sendable (Record) async throws -> Void) {
      self.discover = discover; self.disposition = disposition; self.export = export
      self.seal = seal; self.identity = identity; self.captured = captured
    }
  }

  public static func capture(known: [Record], keyEpoch: Int, ports: CapturePorts) async -> Snapshot {
    var records: [Candidate: Record] = [:]
    var waiting: [Waiting] = []
    for record in known {
      do {
        try record.validate()
        guard records[record.candidate] == nil,
          !records.values.contains(where: { $0.identity.recordId == record.identity.recordId }) else { throw Failure.invalidRecord }
        records[record.candidate] = record
      } catch { waiting.append(Waiting(file: record.file, reason: .invalidRecord)) }
    }
    do {
      let discovery = try await ports.discover()
      waiting += discovery.waiting
      for candidate in Set(discovery.candidates).sorted(by: {
        $0.file.template + $0.kind.rawValue + $0.certificateSha256 < $1.file.template + $1.kind.rawValue + $1.certificateSha256
      }) {
        do {
          try candidate.file.validate()
          guard !candidate.file.segments.isEmpty, !BackendArrivalKeys.excludedAuthentication(candidate.file),
            hex(candidate.certificateSha256, count: 64), keyEpoch > 0 else {
            throw Failure.invalidRecord
          }
          switch try await ports.disposition(candidate) {
          case .keepPublished, .withheld: continue
          case .active: break
          }
          let value = try await ports.export(candidate)
          guard !value.bytes.isEmpty, !value.certificateDER.isEmpty,
            (candidate.kind == .signingIdentity) == (value.password != nil),
            candidate.kind != .certificate || value.bytes == value.certificateDER else { throw Failure.invalidRecord }
          let sha256 = hash(value.certificateDER)
          guard sha256 == candidate.certificateSha256 else { throw Failure.checksum }
          let sha1 = Insecure.SHA1.hash(data: value.certificateDER).map { String(format: "%02x", $0) }.joined()
          // PKCS#12 encryption uses random salt. The same logical certificate/private-key pair
          // must not become a new revision merely because it was exported again.
          if let prior = records[candidate], prior.certificateSha256 == sha256 {
            // A deliberate keeper restore can promote the SAME material to a new original
            // revision. Ask the durable owner; export salt alone still changes nothing.
            if ports.captured != nil {
              let identity = try await ports.identity(candidate, prior.sealed)
              if identity != prior.identity {
                let refreshed = Record(identity: identity, file: prior.file, kind: prior.kind,
                  sealed: prior.sealed, password: prior.password, certificateSha256: prior.certificateSha256,
                  certificateSha1: prior.certificateSha1, keyEpoch: prior.keyEpoch)
                try refreshed.validate()
                try await ports.captured?(refreshed)
                records[candidate] = refreshed
              }
            }
            continue
          }
          let asset = try await seal(value.bytes, ports: ports)
          let password: Sealed?
          if let bytes = value.password { password = try await seal(bytes, ports: ports) }
          else { password = nil }
          let record = Record(identity: try await ports.identity(candidate, asset), file: candidate.file,
            kind: candidate.kind, sealed: asset, password: password, certificateSha256: sha256,
            certificateSha1: sha1, keyEpoch: keyEpoch)
          try record.validate()
          guard !records.contains(where: { $0.key != candidate && $0.value.identity.recordId == record.identity.recordId }) else {
            throw Failure.invalidRecord
          }
          try await ports.captured?(record)
          records[candidate] = record
        } catch CloudFailure.secretsLocked { waiting.append(Waiting(file: candidate.file, reason: .locked))
        } catch { waiting.append(Waiting(file: candidate.file, reason: .unreadable)) }
      }
    } catch {
      // A failed discovery cannot shrink the known catalog or manufacture a removal.
      waiting.append(Waiting(file: nil, reason: .ownerUnavailable))
    }
    return Snapshot(records: records.values.sorted { $0.identity.recordId < $1.identity.recordId }, waiting: waiting)
  }

  public enum Failure: Error, Sendable { case invalidRecord, checksum, security, badPassword, unsafePath }
  /// The runner resolves secret refs only at invocation, never puts the resolved argv in logs/errors.
  /// A reference can be a device-local password ref or a materialized locked-channel password ref.
  public enum Argument: Equatable, Sendable { case literal(String), secretReference(String) }
  public struct SecurityCommand: Equatable, Sendable {
    public let executable = "/usr/bin/security"
    public let arguments: [Argument]
    public init(_ arguments: [Argument]) { self.arguments = arguments }
  }
  public struct SecurityResult: Sendable {
    public let status: Int32
    public let output: Data
    public init(status: Int32, output: Data = Data()) { self.status = status; self.output = output }
  }
  public typealias SecurityRunner = @Sendable (SecurityCommand) async throws -> SecurityResult
  public typealias Writer = @Sendable (@Sendable () async throws -> Placement) async throws -> Placement
  public struct StagedFile: Sendable {
    public let file: PortablePath
    /// Opaque owner handle for its exclusive staging object. Cleanup resolves this handle,
    /// never a path supplied by an arriving record or a rejected projection.
    public let handle: String
    public init(file: PortablePath, handle: String) { self.file = file; self.handle = handle }
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let isMac: Bool
    public let disposition: @Sendable (Record) async throws -> BackendArrivalKeys.LocalState
    /// Existing encrypted version keeper/manual Bin owner, BEFORE mutation. Retains original refs,
    /// versions/names/parents. No new Bin API is exported to AI tools.
    public let retain: @Sendable (Record) async throws -> Void
    /// Account's existing signing writer lease; serializes the whole body across awaits/processes.
    public let withWriter: Writer
    public let exists: @Sendable (String) async throws -> Bool
    /// Must durably store/reuse the app keychain password before returning its local ref. An
    /// existing keychain MUST NOT get a new password when its old ref is locked/missing.
    public let managedPassword: @Sendable (_ createIfMissing: Bool) async throws -> String
    /// Native signing owner creates ONLY this keychain, without registering it in the search list
    /// or changing the default/login keychain. No CLI create-keychain fallback is supplied here:
    /// keychain creation can itself register a new keychain, even with an explicit destination.
    public let createIsolated: @Sendable (_ path: String, _ passwordReference: String) async throws -> Void
    public let open: @Sendable (Sealed) async throws -> Data
    /// Reuses the unlocked secrets owner, verifying raw size/hash before returning a local ref,
    /// not password text in argv. A locked/missing password throws; never try a guessed password.
    public let materializePassword: @Sendable (Sealed) async throws -> String
    /// Owner creates/checks 0700 directories and a single-link 0600 keychain, rejecting symlinks.
    public let secure: @Sendable (_ path: String, _ permissions: UInt16) async throws -> Void
    /// Exclusive 0600 staging under stagingDirectory, 0700 parents, no symlinks. Returns a
    /// fresh path; cleanup owns even partial failures. It must not touch the source profile/keychain.
    public let stage: @Sendable (Data) async throws -> StagedFile
    public let discard: @Sendable (StagedFile) async throws -> Void
    public let security: SecurityRunner
    public init(paths: BackendArrivalPaths, isMac: Bool = true,
      disposition: @escaping @Sendable (Record) async throws -> BackendArrivalKeys.LocalState,
      retain: @escaping @Sendable (Record) async throws -> Void,
      withWriter: @escaping Writer,
      exists: @escaping @Sendable (String) async throws -> Bool,
      managedPassword: @escaping @Sendable (Bool) async throws -> String,
      createIsolated: @escaping @Sendable (String, String) async throws -> Void,
      open: @escaping @Sendable (Sealed) async throws -> Data,
      materializePassword: @escaping @Sendable (Sealed) async throws -> String,
      secure: @escaping @Sendable (String, UInt16) async throws -> Void,
      stage: @escaping @Sendable (Data) async throws -> StagedFile,
      discard: @escaping @Sendable (StagedFile) async throws -> Void,
      security: @escaping SecurityRunner) {
      self.paths = paths; self.isMac = isMac; self.disposition = disposition; self.retain = retain
      self.withWriter = withWriter; self.exists = exists; self.managedPassword = managedPassword
      self.createIsolated = createIsolated
      self.open = open; self.materializePassword = materializePassword; self.secure = secure
      self.stage = stage; self.discard = discard; self.security = security
    }
  }
  // Fixed app-owned destination. The source record never chooses a receiving keychain.
  public static func managedKeychain() throws -> PortablePath {
    try PortablePath(anchor: .deck, segments: ["Signing", "arrival-signing.keychain-db"])
  }
  public static func stagingDirectory() throws -> PortablePath {
    try PortablePath(anchor: .deck, segments: ["Signing", "Staging"])
  }

  @TaskLocal public static var currentPlacement: Record?

  public static func importIdentity(_ record: Record, ports: PlacePorts) async -> Placement {
    do {
      try record.validate()
      return try await $currentPlacement.withValue(record) {
        try await ports.withWriter {
          switch try await ports.disposition(record) {
          case .notOnThisDevice, .onlyOnThisDevice, .syncOff:
            return Placement(recordId: record.identity.recordId, outcome: .suppressed)
          case .required: break
          }
          try await ports.retain(record)
          guard ports.isMac else { return Placement(recordId: record.identity.recordId, outcome: .macOnly) }
          let managed = try managedKeychain()
          let staging = try stagingDirectory()
          let keychain = try ports.paths.project(managed)
          let directory = try ports.paths.project(PortablePath(anchor: .deck, segments: ["Signing"]))
          let exists = try await ports.exists(keychain)
          let password = try await ports.managedPassword(!exists)
          guard validReference(password) else { throw Failure.invalidRecord }
          try await ports.secure(directory, 0o700)
          if !exists {
            try await ports.createIsolated(keychain, password)
          }
          try await ports.secure(keychain, 0o600)
          _ = try await run([.literal("unlock-keychain"), .literal("-p"), .secretReference(password), .literal(keychain)], ports: ports)
          if try await contains(record, keychain: keychain, ports: ports) {
            return Placement(recordId: record.identity.recordId, outcome: .alreadyPresent, keychain: managed)
          }
          // Opening is after disposition/retention/unlock. Integrity is checked before staging/import.
          let bytes = try await ports.open(record.sealed)
          guard Int64(bytes.count) == record.sealed.rawBytes, hash(bytes) == record.sealed.rawSha256 else { throw Failure.checksum }
          let importPassword: String?
          if let password = record.password {
            let reference = try await ports.materializePassword(password)
            guard validReference(reference) else { throw Failure.invalidRecord }
            importPassword = reference
          } else { importPassword = nil }
          let staged = try await ports.stage(bytes)
          do {
            guard validReference(staged.handle), staged.file.anchor == .deck,
              staged.file.segments.count > staging.segments.count,
              Array(staged.file.segments.prefix(staging.segments.count)) == staging.segments else { throw Failure.unsafePath }
            let file = try ports.paths.project(staged.file)
            var argv: [Argument]
            if let importPassword {
              argv = [.literal("import"), .literal(file), .literal("-k"), .literal(keychain),
                .literal("-t"), .literal("agg"), .literal("-f"), .literal("pkcs12"),
                .literal("-P"), .secretReference(importPassword), .literal("-T"), .literal("/usr/bin/codesign")]
            } else {
              argv = [.literal("add-certificates"), .literal("-k"), .literal(keychain), .literal(file)]
            }
            _ = try await run(argv, ports: ports)
            guard try await contains(record, keychain: keychain, ports: ports) else { throw Failure.checksum }
          } catch {
            try await ports.discard(staged)
            throw error
          }
          try await ports.discard(staged)
          return Placement(recordId: record.identity.recordId, outcome: .applied, keychain: managed)
        }
      }
    } catch CloudFailure.secretsLocked { return waiting(record, .locked)
    } catch BackendNativeSigningOwner.Failure.unavailable(_) { return waiting(record, .ownerUnavailable)
    } catch Failure.badPassword { return waiting(record, .badPassword)
    } catch Failure.unsafePath { return waiting(record, .unsafePath)
    } catch { return waiting(record, .verificationFailed) }
  }

  /// L2g binds these to the existing secret version/mark/Bin owners. Authenticated receiver
  /// removals enter here; manual list/restore/empty stays behind the existing person-only door.
  /// The apply callback keeps Cloud-only copies and applies Everywhere into the encrypted Bin,
  /// preserving the original actor, group, names, action time and service retention boundary.
  public struct RemovalPorts<Value: Sendable>: Sendable {
    public let place: @Sendable (Value) -> String
    public let withWriter: Writer
    public let retain: @Sendable (Value, ArrivalRemoval) async throws -> Void
    public let apply: @Sendable (Value, ArrivalRemoval) async throws -> Outcome
    public let verify: @Sendable (Value, ArrivalRemoval, Outcome) async throws -> Bool
    public init(place: @escaping @Sendable (Value) -> String, withWriter: @escaping Writer,
      retain: @escaping @Sendable (Value, ArrivalRemoval) async throws -> Void,
      apply: @escaping @Sendable (Value, ArrivalRemoval) async throws -> Outcome,
      verify: @escaping @Sendable (Value, ArrivalRemoval, Outcome) async throws -> Bool) {
      self.place = place; self.withWriter = withWriter; self.retain = retain
      self.apply = apply; self.verify = verify
    }
  }
  public static func placeRemoval(_ record: Record, removal: ArrivalRemoval,
    ports: RemovalPorts<Record>) async -> Placement {
    do {
      try record.validate()
      return try await applyRemoval(record, recordId: record.identity.recordId, removal: removal, ports: ports)
    } catch CloudFailure.secretsLocked { return waiting(record, .locked)
    } catch { return waiting(record, .verificationFailed) }
  }
  static func applyRemoval<Value: Sendable>(_ record: Value, recordId: String, removal: ArrivalRemoval,
    ports: RemovalPorts<Value>) async throws -> Placement {
    try removal.validate()
    guard removal.place?.raw.string == ports.place(record) else { throw Failure.invalidRecord }
    return try await ports.withWriter {
      try await ports.retain(record, removal)
      let outcome = try await ports.apply(record, removal)
      guard try await ports.verify(record, removal, outcome) else { throw Failure.checksum }
      return Placement(recordId: recordId, outcome: outcome, reason: outcome == .waiting ? .verificationFailed : nil)
    }
  }

  private static func contains(_ record: Record, keychain: String, ports: PlacePorts) async throws -> Bool {
    let result = try await run([.literal("find-certificate"), .literal("-a"), .literal("-p"), .literal(keychain)],
      notFoundIsEmpty: true, ports: ports)
    let certificates = try certificateBytes(result.output)
    guard let certificate = certificates.first(where: { hash($0) == record.certificateSha256 }) else { return false }
    let sha1 = Insecure.SHA1.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    guard sha1 == record.certificateSha1 else { throw Failure.checksum }
    guard record.kind == .signingIdentity else { return true }
    let identities = try await run([.literal("find-identity"), .literal("-v"), .literal("-p"), .literal("codesigning"), .literal(keychain)], ports: ports)
    guard let text = String(data: identities.output, encoding: .utf8) else { throw Failure.security }
    return text.split(whereSeparator: \.isNewline).contains { line in
      let words = line.split(whereSeparator: \.isWhitespace)
      // Match the hash column of an identity row, never a name that happens to contain a hash.
      return words.count >= 3 && words[0].hasSuffix(")") && words[1].lowercased() == record.certificateSha1
    }
  }
  private static func certificateBytes(_ data: Data) throws -> [Data] {
    guard let text = String(data: data, encoding: .utf8) else { throw Failure.security }
    var result: [Data] = []
    var inside = false
    var body = ""
    for raw in text.split(whereSeparator: \.isNewline) {
      let line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
      if line == "-----BEGIN CERTIFICATE-----" {
        guard !inside else { throw Failure.security }
        inside = true; body = ""
      } else if line == "-----END CERTIFICATE-----" {
        guard inside, let der = Data(base64Encoded: body), !der.isEmpty else { throw Failure.security }
        result.append(der); inside = false
      } else if inside { body += line }
      else if !line.isEmpty { throw Failure.security }
    }
    guard !inside else { throw Failure.security }
    return result
  }
  private static func run(_ argv: [Argument], notFoundIsEmpty: Bool = false, ports: PlacePorts) async throws -> SecurityResult {
    let result = try await ports.security(SecurityCommand(argv))
    // An empty newly-created keychain is an import target, not an enumeration failure. Only
    // find-certificate admits errSecItemNotFound (or its CLI exit byte) as an empty result.
    if notFoundIsEmpty, result.status == -25300 || result.status == 44 { return SecurityResult(status: 0) }
    // security's command-line failure can wrap errSecAuthFailed to an 8-bit exit status.
    if result.status == -25293 || result.status == 51 { throw Failure.badPassword }
    guard result.status == 0 else { throw Failure.security }
    return result
  }
  private static func seal(_ bytes: Data, ports: CapturePorts) async throws -> Sealed {
    let sealed = try await ports.seal(bytes)
    try validateSealed(sealed)
    guard sealed.rawBytes == Int64(bytes.count), sealed.rawSha256 == hash(bytes) else { throw Failure.checksum }
    return sealed
  }
  private static func waiting(_ record: Record, _ reason: Reason) -> Placement {
    Placement(recordId: record.identity.recordId, outcome: .waiting, reason: reason)
  }
  static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
  static func hex(_ value: String, count: Int) -> Bool {
    value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  static func validReference(_ reference: String) -> Bool {
    !reference.isEmpty && !reference.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
  }
  static func validateSealed(_ value: Sealed) throws {
    guard validReference(value.reference), value.rawBytes >= 0, hex(value.rawSha256, count: 64) else { throw Failure.invalidRecord }
  }
  static func validateIdentity(_ value: Identity) throws {
    guard validReference(value.recordId), validReference(value.versionId), validReference(value.originDeviceId),
      value.modifiedAt >= 0, value.parents.allSatisfy(validReference), Set(value.parents).count == value.parents.count,
      !value.parents.contains(value.versionId) else { throw Failure.invalidRecord }
  }
}
