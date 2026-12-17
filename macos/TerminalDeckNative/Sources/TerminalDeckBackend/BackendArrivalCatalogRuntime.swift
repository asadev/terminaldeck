import Foundation
import TerminalDeckNativeCore

/// Production bindings for the common publication owner; tests replace only the outside ports.
public actor BackendArrivalCatalogRuntime {
  public static let contentKinds: Set<String> = ["memory", "seats", "rules", "projects", "project-folders", "code",
    "keys", "ai-settings", "ai-programs", "chats", "app-chats", "settings", "tasks", "cloud-folder", "artifacts",
    "browser", "browser-logins", "servers", "devices", "background", "app-history"]
  public let publisher: BackendArrivalCatalogPublisher
  private var exhaustive: @Sendable () async throws -> Bool = { false }
  private var stopped = false
  private let inventory: ArrivalE1CatalogueInventory
  private let classCuts: ClassCuts
  private init(publisher: BackendArrivalCatalogPublisher, inventory: ArrivalE1CatalogueInventory, classCuts: ClassCuts) {
    self.publisher = publisher; self.inventory = inventory; self.classCuts = classCuts
  }

  /// Activation supplies the actual registered closure, never the list of owners that happened
  /// to answer. Late owners keep bootstrap unavailable until sources.ready binds their evidence.
  public func bindArrivalEvidence(_ read: @escaping @Sendable () async throws -> ArrivalE1CatalogueInventory.Evidence) async throws {
    guard !stopped else { throw CancellationError() }
    try await inventory.bindArrivalEvidence(read)
  }
  public func bindArrivalEvidence(_ attachments: [BackendArrivalComposition.Attachment],
    expectedSourceIds: Set<String>) async throws {
    try await bindArrivalEvidence {
      try await ArrivalE1CatalogueInventory.Evidence.capture(attachments, expectedSourceIds: expectedSourceIds)
    }
  }

  public func bindExhaustiveScan(_ scan: @escaping @Sendable () async throws -> Bool) {
    guard !stopped else { return }
    exhaustive = scan
  }
  public func mayBootstrap() async throws -> Bool {
    guard !stopped else { throw CancellationError() }
    let value = try await exhaustive()
    guard !stopped else { throw CancellationError() }
    return value
  }
  public func stop() async {
    stopped = true; exhaustive = { false }
    await classCuts.stop()
    await publisher.stop()
    await inventory.stop()
  }

  private actor Bootstrap {
    weak var runtime: BackendArrivalCatalogRuntime?
    func attach(_ runtime: BackendArrivalCatalogRuntime) { self.runtime = runtime }
    func complete() async throws -> Bool { try await runtime?.mayBootstrap() ?? false }
  }

  public static func attach(_ context: BackendArrivalComposition.AttachmentContext,
    identity: BackendCloudAccountIdentity) async throws -> BackendArrivalCatalogRuntime {
    guard context.capabilities.enabled, context.capabilities.storageEntitled else { throw ArrivalFailure.featureDisabled }
    guard context.capabilities.protocolName == CloudArrivalWire.protocolName,
      Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(context.capabilities.formats)) else {
      throw ArrivalFailure.unsupportedFormat
    }
    try await context.check()
    let classCuts = ClassCuts()
    let check: @Sendable () async throws -> Void = {
      try await context.check()
      try await classCuts.check()
    }
    let receiver = await context.engine.receiver, sender = await context.engine.sender
    let journal = await context.engine.journal, unlock = await context.engine.unlock
    let publication = BackendArrivalPublicationJournal(directory: context.directory,
      subject: context.subject, lifetime: context.lifetime)
    let bootstrap = Bootstrap()
    let sign: CloudSyncSigner = { bytes in
      try await check()
      let signature = try await identity.signDevicePayload(bytes, deviceId: context.device.deviceId)
      try await check()
      return CloudSecretsCrypto.encode(signature)
    }
    let routes = await context.engine.routes
    let inventory = ArrivalE1CatalogueInventory(ports: .init(check: { try await check() },
      kinds: { try await routes.sourceKinds() }, projects: { try await routes.projects() },
      snapshot: { try await routes.snapshot(projectId: $1, kind: $0) }, disposition: { try await routes.disposition($0) }),
      requireEvidence: true)
    let bootstrapPacker = await ArrivalE1CatalogueIO.batcher(context, identity: identity)
    var ports = BackendArrivalCatalogPublisher.Ports(current: { try await check(); return true }, read: {
        try await check()
        do {
          let answer = try await context.transport.readIndex(scope: "account")
          let index = try await receiver.readAccountCatalog(answer)
          try await check()
          return index
        } catch let failure as ArrivalFailure {
          if case .remote(status: 404, detail: _) = failure { return nil }
          throw failure
        }
      }, exhaustive: { try await bootstrap.complete() }, seal: { entries, inventory, generation, parent in
        try await check()
        let selection = try Self.select(entries, inventory: inventory, known: try await classCuts.current(), parent: parent)
        let storageClass: CloudStorageClass = .brain
        let epoch = try await unlock.epoch(for: storageClass)
        let root = try await unlock.rootKey(storageClass: storageClass, keyEpoch: epoch)
        let directory = context.directory.appendingPathComponent("send", isDirectory: true)
        let parts = await context.engine.receiveParts
        let objects = BackendArrivalCatalogObjects(subject: context.subject, ports: .init(check: { try await check() },
          local: { id in
            try await BackendArrivalCatalogObjects.localDescriptor(journal: journal, directory: directory, subject: context.subject,
              deviceId: context.device.deviceId, publicKey: context.device.signPublicJwk, bundleId: id)
          }, remote: { try await context.transport.descriptor(bundleId: $0) },
          localPart: { try await BackendArrivalCatalogObjects.localPart(journal: journal, directory: directory, descriptor: $0, part: $1) },
          remotePart: { try await parts.download(descriptor: $0, partNumber: $1) },
          root: { try await unlock.rootKey(storageClass: $0, keyEpoch: $1) }))
        let members = try Self.unionMembers(try await objects.members(selection.ordinaryEntries), selection.retainedMembers)
        let header = ArrivalIndexHeader(projectId: nil, generation: generation, parentGenerations: [parent], scanComplete: true,
          kindRoots: CloudValue(.object(inventory.kinds.map { .init($0.kind, .string($0.root)) })),
          counts: CloudValue(.object(inventory.kinds.map { .init($0.kind, .string(String($0.items.value))) })), bytes: inventory.bytes)
        let reader = Lines(), descriptors = Descriptors()
        let streamId = try await classCuts.begin(reader)
        let template = ArrivalBundleContext(subject: context.subject, projectId: nil, kind: "catalog", storageClass: storageClass,
          keyEpoch: epoch, createdBy: context.device.deviceId, createdAt: CloudSyncBytes.now(), format: CloudArrivalWire.indexFormat)
        do {
          try await reader.start(header: header, selection: selection)
          try await CloudArrivalBundle.sealIndexObjects(context: template, rootKey: root, signer: sign,
            read: { try await reader.read(offset: $0, maximum: $1) }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
            emitPart: { bundleId, part, bytes in
              try await check()
              try await journal.stage(bundleId: bundleId, part: part, ciphertext: bytes)
            }, emitDescriptor: { descriptor in
              try await check()
              _ = try await sender.send(descriptor: descriptor, priority: .firstUse)
              await descriptors.append(descriptor)
            })
          await classCuts.end(streamId)
        } catch {
          await classCuts.end(streamId)
          throw error
        }
        let values = await descriptors.values
        guard !values.isEmpty else { throw ArrivalFailure.invalidLayout }
        let hash: String
        if values.count == 1 { hash = try CloudArrivalWire.descriptorHash(values[0]) }
        else {
          let leaves = try values.map { CloudValue(.object([.init("bundleId", .string($0.bundleId)),
            .init("descriptorHash", .string(try CloudArrivalWire.descriptorHash($0)))])) }
          hash = CloudSecretsCrypto.hash(try CloudArrivalWire.encode(leaves))
        }
        return .init(descriptorHash: hash, indexBundleIds: values.map(\.bundleId), members: members)
      }, sign: sign, publish: { try await context.transport.publishIndex($0) })
    ports = ports.withClassCutReader {
      try await check()
      try await classCuts.clear()
      do {
        let answer = try await context.transport.readIndex(scope: "account")
        let cut = try await receiver.readCatalogClassCut(answer)
        try await check()
        try await classCuts.accept(cut)
        return cut
      } catch let failure as ArrivalFailure {
        if case .remote(status: 404, detail: let detail) = failure, detail.code == "not_found" {
          try await classCuts.clear()
          return nil
        }
        throw failure
      }
    }
    ports.e1Recover = { pending in
      try await ArrivalE1PublicationRecovery.resolve(pending, subject: context.subject, deviceId: context.device.deviceId,
        ports: .init(check: { try await check() }, read: { generation in
          try await check()
          do { return try await context.transport.readIndex(scope: "account", generation: generation) }
          catch let failure as ArrivalFailure {
            if case .remote(status: 404, detail: let detail) = failure, detail.code == "not_found" { return nil }
            throw failure
          }
        }, changes: { try await context.transport.changes(after: $0) }))
    }
    ports.e1Bootstrap = { observed in
      try await inventory.bootstrap(observed, deviceId: context.device.deviceId,
        pack: { try await bootstrapPacker.pack($0, known: []) })
    }
    ports.e1Inventory = { entries, kinds, known in
      try await inventory.publicationInventory(entries, expectedKinds: kinds, preserving: known)
    }
    let publisher = try BackendArrivalCatalogPublisher(subject: context.subject, deviceId: context.device.deviceId,
      expectedKinds: contentKinds, ports: ports, journal: publication.port())
    let runtime = BackendArrivalCatalogRuntime(publisher: publisher, inventory: inventory, classCuts: classCuts)
    await runtime.bindExhaustiveScan { try await inventory.scan() }
    await bootstrap.attach(runtime)
    try await context.engine.bindPublisher({ try await publisher.publish($0, intent: $1) }, sourceChanged: { _ in })
    try await context.engine.attach(.init(id: "catalog-publication", stop: { await runtime.stop() }))
    return runtime
  }

  private actor Descriptors {
    var values: [ArrivalDescriptor] = []
    func append(_ descriptor: ArrivalDescriptor) { values.append(descriptor) }
  }

  struct Selection: Sendable {
    let ordinaryEntries: [ArrivalEntry]
    let protectedReferenceEntries: [ArrivalEntry]
    let retainedMembers: [ArrivalIndexMember]
  }

  /// Only the receiver can authenticate protected references. Original paths/payloads cannot be
  /// redacted into substitute entries: that would lose the sealed original metadata relationship.
  static func select(_ entries: [ArrivalEntry], inventory: ArrivalInventory,
    known: ArrivalCatalogClassCut?, parent: ArrivalCounter? = nil) throws -> Selection {
    try inventory.validate()
    _ = try ArrivalWholeSetProof.records(entries)
    let ordinary = entries.filter { $0.storageClass == .brain }
    let protected = entries.filter { $0.storageClass == .secrets }
    guard let known else {
      guard protected.isEmpty else { throw ArrivalFailure.unavailable }
      return .init(ordinaryEntries: ordinary, protectedReferenceEntries: [], retainedMembers: [])
    }
    guard known.publication.inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
    if let parent, known.publication.generation != parent { throw ArrivalFailure.checksumMismatch }
    for reference in protected {
      guard known.protectedReferenceEntries.contains(reference) else { throw ArrivalFailure.unavailable }
    }
    for reference in known.protectedReferenceEntries {
      guard protected.contains(reference) else { throw ArrivalReceiveFailure.incompleteScan }
    }
    for partition in known.protectedPartitions {
      guard inventory.leaves?.contains(partition) == true else { throw ArrivalReceiveFailure.incompleteScan }
      // The signed leaf format has no within-leaf class summaries. Do not pretend its ordinary
      // half is independently verified when the same kind/project contains both classes.
      guard !ordinary.contains(where: { $0.kind == partition.kind && $0.projectId == partition.projectId }) else {
        throw ArrivalFailure.unavailable
      }
    }
    if !protected.isEmpty, known.publication.members == nil { throw ArrivalReceiveFailure.invalidIndex }
    // An ordinary-only head has no unopened dependencies to preserve. Keeping all its old
    // members would pin replaced ordinary material in the current head indefinitely.
    let retained = known.protectedPartitions.isEmpty && protected.isEmpty ? [] : (known.publication.members ?? [])
    return .init(ordinaryEntries: ordinary, protectedReferenceEntries: protected, retainedMembers: retained)
  }
  static func unionMembers(_ fresh: [ArrivalIndexMember], _ retained: [ArrivalIndexMember]) throws -> [ArrivalIndexMember] {
    var hashes: [String: String] = [:]
    for member in fresh + retained {
      try CloudArrivalWire.uuid(member.bundleId); try CloudArrivalWire.hash(member.descriptorHash)
      if let hash = hashes[member.bundleId], hash != member.descriptorHash { throw ArrivalFailure.checksumMismatch }
      hashes[member.bundleId] = member.descriptorHash
    }
    return hashes.keys.sorted().compactMap { id in hashes[id].map { .init(bundleId: id, descriptorHash: $0) } }
  }
  private actor ClassCuts {
    private var cut: ArrivalCatalogClassCut?
    private var streams: [UUID: Lines] = [:]
    private var stopped = false
    private var draining = false
    private var drainers: [CheckedContinuation<Void, Never>] = []
    func check() throws { guard !stopped else { throw CancellationError() } }
    func accept(_ cut: ArrivalCatalogClassCut) throws { try check(); self.cut = cut }
    func current() throws -> ArrivalCatalogClassCut? { try check(); return cut }
    func clear() throws { try check(); cut = nil }
    func begin(_ stream: Lines) throws -> UUID {
      try check()
      let id = UUID(); streams[id] = stream
      return id
    }
    func end(_ id: UUID) async {
      guard let stream = streams[id] else { return }
      // Keep it discoverable until the owned producer has actually exited. A concurrent stop
      // must join that drain even if the sealing callback has already begun its cleanup.
      await stream.stop()
      streams.removeValue(forKey: id)
    }
    func stop() async {
      stopped = true; cut = nil
      if draining {
        await withCheckedContinuation { drainers.append($0) }
        return
      }
      draining = true
      let active = Array(streams.values); streams.removeAll()
      for stream in active { await stream.stop() }
      draining = false
      let waiting = drainers; drainers.removeAll()
      for waiter in waiting { waiter.resume() }
    }
  }

  /// The codec pushes bounded lines while the bundle owner pulls bounded ranges. Each emit waits
  /// until its bytes have been consumed, so no whole-catalogue plaintext spool or detached task
  /// survives failure, cancellation or a changed account.
  actor Lines {
    private var producer: Task<Void, Never>?
    private var buffer = Data()
    private var offset: Int64 = 0
    private var terminal: Result<Void, any Error>?
    private var reader: CheckedContinuation<Void, any Error>?
    private var writer: CheckedContinuation<Void, any Error>?
    private var reading = false
    private var stopped = false

    func start(header: ArrivalIndexHeader, selection: Selection) throws {
      guard producer == nil, !stopped else { throw ArrivalFailure.invalidLayout }
      producer = Task {
        do {
          try await self.emit(CloudArrivalWire.encode(header, maximumBytes: CloudArrivalWire.maximumManifestBytes) + Data([10]))
          try await ArrivalCatalogClassCodec.encode(ordinaryEntries: selection.ordinaryEntries,
            protectedReferenceEntries: selection.protectedReferenceEntries, emit: { try await self.emit($0) })
          self.finish(.success(()))
        } catch { self.finish(.failure(error)) }
      }
    }
    private func emit(_ data: Data) async throws {
      try Task.checkCancellation()
      guard !stopped, terminal == nil, buffer.isEmpty, writer == nil,
        !data.isEmpty, data.count <= CloudArrivalWire.maximumManifestBytes + 1 else { throw ArrivalFailure.invalidLayout }
      buffer = data
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        writer = continuation
        let waiting = reader; reader = nil; waiting?.resume()
      }
      try Task.checkCancellation()
    }
    private func finish(_ result: Result<Void, any Error>) {
      guard terminal == nil else { return }
      terminal = result
      let waiting = reader; reader = nil; waiting?.resume()
    }
    func read(offset: Int64, maximum: Int) async throws -> Data {
      guard !stopped, !reading, offset == self.offset, maximum > 0,
        maximum <= CloudArrivalBundle.readBufferBytes else { throw ArrivalFailure.invalidLayout }
      reading = true
      defer { reading = false }
      var result = Data()
      while result.count < maximum {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        if buffer.isEmpty {
          if let terminal { try terminal.get(); break }
          try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            reader = continuation
          }
          continue
        }
        let count = min(maximum - result.count, buffer.count)
        result.append(buffer.prefix(count)); buffer.removeFirst(count)
        if buffer.isEmpty {
          let waiting = writer; writer = nil; waiting?.resume()
        }
      }
      guard self.offset <= Int64.max - Int64(result.count) else { throw ArrivalFailure.invalidLayout }
      self.offset += Int64(result.count)
      return result
    }
    func stop() async {
      stopped = true
      let task = producer
      task?.cancel()
      terminal = .failure(CancellationError())
      buffer.removeAll()
      let read = reader, write = writer
      reader = nil; writer = nil
      read?.resume(throwing: CancellationError()); write?.resume(throwing: CancellationError())
      await task?.value
      producer = nil
    }
  }
}
