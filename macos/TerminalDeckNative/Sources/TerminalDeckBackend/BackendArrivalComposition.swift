import Foundation
import TerminalDeckNativeCore

/// One negotiated lifetime beside the existing account engine. No source, key store or UI is
/// touched by construction or by an off/legacy answer. The service is the activation authority.
public actor BackendArrivalComposition {
  public typealias MakeEngine = @Sendable (ArrivalCapabilities, CloudArrivalTransport) async throws -> Engine
  public enum State: Equatable, Sendable {
    case idle, legacy, unavailable, stopped
    case available(ArrivalCapabilities)
  }

  public let transport: CloudArrivalTransport
  private let current: @Sendable () async throws -> Bool
  private let makeEngine: MakeEngine?
  private let capabilityAnswer: (@Sendable () async throws -> CloudValue)?
  private var pending: (id: UUID, task: Task<ArrivalCapabilityState, Error>)?
  private var creatingEngine: Task<Engine, Error>?
  private var engineWaiters: [UUID: CheckedContinuation<Engine?, Error>] = [:]
  private var generation = 0
  public private(set) var state: State = .idle
  public private(set) var engine: Engine?

  public init(transport: CloudArrivalTransport, current: @escaping @Sendable () async throws -> Bool,
    makeEngine: MakeEngine? = nil) {
    self.transport = transport
    self.current = current
    self.makeEngine = makeEngine
    self.capabilityAnswer = nil
  }

  public init(transport: CloudArrivalTransport, current: @escaping @Sendable () async throws -> Bool,
    makeEngine: MakeEngine? = nil,
    capabilityAnswer: @escaping @Sendable () async throws -> CloudValue) {
    self.transport = transport
    self.current = current
    self.makeEngine = makeEngine
    self.capabilityAnswer = capabilityAnswer
  }

  /// Called at attachment, and explicitly after reconnect/capability events. Ordinary page reads
  /// reuse the answer; there is no capability polling timer and a 404 is never an empty catalog.
  @discardableResult
  public func discover(refresh: Bool = false) async throws -> State {
    guard state != .stopped else { throw CancellationError() }
    if !refresh, pending == nil, state != .idle, state != .unavailable { return state }
    let token = generation
    let work: (id: UUID, task: Task<ArrivalCapabilityState, Error>)
    if let pending { work = pending }
    else {
      let current = current, transport = transport, capabilityAnswer = capabilityAnswer
      work = (UUID(), Task {
        guard try await current() else { throw ArrivalFailure.identityMismatch }
        let answer: ArrivalCapabilityState
        if let capabilityAnswer {
          answer = try await transport.arrivalUseCapabilityAnswer(capabilityAnswer())
        } else {
          // Compatibility for older injected hosts. New production supplies its shared answer.
          answer = try await transport.capabilities()
        }
        try Task.checkCancellation()
        guard try await current() else { throw ArrivalFailure.identityMismatch }
        return answer
      })
      pending = work
    }
    do {
      let answer = try await work.task.value
      try Task.checkCancellation()
      guard generation == token, state != .stopped else { throw CancellationError() }
      if pending?.id == work.id { pending = nil }
      switch answer {
      case .disabled, .legacy: state = .legacy
      case .available(let capabilities):
        let formats = Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat])
        state = capabilities.enabled && capabilities.storageEntitled && formats.isSubset(of: Set(capabilities.formats))
          ? .available(capabilities) : .legacy
      }
      if state == .legacy, let creatingEngine {
        generation += 1
        creatingEngine.cancel()
        self.creatingEngine = nil
        finishEngineWaiters(.success(nil))
        return state
      }
      if case .available(let capabilities) = state, engine == nil, let makeEngine {
        let work: Task<Engine, Error>
        if let creatingEngine { work = creatingEngine }
        else {
          let transport = transport
          work = Task { try await makeEngine(capabilities, transport) }
          creatingEngine = work
        }
        let made: Engine
        do { made = try await work.value } catch { creatingEngine = nil; finishEngineWaiters(.failure(error)); throw error }
        guard generation == token, state != .stopped, try await current() else {
          await made.stop()
          throw CancellationError()
        }
        guard case .available = state else { await made.stop(); throw ArrivalFailure.featureDisabled }
        if let capabilityAnswer {
          let current = current, transport = transport
          await made.unlock.bindCapabilityRefresh {
            guard try await current() else { throw CancellationError() }
            let answer = try await transport.arrivalUseCapabilityAnswer(capabilityAnswer())
            guard try await current() else { throw CancellationError() }
            return answer
          }
        }
        let stillCurrent = try await current()
        guard generation == token, state != .stopped, stillCurrent else {
          await made.stop(); throw CancellationError()
        }
        if engine == nil { engine = made } else if engine !== made { await made.stop() }
        creatingEngine = nil
        finishEngineWaiters(.success(engine))
      } else if case .available(let capabilities) = state, let engine {
        try await engine.updateCapabilities(capabilities)
      } else if state == .legacy {
        finishEngineWaiters(.success(nil))
        if let engine { self.engine = nil; await engine.stop() }
      }
      return state
    } catch {
      if generation == token, state != .stopped {
        creatingEngine = nil
        finishEngineWaiters(.failure(error))
        if pending?.id == work.id { pending = nil }
        state = .unavailable
      }
      throw error
    }
  }

  public func stop() async {
    generation += 1
    state = .stopped
    pending?.task.cancel()
    pending = nil
    creatingEngine?.cancel()
    creatingEngine = nil
    finishEngineWaiters(.failure(CancellationError()))
    let engine = engine
    self.engine = nil
    await engine?.stop()
    await transport.stop()
  }

  /// Admission ends at construction, before the coordinator's potentially long P3 receive pass.
  public func waitForEngine() async throws -> Engine? {
    try Task.checkCancellation()
    guard state != .stopped else { throw CancellationError() }
    if state == .legacy { return nil }
    if let engine { return engine }
    guard case .available = state, creatingEngine != nil else { throw ArrivalFailure.unavailable }
    let id = UUID()
    return try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Engine?, Error>) in
        if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
        else { engineWaiters[id] = continuation }
      }
    }, onCancel: { Task { await self.cancelEngineWaiter(id) } })
  }
  private func cancelEngineWaiter(_ id: UUID) { engineWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
  private func finishEngineWaiters(_ result: Result<Engine?, Error>) {
    let waiting = engineWaiters.values
    engineWaiters.removeAll()
    for waiter in waiting { waiter.resume(with: result) }
  }
}

