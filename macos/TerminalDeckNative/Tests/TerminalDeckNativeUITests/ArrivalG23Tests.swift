import CryptoKit
import Foundation
import Testing
import WebKit
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Written only. File-backed page ports test the adapter; they are never production suppliers.
/// The native case uses a fresh nonpersistent store and simulated responses, with no window,
/// real browser profile, account, Keychain, service, provider configuration or network request.
@Suite(.serialized)
@MainActor
final class ArrivalG23Tests {
  private typealias Export = NativeArrivalWebKitExport
  private typealias Site = NativeArrivalB7SiteValues
  private static let first = "https://inactive-a.example.test:9443"
  private static let second = "http://inactive-b.example.test:8080"

  private static func units(_ text: String) -> [Int] { text.utf16.map(Int.init) }
  private static func packet(_ fields: [String: Any]) throws -> NativeRPCValue {
    try NativeRPCValue.fromFoundation(fields)
  }
  private static func local(_ key: String, _ value: String) throws -> NativeRPCValue {
    try packet(["type": "local", "key": units(key), "value": units(value)])
  }
  private static func database(_ name: String = "original-db") throws -> NativeRPCValue {
    try packet(["type": "database", "database": units(name), "version": 7])
  }
  private static func store(auto: Bool = false, next: Any = NSNull()) throws -> NativeRPCValue {
    try packet(["type": "store", "database": units("original-db"), "store": units("original-store"),
      "keyPath": ["compound": false, "units": units("nested.id")], "auto": auto, "next": next])
  }
  private static func row(key: [String: Any] = ["kind": "number", "value": "41"],
    nodes: [[String: Any]] = [], root: [String: Any]? = nil) throws -> NativeRPCValue {
    try packet(["type": "row", "database": units("original-db"), "store": units("original-store"),
      "key": key, "value": ["root": root ?? ["kind": "string", "value": units("original value")], "nodes": nodes]])
  }
  private static func end() throws -> NativeRPCValue { try packet(["type": "end"]) }

  @MainActor
  private final class FilePage: Export.PageReading {
    let file: URL
    let buffers: [Int: Data]
    var cursor = 0
    var closes = 0
    var releases = 0
    var reads: [(Int64, Int)] = []
    var afterNext: (@MainActor () async throws -> Void)?
    var badRead = false
    var closeFails = false
    init(file: URL, buffers: [Int: Data]) { self.file = file; self.buffers = buffers }
    func next() async throws -> NativeRPCValue {
      let bytes = try Data(contentsOf: file)
      let lines = bytes.split(separator: 10)
      guard cursor < lines.count else { throw Export.Failure.malformed }
      let result = try NativeRPCValue.parseJSON(Data(lines[cursor]))
      cursor += 1
      try await afterNext?()
      return result
    }
    func binary(token: Int, offset: Int64, maximum: Int) async throws -> Data {
      reads.append((offset, maximum))
      guard let buffer = buffers[token], offset >= 0, offset <= buffer.count else { throw Export.Failure.malformed }
      let count = min(maximum, buffer.count - Int(offset))
      let actual = buffer.subdata(in: Int(offset)..<(Int(offset) + count))
      return badRead && !actual.isEmpty ? actual.dropLast() : actual
    }
    func releaseBinaries() async throws { releases += 1 }
    func close() async throws {
      closes += 1
      if closeFails { throw Export.Failure.unavailable("fixture drain") }
    }
  }

