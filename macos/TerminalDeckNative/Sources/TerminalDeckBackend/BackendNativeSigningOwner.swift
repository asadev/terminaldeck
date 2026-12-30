import CryptoKit
import Darwin
import Foundation
import Security
import TerminalDeckNativeCore

/// The native signing feature owns logical identities, never a source keychain database.
/// Construction is inert. The account composition supplies its existing raw-material custody.
public actor BackendNativeSigningOwner {
  public typealias Signing = BackendArrivalSigning
  public typealias Profiles = BackendArrivalProvisioning
  public typealias Keys = BackendArrivalKeys

  public enum Failure: Error, Equatable, Sendable {
    case unavailable(Capability), changed, excludedIdentity, ambiguousIdentity, nativeStatus(Int32)
    case invalidCommand, invalidReference, verification, unsafePath, io, cleanupIncomplete
    case missingPrivateKey, nonExportablePrivateKey
  }
  public enum Capability: String, Sendable {
    case configuredRoots, originalRevisionCustody, encryptedKeeper, managedPasswordCustody
    case localDisposition, isolatedCreation, nativeIdentityRemoval, publicationContext
    case identityClassification, bulkProvisioningCapture
    case placementSettlement, protectedKeyFileCustody
  }
  public enum Purpose: Equatable, Sendable { case codeSigning, certificate, appIdentity, deviceIdentity, machineIdentity, unclassifiedIdentity }
  public struct LogicalIdentity: Sendable {
    public let source: String
    public let certificateDER: Data
    public let chainDER: [Data]
    public let purpose: Purpose
    public init(source: String, certificateDER: Data, chainDER: [Data], purpose: Purpose) {
      self.source = source
      self.certificateDER = certificateDER
      self.chainDER = chainDER
      self.purpose = purpose
    }
  }
  public struct Inspection: Sendable {
    public let certificateDER: [Data]
    /// DER obtained from identities queried in the explicitly named destination, not the input.
    public let identityCertificateDER: [Data]
    public init(certificateDER: [Data], identityCertificateDER: [Data]) {
      self.certificateDER = certificateDER
      self.identityCertificateDER = identityCertificateDER
    }
  }
  public struct ExportInspection: Sendable {
    public let identityCertificateDER: [Data]
    public let chainDER: [Data]
    public init(identityCertificateDER: [Data], chainDER: [Data]) {
      self.identityCertificateDER = identityCertificateDER
      self.chainDER = chainDER
    }
  }

  /// There are deliberately no register/search-list/default/login/process operations here.
  /// Fixtures implement this protocol; production uses SecurityOperations below.
  public protocol Operations: Sendable {
    func sourceKeychains() throws -> [String]
    func identities(in source: String) throws -> [LogicalIdentity]
    func identities(in source: String, allowInteraction: Bool) throws -> [LogicalIdentity]
    func isLoginKeychain(_ source: String) -> Bool
    func hasLockedSigningCertificates(in source: String) throws -> Bool
    func export(_ identity: LogicalIdentity, password: Data) throws -> Data
    func export(_ identity: LogicalIdentity, password: Data, allowInteraction: Bool) throws -> Data
    func inspectExport(_ bytes: Data, password: Data) throws -> ExportInspection
    func randomPassword() throws -> Data
    func createIsolated(at path: String, password: Data) throws
    func unlock(at path: String, password: Data) throws
    func importIdentity(_ bytes: Data, at path: String, password: Data) throws
    func addCertificate(_ bytes: Data, at path: String) throws
    func inspect(at path: String) throws -> Inspection
    func remove(certificateDER: Data, identity: Bool, at path: String) throws
  }

  public struct Roots: Sendable {
    public let keychains: [PortablePath]
    public let provisioning: [PortablePath]
    public let excludedCertificateHashes: Set<String>
    public let complete: Bool
    /// Supplied by the configured owner, never inferred from an unreadable or shorter scan.
    public let excludedPaths: Set<PortablePath>
    /// Shares the configuration/root owner's current mapping revision. It is also rechecked
    /// inside capture, after native enumeration and immediately before export.
    public let checkCurrent: @Sendable () throws -> Void
    public init(keychains: [PortablePath] = [], provisioning: [PortablePath] = [],
      excludedCertificateHashes: Set<String> = [], complete: Bool,
      excludedPaths: Set<PortablePath> = [], checkCurrent: @escaping @Sendable () throws -> Void = {}) {
      self.keychains = keychains
      self.provisioning = provisioning
      self.excludedCertificateHashes = excludedCertificateHashes
      self.complete = complete
      self.excludedPaths = excludedPaths
      self.checkCurrent = checkCurrent
    }
  }

  /// B3's exact S4 surface seals/opens bytes but does not hand out its revision, reference-slot,
  /// local-choice or encrypted-keeper transaction interfaces. An absent capability throws at
  /// the boundary; neither a new store nor a successful empty inventory replaces that owner.
  public protocol Custody: Sendable {
    func roots() async throws -> Roots
    func admission(_ candidate: Signing.Candidate) async throws -> Keys.Admission
    func admission(_ file: PortablePath) async throws -> Keys.Admission
    func original(candidate: Signing.Candidate, material: Keys.Sealed) async throws -> Keys.Identity
    func original(file: PortablePath, material: Keys.Sealed) async throws -> Keys.Identity
    func disposition(_ value: BackendArrivalW3Keys.Value) async throws -> Keys.LocalState
    func retain(_ value: BackendArrivalW3Keys.Value) async throws
    func managedPassword(createIfMissing: Bool, generate: @Sendable () throws -> Data) async throws -> String
    func materializePassword(_ material: Keys.Sealed) async throws -> String
    func password(reference: String) async throws -> Data
    func prepareWriter() async throws
    func reserveWriter(_ operation: () throws -> Void) throws
    func replacement(_ record: Profiles.Record, existing: Data) async throws -> Bool
    func profileMaterial(file: PortablePath, bytes: Data) async throws -> Keys.Sealed?
    func commitPlacement(_ value: BackendArrivalW3Keys.Value,
      operation: @escaping @Sendable () throws -> Keys.Outcome) async throws -> Keys.Outcome
    func knownSigning(_ candidate: Signing.Candidate) async throws -> Signing.Record?
    func canonicalCandidate(_ candidate: Signing.Candidate) async throws -> Signing.Candidate
    func material(bytes: Data) async throws -> Keys.Sealed?
    /// The callback runs under the actual keeper's writer, with mark/choice and exact original
    /// revision re-read there. It must not await or reacquire a lifetime held by its caller.
    func withMutation(value: BackendArrivalW3Keys.Value?, operation: () throws -> Void) throws
    var manual: BackendArrivalComposition.ManualAccess { get }
  }

  public struct Access: Sendable {
    public let seal: @Sendable (Data) async throws -> Keys.Sealed
    public let open: @Sendable (Keys.Sealed) async throws -> Data
    public let check: @Sendable () async throws -> Void
    public let capture: @Sendable (@Sendable () throws -> Void) throws -> Void
    public init(seal: @escaping @Sendable (Data) async throws -> Keys.Sealed,
      open: @escaping @Sendable (Keys.Sealed) async throws -> Data,
      check: @escaping @Sendable () async throws -> Void,
      capture: @escaping @Sendable (@Sendable () throws -> Void) throws -> Void) {
      self.seal = seal
      self.open = open
      self.check = check
      self.capture = capture
    }
  }

  let paths: BackendArrivalPaths
  let operations: any Operations
  let custody: (any Custody)?
  let access: Access
  let disk: BackendArrivalB4SigningDisk
  let configuredRoots: Roots?
  let protectedKeyFiles: (any ProtectedKeyFileCustody)?
  let subjectHash: String?
  let fileWriter: FileWriter?
  private struct HeldWriter: Sendable {
    let owner: FileWriter
    let reservation: BackendArrivalB1FileAuthority.ArrivalOwnerReservation
  }
  @TaskLocal private static var reservedWriter: HeldWriter?

  /// G43 hands over the actual ordinary writer's binding, including its real exclusion and
  /// current account/attachment. An alias or a lock made beside that owner is not a binding.
  public struct FileWriter: Sendable {
    public let files: BackendArrivalB1FileAuthority
    public let sourceId: String
    public let binding: BackendArrivalB1FileAuthority.Binding
    public let lifetime: CloudArrivalWriteLifetime
    public init(files: BackendArrivalB1FileAuthority, sourceId: String,
      binding: BackendArrivalB1FileAuthority.Binding, lifetime: CloudArrivalWriteLifetime) {
      self.files = files
      self.sourceId = sourceId
      self.binding = binding
      self.lifetime = lifetime
    }
  }

  public init(paths: BackendArrivalPaths, operations: any Operations = SecurityOperations(),
    custody: (any Custody)? = nil, configuredRoots: Roots? = nil,
    protectedKeyFiles: (any ProtectedKeyFileCustody)? = nil, subjectHash: String? = nil,
    fileWriter: FileWriter? = nil, access: Access) throws {
    self.paths = paths
    if let native = operations as? SecurityOperations, native.managedPath == nil {
      guard let deck = paths.anchors.first(where: { $0.identity.anchor == .deck }) else { throw Failure.unsafePath }
      let destination = URL(fileURLWithPath: deck.localPath).appendingPathComponent("Signing")
        .appendingPathComponent("arrival-signing.keychain-db").path
      self.operations = SecurityOperations(managedDestination: destination)
    } else { self.operations = operations }
    self.custody = custody
    self.configuredRoots = configuredRoots
    self.protectedKeyFiles = protectedKeyFiles
    self.subjectHash = subjectHash
    self.fileWriter = fileWriter
    self.access = access
    disk = try BackendArrivalB4SigningDisk(paths: paths)
  }

  func requireCustody(_ capability: Capability) throws -> any Custody {
    guard let custody else { throw Failure.unavailable(capability) }
    return custody
  }

  public func withReservation<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
    let custody = try requireCustody(.encryptedKeeper)
    let placing = Signing.currentPlacement.map(BackendArrivalW3Keys.Value.signing)
      ?? Profiles.currentPlacement.map(BackendArrivalW3Keys.Value.provisioning)
    if let placing, try await custody.disposition(placing) != .required {
      return try await operation()
    }
    try await custody.prepareWriter()
    try await access.check()
    if let writer = fileWriter {
      guard !writer.sourceId.isEmpty, writer.binding.account === writer.lifetime else { throw Failure.verification }
      try writer.files.registerArrivalOwner(sourceId: writer.sourceId, binding: writer.binding)
      let reservation = try await writer.files.reserveArrivalOwner(sourceId: writer.sourceId, entry: nil, lifetime: writer.lifetime)
      let result: T
      do {
        result = try await Self.$reservedWriter.withValue(.init(owner: writer, reservation: reservation)) { try await operation() }
        try await access.check()
      } catch {
        await reservation.release()
        throw error
      }
      await reservation.release()
      try await access.check()
      return result
    }
    var reservation: BackendArrivalB4SigningDisk.Reservation?
    try custody.reserveWriter { reservation = try disk.reserve() }
    guard let reservation else { throw Failure.verification }
    defer { reservation.release() }
    let result = try await operation()
    try await access.check()
    return result
  }

  /// Used by G43's existing custody writer inside the reservation, in place of reacquiring
  /// the same file owner. The G02 token acquires and rechecks authority at the final commit.
  public nonisolated static func arrivalWithWriterCommit(writer: FileWriter, _ operation: () throws -> Void) throws -> Bool {
    guard let held = reservedWriter else { return false }
    guard held.owner.sourceId == writer.sourceId, held.owner.files === writer.files,
      held.owner.lifetime === writer.lifetime,
      held.owner.binding.exclusion === writer.binding.exclusion,
      held.owner.binding.account === writer.binding.account,
      held.owner.binding.attachment === writer.binding.attachment else { throw Failure.changed }
    try held.reservation.withCommit(operation)
    return true
  }

  func roots() async throws -> Roots { try await arrivalConfiguredRoots() }

  /// G44. Only the configured owner attests completeness. A search list is an observation,
  /// not authority for other configured keychains or registered provisioning locations.
  public func arrivalConfiguredRoots() async throws -> Roots {
    try await access.check()
    let value: Roots
    if let custody { value = try await custody.roots() }
    else if let configuredRoots { value = configuredRoots }
    else { throw Failure.unavailable(.configuredRoots) }
    guard value.complete else { throw Failure.unavailable(.configuredRoots) }
    guard Set(value.keychains).count == value.keychains.count,
      Set(value.provisioning).count == value.provisioning.count,
      value.excludedCertificateHashes.allSatisfy({ Signing.hex($0, count: 64) }) else { throw Failure.verification }
    try value.checkCurrent()
    for file in value.keychains + value.provisioning + Array(value.excludedPaths) {
      try file.validate()
      guard !file.segments.isEmpty else { throw Failure.unsafePath }
      _ = try paths.project(file)
    }
    try value.checkCurrent()
    try await access.check()
    return value
  }

  private static func excluded(_ file: PortablePath, roots: Roots) -> Bool {
    roots.excludedPaths.contains { prefix in
      prefix.anchor == file.anchor && prefix.projectId == file.projectId && prefix.rootId == file.rootId &&
        file.segments.starts(with: prefix.segments)
    }
  }

  public func discover() async throws -> Signing.Discovery {
    let roots = try await roots()
    guard roots.complete else { throw Failure.unavailable(.configuredRoots) }
    let sources = try signingSources(roots)
    var candidates: [Signing.Candidate] = []
    var waiting: [Signing.Waiting] = []
    for source in sources.sorted() {
      try await access.check()
      do {
        let file = try paths.export(source)
        guard !Keys.excludedAuthentication(file), !Self.excluded(file, roots: roots) else { continue }
        _ = try paths.project(file)
        let inventory = InventoryBox()
        try access.capture {
          try roots.checkCurrent()
          inventory.values = try operations.identities(in: source)
          try roots.checkCurrent()
        }
        guard let found = inventory.values else { throw Failure.verification }
        for item in found {
          let digest = Signing.hash(item.certificateDER)
          guard item.source == source, !item.certificateDER.isEmpty else { throw Failure.verification }
          guard !roots.excludedCertificateHashes.contains(digest) else { continue }
          switch item.purpose {
          case .appIdentity, .deviceIdentity, .machineIdentity: continue
          case .unclassifiedIdentity:
            // Q3: this is portable protected material, not an inferred rotating sign-in.
            // Await the real key-file keeper's verified admission before declaring coverage.
            do {
              _ = try await arrivalProtectIdentity(.init(file: file, certificateSha256: digest))
            } catch is CancellationError { throw CancellationError()
            } catch {
              waiting.append(.init(file: file,
                reason: (error as? CloudFailure) == .secretsLocked ? .locked : .ownerUnavailable))
            }
          case .codeSigning, .certificate:
            let candidate = Signing.Candidate(file: file,
              kind: item.purpose == .codeSigning ? .signingIdentity : .certificate,
              certificateSha256: digest)
            if let custody { candidates.append(try await custody.canonicalCandidate(candidate)) }
            else { candidates.append(candidate) }
          }
        }
      } catch is CancellationError { throw CancellationError()
      } catch {
        waiting.append(.init(file: try? paths.export(source),
          reason: (error as? CloudFailure) == .secretsLocked ? .locked : .unreadable))
      }
    }
    try await access.check()
    return .init(candidates: candidates, waiting: waiting)
  }

  public func export(_ candidate: Signing.Candidate) async throws -> Signing.Exported {
    try await access.check()
    let roots = try await roots()
    guard roots.complete, !roots.excludedCertificateHashes.contains(candidate.certificateSha256),
      !Keys.excludedAuthentication(candidate.file), !Self.excluded(candidate.file, roots: roots) else { throw Failure.excludedIdentity }
    let preferred = try paths.project(candidate.file)
    let permitted = try signingSources(roots)
    let ordered = permitted.sorted { left, right in
      if left == right { return false }
      if left == preferred { return true }
      if right == preferred { return false }
      return left < right
    }
    var retained: Signing.Exported?
    if let custody, let known = try await custody.knownSigning(candidate) {
      try known.validate()
      guard known.candidate == candidate else { throw Failure.excludedIdentity }
      let bytes = try await access.open(known.sealed)
      let password: Data?
      if let material = known.password { password = try await access.open(material) }
      else { password = nil }
      retained = .init(bytes: bytes, certificateDER: Data(), password: password)
    }
    // The canonical source path is original metadata. On a fresh Mac the identity can be in
    // the managed destination only; do not require the old source keychain to exist there.
    guard retained != nil || permitted.contains(preferred) else { throw Failure.excludedIdentity }
    let previous = retained
    let operations = operations
    // The retained real file owner excludes ordinary edits for the complete native read/export.
    let box = ExportBox()
    try access.capture {
      try roots.checkCurrent()
      var selected: LogicalIdentity?
      for source in ordered {
        let matches = try operations.identities(in: source).filter {
          $0.source == source && Signing.hash($0.certificateDER) == candidate.certificateSha256
        }
        guard matches.count <= 1 else { throw Failure.ambiguousIdentity }
        if let match = matches.first { selected = match; break }
      }
      guard let selected else { throw Failure.ambiguousIdentity }
      try roots.checkCurrent()
      switch (selected.purpose, candidate.kind) {
      case (.certificate, .certificate):
        box.value = .init(bytes: selected.certificateDER, certificateDER: selected.certificateDER)
      case (.codeSigning, .signingIdentity):
        if let previous, let password = previous.password {
          let inspection = try operations.inspectExport(previous.bytes, password: password)
          guard inspection.identityCertificateDER == [selected.certificateDER] else { throw Failure.verification }
          try roots.checkCurrent()
          // The leaf can stay the same while an issuer is renewed. Retained material is
          // reusable only when its independently read chain still matches this source.
          if inspection.chainDER == selected.chainDER {
            box.value = .init(bytes: previous.bytes, certificateDER: selected.certificateDER, password: password)
            return
          }
        }
        let password = try operations.randomPassword()
        guard !password.isEmpty else { throw Failure.verification }
        let bytes = try operations.export(selected, password: password)
        let readback = try operations.inspectExport(bytes, password: password)
        guard readback.identityCertificateDER == [selected.certificateDER],
          readback.chainDER == selected.chainDER,
          !bytes.isEmpty else { throw Failure.verification }
        box.value = .init(bytes: bytes, certificateDER: selected.certificateDER, password: password)
      default: throw Failure.excludedIdentity
      }
      try roots.checkCurrent()
    }
    try await access.check()
    guard let value = box.value else { throw Failure.verification }
    return value
  }

  private func signingSources(_ roots: Roots) throws -> Set<String> {
    try roots.checkCurrent()
    var sources = try Set(roots.keychains.filter { !Self.excluded($0, roots: roots) }.map { try paths.project($0) })
    let managedFile = try Signing.managedKeychain()
    let managed = try paths.project(managedFile)
    if !Self.excluded(managedFile, roots: roots), try Keys.Disk.node(managed) == .file { sources.insert(managed) }
    return sources
  }

  private final class InventoryBox: @unchecked Sendable { var values: [LogicalIdentity]? }

  func sealCaptured(_ bytes: Data) async throws -> Keys.Sealed {
    if let custody, let original = try await custody.material(bytes: bytes) { return original }
    return try await access.seal(bytes)
  }

  func captureCheck(_ candidate: Signing.Candidate) async throws -> @Sendable () throws -> Void {
    let roots = try await roots()
    guard roots.complete, !roots.excludedCertificateHashes.contains(candidate.certificateSha256),
      !Self.excluded(candidate.file, roots: roots) else { throw Failure.excludedIdentity }
    let sources = try signingSources(roots)
    let operations = operations
    return {
      try roots.checkCurrent()
      for source in sources {
        if try operations.identities(in: source).contains(where: {
          $0.source == source && Signing.hash($0.certificateDER) == candidate.certificateSha256 &&
            (($0.purpose == .codeSigning && candidate.kind == .signingIdentity) ||
              ($0.purpose == .certificate && candidate.kind == .certificate))
        }) {
          try roots.checkCurrent()
          return
        }
      }
      throw Failure.changed
    }
  }

  // Access.capture is synchronous. This box never escapes that call except for its immutable
  // result, and avoids putting Security CF objects across an actor/await boundary.
  private final class ExportBox: @unchecked Sendable {
    var value: Signing.Exported?
  }

  public func createIsolated(_ path: String, reference: String) async throws {
    guard path == (try paths.project(Signing.managedKeychain())) else { throw Failure.unsafePath }
    let custody = try requireCustody(.managedPasswordCustody)
    let password = try await custody.password(reference: reference)
    try await access.check()
    let operations = operations
    try custody.withMutation(value: nil) {
        try disk.validateParent(of: path)
        guard try disk.exists(path) == false else { throw Failure.changed }
        try operations.createIsolated(at: path, password: password)
        try disk.secure(path, permissions: 0o600)
    }
  }

  func removal(_ record: Signing.Record) async throws -> @Sendable () throws -> Void {
    try record.validate()
    let destination = try paths.project(Signing.managedKeychain())
    // Q3: the original source association is outside this owner's delete authority. Its
    // continued existence is not an incomplete Everywhere removal of app-managed copies.
    if try !exists(destination) { return {} }
    let custody = try requireCustody(.managedPasswordCustody)
    let reference = try await custody.managedPassword(createIfMissing: false, generate: operations.randomPassword)
    let password = try await custody.password(reference: reference)
    let bytes = try await access.open(record.sealed)
    let certificate: Data
    if let sealed = record.password {
      let exportPassword = try await access.open(sealed)
      let inspection = try operations.inspectExport(bytes, password: exportPassword)
      guard inspection.identityCertificateDER.count == 1, let leaf = inspection.identityCertificateDER.first else { throw Failure.verification }
      certificate = leaf
    } else { certificate = bytes }
    guard Signing.hash(certificate) == record.certificateSha256,
      Insecure.SHA1.hash(data: certificate).map({ String(format: "%02x", $0) }).joined() == record.certificateSha1 else { throw Failure.verification }
    try await access.check()
    let operations = operations
    let disk = disk
    return {
      try disk.secure(destination, permissions: 0o600)
      try operations.unlock(at: destination, password: password)
      try operations.remove(certificateDER: certificate, identity: record.kind == .signingIdentity, at: destination)
      let readback = try operations.inspect(at: destination)
      guard !readback.certificateDER.contains(certificate),
        !readback.identityCertificateDER.contains(certificate) else { throw Failure.verification }
      try disk.secure(destination, permissions: 0o600)
    }
  }

  func verification(_ value: BackendArrivalW3Keys.Value) async throws -> @Sendable () throws -> Void {
    switch value {
    case .provisioning(let record):
      let destination = try paths.project(record.key.location.file)
      let bytes = try await access.open(record.key.sealed)
      guard Int64(bytes.count) == record.key.sealed.rawBytes,
        Signing.hash(bytes) == record.key.sealed.rawSha256 else { throw Failure.verification }
      return {
        guard try Keys.Disk.read(destination) == bytes else { throw Failure.verification }
      }
    case .signing(let record):
      try record.validate()
      let destination = try paths.project(Signing.managedKeychain())
      let bytes = try await access.open(record.sealed)
      guard Int64(bytes.count) == record.sealed.rawBytes, Signing.hash(bytes) == record.sealed.rawSha256 else { throw Failure.verification }
      let expected: [Data]
      let leaf: Data
      if let password = record.password {
        let passwordBytes = try await access.open(password)
        guard Int64(passwordBytes.count) == password.rawBytes, Signing.hash(passwordBytes) == password.rawSha256 else { throw Failure.verification }
        let inspected = try operations.inspectExport(bytes, password: passwordBytes)
        guard inspected.identityCertificateDER.count == 1, let certificate = inspected.identityCertificateDER.first,
          inspected.chainDER.first == certificate else { throw Failure.verification }
        leaf = certificate
        expected = inspected.chainDER
      } else {
        leaf = bytes
        expected = [bytes]
      }
      guard Signing.hash(leaf) == record.certificateSha256,
        Insecure.SHA1.hash(data: leaf).map({ String(format: "%02x", $0) }).joined() == record.certificateSha1 else { throw Failure.verification }
      let operations = operations
      return {
        let inspection = try operations.inspect(at: destination)
        guard expected.allSatisfy(inspection.certificateDER.contains),
          record.kind == .certificate || inspection.identityCertificateDER.contains(leaf) else { throw Failure.verification }
      }
    case .file, .logical: throw Failure.verification
    }
  }

  func presenceCheck(_ value: BackendArrivalW3Keys.Value) throws -> @Sendable () throws -> Bool? {
    let paths = paths
    switch value {
    case .provisioning:
      let destination = try paths.project(value.file)
      return {
        switch try Keys.Disk.node(destination) {
        case .file: return true
        case .missing:
          return try Keys.Disk.node(URL(fileURLWithPath: destination).deletingLastPathComponent().path) == .directory ? false : nil
        case .directory, .symbolicLink, .other: throw Failure.unsafePath
        }
      }
    case .signing(let record):
      let destination = try paths.project(Signing.managedKeychain())
      let operations = operations
      return {
        switch try Keys.Disk.node(destination) {
        case .missing:
          return try Keys.Disk.node(URL(fileURLWithPath: destination).deletingLastPathComponent().path) == .directory ? false : nil
        case .file:
          let inspection = try operations.inspect(at: destination)
          let certificates = record.kind == .signingIdentity ? inspection.identityCertificateDER : inspection.certificateDER
          return certificates.contains { Signing.hash($0) == record.certificateSha256 }
        case .directory, .symbolicLink, .other: throw Failure.unsafePath
        }
      }
    case .file, .logical: throw Failure.verification
    }
  }

  /// Translate only the adapter's closed command grammar to native API calls. No Process,
  /// argv materialisation, shell, diagnostic text or password interpolation exists here.
  public func security(_ command: Signing.SecurityCommand) async throws -> Signing.SecurityResult {
    let destination = try paths.project(Signing.managedKeychain())
    let arguments = command.arguments
    let custody = try requireCustody(.managedPasswordCustody)
    try await access.check()
    if arguments == [.literal("find-certificate"), .literal("-a"), .literal("-p"), .literal(destination)] {
      let result = try operations.inspect(at: destination)
      if let record = Signing.currentPlacement, record.kind == .certificate,
        result.certificateDER.contains(where: { Signing.hash($0) == record.certificateSha256 }) {
        let operations = operations
        _ = try await custody.commitPlacement(.signing(record)) {
          guard let certificate = try operations.inspect(at: destination).certificateDER.first(where: {
            Signing.hash($0) == record.certificateSha256
          }), Insecure.SHA1.hash(data: certificate).map({ String(format: "%02x", $0) }).joined() == record.certificateSha1 else { throw Failure.verification }
          return .alreadyPresent
        }
      }
      let text = result.certificateDER.map {
        "-----BEGIN CERTIFICATE-----\n" + $0.base64EncodedString() + "\n-----END CERTIFICATE-----\n"
      }.joined()
      return .init(status: 0, output: Data(text.utf8))
    }
    if arguments == [.literal("find-identity"), .literal("-v"), .literal("-p"), .literal("codesigning"), .literal(destination)] {
      let result = try operations.inspect(at: destination)
      if let record = Signing.currentPlacement,
        result.identityCertificateDER.contains(where: { Signing.hash($0) == record.certificateSha256 }) {
        let operations = operations
        _ = try await custody.commitPlacement(.signing(record)) {
          let actual = try operations.inspect(at: destination)
          guard let certificate = actual.identityCertificateDER.first(where: {
            Signing.hash($0) == record.certificateSha256
          }), actual.certificateDER.contains(certificate),
            Insecure.SHA1.hash(data: certificate).map({ String(format: "%02x", $0) }).joined() == record.certificateSha1 else { throw Failure.verification }
          return .alreadyPresent
        }
      }
      let text = result.identityCertificateDER.enumerated().map { offset, der in
        let sha = Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
        return "\(offset + 1)) \(sha) \"Signing identity\"\n"
      }.joined()
      return .init(status: 0, output: Data(text.utf8))
    }
    if arguments.count == 4, arguments[0] == .literal("unlock-keychain"), arguments[1] == .literal("-p"),
      case .secretReference(let reference) = arguments[2], arguments[3] == .literal(destination) {
      let password = try await custody.password(reference: reference)
      try await access.check()
      try custody.withMutation(value: nil) {
          try disk.secure(destination, permissions: 0o600)
          try operations.unlock(at: destination, password: password)
      }
      return .init(status: 0)
    }
    if arguments.count == 12, arguments[0] == .literal("import"),
      case .literal(let file) = arguments[1], arguments[2] == .literal("-k"), arguments[3] == .literal(destination),
      Array(arguments[4...8]) == [.literal("-t"), .literal("agg"), .literal("-f"), .literal("pkcs12"), .literal("-P")],
      case .secretReference(let reference) = arguments[9],
      Array(arguments[10...11]) == [.literal("-T"), .literal("/usr/bin/codesign")] {
      let password = try await custody.password(reference: reference)
      try await access.check()
      guard let record = Signing.currentPlacement else { throw Failure.invalidCommand }
      let disk = disk
      let operations = operations
      _ = try await custody.commitPlacement(.signing(record)) {
          let bytes = try disk.stagedBytes(at: file)
          let inspected = try operations.inspectExport(bytes, password: password)
          guard inspected.identityCertificateDER.count == 1 else { throw Failure.verification }
          if let expected = Signing.currentPlacement, let leaf = inspected.identityCertificateDER.first {
            guard Signing.hash(leaf) == expected.certificateSha256,
              Insecure.SHA1.hash(data: leaf).map({ String(format: "%02x", $0) }).joined() == expected.certificateSha1 else { throw Failure.verification }
          }
          try disk.secure(destination, permissions: 0o600)
          try operations.importIdentity(bytes, at: destination, password: password)
          let actual = try operations.inspect(at: destination)
          guard let leaf = inspected.identityCertificateDER.first,
            actual.certificateDER.contains(leaf), actual.identityCertificateDER.contains(leaf),
            inspected.chainDER.allSatisfy(actual.certificateDER.contains) else { throw Failure.verification }
          try disk.secure(destination, permissions: 0o600)
          return .applied
      }
      return .init(status: 0)
    }
    if arguments.count == 4, arguments[0] == .literal("add-certificates"),
      arguments[1] == .literal("-k"), arguments[2] == .literal(destination), case .literal(let file) = arguments[3] {
      guard let record = Signing.currentPlacement else { throw Failure.invalidCommand }
      let disk = disk
      let operations = operations
      _ = try await custody.commitPlacement(.signing(record)) {
          let bytes = try disk.stagedBytes(at: file)
          guard record.kind == .certificate, Signing.hash(bytes) == record.certificateSha256,
            Insecure.SHA1.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == record.certificateSha1 else { throw Failure.verification }
          try disk.secure(destination, permissions: 0o600)
          try operations.addCertificate(bytes, at: destination)
          guard try operations.inspect(at: destination).certificateDER.contains(bytes) else { throw Failure.verification }
          try disk.secure(destination, permissions: 0o600)
          return .applied
      }
      return .init(status: 0)
    }
    throw Failure.invalidCommand
  }
}