extension BackendArrivalComposition {
  /// The same registered identity signs ordinary control and transfer bodies. PUT is deliberately
  /// separate from legacy identity.signRequest's GET/POST-only interface; its proof bytes are unchanged.
  public struct TransferProof: ArrivalTransferProofPort {
    let identity: BackendCloudAccountIdentity
    let subject: String
    let deviceId: String
    public init(identity: BackendCloudAccountIdentity, subject: String, deviceId: String) {
      self.identity = identity
      self.subject = subject
      self.deviceId = deviceId
    }
    public func signTransfer(method: String, pathAndQuery: String, body: Data, timestamp: Int64,
      requestId: String) async throws -> CloudRequestProof {
      guard ["GET", "PUT"].contains(method), pathAndQuery.hasPrefix("/v1/transfers/"),
        !pathAndQuery.contains("\n"), !pathAndQuery.contains("\r"),
        body.count <= CloudArrivalWire.maximumPartBytes else { throw CloudFailure.invalidRequest }
      try CloudArrivalWire.uuid(requestId)
      let session = try await identity.credentials(), registration = try await identity.deviceRegistration()
      guard session.user.id == subject, registration.deviceId == deviceId else { throw ArrivalFailure.identityMismatch }
      let bytes = Data("TD-CLOUD-1\n\(method)\n\(pathAndQuery)\n\(timestamp)\n\(requestId)\n\(CloudSecretsCrypto.hash(body))".utf8)
      let signature = try await identity.signDevicePayload(bytes, deviceId: deviceId)
      try Task.checkCancellation()
      let current = try await identity.credentials()
      guard current.user.id == subject else { throw ArrivalFailure.identityMismatch }
      return .init(deviceId: deviceId, time: timestamp, requestId: requestId,
        signature: BackendCloudAccountIdentity.base64(signature))
    }
  }

