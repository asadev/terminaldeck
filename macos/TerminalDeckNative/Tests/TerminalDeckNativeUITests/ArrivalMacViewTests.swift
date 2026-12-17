import AppKit
import Observation
import SwiftUI
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Synthetic page/action ports only. Hidden native hosts never launch the app, its host or providers.
@MainActor final class ArrivalMacViewTests: XCTestCase {
  private typealias P = CloudArrivalProgress
  private let device = "00000000-0000-4000-8000-000000000001"
  private let request = "00000000-0000-4000-8000-000000000002"
  private let root = String(repeating: "a", count: 64)
  private let codex = NativeArrivalStore.SignIn(provider: "codex", name: "Codex")

  private enum InjectedFailure: Error, Sendable { case read, action }
  private actor Calls {
    var reads: [ArrivalPageQuery] = []
    var actions: [ArrivalPageAction] = []
    var failsRead = false
    var failsAction = false
    func read(_ query: ArrivalPageQuery, model: P.Model) throws -> P.Model {
      reads.append(query)
      if failsRead { throw InjectedFailure.read }
      return model
    }
    func action(_ action: ArrivalPageAction) throws {
      actions.append(action)
      if failsAction { throw InjectedFailure.action }
    }
    func fail(read: Bool = false, action: Bool = false) {
      failsRead = read
      failsAction = action
    }
  }
  private actor PendingRead {
    private var pending: CheckedContinuation<P.Model, any Error>?
    private var notification: CheckedContinuation<Void, Never>?
    private var began = false
    private var requests = 0
    func takeFirst() -> Bool {
      requests += 1
      return requests == 1
    }
    func read() async throws -> P.Model {
      try await withCheckedThrowingContinuation { continuation in
        pending = continuation
        began = true
        notification?.resume()
        notification = nil
      }
    }
    func started() async {
      if began { return }
      await withCheckedContinuation { notification = $0 }
    }
    func finish(_ model: P.Model) {
      pending?.resume(returning: model)
      pending = nil
    }
    func fail() {
      pending?.resume(throwing: InjectedFailure.read)
      pending = nil
    }
  }
  @MainActor @Observable final class Prompts {
    var required: [NativeArrivalStore.SignIn] = []
  }

  private func c(_ n: Int64) throws -> ArrivalCounter { try ArrivalCounter(n) }
  private func row(_ kind: String, project: String? = nil, items: Int64 = 0, bytes: Int64 = 0,
                   here: Int64 = 0, hereBytes: Int64 = 0, waiting: Bool = false, reason: String = "queued",
                   absence: ArrivalLocalAbsence? = nil) throws -> ArrivalProgressSnapshotRow {
    let left = items - here - (absence?.items.value ?? 0)
    let leftBytes = bytes - hereBytes - (absence?.bytes.value ?? 0)
    let complete = left == 0 && leftBytes == 0 && absence == nil
    return try ArrivalProgressSnapshotRow(kind: kind, projectId: project, targetRoot: root,
      verifiedRoot: complete ? root : nil, items: c(items), bytes: c(bytes), arrivedItems: c(here), arrivedBytes: c(hereBytes),
      arrivingItems: c(waiting ? 0 : left), arrivingBytes: c(waiting ? 0 : leftBytes),
      waitingItems: c(waiting ? left : 0), waitingBytes: c(waiting ? leftBytes : 0),
      transferBytesDone: c(hereBytes), transferBytesTotal: c(bytes - (absence?.bytes.value ?? 0)),
      state: complete ? "here" : waiting ? "waiting" : "arriving", reason: complete ? "" : reason,
      neededBytes: reason == "space" ? c(22_000_000_000) : nil,
      etaSeconds: complete ? 0 : waiting ? nil : 4200, verifiedAt: complete ? 1000 : nil, localAbsence: absence)
  }