  @MainActor
  private final class Fixture {
    let root: URL
    let content: NativeArrivalB7SiteContent
    let lifetime = CloudArrivalWriteLifetime()
    let authority: BackendArrivalW5Browser.Authority
    var opened: [String] = []
    var pages: [String: FilePage] = [:]
    var reports: [Export.NotCarried] = []
    var handles: [Site.Handle] = []
    var corruptRetained = false
    var wrongHash = false
    var retiredRevision = false
    var closed = false
    init(packets: [String: [NativeRPCValue]], buffers: [Int: Data] = [:]) throws {
      root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("arrival-g23-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      content = NativeArrivalB7SiteContent(root: root.appendingPathComponent("retained"))
      authority = .init(lifetime: lifetime, current: {})
      for (index, item) in packets.enumerated() {
        let file = root.appendingPathComponent("page-\(index).jsonl")
        var bytes = Data()
        for packet in item.value { bytes.append(try packet.encodedJSON()); bytes.append(10) }
        try bytes.write(to: file, options: .atomic)
        pages[item.key] = FilePage(file: file, buffers: buffers)
      }
    }
    func reader(inventory: Export.Inventory? = nil, profile: String = "default", revision: String = "durable-original") -> Export.Reader {
      Export.Reader(profileID: profile, revision: revision,
        inventory: inventory ?? .init(origins: pages.keys.sorted(), unresolvedSites: [], exhaustive: true),
        check: { [self] in
          try await authority.check()
          guard !retiredRevision else { throw Export.Failure.retired }
        }, page: { [self] origin in
          opened.append(origin)
          guard let page = pages[origin] else { throw Export.Failure.unavailable("fixture page") }
          return page
        }, retainBinary: { [self] descriptor, read in
          var hash = SHA256()
          var offset: Int64 = 0
          while offset < descriptor.bytes {
            let bytes = try await read(offset, CloudArrivalBundle.readBufferBytes)
            guard !bytes.isEmpty else { throw Export.Failure.readback }
            hash.update(data: bytes)
            offset += Int64(bytes.count)
          }
          let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
          let handle = Site.Handle(id: UUID(), bytes: descriptor.bytes,
            sha256: wrongHash ? String(repeating: "0", count: 64) : digest)
          try await content.stage(handle, authority: authority)
          handles.append(handle)
          offset = 0
          while offset < descriptor.bytes {
            let bytes = try await read(offset, CloudArrivalBundle.readBufferBytes)
            try await content.write(handle, offset: offset, bytes: bytes, authority: authority)
            offset += Int64(bytes.count)
          }
          try await content.finish(handle, authority: authority)
          return .init(handle: handle, read: { [self] offset, maximum in
            let bytes = try await content.read(handle, offset: offset, maximum: maximum)
            if corruptRetained, !bytes.isEmpty { return Data(repeating: 0, count: bytes.count) }
            return bytes
          })
        }, report: { [self] problem in reports.append(problem) })
    }
    func close() async throws {
      guard !closed else { return }
      closed = true
      try await content.stop()
      try FileManager.default.removeItem(at: root)
    }
  }

  private static func withFixture(_ packets: [String: [NativeRPCValue]], buffers: [Int: Data] = [:],
    _ body: @MainActor (Fixture) async throws -> Void) async throws {
    let fixture = try Fixture(packets: packets, buffers: buffers)
    do { try await body(fixture); try await fixture.close() }
    catch {
      let original = error
      do { try await fixture.close() }
      catch { Issue.record("Scratch owner cleanup failed") }
      throw original
    }
  }
  private static func collect(_ reader: Export.Reader) async throws -> [Site.Frame] {
    do {
      var frames: [Site.Frame] = []
      while let frame = try await reader.next() { frames.append(frame) }
      try await reader.close()
      return frames
    } catch {
      try await reader.close()
      throw error
    }
  }
  private static func completed(_ frames: [Site.Frame]) -> Bool {
    frames.contains { if case .complete = $0 { return true }; return false }
  }

  @Test func explicitCompleteZeroIsDifferentFromUnavailableOriginInventory() async throws {
    try await Self.withFixture([:]) { fixture in
      let actual = try await Self.collect(fixture.reader())
      #expect(actual.count == 1 && Self.completed(actual))
      #expect(fixture.opened.isEmpty && fixture.reports.isEmpty)
      let unknown = fixture.reader(inventory: .init(origins: [], unresolvedSites: [], exhaustive: false))
      await #expect(throws: Export.Incomplete.self) { try await Self.collect(unknown) }
      #expect(fixture.reports == [.init(site: nil, reason: .exactOriginInventoryUnavailable, values: nil)])
    }
  }

