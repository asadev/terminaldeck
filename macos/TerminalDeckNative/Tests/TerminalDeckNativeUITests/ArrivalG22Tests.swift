import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckNative
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written fixtures only. Every file is below a fresh scratch root. No WebKit, account,
/// Keychain, network, provider, installed app or native-profile store is opened by this suite.
@Suite(.serialized)
final class ArrivalG22Tests: Sendable {
  typealias Site = NativeArrivalB7SiteValues
  private static let origin = "https://site.g22.example.test"
  private static let revision = "d9504cb2-8da8-419c-a4c4-5f258b2a44b9"

  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-g22-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private static func handle(_ bytes: Data, id: UUID = UUID()) -> Site.Handle {
    .init(id: id, bytes: Int64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
  }
  private static func stream(_ frames: [Site.Frame], profile: String = "default", revision: String = revision) -> Site.Stream {
    let cursor = ArrivalG22FrameCursor(frames)
    return .init(profileID: profile, revision: revision, frames: AsyncThrowingStream(unfolding: { await cursor.next() }))
  }
  private static func encoded(_ frames: [Site.Frame]) async throws -> Data {
    let sink = ArrivalG22Bytes()
    try await Site.encode(stream(frames), emit: { try await sink.append($0) })
    return await sink.bytes
  }
  private static func decoded(_ data: Data, maximum: Int = 17, profile: String = "default", revision: String = revision) async throws -> [Site.Frame] {
    let reader = ArrivalG22Bytes(data, maximum: maximum)
    var frames: [Site.Frame] = []
    for try await frame in Site.decode(profileID: profile, revision: revision, read: { try await reader.read($0, $1) }) {
      frames.append(frame)
    }
    return frames
  }
  private static func prefix(next: Double? = nil, path: Site.KeyPath = .none) -> [Site.Frame] {
    [.origin(origin), .database(origin: origin, name: "data", version: 7),
      .store(origin: origin, database: "data", name: "rows", keyPath: path, autoIncrement: next != nil, nextGeneratedKey: next)]
  }
  private static func row(_ key: Site.Key = .string("row"), _ value: Site.Value = .init(root: .null, nodes: [])) -> Site.Frame {
    .row(origin: origin, database: "data", store: "rows", value: .init(key: key, value: value))
  }
  private static func closed(_ frames: [Site.Frame]) -> [Site.Frame] { frames + [.endOrigin(origin), .complete] }
  private static func snapshot(value: Site.Value = .init(root: .null, nodes: []),
    revision: String = revision, local: String = "original", profile: String = "default", reverse: Bool = false) -> Site.Snapshot {
    let locals: [Site.Local] = [.init(key: "a", value: local), .init(key: "b", value: "second")]
    let rows: [Site.Row] = [.init(key: .number(1), value: value), .init(key: .string("other"), value: .init(root: .bool(true), nodes: []))]
    return .init(profileID: profile, revision: revision, origins: [.init(origin: origin,
      localStorage: reverse ? Array(locals.reversed()) : locals,
      databases: [.init(name: "data", version: 7, stores: [.init(name: "rows", keyPath: .none, autoIncrement: true,
        nextGeneratedKey: 101, indexes: [.init(name: "lookup", keyPath: .string("id"), unique: true, multiEntry: false)],
        rows: reverse ? Array(rows.reversed()) : rows)])])], complete: true, unsupported: [])
  }

  @Test(arguments: 0..<7)
  func typedAndCompoundKeysSurviveTheWire(_ kind: Int) async throws {
    let bytes = Data([0, 255, 128, 5]), handle = Self.handle(bytes)
    let keys: [Site.Key] = [.number(-Double.infinity), .number(42.5), .date(1_700_000_000_000), .string("ordinary"),
      .binary(handle), .array([.number(1), .date(12), .binary(handle), .array([.string("nested")])]), .stringUTF16([0xd800, 0, 0xdfff])]
    let content: [Site.Frame] = (kind == 4 || kind == 5) ? [.content(handle: handle, offset: 0, bytes: bytes), .endContent(handle)] : []
    let frames = Self.closed(Self.prefix() + [Self.row(keys[kind])] + content)
    #expect(try await Self.decoded(Self.encoded(frames)) == frames)
  }

  @Test func schemaIndexesAndDeletedHighGeneratorStateSurvive() async throws {
    let frames = Self.closed(Self.prefix(next: 101, path: .string("meta.id")) + [
      .index(origin: Self.origin, database: "data", store: "rows", value: .init(name: "tags", keyPath: .string("tags"), unique: false, multiEntry: true)),
      .index(origin: Self.origin, database: "data", store: "rows", value: .init(name: "pair", keyPath: .compound(["a", "b"]), unique: true, multiEntry: false)),
      Self.row(.number(1))])
    let result = try await Self.decoded(Self.encoded(frames))
    #expect(result == frames)
    // A greatest retained row key of 1 must never replace the observed hidden generator 101.
    guard case .store(_, _, _, .string("meta.id"), true, let next) = result[2] else { Issue.record("lost generator schema"); return }
    #expect(next == 101)
  }

  @Test func cyclesAliasesHolesAndBlobHandlesSurvive() async throws {
    let bytes = Data([0, 255, 13, 10, 128, 42]), handle = Self.handle(bytes)
    let value = Site.Value(root: .reference(0), nodes: [
      .object([.init(name: "self", value: .reference(0)), .init(name: "shared", value: .reference(1)),
        .init(name: "again", value: .reference(1)), .init(name: "map", value: .reference(2)),
        .init(name: "blob", value: .reference(3)), .init(name: "view", value: .reference(5))]),
      .array(length: 5, elements: [.init(index: 2, value: .undefined), .init(index: 4, value: .number("-0"))]),
      .map([.init(key: .reference(1), value: .reference(0))]), .blob(handle, mime: "application/octet-stream"),
      .buffer(handle), .view(kind: "Uint8Array", buffer: 4, offset: 1, length: 3)])
    let frames = Self.closed(Self.prefix() + [Self.row(.binary(handle), value),
      .content(handle: handle, offset: 0, bytes: bytes), .endContent(handle)])
    #expect(try await Self.decoded(Self.encoded(frames), maximum: 1) == frames)
  }

  @Test func utf16NamesPathsPropertiesAndFileNamesNeverBecomeReplacementCharacters() async throws {
    let database: [UInt16] = [0xd800], store: [UInt16] = [0xdfff, 0], index: [UInt16] = [0, 0xd800]
    let empty = Self.handle(Data())
    let value = Site.Value(root: .reference(0), nodes: [.objectUTF16([.init(name: [0xdfff], value: .stringUTF16([0xd800]))]),
      .fileUTF16(empty, mime: "", name: [0xd800], modifiedAt: -1)])
    let frames: [Site.Frame] = [.origin(Self.origin),
      .utf16(.localStorage(origin: Self.origin, key: [0xd800], value: [0, 0xdfff])),
      .utf16(.database(origin: Self.origin, name: database, version: 3)),
      .utf16(.store(origin: Self.origin, database: database, name: store, keyPath: .stringUTF16([0xd800]), autoIncrement: false, nextGeneratedKey: nil)),
      .utf16(.index(origin: Self.origin, database: database, store: store, name: index,
        keyPath: .compoundUTF16([[0xd800], [0xdfff]]), unique: false, multiEntry: false)),
      .utf16(.row(origin: Self.origin, database: database, store: store, value: .init(key: .stringUTF16([0xd800]), value: value))),
      .endContent(empty), .endOrigin(Self.origin), .complete]
    #expect(try await Self.decoded(Self.encoded(frames)) == frames)
  }

  @Test func imageDataAndSharedBufferViewsRetainPixelsAndMetadata() async throws {
    let pixels = Data([0, 255, 13, 10, 128, 42, 1, 255]), handle = Self.handle(pixels)
    let value = Site.Value(root: .reference(2), nodes: [.buffer(handle),
      .view(kind: "Uint8ClampedArray", buffer: 0, offset: 0, length: 8),
      .imageData(width: 2, height: 1, colorSpace: "srgb", pixelFormat: "rgba-unorm8", data: 1)])
    let frames = Self.closed(Self.prefix() + [Self.row(.string("image"), value),
      .content(handle: handle, offset: 0, bytes: pixels), .endContent(handle)])
    #expect(try await Self.decoded(Self.encoded(frames)) == frames)
  }

  @Test func allPrimitiveCloneKindsAndArrayPropertiesTravel() async throws {
    let value = Site.Value(root: .reference(0), nodes: [.arrayProperties(length: 9, elements: [
      .init(index: 0, value: .undefined), .init(index: 1, value: .null), .init(index: 2, value: .bool(false)),
      .init(index: 3, value: .number("NaN")), .init(index: 4, value: .number("Infinity")),
      .init(index: 5, value: .number("-Infinity")), .init(index: 6, value: .bigint("123456789012345678901234567890")),
      .init(index: 7, value: .reference(1))], properties: [.init(name: Array("extra".utf16), value: .reference(2))]),
      .set([.reference(0)]), .regexp(source: "hello", flags: "giu"), .date("NaN")])
    let frames = Self.closed(Self.prefix() + [Self.row(.string("primitives"), value)])
    #expect(try await Self.decoded(Self.encoded(frames)) == frames)
  }

  @Test func codeUnitIdentitiesDoNotUseSwiftsUnicodeEquivalence() async throws {
    let composed = "\u{e9}", decomposed = "e\u{301}"
    #expect(composed == decomposed)
    #expect(try Site.keyIdentity(.string(composed)) != Site.keyIdentity(.string(decomposed)))
    let frames = Self.closed([.origin(Self.origin), .localStorage(origin: Self.origin, key: composed, value: "one"),
      .localStorage(origin: Self.origin, key: decomposed, value: "two")])
    let restored = try await Self.decoded(Self.encoded(frames))
    #expect(restored == frames)
    guard case .localStorage(_, let first, _) = restored[1], case .localStorage(_, let second, _) = restored[2] else {
      Issue.record("localStorage names lost"); return
    }
    #expect(Array(first.utf16) == Array(composed.utf16))
    #expect(Array(second.utf16) == Array(decomposed.utf16))
  }

  @Test func deeplyCompoundKeysDoNotInheritTheRpcJsonDepthCap() async throws {
    var key = Site.Key.string("leaf")
    for _ in 0..<100 { key = .array([key]) }
    let frames = Self.closed(Self.prefix() + [Self.row(key)])
    #expect(try await Self.decoded(Self.encoded(frames)) == frames)
  }

  @Test func largeValuesAreChunkedAndNeverDroppedForAnEnvelopeLimit() async throws {
    let value = String(repeating: "🦉\u{0}", count: 180_000)
    let frames = Self.closed([.origin(Self.origin), .localStorage(origin: Self.origin, key: "large", value: value)])
    let sink = ArrivalG22Bytes()
    try await Site.encode(Self.stream(frames), emit: { try await sink.append($0) })
    #expect(await sink.largest <= CloudArrivalBundle.readBufferBytes)
    #expect(await sink.chunks > 1)
    #expect(try await Self.decoded(sink.bytes, maximum: 8191) == frames)
  }

  @Test func slicedDataFromBothPortsPreservesNonzeroCollectionIndices() async throws {
    let backing = Data([9, 8, 0, 255, 128, 7])
    let bytes = backing[2..<5], handle = Self.handle(bytes)
    let frames = Self.closed(Self.prefix() + [Self.row(.binary(handle)),
      .content(handle: handle, offset: 0, bytes: bytes), .endContent(handle)])
    let packet = try await Self.encoded(frames)
    var result: [Site.Frame] = []
    for try await frame in Site.decode(profileID: "default", revision: Self.revision, read: { offset, maximum in
      let start = Int(offset)
      return packet[start..<(start + min(maximum, 3, packet.count - start))]
    }) { result.append(frame) }
    #expect(result == frames)
  }

  @Test(arguments: 0..<13)
  func decoderRejectsMalformedOrderAndDuplicateIdentities(_ defect: Int) async throws {
    let header = Self.packetHeader()
    let origin = Self.wireOrigin(), end = Data([6]) + Self.wireText(Self.origin)
    let database = Self.wireDatabase(), store = Self.wireStore()
    let row = Self.wireRow(numberBits: 0), index = Self.wireIndex()
    let local = Data([1]) + Self.wireText(Self.origin) + Self.wireText("key") + Self.wireText("value")
    let invalid: [Data] = [
      local, origin + origin, origin + end + origin, origin + local + local,
      database, origin + database + database, origin + database + Self.wireStore(database: "wrong"),
      origin + database + store + store, origin + database + index,
      origin + database + store + index + index, origin + database + store + row + index,
      origin + database + store + row + Self.wireRow(numberBits: (-Double.zero).bitPattern),
      origin + database + store + row + local]
    await #expect(throws: (any Error).self) { try await Self.decoded(header + invalid[defect] + end + Data([7])) }
  }

  @Test(arguments: 0..<8)
  func producerRejectsAnIncompleteOrMisboundInventory(_ defect: Int) async throws {
    let origin = Self.origin
    let invalid: [[Site.Frame]] = [[], [.origin(origin)], [.origin(origin), .complete], [.complete, .complete],
      [.origin("site-name-only"), .endOrigin("site-name-only"), .complete],
      [.origin(origin), .endOrigin("https://other.example.test"), .complete],
      [.origin(origin), .notCarried(origin: origin, reason: .blob), .endOrigin(origin), .complete], [.incomplete]]
    await #expect(throws: (any Error).self) { try await Self.encoded(invalid[defect]) }
  }

  @Test(arguments: 0..<10)
  func aTruncatedPacketNeverYieldsComplete(_ cut: Int) async throws {
    let packet = try await Self.encoded(Self.closed(Self.prefix() + [Self.row()]))
    let cuts = [0, 1, 4, 5, 12, 28, Self.packetHeader().count - 1, Self.packetHeader().count,
      packet.count - 9, packet.count - 1]
    await #expect(throws: (any Error).self) { try await Self.decoded(Data(packet.prefix(cuts[cut]))) }
  }

  @Test(arguments: [Data([0]), Data([7]), Data([255])])
  func trailingBytesWithholdTheCompleteMarker(_ trailing: Data) async throws {
    let packet = try await Self.encoded([.complete]) + trailing
    let reader = ArrivalG22Bytes(packet)
    var yieldedComplete = false
    do {
      for try await frame in Site.decode(profileID: "default", revision: Self.revision, read: { try await reader.read($0, $1) }) {
        if case .complete = frame { yieldedComplete = true }
      }
      Issue.record("trailing data accepted")
    } catch { #expect(!yieldedComplete) }
  }

  @Test(arguments: 0..<4)
  func unknownTagsInvalidBooleansAndOversizedIntegersFailClosed(_ defect: Int) async throws {
    let origin: Data = Self.wireOrigin()
    let database: Data = origin + Self.wireDatabase()
    let invalidBoolean: Data = database + Self.wireStore(autoByte: 2)
    let storePrefix: Data = database + Data([3]) + Self.wireText(Self.origin)
    let oversizedInteger: Data = storePrefix + Self.wireText("data") + Data(repeating: 255, count: 8)
    let omissionPrefix: Data = origin + Data([8]) + Self.wireText(Self.origin)
    let invalidOmission: Data = omissionPrefix + Self.wireText("unrecognized-omission")
    let bodies: [Data] = [Data([255]), invalidBoolean, oversizedInteger, invalidOmission]
    await #expect(throws: (any Error).self) { try await Self.decoded(Self.packetHeader() + bodies[defect]) }
  }

  @Test(arguments: 0..<3)
  func headerBindsProfileOriginalAndFormat(_ defect: Int) async throws {
    var packet = try await Self.encoded([.complete])
    if defect == 2 { packet[4] = 99 }
    let boundPacket = packet
    await #expect(throws: (any Error).self) {
      try await Self.decoded(boundPacket, profile: defect == 0 ? "706da134-0228-4dd9-93dd-b9ca2ae54735" : "default",
        revision: defect == 1 ? "different-original" : Self.revision)
    }
  }

  @Test func independentlySpecifiedEmptyPacketProvesTheWireNotJustCodecSelfAgreement() async throws {
    let expected = Self.packetHeader() + Data([7])
    #expect(try await Self.encoded([.complete]) == expected)
    #expect(try await Self.decoded(expected) == [.complete])
  }

  @Test func aProducerErrorAfterItsTerminalMarkerCannotPublishComplete() async throws {
    let count = ArrivalG22Counter()
    let frames = AsyncThrowingStream<Site.Frame, Error>(unfolding: {
      let step = count.advance()
      if step == 0 { return .complete }
      throw Site.CodecFailure.truncated
    })
    let sink = ArrivalG22Bytes()
    await #expect(throws: Site.CodecFailure.truncated) {
      try await Site.encode(.init(profileID: "default", revision: Self.revision, frames: frames), emit: { try await sink.append($0) })
    }
    #expect(await sink.bytes.isEmpty)
  }

