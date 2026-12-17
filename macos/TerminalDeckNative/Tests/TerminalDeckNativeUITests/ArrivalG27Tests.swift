import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Write-only fixtures for G27 browser file custody. Synthetic bytes in temporary folders only:
/// no real browser profile, cookie, saved login, download, history, Keychain, account, service,
/// network or window is touched. The scratch range store below stands in for the G05 port in
/// tests only; production binds the Engine's retained instance and has no default supplier.
@Suite(.serialized)
final class ArrivalG27Tests: Sendable {
  private static let device = "09f76994-b387-4a33-84b5-1c0528260764"

  // MARK: fixtures

  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-g27-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  private static func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
  }

  private static func entry(_ type: BackendArrivalBrowser.RecordType = .download, content: Data,
    name: String = "report.bin", version: String = UUID().uuidString.lowercased(),
    parents: [String] = []) throws -> ArrivalEntry {
    let record = BackendArrivalBrowser.Record(profileId: "default", recordType: type, identity: "original-" + name,
      fields: CloudValue(.object([.init("name", .string(name)), .init("state", .string("done"))])),
      file: try PortablePath(anchor: .home, segments: ["Downloads", name]))
    return try BackendArrivalBrowser.entry(record,
      revision: .init(id: version, parents: parents, deviceId: device, modifiedAt: 41, keyEpoch: 2),
      content: .init(bytes: Int64(content.count), sha256: CloudSyncBytes.hash(content)))
  }

  private static func bookmark() throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .bookmark, identity: "https://g27.example.test/",
      fields: CloudValue(.object([.init("url", .string("https://g27.example.test/")), .init("title", .string("t"))]))),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: device, modifiedAt: 41, keyEpoch: 2))
  }

  /// Test-only range store: reads every range through the adapter, hashes the bytes it received
  /// itself (never echoing the entry), and keeps its own immutable copy keyed by a fresh ID.
  final class ScratchRanges: Sendable {
    private let stored = Mutex<[String: Data]>([:])
    private let reads = Mutex<[Int]>([])
    func pin(_ entry: ArrivalEntry, read: @escaping BackendArrivalBrowserFileCustody.Read) async throws
      -> ArrivalPinnedRangeStage.Original {
      var collected = Data()
      while Int64(collected.count) < entry.rawBytes.value {
        let part = try await read(Int64(collected.count), Int.max)
        guard !part.isEmpty else { throw BackendArrivalBrowserFileCustody.Failure.incompleteRange }
        reads.withLock { $0.append(part.count) }
        collected.append(part)
      }
      let id = UUID().uuidString.lowercased()
      stored.withLock { $0[id] = collected }
      return .init(sourceId: "browser-downloads", originalId: id, rawBytes: Int64(collected.count),
        rawSha256: CloudSyncBytes.hash(collected), storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    }
    func read(_ original: ArrivalPinnedRangeStage.Original, offset: Int64, maximum: Int) throws -> Data {
      guard let data = stored.withLock({ $0[original.originalId] }) else { throw ArrivalFailure.unavailable }
      let start = Int(offset), end = min(data.count, start + maximum)
      return data.subdata(in: start..<end)
    }
    var readSizes: [Int] { reads.withLock { $0 } }
    var count: Int { stored.withLock { $0.count } }
  }

  /// Counts what the owner transaction and common route were asked to do.
  final class Calls: Sendable {
    private let values = Mutex<[String]>([])
    func add(_ value: String) { values.withLock { $0.append(value) } }
    var all: [String] { values.withLock { $0 } }
    func count(_ value: String) -> Int { all.filter { $0 == value }.count }
  }

  final class Receipts: Sendable {
    private let values = Mutex<[ArrivalPlacementReceipt]>([])
    func add(_ value: ArrivalPlacementReceipt) { values.withLock { $0.append(value) } }
    var all: [ArrivalPlacementReceipt] { values.withLock { $0 } }
  }

  /// A scratch owner: stages the received ranges into its private temporary file, then its commit
  /// renames into place and calls the adapter's independent readback before "committing" metadata.
  private static func owner(destination: URL, calls: Calls, corrupt: Bool = false,
    beforeCommit: @escaping @Sendable () throws -> Void = {}) -> BackendArrivalBrowserFileCustody.Prepare {
    { read in
      calls.add("prepare")
      var staged = Data()
      while true {
        let part = try await read(Int64(staged.count), CloudArrivalBundle.readBufferBytes)
        if part.isEmpty { break }
        staged.append(part)
      }
      if corrupt, !staged.isEmpty { staged[0] ^= 0xff }
      let temporary = destination.deletingLastPathComponent()
        .appendingPathComponent(".g27-" + UUID().uuidString)
      try staged.write(to: temporary)
      return .init(commit: { readback in
        calls.add("commit")
        try beforeCommit()
        guard Darwin.rename(temporary.path, destination.path) == 0 else { throw ArrivalReceiveFailure.diskIO }
        return try readback()
      }, accept: { _ in calls.add("accept") }, abandon: {
        calls.add("abandon")
        try? FileManager.default.removeItem(at: temporary)
      })
    }
  }

  private static func original(_ entry: ArrivalEntry, id: String = "staged-original") -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: "browser-downloads", originalId: id, rawBytes: entry.rawBytes.value,
      rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
  }

  private static func place(_ entry: ArrivalEntry, data: Data, destination: URL, calls: Calls,
    lifetime: CloudArrivalWriteLifetime = .init(), finished: ArrivalPinnedRangeStage.Original? = nil,
    prepare: BackendArrivalBrowserFileCustody.Prepare? = nil,
    register: @escaping @Sendable () async throws -> Void = {}) async throws -> ArrivalPlacementReceipt {
    let expected = original(entry)
    return try await BackendArrivalBrowserFileCustody.place(entry: entry, original: expected,
      destination: destination, lifetime: lifetime,
      finish: { calls.add("finish"); return finished ?? expected },
      read: { offset, maximum in
        let start = Int(offset), end = min(data.count, start + maximum)
        return data.subdata(in: start..<end)
      },
      prepare: prepare ?? owner(destination: destination, calls: calls),
      commit: { work in
        // Stands in for the G02 reservation's final synchronous commit: lifetime first.
        try lifetime.check()
        calls.add("reservation")
        return try work()
      },
      register: { calls.add("register"); try await register() })
  }

  // MARK: pinned source exports (C40)

  @Test func pinnedExportReadsImmutableRetainedBytesNotTheLiveFile() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(5000)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let entry = try Self.entry(content: data)
    let ranges = ScratchRanges()
    let pinned = try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source,
      lifetime: .init()) { read in try await ranges.pin(entry, read: read) }
    #expect(pinned.rawSha256 == entry.rawSha256)
    // The live file is replaced after pinning; the retained original still answers the old bytes.
    try Self.bytes(5000, seed: 99).write(to: source, options: .atomic)
    #expect(try ranges.read(pinned, offset: 0, maximum: 5000) == data)
  }

  @Test func retainRefusesReplacedContentOfTheSameLength() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(900)
    let source = root.appendingPathComponent("report.bin")
    try Self.bytes(900, seed: 3).write(to: source)
    let entry = try Self.entry(content: data)
    let ranges = ScratchRanges()
    await #expect(throws: BackendArrivalBrowserFileCustody.Failure.originalMismatch) {
      _ = try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source,
        lifetime: .init()) { read in try await ranges.pin(entry, read: read) }
    }
  }

  @Test func retainRefusesAFileReplacedWhilePinning() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(3 * CloudArrivalBundle.readBufferBytes)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let entry = try Self.entry(content: data)
    // Same bytes under a new inode: identity, not only content, is pinned.
    await #expect(throws: NativeRPCError.self) {
      _ = try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source,
        lifetime: .init()) { read in
          _ = try await read(0, CloudArrivalBundle.readBufferBytes)
          try data.write(to: source, options: .atomic)
          _ = try await read(Int64(CloudArrivalBundle.readBufferBytes), CloudArrivalBundle.readBufferBytes)
          return Self.original(entry)
        }
    }
  }

  @Test func retainRefusesWrongLengthAndNonFileRecords() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("report.bin")
    try Self.bytes(10).write(to: source)
    let ranges = ScratchRanges()
    let longer = try Self.entry(content: Self.bytes(11))
    await #expect(throws: BackendArrivalBrowserFileCustody.Failure.staleSource) {
      _ = try await BackendArrivalBrowserFileCustody.retain(entry: longer, source: source,
        lifetime: .init()) { read in try await ranges.pin(longer, read: read) }
    }
    let mark = try Self.bookmark()
    await #expect(throws: BackendArrivalBrowserFileCustody.Failure.unsupportedEntry) {
      _ = try await BackendArrivalBrowserFileCustody.retain(entry: mark, source: source,
        lifetime: .init()) { read in try await ranges.pin(mark, read: read) }
    }
    #expect(ranges.count == 0)
  }

  @Test(arguments: [BackendArrivalBrowser.RecordType.download, .screenshot])
  func largeFilesStreamInBoundedRangesWithoutATotalCap(_ type: BackendArrivalBrowser.RecordType) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(4 * CloudArrivalBundle.readBufferBytes + 17)
    let source = root.appendingPathComponent("capture.png")
    try data.write(to: source)
    let entry = try Self.entry(type, content: data, name: "capture.png")
    let ranges = ScratchRanges()
    let pinned = try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source,
      lifetime: .init()) { read in try await ranges.pin(entry, read: read) }
    #expect(pinned.rawBytes == Int64(data.count))
    #expect(ranges.readSizes.count == 5)
    #expect(ranges.readSizes.allSatisfy { $0 <= CloudArrivalBundle.readBufferBytes })
    #expect(try ranges.read(pinned, offset: 0, maximum: data.count) == data)
  }

  @Test func rangeArithmeticRefusesBadRangesAndNeverCapsTheWholeLength() throws {
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.invalidRange) { try BackendArrivalBrowserFileCustody.range(offset: -1, maximum: 1, length: 10) }
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.invalidRange) { try BackendArrivalBrowserFileCustody.range(offset: 11, maximum: 1, length: 10) }
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.invalidRange) { try BackendArrivalBrowserFileCustody.range(offset: 0, maximum: 0, length: 10) }
    #expect(try BackendArrivalBrowserFileCustody.range(offset: 10, maximum: 5, length: 10) == 0)
    let huge: Int64 = 40 * 1024 * 1024 * 1024
    #expect(try BackendArrivalBrowserFileCustody.range(offset: huge - 3, maximum: .max, length: huge) == 3)
    #expect(try BackendArrivalBrowserFileCustody.range(offset: 0, maximum: .max, length: huge) == CloudArrivalBundle.readBufferBytes)
  }

  @Test func destinationsMustBePlainLocalFilesSoNoNetworkActionIsPossible() throws {
    for bad in [URL(string: "https://g27.example.test/report.bin")!, URL(fileURLWithPath: "/"),
      URL(string: "file:///tmp/a/../b")!, URL(string: "file://elsewhere.example.test/tmp/report.bin")!] {
      #expect(throws: ArrivalReceiveFailure.unsafePath) { try BackendArrivalBrowserFileCustody.fileURL(bad) }
    }
  }

  // MARK: inert placement (C40/C41)

  @Test func placementCommitsUnderReservationReadsBackIndependentlyThenAccepts() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(2 * CloudArrivalBundle.readBufferBytes + 5)
    let entry = try Self.entry(content: data)
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    let receipt = try await Self.place(entry, data: data, destination: destination, calls: calls)
    #expect(receipt.recordId == entry.recordId)
    #expect(receipt.versionId == entry.versionId)
    #expect(receipt.rawSha256 == CloudSyncBytes.hash(try Data(contentsOf: destination)))
    #expect(calls.all == ["finish", "prepare", "reservation", "commit", "register", "reservation", "accept"])
    // Inert: placed bytes are plain data, never made executable or opened.
    let mode = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? Int ?? 0
    #expect(mode & 0o111 == 0)
  }

  @Test func ownerWritingWrongBytesFailsReadbackWithoutAcceptOrRegistration() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(4096)
    let entry = try Self.entry(content: data)
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    await #expect(throws: ArrivalFailure.checksumMismatch) {
      _ = try await Self.place(entry, data: data, destination: destination, calls: calls,
        prepare: Self.owner(destination: destination, calls: calls, corrupt: true))
    }
    #expect(calls.count("accept") == 0)
    #expect(calls.count("register") == 0)
    // The commit had started: replay material belongs to the real owner, never discarded here.
    #expect(calls.count("abandon") == 0)
  }

  @Test func wrongFinishedOriginalRefusesBeforeTheOwnerIsTouched() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(64)
    let entry = try Self.entry(content: data)
    let calls = Calls()
    await #expect(throws: BackendArrivalBrowserFileCustody.Failure.originalMismatch) {
      _ = try await Self.place(entry, data: data, destination: root.appendingPathComponent("report.bin"),
        calls: calls, finished: Self.original(entry, id: "another-original"))
    }
    #expect(calls.count("prepare") == 0)
  }

  @Test func wrongOriginalForTheEntryIsRefused() throws {
    let entry = try Self.entry(content: Self.bytes(64))
    let other = try Self.entry(content: Self.bytes(64, seed: 1))
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.originalMismatch) {
      try BackendArrivalBrowserFileCustody.validate(Self.original(other), entry: entry)
    }
    let otherEpoch = ArrivalPinnedRangeStage.Original(sourceId: "browser-downloads", originalId: "x",
      rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: entry.storageClass, keyEpoch: 9)
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.originalMismatch) {
      try BackendArrivalBrowserFileCustody.validate(otherEpoch, entry: entry)
    }
  }

  @Test func wrongReceiptVersionIsRefused() throws {
    let entry = try Self.entry(content: Self.bytes(64))
    let receipt = ArrivalPlacementReceipt(recordId: entry.recordId, versionId: UUID().uuidString.lowercased(),
      rawSha256: entry.rawSha256)
    #expect(throws: BackendArrivalBrowserFileCustody.Failure.invalidReceipt) {
      try BackendArrivalBrowserFileCustody.receiptMatches(receipt, entry: entry)
    }
  }

  @Test func accountEndingBeforeFinalCommitAbandonsOnlyPrivateOwnerWork() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(128)
    let entry = try Self.entry(content: data)
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    let lifetime = CloudArrivalWriteLifetime()
    let inner = Self.owner(destination: destination, calls: calls)
    await #expect(throws: (any Error).self) {
      _ = try await Self.place(entry, data: data, destination: destination, calls: calls, lifetime: lifetime,
        prepare: { read in
          let prepared = try await inner(read)
          lifetime.invalidate() // sign-out lands between staging and the final commit
          return prepared
        })
    }
    #expect(calls.count("commit") == 0)
    #expect(calls.count("abandon") == 1)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test func attachmentStoppingAfterCommitKeepsThePendingReceiptForTheOwner() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(128)
    let entry = try Self.entry(content: data)
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    let lifetime = CloudArrivalWriteLifetime()
    await #expect(throws: (any Error).self) {
      _ = try await Self.place(entry, data: data, destination: destination, calls: calls, lifetime: lifetime,
        register: { lifetime.invalidate() })
    }
    #expect(calls.count("commit") == 1)
    #expect(calls.count("accept") == 0)
    #expect(calls.count("abandon") == 0)
  }

  @Test func registrationFailureNeverAcceptsOrDiscards() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(256)
    let entry = try Self.entry(content: data)
    let calls = Calls()
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await Self.place(entry, data: data, destination: root.appendingPathComponent("report.bin"),
        calls: calls, register: { throw ArrivalFailure.unavailable })
    }
    #expect(calls.count("accept") == 0)
    #expect(calls.count("abandon") == 0)
  }

  @Test func ownerCommitThatSkipsReadbackIsRefused() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(32)
    let entry = try Self.entry(content: data)
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    await #expect(throws: BackendArrivalBrowserFileCustody.Failure.missingReadback) {
      _ = try await Self.place(entry, data: data, destination: destination, calls: calls, prepare: { _ in
        try data.write(to: destination)
        return .init(commit: { _ in
          .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
        }, accept: { _ in calls.add("accept") }, abandon: { calls.add("abandon") })
      })
    }
    #expect(calls.count("accept") == 0)
  }

  @Test func versionRestoreKeepsOriginalRevisionAndParents() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let older = UUID().uuidString.lowercased()
    let data = Self.bytes(300)
    let entry = try Self.entry(content: data, parents: [older])
    let accepted = Receipts()
    let destination = root.appendingPathComponent("report.bin")
    let calls = Calls()
    let inner = Self.owner(destination: destination, calls: calls)
    let receipt = try await Self.place(entry, data: data, destination: destination, calls: calls, prepare: { read in
      let prepared = try await inner(read)
      return .init(commit: prepared.commit, accept: { receipt in
        accepted.add(receipt)
        try prepared.accept(receipt)
      }, abandon: prepared.abandon)
    })
    // Exactly this original's receipt is settled; nothing is minted from a clock or path.
    #expect(accepted.all == [receipt])
    #expect(receipt.versionId == entry.versionId)
    #expect(try BackendArrivalBrowser.record(entry).identity == "original-report.bin")
    #expect(entry.parents == [older])
  }

  // MARK: native source exports

  @MainActor private static func exports(_ ranges: ScratchRanges, retains: Calls,
    current: @escaping @Sendable () async throws -> Void = {}) -> NativeArrivalBrowserSourceExports {
    .init(port: .init(retain: { entry, source, lifetime in
      retains.add("retain")
      return try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source, lifetime: lifetime) {
        try await ranges.pin(entry, read: $0)
      }
    }, read: { original, offset, maximum in try ranges.read(original, offset: offset, maximum: maximum) }),
      lifetime: .init(), current: current)
  }

  @MainActor @Test func nativeExportRefusesUnpinnedReadsInsteadOfReadingTheLivePath() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(700)
    try data.write(to: root.appendingPathComponent("report.bin"))
    let entry = try Self.entry(content: data)
    let exports = Self.exports(ScratchRanges(), retains: Calls())
    await #expect(throws: NativeArrivalBrowserSourceExports.Failure.notPinned) {
      _ = try await exports.read(entry, offset: .zero, maximum: 100)
    }
  }

  @MainActor @Test func nativeExportPinsOnceAndServesRetainedBytesAfterTheFileChanges() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(CloudArrivalBundle.readBufferBytes + 9)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let entry = try Self.entry(content: data)
    let retains = Calls()
    let exports = Self.exports(ScratchRanges(), retains: retains)
    let first = try await exports.export(entry, source: source)
    let second = try await exports.export(entry, source: source)
    #expect(first == second)
    #expect(retains.count("retain") == 1)
    try FileManager.default.removeItem(at: source)
    let head = try await exports.read(entry, offset: .zero, maximum: .max)
    #expect(head == data.prefix(CloudArrivalBundle.readBufferBytes))
    let tail = try await exports.read(entry, offset: try ArrivalCounter(Int64(CloudArrivalBundle.readBufferBytes)), maximum: 100)
    #expect(tail == data.suffix(9))
    #expect(try await exports.read(entry, offset: try ArrivalCounter(Int64(data.count)), maximum: 1).isEmpty)
  }

  @MainActor @Test func nativeExportRefusesAnotherRevisionUnderTheSameIdentity() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(50)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let version = UUID().uuidString.lowercased()
    let entry = try Self.entry(content: data, version: version)
    let exports = Self.exports(ScratchRanges(), retains: Calls())
    _ = try await exports.export(entry, source: source)
    let forged = try Self.entry(content: Self.bytes(50, seed: 2), version: version)
    await #expect(throws: NativeArrivalBrowserSourceExports.Failure.originalMismatch) {
      _ = try await exports.export(forged, source: source)
    }
    await #expect(throws: NativeArrivalBrowserSourceExports.Failure.notPinned) {
      _ = try await exports.read(forged, offset: .zero, maximum: 10)
    }
  }

  @MainActor @Test func nativeExportRefusesWhenTheAccountIsNoLongerCurrent() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(50)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let entry = try Self.entry(content: data)
    let retains = Calls()
    let exports = Self.exports(ScratchRanges(), retains: retains, current: { throw CancellationError() })
    await #expect(throws: CancellationError.self) { _ = try await exports.export(entry, source: source) }
    #expect(retains.count("retain") == 0)
  }

  @MainActor @Test func nativeExportStopDrainsOnlyItsOwnLookups() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let data = Self.bytes(50)
    let source = root.appendingPathComponent("report.bin")
    try data.write(to: source)
    let entry = try Self.entry(content: data)
    let ranges = ScratchRanges()
    let exports = Self.exports(ranges, retains: Calls())
    let pinned = try await exports.export(entry, source: source)
    exports.stop()
    #expect(exports.pinnedCount == 0)
    await #expect(throws: NativeArrivalBrowserSourceExports.Failure.stopped) {
      _ = try await exports.read(entry, offset: .zero, maximum: 10)
    }
    // Retained custody outlives the attachment: G05 releases it, never this stop.
    #expect(try ranges.read(pinned, offset: 0, maximum: 50) == data)
  }

  @MainActor @Test func nativeExportOnlyAcceptsBrowserFileRecords() async throws {
    let exports = Self.exports(ScratchRanges(), retains: Calls())
    let mark = try Self.bookmark()
    await #expect(throws: NativeArrivalBrowserSourceExports.Failure.unsupportedEntry) {
      _ = try await exports.export(mark, source: URL(fileURLWithPath: "/nonexistent/g27"))
    }
  }
}
