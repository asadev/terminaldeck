import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeCloudAISettings {
  private static var boots: [String: BackendCloudBootFiles] = [:]
  private static var usable = Set<String>()
  static func attachBoot(_ boot: BackendCloudBootFiles, subjectHash: String) async {
    boots[subjectHash] = boot
    await boot.setSettingsManaged(usable.contains(subjectHash))
  }
  static func detachBoot(_ boot: BackendCloudBootFiles) {
    for key in boots.keys where boots[key] === boot { boots[key] = nil }
  }
  static func setAvailable(_ on: Bool, subjectHash: String) async {
    if on { usable.insert(subjectHash) } else { usable.remove(subjectHash) }
    await boots[subjectHash]?.setSettingsManaged(on)
  }
  @MainActor final class Source {
    weak var production: NativeCompositionProduction?
    init(_ production: NativeCompositionProduction) { self.production = production }
  }
  static func factory(production: NativeCompositionProduction,
    requireWriter: @escaping @Sendable () throws -> Void) -> @Sendable (String, String, CloudSyncStore) -> any CloudSecretsLogicalStore {
    let source = Source(production), dataRoot = production.root.dataRoot
    return { subjectHash, device, sync in
      let stateRoot = NativeProjectSecretFiles.stateRoot(dataRoot)
      let foldersFile = dataRoot.appendingPathComponent("cloud/" + subjectHash + "/boot-folders.json")
      let owner = BackendCloudAISettingsStore(stateRoot: stateRoot.appendingPathComponent("ai-settings"),
        context: {
          try await MainActor.run { try requireWriter() }
          return try await context(source: source, foldersFile: foldersFile, device: device)
        }, resolveHome: { kind, identity in
          _ = try await NativeCloudBootPlaces.resolveHome(kind, identity: identity, file: foldersFile)
        }, resolveProject: { project, root in
          _ = try await NativeCloudBootPlaces.resolveProject(project, root: root, file: foldersFile)
        }, requireWriter: requireWriter, serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at },
          level: {
            let catchingUp = await MainActor.run { NativeCloudAccount.shared.snapshot.catchingUp }
            return BackendCloudAISettingsStore.level(catchingUp: catchingUp, sync: sync)
          },
          passedOver: { sync.savedPasswordsUnderReplacedKey() },
          availability: { on in await setAvailable(on, subjectHash: subjectHash) }, now: { sync.agreedNow() })
      let vanished = BackendCloudKeysVanished(who: { id, seen, gone in
        guard let path = await owner.path(id) else { return .cannotKnow }
        return await CloudDeleteWitnessSlot.shared.who(removed: path,
          lastSeen: Date(timeIntervalSince1970: Double(seen) / 1000), seenGoneAt: Date(timeIntervalSince1970: Double(gone) / 1000))
      }, device: { device }, deviceName: { NativeProjectSecretFiles.deviceName() })
      return BackendProjectSecretFilesSavedDeleteOwner(store: owner, stateRoot: stateRoot,
        gate: { await NativeProjectSecretFiles.deleteRuleGate() },
        name: { record in record.recordId.split(separator: "/").last.map(String.init) ?? "AI settings" },
        remove: { try await owner.remove($0) }, restore: { try await owner.restore($0) },
        macName: { await NativeProjectSecretFiles.macName($0) },
        serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at }, vanished: vanished)
    }
  }
  private static func context(source: Source, foldersFile: URL, device: String) async throws -> BackendCloudAISettingsStore.Context {
    guard let production = source.production, let sessions = production.sessions else { throw CloudFailure.unavailable }
    // AI program settings belong to saved passwords. The Instruction files switch controls boot files only.
    guard let registry = BackendPROJRegistry.installed else { throw CloudFailure.unavailable }
    _ = try await registry.projects()
    _ = try await NativeCloudBootPlaces.checkedProfileList()
    let configuration = await sessions.agentSettingsAccountConfiguration()
    let found = await NativeCloudBootPlaces.current(file: foldersFile)
    let endpoint = sessions.hookEndpoint
    var commands: [String: String] = [:]
    for (provider, events) in BackendSessionHookInstallation.events {
      for event in events {
        commands[provider + "/" + event] = BackendSessionHookInstallation.cloudCommand(endpoint: endpoint, provider: provider, event: event)
      }
    }
    let environment = configuration.inheritedEnvironment
    return .init(places: found.places, home: configuration.homeDirectory, dataRoot: configuration.dataDirectory,
      appID: configuration.appID, device: device, commands: commands, tool: { tool in
        guard !tool.toolId.contains("/"), !tool.toolId.contains("\0") else { throw ArrivalPathFailure.missingTool }
        for directory in ((environment["PATH"] ?? "") + ":/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":") where directory.hasPrefix("/") {
          let path = URL(fileURLWithPath: String(directory)).appendingPathComponent(tool.toolId).path
          if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        throw ArrivalPathFailure.missingTool
      })
  }
}