  @Test(arguments: Site.NotCarriedReason.allCases)
  func theProbeRulingNamesEachIncompleteSiteWithoutSelectingAnArchive(_ reason: Site.NotCarriedReason) async throws {
    let frames: [Site.Frame] = [.origin(Self.origin), .localStorage(origin: Self.origin, key: "retained", value: "value"),
      .notCarried(origin: Self.origin, reason: reason), .endOrigin(Self.origin), .incomplete]
    let payload = Site.Payload.logical(Self.stream(frames))
    guard case .logical(let stream) = payload else { Issue.record("unsupported archive selected"); return }
    let sink = ArrivalG22Bytes()
    try await Site.encode(stream, emit: { try await sink.append($0) })
    let decoded = try await Self.decoded(sink.bytes)
    var inventory = Site.FrameValidator()
    for frame in decoded { try inventory.accept(frame) }
    try inventory.finish()
    #expect(inventory.sites == [.init(origin: Self.origin, notCarried: [reason])])
    #expect(inventory.sites.filter(\.fullyRepresented).isEmpty)
    #expect(!reason.explanation.isEmpty)
  }

  @Test func aFailedSiteDoesNotHideTheOtherSitesActualArrival() async throws {
    let other = "https://other.g22.example.test"
    let frames: [Site.Frame] = [.origin(Self.origin), .notCarried(origin: Self.origin, reason: .file), .endOrigin(Self.origin),
      .origin(other), .localStorage(origin: other, key: "k", value: "v"), .endOrigin(other), .incomplete]
    var validator = Site.FrameValidator()
    for frame in try await Self.decoded(Self.encoded(frames)) { try validator.accept(frame) }
    #expect(validator.sites.count == 2)
    #expect(validator.sites.filter(\.fullyRepresented).map(\.origin) == [other])
  }

