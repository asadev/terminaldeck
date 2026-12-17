import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Production retains the SAME installer used by Coding AI and its existing tools. Test account
/// compositions leave this hand-over absent and cannot accidentally download real packages.
@MainActor
enum NativeCloudPrograms {
  typealias Factory = @Sendable (NativeCloudBrainRegistration.Running.Context, CloudArrivalWriteLifetime) async throws -> BackendCloudPrograms.Running
  static var factory: Factory?

  static func bind(installer: BackendAIToolInstaller, root: BackendCompositionRoot) {
    guard !NativeCloudApplication.isTestProcess else { return }
    let providers = root.providers, state = root.state, dataRoot = root.dataRoot
    factory = { context, lifetime in
      guard context.dataRoot == dataRoot else { throw CloudFailure.invalidRequest }
      return try await BackendCloudPrograms.make(cloudFolder: NativeCloudLaunch.folder(dataRoot),
        subjectHash: context.subjectHash, deviceId: context.deviceId, installer: installer,
        toolsRoot: dataRoot.appendingPathComponent("tools", isDirectory: true), lifetime: lifetime,
        serviceTime: { context.engine.serviceTime() },
        enabled: { NativeCloudSyncChoices.isOn(.settings, dataRoot: dataRoot) && NativeCloudLaunch.memoryChoice(dataRoot: dataRoot, subjectHash: context.subjectHash) != false }, discover: {
          let path = try await providers.loginPath()
          var required = Set<String>()
          let preferences = await state.getPreferences()
          required.insert(preferences["defaultProvider"].string ?? "claude")
          for session in await state.getOpenSessions() {
            if let provider = session["provider"].string { required.insert(provider) }
          }
          let roster = await MainActor.run { NativeCloudRecordsOwners.roster }
          if let roster {
            for agent in try await roster.allAgents() {
              if let provider = agent["provider"].string { required.insert(provider) }
            }
          }
          var manifests = Dictionary(uniqueKeysWithValues: required.sorted().compactMap { tool in
            BackendCloudPrograms.manifest(tool).map { (tool, $0) }
          })
          for tool in BackendAIToolInstallPlan.tools + ["gh", "node"] {
            let binary = await providers.resolveBinary(tool, path: path)
            if binary.runnable != nil {
              manifests[tool] = BackendCloudPrograms.manifest(tool, version: BackendCloudPrograms.version(fromProbe: binary.version))
            }
          }
          return manifests.values.sorted { $0.toolId < $1.toolId }
        }, outside: { manifest in
          guard (BackendAIToolInstallPlan.tools + ["gh", "node"]).contains(manifest.toolId),
            let path = try? await providers.loginPath() else { return false }
          // The answer kept from discovery; no new version run when it is still fresh.
          guard let runnable = await providers.resolveBinary(manifest.toolId, path: path).runnable else { return false }
          let tools = dataRoot.appendingPathComponent("tools", isDirectory: true)
          let physical = URL(fileURLWithPath: runnable).resolvingSymlinksInPath().path
          return !runnable.hasPrefix(tools.path + "/") && !physical.hasPrefix(tools.resolvingSymlinksInPath().path + "/")
        })
    }
  }

  actor Slot {
    private var current: BackendCloudPrograms.Running?
    private var generation = 0
    private var setup: Task<BackendCloudPrograms.Running?, Error>?

    func enable(_ context: NativeCloudBrainRegistration.Running.Context, account: CloudArrivalWriteLifetime) async throws {
      guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(BackendCloudPrograms.inventoryRow) else { return }
      try account.check()
      if let current { try await current.start(outbox: context.engine); return }
      let mine = generation
      let job = Task { try await NativeCloudPrograms.make(context, lifetime: account) }
      setup = job
      do {
        guard let made = try await job.value else { setup = nil; return }
        guard mine == generation else { await made.stop(); return }
        do { try account.check() }
        catch { await made.stop(); throw error }
        current = made
        setup = nil
        try await made.start(outbox: context.engine)
        if mine != generation { await made.stop() }
      } catch {
        if mine == generation { setup = nil }
        throw error
      }
    }
    func pause() async {
      generation += 1
      let pending = setup
      setup = nil
      pending?.cancel()
      let running = current
      current = nil
      await running?.stop()
      if let pending, let made = try? await pending.value { await made.stop() }
    }
  }

  static func make(_ context: NativeCloudBrainRegistration.Running.Context,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendCloudPrograms.Running? {
    guard let factory else { return nil }
    return try await factory(context, lifetime)
  }
}
