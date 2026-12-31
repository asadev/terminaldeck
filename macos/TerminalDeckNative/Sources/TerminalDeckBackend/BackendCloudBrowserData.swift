import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Browser-owned values on the released saved-data route. Large values use small ordinary
/// secret records, not a new transport or an Arrival catalogue. Receiving a part acknowledges
/// durable encrypted custody only; the last part must also pass the actual owner's readback.
public actor BackendCloudBrowserData: CloudSecretsPagedStore, CloudSecretsKeyedStore, CloudSecretsCaptureReporting {
  public nonisolated static let source = "browser-data"
  public nonisolated let sourceId = BackendCloudBrowserData.source
  public nonisolated let inventoryRow = "I22"
  public nonisolated let domain = CloudSecretsDomain.browserCookies
  public static let partBytes = 16_384

  public enum Kind: String, Codable, Sendable { case profile, bookmark, history, cookie, download, downloadRecord, siteData, tab }
  public enum Material: Sendable { case bytes(Data), file(URL) }
  public struct Item: Sendable {
    public let kind: Kind
    public let profile: NativeRPCValue
    public let id: String
    public let material: Material
    public let metadata: NativeRPCValue
    public init(kind: Kind, profile: NativeRPCValue, id: String, material: Material, metadata: NativeRPCValue = .object([])) {
      self.kind = kind; self.profile = profile; self.id = id; self.material = material; self.metadata = metadata
    }
  }
  public struct Capture: Sendable {
    public let items: [Item]
    public let problems: [String]
    public init(items: [Item], problems: [String] = []) { self.items = items; self.problems = problems }
  }
  public struct Value: Codable, Equatable, Sendable {
    public let kind: Kind
    public let profile: CloudValue
    public let id: String
    public let hash: String
    public let bytes: Int64
    public let at: Int64
    public let metadata: CloudValue
    public var profileID: String { profile.raw["id"].string ?? "" }
    var key: String { CloudSyncBytes.hash(Data((kind.rawValue + "\n" + profileID + "\n" + id).utf8)) }
    var version: String {
      guard let encoded = try? CloudSyncCanonical.encode(self) else { return "" }
      return CloudSyncBytes.hash(encoded)
    }
    var count: Int { max(1, Int((bytes + Int64(BackendCloudBrowserData.partBytes) - 1) / Int64(BackendCloudBrowserData.partBytes))) }
  }
  private struct Part: Codable, Equatable, Sendable {
    let value: Value
    let index: Int
    let data: Data
    var id: String { value.version + "-" + String(index) }
  }
  private struct Head: Codable, Sendable { let value: Value; let applied: Bool }
  private struct Preimage: Codable, Sendable { let value: Value; let bytes: Data }
  /// The native writer holds its profile barrier through prepare, physical readback and this
  /// commit. A crash leaves an encrypted preimage for that same writer to settle on retry.
  public struct NativeTransaction: Sendable {
    public let expectedHash: String?
    public let previous: @Sendable () async throws -> Data?
    public let prepare: @Sendable (Data) async throws -> Void
    public let commit: @Sendable () async throws -> Void
    /// Whether another item of this kind and profile is on this Mac through the Cloud (a cookie asks for its `besideIdentity`).
    public var landed: @Sendable (String) async throws -> Bool = { _ in false }
  }
  public struct Ports: Sendable {
    public let capture: @Sendable () async throws -> Capture
    public let apply: @Sendable (Value, URL, Bool, NativeTransaction) async throws -> CloudApplyStatus
    public let verify: @Sendable (Value, URL, CloudApplyStatus) async throws -> Bool
    public init(capture: @escaping @Sendable () async throws -> Capture,
      apply: @escaping @Sendable (Value, URL, Bool, NativeTransaction) async throws -> CloudApplyStatus,
      verify: @escaping @Sendable (Value, URL, CloudApplyStatus) async throws -> Bool) {
      self.capture = capture; self.apply = apply; self.verify = verify
    }
  }
  private let root: URL
  private let ports: Ports
  private let requireWriter: @Sendable () throws -> Void
  private let now: @Sendable () -> Int64
  private var keys: CloudSecretsStoreKeys?
  private var binding = CloudArrivalWriteLifetime()
  private var problems: [String] = []
  private var capturedItems = 0
  private var busy = false
  private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
  private var reapedSlot: String?
  public init(root: URL, ports: Ports, requireWriter: @escaping @Sendable () throws -> Void,
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
    self.root = root; self.ports = ports; self.requireWriter = requireWriter; self.now = now
  }
  private static func slot(_ keys: CloudSecretsStoreKeys) -> String {
    HMAC<SHA256>.authenticationCode(for: Data("browser-data-local".utf8), using: keys.local)
      .map { String(format: "%02x", $0) }.joined()
  }
  private var keySlot: String? { keys.map(Self.slot) }
  public func use(keys: CloudSecretsStoreKeys?) {
    let slot = keys.map(Self.slot)
    if slot != keySlot || keys?.epoch != self.keys?.epoch {
      binding.invalidate(); binding = CloudArrivalWriteLifetime()
    }
    self.keys = keys
    if keys == nil { binding.invalidate() }
    if keys != nil, !busy, reapedSlot != keySlot, (try? reapIncoming()) != nil { reapedSlot = keySlot }
  }
  /// A process killed during native placement can leave its transient plaintext handoff.
  /// The authoritative parts and rollback preimage are encrypted; reopen only those.
  private func reapIncoming() throws {
    try requireWriter()
    let directory = try folder()
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    let fd = try BackendBrowserDownloadsStorage.directory(directory, create: false)
    defer { Darwin.close(fd) }
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
      where name.hasSuffix(".incoming") && UUID(uuidString: String(name.dropLast(".incoming".count))) != nil {
      var info = stat()
      if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG {
        guard unlinkat(fd, name, 0) == 0 else { throw CloudFailure.unavailable }
      }
    }
  }
  public func captureProblems() -> [String] { problems }
  public func captureItemCount() -> Int? { capturedItems }
  private func folder() throws -> URL {
    guard let keys else { throw CloudFailure.secretsLocked }
    return root.appendingPathComponent(Self.slot(keys) + "-" + String(keys.epoch), isDirectory: true)
  }
  private func write<T: Encodable>(_ value: T, name: String) throws {
    try requireWriter()
    guard let keys else { throw CloudFailure.secretsLocked }
    let bytes = try JSONEncoder().encode(value)
    let sealed = try AES.GCM.seal(bytes, using: keys.local, authenticating: Data(name.utf8))
    guard let combined = sealed.combined else { throw CloudFailure.unavailable }
    let directory = try folder()
    try BackendProjectSecretFilesStore.writePrivate(combined, to: directory.appendingPathComponent(name), root: directory)
  }
  private func read<T: Decodable>(_ type: T.Type, name: String, maximum: Int = 65_536) throws -> T? {
    guard let keys else { throw CloudFailure.secretsLocked }
    guard let bytes = try BackendAccountFiles.boundedRead(try folder().appendingPathComponent(name), maximum: maximum) else { return nil }
    let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: keys.local, authenticating: Data(name.utf8))
    return try JSONDecoder().decode(type, from: plain)
  }
  private func record(_ part: Part) throws -> CloudSecretRecord {
    .init(sourceId: sourceId, recordId: part.id, domain: domain.rawValue,
      payload: CloudValue(try NativeRPCValue.parseJSON(JSONEncoder().encode(part))))
  }
  private func part(_ record: CloudSecretRecord) throws -> Part {
    guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
    let part = try JSONDecoder().decode(Part.self, from: record.payload.raw.encodedJSON())
    let value = part.value
    guard BackendBrowserProfiles.validID(value.profileID), !value.id.isEmpty,
      value.hash.count == 64, value.hash.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
      value.bytes >= 0, value.bytes <= Int64.max - Int64(Self.partBytes), value.at >= 0, !value.version.isEmpty,
      part.index >= 0, part.index < value.count, part.id == record.recordId,
      part.data.count == Int(min(Int64(Self.partBytes), value.bytes - Int64(part.index * Self.partBytes))) else {
      throw CloudFailure.invalidRequest
    }
    return part
  }
  public func validate(_ record: CloudSecretRecord) throws { _ = try part(record) }
  /// One look in progress (review P2-M3): the native items (small values and download file references), and the
  /// item whose parts are being cut, with its open file. The store's lock is held from `beginPages` to `endPages`.
  private struct Look {
    let id: UUID
    let maximum: Int
    let epoch: Int?
    let slot: String?
    let binding: CloudArrivalWriteLifetime
    let items: [Item]
    var next = 0
    var current: Cutting?
    var seen: Set<String> = []
  }
  private struct Cutting {
    let input: Input
    let value: Value
    let head: Head?
    var index = 0
    var observed = SHA256()
  }
  private var look: Look?
  /// The one-list contract for the callers that take it (an import's settle and kept-both reads).
  public func capture() async throws -> [CloudSecretRecord] {
    let id = try await beginPages(maximumBytes: .max)
    var records: [CloudSecretRecord] = []
    do {
      while let page = try nextPage(id) { records += page }
    } catch {
      endPages(id); throw error
    }
    endPages(id)
    return records
  }
  public func beginPages(maximumBytes: Int) async throws -> UUID {
    try await acquire()
    do {
      let epoch = keys?.epoch, slot = keySlot, localBinding = binding
      try localBinding.check()
      let captured = try await CloudArrivalWriteLifetime.$current.withValue(localBinding) { try await ports.capture() }
      try localBinding.check()
      guard keys?.epoch == epoch, keySlot == slot, keys != nil else { throw CloudFailure.secretsLocked }
      problems = captured.problems
      let id = UUID()
      look = Look(id: id, maximum: max(1, maximumBytes), epoch: epoch, slot: slot, binding: localBinding, items: captured.items)
      return id
    } catch {
      release(); throw error
    }
  }
  public func endPages(_ id: UUID) {
    guard let current = look, current.id == id else { return }
    current.current?.input.close()
    look = nil
    release()
  }
  /// The next page: parts are read from the file only here, and a page ends once it holds `maximum` bytes of part
  /// data. A value's last part never leaves before the whole value is proved (hash and same file), so a file that
  /// changed while it was being cut never completes on another Mac.
  public func nextPage(_ id: UUID) throws -> [CloudSecretRecord]? {
    guard var state = look, state.id == id else { throw CloudFailure.invalidRequest }
    defer { if look?.id == id { look = state } }
    try state.binding.check()
    guard keys?.epoch == state.epoch, keySlot == state.slot, keys != nil else { throw CloudFailure.secretsLocked }
    var records: [CloudSecretRecord] = [], held = 0
    while true {
      try Task.checkCancellation()
      if state.current == nil {
        guard state.next < state.items.count else { break }
        let item = state.items[state.next]
        state.next += 1
        // Review P2-M3: a download is never hashed here a second time. Its owner's digest (kept
        // per unchanged file) is the claim; the one read below that cuts the parts proves it.
        let input = try Input(item.material, claimed: item.kind == .download ? item.metadata["digest"].string : nil)
        let hash = input.hash
        guard item.kind != .download || item.metadata["digest"].string == hash else { input.close(); throw CloudFailure.versionChanged }
        var value = Value(kind: item.kind, profile: CloudValue(item.profile), id: item.id,
          hash: hash, bytes: input.bytes, at: now(), metadata: CloudValue(item.metadata))
        let head: Head?
        do { head = try read(Head.self, name: value.key + "-head") } catch { input.close(); throw error }
        if let head {
          if head.value.hash == hash { value = head.value }
          else {
            guard head.value.at < Int64.max else { input.close(); throw CloudFailure.invalidRequest }
            value = Value(kind: value.kind, profile: value.profile, id: value.id, hash: hash,
              bytes: value.bytes, at: max(now(), head.value.at + 1), metadata: value.metadata)
          }
        }
        guard state.seen.insert(value.key).inserted else { input.close(); throw CloudFailure.idReused }
        state.current = Cutting(input: input, value: value, head: head)
      }
      guard var cutting = state.current else { continue }
      let value = cutting.value
      while cutting.index < value.count {
        if !records.isEmpty, held >= state.maximum { state.current = cutting; return records }
        let bytes = try cutting.input.read(offset: Int64(cutting.index) * Int64(Self.partBytes), maximum: Self.partBytes)
        cutting.observed.update(data: bytes)
        let part = Part(value: value, index: cutting.index, data: bytes)
        // The download itself stays the only copy on this Mac (review P2-M3); small values keep their part.
        if value.kind != .download {
          let target = try folder().appendingPathComponent(part.id)
          if !FileManager.default.fileExists(atPath: target.path) { try write(part, name: part.id) }
        }
        records.append(try record(part))
        held += bytes.count + 1024
        cutting.index += 1
        state.current = cutting
      }
      guard cutting.observed.finalize().map({ String(format: "%02x", $0) }).joined() == value.hash else { throw CloudFailure.versionChanged }
      try cutting.input.check()
      // Review P2-M2: an unchanged head is not written again on every look.
      if cutting.head?.applied != true || cutting.head?.value != value { try write(Head(value: value, applied: true), name: value.key + "-head") }
      cutting.input.close()
      state.current = nil
    }
    capturedItems = state.seen.count
    return records.isEmpty ? nil : records
  }
  /// Descriptor reads reuse the download owner's no-follow file handle. There is no whole
  /// download Data allocation, and the logical cut is rehashed before it can leave capture.
  private struct Input {
    let bytes: Int64
    let hash: String
    let data: Data?
    let file: BackendBrowserDownloadsStorage.LandedFile?
    let descriptor: Int32?
    init(_ material: Material, claimed: String?) throws {
      switch material {
      case .bytes(let value):
        data = value; file = nil; descriptor = nil; bytes = Int64(value.count); hash = CloudSyncBytes.hash(value)
      case .file(let url):
        // The claim is checked by the caller's single read of every part, and `check()`
        // proves the same file (size, times, inode) is still there afterwards.
        guard let claimed, claimed.count == 64, claimed.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
          throw CloudFailure.invalidRequest
        }
        let held = try BackendBrowserDownloadsStorage.readableFile(url).receipt
        let fd = try held.open()
        file = held; descriptor = fd; data = nil; bytes = held.size; hash = claimed
      }
    }
    func close() { if let descriptor { Darwin.close(descriptor) } }
    func check() throws { if let file { let fd = try file.open(); Darwin.close(fd) } }
    func read(offset: Int64, maximum: Int) throws -> Data {
      try Task.checkCancellation()
      let count = Int(min(Int64(maximum), bytes - offset))
      if let data { return data.subdata(in: Int(offset)..<(Int(offset) + count)) }
      guard let descriptor else { throw CloudFailure.unavailable }
      var result = Data(count: count), consumed = 0
      while consumed < count {
        let read = result.withUnsafeMutableBytes { buffer in
          pread(descriptor, buffer.baseAddress?.advanced(by: consumed), count - consumed, off_t(offset + Int64(consumed)))
        }
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { throw CloudFailure.versionChanged }
        consumed += read
      }
      return result
    }
  }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await acquire()
    defer { release() }
    let part = try part(record), value = part.value
    let saved = try read(Part.self, name: part.id)
    if let saved, saved != part { throw CloudFailure.idReused }
    let head = try read(Head.self, name: value.key + "-head")
    // A download this Mac already holds (its own, or one that landed here) keeps no part copies.
    if value.kind == .download, saved == nil, let head, head.applied, head.value == value { return .alreadyPresent }
    if saved == nil { try write(part, name: part.id) }
    if let head, head.applied, head.value.version == value.version { return .alreadyPresent }
    if let head, (head.value.at, head.value.version) > (value.at, value.version) { return .keptBoth }
    // Parts can arrive in any pack/order, and survive interruption. Never pass an incomplete
    // file to an owner, nor reconstruct one from the sending Mac's local path.
    for index in 0..<value.count {
      guard let saved = try read(Part.self, name: value.version + "-" + String(index)) else { return .applied }
      guard saved.value == value, saved.index == index else { throw CloudFailure.checksumMismatch }
    }
    let directory = try folder(), temporary = directory.appendingPathComponent(UUID().uuidString + ".incoming")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw CloudFailure.unavailable }
    defer { Darwin.close(fd) }
    var hash = SHA256(), offset: Int64 = 0
    for index in 0..<value.count {
      guard let saved = try read(Part.self, name: value.version + "-" + String(index)) else { throw CloudFailure.unavailable }
      try BackendBrowserDownloadsStorage.write(fd, bytes: saved.data, offset: offset)
      hash.update(data: saved.data); offset += Int64(saved.data.count)
    }
    guard offset == value.bytes, hash.finalize().map({ String(format: "%02x", $0) }).joined() == value.hash,
      fsync(fd) == 0 else { throw CloudFailure.checksumMismatch }
    let epoch = keys?.epoch, slot = keySlot, localBinding = binding
    try localBinding.check()
    let transaction = NativeTransaction(expectedHash: head?.value.hash,
      previous: { try await self.previous(value, binding: localBinding) },
      prepare: { try await self.prepareNative(value, previous: $0, binding: localBinding) },
      commit: { try await self.commitNative(value, binding: localBinding) },
      landed: { try await self.landed($0, like: value, binding: localBinding) })
    let outcome = try await CloudArrivalWriteLifetime.$current.withValue(localBinding) {
      try await ports.apply(value, temporary, head?.applied == true, transaction)
    }
    try localBinding.check()
    guard keys?.epoch == epoch, keySlot == slot, keys != nil else { throw CloudFailure.secretsLocked }
    if let committed = try read(Head.self, name: value.key + "-head"), committed.applied, committed.value == value {
      dropLandedParts(value); return outcome
    }
    guard outcome != .blocked, try await ports.verify(value, temporary, outcome) else { throw CloudFailure.checksumMismatch }
    if outcome != .keptBoth { try write(Head(value: value, applied: true), name: value.key + "-head"); dropLandedParts(value) }
    return outcome
  }
  /// Review P2-M3: once a download has landed in the Downloads folder and its head is
  /// committed, its encrypted parts are a second copy of the file. The landed file is the copy.
  private func dropLandedParts(_ value: Value) {
    guard value.kind == .download, let directory = try? folder() else { return }
    var kept = 0, reason = ""
    for index in 0..<value.count {
      let file = directory.appendingPathComponent(value.version + "-" + String(index))
      guard FileManager.default.fileExists(atPath: file.path) else { continue }
      do { try FileManager.default.removeItem(at: file) }
      catch { if kept == 0 { reason = String(describing: error) }; kept += 1 }
    }
    // One line per download, not per part: the encrypted copy that stays and why.
    if kept > 0 { NSLog("[browser data] %d saved parts of a landed download could not be removed, so a copy stays on this Mac: %@", kept, reason) }
  }
  private func previous(_ value: Value, binding: CloudArrivalWriteLifetime) throws -> Data? {
    try binding.check()
    guard self.binding === binding else { throw CancellationError() }
    guard let previous = try read(Preimage.self, name: value.key + "-previous", maximum: Int.max) else { return nil }
    if let head = try read(Head.self, name: value.key + "-head"), head.applied, head.value == previous.value { return nil }
    return previous.bytes
  }
  private func landed(_ id: String, like value: Value, binding: CloudArrivalWriteLifetime) throws -> Bool {
    try binding.check()
    guard self.binding === binding else { throw CancellationError() }
    let other = Value(kind: value.kind, profile: value.profile, id: id, hash: "", bytes: 0, at: 0, metadata: value.metadata)
    return try read(Head.self, name: other.key + "-head")?.applied == true
  }
  private func prepareNative(_ value: Value, previous: Data, binding: CloudArrivalWriteLifetime) throws {
    try binding.check()
    guard self.binding === binding else { throw CancellationError() }
    try write(Preimage(value: value, bytes: previous), name: value.key + "-previous")
  }
  private func commitNative(_ value: Value, binding: CloudArrivalWriteLifetime) throws {
    try binding.check()
    guard self.binding === binding else { throw CancellationError() }
    try write(Head(value: value, applied: true), name: value.key + "-head")
    let file = try folder().appendingPathComponent(value.key + "-previous")
    if FileManager.default.fileExists(atPath: file.path) { try? FileManager.default.removeItem(at: file) }
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) throws -> Bool {
    let part = try part(record)
    // The native owner was independently checked before a complete head could be committed.
    if let saved = try read(Part.self, name: part.id) { return saved == part }
    // A download keeps no parts once it is on this Mac: its committed head is the proof.
    guard part.value.kind == .download, let head = try read(Head.self, name: part.value.key + "-head") else { return false }
    return head.applied && head.value == part.value
  }
  /// Native imports emit the same cookie/history events as local edits. Queue their capture
  /// behind the accepted write instead of reporting a false save failure or parking a pack.
  private func acquire() async throws {
    try Task.checkCancellation()
    while busy {
      let id = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
          if Task.isCancelled { waiter.resume(throwing: CancellationError()) }
          else if !busy { waiter.resume() }
          else { waiters[id] = waiter }
        }
      } onCancel: { Task { await self.cancelWaiter(id) } }
      try Task.checkCancellation()
    }
    busy = true
  }
  private func cancelWaiter(_ id: UUID) { waiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
  private func release() {
    busy = false
    let pending = waiters.values
    waiters.removeAll()
    for waiter in pending { waiter.resume() }
  }
}
