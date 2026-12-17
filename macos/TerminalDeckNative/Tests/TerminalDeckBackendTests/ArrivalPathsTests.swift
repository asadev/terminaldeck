import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalPathsTests")
struct ArrivalPathsTests {
  private let project = "project-fixture"
  private let root = "10000000-0000-4000-8000-000000000001"

  private func path(_ segments: [String] = []) throws -> PortablePath {
    try .init(anchor: .project, projectId: project, rootId: root, segments: segments)
  }
  private func port(home: String = "/Users/riley", deck: String = "/Users/riley/Terminal Deck", projectRoot: String = "/Users/riley/Terminal Deck/Projects/Moss Lab",
                    windows: Bool = false, aliases: [String] = [], entries: @escaping @Sendable (String) throws -> [String] = { _ in [] },
                    inspect: @escaping @Sendable (String) throws -> BackendArrivalPaths.Node = { _ in .missing }) throws -> BackendArrivalPaths {
    try .init(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: home),
      .init(identity: PortablePath(anchor: .deck), localPath: deck),
      .init(identity: path(), localPath: projectRoot, legacyAliases: aliases)
    ], platform: windows ? .windows : .posix, inspect: inspect, entries: entries,
       tool: { reference in
      guard reference.toolId == "python3" else { throw ArrivalPathFailure.missingTool }
      return windows ? "C:\\Tools\\python3.exe" : "/fixture/tools/python3"
    })
  }

  @Test func sourceMacToDestinationMacToWindowsUsesStableIdentityAndLongestAnchor() throws {
    let source = try port(home: "/Users/quinnx", deck: "/Users/quinnx/Terminal Deck", projectRoot: "/Users/quinnx/Moss Lab")
    let portable = try source.export("/Users/quinnx/Moss Lab/.claude/hooks/guard.py")
    #expect(try portable == path([".claude", "hooks", "guard.py"]))
    #expect(try port().project(portable) == "/Users/riley/Terminal Deck/Projects/Moss Lab/.claude/hooks/guard.py")
    let windows = try port(home: "C:\\Users\\Jules", deck: "C:\\Users\\Jules\\Terminal Deck", projectRoot: "D:\\Work\\Moss Lab", windows: true)
    #expect(try windows.project(portable) == "D:\\Work\\Moss Lab\\.claude\\hooks\\guard.py")
    #expect(try windows.export("d:\\Work\\Moss Lab\\.claude\\hooks\\guard.py") == portable)
    #expect(try port().export("/Users/riley/Terminal Deck/Projects/Moss Lab/file") == path(["file"]))
    #expect(try port().export("/Users/riley/Terminal Deck/file").anchor == .deck)
  }

  @Test func projectAnchorMatchesWholePathPartsAndSiblingFallsBackToHome() throws {
    let source = try port(home: "/Users/quinnx", deck: "/Users/quinnx/Terminal Deck", projectRoot: "/Users/quinnx/Moss Lab")
    let sibling = try source.export("/Users/quinnx/Moss Labeloper/file")
    // The home anchor covers this sibling, but the similarly named project does not.
    #expect(try sibling == PortablePath(anchor: .home, segments: ["Moss Labeloper", "file"]))
    #expect(try port().project(sibling) == "/Users/riley/Moss Labeloper/file")
    let windows = try port(home: "C:\\Users\\Jules", deck: "C:\\Users\\Jules\\Terminal Deck", projectRoot: "D:\\Work\\Moss Lab", windows: true)
    #expect(try windows.project(sibling) == "C:\\Users\\Jules\\Moss Labeloper\\file")

    let projectOnly = try BackendArrivalPaths(anchors: [
      .init(identity: path(), localPath: "/Users/quinnx/Moss Lab")
    ])
    #expect(try projectOnly.export("/Users/quinnx/Moss Lab/file") == path(["file"]))
    #expect(throws: ArrivalPathFailure.unknownRoot) { try projectOnly.export("/Users/quinnx/Moss Labeloper/file") }
    #expect(throws: ArrivalPathFailure.unknownRoot) { try source.export("/Users/quinnxer/Moss Labeloper/file") }
  }

  @Test func spacesApostrophesAndUnicodePreserveSpellingAndArgv() throws {
    let destination = "/Users/riley/Terminal Deck/Projects/Jules's اُردُو"
    let paths = try port(projectRoot: destination)
    let invocation = try paths.invocation(.init(toolId: "python3", platformExecutable: "/Users/quinnx/stale/python3"),
                                          arguments: [.path(path([".claude", "hooks", "guard.py"])), .literal("$(touch nope); 'quoted' 🚀")])
    #expect(invocation.executable == "/fixture/tools/python3")
    #expect(invocation.arguments == [destination + "/.claude/hooks/guard.py", "$(touch nope); 'quoted' 🚀"])
    let command = try paths.shellCommand(invocation, syntax: .posixArgv)
    #expect(command.contains("Jules'\"'\"'s اُردُو"))
    #expect(command.contains("'$(touch nope); '"))
    #expect(try BackendArrivalPaths.quoteArgument("a'b", syntax: .posixArgv) == "'a'\"'\"'b'")
    #expect(try BackendArrivalPaths.quoteArgument("a'b", syntax: .powershellArgv) == "'a''b'")
    #expect(try paths.shellCommand(invocation, syntax: .powershellArgv).hasPrefix("& '"))
    #expect(throws: ArrivalPathFailure.invalidField) { try paths.invocation(.init(toolId: "python3"), arguments: [.literal("a\0b")]) }
  }

  @Test func onlyDeclaredLeavesChangeAndOriginalBytesStayAvailable() throws {
    let paths = try port()
    let prose = "Keep /Users/quinnx/Moss Lab unchanged in this note."
    let value = CloudValue(.object([.init("cwd", .string("/Users/quinnx/Moss Lab")), .init("message", .string(prose))]))
    let original = try CloudWire.canonical(value)
    let fields = [PathField(pointer: "/cwd", syntax: .json, path: try path())]
    let written = try paths.writeJSON(original: original, value: value, pathFields: fields)
    let expected = CloudValue(.object([.init("cwd", .string("/Users/riley/Terminal Deck/Projects/Moss Lab")), .init("message", .string(prose))]))
    #expect(try written.bytes == CloudWire.canonical(expected))
    #expect(written.original == original)
    #expect(try CloudWire.canonical(written.normalized).range(of: Data("${TD_PROJECT:".utf8)) != nil)
    #expect(throws: ArrivalPathFailure.invalidField) { try paths.fields(value, declarations: [.init(pointer: "/missing", syntax: .json, path: path())]) }
    #expect(throws: ArrivalPathFailure.invalidField) { try paths.fields(value, declarations: fields + fields) }
  }

  @Test func shellQuotingPrecedesJSONAndTypedWritersEscapeOnce() throws {
    let paths = try port(projectRoot: "/Users/riley/Jules's 資料 & <stuff>")
    let value = CloudValue(.object([.init("file", .string("old"))]))
    let field = PathField(pointer: "/file", syntax: .posixArgv, path: try path(["guard.py"]))
    let json = try paths.writeJSON(original: Data("original".utf8), value: value, pathFields: [field])
    let decoded = try JSONDecoder().decode([String: String].self, from: json.bytes)
    #expect(decoded["file"] == "'/Users/riley/Jules'\"'\"'s 資料 & <stuff>/guard.py'")
    let tomlSource = Data("file = \"old\" # keep me\ncount = 4\n".utf8)
    let toml = try paths.writeTOML(original: tomlSource, value: value, pathFields: [.init(pointer: "/file", syntax: .toml, path: path())],
                                    spans: [.init(pointer: "/file", bytes: 7..<12)])
    #expect(String(decoding: toml.bytes, as: UTF8.self) == "file = \"/Users/riley/Jules's 資料 & <stuff>\" # keep me\ncount = 4\n")
    let plist = try paths.writePlist(original: Data(), value: value, pathFields: [.init(pointer: "/file", syntax: .plist, path: path())])
    let object = try PropertyListSerialization.propertyList(from: plist.bytes, options: [], format: nil) as? [String: String]
    #expect(object?["file"] == "/Users/riley/Jules's 資料 & <stuff>")
    #expect(try paths.writeSSH(keyword: "IdentityFile", path: path(["key.pem"])) == "IdentityFile \"/Users/riley/Jules's 資料 & <stuff>/key.pem\"\n")
    #expect(throws: ArrivalPathFailure.invalidField) { try paths.writeSSH(keyword: "ProxyCommand", path: path()) }
    #expect(throws: ArrivalPathFailure.invalidField) { try BackendArrivalPaths.quoteArgument("/keys/%h", syntax: .ssh) }
  }

  @Test func aliasesAreLocalReadOnlyAndNeverEnterExportedWire() throws {
    let paths = try port(aliases: ["/Users/quinnx/Moss Lab"])
    #expect(throws: ArrivalPathFailure.unknownRoot) { try paths.export("/Users/quinnx/Moss Lab/key.pem") }
    let legacy = try paths.export("/Users/quinnx/Moss Lab/key.pem", legacy: true)
    #expect(try legacy == path(["key.pem"]))
    let bytes = try CloudWire.canonical(legacy)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("quinnx"))
    #expect(!String(decoding: bytes, as: UTF8.self).contains("aliases"))
  }

  @Test func malformedAndTraversalRecordsRemainInertWithOriginalBytes() throws {
    let paths = try port()
    for segment in ["..", ".", "/tmp", "C:\\escape", "a/b", "a\\b", "a\0b"] {
      #expect(throws: ArrivalPathFailure.invalidPath) { try path([segment]) }
    }
    let raw = Data("{\"anchor\":\"home\",\"segments\":[\"..\",\"secret\"]}".utf8)
    guard case .retained(let kept, .invalidPath, nil) = try paths.projectRecord(raw) else { Issue.record("Traversal was not retained"); return }
    #expect(kept == raw)
    #expect(throws: ArrivalPathFailure.invalidPath) { try PortablePath(anchor: .home, projectId: "foreign") }
    #expect(throws: ArrivalPathFailure.invalidPath) { try PortablePath(anchor: .project) }
    #expect(throws: ArrivalPathFailure.invalidPath) { try paths.export("/Users/riley/a/../secret") }
  }

  @Test func caseAndWindowsReservedConflictsGetSafeSiblingAndKeepRecord() throws {
    let parent = "/Users/riley/Terminal Deck/Projects/Moss Lab"
    let paths = try port(entries: { $0 == parent ? ["Readme.md"] : [] })
    let raw = try CloudWire.canonical(path(["README.md"]))
    guard case .retained(let original, .caseConflict, let sibling) = try paths.projectRecord(raw) else { Issue.record("Case conflict lost"); return }
    #expect(original == raw)
    #expect(sibling?.hasPrefix(parent + "/td-arrival-") == true)
    let windows = try port(home: "C:\\Users\\Jules", deck: "C:\\Users\\Jules\\Terminal Deck", projectRoot: "C:\\Projects\\Moss Lab", windows: true)
    for name in ["NUL", "con.txt", "file.", "file ", "COM1", "a?b"] {
      guard case .retained(_, .reservedName, let safe) = try windows.projection(path([name])) else { Issue.record("Reserved name lost"); continue }
      #expect(safe?.hasPrefix("C:\\Projects\\Moss Lab\\td-arrival-") == true)
    }
  }

  @Test func symlinkParentsAndEscapingLinksNeverBecomePlacementAuthority() throws {
    let parent = "/Users/riley/Terminal Deck/Projects/Moss Lab"
    let paths = try port(inspect: { $0 == parent + "/linked" ? .symbolicLink : .missing })
    #expect(try paths.projection(path(["linked", "key"])) == .retained(path: path(["linked", "key"]), reason: .unsafeParent, safeSibling: nil))
    #expect(throws: ArrivalPathFailure.unsafeParent) { try paths.project(path(["linked", "key"])) }
    #expect(try paths.relativeLink(from: path(["folder", "link"]), to: path(["keys", "one"])) == .ready("../keys/one"))
    let other = try PortablePath(anchor: .home, segments: ["secret"])
    #expect(try paths.relativeLink(from: path(["link"]), to: other) == .retained(path: other, reason: .escapingLink, safeSibling: nil))
  }

  @Test func actualScratchSymlinkIsRefusedWithoutFollowingIt() throws {
    let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent("ArrivalPaths-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let inside = scratch.appendingPathComponent("root"), outside = scratch.appendingPathComponent("outside")
    try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: inside.appendingPathComponent("escape"), withDestinationURL: outside)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: path(), localPath: inside.path)])
    #expect(throws: ArrivalPathFailure.unsafeParent) { try paths.project(path(["escape", "key.pem"])) }
    try FileManager.default.createDirectory(at: outside.appendingPathComponent("nested"), withIntermediateDirectories: true)
    let underLink = try BackendArrivalPaths(anchors: [.init(identity: path(), localPath: inside.appendingPathComponent("escape/nested").path)])
    #expect(throws: ArrivalPathFailure.unsafeParent) { try underLink.project(path(["key.pem"])) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["nested"])
  }

  @Test func templateRoundTripsAndAmbiguousRootsStayUnknown() throws {
    let portable = try path(["Jules's 資料", "guard.py"])
    #expect(try PortablePath(template: portable.template) == portable)
    #expect(try PortablePath(template: "${TD_HOME}/.ssh").anchor == .home)
    #expect(throws: ArrivalPathFailure.invalidPath) { try PortablePath(template: "${TD_HOME}/../key") }
    let first = try BackendArrivalPaths.Anchor(identity: path(), localPath: "/fixture/same")
    let second = try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: "/fixture/same")
    let paths = try BackendArrivalPaths(anchors: [first, second], inspect: { _ in .missing }, entries: { _ in [] })
    #expect(throws: ArrivalPathFailure.ambiguousRoot) { try paths.export("/fixture/same/file") }
  }

  @Test func externalRootCatalogueIsInjectedAndExportsOnlyItsIdentity() throws {
    let identity = try path()
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: "/fixture/home")],
                                        inspect: { _ in .missing }, entries: { _ in [] }, catalogueExternal: { source in
      #expect(source == "/external/data/key.pem")
      return try .init(identity: identity, localPath: "/external/data")
    })
    #expect(try paths.export("/external/data/key.pem") == path(["key.pem"]))
  }

  @Test func wireShapesAreExactAndInvalidArgUnionIsRejected() throws {
    #expect(try CloudWire.canonical(PortableArg.literal("hello")) == Data("{\"literal\":\"hello\"}".utf8))
    let portable = try path(["file"])
    #expect(throws: ArrivalPathFailure.invalidField) { try CloudWire.canonical(ToolRef(toolId: "python3", platformExecutable: "/Users/quinnx/bin/python3")) }
    let arg = PortableArg.path(portable)
    #expect(try JSONDecoder().decode(PortableArg.self, from: CloudWire.canonical(arg)) == arg)
    #expect(throws: ArrivalPathFailure.invalidField) { try JSONDecoder().decode(PortableArg.self, from: Data("{\"literal\":\"x\",\"path\":{}}".utf8)) }
  }

  @Test func pathPublisherKeepsAbsolutePathsLocalIncludingRetryAndImport() async throws {
    let f = try CloudBrainPathsTests.Fixture()
    defer { try? FileManager.default.removeItem(at: f.base) }
    let first = try f.port(device: f.firstDevice, file: "first.json")
    let location = f.projects.appendingPathComponent("Jules's 資料")
    try f.restore(location.path)
    await f.outbox.failNext()
    await #expect(throws: CloudFailure.unavailable) { try await first.publishLocal(projectId: project, rootId: root, path: location.path) }
    let map = try await first.publishLocal(projectId: project, rootId: root, path: location.path)
    #expect(map.localAbsolutePath == location.path)
    let operations = try await first.retainedOperations()
    #expect(operations.count == 1)
    let op = try #require(operations.first)
    let wire = String(decoding: try CloudWire.canonical(op.payload), as: UTF8.self)
    #expect(!wire.contains(location.path))
    #expect(!wire.contains("aliases"))
    #expect(!wire.contains("canonicalPath"))
    #expect(try JSONDecoder().decode(ArrivalPathRecord.self, from: CloudWire.canonical(op.payload)).path == path())
    let second = try f.port(device: f.secondDevice, file: "second.json")
    #expect(try await second.importMaps(operations).verified)
    #expect(try await second.map(projectId: project, rootId: root, deviceId: f.firstDevice) == nil)
    #expect(try await second.retainedOperations() == operations)
    #expect(try await first.publishLocal(projectId: project, rootId: root, path: location.path) == map)
    #expect(await f.outbox.operations.count == 1)
    let plan = try await first.planMapping(projectId: project, rootId: UUID().uuidString, destination: f.projects.appendingPathComponent("verified-arrival").path)
    try f.restore(plan.destination)
    _ = try await first.commitMapping(planDigest: plan.digest, receipt: f.receipt)
    let committed = try await first.retainedOperations()
    #expect(committed.count == 2)
    for operation in committed {
      let text = String(decoding: try CloudWire.canonical(operation.payload), as: UTF8.self)
      #expect(!text.contains("localAbsolutePath"))
      #expect(!text.contains("aliases"))
    }
    await #expect(throws: ArrivalPathFailure.invalidPath) {
      try await first.planMapping(projectId: project, rootId: root, destination: f.projects.path + "/../escape")
    }
  }

  @Test func legacyMapImportsRemainReadableThroughIdentityAliases() async throws {
    let f = try CloudBrainPathsTests.Fixture()
    defer { try? FileManager.default.removeItem(at: f.base) }
    let port = try f.port(device: f.secondDevice, file: "local.json")
    let target = f.projects.appendingPathComponent("here")
    try f.restore(target.path)
    _ = try await port.publishLocal(projectId: project, rootId: root, path: target.path)
    let map = CloudPathMap(v: 1, deviceId: f.firstDevice, projectId: project, rootId: root, logicalRoot: "project/fixture", localAbsolutePath: "/Users/quinnx/Moss Lab", canonicalPath: "/Users/quinnx/Moss Lab", aliases: ["/Users/quinnx/old"], providerHomes: [:], updatedAt: 1)
    let payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(map))
    let id = UUID().uuidString.lowercased()
    let op = CloudOperation(v: 1, opId: id, originDevice: f.firstDevice, domain: "machines/paths", entityId: UUID().uuidString, revision: id, parents: [], kind: .put, projectId: project, rootId: root, source: .init(sourceId: "fixture", recordId: "fixture"), createdAt: 1, payload: payload, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload)))
    #expect(try await port.importMaps([op]).verified)
    let aliases = try await port.legacyAnchors()
    let paths = try BackendArrivalPaths(anchors: aliases, inspect: { _ in .missing }, entries: { _ in [] })
    #expect(try paths.export("/Users/quinnx/old/key.pem", legacy: true) == path(["key.pem"]))
    #expect(await f.outbox.operations.count == 1)
  }

  @Test func defaultDestinationUsesOwnedProjectsAndFullIdentity() throws {
    let home = URL(fileURLWithPath: "/fixture/home")
    let destination = try BackendCloudBrainPaths.defaultDestination(projectName: "../Jules's 資料", rootId: root, home: home, developmentRoot: nil, occupied: { _ in false })
    #expect(destination.hasPrefix("/fixture/home/Terminal Deck/Projects/"))
    #expect(destination.hasSuffix(root))
    #expect(!destination.contains("/../"))
    let moved = try BackendCloudBrainPaths.defaultDestination(projectName: "Project", rootId: root, home: home, developmentRoot: nil, deckRoot: URL(fileURLWithPath: "/fixture/owned"), occupied: { _ in false })
    #expect(moved.hasPrefix("/fixture/owned/Projects/"))
    let sibling = try BackendCloudBrainPaths.defaultDestination(projectName: "../Jules's 資料", rootId: root, home: home, developmentRoot: nil, occupied: { $0 == destination })
    #expect(sibling == destination + "-2")
  }
}