extension BackendNativeSigningOwner {
  public struct ProtectedIdentity: Hashable, Codable, Sendable {
    public let file: PortablePath
    public let certificateSha256: String
    public init(file: PortablePath, certificateSha256: String) {
      self.file = file
      self.certificateSha256 = certificateSha256
    }
  }

  /// This package is sealed as ONE protected key file. No private key is projected into an
  /// ordinary document, and no original association is imported back into an external source.
  public struct ProtectedIdentityCopy: Codable, Equatable, Sendable {
    public let format: Int
    public let certificateDER: Data
    public let chainDER: [Data]
    public let pkcs12: Data
    public let password: Data
    public init(certificateDER: Data, chainDER: [Data], pkcs12: Data, password: Data) {
      format = 1
      self.certificateDER = certificateDER
      self.chainDER = chainDER
      self.pkcs12 = pkcs12
      self.password = password
    }
  }

  /// Implemented by the same G54 key-file keeper, not another signing ledger. The record is
  /// retained/restorable before admission returns, with its real original/parents and marks.
  /// Admission also registers the retained body with G54's actual source; sourceChanged by
  /// itself is not byte custody. No callback default pretends a successful admission.
  public protocol ProtectedKeyFileCustody: Sendable {
    func admission(_ identity: ProtectedIdentity) async throws -> Keys.Admission
    func known(_ identity: ProtectedIdentity) async throws -> Keys.Record?
    /// Recheck choice/mark, exact expected original, account AND attachment at the real G54
    /// writer. Invoke verifySource synchronously inside that commit, retain and read back first.
    func retain(_ identity: ProtectedIdentity, material: Keys.Sealed, expecting: Keys.Identity?,
      verifySource: @escaping @Sendable () throws -> Void) async throws -> Keys.Record
  }

