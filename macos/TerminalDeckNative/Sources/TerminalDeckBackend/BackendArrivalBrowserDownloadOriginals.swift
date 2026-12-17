import Darwin
import Foundation
import TerminalDeckNativeCore

/// An adapter over the downloads owner's ledger and the account Engine's content custody.
/// It constructs no account, cache, sender, key root or browser runtime.
public enum BackendArrivalBrowserDownloadOriginals {
  public enum Failure: Error, Equatable, Sendable {
    case unavailable, busy, incompleteInventory, wrongAccount, changedOriginal
    case invalidReceipt, pendingReadback, invalidRoute, stopped
  }

  public enum SaveRoute: String, Codable, CaseIterable, Sendable {
    case download, screenshot, userScreenshot, fullPageScreenshot, elementScreenshot
    case pdfScreenshot, markedScreenshot, croppedScreenshot
    var type: BackendArrivalBrowser.RecordType { self == .download ? .download : .screenshot }
  }

  /// Installed by the enabled native assembly. `check` is the actual profile/navigation,
  /// mark/choice/expected-head AND original RPC grant check, called inside final mutations.
  /// The callback acquires the real writer or throws busy; it cannot wait on another writer
  /// inside a G02 held-account callback. Absence never becomes a complete empty inventory.
  public typealias OwnerMutation = @Sendable (ArrivalEntry?, () throws -> Void) throws -> Void

  public struct Binding: Sendable {
    public let subject: String
    public let deviceID: String
    public let keyEpoch: Int
    public let roots: [URL]
    public let authority: BackendArrivalW5Browser.Authority
    public let files: BackendArrivalB1FileAuthority
    public let content: BackendArrivalOriginalContent
    public let withOwnerMutation: OwnerMutation
    public let check: @Sendable (ArrivalEntry?) throws -> Void
    public init(subject: String, deviceID: String, keyEpoch: Int, roots: [URL],
      authority: BackendArrivalW5Browser.Authority, files: BackendArrivalB1FileAuthority,
      content: BackendArrivalOriginalContent, withOwnerMutation: @escaping OwnerMutation,
      check: @escaping @Sendable (ArrivalEntry?) throws -> Void) {
      self.subject = subject; self.deviceID = deviceID; self.keyEpoch = keyEpoch; self.roots = roots
      self.authority = authority; self.files = files; self.content = content
      self.withOwnerMutation = withOwnerMutation; self.check = check
    }
  }

  struct OwnerBinding: Sendable {
    let subject: String
    let deviceID: String
    let keyEpoch: Int
    let roots: [URL]
    let authority: BackendArrivalW5Browser.Authority
    let files: BackendArrivalB1FileAuthority
    let content: BackendArrivalOriginalContent?
    let port: ContentPort
    let withOwnerMutation: OwnerMutation
    let check: @Sendable (ArrivalEntry?) throws -> Void
    init(_ binding: Binding) {
      subject = binding.subject; deviceID = binding.deviceID; keyEpoch = binding.keyEpoch
      roots = binding.roots; authority = binding.authority; files = binding.files
      content = binding.content; port = .init(content: binding.content)
      withOwnerMutation = binding.withOwnerMutation; check = binding.check
    }
    init(subject: String, deviceID: String, keyEpoch: Int, roots: [URL],
      authority: BackendArrivalW5Browser.Authority, files: BackendArrivalB1FileAuthority,
      port: ContentPort, withOwnerMutation: @escaping OwnerMutation, check: @escaping @Sendable (ArrivalEntry?) throws -> Void) {
      self.subject = subject; self.deviceID = deviceID; self.keyEpoch = keyEpoch
      self.roots = roots; self.authority = authority; self.files = files
      content = nil; self.port = port; self.withOwnerMutation = withOwnerMutation; self.check = check
    }
    func withMutation<T>(entry: ArrivalEntry?, _ operation: () throws -> T) throws -> T {
      var result: T?
      var invoked = false
      try withOwnerMutation(entry) {
        guard !invoked else { throw Failure.busy }
        invoked = true
        result = try authority.withMutation { try check(entry); return try operation() }
      }
      guard invoked, let result else { throw Failure.unavailable }
      return result
    }

  }