  @Test func allInactiveOriginsDatabasesStoresIndexesAndKeysAreVisited() async throws {
    let index = try Self.packet(["type": "index", "database": Self.units("original-db"), "store": Self.units("original-store"),
      "name": Self.units("compound-index"), "keyPath": ["compound": true, "units": [Self.units("left"), Self.units("right")]],
      "unique": true, "multi": false])
    let packets = try [Self.local("Arabic", "العربية\0"), Self.database(), Self.store(), index,
      Self.row(key: ["kind": "array", "value": [["kind": "date", "value": "41"], ["kind": "string", "value": Self.units("key")]]]), Self.end()]
    try await Self.withFixture([Self.first: packets, Self.second: packets]) { fixture in
      let frames = try await Self.collect(fixture.reader())
      #expect(fixture.opened == [Self.second, Self.first].sorted())
      #expect(Self.completed(frames))
      var origins = 0, databases = 0, stores = 0, indexes = 0, rows = 0, ends = 0
      for frame in frames {
        switch frame {
        case .origin: origins += 1
        case .database(_, let name, let version): databases += 1; #expect(name == "original-db" && version == 7)
        case .store(_, _, let name, let path, let auto, let next):
          stores += 1; #expect(name == "original-store" && path == .string("nested.id") && !auto && next == nil)
        case .index(_, _, _, let value): indexes += 1; #expect(value.unique && !value.multiEntry && value.keyPath == .compound(["left", "right"]))
        case .row(_, _, _, let value): rows += 1; #expect(value.key == .array([.date(41), .string("key")]))
        case .endOrigin: ends += 1
        case .localStorage(_, let key, let value): #expect(key == "Arabic" && value == "العربية\0")
        case .complete: break
        case .utf16, .notCarried, .incomplete, .content, .endContent, .unavailableSite:
          Issue.record("Unexpected frame in complete origin fixture: \(frame)")
        }
      }
      let observedCounts: [Int] = [origins, databases, stores, indexes, rows, ends]
      let expectedCounts: [Int] = [2, 2, 2, 2, 2, 2]
      #expect(observedCounts == expectedCounts)
      #expect(fixture.pages.values.allSatisfy { $0.closes == 1 })
    }
  }

  @Test(arguments: ["names-only", "cookies-only", "live-tab-only", "partly", "no"])
  func incompleteSourcesNeverEmitComplete(_ evidence: String) async throws {
    let packets = try [Self.local("kept", "value"), Self.end()]
    try await Self.withFixture([Self.first: packets]) { fixture in
      let reader = fixture.reader(inventory: .init(origins: [Self.first], unresolvedSites: ["unlocated.example.test"], exhaustive: false))
      var completed = false
      do {
        while let frame = try await reader.next() { if case .complete = frame { completed = true } }
        Issue.record("Incomplete \(evidence) source returned success")
      } catch let error as Export.Incomplete {
        #expect(error.sites.contains { $0.site == "unlocated.example.test" && $0.values == nil })
      }
      try await reader.close()
      #expect(!completed)
      #expect(fixture.opened == [Self.first])
    }
  }

  @Test(arguments: ["blob", "file", "ImageData", "CryptoKey"])
  func unsupportedRestorationIsNamedPerSiteAndOtherRowsAreStillRead(_ kind: String) async throws {
    let packets = try [Self.database(), Self.store(), Self.row(nodes: [["kind": kind]], root: ["kind": "ref", "value": 0]),
      Self.row(), Self.end()]
    try await Self.withFixture([Self.first: packets]) { fixture in
      let reader = fixture.reader()
      var rows = 0
      do {
        while let frame = try await reader.next() { if case .row = frame { rows += 1 } }
        Issue.record("Unsupported clone returned complete")
      } catch let incomplete as Export.Incomplete {
        #expect(incomplete.sites.count == 1)
        #expect(incomplete.sites[0].site == Self.first && incomplete.sites[0].values == 1)
        let expected: Export.Reason = kind == "blob" ? .blobRestoreUnproved : kind == "file" ? .fileRestoreUnproved : .cloneUnsupported
        #expect(incomplete.sites[0].reason == expected)
      }
      try await reader.close()
      #expect(rows == 1)
      #expect(fixture.pages[Self.first]?.closes == 1)
    }
  }

