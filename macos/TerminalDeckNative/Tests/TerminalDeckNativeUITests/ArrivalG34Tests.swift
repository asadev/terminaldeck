import AppKit
import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// WRITE-ONLY. Real W7/B10/page owners; synthetic service, accounts, receipts and keys.
/// Expanded cases are inventoried in the lane result, independently of declared methods.
@MainActor
final class ArrivalG34Tests: XCTestCase {
  nonisolated private static let device = "00000000-0000-4000-8000-000000000034"
  nonisolated private static let subject = "00000000-0000-4000-8000-000000000035"
  nonisolated private static let root = String(repeating: "a", count: 64)
  private enum Failure: Error { case unavailable, denied }

  private actor Gate {
    private var entered = false
    private var open = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func hold() async {
      entered = true
      arrival?.resume()
      arrival = nil
      guard !open else { return }
      await withCheckedContinuation { release = $0 }
    }

    func waitForEntry() async {
      guard !entered else { return }
      await withCheckedContinuation { arrival = $0 }
    }

    func resume() {
      open = true
      release?.resume()
      release = nil
    }
  }

  private actor Service {
    let page: CloudArrivalProgress.Page
    private(set) var fetches = 0
    private(set) var submissions = 0
    var failed = false
    var gate: Gate?

    init(_ page: CloudArrivalProgress.Page) { self.page = page }
    func setFailure(_ value: Bool) { failed = value }
    func pause(_ gate: Gate) { self.gate = gate }
    func check() async throws {
      if let gate { await gate.hold() }
      if failed { throw Failure.unavailable }
    }
    func fetch() throws -> CloudArrivalProgress.Page {
      fetches += 1
      if failed { throw Failure.unavailable }
      return page
    }
    func submit(_ report: ArrivalProgressReport) -> ArrivalProgressAccepted {
      submissions += 1
      return .init(requestId: report.requestId, accepted: true, reportSeq: report.reportSeq, asOf: 5000)
    }
  }

  @MainActor private final class Slot {
    var owner: NativeArrivalB10ProgressOwner?
  }

  @MainActor private final class Fixture {
    let directory: URL
    let journal: URL
    let lifetime = CloudArrivalWriteLifetime()
    let service: Service
    let progress: BackendArrivalW7Progress
    let presentation = NativeArrivalWavePresentation()
    let slot: Slot
    let store: NativeArrivalStore
    let binding: NativeArrivalW7ProgressBinding

    init(page: CloudArrivalProgress.Page, subject: String = ArrivalG34Tests.subject,
      projectName: String = "Scratch project",
      store supplied: NativeArrivalStore? = nil, slot suppliedSlot: Slot? = nil) throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g34-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      journal = directory.appendingPathComponent("progress-v2.json")
      let journal = journal, service = Service(page), lifetime = lifetime
      self.service = service
      let key = P256.Signing.PrivateKey()
      progress = BackendArrivalW7Progress(subject: subject, deviceId: ArrivalG34Tests.device,
        lifetime: lifetime, ports: .init(check: { try await service.check() }, fetch: { _, _, _ in
          try await service.fetch()
        }, presentation: { _ in
          .init(labels: .init(projects: ["project": projectName], devices: [ArrivalG34Tests.device: "Scratch Mac"]))
        }, sign: { data in BackendCloudAccountIdentity.base64(try key.signature(for: data).rawRepresentation) },
        submit: { report in await service.submit(report) }, save: { data in
          try data.write(to: journal, options: .atomic)
        }, load: {
          guard FileManager.default.fileExists(atPath: journal.path) else { return nil }
          return try Data(contentsOf: journal)
        }, now: { 5000 }))
      let slot = suppliedSlot ?? Slot()
      self.slot = slot
      let store = supplied ?? NativeArrivalStore(codeOwner: { [weak slot] in slot?.owner })
      self.store = store
      binding = NativeArrivalW7ProgressBinding(progress: progress, check: { try lifetime.check() },
        localContext: { .init(caller: .nativeApp, ownerID: "g34-person") },
        perform: { _, _ in throw Failure.denied }, store: store, presentation: presentation)
      slot.owner = NativeArrivalB10ProgressOwner(subject: subject, lifetime: lifetime, progress: progress, binding: binding)
    }