  private func model(_ rows: [ArrivalProgressSnapshotRow], complete: Bool = true, stale: Bool = false,
                     mode: String = "full", ready: Bool = false, eta: Int64? = 4200,
                     requiredComplete: Bool = false, choices: P.DeviceChoices = .init()) throws -> P.Model {
    func sum(_ key: KeyPath<ArrivalProgressSnapshotRow, ArrivalCounter>) throws -> ArrivalCounter {
      try c(rows.reduce(0) { $0 + $1[keyPath: key].value })
    }
    let absentItems = try c(rows.reduce(0) { $0 + ($1.localAbsence?.items.value ?? 0) })
    let absentBytes = try c(rows.reduce(0) { $0 + ($1.localAbsence?.bytes.value ?? 0) })
    let totals = try ArrivalProgressCounts(items: sum(\.items), bytes: sum(\.bytes), arrivedItems: sum(\.arrivedItems),
      arrivedBytes: sum(\.arrivedBytes), arrivingItems: sum(\.arrivingItems), arrivingBytes: sum(\.arrivingBytes),
      waitingItems: sum(\.waitingItems), waitingBytes: sum(\.waitingBytes), transferBytesDone: sum(\.transferBytesDone),
      transferBytesTotal: sum(\.transferBytesTotal), etaSeconds: stale ? nil : eta, notHereItems: absentItems, notHereBytes: absentBytes)
    let verified = rows.allSatisfy { $0.state == "here" }
    let peer = try ArrivalProgressDevice(deviceId: device, mode: mode, generation: c(7), verified: verified,
      remainingBytes: c(totals.arrivingBytes.value + totals.waitingBytes.value), lastReportAt: 1000,
      requiredSetComplete: requiredComplete, presence: ArrivalPresence(observedAt: 1000, stale: stale), readyToOpen: ready)
    let page = try P.Page(snapshot: ArrivalProgressSnapshot(requestId: request, generation: c(7), asOf: 2000,
      catalogComplete: complete, deviceId: device, mode: mode, totals: totals, rows: rows, devices: [peer], nextCursor: nil,
      requiredSetComplete: requiredComplete, presence: peer.presence, readyToOpen: ready))
    return try P.reduce([page], labels: .init(projects: ["deck": "Moss Lab", "site": "Website"],
                                             devices: [device: "Studio Mac"]), choices: choices)
  }

  /// Final row/word fixture: all fifteen kinds in contract order, 41 of 77 decimal GB, two project leaves.
  private func catalog(blocked: Bool = false) throws -> P.Model {
    let gb: Int64 = 1_000_000_000
    let rows = try [
      row("memory", items: 4665, bytes: gb, here: 4665, hereBytes: gb),
      row("rules", items: 150, bytes: gb, here: 150, hereBytes: gb),
      row("seats", items: 78, bytes: gb, here: 78, hereBytes: gb),
      row("project-folders", project: "deck", items: 52_431, bytes: 44 * gb, here: 33_000, hereBytes: 28 * gb),
      row("project-folders", project: "site", items: 3000, bytes: 5 * gb),
      row("code", project: "deck", items: 557, bytes: 4 * gb),
      row("keys", items: 153, bytes: gb, here: 153, hereBytes: gb),
      row("ai-programs", items: 5, here: 5),
      row("chats", project: "deck", items: 6113, bytes: 20 * gb, here: 2750, hereBytes: 9 * gb,
          waiting: blocked, reason: blocked ? "space" : "queued"),
      row("settings"), row("tasks"), row("cloud-folder"), row("artifacts"), row("browser"), row("servers"), row("background")
    ]
    return try model(rows, eta: blocked ? nil : 4200)
  }

  private func store(_ answer: P.Model, calls: Calls = Calls(), prompts: Prompts? = nil) -> NativeArrivalStore {
    NativeArrivalStore(page: ArrivalPagePort(read: { query in try await calls.read(query, model: answer) },
                                            action: { action in try await calls.action(action) }),
                       signIns: { prompts?.required ?? [] })
  }

  func testInertDefaultReadsNothingAndHasNoSignInOrFakeCompletion() async {
    let store = NativeArrivalStore()
    await store.refresh()
    XCTAssertFalse(store.attached)
    XCTAssertNil(store.model)
    XCTAssertTrue(store.signIns.isEmpty)
    XCTAssertNil(store.problem)
  }