  @discardableResult
  public func arrivalProtectIdentity(_ identity: ProtectedIdentity) async throws -> Keys.Record? {
    let roots = try await arrivalConfiguredRoots()
    guard Signing.hex(identity.certificateSha256, count: 64),
      !roots.excludedCertificateHashes.contains(identity.certificateSha256),
      !Self.excluded(identity.file, roots: roots), !Keys.excludedAuthentication(identity.file) else { throw Failure.excludedIdentity }
    guard let protectedKeyFiles else { throw Failure.unavailable(.protectedKeyFileCustody) }
    switch try await protectedKeyFiles.admission(identity) {
    case .keepPublished, .withheld: return nil
    case .active: break
    }
    let source = try paths.project(identity.file)
    guard try signingSources(roots).contains(source) else { throw Failure.excludedIdentity }
    let prior = try await protectedKeyFiles.known(identity)
    let previous: ProtectedIdentityCopy?
    if let prior { previous = try await protectedCopy(prior, identity: identity) }
    else { previous = nil }
    let box = ProtectedBox()
    let operations = operations
    try access.capture {
      try roots.checkCurrent()
      let matches = try operations.identities(in: source).filter {
        $0.source == source && Signing.hash($0.certificateDER) == identity.certificateSha256
      }
      guard matches.count == 1, let selected = matches.first else { throw Failure.ambiguousIdentity }
      guard selected.purpose == .unclassifiedIdentity else { throw Failure.excludedIdentity }
      if let previous {
        box.value = previous
      } else {
        let password = try operations.randomPassword()
        guard !password.isEmpty else { throw Failure.verification }
        let bytes = try operations.export(selected, password: password)
        let actual = try operations.inspectExport(bytes, password: password)
        guard actual.identityCertificateDER == [selected.certificateDER], !bytes.isEmpty,
          actual.chainDER == selected.chainDER else { throw Failure.verification }
        box.value = .init(certificateDER: selected.certificateDER, chainDER: selected.chainDER,
          pkcs12: bytes, password: password)
      }
      try roots.checkCurrent()
    }
    guard let copy = box.value else { throw Failure.verification }
    try await access.check()
    if let prior, let previous, copy == previous { return prior }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes = try encoder.encode(copy)
    let material = try await sealCaptured(bytes)
    guard material.rawBytes == Int64(bytes.count), material.rawSha256 == Signing.hash(bytes),
      try await access.open(material) == bytes else { throw Failure.verification }
    try roots.checkCurrent()
    let accepted = try await protectedKeyFiles.retain(identity, material: material, expecting: prior?.identity) {
      try roots.checkCurrent()
      let current = try operations.identities(in: source).filter {
        $0.source == source && $0.certificateDER == copy.certificateDER
      }
      guard current.count == 1, let selected = current.first, selected.purpose == .unclassifiedIdentity,
        copy.chainDER == selected.chainDER else { throw Failure.changed }
      try roots.checkCurrent()
    }
    if let prior, accepted.identity.recordId != prior.identity.recordId { throw Failure.verification }
    // Validate the keeper's actual retained bytes, not an echoed certificate digest.
    guard try await protectedCopy(accepted, identity: identity) == copy else { throw Failure.verification }
    try roots.checkCurrent()
    try await access.check()
    return accepted
  }

