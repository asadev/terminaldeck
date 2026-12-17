import Foundation
import CryptoKit
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Synthetic owner-bound fixtures only. Written for the joined source proof, never a native proof.
final class ArrivalG32Tests: XCTestCase, @unchecked Sendable {
  private typealias Managed = BackendArrivalManagedLaunchItems
  private let subject = "32000000-0000-4000-8000-000000000001"
  private let device = "32000000-0000-4000-8000-000000000002"
  private let root = Managed.Root(projectId: "project", rootId: "root")

  private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
  }

  private func paths() throws -> BackendArrivalPaths {
    try .init(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: "/fixture/home"),
      .init(identity: PortablePath(anchor: .project, projectId: root.projectId, rootId: root.rootId),
        localPath: "/fixture/project")
    ], inspect: { _ in .ordinary }, entries: { _ in [] }, tool: { _ in "/fixture/tool" })
  }

  private func definition(id: String = "owned", env: [String: BackendArrivalBackgroundDefinition.Environment] = [:]) throws -> BackendArrivalBackgroundDefinition {
    try .init(itemId: id, name: "Fixture", platform: "macos", program: ToolRef(toolId: "fixture"),
      args: [.literal("opaque text /Users/unchanged"), .path(PortablePath(anchor: .home, segments: ["file"]))],
      cwd: PortablePath(anchor: .project, projectId: root.projectId, rootId: root.rootId), env: env)
  }

  private func item(_ definition: BackendArrivalBackgroundDefinition? = nil,
    ownership: Managed.Ownership = .appCreated, account: String? = nil,
    version: String = "32000000-0000-4000-8000-000000000003") throws -> Managed.Item {
    let value = try definition ?? self.definition()
    let bytes = try CloudWire.canonical(value)
    let entry = try ArrivalEntry(kind: "background", recordId: value.itemId, projectId: nil, rootId: nil,
      versionId: version, parents: [], originDeviceId: device, modifiedAt: 1234, storageClass: .brain,
      keyEpoch: 1, platforms: [.macos], payloadType: "td-arrival-definition-2",
      payload: CloudWire.decode(CloudValue.self, from: bytes), rawBytes: ArrivalCounter(Int64(bytes.count)),
      rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), slices: [])
    return .init(subject: account ?? subject, ownership: ownership, original: entry)
  }

  private func binding(_ suppliers: [Managed.Supplier], required: Set<String>? = nil,
    account: CloudArrivalWriteLifetime = .init(), attachment: CloudArrivalWriteLifetime = .init(),
    roots: (@Sendable () async throws -> Set<Managed.Root>)? = nil,
    current: @escaping @Sendable () async throws -> Void = {}) throws -> Managed.Binding {
    let registered = root
    return try .init(subject: subject, account: account, attachment: attachment,
      requiredSuppliers: required ?? Set(suppliers.map(\.id)), suppliers: suppliers,
      roots: {
        let values = try await roots?() ?? [registered]
        return .init(revision: "fixture-registration-original", roots: values)
      }, current: current)
  }

  private func source(_ items: [Managed.Item], id: String = "registered") -> Managed.Supplier {
    .init(id: id, read: { _, _ in .complete(items) })
  }

  private func assertFailure<T>(_ operation: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await operation(); XCTFail("Expected refusal", file: file, line: line) }
    catch { }
  }

  func testExplicitAppAndRegisteredProjectInventory() async throws {
    let app = try item(definition(id: "app"))
    let project = try item(definition(id: "project"), ownership: .registeredProject(root))
    let bound = try binding([source([project, app])])
    let answer = try await bound.inventory(paths: paths())
    XCTAssertEqual(answer.map(\.original.recordId), ["app", "project"])
    XCTAssertEqual(answer.first?.original, app.original)
  }

  func testUnownedHostReceiverAndSignInTransportsAreExcluded() async throws {
    let ownerships: [Managed.Ownership] = [.unowned, .localHost, .localReceiver, BackendServersSetupTunnel.arrivalOwnership]
    for ownership in ownerships {
      let bound = try binding([source([try item(ownership: ownership)])])
      let answer = try await bound.inventory(paths: paths())
      XCTAssertTrue(answer.isEmpty)
    }
  }

  func testSessionFolderDoesNotEstablishProjectRegistration() async throws {
    let value = try item(ownership: .registeredProject(root))
    let bound = try binding([source([value])], roots: { [] })
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testRegistrationCannotClaimAnotherRoot() async throws {
    let value = try item(ownership: .registeredProject(.init(projectId: "other", rootId: "other")))
    let bound = try binding([source([value])], roots: { [.init(projectId: "other", rootId: "other")] })
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testSecretReferencesPathsAndOpaqueArgumentsRemainUnresolved() async throws {
    let env: [String: BackendArrivalBackgroundDefinition.Environment] = [
      "TOKEN": .secretRef("opaque-original-reference"), "ASSET": .path(try PortablePath(anchor: .home, segments: ["asset"])),
      "PROSE": .literal("a literal /Users/unchanged with spaces")
    ]
    let original = try item(definition(env: env))
    let bound = try binding([source([original])])
    let answer = try await bound.inventory(paths: paths())
    let actual = try XCTUnwrap(answer.first).definition()
    XCTAssertEqual(actual.env, env)
    XCTAssertEqual(actual.args, try original.definition().args)
    XCTAssertFalse(actual.autostart)
    XCTAssertEqual(answer.first?.original.versionId, original.original.versionId)
    XCTAssertEqual(answer.first?.original.modifiedAt, 1234)
  }

  func testMissingRegisteredSupplierIsUnavailableBeforeRead() throws {
    let reads = Count()
    let supplied = Managed.Supplier(id: "one", read: { _, _ in reads.add(); return .complete([]) })
    XCTAssertThrowsError(try binding([supplied], required: ["one", "two"]))
    XCTAssertEqual(reads.count, 0)
  }

  func testDuplicateSupplierAndEmptySupplierGraphAreRefused() throws {
    XCTAssertThrowsError(try binding([source([], id: "one"), source([], id: "one")]))
    XCTAssertThrowsError(try binding([]))
  }

  func testTrueZeroRequiresAllRegisteredSuppliersToAnswer() async throws {
    let reads = Count()
    let sources = ["one", "two", "three"].map { id in
      Managed.Supplier(id: id, read: { _, _ in reads.add(); return .complete([]) })
    }
    let bound = try binding(sources)
    let answer = try await bound.inventory(paths: paths())
    XCTAssertTrue(answer.isEmpty)
    XCTAssertEqual(reads.count, 3)
  }

  func testFailedAndIncompleteSuppliersNeverProduceZero() async throws {
    let failures: [Managed.Supplier] = [
      .init(id: "owner", read: { _, _ in throw Managed.Failure.ownerUnavailable }),
      .init(id: "owner", read: { _, _ in .incomplete })
    ]
    for source in failures {
      let bound = try binding([self.source([]), source])
      await assertFailure { try await bound.inventory(paths: self.paths()) }
    }
  }

  func testDuplicateItemAcrossOwnersIsRefused() async throws {
    let value = try item()
    let bound = try binding([source([value], id: "one"), source([value], id: "two")])
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testForeignAccountOriginalIsRefused() async throws {
    let foreign = try item(account: "32000000-0000-4000-8000-000000000099")
    let bound = try binding([source([foreign])])
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testUnknownPortableDefinitionFieldsCannotBeSilentlyDropped() throws {
    let original = try item().original
    let changed = original.payload.raw.setting("unknownDefinitionField", .string("must survive"))
    let bytes = try CloudWire.canonical(CloudValue(changed))
    let entry = try ArrivalEntry(kind: original.kind, recordId: original.recordId, projectId: nil, rootId: nil,
      versionId: original.versionId, parents: original.parents, originDeviceId: original.originDeviceId,
      modifiedAt: original.modifiedAt, storageClass: original.storageClass, keyEpoch: original.keyEpoch,
      platforms: original.platforms, payloadType: original.payloadType, payload: CloudValue(changed),
      rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), slices: [])
    XCTAssertThrowsError(try Managed.Item(subject: subject, ownership: .appCreated, original: entry).definition())
  }

  func testTamperedOriginalHashAndItemIdentityAreRefused() throws {
    let value = try item()
    for field in ["rawSha256", "recordId"] {
      var raw = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(value.original)).raw
      raw = raw.setting(field, .string(field == "recordId" ? "another" : String(repeating: "0", count: 64)))
      let changed = try CloudWire.decode(ArrivalEntry.self, from: CloudWire.canonical(CloudValue(raw)))
      XCTAssertThrowsError(try Managed.Item(subject: subject, ownership: .appCreated, original: changed).definition())
    }
  }

  func testScopeReachesOwnerBeforeValuesAreRead() async throws {
    let reads = Count()
    let requested = Managed.Reach(projects: [], folders: [])
    let guarded = Managed.Supplier(id: "owner", read: { _, reach in
      guard reach.projects == [], reach.folders == [] else { throw Managed.Failure.outsideOwnership }
      reads.add()
      return .complete([])
    })
    let answer = try await binding([guarded]).inventory(paths: paths(), reach: requested)
    XCTAssertTrue(answer.isEmpty)
    XCTAssertEqual(reads.count, 1)
  }

  func testBroaderSupplierAnswerCannotWidenProjectOrFolderScope() async throws {
    let bound = try binding([source([try item()])])
    let scopes = [Managed.Reach(projects: []), .init(folders: ["/fixture/pro"])]
    for scope in scopes {
      await assertFailure { try await bound.inventory(paths: self.paths(), reach: scope) }
    }
  }

  func testRegistrationChangeInvalidatesEvenAZeroInventory() async throws {
    let reads = Count(), registered = root
    let bound = try binding([source([])], roots: {
      reads.add()
      return reads.count == 1 ? [registered] : []
    })
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testAccountAndAttachmentRevocationDuringReadInvalidateAnswer() async throws {
    for revokeAccount in [true, false] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let source = Managed.Supplier(id: "owner", read: { _, _ in
        if revokeAccount { account.invalidate() } else { attachment.invalidate() }
        return .complete([])
      })
      let bound = try binding([source], account: account, attachment: attachment)
      await assertFailure { try await bound.inventory(paths: self.paths()) }
    }
  }

  private struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse { throw Managed.Failure.ownerUnavailable }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw Managed.Failure.ownerUnavailable }
  }

  private func context(directory: URL, enabled: Bool = true, entitled: Bool = true,
    account: CloudArrivalWriteLifetime = .init()) throws -> BackendArrivalComposition.AttachmentContext {
    let base = try XCTUnwrap(URL(string: "https://g32.test/v1"))
    let config = try CloudAccountConfiguration(baseURL: base, issuer: "https://g32.test/auth",
      websiteStartURL: base, storeAuthURL: base, publishableKey: "fixture-public", deviceLabel: "Fixture",
      appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: config,
      store: .init(read: { throw Managed.Failure.ownerUnavailable }, write: { _ in throw Managed.Failure.ownerUnavailable },
        remove: { throw Managed.Failure.ownerUnavailable }), http: NoHTTP())
    let owner = CloudSubject(issuer: config.issuer, sub: subject)
    let bytes = P256.Signing.PrivateKey().publicKey.x963Representation
    let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(bytes[1..<33])),
      y: BackendCloudAccountIdentity.base64(Data(bytes[33..<65])))
    let registered = CloudDeviceRegistration(deviceId: device, label: "Fixture", platform: .macos,
      appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    let caps = try ArrivalCapabilities(requestId: UUID().uuidString, protocolName: "td-arrival-2",
      enabled: enabled, storageEntitled: entitled, formats: ["td-bundle-2", "td-index-2"], maxPartBytes: .init(1024),
      maxParts: 100, transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2, controlBodyBytes: 4096,
      storageLimitBytes: .init(10000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g32.test"]),
      subject: owner, auth: identity, http: NoHTTP())
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: owner, device: registered,
      sessionId: "fixture", capabilities: caps, transport: transport, brain: { _ in throw Managed.Failure.ownerUnavailable },
      local: BackendCloudSecretsProtectedStore(subject: owner, deviceId: device, read: { throw Managed.Failure.ownerUnavailable },
        write: { _ in throw Managed.Failure.ownerUnavailable }), approved: { throw Managed.Failure.ownerUnavailable })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw Managed.Failure.ownerUnavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject, directory: directory,
      transport: transport, unlock: unlock, records: records)
    return .init(subject: subject, device: registered, directory: directory, capabilities: caps, transport: transport,
      engine: engine, lifetime: account, current: { true })
  }

  func testExactG34PositiveBindingAndAbsentOwner() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let account = CloudArrivalWriteLifetime()
    let context = try context(directory: directory, account: account)
    let bound = try binding([source([try item()])], account: account)
    let paths = try paths()
    let answer = try await Managed.withBinding(bound) { try await Managed.definitions(context: context, paths: paths) }
    XCTAssertEqual(answer.map(\.itemId), ["owned"])
    await assertFailure { try await Managed.definitions(context: context, paths: paths) }
    await context.engine.stop()
  }

  func testOffFreeAndLegacyContextCannotReadSupplier() async throws {
    for (enabled, entitled) in [(false, true), (true, false), (false, false)] {
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-" + UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: directory) }
      let account = CloudArrivalWriteLifetime(), reads = Count()
      let context = try context(directory: directory, enabled: enabled, entitled: entitled, account: account)
      let bound = try binding([.init(id: "owner", read: { _, _ in reads.add(); return .complete([]) })], account: account)
      let paths = try paths()
      await assertFailure { try await Managed.withBinding(bound) { try await Managed.definitions(context: context, paths: paths) } }
      XCTAssertEqual(reads.count, 0)
      await context.engine.stop()
    }
  }

  func testOldAttachmentCannotUseAnotherAccountLifetimeBinding() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let context = try context(directory: directory)
    let reads = Count()
    let bound = try binding([.init(id: "owner", read: { _, _ in reads.add(); return .complete([]) })])
    let paths = try paths()
    await assertFailure { try await Managed.withBinding(bound) { try await Managed.definitions(context: context, paths: paths) } }
    XCTAssertEqual(reads.count, 0)
    await context.engine.stop()
  }

  private final class Permit: BackendArrivalBackgroundLaunchPermit, @unchecked Sendable {
    let calls = Count()
    let allowed: Bool
    let binding: Managed.Binding
    init(binding: Managed.Binding, allowed: Bool = true) { self.binding = binding; self.allowed = allowed }
    func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      // Synthetic G79 final authority; no process-local durable lease is represented by this fixture.
      try binding.account.withMutation {
        try binding.attachment.withMutation {
          calls.add()
          guard allowed else { throw Managed.Failure.changed }
          return try operation()
        }
      }
    }
  }

  /// The scratch file is this fixture owner's current definition. Its actual writer exclusion
  /// remains held through the combined native permit and physical-operation stand-in.
  private final class Execution: BackendArrivalBackgroundExecutionV2, @unchecked Sendable {
    let directory: URL
    let expected: Managed.Item
    let binding: Managed.Binding
    let launches = Count()
    let starts = Count()
    let legacy = Count()
    let beforeCommit: @Sendable () -> Void
    let required: Bool
    private let lock = NSLock()
    private var observed: BackendArrivalBackgroundLeaseV2?
    private var command: BackendArrivalBackgroundInvocation?
    var receipt: BackendArrivalBackgroundLeaseV2? { lock.withLock { observed } }
    var invocation: BackendArrivalBackgroundInvocation? { lock.withLock { command } }
    init(expected: Managed.Item, binding: Managed.Binding, required: Bool = true, beforeCommit: @escaping @Sendable () -> Void = {}) throws {
      self.expected = expected; self.binding = binding; self.beforeCommit = beforeCommit; self.required = required
      directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-control-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try CloudWire.canonical(expected.original).write(to: directory.appendingPathComponent("original.json"), options: .atomic)
    }
    func replace(_ entry: ArrivalEntry) throws {
      try lock.withLock { try CloudWire.canonical(entry).write(to: directory.appendingPathComponent("original.json"), options: .atomic) }
    }
    func close() throws { try FileManager.default.removeItem(at: directory) }
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { true }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { true }
    func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart {
      legacy.add(); throw Managed.Failure.ownerUnavailable
    }
    func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart {
      starts.add()
      beforeCommit()
      return try lock.withLock {
        let entry = try CloudWire.decode(ArrivalEntry.self, from: Data(contentsOf: directory.appendingPathComponent("original.json")))
        let actual = Managed.Item(subject: expected.subject, ownership: expected.ownership, original: entry)
        return try Managed.withCurrent(expected: expected, actual: actual, required: required, binding: binding, permit: permit) {
          observed = lease; command = invocation
          launches.add()
          return .started(runId: lease.leaseId)
        }
      }
    }
    func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws {
      // No OS process is created by this test owner.
      guard receipt == lease else { throw Managed.Failure.changed }
    }
  }

  private func lease(_ item: Managed.Item, itemId: String? = nil, deviceId: String? = nil,
    hash: String? = nil, fence: String = "7") -> BackendArrivalBackgroundLeaseV2 {
    .init(leaseId: "32000000-0000-4000-8000-000000000004", itemId: itemId ?? item.original.recordId,
      deviceId: deviceId ?? device, requestId: "32000000-0000-4000-8000-000000000005",
      definitionHash: hash ?? item.original.rawSha256, fence: fence)
  }

  private func start(_ item: Managed.Item, bound: Managed.Binding, execution: Execution, permit: Permit,
    receipt: BackendArrivalBackgroundLeaseV2? = nil,
    secret: @escaping @Sendable (String) async throws -> String? = { _ in throw Managed.Failure.ownerUnavailable }) async throws -> BackendArrivalBackgroundStart {
    try await Managed.start(expected: item, paths: paths(), secret: secret,
      lease: receipt ?? lease(item), permit: permit, execution: execution, deviceId: device, binding: bound)
  }

  func testAutomaticStartConsumesFullV2ReceiptAndRealPermit() async throws {
    let expected = try item()
    let bound = try binding([source([expected])])
    let permit = Permit(binding: bound)
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    let receipt = lease(expected)
    let answer = try await start(expected, bound: bound, execution: execution, permit: permit, receipt: receipt)
    XCTAssertEqual(answer, .started(runId: receipt.leaseId))
    XCTAssertEqual(execution.receipt, receipt)
    XCTAssertNotEqual(receipt.requestId, expected.original.versionId)
    XCTAssertEqual(permit.calls.count, 1)
    XCTAssertEqual(execution.launches.count, 1)
    XCTAssertEqual(execution.legacy.count, 0)
    XCTAssertEqual(execution.invocation?.arguments, ["opaque text /Users/unchanged", "/fixture/home/file"])
  }

  func testNativePermitRefusalCannotCreateExecution() async throws {
    let expected = try item()
    let bound = try binding([source([expected])])
    let permit = Permit(binding: bound, allowed: false)
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    await assertFailure { try await self.start(expected, bound: bound, execution: execution, permit: permit) }
    XCTAssertEqual(execution.launches.count, 0)
    XCTAssertNil(execution.receipt)
  }

  func testWrongReceiptFieldsAndNoncanonicalFenceRefuseBeforeOwner() async throws {
    let expected = try item()
    let bound = try binding([source([expected])])
    let permit = Permit(binding: bound)
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    let receipts = [lease(expected, itemId: "other"), lease(expected, deviceId: UUID().uuidString),
      lease(expected, hash: String(repeating: "0", count: 64)), lease(expected, fence: "0"),
      lease(expected, fence: "01"), lease(expected, fence: "-1"), lease(expected, fence: "9223372036854775808")]
    for receipt in receipts {
      await assertFailure { try await self.start(expected, bound: bound, execution: execution, permit: permit, receipt: receipt) }
    }
    XCTAssertEqual(execution.starts.count, 0)
    XCTAssertEqual(permit.calls.count, 0)
  }

  func testAccountAndAttachmentCancellationAtPhysicalCommit() async throws {
    for revokeAccount in [true, false] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), expected = try item()
      let bound = try binding([source([expected])], account: account, attachment: attachment)
      let execution = try Execution(expected: expected, binding: bound, beforeCommit: {
        if revokeAccount { account.invalidate() } else { attachment.invalidate() }
      })
      defer { try? execution.close() }
      let permit = Permit(binding: bound)
      await assertFailure { try await self.start(expected, bound: bound, execution: execution, permit: permit) }
      XCTAssertEqual(execution.launches.count, 0)
      XCTAssertEqual(permit.calls.count, 0)
    }
  }

  func testOriginalReplacementBetweenReadAndControlCannotLaunch() async throws {
    let expected = try item()
    let bound = try binding([source([expected])])
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    let replacement = try item(version: "32000000-0000-4000-8000-000000000006")
    try execution.replace(replacement.original)
    await assertFailure { try await self.start(expected, bound: bound, execution: execution, permit: Permit(binding: bound)) }
    XCTAssertEqual(execution.launches.count, 0)
    let readback = try CloudWire.decode(ArrivalEntry.self, from: Data(contentsOf: execution.directory.appendingPathComponent("original.json")))
    XCTAssertEqual(readback, replacement.original)
  }

  func testMissingSecretRefusesWithoutPhysicalOwnerOrPlaintextFallback() async throws {
    let expected = try item(definition(env: ["TOKEN": .secretRef("opaque-reference")]))
    let bound = try binding([source([expected])])
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    let reads = Count()
    await assertFailure {
      try await self.start(expected, bound: bound, execution: execution, permit: Permit(binding: bound), secret: { _ in reads.add(); return nil })
    }
    XCTAssertEqual(reads.count, 1)
    XCTAssertEqual(execution.starts.count, 0)
  }

  func testSignOutDuringScalarSecretResolutionRefusesLaunch() async throws {
    let expected = try item(definition(env: ["TOKEN": .secretRef("opaque-reference")]))
    let account = CloudArrivalWriteLifetime()
    let bound = try binding([source([expected])], account: account)
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    await assertFailure {
      try await self.start(expected, bound: bound, execution: execution, permit: Permit(binding: bound), secret: { _ in
        account.invalidate(); return "synthetic-scalar"
      })
    }
    XCTAssertEqual(execution.starts.count, 0)
  }

  func testBinOriginalIsRejectedBeforeDecodingOrExecution() async throws {
    let original = try item().original
    let removed = ArrivalRemoval(intentId: "32000000-0000-4000-8000-000000000007", by: device, at: 1234)
    let entry = ArrivalEntry(kind: original.kind, recordId: original.recordId, projectId: nil, rootId: nil,
      versionId: original.versionId, parents: original.parents, originDeviceId: original.originDeviceId,
      modifiedAt: original.modifiedAt, storageClass: original.storageClass, keyEpoch: original.keyEpoch,
      platforms: original.platforms, payloadType: original.payloadType, payload: CloudValue(.null),
      rawBytes: .zero, rawSha256: original.rawSha256, slices: [], removed: removed)
    let removedItem = Managed.Item(subject: subject, ownership: .appCreated, original: entry)
    let bound = try binding([source([removedItem])])
    await assertFailure { try await bound.inventory(paths: self.paths()) }
    let execution = try Execution(expected: removedItem, binding: bound)
    defer { try? execution.close() }
    await assertFailure { try await self.start(removedItem, bound: bound, execution: execution, permit: Permit(binding: bound)) }
    XCTAssertEqual(execution.starts.count, 0)
  }

  private actor ReadStage {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private var active = false
    private var finished = false
    func read() async throws -> Managed.Inventory {
      active = true; entered?.resume(); entered = nil
      await withTaskCancellationHandler {
        await withCheckedContinuation { waiter in
          if Task.isCancelled { waiter.resume() } else { continuation = waiter }
        }
      } onCancel: { Task { await self.cancel() } }
      active = false; finished = true
      try Task.checkCancellation()
      return .complete([])
    }
    func waitEntered() async {
      if active { return }
      await withCheckedContinuation { entered = $0 }
    }
    func cancel() { continuation?.resume(); continuation = nil }
    func drained() -> Bool { finished && !active && continuation == nil }
  }

  func testCancelledSupplierDrainsItsExactStageBeforeReturning() async throws {
    let stage = ReadStage()
    let bound = try binding([.init(id: "stage", read: { _, _ in try await stage.read() })])
    let paths = try paths()
    let task = Task { try await bound.inventory(paths: paths) }
    await stage.waitEntered()
    task.cancel()
    do { _ = try await task.value; XCTFail("Cancelled stage returned complete") }
    catch is CancellationError { }
    let drained = await stage.drained()
    XCTAssertTrue(drained)
  }

  private struct NoSessions: BackendDevSessionAccess {
    func openShell(folder: String, context: NativeRPCContext) async throws -> String { throw Managed.Failure.ownerUnavailable }
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws { throw Managed.Failure.ownerUnavailable }
    func output(sessionID: String, context: NativeRPCContext) async throws -> String { throw Managed.Failure.ownerUnavailable }
    func alive(sessionID: String) async -> Bool { false }
  }
  private struct NoPorts: BackendDevPortScanning {
    func scan(force: Bool) async throws -> [BackendDevPort] { [] }
  }
  private func devOwner() -> BackendDevServers {
    .init(files: BackendFilesystemService(authority: .init(scope: { _ in .local })), sessions: NoSessions(), ports: NoPorts())
  }

  func testActualRetainedDevOwnerOriginalFeedsAdapter() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-dev-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: local, current: {})
    let scope = BackendArrivalB8OwnerScope(subject: subject, device: device, epoch: 1, directory: directory,
      fence: fence, required: { _ in true })
    let owner = devOwner()
    try await owner.arrivalB8Bind(scope, file: directory.appendingPathComponent("definitions.json"))
    let definition = try definition()
    let original = try await owner.arrivalB8Admit(definition, device: device, epoch: 1, fence: fence)
    let supplier = Managed.Supplier(id: "actual-dev", read: { _, _ in
      let definitions = try await owner.arrivalB8Definitions()
      guard definitions == [definition] else { throw Managed.Failure.changed }
      return .complete([.init(subject: scope.subject, ownership: .registeredProject(self.root), original: original)])
    })
    let bound = try binding([supplier], account: account, attachment: local)
    let read = try await bound.inventory(paths: paths())
    XCTAssertEqual(read.first?.original, original)
    XCTAssertEqual(try read.first?.definition(), definition)
    // Reopening the real scratch owner must retain the exact original, not invent a scan revision.
    let reopened = devOwner()
    try await reopened.arrivalB8Bind(scope, file: directory.appendingPathComponent("definitions.json"))
    let bytes = try await reopened.arrivalB8Open("background:" + original.recordId, version: original.versionId)
    XCTAssertEqual(bytes, try CloudWire.canonical(original.payload))
  }

  func testUnreadableRealDevStoreCannotMasqueradeAsEmpty() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-damaged-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("definitions.json")
    try Data("damaged fixture".utf8).write(to: file)
    let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
    let scope = BackendArrivalB8OwnerScope(subject: subject, device: device, epoch: 1, directory: directory,
      fence: .init(account: account, local: local, current: {}), required: { _ in true })
    let owner = devOwner()
    let supplier = Managed.Supplier(id: "actual-dev", read: { _, _ in
      try await owner.arrivalB8Bind(scope, file: file)
      let definitions = try await owner.arrivalB8Definitions()
      guard definitions.isEmpty else { throw Managed.Failure.changed }
      return .complete([])
    })
    let bound = try binding([supplier], account: account, attachment: local)
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testScalarSecretIsResolvedOnlyIntoExecution() async throws {
    let expected = try item(definition(env: ["TOKEN": .secretRef("opaque-reference")]))
    let bound = try binding([source([expected])])
    let execution = try Execution(expected: expected, binding: bound)
    defer { try? execution.close() }
    let reads = Count()
    _ = try await start(expected, bound: bound, execution: execution, permit: Permit(binding: bound), secret: { reference in
      guard reference == "opaque-reference" else { throw Managed.Failure.changed }
      reads.add(); return "synthetic-scalar-value"
    })
    XCTAssertEqual(reads.count, 1)
    XCTAssertEqual(execution.invocation?.environment["TOKEN"], "synthetic-scalar-value")
    let bytes = try CloudWire.canonical(expected.original.payload)
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("synthetic-scalar-value"))
  }

  func testLateRealOwnerActivationDoesNotCacheAnEmptyAnswer() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g32-late-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let owner = devOwner()
    let bound = try binding([.init(id: "actual-dev", read: { _, _ in
      guard try await owner.arrivalB8Definitions().isEmpty else { throw Managed.Failure.changed }
      return .complete([])
    })])
    await assertFailure { try await bound.inventory(paths: self.paths()) }
    let scope = BackendArrivalB8OwnerScope(subject: subject, device: device, epoch: 1, directory: directory,
      fence: .init(account: bound.account, local: bound.attachment, current: {}), required: { _ in true })
    try await owner.arrivalB8Bind(scope, file: directory.appendingPathComponent("definitions.json"))
    let answer = try await bound.inventory(paths: paths())
    XCTAssertTrue(answer.isEmpty)
  }

  func testRegistrationRevisionChangeWithSameIdsInvalidatesCut() async throws {
    let reads = Count(), registered = root
    let bound = try Managed.Binding(subject: subject, account: .init(), attachment: .init(),
      requiredSuppliers: ["owner"], suppliers: [source([], id: "owner")], roots: {
        reads.add()
        return .init(revision: reads.count == 1 ? "original-revision" : "replacement-revision", roots: [registered])
      }, current: {})
    await assertFailure { try await bound.inventory(paths: self.paths()) }
  }

  func testCurrentLocalOptOutIsCheckedAtOwnerCommit() async throws {
    let expected = try item()
    let bound = try binding([source([expected])])
    let execution = try Execution(expected: expected, binding: bound, required: false)
    defer { try? execution.close() }
    await assertFailure { try await self.start(expected, bound: bound, execution: execution, permit: Permit(binding: bound)) }
    XCTAssertEqual(execution.launches.count, 0)
    let actual = try CloudWire.decode(ArrivalEntry.self, from: Data(contentsOf: execution.directory.appendingPathComponent("original.json")))
    XCTAssertEqual(actual, expected.original)
  }

}