  public static func entries(owner: BackendBrowserDownloads,
    content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> AsyncThrowingStream<ArrivalEntry, Error> {
    let cut = try await owner.arrivalOriginalEntries(content: content, lifetime: lifetime)
    return stream(cut) { try await owner.arrivalCheckSource(content: content, lifetime: lifetime) }
  }

  static func stream(_ entries: [ArrivalEntry], check: @escaping @Sendable () async throws -> Void)
    -> AsyncThrowingStream<ArrivalEntry, Error> {
    let cursor = Cursor(entries)
    return AsyncThrowingStream(unfolding: {
      try Task.checkCancellation()
      try await check()
      return await cursor.next()
    })
  }

  private actor Cursor {
    private let entries: [ArrivalEntry]
    private var offset = 0
    init(_ entries: [ArrivalEntry]) { self.entries = entries }
    func next() -> ArrivalEntry? {
      guard offset < entries.count else { return nil }
      defer { offset += 1 }
      return entries[offset]
    }
  }

  struct Metadata: Codable, Equatable, Sendable {
    var entry: ArrivalEntry
    var accepted: ArrivalIndexAnswer?
    func validate() throws {
      let record = try BackendArrivalBrowser.record(entry)
      guard entry.removed == nil, [.download, .screenshot].contains(record.recordType) else { throw Failure.changedOriginal }
    }
  }

  struct Manifest: Codable, Equatable, Sendable {
    let id: String
    let revision: String
    let route: SaveRoute
    let profileID: String
    var fields: CloudValue
    let modifiedAt: Int64
    let historicalProvenanceUnknown: Bool
    var localPath: String
    var stagingPath: String? = nil
    var identity: BackendBrowserDownloadsStorage.FileIdentity?
    var entry: ArrivalEntry?
    var original: ArrivalPinnedRangeStage.Original?
    var inert: Bool
    var pending: Bool
    var accepted: ArrivalIndexAnswer?

    func validate() throws {
      guard !id.isEmpty, UUID(uuidString: revision) != nil, BackendBrowserProfiles.validID(profileID),
        modifiedAt >= 0, fields.raw.fields != nil, (identity?.bytes ?? 0) >= 0, identity != nil || pending else { throw Failure.changedOriginal }
      _ = try BackendBrowserDownloadsStorage.validPath(localPath)
      if let stagingPath { _ = try BackendBrowserDownloadsStorage.validPath(stagingPath) }
      if let entry {
        let record = try BackendArrivalBrowser.record(entry)
        guard entry.removed == nil, record.identity == id, record.profileId == profileID,
          record.recordType == route.type, record.fields == fields, entry.versionId == revision, record.file != nil,
          identity == nil || entry.rawBytes.value == identity?.bytes else { throw Failure.changedOriginal }
        if let original { try validate(original, entry: entry) }
      } else if original != nil || accepted != nil { throw Failure.changedOriginal }
    }

    private func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
      try BackendArrivalBrowserDownloadOriginals.validate(original, entry: entry)
    }
  }

  /// These ports are an internal test seam; production always binds the supplied account objects.
  struct ContentPort: Sendable {
    let retain: @Sendable (ArrivalEntry, URL, CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    init(content: BackendArrivalOriginalContent) {
      retain = { entry, url, lifetime in
        try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: url, content: content, lifetime: lifetime)
      }
      read = { try await content.read($0, offset: $1, maximumBytes: $2) }
    }
    init(retain: @escaping @Sendable (ArrivalEntry, URL, CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data) {
      self.retain = retain; self.read = read
    }
  }