  func testPageCountsAndActualViewShareTheExactServiceAnswer() async throws {
    let answer = try catalog()
    let store = store(answer)
    let counts = NativeCloudPageCounts(arrivalStore: store)
    await store.refresh()
    XCTAssertEqual(counts.arrival, answer)
    XCTAssertEqual(counts.arrival?.totals.bytes.value, 77_000_000_000)
    XCTAssertEqual(counts.arrival?.totals.arrivedBytes.value, 41_000_000_000)
    XCTAssertEqual(NativeArrivalWords.summary(answer), "41.0 of 77.0 GB here · 70 min left")
  }

  func testFinalKindOrderAndCountsFixture() async throws {
    let store = store(try catalog())
    await store.refresh()
    let answer = try XCTUnwrap(store.model)
    XCTAssertEqual(answer.kinds.map(\.title), ["Memory", "Rules and skills", "Seats", "Projects", "Code", "Keys",
      "AI programs", "Chats", "Settings", "Tasks", "Cloud folder", "Artifacts", "Browser", "Servers and devices", "Background items"])
    XCTAssertEqual(NativeArrivalWords.counts(try XCTUnwrap(answer.kinds.first?.counts)), "4,665 items · 1.0 GB")
    XCTAssertEqual(NativeArrivalWords.status(try XCTUnwrap(answer.kinds.first)), "Here")
    XCTAssertEqual(NativeArrivalWords.status(try XCTUnwrap(answer.kinds.first { $0.key == "projects" })), "Arriving 57%")
  }

  func testDrilldownUsesTheSameServiceLeavesAndNamedProjects() async throws {
    let store = store(try catalog())
    await store.refresh()
    store.select(kind: "projects")
    let rows = try store.projects()
    XCTAssertEqual(rows.map(\.title), ["Moss Lab", "Website"])
    XCTAssertEqual(rows.map { $0.counts.bytes.value }, [44_000_000_000, 5_000_000_000])
    XCTAssertEqual(rows.map { $0.counts.items.value }, [52_431, 3000])
    XCTAssertEqual(rows.map { $0.counts.arrivedBytes.value }, [28_000_000_000, 0])
    XCTAssertEqual(try XCTUnwrap(store.model?.kinds.first { $0.key == "projects" }).counts.bytes.value,
                   rows.reduce(0) { $0 + $1.counts.bytes.value })
    store.select(kind: nil)
    XCTAssertNil(store.selectedKind)
  }

  func testUnknownDrilldownCannotReplaceTheCurrentKind() async throws {
    let store = store(try catalog())
    await store.refresh()
    store.select(kind: "projects")
    store.select(kind: "not-in-this-account")
    XCTAssertEqual(store.selectedKind, "projects")
  }

  func testOnlyInjectedMachineBoundSignInsAreOfferedAndDuplicatesCollapse() async throws {
    let prompts = Prompts()
    prompts.required = [codex, codex]
    let store = store(try catalog(), prompts: prompts)
    XCTAssertTrue(store.signIns.isEmpty)
    await store.refresh()
    XCTAssertEqual(store.signIns, [codex])
    prompts.required = []
    XCTAssertTrue(store.signIns.isEmpty)
  }

  func testSignInUsesTheExistingActionPortThenReadsItsAnswer() async throws {
    let calls = Calls()
    let prompts = Prompts()
    prompts.required = [codex]
    let store = store(try catalog(), calls: calls, prompts: prompts)
    await store.refresh()
    await store.signIn(codex)
    let actions = await calls.actions
    let reads = await calls.reads
    XCTAssertEqual(actions, [.providerSignIn(provider: "codex")])
    XCTAssertEqual(reads.count, 2)
    XCTAssertFalse(store.acting)
  }

  func testMissingProviderSignInNeverLaunchesAProvider() async throws {
    let calls = Calls()
    let store = store(try catalog(), calls: calls)
    await store.refresh()
    await store.signIn(codex)
    let actions = await calls.actions
    XCTAssertTrue(actions.isEmpty)
  }