  /// Resources belong to one account lifetime. Sender and download cache share exactly one pump,
  /// while their ciphertext journals have separate directories under the account's existing root.
  public actor Engine {
    public let subject: String
    public let directory: URL
    public let routes: Routes
    public typealias Publish = @Sendable ([ArrivalEntry], ArrivalDeleteIntent?) async throws -> ArrivalIndexPublished
    private var publisher: Publish?
    private var sourceChange: (@Sendable (String) async -> Void)?
    private var sourceEvents: (@Sendable (ArrivalSourceChange) async -> Void)?
    public private(set) var sourceBatch: BackendArrivalSourceBatch?
    public private(set) var catalog: ArrivalVerifiedIndex?
    public private(set) var catalogRunner: BackendArrivalCatalogRunner?
    public private(set) var publicationRuntime: BackendArrivalCatalogRuntime?
    public private(set) var sourceStatus: BackendArrivalE2UploadReporting.Status?
    public let sender: CloudArrivalSender
    public let receiver: CloudArrivalReceiver
    public let journal: CloudArrivalJournal
    public let receiveParts: ArrivalReceiveTransport
    public let records: Records
    public let unlock: AccountUnlock
    public let e2Readiness = BackendArrivalE2Readiness()
    private var stopped = false
    private var resuming = false
    private var resumeWork: Task<Void, Error>?
    private var receiving = false
    private var receiveWork: Task<ArrivalReceiveResult, Error>?
    private var attachments: [Attachment] = []
    private var attachmentRevision = 0
    private var contentContext: AttachmentContext?
    private var contentPreparation: (id: UUID, task: Task<BackendArrivalOriginalContent, Error>)?
    private var originalContent: BackendArrivalOriginalContent?
    private var receiveStage: ArrivalPinnedRangeStage?
    private var transferSamples: BackendArrivalTransferSamples?
    private var transferObservation: Task<(UUID, UUID), Never>?
    private var stopping: Task<Void, Never>?
    public private(set) var catalogClassCut: ArrivalCatalogClassCut?
    public private(set) var transferReportingUnavailable = false

    public init(subject: String, directory: URL, transport: CloudArrivalTransport, unlock: AccountUnlock,
      records: Records) throws {
      try self.init(subject: subject, directory: directory, transport: transport, unlock: unlock,
        records: records, receivePartPort: nil)
    }

    /// The same receiver can use an injected authenticated part port in isolated owner checks.
    /// Production retains its one shared pump/cache transport through the compatible initializer.
    init(subject: String, directory: URL, transport: CloudArrivalTransport, unlock: AccountUnlock,
      records: Records, receivePartPort: (any ArrivalReceivePartPort)?) throws {
      try CloudArrivalWire.uuid(subject)
      guard directory.isFileURL else { throw CloudFailure.invalidRequest }
      let pump = ArrivalTransferPump()
      self.subject = subject
      self.directory = directory
      let journal = CloudArrivalJournal(directory: directory.appendingPathComponent("send", isDirectory: true))
      let cache = CloudArrivalJournal(directory: directory.appendingPathComponent("receive", isDirectory: true))
      self.journal = journal
      self.sender = try CloudArrivalSender(account: subject, journal: journal,
        transport: .init(transport: transport), pump: pump)
      let parts = ArrivalReceiveTransport(transport: transport, pump: pump, cache: cache)
      self.receiveParts = parts
      self.records = records
      self.unlock = unlock
      let routes = Routes(records: records)
      self.routes = routes
      self.receiver = CloudArrivalReceiver(subject: subject, parts: receivePartPort ?? parts,
        trust: HistoricalKeysOnly(), unlock: unlock, placement: routes,
        disposition: { try await routes.disposition($0) }, removal: { try await routes.remove($0) },
        placementOrder: BackendArrivalRecords.placementOrder)
    }

    public func stop() async {
      if let stopping { await stopping.value; return }
      guard !stopped else { return }
      stopped = true
      attachmentRevision += 1
      publisher = nil; sourceChange = nil; sourceEvents = nil; catalog = nil
      catalogClassCut = nil; sourceStatus = nil; transferReportingUnavailable = false
      let batch = sourceBatch, runner = catalogRunner
      let runtime = publicationRuntime, observation = transferObservation
      let samples = transferSamples, content = originalContent, stage = receiveStage
      let preparation = contentPreparation?.task, receiving = receiveWork, resuming = resumeWork
      receiveWork = nil; resumeWork = nil
      receiving?.cancel(); resuming?.cancel()
      sourceBatch = nil; catalogRunner = nil; publicationRuntime = nil
      transferObservation = nil; transferSamples = nil
      originalContent = nil; receiveStage = nil; contentPreparation = nil
      contentContext?.lifetime.invalidate(); contentContext = nil
      attachments.removeAll()
      preparation?.cancel()
      let sender = sender, receiver = receiver, records = records, routes = routes, unlock = unlock
      let work = Task {
        // Compatible hosts can stop before common content preparation. Revoke their real
        // record writer too, before waiting for an attachment or transfer to drain.
        await records.stop()
        await batch?.stop()
        await runner?.stop()
        if let receiving { _ = try? await receiving.value }
        if let resuming { _ = try? await resuming.value }
        if let observation {
          let tokens = await observation.value
          await sender.arrivalRemoveTransferObserver(tokens.0)
          await receiver.arrivalRemoveTransferObserver(tokens.1)
        }
        await samples?.stop()
        // Stop every retained attachment before retiring the stores it may still be draining.
        await routes.stop()
        await runtime?.stop()
        if let preparation, let made = try? await preparation.value { await made.stop() }
        await content?.stop()
        await stage?.drain()
        await unlock.stop()
      }
      stopping = work
      await work.value
    }

    /// Factories use this before any wave is built. Constructors retain only the existing
    /// account dependencies; source reads and key/store IO remain deferred to real use.
    public func prepareArrivalContent(_ context: AttachmentContext) async throws {
      try validateContentContext(context)
      try await context.check()
      try validateContentContext(context)
      if let bound = contentContext {
        guard bound.lifetime === context.lifetime, bound.device == context.device,
          bound.transport === context.transport else { throw ArrivalFailure.identityMismatch }
        if originalContent != nil { return }
      }
      let work: (id: UUID, task: Task<BackendArrivalOriginalContent, Error>)
      if let contentPreparation { work = contentPreparation }
      else {
        let stage = try ArrivalPinnedRangeStage(directory: directory.appendingPathComponent("ranges", isDirectory: true),
          subject: subject, unlock: unlock, lifetime: context.lifetime)
        contentContext = context
        receiveStage = stage
        work = (UUID(), Task {
          try await context.check()
          let content = try await BackendArrivalOriginalContent.attach(context)
          do { try await context.check(); return content }
          catch { await content.stop(); throw error }
        })
        contentPreparation = work
      }
      do {
        let content = try await work.task.value
        try await context.check()
        try validateContentContext(context)
        if contentPreparation?.id == work.id {
          originalContent = content
          contentPreparation = nil
        }
        guard originalContent === content else { throw CancellationError() }
      } catch {
        // A cancelled waiter cannot tear down another factory's shared preparation.
        if !Task.isCancelled, !stopped, contentPreparation?.id == work.id {
          let stage = receiveStage
          work.task.cancel()
          if let made = try? await work.task.value { await made.stop() }
          await stage?.drain()
          if contentPreparation?.id == work.id {
            receiveStage = nil; contentContext = nil; contentPreparation = nil
          }
        }
        throw error
      }
    }
    private func validateContentContext(_ context: AttachmentContext) throws {
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      guard context.engine === self, context.subject == subject,
        context.directory.standardizedFileURL == directory.standardizedFileURL else { throw ArrivalFailure.identityMismatch }
      guard context.capabilities.enabled, context.capabilities.storageEntitled,
        Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(context.capabilities.formats))
      else { throw ArrivalFailure.featureDisabled }
      try context.lifetime.check()
    }
    public func arrivalContent() throws -> BackendArrivalOriginalContent {
      guard !stopped, let originalContent, let context = contentContext else { throw ArrivalFailure.unavailable }
      try context.lifetime.check()
      return originalContent
    }
    public func arrivalReceiveStage() throws -> ArrivalPinnedRangeStage {
      guard !stopped, let receiveStage, let context = contentContext else { throw ArrivalFailure.unavailable }
      try context.lifetime.check()
      return receiveStage
    }
    public func bindTransferSamples(_ samples: BackendArrivalTransferSamples) throws {
      guard !stopped, transferSamples == nil else { throw ArrivalFailure.unavailable }
      transferSamples = samples
      let sender = sender, receiver = receiver
      transferObservation = Task { [weak self] in
        let upload = await sender.arrivalObserveTransfers { [weak self] sample in
          await self?.recordTransfer(sample, sink: samples)
        }
        let download = await receiver.arrivalObserveTransfers { [weak self] sample in
          await self?.recordTransfer(sample, sink: samples)
        }
        return (upload, download)
      }
    }
    private func recordTransfer(_ sample: ArrivalTransferSample, sink: BackendArrivalTransferSamples) async {
      guard !stopped, transferSamples === sink else { return }
      await sink.record(sample)
    }