  static func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
    guard !original.sourceId.isEmpty, !original.originalId.isEmpty,
      !original.sourceId.contains("\0"), !original.originalId.contains("\0"),
      original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw Failure.changedOriginal }
  }

  static func receipt(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else { throw Failure.invalidReceipt }
  }

  static func key(_ entry: ArrivalEntry) -> String { entry.recordId + ":" + entry.versionId }

  /// A received file is prepared in an UNLINKED descriptor in the existing owner directory.
  /// Protected G06 remains the crash/restart source. No durable plaintext transfer cache is made.
  final class ReceivedFile: @unchecked Sendable {
    private let lock = NSLock()
    private let descriptor: Int32
    private var closed = false
    let entry: ArrivalEntry
    let target: URL
    init(entry: ArrivalEntry, target: URL, directory: URL) throws {
      self.entry = entry; self.target = target
      let directory = try BackendBrowserDownloadsStorage.directory(directory, create: false)
      defer { Darwin.close(directory) }
      let temporary = ".td-received-" + UUID().uuidString
      let fd = openat(directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
      guard unlinkat(directory, temporary, 0) == 0 else { Darwin.close(fd); throw ArrivalReceiveFailure.diskIO }
      descriptor = fd
    }
    deinit { if !closed { Darwin.close(descriptor) } }
    func append(_ bytes: Data, offset: Int64) throws {
      try lock.withLock {
        guard !closed else { throw Failure.stopped }
        try BackendBrowserDownloadsStorage.write(descriptor, bytes: bytes, offset: offset)
      }
    }
    func verify() throws {
      try lock.withLock {
        guard !closed, try BackendBrowserDownloadsStorage.digest(descriptor) == (entry.rawBytes.value, entry.rawSha256) else {
          throw Failure.changedOriginal
        }
      }
    }
    func install() throws -> BackendBrowserDownloadsStorage.LandedFile {
      try lock.withLock {
        guard !closed else { throw Failure.stopped }
        return try BackendBrowserDownloadsStorage.install(descriptor, entry: entry, target: target)
      }
    }
    func close() {
      lock.withLock {
        if !closed { closed = true; Darwin.close(descriptor) }
      }
    }
  }

  static func prepareReceived(entry: ArrivalEntry, destination: URL, root: URL, binding: OwnerBinding,
    expected: BackendBrowserDownloadsStorage.Snapshot, snapshot: BackendBrowserDownloadsStorage.Snapshot,
    manifest: Manifest, read: BackendArrivalBrowserFileCustody.Read) async throws -> BackendArrivalBrowserFileCustody.Prepared {
    try binding.authority.withMutation { try binding.check(entry) }
    guard expected.subject == binding.subject, snapshot.subject == binding.subject else { throw Failure.wrongAccount }
    try manifest.validate()
    let received = try ReceivedFile(entry: entry, target: destination, directory: root)
    do {
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        try binding.authority.withMutation { try binding.check(entry) }
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset))
        let bytes = try await read(offset, maximum)
        try binding.authority.withMutation { try binding.check(entry) }
        guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalReceiveFailure.ownerVerification }
        try received.append(bytes, offset: offset); offset += Int64(bytes.count)
      }
      try binding.authority.withMutation { try binding.check(entry) }
      try received.verify()
      let transaction = try ImportTransaction(file: received, root: root, subject: binding.subject,
        binding: binding, expected: expected, snapshot: snapshot, manifest: manifest)
      return .init(commit: { try transaction.commit(readback: $0) },
        accept: { try transaction.accept($0) }, abandon: { transaction.abandon() })
    } catch { received.close(); throw error }
  }

  /// The final callbacks run synchronously under G02 and the real browser authority. This is
  /// the downloads actor's own reserved ledger cut, not a second owner or a TaskLocal lock.
  final class ImportTransaction: @unchecked Sendable {
    private let lock = NSLock()
    private let file: ReceivedFile
    private let root: URL
    private let subject: String
    private let binding: OwnerBinding
    private let expected: BackendBrowserDownloadsStorage.Snapshot
    private var snapshot: BackendBrowserDownloadsStorage.Snapshot
    private var committed = false
    private var accepted = false
    private let entry: ArrivalEntry
    init(file: ReceivedFile, root: URL, subject: String, binding: OwnerBinding,
      expected: BackendBrowserDownloadsStorage.Snapshot, snapshot: BackendBrowserDownloadsStorage.Snapshot, manifest: Manifest) throws {
      guard let entry = manifest.entry else { throw Failure.changedOriginal }
      self.file = file; self.root = root; self.subject = subject; self.binding = binding
      self.expected = expected; self.snapshot = snapshot; self.entry = entry
      if let index = self.snapshot.manifests.firstIndex(where: { $0.entry.map(BackendArrivalBrowserDownloadOriginals.key) == BackendArrivalBrowserDownloadOriginals.key(entry) }) {
        guard self.snapshot.manifests[index].entry == entry else { throw Failure.changedOriginal }
        self.snapshot.manifests[index] = manifest
      } else { self.snapshot.manifests.append(manifest) }
    }
    func commit(readback: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      try lock.withLock {
        try binding.withMutation(entry: entry) {
          guard subject == snapshot.subject else { throw Failure.wrongAccount }
          if !committed {
            let disk = try BackendBrowserDownloadsStorage.readSnapshot(root: root)
            guard disk == expected || disk == snapshot else { throw Failure.changedOriginal }
            // Pending metadata precedes publication of any file. Failed readback remains replayable.
            try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
            let landed = try file.install()
            let receipt = try readback()
            try BackendArrivalBrowserDownloadOriginals.receipt(receipt, entry: entry)
            guard let index = snapshot.manifests.firstIndex(where: { $0.entry.map(BackendArrivalBrowserDownloadOriginals.key) == BackendArrivalBrowserDownloadOriginals.key(entry) }) else { throw Failure.changedOriginal }
            snapshot.manifests[index].identity = try .init(landed)
            try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
            committed = true
            return receipt
          }
          let receipt = try readback()
          try BackendArrivalBrowserDownloadOriginals.receipt(receipt, entry: entry)
          return receipt
        }
      }
    }
    func accept(_ receipt: ArrivalPlacementReceipt) throws {
      try lock.withLock {
        try binding.withMutation(entry: entry) {
          try BackendArrivalBrowserDownloadOriginals.receipt(receipt, entry: entry)
          guard committed else { throw Failure.pendingReadback }
          if accepted { return }
          guard let index = snapshot.manifests.firstIndex(where: { $0.entry.map(BackendArrivalBrowserDownloadOriginals.key) == BackendArrivalBrowserDownloadOriginals.key(entry) }) else { throw Failure.changedOriginal }
          let current = try BackendBrowserDownloadsStorage.readableFile(file.target).receipt
          guard current.size == entry.rawBytes.value, try current.digest() == "sha256:" + entry.rawSha256 else { throw Failure.changedOriginal }
          snapshot.manifests[index].pending = false
          try BackendBrowserDownloadsStorage.writeSnapshot(snapshot, root: root)
          accepted = true; file.close()
        }
      }
    }
    func abandon() { lock.withLock { if !committed { file.close() } } }
  }
}
