import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Only released SYNC ports cross this wiring. No Arrival engine, catalogue,
/// task-link admission or V2 receipt is involved in Code recovery.
enum NativeCloudReleasedCode {
  struct Ports: Sendable {
    let secrets: BackendCloudSecretsEngineParts
    let fetch: BackendCloudCodeBackup.Fetch
  }
  struct Secrets: CloudContentPort {
    let parts: BackendCloudSecretsEngineParts
    func state(storageClass: CloudStorageClass) async -> CloudContentState {
      guard let content = parts.content else { return .init(available: false, epoch: 0, reason: "Saved passwords are still opening.") }
      return await content.state(storageClass: storageClass)
    }
    func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose,
      epoch: Int, codec: CloudContentCodec) async throws -> CloudContentEnvelope {
      guard let content = parts.content else { throw CloudFailure.secretsLocked }
      return try await content.seal(bytes, blobId: blobId, storageClass: storageClass, purpose: purpose, epoch: epoch, codec: codec)
    }
    func open(_ envelope: CloudContentEnvelope) async throws -> Data {
      guard let content = parts.content else { throw CloudFailure.secretsLocked }
      return try await content.open(envelope)
    }
  }
  static func make(_ context: NativeCloudBrainRegistration.Running.Context,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendCloudCodeBackup {
    guard let ports = context.code, let brain = context.content,
      let actions = await BackendCodeBackupHolder.shared.actions,
      let service = await BackendCodeBackupHolder.shared.service else { throw CloudFailure.unavailable }
    let dataRoot = context.dataRoot
    // The project-folders owner names each folder the same way on every Mac; code copies use its names.
    let rootFile = NativeCloudLaunch.folder(dataRoot).appendingPathComponent(context.subjectHash + "/project-folder-roots.json")
    guard let rootOwner = await NativeCloudProjectFolderRoots.owner(file: rootFile) else { throw CloudFailure.unavailable }
    return try BackendCloudCodeBackup(
      directory: NativeCloudLaunch.folder(dataRoot).appendingPathComponent(context.subjectHash + "/code-backup"),
      deviceId: context.deviceId, brain: brain, secrets: Secrets(parts: ports.secrets), outbox: context.engine,
      fetch: ports.fetch, projects: { try await service.arrivalB2RegisteredProjects() }, roots: { try await rootOwner.resolve($0) },
      recover: { project, folder, package, scratch, current in
        _ = try await actions.recoverCloudCode(projectID: project, folder: folder, package: package, scratch: scratch, current: current)
      }, allowed: { NativeCloudSyncChoices.isOn(.codeBackup, dataRoot: dataRoot)
        && NativeCloudLaunch.memoryChoice(dataRoot: dataRoot, subjectHash: context.subjectHash) != false }, lifetime: lifetime,
      carried: { root in
        guard CloudProjectFoldersRules.isOn(),
          NativeCloudBrainRegistration.rowsHere(dataRoot).contains(CloudProjectFoldersRules.inventoryRow) else { return nil }
        return CloudProjectFoldersRules.carried(in: root)
      })
  }
}

extension NativeCloudBrainRegistration.Running {
  func enableReleasedCode(_ context: Context) async throws {
    guard context.code != nil, accountBinding.isActive, NativeCloudSyncChoices.isOn(.codeBackup, dataRoot: context.dataRoot) else { return }
    if codeBackup == nil { codeBackup = try await NativeCloudReleasedCode.make(context, lifetime: accountBinding) }
    // 15 Dec (SYNC-WRITES.md, part 10): its first Cloud read waits its turn, which can take long, so the start runs beside the
    // setup. Refused inside it, code backup had copied nothing since 13 Dec. A start that fails is tried again here.
    guard let owner = codeBackup, codeStart == nil else { return }
    codeStart = Task { [weak self] in
      while !Task.isCancelled {
        do { try await owner.start(actions: await BackendCodeBackupHolder.shared.actions); break }
        catch is CancellationError { break }
        catch {
          _ = CloudSyncDiagnostics.shared.report("code backup: its start", error)
          try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
        }
      }
      await self?.codeStartEnded()
    }
  }
  private func codeStartEnded() { codeStart = nil }
}
