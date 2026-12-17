import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
@objc(TDArrivalW7ProgressFactory)
final class TDArrivalW7ProgressFactory: NSObject, NativeArrivalProgressFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    try await shared.check()
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled, let owners = context.owners else {
      return .init(id: "w7")
    }
    let identity = context.identity
    let file = shared.directory.appendingPathComponent("progress-v2.json")
    let progress = BackendArrivalW7Progress(subject: shared.subject, deviceId: shared.device.deviceId,
      lifetime: shared.lifetime, ports: .init(check: { try await shared.check() }, fetch: { device, generation, cursor in
        .init(snapshot: try await shared.transport.progress(deviceId: device, generation: generation, cursor: cursor))
      }, presentation: { device in
        try await shared.check()
        return await MainActor.run {
          var devices: [String: String] = [:]
          for row in NativeCloudAccount.shared.snapshot.devices { devices[row.deviceId] = row.shownName }
          devices[shared.device.deviceId] = shared.device.displayName ?? shared.device.label
          var projects: [String: String] = [:]
          for project in owners.production.state.listProjects() {
            if let id = project["id"].string, let name = project["name"].string { projects[id] = name }
          }
          // Only this device's choice store explains its local switches. Another
          // device's absence is conveyed by that device's signed service report.
          let choices = device == shared.device.deviceId
            ? Self.choices(NativeCloudSyncChoices.shared.choices) : .init()
          return .init(labels: .init(projects: projects, devices: devices), choices: choices)
        }
      }, sign: { data in
        try await shared.check()
        return BackendCloudAccountIdentity.base64(try await identity.signDevicePayload(data, deviceId: shared.device.deviceId))
      }, submit: { report in
        try await shared.check()
        return try await shared.transport.progress(report)
      }, save: { data in
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try data.write(to: file, options: .atomic)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.synchronize()
      }, load: {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try Data(contentsOf: file)
      }, descriptor: { id in
        try await shared.check()
        return try await shared.transport.descriptor(bundleId: id)
      }))
    let samples = BackendArrivalTransferSamples(reporter: progress, lifetime: shared.lifetime)
    try await shared.engine.bindTransferSamples(samples)
    let binding = NativeArrivalW7ProgressBinding(progress: progress, check: { try await shared.check() },
      localContext: {
        try owners.production.joins.authority().localContext()
      }, perform: { action, rpc in try await shared.engine.routes.perform(action, context: rpc) })
    let retained = NativeArrivalB10ProgressOwner(subject: shared.subject, lifetime: shared.lifetime,
      progress: progress, binding: binding)
    owners.production.arrivalB10ProgressOwner = retained
    var attachment = BackendArrivalComposition.Attachment(id: "w7", start: { try await binding.start() }, event: { type in
      try await binding.event(type)
    }, catalog: { index, result in
      try await samples.report(generation: index.generation, index: index, result: result)
      try await binding.event("arrival.changed")
    }, action: { action, rpc in
      guard action == .open else { return false }
      try await shared.check()
      guard rpc != nil else { throw ArrivalFailure.unavailable }
      try await binding.open()
      return true
    }, tools: { access in
      try await shared.check()
      return try progress.tools(access: access, requireUnrestricted: { call in
        try await shared.check()
        let scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
        try scope.requireUnrestricted()
      }, perform: { action, rpc in
        try await shared.check()
        try await shared.engine.routes.perform(action, context: rpc)
      }, callerScope: { call, arguments in
        try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: arguments)
      }, discoveryRead: { toolId, rpc in
        try await shared.check()
        let value = try await NativeArrivalB8Background.discoveryRead(context, toolId: toolId, rpc: rpc)
        try await shared.check()
        return value
      })
    }, stop: {
      await samples.stop()
      await progress.stopAndDrain()
      await binding.stopAndDrain()
      await MainActor.run {
        if owners.production.arrivalB10ProgressOwner === retained {
          owners.production.arrivalB10ProgressOwner = nil
        }
      }
    })
    attachment.progress = { try await binding.event("arrival.progress") }
    return attachment
  }

  static func choices(_ choices: CloudSyncChoices) -> CloudArrivalProgress.DeviceChoices {
    let mapping: [(CloudSyncKind, [String])] = [
      (.memory, ["memory"]), (.projects, ["projects"]), (.agents, ["seats"]),
      (.instructionFiles, ["rules", "project-folders", "ai-settings"]), (.tasks, ["tasks"]), (.settings, ["settings"]),
      (.cloudFolder, ["cloud-folder"]), (.artifacts, ["artifacts"]),
      (.secrets, ["keys", "browser-logins"]), (.codeBackup, ["code"]), (.sessions, ["chats", "app-chats"])
    ]
    var enabled: [String: Bool] = [:]
    for (kind, rows) in mapping { for row in rows { enabled[row] = choices.isOn(kind) } }
    return .init(enabledKinds: enabled)
  }
}