  private func protectedCopy(_ record: Keys.Record, identity: ProtectedIdentity) async throws -> ProtectedIdentityCopy {
    try record.validate()
    try Signing.validateIdentity(record.identity)
    try Signing.validateSealed(record.sealed)
    let destination = record.location.file
    // This is a copy under the app's root, never a raw database at its source keychain path.
    guard destination.anchor == .deck, destination.segments.count > 2,
      destination.segments.starts(with: ["Signing", "Protected"]),
      record.location.category == .file, record.location.format == .bytes else { throw Failure.unsafePath }
    _ = try paths.project(destination)
    let bytes = try await access.open(record.sealed)
    guard record.sealed.rawBytes == Int64(bytes.count), record.sealed.rawSha256 == Signing.hash(bytes) else { throw Failure.verification }
    let copy = try JSONDecoder().decode(ProtectedIdentityCopy.self, from: bytes)
    guard copy.format == 1, Signing.hash(copy.certificateDER) == identity.certificateSha256,
      copy.chainDER.first == copy.certificateDER, !copy.pkcs12.isEmpty else { throw Failure.verification }
    let inspected = try operations.inspectExport(copy.pkcs12, password: copy.password)
    guard inspected.identityCertificateDER == [copy.certificateDER],
      inspected.chainDER == copy.chainDER else { throw Failure.verification }
    return copy
  }
  private final class ProtectedBox: @unchecked Sendable { var value: ProtectedIdentityCopy? }