  @Test func cyclesSharedReferencesSparseArraysMapsAndNonfiniteValuesSurvive() async throws {
    let nodes: [[String: Any]] = [
      ["kind": "object", "items": [["name": Self.units("self"), "value": ["kind": "ref", "value": 0]],
        ["name": Self.units("shared"), "value": ["kind": "ref", "value": 1]]]],
      ["kind": "array", "length": 5, "items": [["index": 1, "value": ["kind": "undefined"]],
        ["index": 3, "value": ["kind": "number", "value": "-0"]]]],
      ["kind": "map", "items": [["key": ["kind": "ref", "value": 0], "value": ["kind": "number", "value": "NaN"]]]],
      ["kind": "set", "items": [["kind": "bigint", "value": "900719925474099312345"]]],
      ["kind": "date", "value": "NaN"], ["kind": "regexp", "source": Self.units("α+"), "flags": "giu"]]
    try await Self.withFixture([Self.first: try [Self.database(), Self.store(), Self.row(nodes: nodes, root: ["kind": "ref", "value": 0]), Self.end()]]) { fixture in
      let frames = try await Self.collect(fixture.reader())
      let values = frames.compactMap { frame -> Site.Value? in if case .row(_, _, _, let row) = frame { return row.value }; return nil }
      let actual = try #require(values.first)
      #expect(actual.root == .reference(0))
      #expect(actual.nodes[0] == .object([.init(name: "self", value: .reference(0)), .init(name: "shared", value: .reference(1))]))
      #expect(actual.nodes[1] == .array(length: 5, elements: [.init(index: 1, value: .undefined), .init(index: 3, value: .number("-0"))]))
      #expect(actual.nodes[2] == .map([.init(key: .reference(0), value: .number("NaN"))]))
      #expect(actual.nodes[4] == .date("NaN"))
      #expect(Self.completed(frames))
    }
  }

  @Test(arguments: ["Infinity", "-Infinity", "-0", "41.5"])
  func numericKeyTypesPreserveExactValues(_ value: String) async throws {
    try await Self.withFixture([Self.first: try [Self.database(), Self.store(), Self.row(key: ["kind": "number", "value": value]), Self.end()]]) { fixture in
      let frames = try await Self.collect(fixture.reader())
      let keys = frames.compactMap { frame -> Site.Key? in if case .row(_, _, _, let row) = frame { return row.key }; return nil }
      guard case .number(let actual) = try #require(keys.first) else { Issue.record("Typed numeric key missing"); return }
      #expect(actual.bitPattern == (try Export.number(.string(value))).bitPattern)
    }
  }