    private func reportTransfers(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      guard !stopped else { throw CancellationError() }
      guard let transferSamples else { return }
      do {
        try await transferSamples.report(generation: index.generation, index: index, result: result)
        guard !stopped else { throw CancellationError() }
        transferReportingUnavailable = false
      } catch is CancellationError { throw CancellationError() }
      catch {
        guard !stopped else { throw CancellationError() }
        // Reporting failure is explicit, but cannot prevent a verified ordinary placement.
        transferReportingUnavailable = true
      }
    }

    public func attach(_ attachment: Attachment) async throws {
      guard !stopped else { throw CancellationError() }
      try await routes.attach(attachment)
      guard !stopped else { throw CancellationError() }
      attachments.append(attachment)
      attachmentRevision += 1
    }

    /// The caller supplies the actual registered delegation closure, never a guessed kind list.
    /// Read the live closures again after sources.ready; no failed/zero result is cached here.
    public func arrivalEvidence(expectedSourceIds: Set<String>) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      guard !stopped else { throw CancellationError() }
      let revision = attachmentRevision
      if let contentContext { try await contentContext.check() }
      let readers = attachments.compactMap(\.arrivalEvidence)
      var facts: [BackendArrivalDelegatedEvidence.Fact] = []
      for read in readers {
        try Task.checkCancellation()
        guard !stopped, attachmentRevision == revision else { throw ArrivalFailure.unavailable }
        if let contentContext { try await contentContext.check() }
        facts += try await read()
      }
      if let contentContext { try await contentContext.check() }
      try Task.checkCancellation()
      guard !stopped, attachmentRevision == revision else { throw ArrivalFailure.unavailable }
      try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expectedSourceIds)
      return facts
    }
    public func startAttachments() async throws {
      guard !stopped else { throw CancellationError() }
      if let transferObservation { _ = await transferObservation.value }
      guard !stopped else { throw CancellationError() }
      try await routes.start()
    }
    public func bindPublicationRuntime(_ runtime: BackendArrivalCatalogRuntime) throws {
      guard !stopped, publicationRuntime == nil else { throw ArrivalFailure.unavailable }
      publicationRuntime = runtime
    }
    public func bindCatalogRunner(_ runner: BackendArrivalCatalogRunner) throws {
      guard !stopped, catalogRunner == nil else { throw ArrivalFailure.unavailable }
      catalogRunner = runner
    }
    public func receiveAccountCatalog(_ answer: ArrivalIndexAnswer) async throws -> BackendArrivalCatalogRunner.Applied {
      let result = try await receive(answer, projectId: nil)
      guard !stopped, let catalog, catalog.generation == answer.generation else { throw CancellationError() }
      return .init(index: catalog, result: result)
    }
    public func bindPublisher(_ publish: @escaping Publish,
      sourceChanged: @escaping @Sendable (String) async -> Void) throws {
      guard !stopped, publisher == nil else { throw ArrivalFailure.unavailable }
      publisher = publish; sourceChange = sourceChanged
    }
    public func publish(_ entries: [ArrivalEntry], deleteIntent: ArrivalDeleteIntent? = nil) async throws -> ArrivalIndexPublished {
      guard !stopped, let publisher else { throw ArrivalFailure.unavailable }
      if let contentContext { try await contentContext.check() }
      let result = try await publisher(entries, deleteIntent)
      if let contentContext { try await contentContext.check() }
      guard !stopped else { throw CancellationError() }
      return result
    }
    public func bindSourceEvents(_ callback: @escaping @Sendable (ArrivalSourceChange) async -> Void) throws {
      guard !stopped, sourceEvents == nil else { throw ArrivalFailure.unavailable }
      sourceEvents = callback
    }
    public func bindSourceBatch(_ batch: BackendArrivalSourceBatch) throws {
      guard !stopped, sourceBatch == nil else { throw ArrivalFailure.unavailable }
      sourceBatch = batch
    }
    public func recordSourceStatus(_ status: BackendArrivalE2UploadReporting.Status) {
      guard !stopped else { return }
      sourceStatus = status
    }
    public func sourceChanged(_ kind: String, scope: BackendArrivalB10Scope) async throws {
      guard !stopped, let sourceBatch else { throw ArrivalFailure.unavailable }
      try BackendArrivalSourceRuntime.checkScope(scope, subject: subject)
      try await sourceBatch.changed(.init(projectId: nil, kind: kind), scope: scope)
      guard !stopped else { throw CancellationError() }
      try BackendArrivalSourceRuntime.checkScope(scope, subject: subject)
    }
    public func sourceChanged(_ kind: String) async {
      guard !stopped else { return }
      if let sourceEvents { await sourceEvents(.init(projectId: nil, kind: kind)) }
      else { await sourceChange?(kind) }
    }
    public func event(_ type: String) async throws {
      guard !stopped else { throw CancellationError() }
      if let contentContext { try await contentContext.check() }
      try await prepareE2Lifecycle()
      if type == "arrival.changed" || type == "hello" || type == "sources.ready" {
        await e2Readiness.invalidate()
      }
      var failure: (any Error)?
      if type == "sources.ready" {
        do { try await unlock.refreshCapabilities() } catch { failure = error }
      }
      if type == "sources.ready" {
        // One unavailable owner must not strand later owners (including the source replay).
        // The sole direct Routes attachment is E2 readiness, whose event callback is inert.
        for attachment in attachments {
          guard !stopped else { throw CancellationError() }
          if let contentContext { try await contentContext.check() }
          do { try await attachment.event(type) } catch { if failure == nil { failure = error } }
        }
      } else {
        do { try await routes.event(type) } catch { if failure == nil { failure = error } }
      }
      guard !stopped else { throw CancellationError() }
      if type == "arrival.changed" || type == "hello" || type == "sources.ready" {
        do { _ = try await catalogRunner?.refresh() } catch { if failure == nil { failure = error } }
      }
      guard !stopped else { throw CancellationError() }
      if type == "sources.ready" { await sourceBatch?.retry() }
      if let failure { throw failure }
    }
    public func beforeLocalSession() async throws {
      guard !stopped else { throw CancellationError() }
      try await e2BeforeLocalSession()
    }

    public func updateCapabilities(_ capabilities: ArrivalCapabilities) async throws {
      guard !stopped else { throw CancellationError() }
      await e2Readiness.invalidate()
      try await unlock.acceptCapabilities(capabilities)
    }

    public func resume() async throws {
      guard !stopped else { throw CancellationError() }
      guard !resuming else { return }
      resuming = true
      let work = Task { try await self.resumeNow() }
      resumeWork = work
      defer { resuming = false; resumeWork = nil }
      try await withTaskCancellationHandler(operation: {
        try await work.value
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
      }, onCancel: { work.cancel() })
    }
    private func resumeNow() async throws {
      if let transferObservation { _ = await transferObservation.value }
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      for record in try await journal.recover(account: subject) {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        _ = try await sender.resume(bundleId: record.bundleId)
      }
      _ = try await catalogRunner?.refresh()
    }

    public func inventory(kind: String, projectId: String?) async throws -> ArrivalInventoryRoot {
      guard !stopped else { throw CancellationError() }
      let snapshot = try await routes.snapshot(projectId: projectId, kind: kind)
      guard snapshot.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
      var entries: [ArrivalEntry] = []
      for try await entry in snapshot.entries {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        entries.append(entry)
      }
      return try ArrivalWholeSetProof.records(entries)
    }

    public func receive(_ answer: ArrivalIndexAnswer, projectId: String?) async throws -> ArrivalReceiveResult {
      guard !stopped else { throw CancellationError() }
      guard !receiving else { throw ArrivalReceiveFailure.ownerBusy }
      receiving = true
      let work = Task { try await self.receiveNow(answer, projectId: projectId) }
      receiveWork = work
      defer { receiving = false; receiveWork = nil }
      return try await withTaskCancellationHandler(operation: {
        let result = try await work.value
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        return result
      }, onCancel: { work.cancel() })
    }

    private func receiveNow(_ answer: ArrivalIndexAnswer, projectId: String?) async throws -> ArrivalReceiveResult {
      if let transferObservation { _ = await transferObservation.value }
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      if projectId == nil {
        let cut = try await receiver.readCatalogClassCut(answer)
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        catalogClassCut = cut
        // G71 authenticates ordinary partitions but exposes no receive/report capability for
        // them. Keep the signed cut and known full head; refuse a false full-index promotion.
        guard cut.protectedVerified else { throw ArrivalFailure.unavailable }
      }
      let index = try await receiver.readIndex(answer, projectId: projectId)
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      catalog = index
      try await routes.catalog(index, result: nil)
      if projectId == nil { try await reportTransfers(index, result: nil) }
      guard !stopped else { throw CancellationError() }
      try await records.verifiedOrigin(.init(deviceId: answer.createdBy,
        sequence: .zero, committedAt: answer.committedAt))
      do {
        let result = try await receiver.receive(index)
        await records.finishedIndex()
        guard !stopped else { throw CancellationError() }
        try await routes.catalog(index, result: result)
        if projectId == nil { try await reportTransfers(index, result: result) }
        guard !stopped else { throw CancellationError() }
        return result
      } catch {
        await records.finishedIndex()
        throw error
      }
    }
  }

  private struct HistoricalKeysOnly: ArrivalReceiveTrustPort {
    func authorKey(deviceId: String) throws -> CloudPublicJWK {
      // The receiver's authenticated descriptor/index answers supply historical public keys.
      // A roster fallback could silently make an offline/superseded author a recovery dependency.
      throw ArrivalFailure.invalidSignature
    }
  }
}

