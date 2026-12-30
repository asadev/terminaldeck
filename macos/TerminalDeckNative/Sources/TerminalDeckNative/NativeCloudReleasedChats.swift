import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The released Cloud lifecycle owns this driver. It does not negotiate or construct Arrival V2.
actor NativeCloudReleasedChats {
  private var owner: BackendCloudReleasedChats?
  private var generation = 0

  private var saidOff = false

  func enable(_ context: NativeCloudBrainRegistration.Running.Context) async throws {
    guard NativeCloudSyncChoices.isOn(.sessions, dataRoot: context.dataRoot),
      NativeCloudLaunch.memoryChoice(dataRoot: context.dataRoot, subjectHash: context.subjectHash) != false else {
      await stop(); return
    }
    let mine = generation
    guard let content = context.content else { throw CloudFailure.unavailable }
    if owner == nil {
      let dataRoot = context.dataRoot
      owner = try BackendCloudReleasedChats(outbox: context.engine, content: content, deviceId: context.deviceId,
        subjectHash: context.subjectHash, dataRoot: dataRoot, hootRoot: dataRoot.appendingPathComponent("hoot"),
        directory: dataRoot.appendingPathComponent("cloud/" + context.subjectHash + "/released-chats"),
        ports: .init(homes: {
          guard let read = await MainActor.run(body: { NativeCloudChats.shared.historyHomes }) else { throw CloudFailure.unavailable }
          return try await read()
        }, projects: { await Self.projects(context) }, resolveProject: { project, root in
          await Self.projects(context).first { $0.projectId == project && $0.rootId == root }?.path
        }, filesArrived: {
          let refresh = await MainActor.run { NativeCloudChats.shared.historyChanged }
          await refresh?()
        }, mayUpload: {
          guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
          _ = try? await store.cloudFeatureAnnounce("native-chat-files", format: 2)
          return await store.cloudFeatureEveryMacUnderstands("native-chat-files", format: 2)
        }, chatCut: { try await NativeCloudChats.shared.releasedChatCut() },
        isListed: { sessions, refs in await NativeCloudChats.shared.releasedChatIsListed(sessions: sessions, refs: refs) },
        picturesMayUpload: { await NativeCloudFileKindsGate.appSourcesOpen() }))
    }
    // Only the AI apps' own raw history files are held back (the switch); Hoot's chats, job chats, drafts and knowledge travel.
    let raw = BackendCloudReleasedChats.isOn()
    await owner?.setRawArchive(raw)
    if !raw, !saidOff {
      saidOff = true
      CloudSyncDiagnostics.shared.info("chats and drafts: the AI apps' own raw history files do not travel in this version; the chats of this Mac's sessions do")
    }
    // It starts when the sync lets it, and keeps trying by itself: never a failure of the other kinds' setup.
    await owner?.keepStarting(started: { [weak self] in await self?.started(mine) })
  }
  private func started(_ mine: Int) async {
    guard mine == generation, let owner else { return }
    await MainActor.run {
      NativeCloudChats.shared.releasedHistory = owner
      NativeCloudChats.shared.refreshSoon()
    }
  }

  private static func projects(_ context: NativeCloudBrainRegistration.Running.Context) async -> [BackendCloudBrainProjectRoot] {
    let file = NativeCloudBootPlaces.choicesFile(dataRoot: context.dataRoot, subjectHash: context.subjectHash)
    let places = await NativeCloudBootPlaces.current(file: file).places
    return places.filter { $0.kind == .project && $0.chosen }.map {
      .init(projectId: $0.identity, rootId: "root", path: $0.root)
    }
  }

  func stop() async {
    generation += 1
    await owner?.stop()
    await MainActor.run { NativeCloudChats.shared.releasedHistory = nil }
  }
}

extension NativeCompositionProduction {
  /// Read from the existing profile owner, including inactive profiles and externally adopted homes.
  /// Default/env and scratch homes are explicit configuration declarations, never transcript-name guesses.
  func releasedChatHomes() async throws -> [BackendCloudConversationHome] {
    guard let sessions, let authority else { throw CloudFailure.unavailable }
    let profiles: [BackendAccountProfile]
    #if TD_HOST_ACCOUNT_BRIDGE
    let context = try authority.localContext()
    profiles = try await BackendHOSTProfileScope.withContext(context) { try await sessions.profiles.list(provider: nil) }
    #else
    _ = authority
    profiles = try await sessions.profiles.list(provider: nil)
    #endif
    return BackendCloudReleasedChatHomes.homes(profiles: profiles, home: configuration.homeDirectory,
      dataRoot: root.dataRoot, environment: configuration.inheritedEnvironment)
  }

  func refreshReleasedChatHistory() async {
    _ = try? await hoot?.runtime.structuredChat?.reloadCloudHistoryIfEmpty()
    NativeHootChatModel.shared.adoptCloudDraftIfEmpty()
  }
}