    func close() async throws {
      await binding.stopAndDrain()
      await progress.stopAndDrain()
      try FileManager.default.removeItem(at: directory)
    }
  }

  private func counter(_ value: Int64) throws -> ArrivalCounter { try ArrivalCounter(value) }

  private func page(complete: Bool = true, absent: Bool = false, zero: Bool = false) throws -> CloudArrivalProgress.Page {
    let n: Int64 = zero ? 0 : 2
    let missing: Int64 = absent && !zero ? 1 : 0
    let counts = ArrivalProgressCounts(items: try counter(n), bytes: try counter(n * 10),
      arrivedItems: try counter(n - missing), arrivedBytes: try counter((n - missing) * 10),
      arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero,
      transferBytesDone: .zero, transferBytesTotal: .zero, etaSeconds: nil,
      notHereItems: try counter(missing), notHereBytes: try counter(missing * 10))
    let absence = absent ? ArrivalLocalAbsence(items: try counter(missing), bytes: try counter(missing * 10),
      reason: "not_on_this_device", verified: true) : nil
    let row = ArrivalProgressSnapshotRow(kind: "code", projectId: "project", targetRoot: Self.root,
      verifiedRoot: absent ? nil : Self.root, items: counts.items, bytes: counts.bytes,
      arrivedItems: counts.arrivedItems, arrivedBytes: counts.arrivedBytes, arrivingItems: .zero,
      arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero,
      transferBytesTotal: .zero, state: !complete ? "checking" : absent ? "waiting" : "here", reason: absent ? "not_on_this_device" : "",
      neededBytes: nil, etaSeconds: nil, verifiedAt: absent ? nil : 1000, localAbsence: absence)
    let presence = ArrivalPresence(observedAt: 1000, stale: false)
    let device = ArrivalProgressDevice(deviceId: Self.device, mode: "full", generation: try counter(7),
      verified: !absent, remainingBytes: .zero, lastReportAt: 1000, requiredSetComplete: true, presence: presence)
    return .init(snapshot: .init(requestId: UUID().uuidString.lowercased(), generation: try counter(7), asOf: 5000,
      catalogComplete: complete, deviceId: Self.device, mode: "full", totals: counts, rows: [row], devices: [device], nextCursor: nil,
      requiredSetComplete: absent, presence: presence))
  }

  private func fact(_ reason: BackendArrivalCode.Wait? = nil, phase: BackendArrivalCode.Phase = .waiting,
    repo: String = "repository", direction: BackendArrivalCode.Direction = .upload,
    publication: BackendArrivalCode.Published? = nil) -> BackendArrivalCode.Status {
    .init(key: .init(projectId: "project", rootId: "root", repoId: repo), phase: phase, direction: direction,
      publication: publication, snapshotId: "00000000-0000-4000-8000-000000000037", reason: reason, providerId: nil)
  }

  private func fixture(complete: Bool = true, absent: Bool = false, zero: Bool = false) throws -> Fixture {
    try Fixture(page: page(complete: complete, absent: absent, zero: zero))
  }

  func testExistingBindingReadsTheSameRetainedCodeOwner() async throws {
    let f = try fixture()
    let actual = fact(.busy)
    try await f.progress.codeStatus(actual)
    try await f.binding.start()
    XCTAssertEqual(f.store.localCode, [actual])
    XCTAssertEqual(f.store.model?.labels.projects[actual.key.projectId], "Scratch project")
    XCTAssertEqual(f.presentation.profileProgress(Self.device), "Has everything")
    XCTAssertEqual(f.store.model?.totals.bytes.value, 20)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.journal.path))
    try await f.close()
  }

  func testDefaultStoreResolvesTheActualRetainedProductionSlot() async throws {
    let graph = try await ArrivalB10CompositionTests.Fixture()
    let previous = NativeArrivalWave.liveOwners
    NativeArrivalWave.liveOwners = { graph.context.owners }
    defer { NativeArrivalWave.liveOwners = previous }
    let f = try Fixture(page: page(), store: NativeArrivalStore())
    graph.production.arrivalB10ProgressOwner = f.slot.owner
    try await f.progress.codeStatus(fact(.objects))
    try await f.binding.start()
    XCTAssertEqual(f.store.localCode?.first?.reason, .objects)
    XCTAssertTrue(graph.production.arrivalB10ProgressOwner?.progress === f.progress)
    try await f.close()
    try await graph.close()
  }

  func testInjectedLegacyPageDoesNotImplicitlyReadProductionCode() async throws {
    let graph = try await ArrivalB10CompositionTests.Fixture()
    let f = try fixture()
    graph.production.arrivalB10ProgressOwner = f.slot.owner
    try await f.progress.codeStatus(fact(.busy))
    let previous = NativeArrivalWave.liveOwners
    NativeArrivalWave.liveOwners = { graph.context.owners }
    defer { NativeArrivalWave.liveOwners = previous }
    let model = try CloudArrivalProgress.reduce([page()])
    let injected = NativeArrivalStore(page: ArrivalPagePort(read: { _ in model }))
    await injected.refresh()
    XCTAssertNil(injected.localCode)
    XCTAssertEqual(injected.localCodeProblem, "Local code details are unavailable")
    XCTAssertEqual(injected.model, model)
    injected.detach()
    try await f.close()
    try await graph.close()
  }

  func testCodeOwnerEventUpdatesExistingPageWithoutAnotherSubscription() async throws {
    let f = try fixture()
    try await f.binding.start()
    let owner = try XCTUnwrap(f.slot.owner)
    try await owner.code(fact(.onlyOnThisDevice))
    XCTAssertEqual(f.store.localCode?.map(NativeArrivalWords.code), ["Only on this Mac"])
    try await owner.code(fact(.submodule))
    XCTAssertEqual(f.store.localCode?.count, 1)
    XCTAssertEqual(f.store.localCode?.first?.reason, .submodule)
    let fetches = await f.service.fetches
    XCTAssertEqual(fetches, 3)
    try await f.close()
  }

  func testLocalFactsNeverRecalculateSignedTotalsOrCreateRates() async throws {
    let f = try fixture(absent: true)
    try await f.binding.start()
    let before = try XCTUnwrap(f.store.model)
    let claimed = BackendArrivalCode.Published(generation: try counter(999), targetRoot: String(repeating: "b", count: 64))
    try await f.progress.codeStatus(fact(phase: .restored, publication: claimed))
    await f.store.refresh()
    XCTAssertEqual(f.store.model?.totals, before.totals)
    XCTAssertEqual(f.store.model?.generation, before.generation)
    XCTAssertEqual(f.store.model?.state, before.state)
    XCTAssertEqual(f.store.model?.totals.notHereItems.value, 1)
    XCTAssertEqual(f.store.model?.totals.arrivedItems.value, 1)
    XCTAssertNil(f.store.model?.totals.etaSeconds)
    let submissions = await f.service.submissions
    XCTAssertEqual(submissions, 0)
    try await f.close()
  }

  func testAllOwnerWaitReasonsKeepDistinctHonestWords() {
    // Eleven expanded scenarios, one per current owner reason.
    let cases: [(BackendArrivalCode.Wait, String)] = [
      (.unlock, "Waiting · unlock"), (.source, "Waiting · source unavailable"),
      (.authentication, "Waiting · repository sign-in"), (.objects, "Waiting · repository objects"),
      (.disk, "Waiting · space"), (.busy, "Waiting · repository in use"),
      (.submodule, "Waiting · submodule"), (.transfer, "Waiting · transfer"),
      (.notOnThisDevice, "Not on this Mac"), (.syncOff, "Sync is off"),
      (.onlyOnThisDevice, "Only on this Mac")
    ]
    for (reason, expected) in cases {
      XCTAssertEqual(NativeArrivalWords.code(fact(reason)), expected)
    }
  }

  func testOwnerPhasesAndDirectionsAreNotCompletionCounters() {
    // Eight expanded scenarios; available/restored require owner publication evidence.
    let cases: [(BackendArrivalCode.Phase, BackendArrivalCode.Direction, String)] = [
      (.queued, .upload, "Queued for upload"), (.queued, .download, "Queued for download"),
      (.capturing, .upload, "Reading repository"), (.publishing, .upload, "Uploading repository"),
      (.restoring, .download, "Restoring repository"), (.available, .upload, "Checking Cloud receipt"),
      (.restored, .download, "Checking restore receipt"), (.waiting, .download, "Waiting")
    ]
    for (phase, direction, expected) in cases {
      XCTAssertEqual(NativeArrivalWords.code(fact(phase: phase, direction: direction)), expected)
    }
  }

  func testPublicationLabelsStillDoNotClaimWholeDeviceCompletion() throws {
    let publication = BackendArrivalCode.Published(generation: try counter(7), targetRoot: Self.root)
    XCTAssertEqual(NativeArrivalWords.code(fact(phase: .available, publication: publication)), "Available in Cloud")
    XCTAssertEqual(NativeArrivalWords.code(fact(phase: .restored, publication: publication)), "Restored on this Mac")
    XCTAssertEqual(NativeArrivalWords.code(fact(.onlyOnThisDevice, phase: .available, publication: publication)), "Only on this Mac")
  }

  func testTwoRepositoriesInOneProjectKeepTheirDistinctOwnerKeys() async throws {
    let f = try fixture()
    try await f.progress.codeStatus(fact(.busy, repo: "second"))
    try await f.progress.codeStatus(fact(.objects, repo: "first"))
    try await f.binding.start()
    XCTAssertEqual(f.store.localCode?.map(\.key.repoId), ["first", "second"])
    XCTAssertEqual(f.store.localCode?.map(NativeArrivalWords.code), ["Waiting · repository objects", "Waiting · repository in use"])
    XCTAssertEqual(f.store.model?.totals.items.value, 2)
    try await f.close()
  }

  func testEmptyOwnerFactsDoNotBecomeACompleteInventoryClaim() async throws {
    let f = try fixture(zero: true)
    try await f.binding.start()
    XCTAssertEqual(f.store.localCode, [])
    XCTAssertNil(f.store.localCodeProblem)
    XCTAssertEqual(f.store.model?.totals.items, .zero)
    XCTAssertTrue(f.store.model?.catalogComplete == true)
    try await f.close()
  }

  func testIncompleteCatalogStaysCheckingEvenWithAvailableCodeFacts() async throws {
    let f = try fixture(complete: false)
    try await f.progress.codeStatus(fact(phase: .available,
      publication: .init(generation: try counter(7), targetRoot: Self.root)))
    try await f.binding.start()
    XCTAssertEqual(f.store.model?.state, .checking)
    XCTAssertEqual(NativeArrivalWords.summary(try XCTUnwrap(f.store.model)), "Checking")
    XCTAssertEqual(f.store.localCode?.count, 1)
    try await f.close()
  }

  func testUnavailablePageCannotBeShownAsEmptyCodeOrZeroCloud() async throws {
    let f = try fixture()
    await f.service.setFailure(true)
    try await f.binding.start()
    XCTAssertNil(f.store.model)
    XCTAssertNil(f.store.localCode)
    XCTAssertNotNil(f.store.problem)
    try await f.close()
  }

  func testAbsentCodeOwnerIsUnavailableRatherThanAnEmptyFactSet() async throws {
    let f = try fixture()
    f.slot.owner = nil
    try await f.binding.start()
    XCTAssertNotNil(f.store.model)
    XCTAssertNil(f.store.localCode)
    XCTAssertEqual(f.store.localCodeProblem, "Local code details are unavailable")
    try await f.close()
  }

  func testFailureOfLocalDetailReadDoesNotEraseServiceTotals() async throws {
    let f = try fixture()
    let model = try CloudArrivalProgress.reduce([page()])
    let service = f.service
    let page = ArrivalPagePort(read: { _ in
      await service.setFailure(true)
      return model
    })
    f.store.attach(page: page)
    await f.store.refresh()
    XCTAssertEqual(f.store.model, model)
    XCTAssertNil(f.store.localCode)
    XCTAssertEqual(f.store.localCodeProblem, "Could not read local code details")
    f.store.detach()
    try await f.close()
  }

  func testFactoryOffFreeAndAbsentOwnerNeverActivateLocalDetails() async throws {
    // Four expanded admission cases, using the retained scratch composition fixture.
    for flags in [(false, true, true), (true, false, true), (true, true, false), (false, false, false)] {
      let f = try await ArrivalB10CompositionTests.Fixture(enabled: flags.0, entitled: flags.1, hasOwners: flags.2)
      let previous = NativeArrivalStore.shared.page
      let revision = NativeArrivalStore.shared.bindingRevision
      let attachment = try await TDArrivalW7ProgressFactory.make(f.context)
      try await attachment.start()
      XCTAssertNil(f.production.arrivalB10ProgressOwner)
      XCTAssertTrue(NativeArrivalStore.shared.page === previous)
      XCTAssertEqual(NativeArrivalStore.shared.bindingRevision, revision)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.context.shared.directory.path))
      await attachment.stop()
      try await f.close()
    }
  }

  func testLegacyUnattachedStoreDoesNotEvenResolveAnArrivalOwner() async {
    var lookups = 0
    let store = NativeArrivalStore(codeOwner: { lookups += 1; return nil })
    await store.refresh()
    XCTAssertFalse(store.attached)
    XCTAssertNil(store.localCode)
    XCTAssertEqual(lookups, 0)
    _ = NativeArrivalView(store: store).body
  }

  func testExplicitRemoteDeviceQueryDoesNotReadLocalCodeFacts() async throws {
    let f = try fixture()
    let model = try CloudArrivalProgress.reduce([page()])
    let service = f.service
    f.store.attach(page: ArrivalPagePort(read: { _ in
      await service.setFailure(true)
      return model
    }))
    await f.store.refresh(.init(deviceId: "00000000-0000-4000-8000-000000000099"))
    XCTAssertEqual(f.store.model, model)
    XCTAssertNil(f.store.localCode)
    XCTAssertNil(f.store.localCodeProblem)
    f.store.detach()
    try await f.close()
  }

  func testDetachClearsOnlyProjectionAndPreservesOwnerFactsAndJournal() async throws {
    let f = try fixture()
    let sentinel = Data("retained-journal".utf8)
    try sentinel.write(to: f.journal)
    let actual = fact(.notOnThisDevice)
    try await f.progress.codeStatus(actual)
    try await f.binding.start()
    f.store.detach()
    XCTAssertNil(f.store.localCode)
    XCTAssertNil(f.store.localCodeProblem)
    let facts = try await f.progress.codeStatuses()
    XCTAssertEqual(facts, [actual])
    XCTAssertEqual(try Data(contentsOf: f.journal), sentinel)
    try await f.close()
  }

  func testAccountRevocationDuringDetailReadRejectsFinalProjection() async throws {
    let f = try fixture()
    try await f.progress.codeStatus(fact(.busy))
    let model = try CloudArrivalProgress.reduce([page()])
    f.store.attach(page: ArrivalPagePort(read: { _ in model }))
    let gate = Gate()
    await f.service.pause(gate)
    let task = Task { await f.store.refresh() }
    await gate.waitForEntry()
    f.lifetime.invalidate()
    await gate.resume()
    await task.value
    XCTAssertNil(f.store.localCode)
    f.store.detach()
    try await f.close()
  }

  func testAttachmentDetachDuringDetailReadRejectsFinalProjection() async throws {
    let f = try fixture()
    try await f.progress.codeStatus(fact(.busy))
    let model = try CloudArrivalProgress.reduce([page()])
    f.store.attach(page: ArrivalPagePort(read: { _ in model }))
    let gate = Gate()
    await f.service.pause(gate)
    let task = Task { await f.store.refresh() }
    await gate.waitForEntry()
    f.store.detach()
    await gate.resume()
    await task.value
    XCTAssertNil(f.store.localCode)
    XCTAssertNil(f.store.model)
    try await f.close()
  }

  func testCallerCancellationDuringDetailReadRejectsFinalProjection() async throws {
    let f = try fixture()
    try await f.progress.codeStatus(fact(.busy))
    let model = try CloudArrivalProgress.reduce([page()])
    f.store.attach(page: ArrivalPagePort(read: { _ in model }))
    let gate = Gate()
    await f.service.pause(gate)
    let task = Task { await f.store.refresh() }
    await gate.waitForEntry()
    task.cancel()
    await gate.resume()
    await task.value
    XCTAssertNil(f.store.localCode)
    f.store.detach()
    try await f.close()
  }

  func testReplacingRetainedOwnerBeforeCommitCannotLeakAnotherAccountFacts() async throws {
    let old = try fixture()
    try await old.progress.codeStatus(fact(.busy))
    let model = try CloudArrivalProgress.reduce([page()])
    old.store.attach(page: ArrivalPagePort(read: { _ in model }))
    let gate = Gate()
    await old.service.pause(gate)
    let task = Task { await old.store.refresh() }
    await gate.waitForEntry()
    let new = try Fixture(page: page(), subject: "00000000-0000-4000-8000-000000000036", slot: old.slot)
    await gate.resume()
    await task.value
    XCTAssertNil(old.store.localCode)
    old.store.detach()
    try await old.close()
    try await new.close()
  }

  func testOldBindingStopCannotClearNewAttachmentFacts() async throws {
    let old = try fixture()
    try await old.progress.codeStatus(fact(.busy))
    try await old.binding.start()
    let new = try Fixture(page: page(), subject: "00000000-0000-4000-8000-000000000036",
      store: old.store, slot: old.slot)
    let actual = fact(.submodule)
    try await new.progress.codeStatus(actual)
    try await new.binding.start()
    await old.binding.stopAndDrain()
    XCTAssertEqual(new.store.localCode, [actual])
    XCTAssertTrue(new.store.attached)
    try await old.close()
    try await new.close()
  }

  func testStopAndDrainEndsOnlyItsRefreshAndDoesNotAddStagesOrSubscriptions() async throws {
    let f = try fixture()
    try await f.binding.start()
    let gate = Gate()
    await f.service.pause(gate)
    let event = Task { try await f.binding.event("arrival.changed") }
    await gate.waitForEntry()
    let stop = Task { await f.binding.stopAndDrain() }
    f.binding.stop()
    await gate.resume()
    try await event.value
    await stop.value
    XCTAssertFalse(f.store.attached)
    XCTAssertNil(f.store.localCode)
    let fetches = await f.service.fetches
    try await f.binding.event("arrival.changed")
    let after = await f.service.fetches
    XCTAssertEqual(after, fetches)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.journal.path))
    try await f.close()
  }

  func testExistingStatusToolAndPageConsumeTheSameLocalFact() async throws {
    let f = try fixture()
    let actual = fact(.busy)
    try await f.progress.codeStatus(actual)
    try await f.binding.start()
    let tools = try f.progress.tools(access: access(), requireUnrestricted: { _ in }, perform: { _, _ in throw Failure.denied })
    let status = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    let reply = try await status.handler(call(status.id), .object([]))
    XCTAssertFalse(reply.isError)
    let code = try XCTUnwrap(reply.structuredContent?["code"].elements?.first)
    XCTAssertEqual(code["project"].string, actual.key.projectId)
    XCTAssertEqual(code["reason"].string, actual.reason?.rawValue)
    XCTAssertEqual(f.store.localCode, [actual])
    XCTAssertFalse(tools.contains { $0.id.lowercased().contains("bin") })
    try await f.close()
  }

  func testRestrictedToolCannotUseDetailPresentationToFetchWholeAccount() async throws {
    let f = try fixture()
    let tools = try f.progress.tools(access: access(), requireUnrestricted: { _ in throw Failure.denied },
      perform: { _, _ in throw Failure.denied })
    let status = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    do {
      _ = try await status.handler(call(status.id), .object([]))
      XCTFail("A detail projection must never widen caller reach")
    } catch { XCTAssertTrue(error is Failure) }
    let fetches = await f.service.fetches
    XCTAssertEqual(fetches, 0)
    XCTAssertNil(f.store.localCode)
    try await f.close()
  }

  func testBinSelectionIsRefusedBeforeAnyProgressOwnerRead() async throws {
    let f = try fixture()
    let tools = try f.progress.tools(access: access(), requireUnrestricted: { _ in },
      perform: { _, _ in throw Failure.denied })
    let status = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    do {
      _ = try await status.handler(call(status.id), .object([.init("bin", .string("true"))]))
      XCTFail("No Bin selection belongs to the progress page or its tool")
    } catch { XCTAssertTrue(error is BackendDeckCoreSecurityRefusal) }
    let fetches = await f.service.fetches
    XCTAssertEqual(fetches, 0)
    XCTAssertNil(f.store.localCode)
    try await f.close()
  }

  func testLightDarkAndNarrowDetailLayoutUsesTheSameRealWords() async throws {
    // Six expanded offscreen rendering cases: two themes by three widths, no app launch.
    let f = try Fixture(page: page(), projectName: "A long registered project name with spaces that needs to wrap on a narrow page")
    try await f.progress.codeStatus(fact(.busy))
    try await f.binding.start()
    let actual = try XCTUnwrap(f.store.localCode?.first)
    let model = try XCTUnwrap(f.store.model)
    for scheme in [ColorScheme.light, .dark] {
      for width: CGFloat in [240, 360, 560] {
        let view = NativeArrivalCodeDetail(name: NativeArrivalWords.codeProject(actual, model: model),
          status: NativeArrivalWords.code(actual))
          .frame(width: width).environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: view)
        renderer.proposedSize = .init(width: width, height: nil)
        let image = renderer.nsImage
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.size.width, width)
        XCTAssertGreaterThan(image?.size.height ?? 0, DeckSettingsLook.rowHeight)
      }
    }
    try await f.close()
  }

  func testMissingProjectLabelDoesNotExposeOpaqueProjectRootOrRepositoryIDs() throws {
    let actual = fact(.busy)
    let model = try CloudArrivalProgress.reduce([page()])
    XCTAssertEqual(NativeArrivalWords.codeProject(actual, model: model), "Project")
    let named = try CloudArrivalProgress.reduce([page()], labels: .init(projects: ["project": "  Scratch\nProject  "]))
    XCTAssertEqual(NativeArrivalWords.codeProject(actual, model: named), "ScratchProject")
  }

  func testProjectionPreservesOriginalSnapshotAndReceiptWithoutAuthoringARevision() async throws {
    let f = try fixture()
    let original = fact(phase: .available, publication: .init(generation: try counter(7), targetRoot: Self.root))
    try await f.progress.codeStatus(original)
    try await f.binding.start()
    await f.store.refresh()
    let projected = try XCTUnwrap(f.store.localCode?.first)
    XCTAssertEqual(projected, original)
    XCTAssertEqual(projected.snapshotId, original.snapshotId)
    XCTAssertEqual(projected.publication, original.publication)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.journal.path))
    try await f.close()
  }

  func testSourceKeepsExistingCloudProfilePlacementTokensAndNoMutationOrBinDoor() throws {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("Sources/TerminalDeckNative/NativeArrivalView.swift")
    let view = try String(contentsOf: source, encoding: .utf8)
    XCTAssertTrue(view.contains("localCode(model)"))
    XCTAssertTrue(view.contains("ForEach(facts, id: \\.key)"))
    XCTAssertTrue(view.contains("DeckTokens.Spacing.s4"))
    XCTAssertTrue(view.contains("DeckTokens.textSecondary"))
    XCTAssertTrue(view.contains("NativeCloudSettings.devicesListID"))
    for forbidden in ["Sidebar", "List(model.devices", "Timer(", "Bin", "Color(red:", "Task.detached"] {
      XCTAssertFalse(view.contains(forbidden), forbidden)
    }
  }

  private func access() -> BackendDeckToolsAppAccess {
    .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, folder in folder }, session: { _, _ in .null },
      runnableProject: { _, project in project }, rpc: { _ in .init(caller: .page, ownerID: "g34-tool") },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
  }

  private func call(_ id: String) -> BackendMCPCallContext {
    .init(sessionID: "g34", machineID: "scratch", projectRoot: nil, attended: true,
      allowedTools: [id], allowedTiers: [.read], cancellation: .init())
  }
}
