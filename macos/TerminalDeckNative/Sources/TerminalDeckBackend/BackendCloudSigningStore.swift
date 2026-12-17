import Darwin
import Foundation
import Security
import TerminalDeckNativeCore

/// Signing is one ordinary logical source of the released secrets graph. The graph seals
/// transport; Safe Storage protects this Mac's export cache and isolated-keychain password.
/// Source keychains are read only. Only copies under Signing can ever be removed here (Q3).
public actor BackendCloudSigningStore: CloudSecretsLogicalStore, CloudSecretsCaptureReporting {
  public nonisolated static let source = "signing"
  public nonisolated let sourceId = BackendCloudSigningStore.source
  public nonisolated let inventoryRow = "I13"
  public nonisolated let domain = CloudSecretsDomain.app
  public nonisolated let keychain: URL
  public nonisolated let root: URL
  public nonisolated let vault: URL
  private let roots: BackendCloudSigningRoots
  private let native: any BackendNativeSigningOwner.Operations
  private let cipher: BackendBrowserPasswordsCipher
  private let requireWriter: @Sendable () throws -> Void
  private nonisolated let known = Known()
  /// Review 7D S4: his "Deny" on the keychain question is remembered for that copy, so the 10-minute look does not
  /// ask again. The row says it waits for his OK until a deliberate "Sync now" retry.
  public nonisolated static let waitingForOK = "A signing identity waits for your OK on this Mac."
  /// r12-keys-save: an identity whose export could not be made this time.
  public nonisolated static let notExported = "A signing identity could not be saved from this Mac."
  public nonisolated static let missingPrivateKey = "A signing identity has no private key on this Mac."
  public nonisolated static let nonExportablePrivateKey = "A signing identity's private key cannot leave this Mac."
  static func exportProblem(_ error: any Error) -> String {
    switch error {
    case BackendNativeSigningOwner.Failure.missingPrivateKey: return missingPrivateKey
    case BackendNativeSigningOwner.Failure.nonExportablePrivateKey: return nonExportablePrivateKey
    case BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable):
      return "A signing identity's keychain is unavailable on this Mac."
    case BackendNativeSigningOwner.Failure.nativeStatus(errSecDataNotAvailable):
      return "A signing identity's key data is unavailable on this Mac."
    case CloudFailure.checksumMismatch:
      return "A signing identity's exported certificate chain could not be verified."
    case BackendNativeSigningOwner.Failure.changed:
      return "A signing identity changed while it was being saved."
    case BackendNativeSigningOwner.Failure.verification:
      return "A signing identity could not be verified on this Mac."
    default: return notExported
    }
  }
  /// Only the signing capture started by "Sync now" inherits this request. Background captures stay quiet.
  @TaskLocal static var retryRequest: RetryRequest?
  final class RetryRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UUID? = UUID()
    func claim() -> UUID? {
      lock.withLock {
        defer { id = nil }
        return id
      }
    }
  }
  private struct ExportFailure {
    let request: UUID?
    let problem: String
    let mayAsk: Bool
  }
  private struct ExportSource: Hashable {
    let id: String
    let keychain: String
  }
  private var failedExports: [ExportSource: ExportFailure] = [:]
  private var saidNotExported = ""
  private var problems: [String] = []
  public func captureProblems() -> [String] { problems }
  /// Deny (cancel), a refused password, or no way to ask: never a reason to ask again by itself.
  static func refusal(_ error: any Error) -> Bool {
    if case BackendNativeSigningOwner.Failure.nativeStatus(let status) = error,
      [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed,
       OSStatus(truncatingIfNeeded: CSSMERR_CSP_OPERATION_AUTH_DENIED)].contains(status) { return true }
    if case BackendArrivalSigning.Failure.badPassword = error { return true }
    return (error as? CloudFailure) == .secretsLocked
  }
  /// Review 2 (r12-keys-save): the keychain itself answered with a status of its own (it may have shown its window first).
  static func keychainAnswered(_ error: any Error) -> Bool {
    if case BackendNativeSigningOwner.Failure.nativeStatus(_) = error { return true }
    return false
  }
  private static func keychainUnavailable(_ error: any Error) -> Bool {
    if case BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable) = error { return true }
    return false
  }
  private final class Known: @unchecked Sendable {
    private let lock = NSLock()
    private weak var owner: BackendProjectSecretFilesSavedDeleteOwner?
    func bind(_ owner: BackendProjectSecretFilesSavedDeleteOwner) { lock.withLock { self.owner = owner } }
    func excluded(_ id: String) async throws -> Bool {
      guard let current = lock.withLock({ owner }) else { return false }
      return try await current.arrivalDisposition(id) == .notOnThisDevice
    }
    func record(_ id: String) async -> CloudSecretRecord? {
      let current = lock.withLock { owner }
      return await current?.lastExchanged(id)
    }
  }

  struct Value: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case identity, protectedIdentity, certificate, provisioning }
    let kind: Kind
    let name: String
    let certificate: Data
    let chain: [Data]
    let bytes: Data
    let password: Data
    var id: String {
      switch kind {
      case .identity, .protectedIdentity, .certificate: "identity/" + CloudSecretsCrypto.hash(certificate)
      case .provisioning: "profile/" + CloudSecretsCrypto.hash(Data(name.utf8))
      }
    }
    func sameMaterial(_ other: Self) -> Bool {
      kind == other.kind && name == other.name && certificate == other.certificate && chain == other.chain
        && (kind == .identity || kind == .protectedIdentity || bytes == other.bytes)
    }
  }
  private struct State: Codable, Equatable {
    var version = 1
    var password: Data?
    var values: [String: Value] = [:]
  }
  public init(dataRoot: URL, roots: BackendCloudSigningRoots,
    cipher: BackendBrowserPasswordsCipher,
    operations: (any BackendNativeSigningOwner.Operations)? = nil,
    requireWriter: @escaping @Sendable () throws -> Void) {
    root = dataRoot.appendingPathComponent("Signing", isDirectory: true)
    keychain = root.appendingPathComponent("arrival-signing.keychain-db")
    vault = root.appendingPathComponent("signing-secrets.bin")
    self.roots = roots
    self.cipher = cipher
    self.requireWriter = requireWriter
    native = operations ?? BackendNativeSigningOwner.SecurityOperations(managedDestination: keychain.path)
  }
  private func read() throws -> State {
    try Task.checkCancellation()
    guard try cipher.available() else { throw CloudFailure.secretsLocked }
    try safeParents()
    guard let bytes = try BackendAccountFiles.boundedRead(vault, maximum: 64 * 1024 * 1024) else {
      // Existing managed material without its custody is unknown, not a complete empty source.
      guard !FileManager.default.fileExists(atPath: keychain.path) else { throw CloudFailure.secretsLocked }
      if FileManager.default.fileExists(atPath: root.path) {
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        guard !names.contains(where: { $0.hasPrefix("identity-") || $0.hasPrefix("profile-") }) else { throw CloudFailure.secretsLocked }
      }
      return State()
    }
    guard let plain = try cipher.decrypt(bytes).data(using: .utf8),
      let state = try? JSONDecoder().decode(State.self, from: plain), state.version == 1 else {
      throw CloudFailure.secretsLocked
    }
    for (id, value) in state.values { try validate(value); guard value.id == id else { throw CloudFailure.invalidRequest } }
    return state
  }
  private func save(_ state: State) throws {
    try requireWriter()
    let text = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    let encrypted = try cipher.encrypt(text, FileManager.default.fileExists(atPath: vault.path))
    try BackendProjectSecretFilesStore.writePrivate(encrypted, to: vault, root: root)
  }
  private func safeParents() throws {
    // A substituted parent is as unsafe for SecKeychainOpen as it is for a file write.
    let standard = root.standardizedFileURL
    guard standard.resolvingSymlinksInPath().path == standard.path else { throw CloudFailure.unsafeConfiguration }
    for file in [keychain, vault] {
      var info = stat()
      if lstat(file.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw CloudFailure.unsafeConfiguration }
      } else if errno != ENOENT { throw CloudFailure.unavailable }
    }
  }
  private func validate(_ value: Value) throws {
    guard PortablePath.validSegment(value.name), !value.bytes.isEmpty,
      value.bytes.count <= CloudWire.maximumPlainChunkBytes / 2 else { throw CloudFailure.invalidRequest }
    switch value.kind {
    case .identity, .protectedIdentity:
      guard !value.certificate.isEmpty, value.chain.first == value.certificate, !value.password.isEmpty else { throw CloudFailure.invalidRequest }
      let inspected = try native.inspectExport(value.bytes, password: value.password)
      guard inspected.identityCertificateDER == [value.certificate], inspected.chainDER == value.chain else { throw CloudFailure.checksumMismatch }
    case .certificate:
      guard value.bytes == value.certificate, value.chain == [value.certificate], value.password.isEmpty else { throw CloudFailure.invalidRequest }
    case .provisioning:
      guard value.certificate.isEmpty, value.chain.isEmpty, value.password.isEmpty,
        ["mobileprovision", "provisionprofile"].contains((value.name as NSString).pathExtension.lowercased()) else { throw CloudFailure.invalidRequest }
    }
  }
  private func value(_ record: CloudSecretRecord) throws -> Value {
    let value = try BackendCloudSecretsRecords.decode(Value.self, record, source: sourceId, domain: domain)
    try validate(value)
    guard record.recordId == value.id else { throw CloudFailure.invalidRequest }
    return value
  }
  private func record(_ value: Value) throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record(sourceId, value.id, domain, value)
  }
  private func copyFile(_ value: Value) -> URL {
    let suffix = value.kind == .provisioning ? (value.name as NSString).pathExtension : "p12"
    return root.appendingPathComponent(value.id.replacingOccurrences(of: "/", with: "-") + "." + suffix)
  }
  private func present(_ value: Value, state: State) throws -> Bool {
    switch value.kind {
    case .identity, .certificate:
      guard FileManager.default.fileExists(atPath: keychain.path), let password = state.password else { return false }
      try native.unlock(at: keychain.path, password: password)
      let inspection = try native.inspect(at: keychain.path)
      return value.chain.allSatisfy(inspection.certificateDER.contains)
        && (value.kind == .certificate || inspection.identityCertificateDER.contains(value.certificate))
    case .protectedIdentity, .provisioning:
      return try BackendAccountFiles.boundedRead(copyFile(value), maximum: CloudWire.maximumPlainChunkBytes) == value.bytes
    }
  }
  public func capture() async throws -> [CloudSecretRecord] {
    let request = Self.retryRequest?.claim()
    var state = try read()
    var original = state
    let configured = try roots.read()
    try configured.checkCurrent()
    var captured: [String: Value] = [:]
    var exportProblems: [String: Set<String>] = [:]
    var seenExports = Set<String>()
    var writerChecked = false
    var lockedKeychains = Set<String>()
    for source in configured.keychains where source != keychain.path {
      let isLogin = native.isLoginKeychain(source)
      let isLocked = try native.hasLockedSigningCertificates(in: source)
      if isLocked {
        lockedKeychains.insert(Self.keychainName(source))
        if !isLogin || request == nil { continue }
      }
      var identities: [BackendNativeSigningOwner.LogicalIdentity]
      do { identities = try native.identities(in: source) }
      catch where isLocked && (Self.refusal(error) || Self.keychainUnavailable(error)) { identities = [] }
      if isLocked, identities.isEmpty {
        try requireWriter()
        writerChecked = true
        let native = self.native
        do {
          identities = try await MainActor.run {
            try Task.checkCancellation()
            return try native.identities(in: source, allowInteraction: true)
          }
        } catch where Self.refusal(error) || Self.keychainUnavailable(error) { continue }
      }
      for identity in identities {
        let kind: Value.Kind
        switch identity.purpose {
        case .appIdentity, .deviceIdentity, .machineIdentity: continue
        case .codeSigning: kind = .identity
        // Standalone trust certificates are not signing identities. Their chains travel
        // with the matching private key, without duplicating a leaf found in another root.
        case .certificate: continue
        case .unclassifiedIdentity: kind = .protectedIdentity
        }
        let id = "identity/" + CloudSecretsCrypto.hash(identity.certificateDER)
        // A certificate fingerprint is this immutable key pair's identity. The existing
        // local absence mark remains authoritative after the Bin's retained bytes expire.
        if try await known.excluded(id) { continue }
        let name = CloudSecretsCrypto.hash(identity.certificateDER) + (kind == .certificate ? ".cer" : ".p12")
        let bytes: Data, password: Data, fresh: Bool
        // The existing sealed keeper owns removed originals. Reuse its exact export after
        // Q3 removed our native copy, so random PKCS#12 salt cannot resurrect an old value.
        let retained = await known.record(id)
        let old = state.values[id] ?? retained.flatMap {
          try? BackendCloudSecretsRecords.decode(Value.self, $0, source: sourceId, domain: domain)
        }
        if let old, old.kind == kind, old.chain == identity.chainDER {
          bytes = old.bytes; password = old.password; fresh = false
        } else if kind == .certificate { bytes = identity.certificateDER; password = Data(); fresh = false }
        else {
          let exportSource = ExportSource(id: id, keychain: source)
          let firstExport = seenExports.insert(id).inserted
          let previous = failedExports[exportSource]
          if let previous, request == nil || request == previous.request {
            exportProblems[id, default: []].insert(previous.problem)
            continue
          }
          // r12-keys-save, review 1: a copy that cannot save never asks his keychain.
          if !writerChecked { try requireWriter(); writerChecked = true }
          password = try native.randomPassword()
          try configured.checkCurrent()
          try Task.checkCancellation()
          let canAsk = isLogin && identity.chainDER.count == 1
          // Later copies stay quiet. A prior failure from another copy also requires a quiet attempt first.
          let mayAsk = firstExport && canAsk && request != nil
          var asked = mayAsk && previous?.mayAsk == true
            && !failedExports.keys.contains { $0.id == id && $0 != exportSource }
          var exported = false
          do {
            let made: Data
            if asked {
              made = try await interactiveExport(identity, password: password)
            } else {
              do { made = try native.export(identity, password: password, allowInteraction: false) }
              catch where mayAsk && (Self.keychainUnavailable(error) || Self.refusal(error)) {
                asked = true
                made = try await interactiveExport(identity, password: password)
              }
            }
            exported = true
            try validate(Value(kind: kind, name: name, certificate: identity.certificateDER,
              chain: identity.chainDER, bytes: made, password: password))
            bytes = made
          }
          catch is CancellationError { throw CancellationError() }
          catch {
            let canRetry = !exported && (Self.refusal(error) || Self.keychainUnavailable(error))
            if canRetry, (try? native.hasLockedSigningCertificates(in: source)) == true {
              lockedKeychains.insert(Self.keychainName(source))
              continue
            }
            // An unreadable identity must not prevent the others from travelling.
            let problem = canAsk && canRetry && Self.refusal(error) ? Self.waitingForOK : Self.exportProblem(error)
            exportProblems[id, default: []].insert(problem)
            if case BackendNativeSigningOwner.Failure.nativeStatus(let code) = error {
              CloudSyncDiagnostics.shared.info("signing native code: \(code)")
            } else {
              CloudSyncDiagnostics.shared.info("signing export check: " + CloudSecretsLog.cause(error))
            }
            failedExports[exportSource] = canRetry || asked || exported || Self.keychainAnswered(error)
              ? .init(request: request, problem: problem, mayAsk: firstExport && canAsk && canRetry)
              : nil
            continue
          }
          failedExports[exportSource] = nil
          fresh = true
        }
        let value = Value(kind: kind, name: name, certificate: identity.certificateDER,
          chain: identity.chainDER, bytes: bytes, password: password)
        if !fresh { try validate(value) }
        if let prior = captured[id], !prior.sameMaterial(value) { throw CloudFailure.idReused }
        captured[id] = value
        if state.values[id] != nil || old == nil { state.values[id] = value }
        // Review 1: an export he has just allowed is kept at once. Saved only at the end, any later failure of this look
        // (another keychain, a profile folder, a cancelled look) threw it away and the next look asked for it again.
        if fresh, state != original {
          guard try read() == original else { throw CloudFailure.versionChanged }
          try save(state)
          original = state
        }
      }
      if isLocked, try !native.hasLockedSigningCertificates(in: source) {
        lockedKeychains.remove(Self.keychainName(source))
      }
    }
    for directory in configured.provisioning {
      var info = stat()
      if lstat(directory.path, &info) != 0 {
        if errno == ENOENT { continue }
        throw CloudFailure.unavailable
      }
      guard info.st_mode & S_IFMT == S_IFDIR,
        directory.standardizedFileURL.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else { throw CloudFailure.unsafeConfiguration }
      for name in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        where ["mobileprovision", "provisionprofile"].contains((name as NSString).pathExtension.lowercased()) {
        guard let bytes = try BackendAccountFiles.boundedRead(directory.appendingPathComponent(name), maximum: CloudWire.maximumPlainChunkBytes / 2) else {
          throw CloudFailure.versionChanged
        }
        let value = Value(kind: .provisioning, name: name, certificate: Data(), chain: [], bytes: bytes, password: Data())
        try validate(value)
        if let prior = captured[value.id], prior != value { throw CloudFailure.idReused }
        captured[value.id] = value
      }
    }
    try configured.checkCurrent()
    // A missing external source is not authority to delete an app-owned travelled copy.
    for (id, value) in state.values where captured[id] == nil {
      if value.kind != .provisioning, try await known.excluded(id) { continue }
      if try present(value, state: state) { captured[id] = value }
    }
    guard try read() == original else { throw CloudFailure.versionChanged }
    if state != original { try save(state) }
    // A saved copy satisfies capture even if another keychain refused the same certificate.
    let unsaved = exportProblems.filter { captured[$0.key] == nil }
    let unsavedProblems = unsaved.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    let notExported = unsavedProblems.subtracting([Self.waitingForOK]).sorted()
    problems = (unsavedProblems.contains(Self.waitingForOK) ? [Self.waitingForOK] : []) + notExported
    if !lockedKeychains.isEmpty {
      let names = lockedKeychains.sorted().joined(separator: ", ")
      problems.append(lockedKeychains.count == 1
        ? "Signing certificates are waiting because the \(names) keychain is locked."
        : "Signing certificates are waiting because these keychains are locked: \(names).")
    }
    // One plain line when it changes: how many and the kind of failure, never a name or a certificate.
    var said = ""
    if !notExported.isEmpty {
      let count = unsaved.values.count(where: { $0.contains { $0 != Self.waitingForOK } })
      said = "signing: \(count) identities wait; \(notExported.joined(separator: ", "))"
    }
    if said != saidNotExported {
      saidNotExported = said
      if !said.isEmpty { CloudSyncDiagnostics.shared.info(said) }
    }
    return try captured.keys.sorted().compactMap { captured[$0] }.map(record)
  }
  private static func keychainName(_ source: String) -> String {
    var name = URL(fileURLWithPath: source).lastPathComponent
    for suffix in [".keychain-db", ".keychain"] where name.hasSuffix(suffix) {
      name.removeLast(suffix.count)
      break
    }
    return String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
  }
  private func interactiveExport(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) async throws -> Data {
    let native = self.native
    return try await MainActor.run {
      try Task.checkCancellation()
      return try native.export(identity, password: password, allowInteraction: true)
    }
  }
  public func validate(_ record: CloudSecretRecord) async throws { _ = try value(record) }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    let incoming = try value(record)
    var state = try read()
    if let local = state.values[incoming.id], !local.sameMaterial(incoming) { return .keptBoth }
    if try present(incoming, state: state) {
      if state.values[incoming.id] == nil { state.values[incoming.id] = incoming; try save(state) }
      return .alreadyPresent
    }
    try requireWriter()
    // Persist custody before the native mutation so a failed import can be retried after restart.
    state.values[incoming.id] = incoming
    if incoming.kind == .identity || incoming.kind == .certificate {
      let exists = FileManager.default.fileExists(atPath: keychain.path)
      if state.password == nil {
        guard !exists else { throw CloudFailure.secretsLocked }
        state.password = try native.randomPassword()
      }
      try save(state)
      guard let password = state.password else { throw CloudFailure.secretsLocked }
      try safeParents()
      if !exists { try native.createIsolated(at: keychain.path, password: password) }
      // Security creates the database 0644; the managed copy stays private like the rest of Signing.
      guard chmod(keychain.path, 0o600) == 0 else { throw CloudFailure.unavailable }
      try requireWriter()
      try native.unlock(at: keychain.path, password: password)
      if incoming.kind == .identity { try native.importIdentity(incoming.bytes, at: keychain.path, password: incoming.password) }
      for certificate in incoming.chain { try native.addCertificate(certificate, at: keychain.path) }
    } else {
      try save(state)
      try BackendProjectSecretFilesStore.writePrivate(incoming.bytes, to: copyFile(incoming), root: root)
    }
    guard try present(incoming, state: state) else { throw CloudFailure.checksumMismatch }
    return .applied
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    let incoming = try value(record), state = try read()
    if outcome == .keptBoth { return state.values[incoming.id] != nil }
    return try present(incoming, state: state)
  }
  public func removeCompared(_ record: CloudSecretRecord) async throws -> Bool {
    let expected = try value(record)
    var state = try read()
    guard let local = state.values[expected.id] else { return true }
    guard local.sameMaterial(expected) else { return false }
    try requireWriter()
    if local.kind == .identity || local.kind == .certificate {
      if FileManager.default.fileExists(atPath: keychain.path) {
        guard let password = state.password else { throw CloudFailure.secretsLocked }
        try native.unlock(at: keychain.path, password: password)
        try native.remove(certificateDER: local.certificate, identity: local.kind == .identity, at: keychain.path)
      }
    } else {
      let file = copyFile(local)
      if let bytes = try BackendAccountFiles.boundedRead(file, maximum: CloudWire.maximumPlainChunkBytes) {
        guard bytes == local.bytes else { return false }
        guard unlink(file.path) == 0 else { throw CloudFailure.unavailable }
      }
    }
    state.values[local.id] = nil
    try save(state)
    return true
  }
  public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
    macName: @escaping @Sendable (String) async -> String?, serviceClock: @escaping @Sendable () async -> Int64?,
    now: @escaping @Sendable () -> Int64) -> BackendProjectSecretFilesSavedDeleteOwner {
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate,
      name: { record in (try? BackendCloudSecretsRecords.decode(Value.self, record, source: Self.source, domain: .app))?.name ?? "Signing identity" },
      remove: { try await self.removeCompared($0) }, macName: macName, serviceClock: serviceClock, now: now,
      sameValue: { left, right in
        guard let a = try? BackendCloudSecretsRecords.decode(Value.self, left, source: Self.source, domain: .app),
          let b = try? BackendCloudSecretsRecords.decode(Value.self, right, source: Self.source, domain: .app) else { return false }
        return a.sameMaterial(b)
      })
    known.bind(owner)
    return owner
  }
}