  /// G43 can retain the S5 value shape while selecting this complete discovery adapter. The
  /// base provisioning owner/keeper/placement callbacks are reused, with no parallel graph.
  public func arrivalProvisioningPorts() -> BackendArrivalW3Keys.ProvisioningOwner {
    let retained = provisioningPorts()
    return .init(capture: .init(discover: { try await self.arrivalDiscoverProvisioning() },
      keys: retained.capture.keys, captured: { record in
        guard let captured = retained.capture.captured else { throw Failure.unavailable(.encryptedKeeper) }
        try await captured(record)
      }), place: retained.place)
  }

  public func arrivalDiscoverProvisioning() async throws -> Profiles.Discovery {
    let roots = try await arrivalConfiguredRoots()
    let box = ProvisioningBox()
    let paths = paths
    try access.capture {
      try roots.checkCurrent()
      box.value = try BackendArrivalW3Keys.provisioningDiscovery(paths: paths, configured: roots.provisioning,
        excluded: { Self.excluded($0, roots: roots) || Keys.excludedAuthentication($0) })
      try roots.checkCurrent()
    }
    try await access.check()
    guard let result = box.value else { throw Failure.verification }
    return result
  }
  private final class ProvisioningBox: @unchecked Sendable { var value: Profiles.Discovery? }

  /// The exact original and account are part of a native attempt. These values live in G41's
  /// existing encrypted prepared/placed state; this owner creates no recovery ledger.
  public struct WriteAttempt: Codable, Equatable, Sendable {
    public let requestId: String
    public let subjectHash: String
    public let value: BackendArrivalW3Keys.Value
    public let destination: PortablePath
    public init(requestId: String, subjectHash: String, value: BackendArrivalW3Keys.Value, destination: PortablePath) {
      self.requestId = requestId
      self.subjectHash = subjectHash
      self.value = value
      self.destination = destination
    }
  }
  public struct WriteReceipt: Codable, Equatable, Sendable {
    public let attempt: WriteAttempt
    public init(attempt: WriteAttempt) { self.attempt = attempt }
  }
  public enum WriteEvidence: Sendable {
    /// Only the actual writer can attest it never entered the native mutation. An interrupted
    /// "invoking" phase, an absent receipt or a missing identity CANNOT supply this evidence.
    case notInvoked
    /// Persisted by the actual final writer after independent readback and fsync.
    case committed(WriteReceipt)
    case uncertain
  }
  public enum WriteSettlement: Equatable, Sendable { case notWritten, present, handDeleted }
  public typealias SettleWrite = @Sendable (WriteAttempt, WriteEvidence) async throws -> WriteSettlement
  public protocol WriteRecoveringCustody: Custody {
    /// Reconcile every prepared operation in the SAME keeper, including terminal supersession.
    /// Await the inspector outside locks; recheck the exact head/account/marks on settlement.
    func recoverWrites(settle: @escaping SettleWrite) async throws
  }

  public func arrivalAdoptCatalog(_ index: ArrivalVerifiedIndex) async throws {
    try await access.check()
    guard let custody = custody as? BackendArrivalB4SigningCustody else { throw Failure.unavailable(.encryptedKeeper) }
    try await custody.arrivalAdoptCatalog(index)
    try await access.check()
  }

  public func arrivalRecordPublication(_ receipt: ArrivalIndexPublished, requestId: String) async throws {
    try await access.check()
    guard let custody = custody as? BackendArrivalB4SigningCustody else { throw Failure.unavailable(.encryptedKeeper) }
    try await custody.arrivalRecordPublication(receipt, requestId: requestId)
    try await access.check()
  }