extension BackendArrivalComposition {
  /// The original record owners remain the only writers. The source resolver is supplied by the
  /// registration actor so it sees the actual activated stores, including retries and local choices.
  public actor Records: ArrivalSourcePort, ArrivalPlacementPort {
    public typealias Resolve = @Sendable (String, Int) async throws -> [BackendArrivalRecords.Source]
    /// The writer must recheck this account lifetime inside its existing edit lease, immediately
    /// before mutation. A read-side account check cannot grant a suspended writer that authority.
    public typealias Apply = @Sendable (BackendArrivalRecords.Source, ArrivalEntry, CloudImportOrigin) async throws -> CloudVerification
    private let resolve: Resolve
    private let current: @Sendable () async throws -> Bool
    private let keyEpoch: @Sendable () async throws -> Int
    private let localDisposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    private var attachmentDisposition: (@Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition?)?
    private let apply: Apply?
    private let writeLifetime: CloudArrivalWriteLifetime?
    private var stopped = false
    private var origin: CloudImportOrigin?
    private var staged: [String: (entry: ArrivalEntry, source: BackendArrivalRecords.Source, origin: CloudImportOrigin, bytes: Data)] = [:]

    public init(resolve: @escaping Resolve, current: @escaping @Sendable () async throws -> Bool,
      keyEpoch: @escaping @Sendable () async throws -> Int,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition, apply: Apply? = nil, writeLifetime: CloudArrivalWriteLifetime? = nil) {
      self.resolve = resolve
      self.current = current
      self.keyEpoch = keyEpoch
      self.localDisposition = disposition
      self.apply = apply
      self.writeLifetime = writeLifetime
    }

    private func check() async throws {
      try Task.checkCancellation()
      guard !stopped, try await current() else { throw CancellationError() }
    }
    public func stop() {
      writeLifetime?.invalidate()
      stopped = true
      staged.removeAll()
      origin = nil
      attachmentDisposition = nil
    }
    public func bindAttachmentDisposition(_ policy: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition?) async throws {
      try await check()
      attachmentDisposition = policy
    }
    /// Only the engine calls this after receiver.readIndex authenticated the original publication.
    public func verifiedOrigin(_ origin: CloudImportOrigin) async throws {
      try await check()
      guard staged.isEmpty else { throw ArrivalReceiveFailure.ownerBusy }
      self.origin = origin
    }
    public func finishedIndex() { staged.removeAll(); origin = nil }
    public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
      try await check()
      if let value = try await attachmentDisposition?(entry), value != .required {
        try await check()
        return value
      }
      let value = try await localDisposition(entry)
      try await check()
      return value
    }

