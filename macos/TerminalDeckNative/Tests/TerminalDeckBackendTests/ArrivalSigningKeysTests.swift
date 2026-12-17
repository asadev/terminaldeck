import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalSigningKeysTests")
struct ArrivalSigningKeysTests {
  private typealias Signing = BackendArrivalSigning
  private typealias Profiles = BackendArrivalProvisioning
  private typealias Keys = BackendArrivalKeys
  private struct Fixture: Sendable {
    let certificate = Data("synthetic certificate DER fixture".utf8)
    let archive = Data("synthetic PKCS12 archive fixture".utf8)
    let password = Data("synthetic archive password fixture".utf8)
    let record: Signing.Record
    init(kind: Signing.Kind = .signingIdentity) throws {
      let certificate = Data("synthetic certificate DER fixture".utf8)
      let bytes = kind == .signingIdentity ? Data("synthetic PKCS12 archive fixture".utf8) : certificate
      record = try Signing.Record(identity: .init(recordId: "signing-record", versionId: "signing-version",
        parents: ["signing-parent"], originDeviceId: "source-device", modifiedAt: 42),
        file: PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["keys", "signing.p12"]),
        kind: kind, sealed: Self.sealed(bytes, reference: "locked-asset"),
        password: kind == .signingIdentity ? Self.sealed(Data("synthetic archive password fixture".utf8), reference: "locked-password") : nil,
        certificateSha256: Signing.hash(certificate),
        certificateSha1: Insecure.SHA1.hash(data: certificate).map { String(format: "%02x", $0) }.joined(), keyEpoch: 2)
    }
    static func sealed(_ data: Data, reference: String) -> Signing.Sealed {
      .init(reference: reference, rawBytes: Int64(data.count), rawSha256: Signing.hash(data))
    }
    var bytes: Data { record.kind == .signingIdentity ? archive : certificate }
  }
  private static func paths() throws -> BackendArrivalPaths {
    try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: "/fixture/New User"),
      .init(identity: PortablePath(anchor: .deck), localPath: "/fixture/New User/Deck's 桌"),
      .init(identity: PortablePath(anchor: .project, projectId: "project", rootId: "root"), localPath: "/fixture/New User/Project")
    ], inspect: { _ in .missing }, entries: { _ in [] })
  }
  private actor CaptureRig {
    let fixture: Fixture
    var exports = 0
    var sealed: [Data] = []
    init(_ fixture: Fixture) { self.fixture = fixture }
    func export() -> Signing.Exported {
      exports += 1
      return Signing.Exported(bytes: fixture.bytes, certificateDER: fixture.certificate,
        password: fixture.record.kind == .signingIdentity ? fixture.password : nil)
    }
    func seal(_ data: Data) -> Signing.Sealed {
      sealed.append(data)
      return Fixture.sealed(data, reference: "locked-" + Signing.hash(data))
    }
    func counts() -> (Int, Int) { (exports, sealed.count) }
  }
  private func capturePorts(_ fixture: Fixture, rig: CaptureRig,
    admission: Keys.Admission = .active) -> Signing.CapturePorts {
    .init(discover: { .init(candidates: [fixture.record.candidate]) }, disposition: { _ in admission },
      export: { _ in await rig.export() }, seal: { await rig.seal($0) },
      identity: { _, _ in fixture.record.identity })
  }
  private actor KeychainRig {
    let fixture: Fixture
    let fault: Fault
    enum Fault: Equatable, Sendable {
      case none, managedLocked, archiveLocked, badArchivePassword, badManagedPassword,
        tamperedArchive, missingIdentity, hashInNameOnly, unsafeStage, cleanup, missingCertificate
    }
    var exists: Bool
    var imported: Bool
    var events: [String] = []
    var commands: [Signing.SecurityCommand] = []
    var passwordRequests: [Bool] = []
    var secured: [(String, UInt16)] = []
    var staged: [String: Data] = [:]
    var retainedAssets: [String: Data] = [:]
    var importCount = 0
    var opens = 0
    // These deliberately model pre-existing user state outside the app-owned keychain.
    let login = Data("synthetic untouched login keychain".utf8)
    let searchList = ["/fixture/login.keychain-db", "/fixture/other product.keychain-db"]
    let defaultKeychain = "/fixture/login.keychain-db"
    init(_ fixture: Fixture, exists: Bool = false, present: Bool = false, fault: Fault = .none) {
      self.fixture = fixture; self.exists = exists; imported = present; self.fault = fault
    }
    func retain() {
      events.append("retain")
      retainedAssets[fixture.record.sealed.reference] = fixture.bytes
      if let password = fixture.record.password { retainedAssets[password.reference] = fixture.password }
    }
    func password(create: Bool) throws -> String {
      events.append("password"); passwordRequests.append(create)
      if fault == .managedLocked { throw CloudFailure.secretsLocked }
      return "device-local-managed-password-ref"
    }
    func create(_ path: String, password: String) throws {
      guard password == "device-local-managed-password-ref", path.hasSuffix("/Signing/arrival-signing.keychain-db"), !exists else {
        throw Signing.Failure.invalidRecord
      }
      exists = true; events.append("create-isolated")
    }
    func secure(_ path: String, mode: UInt16) { secured.append((path, mode)) }
    func open(_ sealed: Signing.Sealed) throws -> Data {
      opens += 1
      guard sealed == fixture.record.sealed else { throw Signing.Failure.invalidRecord }
      return fault == .tamperedArchive ? Data("tampered".utf8) : fixture.bytes
    }
    func passwordRef(_ sealed: Signing.Sealed) throws -> String {
      if fault == .archiveLocked { throw CloudFailure.secretsLocked }
      guard sealed == fixture.record.password else { throw Signing.Failure.invalidRecord }
      return "device-local-import-password-ref"
    }
    func stage(_ data: Data) throws -> Signing.StagedFile {
      let path = try PortablePath(anchor: .deck, segments: fault == .unsafeStage
        ? ["Other", "unexpected.p12"] : ["Signing", "Staging", "unique.p12"])
      staged["exclusive-fixture-handle"] = data; events.append("stage")
      return Signing.StagedFile(file: path, handle: "exclusive-fixture-handle")
    }
    func discard(_ file: Signing.StagedFile) throws {
      events.append("discard")
      if fault == .cleanup { throw Signing.Failure.security }
      staged.removeValue(forKey: file.handle)
    }
    func run(_ command: Signing.SecurityCommand) throws -> Signing.SecurityResult {
      commands.append(command)
      let argv = command.arguments.compactMap { argument -> String? in
        if case .literal(let value) = argument { return value }
        return nil
      }
      guard command.executable == "/usr/bin/security", let verb = argv.first else { throw Signing.Failure.invalidRecord }
      events.append(verb)
      // Refuse search-list/default/login/trust operations, including implicit default-keychain reads.
      guard ["unlock-keychain", "find-certificate", "find-identity", "import", "add-certificates"].contains(verb),
        argv.contains(where: { $0.hasSuffix("/Signing/arrival-signing.keychain-db") }) else { throw Signing.Failure.security }
      if verb == "unlock-keychain", fault == .badManagedPassword { return .init(status: -25293) }
      if verb == "import" || verb == "add-certificates" {
        importCount += 1
        if fault == .badArchivePassword { return .init(status: -25293) }
        guard staged.values.contains(fixture.bytes) else { throw Signing.Failure.checksum }
        imported = true
      }
      if verb == "find-certificate" {
        guard imported, fault != .missingCertificate else { return .init(status: 44) }
        return .init(status: 0, output: Data(("-----BEGIN CERTIFICATE-----\n" + fixture.certificate.base64EncodedString() + "\n-----END CERTIFICATE-----\n").utf8))
      }
      if verb == "find-identity" {
        if !imported || fault == .missingIdentity { return .init(status: 0, output: Data("0 valid identities found\n".utf8)) }
        let hash = fault == .hashInNameOnly ? String(repeating: "0", count: 40) : fixture.record.certificateSha1.uppercased()
        return .init(status: 0, output: Data("1) \(hash) \"Synthetic \(fixture.record.certificateSha1)\"\n1 valid identities found\n".utf8))
      }
      return .init(status: 0)
    }
    func ports(isMac: Bool = true, state: Keys.LocalState = .required) throws -> Signing.PlacePorts {
      Signing.PlacePorts(paths: try ArrivalSigningKeysTests.paths(), isMac: isMac, disposition: { _ in state },
        retain: { _ in await self.retain() }, withWriter: { operation in try await operation() },
        exists: { _ in await self.exists }, managedPassword: { try await self.password(create: $0) },
        createIsolated: { try await self.create($0, password: $1) }, open: { try await self.open($0) },
        materializePassword: { try await self.passwordRef($0) }, secure: { await self.secure($0, mode: $1) },
        stage: { try await self.stage($0) }, discard: { try await self.discard($0) }, security: { try await self.run($0) })
    }
    struct Evidence: Sendable {
      let events: [String]
      let commands: [Signing.SecurityCommand]
      let requests: [Bool]
      let modes: [UInt16]
      let stagedCount: Int
      let imports: Int
      let opens: Int
      let retainedAssets: [String: Data]
      let login: Data
      let searchList: [String]
      let defaultKeychain: String
    }
    func evidence() -> Evidence {
      Evidence(events: events, commands: commands, requests: passwordRequests, modes: secured.map(\.1),
        stagedCount: staged.count, imports: importCount, opens: opens, retainedAssets: retainedAssets,
        login: login, searchList: searchList, defaultKeychain: defaultKeychain)
    }
  }

  @Test func logicalIdentityCaptureSealsArchiveAndPasswordReferences() async throws {
    let fixture = try Fixture(), rig = CaptureRig(fixture)
    let snapshot = await Signing.capture(known: [], keyEpoch: 2, ports: capturePorts(fixture, rig: rig))
    let record = try #require(snapshot.records.first)
    #expect(snapshot.complete && snapshot.records.count == 1)
    #expect(record.secretRefs.count == 2 && record.storageClass == .secrets)
    #expect(record.macOnly && record.permissions == 0o600)
    #expect(record.file == fixture.record.file && record.identity == fixture.record.identity)
    #expect(record.sealed.rawSha256 == Signing.hash(fixture.archive))
    #expect(record.password?.rawSha256 == Signing.hash(fixture.password))
    let payload = try CloudWire.canonical(record.payload())
    #expect(try Signing.Record.decode(record.payload()) == record)
    #expect(!String(decoding: payload, as: UTF8.self).contains(String(decoding: fixture.password, as: UTF8.self)))
    let counts = await rig.counts()
    #expect(counts.0 == 1 && counts.1 == 2)
  }
  @Test func logicalCertificateCaptureHasNoPasswordRef() async throws {
    let fixture = try Fixture(kind: .certificate), rig = CaptureRig(fixture)
    let snapshot = await Signing.capture(known: [], keyEpoch: 2, ports: capturePorts(fixture, rig: rig))
    #expect(snapshot.complete && snapshot.records.count == 1)
    #expect(snapshot.records.first?.password == nil)
    #expect(snapshot.records.first?.secretRefs.count == 1)
    #expect(snapshot.records.first?.sealed.rawSha256 == Signing.hash(fixture.certificate))
    let record = try #require(snapshot.records.first)
    #expect(try record.payload().raw["category"].string == "file")
    #expect(try Signing.Record.decode(record.payload()) == record)
  }
  @Test func randomizedReexportOfSameLogicalIdentityReusesKnownVersion() async throws {
    let fixture = try Fixture(), rig = CaptureRig(fixture)
    let snapshot = await Signing.capture(known: [fixture.record], keyEpoch: 2, ports: capturePorts(fixture, rig: rig))
    #expect(snapshot.complete && snapshot.records == [fixture.record])
    let counts = await rig.counts()
    #expect(counts.1 == 0)
  }
  @Test func failedDiscoveryPreservesKnownIdentityAndWaits() async throws {
    let fixture = try Fixture()
    let ports = Signing.CapturePorts(discover: { throw Signing.Failure.security }, disposition: { _ in .active },
      export: { _ in throw Signing.Failure.security }, seal: { _ in throw Signing.Failure.security },
      identity: { _, _ in throw Signing.Failure.security })
    let snapshot = await Signing.capture(known: [fixture.record], keyEpoch: 2, ports: ports)
    #expect(!snapshot.complete && snapshot.records == [fixture.record])
    #expect(snapshot.waiting.first?.reason == .ownerUnavailable)
  }
  @Test func localMarksAndCloudOnlyAdmissionDoNotExportAgain() async throws {
    let fixture = try Fixture(), rig = CaptureRig(fixture)
    for admission in [Keys.Admission.keepPublished, .withheld] {
      let snapshot = await Signing.capture(known: [fixture.record], keyEpoch: 2, ports: capturePorts(fixture, rig: rig, admission: admission))
      #expect(snapshot.complete && snapshot.records == [fixture.record])
    }
    let counts = await rig.counts()
    #expect(counts.0 == 0 && counts.1 == 0)
  }
  @Test func lockedCaptureDoesNotClaimNewIdentityComplete() async throws {
    let fixture = try Fixture()
    let ports = Signing.CapturePorts(discover: { .init(candidates: [fixture.record.candidate]) }, disposition: { _ in .active },
      export: { _ in throw CloudFailure.secretsLocked }, seal: { _ in throw Signing.Failure.security },
      identity: { _, _ in fixture.record.identity })
    let snapshot = await Signing.capture(known: [fixture.record], keyEpoch: 2, ports: ports)
    #expect(!snapshot.complete && snapshot.records == [fixture.record])
    #expect(snapshot.waiting.first?.reason == .locked)
  }
  @Test func multipleLogicalIdentitiesInOneSourceKeychainAreNotCollapsed() async throws {
    let fixture = try Fixture(), rig = CaptureRig(fixture)
    let otherCertificate = Data("second synthetic certificate".utf8)
    let other = Signing.Candidate(file: fixture.record.file, kind: .signingIdentity,
      certificateSha256: Signing.hash(otherCertificate))
    let ports = Signing.CapturePorts(discover: { .init(candidates: [fixture.record.candidate, other]) },
      disposition: { _ in .active }, export: { candidate in
        Signing.Exported(bytes: fixture.archive, certificateDER: candidate == other ? otherCertificate : fixture.certificate,
          password: fixture.password)
      }, seal: { await rig.seal($0) }, identity: { candidate, _ in
        .init(recordId: candidate.certificateSha256, versionId: "version-" + candidate.certificateSha256,
          parents: [], originDeviceId: "source-device", modifiedAt: 42)
      })
    let snapshot = await Signing.capture(known: [], keyEpoch: 2, ports: ports)
    #expect(snapshot.complete && snapshot.records.count == 2)
    #expect(Set(snapshot.records.map(\.file)).count == 1)
    #expect(Set(snapshot.records.map(\.certificateSha256)).count == 2)
  }
  @Test func dishonestSealMetadataCannotPublishAnIdentity() async throws {
    let fixture = try Fixture()
    let ports = Signing.CapturePorts(discover: { .init(candidates: [fixture.record.candidate]) }, disposition: { _ in .active },
      export: { _ in .init(bytes: fixture.archive, certificateDER: fixture.certificate, password: fixture.password) },
      seal: { _ in .init(reference: "locked-bad", rawBytes: 1, rawSha256: String(repeating: "0", count: 64)) },
      identity: { _, _ in fixture.record.identity })
    let snapshot = await Signing.capture(known: [], keyEpoch: 2, ports: ports)
    #expect(!snapshot.complete && snapshot.records.isEmpty && snapshot.waiting.count == 1)
  }
  @Test func identityImportPreservesLoginDefaultAndSearchListWithExplicitOwnedKeychain() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture)
    let before = await rig.evidence()
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let after = await rig.evidence()
    let expectedKeychain = try Signing.managedKeychain()
    #expect(result.outcome == .applied && result.keychain == expectedKeychain)
    #expect(after.login == before.login && after.searchList == before.searchList && after.defaultKeychain == before.defaultKeychain)
    #expect(after.requests == [true] && after.modes == [0o700, 0o600])
    #expect(after.events.first == "retain" && after.imports == 1 && after.stagedCount == 0)
    let importCommand = try #require(after.commands.first { $0.arguments.first == .literal("import") })
    #expect(importCommand.arguments.contains(.secretReference("device-local-import-password-ref")))
    #expect(importCommand.arguments.contains(.literal("/usr/bin/codesign")))
    #expect(!importCommand.arguments.contains(.literal("-A")))
  }
  @Test func storedManagedPasswordLockedWaitsWithoutCreatingKeychain() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .managedLocked)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && result.reason == .locked)
    #expect(evidence.commands.isEmpty && !evidence.events.contains("create-isolated") && evidence.opens == 0)
  }
  @Test func existingKeychainRequiresItsStoredPasswordAndIsNeverRecreated() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, exists: true)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .applied && evidence.requests == [false])
    #expect(!evidence.events.contains("create-isolated"))
  }
  @Test func duplicateIdentityImportIsIdempotentAfterReadback() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture)
    let first = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let second = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(first.outcome == .applied && second.outcome == .alreadyPresent)
    #expect(evidence.imports == 1 && evidence.opens == 1 && evidence.requests == [true, false])
  }
  @Test func badArchivePasswordWaitsRetainsOriginalAndDiscardsStaging() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .badArchivePassword)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && result.reason == .badPassword)
    #expect(evidence.events.first == "retain" && evidence.stagedCount == 0)
  }
  @Test func badManagedPasswordDoesNotImportOrResetKeychain() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, exists: true, fault: .badManagedPassword)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && result.reason == .badPassword)
    #expect(evidence.imports == 0 && evidence.requests == [false] && evidence.opens == 0)
  }
  @Test func lockedArchivePasswordWaitsWithoutStaging() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .archiveLocked)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && result.reason == .locked)
    #expect(!evidence.events.contains("stage") && evidence.imports == 0)
  }
  @Test func certificateImportDoesNotGrantTrustOrRequirePassword() async throws {
    let fixture = try Fixture(kind: .certificate), rig = KeychainRig(fixture)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .applied)
    let command = try #require(evidence.commands.first { $0.arguments.first == .literal("add-certificates") })
    #expect(command.arguments.contains(.literal("-k")))
    #expect(!command.arguments.contains(.secretReference("device-local-import-password-ref")))
  }
  @Test func alteredArchiveFailsBeforeStaging() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .tamperedArchive)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && evidence.imports == 0 && !evidence.events.contains("stage"))
  }
  @Test func missingPrivateIdentityAfterImportIsNotUsable() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .missingIdentity)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && evidence.imports == 1 && evidence.stagedCount == 0)
  }
  @Test func identityNameContainingExpectedHashDoesNotProvePrivateKey() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .hashInNameOnly)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    #expect(result.outcome == .waiting)
  }
  @Test func missingCertificateAfterImportDoesNotProveIdentity() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .missingCertificate)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    #expect(result.outcome == .waiting)
  }
  @Test func unsafeStagingDestinationIsRejectedAndCleaned() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .unsafeStage)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && result.reason == .unsafePath)
    #expect(evidence.imports == 0 && evidence.stagedCount == 0)
  }
  @Test func stagingCleanupFailureIsVisibleAsWaiting() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture, fault: .cleanup)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports())
    #expect(result.outcome == .waiting)
  }
  @Test func nonMacSigningRetainsOriginalRefsWithoutOpeningOrNativeCalls() async throws {
    let fixture = try Fixture(), rig = KeychainRig(fixture)
    let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports(isMac: false))
    let evidence = await rig.evidence()
    #expect(result.outcome == .macOnly && evidence.events == ["retain"])
    #expect(evidence.commands.isEmpty && evidence.opens == 0 && fixture.record.secretRefs.count == 2)
    #expect(evidence.retainedAssets[fixture.record.sealed.reference] == fixture.archive)
    #expect(evidence.retainedAssets[fixture.record.password?.reference ?? ""] == fixture.password)
    let roundtrip = try CloudWire.decode(Signing.Record.self, from: CloudWire.canonical(fixture.record))
    #expect(roundtrip == fixture.record && roundtrip.macOnly)
  }
  @Test func localAbsenceAndSyncOffSuppressSigningBeforeRetentionOrOpen() async throws {
    let fixture = try Fixture()
    for state in [Keys.LocalState.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
      let rig = KeychainRig(fixture)
      let result = await Signing.importIdentity(fixture.record, ports: try await rig.ports(state: state))
      let evidence = await rig.evidence()
      #expect(result.outcome == .suppressed && evidence.events.isEmpty && evidence.opens == 0)
    }
  }

  private static func profile(_ number: Int) throws -> Profiles.Record {
    let bytes = Data("synthetic signed profile \(number)\r\n".utf8)
    let roots = try Profiles.conventionalRoots()
    let root = roots[number % roots.count]
    let file = try PortablePath(anchor: root.anchor, segments: root.segments + ["profile-\(number).mobileprovision"])
    return Profiles.Record(key: Keys.Record(identity: .init(recordId: "profile-\(number)", versionId: "version-\(number)",
      parents: [], originDeviceId: "source-device", modifiedAt: 42), location: .init(file: file, category: .profile),
      sealed: Fixture.sealed(bytes, reference: "locked-profile-\(number)"), keyEpoch: 2))
  }
  private actor ProfileRig {
    var retained: [String] = []
    var retainedAssets: [String: Data] = [:]
    var files: [String: Data] = [:]
    var opened = 0
    func retain(_ record: Profiles.Record) {
      retained.append(record.key.identity.recordId)
      let number = record.key.sealed.reference.replacingOccurrences(of: "locked-profile-", with: "")
      retainedAssets[record.key.sealed.reference] = Data("synthetic signed profile \(number)\r\n".utf8)
    }
    func open(_ sealed: Keys.Sealed, tampered: Bool) -> Data {
      opened += 1
      let number = sealed.reference.replacingOccurrences(of: "locked-profile-", with: "")
      return Data((tampered ? "altered" : "synthetic signed profile \(number)\r\n").utf8)
    }
    func commit(_ record: Profiles.Record, bytes: Data, path: String) -> Keys.Outcome {
      if let current = files[path] { return current == bytes ? .alreadyPresent : .keptVersion }
      files[path] = bytes
      return .applied
    }
    func ports(isMac: Bool = true, state: Keys.LocalState = .required, tampered: Bool = false) throws -> Profiles.PlacePorts {
      Profiles.PlacePorts(paths: try ArrivalSigningKeysTests.paths(), isMac: isMac, disposition: { _ in state },
        withWriter: { try await $0() }, retain: { await self.retain($0) }, open: { await self.open($0, tampered: tampered) },
        commit: { await self.commit($0, bytes: $1, path: $2) })
    }
    func evidence() -> ([String], [String: Data], Int, [String: Data]) { (retained, files, opened, retainedAssets) }
  }
  @Test func elevenProfilesCaptureExactHashesCountsBothRootsAndPortablePaths() async throws {
    let records = try (0..<11).map(Self.profile)
    let ports = Profiles.CapturePorts(discover: { .init(files: records.map(\.key.location.file)) },
      keys: .init(disposition: { _ in .active }, seal: { location in
        guard let record = records.first(where: { $0.key.location == location }) else { throw Signing.Failure.invalidRecord }
        return record.key.sealed
      }, identity: { location, _ in
        guard let record = records.first(where: { $0.key.location == location }) else { throw Signing.Failure.invalidRecord }
        return record.key.identity
      }))
    let snapshot = await Profiles.capture(known: [], keyEpoch: 2, ports: ports)
    #expect(snapshot.complete && snapshot.count == 11)
    #expect(Set(snapshot.records.map(\.key.sealed.rawSha256)) == Set(records.map(\.key.sealed.rawSha256)))
    #expect(try snapshot.rawBytes == records.reduce(0) { $0 + $1.key.sealed.rawBytes })
    #expect(snapshot.records.allSatisfy { $0.macOnly && $0.storageClass == .secrets && $0.key.permissions == 0o600 })
    #expect(snapshot.records.allSatisfy { $0.key.location.file.anchor == .home })
  }
  @Test func profilePlacementAndDuplicateReadbackKeepOriginalBytes() async throws {
    let records = try (0..<11).map(Self.profile), rig = ProfileRig()
    let first = await Profiles.place(records, ports: try await rig.ports())
    let second = await Profiles.place(records, ports: try await rig.ports())
    let evidence = await rig.evidence()
    #expect(first.count == 11 && first.allSatisfy { $0.outcome == .applied })
    #expect(second.allSatisfy { $0.outcome == .alreadyPresent } && evidence.1.count == 11)
    for record in records {
      let destination = try Self.paths().project(record.key.location.file)
      let data = try #require(evidence.1[destination])
      #expect(destination.hasPrefix("/fixture/New User/Library/"))
      #expect(Signing.hash(data) == record.key.sealed.rawSha256 && Int64(data.count) == record.key.sealed.rawBytes)
    }
  }
  @Test func failedProfileDiscoveryPreservesKnownCloudSet() async throws {
    let record = try Self.profile(0)
    let ports = Profiles.CapturePorts(discover: { throw CloudFailure.unavailable }, keys: .init(disposition: { _ in .active },
      seal: { _ in throw CloudFailure.unavailable }, identity: { _, _ in throw CloudFailure.unavailable }))
    let snapshot = await Profiles.capture(known: [record], keyEpoch: 2, ports: ports)
    #expect(!snapshot.complete && snapshot.records == [record] && snapshot.count == 1)
  }
  @Test func unclassifiedProfileCandidateIsRejectedBeforeSealRead() async throws {
    let file = try PortablePath(anchor: .home, segments: ["unclassified.txt"])
    let ports = Profiles.CapturePorts(discover: { .init(files: [file]) }, keys: .init(disposition: { _ in .active },
      seal: { _ in throw CloudFailure.secretsLocked }, identity: { _, _ in throw CloudFailure.unavailable }))
    let snapshot = await Profiles.capture(known: [], keyEpoch: 2, ports: ports)
    #expect(!snapshot.complete && snapshot.records.isEmpty)
    #expect(snapshot.waiting.map(\.reason) == [.invalidRecord])
  }
  @Test func alteredProfileCannotReachWriter() async throws {
    let record = try Self.profile(0), rig = ProfileRig()
    let result = await Profiles.place([record], ports: try await rig.ports(tampered: true))
    let evidence = await rig.evidence()
    #expect(result.first?.outcome == .waiting && evidence.1.isEmpty && evidence.0 == [record.key.identity.recordId])
  }
  @Test func nonMacProfileRetainsSealedBytesAndFlagWithoutOpening() async throws {
    let record = try Self.profile(0), rig = ProfileRig()
    let result = await Profiles.place([record], ports: try await rig.ports(isMac: false))
    let evidence = await rig.evidence()
    #expect(result.first?.outcome == .macOnly && evidence.0 == [record.key.identity.recordId] && evidence.2 == 0)
    let retained = try #require(evidence.3[record.key.sealed.reference])
    #expect(Signing.hash(retained) == record.key.sealed.rawSha256 && Int64(retained.count) == record.key.sealed.rawBytes)
    let roundtrip = try CloudWire.decode(Profiles.Record.self, from: CloudWire.canonical(record))
    #expect(roundtrip == record && roundtrip.macOnly && roundtrip.secretRefs == record.secretRefs)
    #expect(try Profiles.Record.decode(record.payload()) == record)
  }
  @Test func localAbsenceSuppressesProfileWithoutOpeningOrRetaining() async throws {
    let record = try Self.profile(0), rig = ProfileRig()
    let result = await Profiles.place([record], ports: try await rig.ports(state: .notOnThisDevice))
    let evidence = await rig.evidence()
    #expect(result.first?.outcome == .suppressed && evidence.0.isEmpty && evidence.2 == 0)
  }
  private actor RemovalRig {
    var events: [String] = []
    var received: ArrivalRemoval?
    func retain(_ removal: ArrivalRemoval) { events.append("retain"); received = removal }
    func apply(_ removal: ArrivalRemoval) -> Signing.Outcome { events.append("apply"); received = removal; return .applied }
    func evidence() -> ([String], ArrivalRemoval?) { (events, received) }
    func ports<Value: Sendable>(place: @escaping @Sendable (Value) -> String) -> Signing.RemovalPorts<Value> {
      .init(place: place, withWriter: { try await $0() }, retain: { _, removal in await self.retain(removal) },
        apply: { _, removal in await self.apply(removal) }, verify: { _, _, _ in true })
    }
  }
  private func removal(_ place: String, scope: CloudDeleteScope) throws -> ArrivalRemoval {
    try BackendArrivalRecords.sealedRemoval(.init(place: place, scope: scope, by: .ai,
      mac: "11111111-1111-4111-8111-111111111111", session: "synthetic-session", agent: "synthetic-agent", at: 42,
      group: "22222222-2222-4222-8222-222222222222"), kind: "keys")
  }
  @Test func signingRemovalRetainsScopeActorGroupAndHistoryBeforeApply() async throws {
    let fixture = try Fixture()
    for scope in [CloudDeleteScope.cloud, .everywhere] {
      let rig = RemovalRig(), marker = try removal(fixture.record.identity.recordId, scope: scope)
      let result = await Signing.placeRemoval(fixture.record, removal: marker,
        ports: await rig.ports(place: { $0.identity.recordId }))
      let evidence = await rig.evidence()
      #expect(result.outcome == .applied && evidence.0 == ["retain", "apply"] && evidence.1 == marker)
      #expect(evidence.1?.session == "synthetic-session" && evidence.1?.agent == "synthetic-agent")
    }
  }
  @Test func profileRemovalKeepsManualBinAttributionUnchanged() async throws {
    let record = try Self.profile(0), rig = RemovalRig()
    let marker = try removal(record.key.identity.recordId, scope: .everywhere)
    let result = await Profiles.placeRemoval(record, removal: marker, ports: await rig.ports(place: { $0.key.identity.recordId }))
    let evidence = await rig.evidence()
    #expect(result.outcome == .applied && evidence.0 == ["retain", "apply"] && evidence.1 == marker)
  }
  @Test func mismatchedRemovalPlaceIsRefusedBeforeAnyKeeperMutation() async throws {
    let fixture = try Fixture(), rig = RemovalRig()
    let result = await Signing.placeRemoval(fixture.record, removal: try removal("other-record", scope: .everywhere),
      ports: await rig.ports(place: { $0.identity.recordId }))
    let evidence = await rig.evidence()
    #expect(result.outcome == .waiting && evidence.0.isEmpty)
  }
}