  /// G44. No replay is inferred from a missing keychain item. A legacy keeper that cannot
  /// provide exact evidence is explicitly unavailable, rather than a successful empty recovery.
  public func arrivalRecoverWrites() async throws {
    try await access.check()
    guard let custody = try requireCustody(.placementSettlement) as? any WriteRecoveringCustody else {
      throw Failure.unavailable(.placementSettlement)
    }
    try await custody.recoverWrites { attempt, evidence in
      try await self.arrivalSettleWrite(attempt, evidence: evidence)
    }
    try await access.check()
  }

  public func arrivalSettleWrite(_ attempt: WriteAttempt, evidence: WriteEvidence) async throws -> WriteSettlement {
    try await access.check()
    guard let subjectHash else { throw Failure.unavailable(.placementSettlement) }
    guard attempt.subjectHash == subjectHash, Signing.hex(subjectHash, count: 64),
      UUID(uuidString: attempt.requestId) != nil else { throw Failure.verification }
    try attempt.value.validate()
    let expected: PortablePath
    switch attempt.value {
    case .signing: expected = try Signing.managedKeychain()
    case .provisioning: expected = attempt.value.file
    case .file, .logical: throw Failure.verification
    }
    guard attempt.destination == expected else { throw Failure.unsafePath }
    switch evidence {
    case .committed(let receipt):
      guard receipt.attempt == attempt else { throw Failure.verification }
    case .notInvoked, .uncertain: break
    }
    let presence = try presenceCheck(attempt.value)
    let verify = try await verification(attempt.value)
    let custody = try requireCustody(.placementSettlement)
    let result = SettlementBox()
    try custody.withMutation(value: attempt.value) {
      guard let present = try presence() else { throw Failure.unavailable(.placementSettlement) }
      if present {
        try verify()
        result.value = .present
      } else {
        switch evidence {
        case .notInvoked: result.value = .notWritten
        case .committed: result.value = .handDeleted
        case .uncertain: throw Failure.unavailable(.placementSettlement)
        }
      }
    }
    try await access.check()
    guard let result = result.value else { throw Failure.verification }
    return result
  }
  private final class SettlementBox: @unchecked Sendable { var value: WriteSettlement? }
}

extension BackendNativeSigningOwner.Operations {
  public func identities(in source: String, allowInteraction: Bool) throws -> [BackendNativeSigningOwner.LogicalIdentity] {
    try identities(in: source)
  }
  public func isLoginKeychain(_ source: String) -> Bool { false }
  public func hasLockedSigningCertificates(in source: String) throws -> Bool { false }
  public func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data, allowInteraction: Bool) throws -> Data {
    try export(identity, password: password)
  }
}

extension BackendNativeSigningOwner {
  /// All item queries explicitly name one keychain. Export temporarily sets Security's interaction policy.
  public struct SecurityOperations: Operations {
    private static let interactionLock = NSRecursiveLock()
    fileprivate let managedPath: String?
    /// Without an explicitly bound app destination the native adapter is read-only.
    public init() { managedPath = nil }
    public init(managedDestination: String) { managedPath = managedDestination }
    private func checked(_ status: OSStatus) throws {
      guard status == errSecSuccess else {
        if status == errSecInteractionNotAllowed { throw CloudFailure.secretsLocked }
        if status == errSecAuthFailed { throw Signing.Failure.badPassword }
        throw Failure.nativeStatus(status)
      }
    }
    private func keychain(_ path: String) throws -> SecKeychain {
      var value: SecKeychain?
      try checked(SecKeychainOpen(path, &value))
      guard let value else { throw Failure.verification }
      return value
    }
    private func query(_ kind: CFString, in path: String, allowInteraction: Bool = false) throws -> [CFTypeRef] {
      let chain = try keychain(path)
      var query: [String: Any] = [kSecClass as String: kind, kSecMatchSearchList as String: [chain],
        kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
      query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return [] }
      try checked(status)
      guard let values = result as? [CFTypeRef] else { throw Failure.verification }
      return values
    }
    private func certificates(in path: String) throws -> [SecCertificate] {
      try query(kSecClassCertificate, in: path).map { value in
        guard CFGetTypeID(value) == SecCertificateGetTypeID() else { throw Failure.verification }
        return unsafeBitCast(value, to: SecCertificate.self)
      }
    }
    private func identityRefs(in path: String, allowInteraction: Bool = false) throws -> [SecIdentity] {
      try query(kSecClassIdentity, in: path, allowInteraction: allowInteraction).map { value in
        guard CFGetTypeID(value) == SecIdentityGetTypeID() else { throw Failure.verification }
        return unsafeBitCast(value, to: SecIdentity.self)
      }
    }
    private func certificate(_ identity: SecIdentity) throws -> SecCertificate {
      var value: SecCertificate?
      try checked(SecIdentityCopyCertificate(identity, &value))
      guard let value else { throw Failure.verification }
      return value
    }
    private func associated(_ identity: SecIdentity) throws -> Bool {
      var privateKey: SecKey?
      try checked(SecIdentityCopyPrivateKey(identity, &privateKey))
      guard let privateKey else { throw Failure.missingPrivateKey }
      guard let certificatePublic = SecCertificateCopyKey(try certificate(identity)) else { return false }
      if let actualPublic = SecKeyCopyPublicKey(privateKey),
         let actualBytes = SecKeyCopyExternalRepresentation(actualPublic, nil) as Data?,
         let certificateBytes = SecKeyCopyExternalRepresentation(certificatePublic, nil) as Data? {
        return actualBytes == certificateBytes
      }
      // SecKeyCopyPublicKey may return nil for an existing key (SecKey.h). Six Distribution entries on this Mac
      // do exactly that. Security's application label identifies the public key; compare its type and size too.
      // No private key bytes or signing operation is needed to confirm the identity's association.
      guard let actual = SecKeyCopyAttributes(privateKey) as? [String: Any],
            let expected = SecKeyCopyAttributes(certificatePublic) as? [String: Any] else { return false }
      return Self.matchingKeyAttributes(actual, expected)
    }
    static func matchingKeyAttributes(_ actual: [String: Any], _ expected: [String: Any]) -> Bool {
      guard let label = actual[kSecAttrApplicationLabel as String] as? Data, !label.isEmpty,
            let otherLabel = expected[kSecAttrApplicationLabel as String] as? Data,
            let type = actual[kSecAttrKeyType as String] as? String,
            let otherType = expected[kSecAttrKeyType as String] as? String,
            let size = actual[kSecAttrKeySizeInBits as String] as? NSNumber,
            let otherSize = expected[kSecAttrKeySizeInBits as String] as? NSNumber else { return false }
      return label == otherLabel && type == otherType && size == otherSize
    }
    private func bytes(_ certificate: SecCertificate) -> Data { SecCertificateCopyData(certificate) as Data }

    public func sourceKeychains() throws -> [String] {
      var list: CFArray?
      try checked(SecKeychainCopySearchList(&list))
      guard let values = list as? [SecKeychain] else { throw Failure.verification }
      return try values.map(path)
    }
    private func path(_ chain: SecKeychain) throws -> String {
      var size = UInt32(PATH_MAX)
      var buffer = [CChar](repeating: 0, count: Int(size))
      try checked(SecKeychainGetPath(chain, &size, &buffer))
      return String(cString: buffer)
    }
    /// The file a path names once every symbolic link is resolved; nil when it does not exist.
    private static func realPath(_ path: String) -> String? {
      guard let resolved = realpath(path, nil) else { return nil }
      defer { free(resolved) }
      return String(cString: resolved)
    }
    public func isLoginKeychain(_ source: String) -> Bool {
      let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains")
      guard let folder = Self.realPath(directory.path), let resolved = Self.realPath(source) else { return false }
      return resolved == folder + "/login.keychain-db" || resolved == folder + "/login.keychain"
    }
    private func withKeychainInteraction<T>(_ allowed: Bool, _ body: () throws -> T) throws -> T {
      try Self.interactionLock.withLock {
        var previous = DarwinBoolean(false)
        try checked(SecKeychainGetUserInteractionAllowed(&previous))
        try checked(SecKeychainSetUserInteractionAllowed(allowed))
        defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
        return try body()
      }
    }
    public func hasLockedSigningCertificates(in source: String) throws -> Bool {
      try withKeychainInteraction(false) {
        let sourceKeychain = try keychain(source)
        var status: SecKeychainStatus = 0
        try checked(SecKeychainGetStatus(sourceKeychain, &status))
        guard status & SecKeychainStatus(kSecUnlockStateStatus) == 0 else { return false }
        // Certificate metadata is readable without unlocking the private keys.
        return try certificates(in: source).contains { try Self.classify(certificateDER: bytes($0)) == .codeSigning }
      }
    }
    private func defaultPath() throws -> String? {
      var chain: SecKeychain?
      let status = SecKeychainCopyDefault(&chain)
      if status == errSecNoDefaultKeychain { return nil }
      try checked(status)
      guard let chain else { throw Failure.verification }
      return try path(chain)
    }