  func testFailedReadShowsSafeWordsAndCanRecover() async throws {
    let calls = Calls()
    let store = store(try catalog(), calls: calls)
    await calls.fail(read: true)
    await store.refresh()
    XCTAssertEqual(store.problem, "Could not read Cloud progress")
    XCTAssertNil(store.model)
    await calls.fail()
    await store.refresh()
    XCTAssertNil(store.problem)
    XCTAssertNotNil(store.model)
  }

  func testFailedProviderActionDoesNotPretendSignInSucceeded() async throws {
    let calls = Calls()
    let prompts = Prompts()
    prompts.required = [codex]
    let store = store(try catalog(), calls: calls, prompts: prompts)
    await store.refresh()
    await calls.fail(action: true)
    await store.signIn(codex)
    XCTAssertEqual(store.problem, "Could not open sign-in")
    XCTAssertEqual(store.signIns, [codex])
    let reads = await calls.reads
    XCTAssertEqual(reads.count, 1)
  }

  func testDetachClearsAccountNamesChoicesAndPrompts() async throws {
    let prompts = Prompts()
    prompts.required = [codex]
    let store = store(try catalog(), prompts: prompts)
    await store.refresh()
    store.select(kind: "projects")
    store.detach()
    XCTAssertNil(store.model)
    XCTAssertNil(store.selectedKind)
    XCTAssertTrue(store.signIns.isEmpty)
    XCTAssertNil(store.deviceProgress(device))
    XCTAssertFalse(store.attached)
  }

  func testRebindingResetsTheOldPortAndDoesNotRetainItsPage() async throws {
    let old = store(try catalog())
    let oldPort = old.page
    await old.refresh()
    old.select(kind: "keys")
    let replacement = try model([row("memory", items: 1, bytes: 1, here: 1, hereBytes: 1)])
    old.attach(page: ArrivalPagePort(read: { _ in replacement }))
    XCTAssertNil(oldPort.model)
    XCTAssertNil(old.model)
    XCTAssertNil(old.selectedKind)
    await old.refresh()
    XCTAssertEqual(old.model, replacement)
  }

  func testOldInFlightReadCannotReplaceANewlyBoundAccount() async throws {
    let pending = PendingRead()
    let oldAnswer = try catalog()
    let store = NativeArrivalStore(page: ArrivalPagePort(read: { _ in try await pending.read() }))
    let reading = Task { await store.refresh() }
    await pending.started()
    let replacement = try model([row("memory", items: 1, here: 1)])
    store.attach(page: ArrivalPagePort(read: { _ in replacement }))
    await store.refresh()
    await pending.finish(oldAnswer)
    await reading.value
    XCTAssertEqual(store.model, replacement)
    XCTAssertNil(store.problem)
  }

  func testRefreshForwardsTheSameDeviceAndGenerationQuery() async throws {
    let calls = Calls()
    let store = store(try catalog(), calls: calls)
    let query = try ArrivalPageQuery(deviceId: device, generation: c(7))
    await store.refresh(query)
    let queries = await calls.reads
    XCTAssertEqual(queries, [query])
  }

  func testOlderReadFailureCannotCoverANewerSuccessfulAnswer() async throws {
    let pending = PendingRead()
    let answer = try catalog()
    let store = NativeArrivalStore(page: ArrivalPagePort(read: { _ in
      if await pending.takeFirst() { return try await pending.read() }
      return answer
    }))
    let first = Task { await store.refresh() }
    await pending.started()
    await store.refresh()
    await pending.fail()
    await first.value
    XCTAssertEqual(store.model, answer)
    XCTAssertNil(store.problem)
  }

  func testUnknownCatalogIsCheckingNotZeroBytesHere() throws {
    let answer = try model([], complete: false)
    XCTAssertEqual(NativeArrivalWords.summary(answer), "Checking")
  }

  func testSpaceReasonIsShortWithExactNeedBehindInfo() throws {
    let answer = try catalog(blocked: true)
    let chats = try XCTUnwrap(answer.kinds.first { $0.key == "chats" })
    XCTAssertEqual(NativeArrivalWords.status(chats), "Waiting · space")
    XCTAssertTrue(NativeArrivalWords.details(chats).contains("22.0 GB more needed"))
    XCTAssertFalse(NativeArrivalWords.summary(answer).contains("min left"))
  }