  @Test func aNativeDomainFailureIsNamedWithoutInventingAnOrigin() async throws {
    let frames: [Site.Frame] = [.unavailableSite(name: "unresolved.g22.example.test", reason: .originInventory), .incomplete]
    var validator = Site.FrameValidator()
    for frame in try await Self.decoded(Self.encoded(frames)) { try validator.accept(frame) }
    #expect(validator.sites.isEmpty)
    #expect(validator.unavailableSites == [.init(name: "unresolved.g22.example.test", reason: .originInventory)])
    await #expect(throws: Site.CodecFailure.incompleteInventory) {
      try await Self.encoded([.unavailableSite(name: "unresolved.g22.example.test", reason: .originInventory), .complete])
    }
  }

  @Test func decoderIsLazyAndCancellationDrainsItsOwnRangeRead() async throws {
    let gate = ArrivalG22Gate(), calls = ArrivalG22Counter()
    let packet = Self.packetHeader() + Self.wireOrigin() + Data([6]) + Self.wireText(Self.origin) + Data([7])
    let stream = Site.decode(profileID: "default", revision: Self.revision, read: { offset, maximum in
      calls.increment()
      await gate.pause()
      return packet.subdata(in: Int(offset)..<min(packet.count, Int(offset) + maximum))
    })
    #expect(calls.value == 0)
    let task = Task { var iterator = stream.makeAsyncIterator(); return try await iterator.next() }
    await gate.entered()
    task.cancel()
    await gate.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(calls.value == 1)
  }

  @Test func readPortErrorsAndOversizedResponsesCannotBecomeZeroInventory() async throws {
    let broken = Site.decode(profileID: "default", revision: Self.revision, read: { _, _ in throw Site.CodecFailure.invalidRange })
    await #expect(throws: Site.CodecFailure.invalidRange) { for try await _ in broken { Issue.record("unexpected frame") } }
    let oversized = Site.decode(profileID: "default", revision: Self.revision, read: { _, maximum in Data(repeating: 0, count: maximum + 1) })
    await #expect(throws: Site.CodecFailure.invalidRange) { for try await _ in oversized { Issue.record("unexpected frame") } }
  }

  @Test func independentStateComparisonAcceptsReorderedInventoriesAndRenumberedCycles() throws {
    let first = Site.Value(root: .reference(0), nodes: [.object([.init(name: "self", value: .reference(0)),
      .init(name: "child", value: .reference(1))]), .array(length: 2, elements: [.init(index: 1, value: .reference(0))])])
    let second = Site.Value(root: .reference(1), nodes: [.array(length: 2, elements: [.init(index: 1, value: .reference(1))]),
      .object([.init(name: "self", value: .reference(1)), .init(name: "child", value: .reference(0))])])
    #expect(try Self.snapshot(value: first).sameLogicalContents(as: Self.snapshot(value: second, revision: "independently-observed", reverse: true)))
  }

  @Test(arguments: 0..<4)
  func comparisonDetectsLostAliasesHolesTypesAndGenerators(_ defect: Int) throws {
    let first = Site.Value(root: .reference(0), nodes: [.object([.init(name: "a", value: .reference(1)), .init(name: "b", value: .reference(1))]),
      .array(length: 2, elements: [.init(index: 1, value: .undefined)])])
    let changed: Site.Value
    switch defect {
    case 0: changed = .init(root: .reference(0), nodes: [.object([.init(name: "a", value: .reference(1)), .init(name: "b", value: .reference(2))]),
      .array(length: 2, elements: [.init(index: 1, value: .undefined)]), .array(length: 2, elements: [.init(index: 1, value: .undefined)])])
    case 1: changed = .init(root: .reference(0), nodes: [.object([.init(name: "a", value: .reference(1)), .init(name: "b", value: .reference(1))]),
      .array(length: 2, elements: [.init(index: 0, value: .undefined), .init(index: 1, value: .undefined)])])
    case 2: changed = .init(root: .reference(0), nodes: [.object([.init(name: "a", value: .reference(1)), .init(name: "b", value: .reference(1))]),
      .array(length: 2, elements: [.init(index: 1, value: .null)])])
    default: changed = first
    }
    let expected = Self.snapshot(value: first)
    var actual = Self.snapshot(value: changed)
    if defect == 3 {
      let original = try #require(actual.origins.first?.databases.first?.stores.first)
      actual = .init(profileID: "default", revision: Self.revision,
        origins: [.init(origin: Self.origin, localStorage: actual.origins[0].localStorage,
          databases: [.init(name: "data", version: 7, stores: [.init(name: original.name, keyPath: original.keyPath,
            autoIncrement: true, nextGeneratedKey: 2, indexes: original.indexes, rows: original.rows)])])], complete: true, unsupported: [])
    }
    #expect(try !expected.sameLogicalContents(as: actual))
  }

  @Test(arguments: 0..<4)
  func invalidTypedViewsAndImageDataCannotSlipThroughAHandle(_ defect: Int) throws {
    let handle = Self.handle(Data(repeating: 0, count: 8))
    let invalid: [Site.Node] = [.view(kind: "Float64Array", buffer: 0, offset: 0, length: 2),
      .view(kind: "Uint16Array", buffer: 0, offset: 1, length: 1),
      .view(kind: "Float64Array", buffer: 0, offset: 0, length: Int.max),
      .imageData(width: Int.max, height: 2, colorSpace: "srgb", pixelFormat: "rgba-unorm8", data: 0)]
    #expect(throws: (any Error).self) { try Site.Value(root: .reference(1), nodes: [.buffer(handle), invalid[defect]]).validate() }
  }

  @Test(arguments: 0..<5)
  func generatorMetadataNeverComesFromMaximumRetainedKey(_ defect: Int) throws {
    let next: [Double?] = [nil, 0, 1.5, .infinity, 9_007_199_254_740_994]
    var validator = Site.FrameValidator()
    try validator.accept(.origin(Self.origin))
    try validator.accept(.database(origin: Self.origin, name: "data", version: 1))
    #expect(throws: (any Error).self) {
      try validator.accept(.store(origin: Self.origin, database: "data", name: "rows", keyPath: .none,
        autoIncrement: true, nextGeneratedKey: next[defect]))
    }
  }

  @Test(arguments: 0..<4)
  func equalHashOrLengthClaimsCannotSubstituteForActualReadback(_ defect: Int) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Data([0, 255, 13, 10, 128, 42])
    let source = Self.handle(bytes), target = Self.handle(bytes)
    let expected = Self.snapshot(value: .init(root: .reference(0), nodes: [.blob(source, mime: "application/octet-stream")]))
    let actual = Self.snapshot(value: .init(root: .reference(0), nodes: [.blob(target, mime: "application/octet-stream")]))
    let firstFile = root.appendingPathComponent("source"), secondFile = root.appendingPathComponent("readback")
    try bytes.write(to: firstFile)
    var observed = bytes
    if defect == 0 { observed[2] ^= 1 }
    if defect == 1 { observed.removeLast() }
    if defect == 2 { observed.append(1) }
    try observed.write(to: secondFile)
    let result: Bool
    do {
      result = try await Site.verifyReadback(expected, actual,
        expectedContent: { _, offset, maximum in try Self.readFile(firstFile, offset, maximum) },
        actualContent: { _, offset, maximum in try Self.readFile(secondFile, offset, maximum) })
    } catch { #expect(defect == 1); return }
    #expect(result == (defect == 3))
  }

  @Test(arguments: 0..<6)
  func contentClosureRejectsMissingBytesCorruptionOffsetsAndReusedDescriptors(_ defect: Int) async throws {
    let bytes = Data([1, 2, 3]), handle = Self.handle(bytes)
    let header = Self.prefix() + [Self.row(.binary(handle))]
    let mismatched = Self.handle(Data([4, 5, 6]), id: handle.id)
    let content: [[Site.Frame]] = [[], [.endContent(handle)],
      [.content(handle: handle, offset: 1, bytes: bytes), .endContent(handle)],
      [.content(handle: handle, offset: 0, bytes: Data([1, 2, 4])), .endContent(handle)],
      [.content(handle: handle, offset: 0, bytes: bytes), .endContent(handle), .endContent(handle)],
      [.content(handle: mismatched, offset: 0, bytes: Data([4, 5, 6])), .endContent(mismatched)]]
    await #expect(throws: (any Error).self) { try await Self.encoded(Self.closed(header + content[defect])) }
  }

  @Test func decoderIndependentlyRejectsCorruptedEmbeddedContent() async throws {
    let bytes = Data([0x19, 0x82, 0xed, 0x44, 0x77]), handle = Self.handle(bytes)
    let frames = Self.closed(Self.prefix() + [Self.row(.binary(handle)),
      .content(handle: handle, offset: 0, bytes: bytes), .endContent(handle)])
    var packet = try await Self.encoded(frames)
    let location = try #require(packet.range(of: bytes))
    packet[location.lowerBound] ^= 1
    let damaged = packet
    await #expect(throws: Site.CodecFailure.invalidValue) { try await Self.decoded(damaged) }
  }

  @Test func evenMatchingForgedDigestDescriptorsRequireRecomputedHashes() async throws {
    let bytes = Data([1, 2, 3]), forged = Site.Handle(id: UUID(), bytes: 3, sha256: String(repeating: "0", count: 64))
    let state = Self.snapshot(value: .init(root: .reference(0), nodes: [.buffer(forged)]))
    let read: Site.ContentReader = { _, offset, maximum in
      let start = Int(offset)
      return bytes.subdata(in: start..<min(bytes.count, start + maximum))
    }
    #expect(try await !Site.verifyReadback(state, state, expectedContent: read, actualContent: read))
  }

  @Test func zeroByteAndChunkedContentUseActualScratchStages() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceOwner = NativeArrivalB7SiteContent(root: root.appendingPathComponent("source"))
    let targetOwner = NativeArrivalB7SiteContent(root: root.appendingPathComponent("target"))
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let bytes = Data(repeating: 0xd5, count: CloudArrivalBundle.readBufferBytes + 3)
    for content in [Data(), bytes] {
      let source = Self.handle(content), target = Self.handle(content)
      try await Self.stage(content, source, sourceOwner, authority)
      try await Self.stage(content, target, targetOwner, authority)
      let expected = Self.snapshot(value: .init(root: .reference(0), nodes: [.blob(source, mime: "")]))
      let actual = Self.snapshot(value: .init(root: .reference(0), nodes: [.blob(target, mime: "")]))
      #expect(try await Site.verifyReadback(expected, actual,
        expectedContent: { try await sourceOwner.read($0, offset: $1, maximum: $2) },
        actualContent: { try await targetOwner.read($0, offset: $1, maximum: $2) }))
    }
    try await sourceOwner.stop()
    try await targetOwner.stop()
  }

  @Test func stoppingOneContentAttachmentLeavesTheOtherStageUntouched() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let old = NativeArrivalB7SiteContent(root: root.appendingPathComponent("old")), new = NativeArrivalB7SiteContent(root: root.appendingPathComponent("new"))
    let bytes = Data([5, 6, 7]), handle = Self.handle(bytes)
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Self.stage(bytes, handle, old, authority)
    try await Self.stage(bytes, handle, new, authority)
    try await old.stop()
    await #expect(throws: (any Error).self) { try await old.read(handle, offset: 0, maximum: 3) }
    #expect(try await new.read(handle, offset: 0, maximum: 3) == bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("old").path).isEmpty)
    try await new.stop()
  }

  @Test @MainActor func activeOwnerPlacementReadsDiskTwiceAndFinishesExactlyOnce() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await Site.place(target, owner: owner, profiles: profiles, authority: authority)
    #expect(owner.events == ["capture", "stage", "write", "readback", "finish", "capture", "complete"])
    #expect(try await owner.capture(profileID: "default") == target)
    #expect(try owner.pendingIDs().isEmpty)
    try await profiles.close()
  }

  @Test(arguments: [false, true])
  @MainActor func accountAndAttachmentCancellationFenceTheFinalOwnerCommit(_ account: Bool) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    let lifetime = CloudArrivalWriteLifetime(), authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    owner.beforeFinish = { if account { lifetime.invalidate() } else { authority.invalidate() } }
    await #expect(throws: (any Error).self) { try await Site.place(target, owner: owner, profiles: profiles, authority: authority) }
    #expect(try await owner.capture(profileID: "default") == before)
    #expect(owner.events.filter { $0 == "abandon" }.count == 1)
    #expect(!owner.events.contains("complete"))
    #expect(try owner.pendingIDs().isEmpty)
    try await profiles.close()
  }

  @Test(arguments: [false, true])
  @MainActor func cancellationDuringPriorCaptureNeverOpensAStage(_ account: Bool) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before), gate = ArrivalG22Gate()
    owner.beforeCapture = { await gate.pause() }
    let lifetime = CloudArrivalWriteLifetime(), authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let operation = Task { try await Site.place(target, owner: owner, profiles: profiles, authority: authority) }
    await gate.entered()
    if account { lifetime.invalidate() } else { authority.invalidate() }
    await gate.release()
    await #expect(throws: (any Error).self) { try await operation.value }
    #expect(!owner.events.contains("stage"))
    #expect(try owner.pendingIDs().isEmpty)
    #expect(try await owner.capture(profileID: "default") == before)
    try await profiles.close()
  }

  @Test @MainActor func attachmentRevocationWhileReadbackAwaitsRollsBackAndDrains() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before), gate = ArrivalG22Gate()
    owner.beforeReadback = { await gate.pause() }
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let operation = Task { try await Site.place(target, owner: owner, profiles: profiles, authority: authority) }
    await gate.entered()
    authority.invalidate()
    await gate.release()
    await #expect(throws: (any Error).self) { try await operation.value }
    #expect(try await owner.capture(profileID: "default") == before)
    #expect(try owner.pendingIDs().isEmpty)
    try await profiles.close()
  }

  @Test(arguments: [false, true])
  @MainActor func damagedStagedOrCommittedReadbackRestoresOriginal(_ afterFinish: Bool) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    owner.damageStaged = !afterFinish
    owner.damageCommitted = afterFinish
    await #expect(throws: (any Error).self) {
      try await Site.place(target, owner: owner, profiles: profiles,
        authority: .init(lifetime: .init(), current: {}))
    }
    #expect(try await owner.capture(profileID: "default") == before)
    #expect(!owner.events.contains("complete"))
    #expect(try owner.pendingIDs().isEmpty)
    try await profiles.close()
  }

  @Test @MainActor func persistedScratchStageCanRollBackAfterOwnerRecreation() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let before = Self.snapshot(local: "before"), target = Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    let id = try await owner.stage(target, expectedRevision: before.revision)
    let admission = try await profiles.arrivalB7Admit("default")
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    try await owner.write(id, authority: authority, admission: admission)
    try owner.finish(id, authority: authority, admission: admission)
    let reopened = try ArrivalG22ScratchOwner(root: root)
    try await reopened.abandon(id)
    #expect(try await reopened.capture(profileID: "default") == before)
    #expect(try reopened.pendingIDs().isEmpty)
    await profiles.arrivalB7Release(admission)
    try await profiles.close()
  }

  @Test @MainActor func wrongStageExpectedOriginalAndProfileCannotBeCommitted() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let before = Self.snapshot(local: "before"), owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    await #expect(throws: (any Error).self) { try await owner.stage(Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after"), expectedRevision: "wrong-original") }
    await #expect(throws: (any Error).self) { try await owner.readback(UUID()) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    await #expect(throws: BackendArrivalB7Failure.staleRevision) {
      try await Site.place(Self.snapshot(local: "mutated-reused-original"), owner: owner, profiles: profiles,
        authority: .init(lifetime: .init(), current: {}))
    }
    owner.captureProfileOverride = "706da134-0228-4dd9-93dd-b9ca2ae54735"
    await #expect(throws: Site.CodecFailure.invalidBinding) {
      try await Site.place(Self.snapshot(revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after"), owner: owner, profiles: profiles,
        authority: .init(lifetime: .init(), current: {}))
    }
    #expect(!owner.events.contains("stage"))
    try await profiles.close()
  }

  @Test @MainActor func missingContentReaderRefusesBinaryPlacementAndRollsBack() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let before = Self.snapshot(local: "before"), owner = try ArrivalG22ScratchOwner(root: root, initial: before)
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let binary = Self.snapshot(value: .init(root: .reference(0), nodes: [.buffer(Self.handle(Data([1, 2])))]), revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    await #expect(throws: (any Error).self) {
      try await Site.place(binary, owner: owner, profiles: profiles, authority: .init(lifetime: .init(), current: {}))
    }
    #expect(try await owner.capture(profileID: "default") == before)
    #expect(!owner.events.contains("finish"))
    try await profiles.close()
  }

  @Test(arguments: [false, true])
  @MainActor func adapterReadsActualStagedAndCommittedBinaryFiles(_ corrupt: Bool) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let before = Self.snapshot(local: "before"), bytes = Data([0, 255, 128, 13])
    let descriptor = Self.handle(bytes)
    let target = Self.snapshot(value: .init(root: .reference(0), nodes: [.buffer(descriptor)]), revision: "34177ac5-e28a-4c54-8d4b-16bb1e79b280", local: "after")
    let owner = try ArrivalG22ContentScratchOwner(root: root, initial: before)
    try bytes.write(to: owner.originalContent)
    try bytes.write(to: owner.stagedContent)
    try (corrupt ? Data([0, 254, 128, 13]) : bytes).write(to: owner.committedContent)
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let operation = { @MainActor in
      try await Site.place(target, owner: owner, profiles: profiles, authority: .init(lifetime: .init(), current: {}))
    }
    if corrupt { await #expect(throws: (any Error).self) { try await operation() } }
    else { try await operation() }
    #expect(owner.contentReads.contains("staged") && owner.contentReads.contains("committed"))
    #expect(try await owner.capture(profileID: "default") == (corrupt ? before : target))
    #expect(try owner.pendingIDs().isEmpty)
    try await profiles.close()
  }

  @Test(arguments: 0..<8)
  @MainActor func onlyEnabledEntitledPresentOwnersCanReachTheNewCodec(_ flags: Int) async throws {
    let reached = ArrivalG22Counter()
    let attachment = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: flags & 1 != 0,
      entitled: flags & 2 != 0, ownersAvailable: flags & 4 != 0) {
      let packet = try await Self.encoded([.complete])
      #expect(try await Self.decoded(packet) == [.complete])
      reached.increment()
      return .init(id: "g22-synthetic-owner")
    }
    #expect((reached.value == 1) == (flags == 7))
    #expect(attachment.manual == nil && attachment.source == nil && attachment.sourceKinds.isEmpty)
    let accesses = ArrivalG22Counter()
    let access = BackendDeckToolsAppAccess(
      caller: { _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      knownFolder: { _, _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      session: { _, _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      runnableProject: { _, _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      rpc: { _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      authorize: { _, _, _, _, _, _ in accesses.increment(); throw Site.CodecFailure.invalidBinding },
      record: { _, _, _, _ in accesses.increment(); throw Site.CodecFailure.invalidBinding }, now: { 0 })
    #expect(try await attachment.tools(access).isEmpty)
    #expect(accesses.value == 0)
  }

  private static func readFile(_ file: URL, _ offset: Int64, _ maximum: Int) throws -> Data {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    return try handle.read(upToCount: maximum) ?? Data()
  }
  private static func stage(_ bytes: Data, _ handle: Site.Handle, _ owner: NativeArrivalB7SiteContent,
    _ authority: BackendArrivalW5Browser.Authority) async throws {
    try await owner.stage(handle, authority: authority)
    var offset = 0
    while offset < bytes.count {
      let end = offset + min(CloudArrivalBundle.readBufferBytes, bytes.count - offset)
      try await owner.write(handle, offset: Int64(offset), bytes: bytes.subdata(in: offset..<end), authority: authority)
      offset = end
    }
    try await owner.finish(handle, authority: authority)
  }

  // Deliberately specified independently from Site.encode: these packets also test its consumer.
  private static func word(_ number: UInt64) -> Data {
    var result = Data()
    for shift in stride(from: 56, through: 0, by: -8) { result.append(UInt8((number >> shift) & 255)) }
    return result
  }
  private static func wireText(_ value: String) -> Data {
    var bytes = word(UInt64(value.utf16.count))
    for unit in value.utf16 { bytes.append(UInt8(unit >> 8)); bytes.append(UInt8(unit & 255)) }
    return bytes
  }
  private static func packetHeader() -> Data { Data([0x54, 0x44, 0x53, 0x56, 1]) + wireText("default") + wireText(revision) }
  private static func wireOrigin() -> Data { Data([0]) + wireText(origin) }
  private static func wireDatabase() -> Data { Data([2]) + wireText(origin) + wireText("data") + word(7) }
  private static func wireStore(database: String = "data", autoByte: UInt8 = 0) -> Data {
    Data([3]) + wireText(origin) + wireText(database) + wireText("rows") + Data([0, autoByte, 0])
  }
  private static func wireIndex() -> Data {
    Data([4]) + wireText(origin) + wireText("data") + wireText("rows") + wireText("i") + Data([1]) + wireText("x") + Data([0, 0])
  }
  private static func wireRow(numberBits: UInt64) -> Data {
    Data([5]) + wireText(origin) + wireText("data") + wireText("rows") + Data([0]) + word(numberBits) + Data([1]) + word(0)
  }
}

private actor ArrivalG22FrameCursor {
  let frames: [NativeArrivalB7SiteValues.Frame]
  var index = 0
  init(_ frames: [NativeArrivalB7SiteValues.Frame]) { self.frames = frames }
  func next() -> NativeArrivalB7SiteValues.Frame? {
    guard index < frames.count else { return nil }
    defer { index += 1 }
    return frames[index]
  }
}

private actor ArrivalG22Bytes {
  private(set) var bytes: Data
  private(set) var largest = 0
  private(set) var chunks = 0
  let maximum: Int
  init(_ bytes: Data = Data(), maximum: Int = CloudArrivalBundle.readBufferBytes) { self.bytes = bytes; self.maximum = maximum }
  func append(_ chunk: Data) throws {
    guard !chunk.isEmpty, chunk.count <= CloudArrivalBundle.readBufferBytes else { throw NativeArrivalB7SiteValues.CodecFailure.invalidRange }
    largest = max(largest, chunk.count); chunks += 1
    bytes.append(chunk)
  }
  func read(_ offset: Int64, _ requested: Int) throws -> Data {
    guard let start = Int(exactly: offset), start >= 0, start <= bytes.count, requested > 0 else {
      throw NativeArrivalB7SiteValues.CodecFailure.invalidRange
    }
    return bytes.subdata(in: start..<(start + min(requested, maximum, bytes.count - start)))
  }
}

private actor ArrivalG22Gate {
  private var waiting: CheckedContinuation<Void, Never>?
  private var observers: [CheckedContinuation<Void, Never>] = []
  private var arrived = false
  func pause() async {
    await withCheckedContinuation { continuation in
      waiting = continuation; arrived = true
      for observer in observers { observer.resume() }
      observers = []
    }
  }
  func entered() async {
    if arrived { return }
    await withCheckedContinuation { observers.append($0) }
  }
  func release() { waiting?.resume(); waiting = nil }
}

/// This is a disk-backed injected owner, never a production supplier. The adapter must use
/// separately reopened pending/current files; remembering its input cannot satisfy its tests.
@MainActor
private class ArrivalG22ScratchOwner: NativeArrivalB7SiteValues.Owner {
  typealias Site = NativeArrivalB7SiteValues
  struct Pending: Codable { let target: Site.Snapshot; let prior: Site.Snapshot; var committed: Bool }
  let root: URL
  var events: [String] = []
  var beforeCapture: (@MainActor () async -> Void)?
  var beforeReadback: (@MainActor () async -> Void)?
  var beforeFinish: (@MainActor () throws -> Void)?
  var damageStaged = false
  var damageCommitted = false
  var captureProfileOverride: String?

  init(root: URL, initial: Site.Snapshot? = nil) throws {
    self.root = root
    if let initial { try save(initial, file: current) }
  }
  private var current: URL { root.appendingPathComponent("site-current.json") }
  private func file(_ id: UUID) -> URL { root.appendingPathComponent("g22-pending-" + id.uuidString + ".json") }
  private func staged(_ id: UUID) -> URL { root.appendingPathComponent("g22-staged-" + id.uuidString + ".json") }
  private func save<T: Encodable>(_ value: T, file: URL) throws {
    try NativeArrivalB7OwnerFile.write(JSONEncoder().encode(value), to: file)
  }
  private func load<T: Decodable>(_ type: T.Type, _ file: URL) throws -> T {
    guard let bytes = try NativeArrivalB7OwnerFile.read(file) else { throw Site.CodecFailure.truncated }
    return try JSONDecoder().decode(type, from: bytes)
  }
  func capture(profileID: String) async throws -> Site.Snapshot {
    events.append("capture")
    if let beforeCapture {
      self.beforeCapture = nil
      await beforeCapture()
    }
    let value = try load(Site.Snapshot.self, current)
    if let captureProfileOverride {
      return .init(profileID: captureProfileOverride, revision: value.revision, origins: value.origins, complete: value.complete, unsupported: value.unsupported)
    }
    return value
  }
  func stage(_ snapshot: Site.Snapshot, expectedRevision: String) async throws -> UUID {
    let prior = try load(Site.Snapshot.self, current)
    guard expectedRevision == prior.revision, prior.profileID == snapshot.profileID else { throw Site.CodecFailure.invalidBinding }
    let id = UUID()
    try save(Pending(target: snapshot, prior: prior, committed: false), file: file(id))
    events.append("stage")
    return id
  }
  func write(_ stage: UUID, authority: BackendArrivalW5Browser.Authority, admission: BackendArrivalB7ProfileAdmission) async throws {
    let pending = try load(Pending.self, file(stage))
    try authority.withMutation {
      try admission.withMutation { try save(pending.target, file: staged(stage)) }
    }
    if damageStaged { try Data("damaged".utf8).write(to: staged(stage)) }
    events.append("write")
  }
  func readback(_ stage: UUID) async throws -> Site.Snapshot {
    await beforeReadback?()
    events.append("readback")
    return try load(Site.Snapshot.self, staged(stage))
  }
  func finish(_ stage: UUID, authority: BackendArrivalW5Browser.Authority, admission: BackendArrivalB7ProfileAdmission) throws {
    try beforeFinish?()
    try authority.withMutation {
      try admission.withMutation {
        var pending = try load(Pending.self, file(stage))
        guard admission.profileID == pending.target.profileID,
          try load(Site.Snapshot.self, current) == pending.prior else { throw Site.CodecFailure.invalidBinding }
        let verified = try load(Site.Snapshot.self, staged(stage))
        guard verified == pending.target else { throw Site.CodecFailure.invalidValue }
        pending.committed = true
        try save(pending, file: file(stage))
        try save(verified, file: current)
      }
    }
    if damageCommitted { try Data("damaged".utf8).write(to: current) }
    events.append("finish")
  }
  func complete(_ stage: UUID) async throws {
    _ = try load(Pending.self, file(stage))
    try FileManager.default.removeItem(at: staged(stage))
    try FileManager.default.removeItem(at: file(stage))
    events.append("complete")
  }
  func abandon(_ stage: UUID) async throws {
    let pending = try load(Pending.self, file(stage))
    if pending.committed { try save(pending.prior, file: current) }
    if FileManager.default.fileExists(atPath: staged(stage).path) { try FileManager.default.removeItem(at: staged(stage)) }
    try FileManager.default.removeItem(at: file(stage))
    events.append("abandon")
  }
  func pendingIDs() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("g22-pending-") || $0.hasPrefix("g22-staged-") }
  }
}

@MainActor
private final class ArrivalG22ContentScratchOwner: ArrivalG22ScratchOwner, NativeArrivalB7SiteValues.ContentOwner {
  var contentReads: [String] = []
  var originalContent: URL { root.appendingPathComponent("original-content") }
  var stagedContent: URL { root.appendingPathComponent("staged-content") }
  var committedContent: URL { root.appendingPathComponent("committed-content") }
  func readOriginalContent(_ handle: Site.Handle, offset: Int64, maximum: Int) async throws -> Data {
    try read(originalContent, offset: offset, maximum: maximum)
  }
  func readRestoredContent(_ stage: UUID, handle: Site.Handle, committed: Bool, offset: Int64, maximum: Int) async throws -> Data {
    guard try pendingIDs().contains(where: { $0.contains(stage.uuidString) }) else { throw Site.CodecFailure.invalidBinding }
    contentReads.append(committed ? "committed" : "staged")
    return try read(committed ? committedContent : stagedContent, offset: offset, maximum: maximum)
  }
  private func read(_ file: URL, offset: Int64, maximum: Int) throws -> Data {
    let reader = try FileHandle(forReadingFrom: file)
    defer { try? reader.close() }
    try reader.seek(toOffset: UInt64(offset))
    return try reader.read(upToCount: maximum) ?? Data()
  }
}

private final class ArrivalG22Counter: Sendable {
  private let storage = Mutex(0)
  var value: Int { storage.withLock { $0 } }
  func advance() -> Int { storage.withLock { value in defer { value += 1 }; return value } }
  func increment() { storage.withLock { $0 += 1 } }
}