/// One presentation lease. An old account's stop cannot detach a newer account.
/// No timer, independent device directory, source watcher or IO starts at init.
@MainActor
final class NativeArrivalW7ProgressBinding {
  private let progress: BackendArrivalW7Progress
  private let check: @Sendable () async throws -> Void
  private let localContext: @MainActor @Sendable () throws -> NativeRPCContext
  private let perform: @Sendable (ArrivalPageAction, NativeRPCContext) async throws -> Void
  private let store: NativeArrivalStore
  private let presentation: NativeArrivalWavePresentation
  private var page: ArrivalPagePort?
  private var stopped = false
  private var started = false
  private var revision = 0
  private var refresh: Task<Void, Never>?
  private var refreshes: [Int: Task<Void, Never>] = [:]

  init(progress: BackendArrivalW7Progress, check: @escaping @Sendable () async throws -> Void,
    localContext: @escaping @MainActor @Sendable () throws -> NativeRPCContext,
    perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext) async throws -> Void,
    store: NativeArrivalStore = .shared, presentation: NativeArrivalWavePresentation = .shared) {
    self.progress = progress
    self.check = check
    self.localContext = localContext
    self.perform = perform
    self.store = store
    self.presentation = presentation
  }

  func start() async throws {
    try await check()
    guard !stopped else { throw CancellationError() }
    guard !started else { return }
    started = true
    let page = ArrivalPagePort(read: { [progress] query in try await progress.read(query) }, action: { [weak self] action in
      guard let self else { throw CancellationError() }
      try await self.action(action)
    })
    self.page = page
    store.attach(page: page, signIns: { [weak self] in
      guard let self, !self.stopped else { return [] }
      return self.presentation.signIns()
    })
    presentation.profileProgress = { [weak self] id in
      guard let self, !self.stopped, self.store.page === self.page,
        let device = self.store.deviceProgress(id) else { return nil }
      return NativeArrivalWords.device(device)
    }
    try await event("arrival.changed")
  }

  private func action(_ action: ArrivalPageAction) async throws {
    try await check()
    guard !stopped, store.page === page else { throw CancellationError() }
    let rpc = try localContext()
    try await perform(action, rpc)
    try await check()
  }

  func open() async throws {
    try await check()
    guard !stopped, store.page === page else { throw CancellationError() }
    AppModel.shared.openSettings(section: "cloud")
    try await event("page-open")
  }

  func event(_ type: String) async throws {
    guard ["arrival.changed", "arrival.progress", "hello", "reconnect", "page-open"].contains(type) else { return }
    try await check()
    guard !stopped, started, store.page === page else { return }
    revision += 1
    let ticket = revision
    refresh?.cancel()
    let store = store
    let task = Task { await store.refresh() }
    refresh = task
    refreshes[ticket] = task
    await task.value
    refreshes[ticket] = nil
    if revision == ticket { refresh = nil }
  }

  func stop() {
    guard !stopped else { return }
    stopped = true
    revision += 1
    let pending = Array(refreshes.values)
    for task in pending { task.cancel() }
    refresh = nil
    if let page, store.page === page {
      store.detach()
      presentation.profileProgress = { _ in nil }
    }
    page?.reset()
    page = nil
  }

  func stopAndDrain() async {
    stop()
    let pending = Array(refreshes.values)
    for task in pending { await task.value }
    refreshes.removeAll()
  }
}