  func testOnDemandNeverClaimsCloudBytesAreHere() throws {
    let answer = try model([row("chats", items: 2, bytes: 20_000_000_000)], mode: "onDemand", ready: true)
    XCTAssertEqual(NativeArrivalWords.summary(answer), "Ready to open · 20.0 GB in Cloud · 0.0 GB cached")
    XCTAssertFalse(NativeArrivalWords.summary(answer).contains("here"))
  }

  func testLocalAbsenceKeepsPhysicalCountersAndShowsItsOwnState() throws {
    let absence = try ArrivalLocalAbsence(items: c(1), bytes: c(2_000_000_000), reason: "not_on_this_device", verified: true)
    let answer = try model([row("project-folders", project: "deck", items: 2, bytes: 3_000_000_000,
      here: 1, hereBytes: 1_000_000_000, waiting: true, reason: "not_on_this_device", absence: absence)], requiredComplete: true)
    XCTAssertEqual(answer.title, "Up to date")
    XCTAssertEqual(NativeArrivalWords.status(try XCTUnwrap(answer.kinds.first)), "Not on this Mac")
    XCTAssertEqual(NativeArrivalWords.summary(answer), "1.0 of 3.0 GB here · 2.0 GB not on this Mac")
    XCTAssertEqual(answer.totals.arrivedBytes.value, 1_000_000_000)
  }

  func testKindOffIsNotCalledHereOrPerpetuallyArriving() throws {
    let absence = try ArrivalLocalAbsence(items: c(1), bytes: c(10), reason: "sync_off", verified: true)
    let answer = try model([row("memory", items: 1, bytes: 10, waiting: true, reason: "sync_off", absence: absence)],
                           requiredComplete: true, choices: .init(enabledKinds: ["memory": false]))
    XCTAssertEqual(NativeArrivalWords.status(try XCTUnwrap(answer.kinds.first)), "Sync is off")
    XCTAssertEqual(answer.totals.arrivedBytes.value, 0)
    XCTAssertFalse(NativeArrivalWords.summary(answer).contains("min left"))
  }

  func testStalePresenceRetainsNumbersWithoutCurrentCompletionOrETA() async throws {
    let answer = try model([row("memory", items: 1, bytes: 1_000_000_000, here: 1, hereBytes: 1_000_000_000)], stale: true)
    let store = store(answer)
    await store.refresh()
    XCTAssertEqual(NativeArrivalWords.summary(answer), "1.0 of 1.0 GB here · Offline")
    let projection = try XCTUnwrap(store.deviceProgress(device))
    XCTAssertEqual(projection.state, .checking)
    XCTAssertEqual(projection.service.lastReportAt, 1000)
    XCTAssertEqual(projection.service.presence?.observedAt, 1000)
    XCTAssertEqual(projection.service.presence?.stale, true)
  }

  func testZeroByteRecordsStillShowExactItemProgress() throws {
    let answer = try model([row("settings", items: 10, here: 4)])
    XCTAssertEqual(NativeArrivalWords.summary(answer), "4 of 10 items here · 70 min left")
  }

  func testActualViewRendersBothThemesNormalAndNarrowWithServiceCounts() async throws {
    for dark in [false, true] {
      for width in [CGFloat(560), CGFloat(420)] {
        let store = store(try catalog())
        let hosted = host(store, width: width, dark: dark)
        defer {
          hosted.window.contentView = nil
          hosted.window.close()
        }
        await settle(hosted.view)
        let summary = try XCTUnwrap(nodes(hosted.view).first { text($0, "accessibilityIdentifier") == "arrival.total" })
        XCTAssertEqual(text(summary, "accessibilityValue") ?? text(summary, "accessibilityLabel"),
                       "41.0 of 77.0 GB here · 70 min left")
        for title in P.Kind.allCases.map(\.title) {
          XCTAssertNotNil(nodes(hosted.view).first { text($0, "accessibilityLabel") == title }, title)
        }
        try picture(hosted.view, name: "arrival-\(Int(width))-\(dark ? "dark" : "light")")
        XCTAssertFalse(hosted.window.isVisible)
      }
    }
  }