  @Test func binaryKeysAndSharedTypedBuffersUseActualScratchCustodyAndBoundedRanges() async throws {
    let bytes = Data((0..<(CloudArrivalBundle.readBufferBytes * 2 + 17)).map { UInt8($0 % 251) })
    let binaryKey: [String: Any] = ["kind": "binary", "token": 0, "bytes": bytes.count]
    let nodes: [[String: Any]] = [["kind": "buffer", "token": 0, "bytes": bytes.count],
      ["kind": "view", "name": "Uint16Array", "buffer": 0, "offset": 2, "bytes": 8],
      ["kind": "object", "items": [["name": Self.units("first"), "value": ["kind": "ref", "value": 1]],
        ["name": Self.units("again"), "value": ["kind": "ref", "value": 1]]]]]
    try await Self.withFixture([Self.first: try [Self.database(), Self.store(), Self.row(key: binaryKey, nodes: nodes, root: ["kind": "ref", "value": 2]), Self.end()]], buffers: [0: bytes]) { fixture in
      let frames = try await Self.collect(fixture.reader())
      #expect(Self.completed(frames) && fixture.handles.count == 2)
      for handle in fixture.handles {
        #expect(handle.bytes == bytes.count && handle.sha256 == CloudSyncBytes.hash(bytes))
        #expect(try await fixture.content.read(handle, offset: 3, maximum: 6) == bytes.subdata(in: 3..<9))
      }
      let page = try #require(fixture.pages[Self.first])
      #expect(page.reads.allSatisfy { $0.1 > 0 && $0.1 <= CloudArrivalBundle.readBufferBytes })
      #expect(page.reads.contains { $0.0 == Int64(CloudArrivalBundle.readBufferBytes * 2) && $0.1 == 17 })
    }
  }

  @Test(arguments: ["short-source", "wrong-hash", "corrupt-readback"])
  func unverifiedBinaryCustodyCannotBecomeAnExportedRow(_ defect: String) async throws {
    let data = Data([0, 255, 13, 10, 128, 42])
    let nodes: [[String: Any]] = [["kind": "buffer", "token": 0, "bytes": data.count]]
    try await Self.withFixture([Self.first: try [Self.database(), Self.store(), Self.row(nodes: nodes, root: ["kind": "ref", "value": 0]), Self.end()]], buffers: [0: data]) { fixture in
      fixture.pages[Self.first]?.badRead = defect == "short-source"
      fixture.wrongHash = defect == "wrong-hash"
      fixture.corruptRetained = defect == "corrupt-readback"
      await #expect(throws: (any Error).self) { try await Self.collect(fixture.reader()) }
    }
  }

  @Test(arguments: [101.0, 9_007_199_254_740_992.0])
  func exactGeneratorStateIsCarriedWithoutUsingMaximumRetainedKey(_ next: Double) async throws {
    try await Self.withFixture([Self.first: try [Self.database(), Self.store(auto: true, next: next), Self.row(key: ["kind": "number", "value": "5"]), Self.end()]]) { fixture in
      let frames = try await Self.collect(fixture.reader())
      let generators = frames.compactMap { frame -> Double? in if case .store(_, _, _, _, _, let next) = frame { return next }; return nil }
      #expect(generators == [next])
    }
  }

  @Test(arguments: [NativeRPCValue.null, .number(0), .number(101.5), .number(9_007_199_254_740_994)])
  func missingOrInvalidGeneratorRefusesSiteCompleteness(_ value: NativeRPCValue) async throws {
    let schema = try Self.store(auto: true).setting("next", value)
    try await Self.withFixture([Self.first: try [Self.database(), schema, Self.end()]]) { fixture in
      await #expect(throws: Export.Incomplete.self) { try await Self.collect(fixture.reader()) }
      #expect(fixture.reports.contains { $0.site == Self.first && $0.reason == .generatorUnavailable && $0.values == nil })
    }
  }

  @Test(arguments: [[0xD800], [0xDC00], [65, 0xD800, 66]])
  func loneSurrogatesAreExplicitlyNotCarriedInsteadOfRepaired(_ units: [Int]) throws {
    let value = try Self.packet(["units": units])["units"]
    #expect(throws: Export.NotCarried(site: Self.first, reason: .stringNotRepresentable, values: nil)) {
      try Export.units(value, site: Self.first)
    }
  }

  @Test(arguments: ["\u{00e9}", "e\u{0301}", "العربية\0🪷"])
  func representableUTF16IsPreservedWithoutNormalization(_ text: String) throws {
    let wire = try Self.packet(["units": Self.units(text)])["units"]
    #expect(Array(try Export.units(wire, site: Self.first).utf16) == Array(text.utf16))
  }