    /// A purpose is established from the certificate's parsed EKU, never its label, path,
    /// trust result or expiry. In particular TLS/no-EKU identities remain portable protected
    /// key files. Only an owning configuration can identify excluded app/device material.
    public static func classify(certificateDER: Data) throws -> Purpose {
      guard let certificate = SecCertificateCreateWithData(nil, certificateDER as CFData) else { throw Failure.verification }
      guard let values = SecCertificateCopyValues(certificate, [kSecOIDExtendedKeyUsage] as CFArray, nil) as? [String: Any],
        let usage = values[kSecOIDExtendedKeyUsage as String] as? [String: Any],
        let rows = usage[kSecPropertyKeyValue as String] as? [Any] else { return .unclassifiedIdentity }
      let codeSigningOID = Data([0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x03])
      return rows.contains { value in
        if let oid = value as? Data { return oid == codeSigningOID }
        return ((value as? [String: Any])?[kSecPropertyKeyValue as String] as? String) == "1.3.6.1.5.5.7.3.3"
      } ? .codeSigning : .unclassifiedIdentity
    }
    private func chain(_ leaf: SecCertificate, in path: String) throws -> [SecCertificate] {
      // An isolated source is deliberately absent from the system search list. Supply its
      // public issuers explicitly: SecTrustSetKeychains alone can omit them on current macOS.
      // These are untrusted chain-building inputs, never anchors or trust-setting changes.
      let local = try certificates(in: path).filter { bytes($0) != bytes(leaf) }
      var trust: SecTrust?
      try checked(SecTrustCreateWithCertificates(([leaf] + local) as CFArray, SecPolicyCreateBasicX509(), &trust))
      guard let trust else { throw Failure.verification }
      try checked(SecTrustSetKeychains(trust, [try keychain(path)] as CFArray))
      try checked(SecTrustSetNetworkFetchAllowed(trust, false))
      // Expiry/trust does not erase a retained identity. Evaluation constructs its local chain;
      // no network fetch or trust-setting mutation is permitted.
      var error: CFError?
      _ = SecTrustEvaluateWithError(trust, &error)
      guard let values = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
        values.first.map(bytes) == bytes(leaf) else { throw Failure.verification }
      // A failed, expired or incomplete trust chain does not make the private key disposable.
      // Preserve every available certificate; the independent export reader verifies the pair.
      return values
    }
    public func identities(in source: String) throws -> [LogicalIdentity] {
      try identities(in: source, allowInteraction: false)
    }
    public func identities(in source: String, allowInteraction: Bool) throws -> [LogicalIdentity] {
      // The legacy flag is retained for callers, but never authorizes a system window.
      return try withKeychainInteraction(false) { try listIdentities(in: source, allowInteraction: false) }
    }
    private func listIdentities(in source: String, allowInteraction: Bool) throws -> [LogicalIdentity] {
      let identities = try identityRefs(in: source, allowInteraction: allowInteraction)
      var found: [LogicalIdentity] = []
      var associated = Set<Data>()
      for identity in identities {
        let cert = try certificate(identity)
        let der = bytes(cert)
        associated.insert(der)
        do {
          let purpose = try Self.classify(certificateDER: der)
          let certificates = try chain(cert, in: source).map(bytes)
          found.append(.init(source: source, certificateDER: der, chainDER: certificates, purpose: purpose))
        } catch {
          // Do not lose the other readable identities. This identity must still pass the
          // protected export's pair/chain inspection, so a locked/failed chain stays waiting.
          found.append(.init(source: source, certificateDER: der, chainDER: [der], purpose: .unclassifiedIdentity))
        }
      }
      for cert in try certificates(in: source) where !associated.contains(bytes(cert)) {
        found.append(.init(source: source, certificateDER: bytes(cert), chainDER: [bytes(cert)], purpose: .certificate))
      }
      return found
    }
    public func randomPassword() throws -> Data {
      var bytes = [UInt8](repeating: 0, count: 32)
      try checked(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes))
      // PKCS#12 passwords are Unicode. This encoding preserves random entropy without NULs.
      return Data(Data(bytes).base64EncodedString().utf8)
    }
    private func passwordString(_ value: Data) throws -> CFString {
      guard let string = String(data: value, encoding: .utf8), !string.contains("\0") else { throw Failure.invalidReference }
      return string as CFString
    }
    public func export(_ identity: LogicalIdentity, password: Data) throws -> Data {
      try export(identity, password: password, allowInteraction: false)
    }
    public func export(_ identity: LogicalIdentity, password: Data, allowInteraction: Bool) throws -> Data {
      // All identities use the existing protected export, including issuer chains.
      // A legacy caller requesting interaction still cannot show a Keychain window.
      return try withKeychainInteraction(false) {
        try exportIdentity(identity, password: password, allowInteraction: false)
      }
    }
    private func exportIdentity(_ identity: LogicalIdentity, password: Data, allowInteraction: Bool) throws -> Data {
      let matches = try identityRefs(in: identity.source, allowInteraction: allowInteraction)
        .filter { try bytes(certificate($0)) == identity.certificateDER }
      guard !matches.isEmpty else { throw Failure.missingPrivateKey }
      guard matches.count == 1, let selected = matches.first else { throw Failure.ambiguousIdentity }
      var privateKey: SecKey?
      try checked(SecIdentityCopyPrivateKey(selected, &privateKey))
      guard let privateKey else { throw Failure.missingPrivateKey }
      if let attributes = SecKeyCopyAttributes(privateKey) as? [String: Any],
         (attributes[kSecAttrIsExtractable as String] as? Bool) == false { throw Failure.nonExportablePrivateKey }
      let cert = try certificate(selected)
      let certificates = try chain(cert, in: identity.source)
      guard identity.chainDER == certificates.map(bytes) else { throw Failure.changed }
      guard try associated(selected) else { throw Failure.verification }
      return try exportPKCS12(selected, identity: identity, password: password)
    }

    func exportPKCS12(_ selected: SecIdentity, identity: LogicalIdentity, password: Data) throws -> Data {
      try withKeychainInteraction(false) {
        try quietExportPKCS12(selected, identity: identity, password: password)
      }
    }
    private func quietExportPKCS12(_ selected: SecIdentity, identity: LogicalIdentity, password: Data) throws -> Data {
      var parameters = SecItemImportExportKeyParameters()
      parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
      let passphrase = try passwordString(password)
      parameters.passphrase = Unmanaged<CFTypeRef>.passUnretained(passphrase)
      return try withExportIssuers(identity.chainDER.dropFirst()) { issuers in
        let items: [CFTypeRef] = [selected] + issuers.map { $0 as CFTypeRef }
        var result: CFData?
        let status = withExtendedLifetime(passphrase) {
          SecItemExport(items as CFArray, .formatPKCS12, [], &parameters, &result)
        }
        let filename = URL(fileURLWithPath: identity.source).lastPathComponent
        let invalid = CharacterSet.controlCharacters.union(.newlines)
        let name = String(filename.unicodeScalars.filter { !invalid.contains($0) })
        let fingerprint = Signing.hash(identity.certificateDER).prefix(12)
        CloudSyncDiagnostics.shared.info("signing export keychain=\(name) fingerprint=\(fingerprint) stage=SecItemExport OSStatus=\(status)")
        try checked(status)
        guard let result else { throw Failure.verification }
        return result as Data
      }
    }