  func testActualRowsStayOneLineAtBothWidths() async throws {
    _ = NSApplication.shared
    let answer = try catalog(blocked: true)
    for dark in [false, true] {
      for width in [CGFloat(560), CGFloat(420)] {
        for row in answer.kinds {
          let view = NSHostingView(rootView: NativeArrivalRow(row: row, disclosure: true)
            .environment(\.colorScheme, dark ? .dark : .light).frame(width: width))
          await settle(view)
          XCTAssertEqual(view.fittingSize.height, DeckSettingsLook.rowHeight, accuracy: 1, row.title)
          XCTAssertLessThanOrEqual(view.fittingSize.width, width + 1, row.title)
        }
      }
    }
  }

  func testActualViewClicksDrilldownBackAndEverywhereInBothThemes() async throws {
    for dark in [false, true] {
      let store = store(try catalog())
      var opened: [String] = []
      let hosted = host(store, width: 420, dark: dark, open: { opened.append($0) })
      defer {
        hosted.window.contentView = nil
        hosted.window.close()
      }
      await settle(hosted.view)
      try press("Projects", in: hosted.view)
      await settle(hosted.view)
      XCTAssertEqual(store.selectedKind, "projects")
      XCTAssertEqual(try store.projects().map(\.title), ["Moss Lab", "Website"])
      XCTAssertTrue(nodes(hosted.view).contains { text($0, "accessibilityLabel")?.contains("Moss Lab") == true })
      try picture(hosted.view, name: "arrival-projects-\(dark ? "dark" : "light")")
      try press("On this Mac", in: hosted.view)
      await settle(hosted.view)
      XCTAssertNil(store.selectedKind)
      try press("Everywhere", in: hosted.view)
      XCTAssertEqual(opened, [NativeCloudSettings.devicesListID])
    }
  }

  func testActualSignInControlCallsInjectedOwnerAndVanishesWhenDone() async throws {
    for dark in [false, true] {
      let answer = try catalog()
      let prompts = Prompts()
      prompts.required = [codex]
      let calls = Calls()
      let store = NativeArrivalStore(page: ArrivalPagePort(read: { _ in answer }, action: { action in
        try await calls.action(action)
        await MainActor.run { prompts.required = [] }
      }), signIns: { prompts.required })
      let hosted = host(store, width: 420, dark: dark)
      defer {
        hosted.window.contentView = nil
        hosted.window.close()
      }
      await settle(hosted.view)
      try picture(hosted.view, name: "arrival-sign-in-\(dark ? "dark" : "light")")
      try press("Sign in to Codex", in: hosted.view)
      await settle(hosted.view)
      let actions = await calls.actions
      XCTAssertEqual(actions, [.providerSignIn(provider: "codex")])
      XCTAssertTrue(store.signIns.isEmpty)
      XCTAssertFalse(nodes(hosted.view).contains { text($0, "accessibilityLabel") == "Sign in to Codex" })
    }
  }

  func testActualFailedReadControlRetriesWithoutLaunchingAnything() async throws {
    let calls = Calls()
    await calls.fail(read: true)
    let store = store(try catalog(), calls: calls)
    let hosted = host(store, width: 420, dark: false)
    defer {
      hosted.window.contentView = nil
      hosted.window.close()
    }
    await settle(hosted.view)
    XCTAssertEqual(store.problem, "Could not read Cloud progress")
    await calls.fail()
    try press("Try again", in: hosted.view)
    await settle(hosted.view)
    XCTAssertNotNil(store.model)
    let actions = await calls.actions
    XCTAssertTrue(actions.isEmpty)
  }