    public func capture(kind: String, keyEpoch: Int, projectId: String?) async throws -> [ArrivalEntry] {
      try await check()
      let sources = try await resolve(kind, keyEpoch)
      guard !sources.isEmpty else { throw ArrivalFailure.unavailable }
      var entries: [ArrivalEntry] = []
      let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: CloudSyncBytes.now(), watermarks: [:])
      for source in sources {
        guard source.kind == kind else { throw ArrivalFailure.invalidWire }
        for try await page in await source.pages(cut: cut) {
          try await check()
          for entry in page.entries where entry.projectId == projectId {
            guard try await disposition(entry) == .required else { throw ArrivalFailure.unavailable }
            entries.append(entry)
          }
        }
      }
      try await check()
      return entries
    }
    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await check()
      let epoch = try await keyEpoch()
      let sources = try await resolve(kind, epoch)
      guard !sources.isEmpty, sources.allSatisfy({ $0.kind == kind }) else { throw ArrivalFailure.unavailable }
      let reader = Rows(sources: sources, projectId: projectId, owner: self)
      return .init(scanComplete: true, entries: AsyncThrowingStream(unfolding: { try await reader.next() }))
    }
    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await check()
      guard maximumBytes > 0, entry.payloadType == "td-arrival-owned-record-1" else { throw ArrivalFailure.invalidWire }
      guard try await disposition(entry) == .required else { throw ArrivalFailure.unavailable }
      let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      guard offset.value <= bytes.count, bytes.count == entry.rawBytes.value,
        CloudSecretsCrypto.hash(bytes) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      return bytes.subdata(in: Int(offset.value)..<min(bytes.count, Int(offset.value) + maximumBytes))
    }
    private func key(_ entry: ArrivalEntry) -> String { entry.recordId + "\n" + entry.versionId }
    public func stage(entry: ArrivalEntry) async throws {
      try await check()
      guard entry.payloadType == "td-arrival-owned-record-1", entry.removed == nil,
        let row = entry.payload.raw["row"].string, let origin else { throw ArrivalReceiveFailure.unsupportedPlacement }
      guard try await disposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
      let sources = try await resolve(entry.kind, entry.keyEpoch)
      let matching = sources.filter { $0.kind == entry.kind && $0.adapter.inventoryRows.contains(row) }
      guard matching.count == 1, let source = matching.first else { throw ArrivalReceiveFailure.unsupportedPlacement }
      try await check()
      staged[key(entry)] = (entry, source, origin, Data())
    }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await check()
      guard var pending = staged[key(entry)], pending.entry == entry, offset.value == pending.bytes.count,
        bytes.count <= CloudArrivalWire.maximumManifestBytes - pending.bytes.count else { throw ArrivalFailure.invalidLayout }
      pending.bytes.append(bytes)
      staged[key(entry)] = pending
    }
    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await check()
      guard let apply else { throw ArrivalReceiveFailure.unsupportedPlacement }
      guard let pending = staged[key(entry)], pending.entry == entry,
        pending.bytes.count == entry.rawBytes.value, CloudSecretsCrypto.hash(pending.bytes) == entry.rawSha256,
        try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes) == pending.bytes
      else { throw ArrivalFailure.checksumMismatch }
      guard try await disposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
      try await check()
      let verified = try await apply(pending.source, entry, pending.origin)
      try await check()
      guard verified.verified else { throw ArrivalReceiveFailure.ownerVerification }
      staged.removeValue(forKey: key(entry))
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256,
        normalizedSha256: entry.normalizedSha256)
    }
    public func abandon(entry: ArrivalEntry) { staged.removeValue(forKey: key(entry)) }

    private actor Rows {
      let sources: [BackendArrivalRecords.Source]
      let projectId: String?
      let owner: Records
      var sourceIndex = 0
      var iterator: AsyncThrowingStream<BackendArrivalRecords.Page, Error>.Iterator?
      var entries = [ArrivalEntry]().makeIterator()
      init(sources: [BackendArrivalRecords.Source], projectId: String?, owner: Records) {
        self.sources = sources; self.projectId = projectId; self.owner = owner
      }
      func next() async throws -> ArrivalEntry? {
        while true {
          try await owner.check()
          while let entry = entries.next() {
            if entry.projectId == projectId {
              guard try await owner.disposition(entry) == .required else { throw ArrivalFailure.unavailable }
              return entry
            }
          }
          if iterator == nil {
            guard sourceIndex < sources.count else { return nil }
            let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: CloudSyncBytes.now(), watermarks: [:])
            iterator = await sources[sourceIndex].pages(cut: cut).makeAsyncIterator()
            sourceIndex += 1
          }
          guard var pull = iterator else { throw ArrivalFailure.unavailable }
          let page = try await pull.next(isolation: self)
          iterator = pull
          if let page { entries = page.entries.makeIterator() } else { iterator = nil }
        }
      }
    }
  }
}