  @Test(arguments: ["account", "attachment", "revision"])
  func cancellationAfterNativeAwaitRefusesTheFrameAndDrainsOnlyItsPage(_ kind: String) async throws {
    try await Self.withFixture([Self.first: try [Self.local("x", "value"), Self.end()]]) { fixture in
      fixture.pages[Self.first]?.afterNext = {
        switch kind {
        case "account": fixture.lifetime.invalidate()
        case "attachment": fixture.authority.invalidate()
        default: fixture.retiredRevision = true
        }
      }
      await #expect(throws: (any Error).self) { try await Self.collect(fixture.reader()) }
      #expect(fixture.pages[Self.first]?.closes == 1)
      #expect(fixture.reports.isEmpty)
    }
  }

  @Test func retiredAdmissionIsRejectedBeforeAnyPageOrContentAccess() async throws {
    try await Self.withFixture([Self.first: try [Self.end()]]) { fixture in
      fixture.authority.invalidate()
      await #expect(throws: CancellationError.self) { try await Self.collect(fixture.reader()) }
      #expect(fixture.opened.isEmpty && fixture.handles.isEmpty && fixture.reports.isEmpty)
    }
  }

  @Test(arguments: ["invalid-profile", "empty-revision", "duplicate-origin", "domain-as-origin"])
  func invalidCaptureIdentityCannotOpenNativeData(_ defect: String) async throws {
    try await Self.withFixture([Self.first: try [Self.end()]]) { fixture in
      let origins = defect == "duplicate-origin" ? [Self.first, Self.first] : defect == "domain-as-origin" ? ["example.test"] : [Self.first]
      let reader = fixture.reader(inventory: .init(origins: origins, unresolvedSites: [], exhaustive: true),
        profile: defect == "invalid-profile" ? "../foreign" : "default", revision: defect == "empty-revision" ? "" : "original")
      await #expect(throws: (any Error).self) { try await Self.collect(reader) }
      #expect(fixture.opened.isEmpty)
    }
  }

  @Test func unreadableOriginDoesNotBecomeACompleteEmptySite() async throws {
    try await Self.withFixture([:]) { fixture in
      let reader = fixture.reader(inventory: .init(origins: [Self.first], unresolvedSites: [], exhaustive: true))
      await #expect(throws: Export.Incomplete.self) { try await Self.collect(reader) }
      #expect(fixture.reports == [.init(site: Self.first, reason: .originUnavailable, values: nil)])
    }
  }

  @Test func abandonedPullStreamHasNoBackgroundProducerAndCloseIsExact() async throws {
    try await Self.withFixture([Self.first: try [Self.local("x", "value"), Self.end()]]) { fixture in
      let reader = fixture.reader()
      _ = try await reader.next()
      #expect(fixture.pages[Self.first]?.cursor == 0)
      try await reader.close()
      try await reader.close()
      #expect(try await reader.next() == nil)
      #expect(fixture.pages[Self.first]?.closes == 1)
    }
  }

  @Test func closingDuringNativeReadRefusesTheResumedFrame() async throws {
    try await Self.withFixture([Self.first: try [Self.local("x", "value"), Self.end()]]) { fixture in
      let reader = fixture.reader()
      _ = try await reader.next()
      fixture.pages[Self.first]?.afterNext = { try await reader.close() }
      await #expect(throws: CancellationError.self) { try await reader.next() }
      #expect(fixture.pages[Self.first]?.closes == 1)
      #expect(try await reader.next() == nil)
    }
  }

  @Test func cleanupFailureIsReportedAndNeverReturnsComplete() async throws {
    try await Self.withFixture([Self.first: try [Self.end()]]) { fixture in
      fixture.pages[Self.first]?.closeFails = true
      await #expect(throws: (any Error).self) { try await Self.collect(fixture.reader()) }
    }
  }