    private func withExportIssuers(_ issuerDER: ArraySlice<Data>, _ export: ([SecCertificate]) throws -> Data) throws -> Data {
      guard !issuerDER.isEmpty else { return try export([]) }
      // Trust returns detached certificates. The legacy PKCS#12 writer needs keychain-backed
      // references for their attributes. Stage only public issuers, never the identity or its key.
      let manager = FileManager.default
      let directory = manager.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("signing-issuers-" + UUID().uuidString, isDirectory: true)
      try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let signing = directory.appendingPathComponent("Signing", isDirectory: true)
      let path = signing.appendingPathComponent("arrival-signing.keychain-db").path
      defer {
        if manager.fileExists(atPath: path), let temporary = try? keychain(path) { SecKeychainDelete(temporary) }
        try? manager.removeItem(at: directory)
      }
      try manager.createDirectory(at: signing, withIntermediateDirectories: false)
      let temporary = SecurityOperations(managedDestination: path)
      try temporary.createIsolated(at: path, password: randomPassword())
      for bytes in issuerDER { try temporary.addCertificate(bytes, at: path) }
      let stored = try certificates(in: path)
      let issuers = try issuerDER.map { expected in
        guard let certificate = stored.first(where: { bytes($0) == expected }) else { throw Failure.verification }
        return certificate
      }
      return try export(issuers)
    }

    public func inspectExport(_ bytes: Data, password: Data) throws -> ExportInspection {
      let options: [String: Any] = [kSecImportExportPassphrase as String: try passwordString(password),
        kSecImportToMemoryOnly as String: true]
      var items: CFArray?
      try checked(SecPKCS12Import(bytes as CFData, options as CFDictionary, &items))
      guard let rows = items as? [[String: Any]], rows.count == 1, let row = rows.first,
        let value = row[kSecImportItemIdentity as String] as CFTypeRef?,
        CFGetTypeID(value) == SecIdentityGetTypeID(),
        let chain = row[kSecImportItemCertChain as String] as? [SecCertificate] else { throw Failure.verification }
      let identity = unsafeBitCast(value, to: SecIdentity.self)
      guard try associated(identity) else { throw Failure.verification }
      let leaf = try self.bytes(certificate(identity))
      let certificates = chain.map(self.bytes)
      guard certificates.first == leaf else { throw Failure.verification }
      return .init(identityCertificateDER: [leaf], chainDER: certificates)
    }
    public func createIsolated(at path: String, password: Data) throws {
      try managedDestination(path)
      // Current Security source excludes private keychains from automatic registration. The
      // public API has no opt-out parameter: refuse the login/System special cases outright.
      guard path.hasSuffix("/Signing/arrival-signing.keychain-db"), !path.contains("/login.keychain"),
        path != "/Library/Keychains/System.keychain" else { throw Failure.unsafePath }
      let before = try sourceKeychains()
      let priorDefault = try defaultPath()
      guard let length = UInt32(exactly: password.count), !password.isEmpty else { throw Failure.invalidReference }
      _ = try passwordString(password)
      var created: SecKeychain?
      try password.withUnsafeBytes { bytes in
        try checked(SecKeychainCreate(path, length, bytes.baseAddress, false, nil, &created))
      }
      // Security reports a database by its resolved path (/private/var for a /var request):
      // compare the real files. The search-list and default checks stay exact.
      guard let created, let actual = try Self.realPath(self.path(created)), actual == Self.realPath(path),
        try sourceKeychains() == before, try defaultPath() == priorDefault else {
        // No repair by search-list/default mutation: a platform violating isolation is unavailable.
        throw Failure.unavailable(.isolatedCreation)
      }
    }
    public func unlock(at path: String, password: Data) throws {
      try managedDestination(path)
      let chain = try keychain(path)
      guard let length = UInt32(exactly: password.count), !password.isEmpty else { throw Failure.invalidReference }
      _ = try passwordString(password)
      try password.withUnsafeBytes { try checked(SecKeychainUnlock(chain, length, $0.baseAddress, true)) }
    }
    public func importIdentity(_ bytes: Data, at path: String, password: Data) throws {
      try withKeychainInteraction(false) { try quietImportIdentity(bytes, at: path, password: password) }
    }
    private func quietImportIdentity(_ bytes: Data, at path: String, password: Data) throws {
      try managedDestination(path)
      let expected = try inspectExport(bytes, password: password)
      var result: CFArray?
      var importer: SecTrustedApplication?
      var codesign: SecTrustedApplication?
      try checked(SecTrustedApplicationCreateFromPath(nil, &importer))
      try checked(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &codesign))
      guard let importer, let codesign else { throw Failure.verification }
      var access: SecAccess?
      try checked(SecAccessCreate("Signing identity" as CFString, [importer, codesign] as CFArray, &access))
      guard let access else { throw Failure.verification }
      let options: [String: Any] = [kSecImportExportPassphrase as String: try passwordString(password),
        kSecImportExportKeychain as String: try keychain(path), kSecImportExportAccess as String: access]
      try checked(SecPKCS12Import(bytes as CFData, options as CFDictionary, &result))
      let actual = try inspect(at: path)
      guard expected.identityCertificateDER.allSatisfy(actual.identityCertificateDER.contains),
        expected.chainDER.allSatisfy(actual.certificateDER.contains) else { throw Failure.verification }
    }
    public func addCertificate(_ bytes: Data, at path: String) throws {
      try managedDestination(path)
      guard let certificate = SecCertificateCreateWithData(nil, bytes as CFData) else { throw Failure.verification }
      let query: [String: Any] = [kSecClass as String: kSecClassCertificate,
        kSecValueRef as String: certificate, kSecUseKeychain as String: try keychain(path),
        kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
      let status = SecItemAdd(query as CFDictionary, nil)
      if status != errSecDuplicateItem { try checked(status) }
    }
    public func inspect(at path: String) throws -> Inspection {
      .init(certificateDER: try certificates(in: path).map(bytes),
        identityCertificateDER: try identityRefs(in: path).filter { try associated($0) }.map { try bytes(certificate($0)) })
    }
    public func remove(certificateDER: Data, identity: Bool, at path: String) throws {
      try managedDestination(path)
      let certs = try certificates(in: path).filter { bytes($0) == certificateDER }
      guard certs.count <= 1 else { throw Failure.ambiguousIdentity }
      guard let certificate = certs.first else { return }
      let identities = try identityRefs(in: path)
      let matching = try identities.filter { try bytes(self.certificate($0)) == certificateDER }
      guard matching.count <= 1 else { throw Failure.ambiguousIdentity }
      if !identity, !matching.isEmpty { throw Failure.changed }
      if identity, let selected = matching.first {
        guard try associated(selected) else { throw Failure.verification }
        var key: SecKey?
        try checked(SecIdentityCopyPrivateKey(selected, &key))
        guard let key, let publicKey = SecKeyCopyPublicKey(key),
          let publicBytes = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw Failure.verification }
        var shared = false
        for other in identities where try bytes(self.certificate(other)) != certificateDER {
          var otherKey: SecKey?
          try checked(SecIdentityCopyPrivateKey(other, &otherKey))
          guard let otherKey, let otherPublic = SecKeyCopyPublicKey(otherKey),
            let otherBytes = SecKeyCopyExternalRepresentation(otherPublic, nil) as Data? else { throw Failure.verification }
          if publicBytes == otherBytes { shared = true }
        }
        // Another certificate may own the SAME key. Deleting this logical identity removes
        // its certificate association; a key still needed by another identity stays there.
        if !shared { try removeReference(key, kind: kSecClassKey, in: path) }
      }
      try removeReference(certificate, kind: kSecClassCertificate, in: path)
      let remaining = try inspect(at: path)
      guard !remaining.certificateDER.contains(certificateDER),
        !remaining.identityCertificateDER.contains(certificateDER) else { throw Failure.verification }
    }
    private func managedDestination(_ path: String) throws {
      let url = URL(fileURLWithPath: path)
      guard let managedPath, path == managedPath,
        path.hasPrefix("/"), !path.contains("\0"), url.standardizedFileURL.path == path,
        url.lastPathComponent == "arrival-signing.keychain-db",
        url.deletingLastPathComponent().lastPathComponent == "Signing",
        !path.hasPrefix("/Library/Keychains/"), !path.hasPrefix("/System/") else { throw Failure.unsafePath }
      // The actor additionally compares the exact current deck anchor. The low-level port
      // refuses special destinations even if invoked independently by another native caller.
    }
    private func removeReference(_ reference: CFTypeRef, kind: CFString, in path: String) throws {
      let query: [String: Any] = [kSecClass as String: kind,
        kSecMatchItemList as String: [reference], kSecMatchSearchList as String: [try keychain(path)],
        kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
      let status = SecItemDelete(query as CFDictionary)
      if status != errSecItemNotFound { try checked(status) }
    }
  }
}