extension BackendArrivalComposition {
  /// Ordinary keys stay with the existing account brain owner. Secret roots stay in the existing
  /// protected store and L4b's authenticated release/ack owner, never a new file or reset path.
  public actor AccountUnlock: ArrivalUnlockPort {
    private let identity: BackendCloudAccountIdentity
    private let subject: CloudSubject
    private let device: CloudDeviceRegistration
    private let sessionId: String
    private let brain: @Sendable (Int) async throws -> Data
    private let local: any CloudSecretsLocalKeyPort
    private let context: KeyContext
    private let secrets: BackendArrivalUnlock
    public let e3Recovery: BackendArrivalE3Recovery
    private var stopped = false
    private var opening: Task<Void, Error>?

    public init(identity: BackendCloudAccountIdentity, subject: CloudSubject, device: CloudDeviceRegistration,
      sessionId: String, capabilities: ArrivalCapabilities, transport: CloudArrivalTransport,
      brain: @escaping @Sendable (Int) async throws -> Data, local: any CloudSecretsLocalKeyPort,
      approved: @escaping @Sendable () async throws -> Bool, recoveryOnly: Bool = false) {
      self.identity = identity; self.subject = subject; self.device = device
      self.sessionId = sessionId; self.brain = brain; self.local = local
      let context = KeyContext(identity: identity, subject: subject, device: device, sessionId: sessionId,
        capabilities: capabilities, transport: transport, approved: approved, recoveryOnly: recoveryOnly)
      self.context = context
      let ordinary = ArrivalUnlockStorePort(read: { _, epoch, _ in try await brain(epoch) },
        save: { _, key, context in
          guard try await brain(context.capabilities.brainEpoch) == key else { throw ArrivalFailure.checksumMismatch }
        })
      let stores = BackendArrivalUnlock.protectedStores(secrets: local, brain: ordinary)
      let secrets = BackendArrivalUnlock(context: { try await context.snapshot() },
        service: .init(escrow: { request in
          do { return try await transport.escrow(request) }
          catch { try await context.refreshAfterPolicyRace(error); throw error }
        }, release: { request in
          do { return try await transport.release(request) }
          catch { try await context.refreshAfterPolicyRace(error); throw error }
        }, ack: { request in
          let answer = try await transport.ack(request)
          try await context.refresh()
          return answer
        }), keys: identity, store: stores)
      self.secrets = secrets
      self.e3Recovery = BackendArrivalE3Recovery(context: { try await context.snapshot() },
        refresh: { try await context.refresh() }, local: local, unlock: secrets, keys: identity,
        policy: { try await transport.policy($0) })
    }

    public func stop() async {
      stopped = true
      opening?.cancel(); opening = nil
      await context.stop()
      await secrets.signOut()
    }
    public func refresh() async throws { try await context.refresh() }
    public func acceptCapabilities(_ capabilities: ArrivalCapabilities) async throws {
      try await context.accept(capabilities)
    }
    public func bindCapabilityRefresh(_ refresh: @escaping @Sendable () async throws -> ArrivalCapabilityState) async {
      guard !stopped else { return }
      await context.bindCapabilityRefresh(refresh)
    }
    public func refreshCapabilities() async throws {
      guard !stopped else { throw CancellationError() }
      try await context.refresh()
    }
    public func epoch(for storageClass: CloudStorageClass) async throws -> Int {
      try await context.checkAccount()
      let capabilities = await context.capabilities
      return storageClass == .brain ? capabilities.unlock.brainEpoch : capabilities.unlock.epoch
    }
    public func brainEpoch() async throws -> Int {
      try await context.checkAccount()
      return await context.capabilities.unlock.brainEpoch
    }
    public func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      try await context.checkAccount()
      if storageClass == .brain {
        let epoch = await context.capabilities.unlock.brainEpoch
        guard keyEpoch > 0, keyEpoch <= epoch else { throw ArrivalUnlockFailure.missingRoot }
        let key = try await brain(keyEpoch)
        try await context.checkAccount()
        guard !stopped, key.count == 32 else { throw ArrivalUnlockFailure.missingRoot }
        return key
      }
      let facts = try await context.facts()
      guard keyEpoch > 0, keyEpoch <= facts.capabilities.unlock.epoch else { throw ArrivalUnlockFailure.missingRoot }
      let context = context
      if let held = try await BackendArrivalE3Recovery.existingRoot(subject: subject, device: device,
        capabilities: facts.capabilities, approved: facts.approved, keyEpoch: keyEpoch, local: local,
        current: {
          let current = try await context.facts()
          return current.capabilities == facts.capabilities && current.approved == facts.approved
        }) { return held }
      let advertised = facts.capabilities.unlock
      // A wholly absent escrow advertisement is the separate off gate, not a policy race.
      // Existing holders above and ordinary data keep their independent paths.
      guard advertised.wrappingKeyId != nil || advertised.wrappingPublicKeySpki != nil ||
        advertised.serviceSigningKeyId != nil || advertised.serviceSigningPublicJwk != nil || advertised.recovery != nil else {
        throw ArrivalUnlockFailure.missingRecoveryMetadata
      }
      let work: Task<Void, Error>
      if let opening { work = opening }
      else {
        let recovery = e3Recovery
        work = Task { try await recovery.prepare() }
        opening = work
      }
      do {
        try await work.value
        opening = nil
        guard !stopped else { throw CancellationError() }
        return try await e3Recovery.rootKey(keyEpoch: keyEpoch)
      } catch { opening = nil; throw error }
    }
  }

  private actor KeyContext {
    let identity: BackendCloudAccountIdentity
    let subject: CloudSubject
    let device: CloudDeviceRegistration
    let sessionId: String
    let transport: CloudArrivalTransport
    let approved: @Sendable () async throws -> Bool
    let recoveryOnly: Bool
    var capabilities: ArrivalCapabilities
    var approval: Bool?
    var stopped = false
    var capabilityRefresh: (@Sendable () async throws -> ArrivalCapabilityState)?
    init(identity: BackendCloudAccountIdentity, subject: CloudSubject, device: CloudDeviceRegistration,
      sessionId: String, capabilities: ArrivalCapabilities, transport: CloudArrivalTransport,
      approved: @escaping @Sendable () async throws -> Bool, recoveryOnly: Bool) {
      self.recoveryOnly = recoveryOnly
      self.identity = identity; self.subject = subject; self.device = device; self.sessionId = sessionId
      self.capabilities = capabilities; self.transport = transport; self.approved = approved
    }
    func stop() { stopped = true; capabilityRefresh = nil }
    func checkAccount() async throws {
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      let current = try await identity.credentials(), registration = try await identity.deviceRegistration()
      guard !stopped, current.user.id == subject.sub, registration == device,
        try BackendArrivalComposition.sessionId(current) == sessionId else { throw ArrivalUnlockFailure.staleContext }
    }
    func facts() async throws -> (capabilities: ArrivalCapabilities, approved: Bool) {
      try await checkAccount()
      let approved: Bool
      if let approval { approved = approval }
      else { approved = try await self.approved(); approval = approved }
      try await checkAccount()
      return (capabilities, approved)
    }
    func snapshot() async throws -> ArrivalUnlockContext {
      let facts = try await facts()
      if recoveryOnly {
        let unlock = facts.capabilities.unlock
        guard facts.capabilities.storageEntitled, let policy = unlock.policyVersion,
          let recovery = unlock.recovery, unlock.wrappingKeyId != nil, unlock.serviceSigningKeyId != nil
        else { throw ArrivalFailure.featureDisabled }
        return .init(subject: subject, sessionId: sessionId, target: device, capabilities: unlock,
          policyVersion: policy, vaultVersion: recovery.vaultVersion,
          recoveryVersion: CloudSequence(UInt64(recovery.recoveryVersion.value)),
          recoveryPublicKey: recovery.recoveryPublicJwk, recoveryWords: recovery.recoveryWords,
          enabled: true, active: true, approvedSource: facts.approved)
      }
      return try .init(subject: subject, sessionId: sessionId, target: device,
        authenticatedCapabilities: facts.capabilities, active: true, approvedSource: facts.approved,
        switches: .init(arrivalV2: true, arrivalEscrow: true))
    }
    func bindCapabilityRefresh(_ refresh: @escaping @Sendable () async throws -> ArrivalCapabilityState) {
      guard !stopped else { return }
      capabilityRefresh = refresh
    }
    func refresh() async throws {
      try await checkAccount()
      let state: ArrivalCapabilityState
      if let capabilityRefresh { state = try await capabilityRefresh() }
      else { state = try await transport.capabilities() }
      guard case .available(let answer) = state, (answer.enabled || recoveryOnly), answer.storageEntitled
      else { throw ArrivalFailure.featureDisabled }
      try await accept(answer)
    }
    func accept(_ answer: ArrivalCapabilities) async throws {
      try await checkAccount()
      guard answer.enabled || recoveryOnly, answer.storageEntitled else { throw ArrivalFailure.featureDisabled }
      capabilities = answer
      approval = nil
    }
    func refreshAfterPolicyRace(_ error: any Error) async throws {
      if case ArrivalFailure.remote(_, let detail) = error, detail.code == "policy_changed" { try await refresh() }
    }
  }

  public static func sessionId(_ session: CloudAuthSession) throws -> String {
    let parts = session.accessToken.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3, let bytes = BackendCloudAccountIdentity.unbase64(String(parts[1])),
      let id = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: 32_768).raw["session_id"].string
    else { throw ArrivalUnlockFailure.staleContext }
    try CloudArrivalWire.uuid(id)
    return id
  }
}
