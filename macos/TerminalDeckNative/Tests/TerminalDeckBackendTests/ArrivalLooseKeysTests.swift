import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalLooseKeysTests")
struct ArrivalLooseKeysTests {
  private typealias Keys = BackendArrivalKeys
  private func path(_ names: [String]) throws -> PortablePath { try PortablePath(anchor: .home, segments: names) }
  private func paths(_ home: String = "/fixture/home") throws -> BackendArrivalPaths {
    try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: home)],
      inspect: { _ in .missing }, entries: { _ in [] })
  }
  private func record(_ names: [String], value: String = "synthetic-key", format: Keys.Format = .bytes) throws -> Keys.Record {
    let data = Data(value.utf8), file = try path(names)
    return Keys.Record(identity: .init(recordId: names.joined(separator: "-"), versionId: "fixture-version",
      parents: ["fixture-parent"], originDeviceId: "fixture-device", modifiedAt: 42),
      location: .init(file: file, format: format), sealed: .init(reference: "sealed-" + names.joined(separator: "-"),
        rawBytes: Int64(data.count), rawSha256: Keys.Disk.hash(data)), keyEpoch: 2)
  }
  private func discovery(_ locations: [Keys.Location], waiting: [Keys.Waiting] = []) -> Keys.Discovery {
    Keys.Discovery(locations: locations, waiting: waiting, excluded: 0)
  }
  private func capturePorts(_ known: [Keys.Record], fail: String? = nil,
    admission: Keys.Admission = .active) -> Keys.CapturePorts {
    .init(disposition: { _ in admission }, seal: { location in
      if location.file.segments.last == fail { throw CloudFailure.secretsLocked }
      guard let record = known.first(where: { $0.location.file == location.file }) else { throw Keys.Failure.invalidRecord }
      return record.sealed
    }, identity: { location, _ in
      guard let record = known.first(where: { $0.location.file == location.file }) else { throw Keys.Failure.invalidRecord }
      return record.identity
    })
  }
  private actor Keeper {
    var retained: [String] = []
    var commits: [String] = []
    func retain(_ id: String) { retained.append(id) }
    func commit(_ id: String) { commits.append(id) }
    func counts() -> (Int, Int) { (retained.count, commits.count) }
  }

  @Test func automaticMetadataDiscoveryAndCaptureOf153FilesHasNoSmallLegacyCap() async throws {
    let files = try (0..<153).map { try record(["unusual credential folder", "key-\($0).pem"]) }
    let map = Dictionary(uniqueKeysWithValues: files.map { ($0.location.file.segments.last ?? "", $0) })
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in
      if local == "/fixture/home" || local == "/fixture/home/unusual credential folder" { return .directory }
      return .file
    }, children: { local in
      local == "/fixture/home" ? ["unusual credential folder"] : Array(map.keys)
    }, configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { _ in false })
    let found = try Keys.discoverLocations(ports: port)
    #expect(found.complete)
    #expect(found.locations.count == 153)
    let snapshot = await Keys.capture(found, known: [], keyEpoch: 2, ports: capturePorts(files))
    #expect(snapshot.complete)
    #expect(snapshot.records.count == 153)
    #expect(snapshot.records.allSatisfy { $0.storageClass == .secrets && $0.permissions == 0o600 })
    #expect(Set(snapshot.records.map(\.identity.recordId)).count == 153)
  }

  @Test func rotatingProviderTokenAndDeviceIdentityAreExcludedBeforeReading() throws {
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in
      if local == "/fixture/home" || local == "/fixture/home/.codex" { return .directory }
      return .file
    }, children: { local in
      local == "/fixture/home" ? [".codex", "device-identity", ".token"] : ["auth.json"]
    }, configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { $0.segments.contains("device-identity") })
    let found = try Keys.discoverLocations(ports: port, references: ["/fixture/home/.codex/auth.json"])
    #expect(found.locations.map(\.file.segments) == [[".token"]])
    #expect(found.excluded >= 2)
    #expect(found.complete)
  }

  /// fix12: a git checkout whose name only holds the word "keys" (a worktree "td-keys-lane") is code: its source files are
  /// not key files, its own .pem still is. A folder without .git named by the word, and one named exactly "keys", keep
  /// every file as before; the project-folder claim says the same.
  @Test func aCheckoutNamedLikeKeysIsCodeButRealKeyFoldersStay() throws {
    let tree: [String: [String]] = [
      "/fixture/home": ["td-keys-lane", "api-keys", "keys"],
      "/fixture/home/td-keys-lane": [".git", "Sources", "server.pem"],
      "/fixture/home/td-keys-lane/Sources": ["Main.swift", "Keys.swift"],
      "/fixture/home/api-keys": ["token.txt"],
      "/fixture/home/keys": [".git", "notes.txt"]]
    let files: Set<String> = ["/fixture/home/td-keys-lane/.git", "/fixture/home/td-keys-lane/server.pem",
      "/fixture/home/td-keys-lane/Sources/Main.swift", "/fixture/home/td-keys-lane/Sources/Keys.swift",
      "/fixture/home/api-keys/token.txt", "/fixture/home/keys/.git", "/fixture/home/keys/notes.txt"]
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in
      tree[local] != nil ? .directory : (files.contains(local) ? .file : .missing)
    }, children: { tree[$0] ?? [] }, configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { _ in false })
    let found = Set(try Keys.discoverLocations(ports: port).locations.map { $0.file.segments.joined(separator: "/") })
    // Keys.swift still counts by its OWN name (the rule for a name with the word "keys" is unchanged); Main.swift is code.
    #expect(found == ["td-keys-lane/server.pem", "td-keys-lane/Sources/Keys.swift", "api-keys/token.txt", "keys/notes.txt"])
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix12-keys-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("td-keys-lane/Sources"), withIntermediateDirectories: true)
    try Data("gitdir: elsewhere".utf8).write(to: root.appendingPathComponent("td-keys-lane/.git"))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("api-keys"), withIntermediateDirectories: true)
    #expect(!Keys.keyFilesClaim(relative: "td-keys-lane/Sources/Main.swift", root: root))
    #expect(Keys.keyFilesClaim(relative: "td-keys-lane/server.pem", root: root))
    #expect(Keys.keyFilesClaim(relative: "api-keys/token.txt", root: root))
    #expect(Keys.keyFilesClaim(relative: "keys/notes.txt", root: root))
  }

  /// fix12 leave-out: which saved key files counted only by a checkout's folder word. Source code in a "td-keys-lane"
  /// checkout: yes. Its server.pem, its .env and a Keys.swift (own names): no. A file under "api-keys" (no .git) or
  /// under "keys" (an exact key folder): no.
  @Test func countsOnlyByCheckoutWordNamesTheFalseOnes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix12-leave-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for folder in ["td-keys-lane/Sources", "api-keys", "keys"] {
      try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
    }
    try Data("gitdir: elsewhere".utf8).write(to: root.appendingPathComponent("td-keys-lane/.git"))
    try Data("gitdir: elsewhere".utf8).write(to: root.appendingPathComponent("keys/.git"))
    func only(_ relative: String) throws -> Bool {
      Keys.countsOnlyByCheckoutWord(try PortablePath(anchor: .home, segments: relative.split(separator: "/").map(String.init)), base: root.path)
    }
    #expect(try only("td-keys-lane/Sources/Main.swift"))
    #expect(try only("td-keys-lane/README.md"))
    #expect(try !only("td-keys-lane/server.pem"))
    #expect(try !only("td-keys-lane/.env"))
    #expect(try !only("td-keys-lane/Sources/Keys.swift"))
    #expect(try !only("api-keys/token.txt"))
    #expect(try !only("keys/notes.txt"))
  }

  /// fix12b: the account's outbox port carries the leave-out to the engine it wraps (0.23.7.14: the wiring asked for the
  /// engine itself, found the port, and the step returned without a line).
  @Test func theAccountOutboxPortCarriesTheLeaveOut() async throws {
    actor Engine: CloudOutboxPort {
      var asked: [(String, [Bool])] = []
      func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt { throw CloudFailure.unavailable }
      func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unavailable }
      func flush() async throws -> [CloudReceipt] { [] }
      func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
      func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unavailable }
      func register(adapter: any CloudDomainAdapter) async throws {}
      func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
      func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
      func pull() async throws -> [CloudImportReceipt] { [] }
      func setPaused(_ paused: Bool) async throws {}
      func holdForStartup() async throws {}
      func leaveOutQueued(domain: String, where leftOut: @escaping @Sendable (String) -> Bool) async throws -> Int {
        let source = String(repeating: "a", count: 64), pem = String(repeating: "b", count: 64)
        let answers = [source, source + "/part/3", pem, pem + "/part/0"].map(leftOut)
        asked.append((domain, answers))
        return answers.filter { $0 }.count
      }
      func calls() -> [(String, [Bool])] { asked }
    }
    let engine = Engine()
    let port = BackendCloudAccountOutboxFactory(make: { engine })
    let left = try await port.leaveOutQueued(domain: "project", where: CloudSyncEngine.filesAndTheirParts([String(repeating: "a", count: 64)]))
    #expect(left == 2, "the checkout file and its part; the .pem and its part stay")
    let calls = await engine.calls()
    #expect(calls.count == 1 && calls[0].0 == "project" && calls[0].1 == [true, true, false, false])
  }

  @Test func metadataWalkSkipsBuildCachesAndBin() throws {
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in
      local == "/fixture/home" ? .directory : .file
    }, children: { _ in ["node_modules", ".build", "Caches", "sealed-bin", "loose.p8"] },
      configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { _ in false })
    let found = try Keys.discoverLocations(ports: port)
    #expect(found.locations.map(\.file.segments) == [["loose.p8"]])
    #expect(found.excluded == 4)
  }

  @Test func explicitSettingsAndFileUseReferenceIsAutomaticallyPortableEvenWithoutKeyExtension() throws {
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in
      local == "/fixture/home" ? .directory : .file
    }, children: { _ in ["unusual-secret"] }, configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { _ in false })
    let found = try Keys.discoverLocations(ports: port, references: ["/fixture/home/unusual-secret"])
    #expect(found.locations.map(\.file.segments) == [["unusual-secret"]])
  }

  @Test func sshIncludeGlobAndSpacedIdentityFileDiscoverAutomaticallyWithoutExecutingSSH() throws {
    let config = Data("Include conf.d/*.conf\nHost work\n IdentityFile \"~/private keys/active\"\n".utf8)
    let included = Data("Host other\n IdentityFile ~/secondary.pem\n".utf8)
    let tree: [String: [String]] = [
      "/fixture/home": [".ssh", "private keys", "secondary.pem"],
      "/fixture/home/.ssh": ["config", "conf.d"],
      "/fixture/home/.ssh/conf.d": ["one.conf"],
      "/fixture/home/private keys": ["active"]
    ]
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { tree[$0] == nil ? .file : .directory },
      children: { tree[$0] ?? [] }, configuration: { $0.hasSuffix("/config") ? config : included }, excluded: { _ in false })
    let found = try Keys.discoverLocations(ports: port)
    #expect(found.complete)
    #expect(found.locations.contains { $0.file.segments == ["private keys", "active"] })
    #expect(found.locations.contains { $0.file.segments == [".ssh", "conf.d", "one.conf"] && $0.format == .ssh })
    #expect(found.locations.contains { $0.file.segments == ["secondary.pem"] })
  }

  @Test func unreadableCandidateIsWaitingAndPreservesKnownPublishedRecord() async throws {
    let old = try record(["credentials", "blocked.pem"])
    let found = discovery([], waiting: [.init(file: old.location.file, reason: .unreadable)])
    let snapshot = await Keys.capture(found, known: [old], keyEpoch: 2, ports: capturePorts([old]))
    #expect(!snapshot.complete)
    #expect(snapshot.records == [old])
    #expect(snapshot.waiting.count == 1)
  }

  @Test func sealFailureIsLockedAndOtherKeysAreStillCaptured() async throws {
    let first = try record(["keys", "first.pem"]), second = try record(["keys", "second.pem"])
    let snapshot = await Keys.capture(discovery([first.location, second.location]), known: [first], keyEpoch: 2,
      ports: capturePorts([first, second], fail: "first.pem"))
    #expect(snapshot.records.count == 2)
    #expect(snapshot.waiting.map(\.reason) == [.locked])
    #expect(!snapshot.complete)
  }

  @Test func handDeletedLocalAndSyncOffDoNotReadOrRepublishNewVersion() async throws {
    let old = try record(["keys", "old.pem"])
    let ports = Keys.CapturePorts(disposition: { _ in .keepPublished }, seal: { _ in throw Keys.Failure.invalidRecord },
      identity: { _, _ in throw Keys.Failure.invalidRecord })
    let snapshot = await Keys.capture(discovery([old.location]), known: [old], keyEpoch: 2, ports: ports)
    #expect(snapshot.records == [old])
    #expect(snapshot.complete)
  }

  @Test func cloudOnlyOrBinWithheldLocalBytesCannotShortenKnownCatalogWithoutIntent() async throws {
    let old = try record(["keys", "old.pem"])
    let snapshot = await Keys.capture(discovery([old.location]), known: [old], keyEpoch: 2,
      ports: capturePorts([old], admission: .withheld))
    #expect(snapshot.records == [old])
    let empty = await Keys.capture(discovery([old.location]), known: [], keyEpoch: 2,
      ports: capturePorts([old], admission: .withheld))
    #expect(empty.records.isEmpty)
    #expect(snapshot.complete)
  }

  @Test func missingLocalFileAlonePreservesKnownEntryIdentityParentsAndStamp() async throws {
    let old = try record(["keys", "old.pem"])
    let snapshot = await Keys.capture(discovery([]), known: [old], keyEpoch: 2, ports: capturePorts([old]))
    #expect(snapshot.records == [old])
    #expect(snapshot.records.first?.identity.parents == ["fixture-parent"])
    #expect(snapshot.records.first?.identity.modifiedAt == 42)
  }

  @Test func partialPlacementFailureRetainsEveryIncomingVersionAndContinues() async throws {
    let records = try [record(["keys", "one.pem"]), record(["keys", "two.pem"])]
    let keeper = Keeper()
    let results = await Keys.place(records, ports: .init(paths: try paths(), disposition: { _ in .required },
      retain: { await keeper.retain($0.identity.recordId) }, commit: { record, _ in
        if record.location.file.segments.last == "one.pem" { throw Keys.Failure.io }
        await keeper.commit(record.identity.recordId); return .applied
      }))
    #expect(results.map(\.outcome) == [.waiting, .applied])
    let counts = await keeper.counts()
    #expect(counts.0 == 2 && counts.1 == 1)
  }

  @Test func lockedPlacementIsWaitingRatherThanSuccess() async throws {
    let result = await Keys.place([try record(["key.pem"])], ports: .init(paths: try paths(), disposition: { _ in .required },
      retain: { _ in throw CloudFailure.secretsLocked }, commit: { _, _ in .applied }))
    #expect(result.first?.outcome == .waiting)
    #expect(result.first?.reason == .locked)
  }

  @Test func localAbsenceChoicesSuppressEveryWriteAndRestoreUsesSealedDestination() async throws {
    let keeper = Keeper(), key = try record(["private keys", "one.pem"])
    let states: [Keys.LocalState] = [.notOnThisDevice, .onlyOnThisDevice, .syncOff]
    for state in states {
      let results = await Keys.place([key], ports: .init(paths: try paths("/destination/person"), disposition: { _ in state },
        retain: { await keeper.retain($0.identity.recordId) }, commit: { _, _ in .applied }))
      #expect(results.first?.outcome == .suppressed)
    }
    let counts = await keeper.counts()
    #expect(counts.0 == 0)
    let result = await Keys.place([key], ports: .init(paths: try paths("/destination/person"), disposition: { _ in .required },
      retain: { await keeper.retain($0.identity.recordId) }, commit: { _, destination in
        #expect(destination == "/destination/person/private keys/one.pem"); return .applied
      }))
    #expect(result.first?.outcome == .applied)
  }

  @Test func safeSSHBlockMergeProjectsSpacedIdentityFileAndPreservesLocalBytes() throws {
    let source = try paths("/source/person"), destination = try paths("/destination/person")
    let incoming = try BackendArrivalSSH.capture(Data("Host new-host\n HostName new.example\n IdentityFile \"/source/person/private keys/id\"\n".utf8),
      paths: source, relativeTo: "/source/person/.ssh")
    let old = Data("# own comment\nHost old-host\n  User own\n".utf8)
    let merged = try BackendArrivalSSH.merge(existing: old, incoming: incoming, paths: destination, relativeTo: "/destination/person/.ssh")
    #expect(merged.bytes.starts(with: old))
    #expect(merged.added == 1 && merged.conflicts.isEmpty)
    #expect(String(decoding: merged.bytes, as: UTF8.self).contains("identityfile \"/destination/person/private keys/id\""))
    #expect(!String(decoding: merged.bytes, as: UTF8.self).contains("/source/person"))
    let replay = try BackendArrivalSSH.merge(existing: merged.bytes, incoming: incoming, paths: destination, relativeTo: "/destination/person/.ssh")
    #expect(replay.added == 0 && replay.bytes == merged.bytes)
  }

  @Test func sshCaptureBindsPortableLogicalMetadataToTheSealedOriginalHash() async throws {
    let source = try paths("/source/person"), key = try record([".ssh", "config"],
      value: "Host work\n IdentityFile \"/source/person/private keys/id\"\n", format: .ssh)
    let text = Data("Host work\n IdentityFile \"/source/person/private keys/id\"\n".utf8)
    let configuration = try BackendArrivalSSH.capture(text, paths: source, relativeTo: "/source/person/.ssh")
    let ports = Keys.CapturePorts(disposition: { _ in .active }, seal: { _ in key.sealed }, identity: { _, _ in key.identity },
      ssh: { _ in .init(configuration: configuration, rawSha256: Keys.Disk.hash(text)) })
    let snapshot = await Keys.capture(discovery([key.location]), known: [], keyEpoch: 2, ports: ports)
    #expect(snapshot.complete)
    #expect(snapshot.records.first?.ssh?.references == [try path(["private keys", "id"])])
    let changed = Keys.CapturePorts(disposition: { _ in .active }, seal: { _ in key.sealed }, identity: { _, _ in key.identity },
      ssh: { _ in .init(configuration: configuration, rawSha256: String(repeating: "0", count: 64)) })
    let refused = await Keys.capture(discovery([key.location]), known: [], keyEpoch: 2, ports: changed)
    #expect(!refused.complete && refused.records.isEmpty)
  }

  @Test func decodedSafetyFlagCannotActivateUntypedIdentityPath() throws {
    let directive = BackendArrivalSSH.Directive(name: "identityfile", values: ["/unmapped/private-key"], paths: [])
    let block = BackendArrivalSSH.Block(hosts: ["safe-name"], directives: [directive], safeToActivate: true)
    let configuration = BackendArrivalSSH.Configuration(blocks: [block], references: [], complete: true)
    #expect(throws: (any Error).self) {
      try BackendArrivalSSH.merge(existing: Data(), incoming: configuration, paths: paths(), relativeTo: "/fixture/home/.ssh")
    }
  }

  @Test func conflictingSSHHostAndExecutableDirectivesStayAsVersions() throws {
    let port = try paths()
    let old = Data("Host same\n User own\n".utf8)
    for text in ["Host same\n User other\n", "Host other\n ProxyCommand touch /never-run\n", "Host *\n User wildcard\n"] {
      let incoming = try BackendArrivalSSH.capture(Data(text.utf8), paths: port, relativeTo: "/fixture/home/.ssh")
      let merged = try BackendArrivalSSH.merge(existing: old, incoming: incoming, paths: port, relativeTo: "/fixture/home/.ssh")
      #expect(merged.bytes == old)
      #expect(merged.conflicts.count == 1)
    }
  }

  @Test func existingGlobalOrWildcardDefaultsPreventUnsafePrecedenceChange() throws {
    let port = try paths()
    let incoming = try BackendArrivalSSH.capture(Data("Host specific\n User incoming\n".utf8), paths: port, relativeTo: "/fixture/home/.ssh")
    for text in ["User own\n", "Host *\n User own\n", "Match exec unsafe-command\n User own\n"] {
      let old = Data(text.utf8)
      let merged = try BackendArrivalSSH.merge(existing: old, incoming: incoming, paths: port, relativeTo: "/fixture/home/.ssh")
      #expect(merged.bytes == old && merged.conflicts.count == 1)
    }
  }

  @Test func knownHostLogicalUnionRetainsDifferentKeysWithoutConnectingOrTrusting() throws {
    let first = "host ssh-ed25519 AQID original comment\n"
    let incoming = "host ssh-ed25519 AQID other comment\nhost ssh-ed25519 BAUG\n"
    let merged = try BackendArrivalSSH.mergeKnownHosts(existing: Data(first.utf8), incoming: Data(incoming.utf8))
    #expect(String(decoding: merged, as: UTF8.self) == first + "host ssh-ed25519 BAUG\n")
    #expect(try BackendArrivalSSH.mergeKnownHosts(existing: merged, incoming: Data(incoming.utf8)) == merged)
  }

  @Test func unresolvedSSHInterpolationIsInertAndMalformedQuotesFail() throws {
    let configuration = try BackendArrivalSSH.capture(Data("Host work\n IdentityFile %d/key\n".utf8), paths: paths(), relativeTo: "/fixture/home/.ssh")
    #expect(!configuration.complete)
    #expect(configuration.blocks.first?.safeToActivate == false)
    #expect(throws: (any Error).self) { try BackendArrivalSSH.words("IdentityFile \"unfinished") }
  }

  private func scratch(_ work: (URL) throws -> Void) throws {
    // A physical package path avoids macOS's /var alias and never uses real home/provider roots.
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let root = package.appendingPathComponent(".arrival-keys-test-" + UUID().uuidString.lowercased(), isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    try work(root)
  }

  @Test func atomicScratchRestoreUses0700And0600AndDifferingKeyIsRetainedVersion() throws {
    try scratch { root in
      let file = root.appendingPathComponent("private keys/id.pem")
      let bytes = Data("synthetic-first".utf8)
      let expected = Keys.Sealed(reference: "sealed", rawBytes: Int64(bytes.count), rawSha256: Keys.Disk.hash(bytes))
      #expect(try Keys.Disk.add(bytes, to: file.path, expected: expected) == .applied)
      #expect(try Keys.Disk.add(bytes, to: file.path, expected: expected) == .alreadyPresent)
      let other = Data("synthetic-other".utf8)
      #expect(try Keys.Disk.add(other, to: file.path, expected: .init(reference: "other", rawBytes: Int64(other.count), rawSha256: Keys.Disk.hash(other))) == .keptVersion)
      #expect(try Keys.Disk.read(file.path) == bytes)
      let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
      let directoryMode = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
      #expect(fileMode?.intValue == 0o600)
      #expect(directoryMode?.intValue == 0o700)
    }
  }

  @Test func differingKeyIsDurablyKeptBeforeNoClobberPlacement() async throws {
    let keeper = Keeper(), key = try record(["keys", "id.pem"])
    let results = await Keys.place([key], ports: .init(paths: try paths(), disposition: { _ in .required },
      retain: { await keeper.retain($0.identity.recordId) }, commit: { _, _ in
        let counts = await keeper.counts(); #expect(counts.0 == 1); return .keptVersion
      }))
    #expect(results.first?.outcome == .keptVersion)
  }

  @Test func scratchHashMismatchWritesNothingAndSymlinkParentIsRejected() throws {
    try scratch { root in
      let bytes = Data("synthetic".utf8), target = root.appendingPathComponent("target")
      let bad = Keys.Sealed(reference: "bad", rawBytes: Int64(bytes.count), rawSha256: String(repeating: "0", count: 64))
      #expect(throws: (any Error).self) { try Keys.Disk.add(bytes, to: target.path, expected: bad) }
      #expect(!FileManager.default.fileExists(atPath: target.path))
      let link = root.appendingPathComponent("link")
      try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
      #expect(throws: (any Error).self) {
        try Keys.Disk.add(bytes, to: link.appendingPathComponent("escaped.pem").path,
          expected: .init(reference: "sealed", rawBytes: Int64(bytes.count), rawSha256: Keys.Disk.hash(bytes)))
      }
      #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escaped.pem").path))
    }
  }

  @Test func scratchConfigurationReplaceChecksExpectedBytesAndKeepsConcurrentEdit() throws {
    try scratch { root in
      let file = root.appendingPathComponent("config"), old = Data("Host old\n User own\n".utf8)
      _ = try Keys.Disk.add(old, to: file.path, expected: .init(reference: "sealed", rawBytes: Int64(old.count), rawSha256: Keys.Disk.hash(old)))
      let merged = old + Data("Host new\n User incoming\n".utf8)
      try Keys.Disk.replaceConfiguration(merged, at: file.path, expecting: old)
      #expect(try Keys.Disk.read(file.path) == merged)
      #expect(throws: (any Error).self) { try Keys.Disk.replaceConfiguration(old, at: file.path, expecting: old) }
      #expect(try Keys.Disk.read(file.path) == merged)
    }
  }

  @Test func keychainCandidateIsDelegatedToLogicalOwnerAndNeverReadByDiscovery() throws {
    let port = Keys.DiscoveryPorts(paths: try paths(), node: { local in local == "/fixture/home" ? .directory : .file },
      children: { _ in ["archive.keychain-db"] }, configuration: { _ in throw Keys.Failure.invalidRecord }, excluded: { _ in false })
    let found = try Keys.discoverLocations(ports: port)
    #expect(found.locations.first?.format == .managedKeychain)
    #expect(found.complete)
  }
}