  func testMountAndDecisionCorrectionsKeepTheExistingWatchAndSingleDeviceOwner() throws {
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ name: String) throws -> String {
      try String(contentsOf: package.appendingPathComponent("Sources/TerminalDeckNative/" + name + ".swift"), encoding: .utf8)
    }
    let settings = try source("NativeCloudSettings")
    let mount = try XCTUnwrap(settings.range(of: "NativeArrivalView(store: arrival)"))
    let old = try XCTUnwrap(settings.range(of: "let overview = NativeCloudOverview.current(model: model, secrets: secrets, parts: parts)",
                                               range: mount.upperBound..<settings.endIndex))
    XCTAssertLessThan(mount.lowerBound, old.lowerBound)
    let sidebar = try source("SidebarView")
    XCTAssertTrue(sidebar.contains("if cloudLine { NativeCloudStatusWatch() }"))
    XCTAssertFalse(sidebar.contains("NativeArrivalFooter"))
    let view = try source("NativeArrivalView")
    XCTAssertFalse(view.contains("ForEach(model.devices"))
    XCTAssertTrue(view.contains("openSettings(NativeCloudSettings.devicesListID)"))
    XCTAssertFalse(view.contains("Overview"))
  }

  private struct Hosted {
    let view: NSView
    let window: NSWindow
  }
  private func host(_ store: NativeArrivalStore, width: CGFloat, dark: Bool,
                    open: @escaping @MainActor (String) -> Void = { _ in }) -> Hosted {
    _ = NSApplication.shared
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
    let view = NSHostingView(rootView: NativeArrivalView(store: store)
      .environment(\.deckSettingsOpen, DeckSettingsOpenAction(open: open))
      .environment(\.colorScheme, dark ? .dark : .light)
      .frame(width: width, alignment: .topLeading).padding(DeckTokens.Spacing.s16)
      .frame(width: width + 2 * DeckTokens.Spacing.s16, height: 900, alignment: .topLeading)
      .background(DeckTokens.page))
    let window = NSWindow(contentRect: .init(x: -30000, y: -30000, width: width + 32, height: 900),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = view
    return Hosted(view: view, window: window)
  }

  private func settle(_ view: NSView) async {
    for _ in 0..<8 {
      view.layoutSubtreeIfNeeded()
      try? await Task.sleep(for: .milliseconds(25))
    }
    view.layoutSubtreeIfNeeded()
  }

  private func property(_ object: NSObject, _ name: String) -> AnyObject? {
    let selector = NSSelectorFromString(name)
    guard object.responds(to: selector), let method = object.method(for: selector) else { return nil }
    typealias Getter = @convention(c) (AnyObject, Selector) -> AnyObject?
    return unsafeBitCast(method, to: Getter.self)(object, selector)
  }
  private func text(_ object: NSObject, _ name: String) -> String? { property(object, name) as? String }
  private func nodes(_ root: NSObject) -> [NSObject] {
    var seen = Set<ObjectIdentifier>()
    func walk(_ object: NSObject) -> [NSObject] {
      guard seen.insert(ObjectIdentifier(object)).inserted else { return [] }
      let children = (property(object, "accessibilityChildren") as? [NSObject] ?? []) + ((object as? NSView)?.subviews ?? [])
      return [object] + children.flatMap(walk)
    }
    return walk(root)
  }
  private func press(_ label: String, in view: NSView) throws {
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
    NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
    let selector = NSSelectorFromString("accessibilityPerformPress")
    let node = try XCTUnwrap(nodes(view).first { $0.responds(to: selector) && text($0, "accessibilityLabel") == label }, label)
    typealias Press = @convention(c) (AnyObject, Selector) -> Bool
    let method = try XCTUnwrap(node.method(for: selector))
    XCTAssertTrue(unsafeBitCast(method, to: Press.self)(node, selector), label)
  }

  /// Kept only when the joint proof supplies a scratch output directory; never touches app data.
  private func picture(_ view: NSView, name: String) throws {
    let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.effectiveAppearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: image) }
    let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
    XCTAssertGreaterThan(png.count, 1000)
    XCTAssertGreaterThan(image.pixelsWide, 0)
    if let scratch = ProcessInfo.processInfo.environment["TD_ARRIVAL_PICTURES"] {
      let directory = URL(fileURLWithPath: scratch, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
  }
}