  @Test func priorAttachmentCloseDoesNotCloseNewAttachmentPage() async throws {
    try await Self.withFixture([Self.first: try [Self.end()]]) { old in
      try await Self.withFixture([Self.first: try [Self.local("new", "value"), Self.end()]]) { current in
        let oldReader = old.reader(), newReader = current.reader()
        _ = try await oldReader.next()
        _ = try await newReader.next()
        try await oldReader.close()
        #expect(current.pages[Self.first]?.closes == 0)
        #expect(Self.completed(try await Self.collect(newReader)))
      }
    }
  }

  @Test func digestRequiresConsumptionAndMeasuresEveryWrittenByte() async throws {
    let digest = Export.Digest()
    await #expect(throws: Export.Failure.readback) { try await digest.result() }
    try await digest.append(Data([0, 1, 255]))
    try await digest.append(Data([13, 10]))
    await digest.finish()
    let result = try await digest.result()
    #expect(result.bytes == 5 && result.hash == Data(SHA256.hash(data: Data([0, 1, 255, 13, 10]))))
    await #expect(throws: Export.Failure.malformed) { try await digest.append(Data([1])) }
  }

  @Test(arguments: ["valid", "foreign-source", "foreign-original", "ordinary-class", "wrong-epoch", "wrong-bytes", "wrong-hash"])
  func protectedOriginalIdentityIsCheckedBeforeAnyRangeRead(_ defect: String) async throws {
    let digest = Export.Digest()
    try await digest.append(Data([1, 2, 255]))
    await digest.finish()
    let expected = try await digest.result()
    let original = ArrivalPinnedRangeStage.Original(
      sourceId: defect == "foreign-source" ? "other-owner" : "real-owner",
      originalId: defect == "foreign-original" ? "other-original" : "real-original",
      rawBytes: defect == "wrong-bytes" ? 4 : 3,
      rawSha256: defect == "wrong-hash" ? String(repeating: "0", count: 64) : CloudSyncBytes.hash(Data([1, 2, 255])),
      storageClass: defect == "ordinary-class" ? .brain : .secrets,
      keyEpoch: defect == "wrong-epoch" ? 2 : 1)
    let identity = Export.OriginalIdentity(sourceID: "real-owner", originalID: "real-original", keyEpoch: 1)
    if defect == "valid" { try Export.validateOriginal(original, identity: identity, digest: expected) }
    else {
      #expect(throws: Export.Failure.identity) { try Export.validateOriginal(original, identity: identity, digest: expected) }
    }
  }

  private actor RangeFile {
    let file: URL
    init(file: URL) { self.file = file }
    func read(offset: Int64, maximum: Int) throws -> Data {
      let handle = try FileHandle(forReadingFrom: file)
      defer { do { try handle.close() } catch { Issue.record("Scratch read handle did not close") } }
      try handle.seek(toOffset: UInt64(offset))
      return try handle.read(upToCount: maximum) ?? Data()
    }
  }

  @Test(arguments: ["truncated", "changed", "trailing"])
  func independentlyReopenedOriginalRangesMustMatchTheExport(_ defect: String) async throws {
    try await Self.withFixture([:]) { fixture in
      let bytes = Data([1, 0, 255, 13, 10])
      let source = Export.Digest()
      try await source.append(bytes)
      await source.finish()
      let expected = try await source.result()
      let file = fixture.root.appendingPathComponent("pinned-original")
      let bad = defect == "truncated" ? Data(bytes.dropLast()) : defect == "changed" ? Data([2, 0, 255, 13, 10]) : bytes + Data([1])
      try bad.write(to: file, options: .atomic)
      let reopened = RangeFile(file: file)
      await #expect(throws: Export.Failure.readback) {
        try await Export.verifyRetained(expected: expected, read: { try await reopened.read(offset: $0, maximum: $1) })
      }
    }
  }

  @Test func independentlyReopenedEmptyOriginalIsVerifiedRatherThanGuessed() async throws {
    try await Self.withFixture([:]) { fixture in
      let source = Export.Digest()
      await source.finish()
      let expected = try await source.result()
      let file = fixture.root.appendingPathComponent("empty-original")
      try Data().write(to: file)
      let reopened = RangeFile(file: file)
      try await Export.verifyRetained(expected: expected, read: { try await reopened.read(offset: $0, maximum: $1) })
    }
  }

  @Test func nativeNonpersistentStoreReopensAnInactiveOriginAndAbortsGeneratorProbe() async throws {
    let store = WKWebsiteDataStore.nonPersistent()
    var seed: SeedPage? = try await SeedPage.open(store: store, origin: Self.first)
    try await seed?.run(#"""
const db = await new Promise((ok,no) => {
  const r=indexedDB.open('native-owned',3);
  r.onupgradeneeded=()=>{const s=r.result.createObjectStore('nested',{keyPath:'nested.id',autoIncrement:true});s.createIndex('by-label','label',{unique:true});};
  r.onerror=()=>no(r.error);r.onsuccess=()=>ok(r.result);
});
await new Promise((ok,no)=>{const t=db.transaction('nested','readwrite'),s=t.objectStore('nested');s.put({nested:{id:100},label:'old'});s.delete(100);t.oncomplete=ok;t.onabort=()=>no(t.error);});
localStorage.setItem('untouched','العربية'); db.close(); return true;
"""#)
    seed?.close()
    seed = nil
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g23-native-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record("Native scratch directory cleanup failed") }
    }
    let reader = Export.Reader(profileID: "default", revision: "synthetic-owner-original",
      inventory: .init(origins: [Self.first], unresolvedSites: [], exhaustive: true), check: {},
      page: { try await Export.Page.open(store: store, origin: $0) },
      retainBinary: { _, _ in throw Export.Failure.unavailable("no binaries in native fixture") },
      report: { _ in Issue.record("Expected supported native fixture was not carried") })
    let frames = try await Self.collect(reader)
    #expect(Self.completed(frames))
    #expect(frames.contains { if case .store(_, _, _, _, let auto, let next) = $0 { return auto && next == 101 }; return false })
    let reopened = try await SeedPage.open(store: store, origin: Self.first)
    defer { reopened.close() }
    let next = try await reopened.result(#"""
const db=await new Promise((ok,no)=>{const r=indexedDB.open('native-owned');r.onsuccess=()=>ok(r.result);r.onerror=()=>no(r.error);});
const result=await new Promise((ok,no)=>{const t=db.transaction('nested','readwrite');const r=t.objectStore('nested').add({label:'new'});let k;r.onsuccess=()=>{k=r.result;};t.oncomplete=()=>ok(k);t.onabort=()=>no(t.error);});db.close();return result;
"""#)
    #expect(next == 101)
  }

  @MainActor
  private final class SeedPage: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var waiting: CheckedContinuation<Void, any Error>?
    init(store: WKWebsiteDataStore) {
      let config = WKWebViewConfiguration()
      config.websiteDataStore = store
      view = WKWebView(frame: .zero, configuration: config)
      super.init()
      view.navigationDelegate = self
    }
    static func open(store: WKWebsiteDataStore, origin: String) async throws -> SeedPage {
      let page = SeedPage(store: store)
      let url = try #require(URL(string: origin + "/"))
      try await withCheckedThrowingContinuation { continuation in
        page.waiting = continuation
        page.view.loadSimulatedRequest(URLRequest(url: url), responseHTML: "<!doctype html><title></title>")
      }
      return page
    }
    func result(_ script: String) async throws -> Double? {
      try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? Double
    }
    func run(_ script: String) async throws { _ = try await result(script) }
    func close() {
      view.stopLoading()
      view.navigationDelegate = nil
      finish(CancellationError())
    }
    private func finish(_ error: (any Error)?) {
      guard let pending = waiting else { return }
      waiting = nil
      if let error { pending.resume(throwing: error) } else { pending.resume() }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { finish(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { finish(error) }
  }
}
