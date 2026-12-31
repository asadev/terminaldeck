import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// AI configuration is another logical source of the RELEASED sealed graph. I09 still owns
/// rules and assets. This owner uses the written field/path codec, without an Arrival engine.
public actor BackendCloudAISettingsStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore, CloudSecretsChangeMarking {
  public nonisolated let sourceId = "ai-settings"
  public nonisolated let inventoryRow = "I09"
  public nonisolated let domain = CloudSecretsDomain.app
  typealias Codec = BackendCloudAISettingsDocument
  typealias Settings = BackendArrivalAISettings
  typealias Fields = BackendArrivalAISettingsFields

  public struct Context: Sendable {
    public let places: [BackendCloudBootFilesPlace]
    public let home: URL
    public let dataRoot: URL
    public let appID: String
    public let device: String
    public let commands: [String: String]
    let homes: BackendCloudAISettingsHomes
    let tool: @Sendable (ToolRef) throws -> String
    public init(places: [BackendCloudBootFilesPlace], home: URL, dataRoot: URL, appID: String, device: String,
      commands: [String: String], tool: @escaping @Sendable (ToolRef) throws -> String = { _ in throw ArrivalPathFailure.missingTool }) {
      self.places = places; self.home = home; self.dataRoot = dataRoot; self.appID = appID
      self.device = device; self.commands = commands; self.tool = tool
      homes = BackendCloudAISettingsHomes(own: home.path)
    }
    func paths(referencesOnly: Bool = false) throws -> BackendArrivalPaths {
      var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: home.path),
        BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: dataRoot.path)]
      for place in places {
        let identity = try PortablePath(anchor: .project,
          projectId: place.kind == .project ? place.projectID ?? place.identity : "ai-" + place.kind.rawValue,
          rootId: place.kind == .project ? place.rootID ?? "primary" : BackendCloudBrainFilesNames.token(place.identity))
        if anchors.contains(where: { $0.identity == identity }) { continue }
        anchors.append(try .init(identity: identity, localPath: place.root.path))
      }
      // A setting may refer to an installed command or a moved project through a link.
      // These paths become strings inside the settings, never write destinations.
      // File placement still uses the strict disk owner below, including every parent.
      return try .init(anchors: anchors, inspect: { path in
        let node = try BackendArrivalPaths.diskNode(path)
        return referencesOnly && node == .symbolicLink ? .ordinary : node
      }, tool: tool)
    }
  }
  private struct Held: Codable, Equatable {
    var documents: [String: Codec.Document] = [:]
    var received: Set<String> = []
    var suppressed: Set<String> = []
    /// When this Mac first looked at each file (its first capture, or a first arrival onto a file it never looked at).
    /// Missing for a file held before this was recorded: that Mac is an existing Mac, never a newcomer.
    var firstLook: [String: Int64]? = nil
    /// Files this Mac was still holding, level with the Cloud, an hour after it first looked: it is no newcomer for
    /// them any more, so a late first record of another Mac wins only where it is newer.
    var settled: Set<String>? = nil
    /// When a Mac that has the account's history first sent settings under the present key. The packs of a key that was
    /// replaced cannot be opened: what they held is here only once another Mac has sent it again.
    var heard: Heard? = nil
    /// Complete historical documents, sealed with this state and keyed by content
    /// digest. Provider-owned cache/trash files never become destinations.
    var providerHistory: [String: Data]? = nil
    struct Heard: Codable, Equatable { let epoch: Int, at: Int64 }
  }
  /// How long after its first look a Mac may still be a newcomer for a file.
  private static let newcomerTime: Int64 = 60 * 60 * 1000
  private let stateRoot: URL
  private let context: @Sendable () async throws -> Context
  private let resolveHome: @Sendable (CloudBootFilesPlaceKind, String) async throws -> Void
  private let resolveProject: @Sendable (String, String) async throws -> Void
  private let requireWriter: @Sendable () throws -> Void
  private let now: @Sendable () -> Int64
  private let serviceClock: @Sendable () async -> Int64?
  /// Has everything the Cloud holds for this Mac arrived, these settings too (`level(catchingUp:sync:)`)?
  private let level: @Sendable () async -> Bool
  /// Were packs passed over because their key was replaced (`Held.heard`)?
  private let passedOver: @Sendable () async -> Bool
  private let availability: @Sendable (Bool) async -> Void
  private var keys: CloudSecretsStoreKeys?
  private var token = UUID()
  private var held = Held()
  private var savedHeld: Held?
  /// How often what is held here changed in this run (part of `changeMark`).
  private var saves = 0
  private var failed = false
  /// Files whose repair was refused, said once in the log and tried again at every look.
  private var repairRefused = Set<String>()
  public init(stateRoot: URL, context: @escaping @Sendable () async throws -> Context,
    resolveHome: @escaping @Sendable (CloudBootFilesPlaceKind, String) async throws -> Void = { _, _ in },
    resolveProject: @escaping @Sendable (String, String) async throws -> Void = { _, _ in },
    requireWriter: @escaping @Sendable () throws -> Void = {},
    serviceClock: @escaping @Sendable () async -> Int64? = { nil },
    level: @escaping @Sendable () async -> Bool = { false },
    passedOver: @escaping @Sendable () async -> Bool = { false },
    availability: @escaping @Sendable (Bool) async -> Void = { _ in },
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
    self.stateRoot = stateRoot; self.context = context; self.resolveHome = resolveHome
    self.requireWriter = requireWriter; self.now = now; self.resolveProject = resolveProject; self.serviceClock = serviceClock; self.level = level; self.passedOver = passedOver; self.availability = availability
  }
  /// Level with the Cloud for these settings. They travel with the saved passwords, which have their own position in the
  /// feed, so the ordinary work being level (`catchingUp` false) says nothing about them. Not known counts as not level:
  /// a new Mac then goes on giving way to his settings, however long they take. Only that waits for it: what he changes
  /// here is saved with its own time and sent at once, level or not.
  public static func level(catchingUp: Bool?, sync: CloudSyncStore) -> Bool {
    catchingUp == false && (try? sync.savedPasswordsArrived(source: "ai-settings", domain: CloudSecretsDomain.app.rawValue)) == true
  }
  public func use(keys: CloudSecretsStoreKeys?) async {
    if let old = self.keys, let keys, old.epoch == keys.epoch,
      old.shared(Data("ai-settings".utf8)) == keys.shared(Data("ai-settings".utf8)),
      old.local.withUnsafeBytes({ CloudSecretsCrypto.hash(Data($0)) }) == keys.local.withUnsafeBytes({ CloudSecretsCrypto.hash(Data($0)) }) { return }
    self.keys = keys; token = UUID(); held = Held(); savedHeld = nil
    // Until what this Mac knew is read, nothing is looked at or merged: it would count as knowing nothing.
    failed = keys != nil
    let mine = token
    await availability(false)
    guard let keys else { return }
    do {
      if let bytes = try BackendAccountFiles.boundedRead(stateFile(keys), maximum: Int.max) {
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: keys.local)
        guard token == mine else { return }
        held = try BackendCloudAISettingsSealed.$whole.withValue(true) { try JSONDecoder().decode(Held.self, from: plain) }
        savedHeld = held
        if held.heard == nil, !held.received.isEmpty { held.heard = .init(epoch: keys.epoch, at: 0) }
      } else {
        let before = try await earlier(keys)
        guard token == mine else { return }
        if let before { held = before }
      }
      failed = false
    } catch {
      CloudSyncDiagnostics.shared.info("AI settings: what this Mac knows of them could not be read (\(type(of: error))); they wait")
      // The next look tries again.
      if token == mine { self.keys = nil }
    }
  }
  /// The saved-passwords key was replaced: what this Mac knew under the one before goes on, so every setting keeps its real
  /// time and "Not on this Mac" stays. Begun anew, all settings of this Mac would count as changed at this moment and as a
  /// newcomer's: a Mac signed in meanwhile would keep its defaults over his settings.
  private func earlier(_ keys: CloudSecretsStoreKeys) async throws -> Held? {
    guard keys.epoch > 1, let find = keys.earlier else { return nil }
    for epoch in (1..<keys.epoch).reversed() {
      guard let old = try await find(epoch), let bytes = try BackendAccountFiles.boundedRead(stateFile(old), maximum: Int.max) else { continue }
      do {
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: old.local)
        var held = try BackendCloudAISettingsSealed.$whole.withValue(true) { try JSONDecoder().decode(Held.self, from: plain) }
        held.heard = nil
        return held
      } catch {
        CloudSyncDiagnostics.shared.info("AI settings: what this Mac knew before the key was replaced could not be read (\(type(of: error))); it looks at its files anew")
        return nil
      }
    }
    return nil
  }
  private func stateFile(_ keys: CloudSecretsStoreKeys) -> URL {
    stateRoot.appendingPathComponent(keys.shared(Data("ai-settings-state".utf8)) + ".bin")
  }
  private func ready(_ expected: UUID? = nil) throws -> CloudSecretsStoreKeys {
    guard let keys, !failed, expected == nil || expected == token else { throw CloudFailure.secretsLocked }
    try requireWriter()
    return keys
  }
  private func save() throws {
    let keys = try ready()
    if savedHeld == held { return }
    guard let sealed = try AES.GCM.seal(JSONEncoder().encode(held), using: keys.local).combined else { throw CloudFailure.secretsLocked }
    try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try requireWriter()
      try BackendAccountFiles.writeAtomic(sealed, to: stateFile(keys))
    }
    savedHeld = held; saves += 1
  }
  private func record(_ document: Codec.Document, device: String) throws -> CloudSecretRecord {
    var document = document
    if let looked = held.firstLook?[document.id], !held.received.contains(document.id), held.settled?.contains(document.id) != true {
      document = try Codec.saying(newcomer: looked, device: device, in: document)
    }
    return try BackendCloudSecretsRecords.record(sourceId, document.id, domain, document)
  }
  private func document(_ record: CloudSecretRecord) throws -> Codec.Document { try opened(record).document }
  /// The document of a record, and since when each sender in it is new to this file (`Codec.saying`).
  private func opened(_ record: CloudSecretRecord) throws -> (document: Codec.Document, newcomers: [String: Int64]) {
    try BackendCloudAISettingsSealed.$whole.withValue(true) {
      let document = try BackendCloudSecretsRecords.decode(Codec.Document.self, record, source: sourceId, domain: domain)
      guard record.recordId == document.id else { throw CloudFailure.invalidRequest }
      try Codec.validate(document)
      return try Codec.withoutNewcomers(document)
    }
  }
  public func validate(_ record: CloudSecretRecord) async throws { _ = try document(record) }
  /// 31 Dec (I1): every settings file was read, parsed and checked every 10 minutes although nothing had changed. The mark is
  /// what a whole look rests on: the places and commands, how each settings file is on disk (any write, replacement or
  /// change of rights moves it), the key, and what is held here. nil, so everything is read: a repair that was refused is
  /// tried at every look, and a file whose hour as a newcomer is over is counted as settled by the next look.
  public func changeMark() async throws -> String? {
    guard (try? ready()) != nil, repairRefused.isEmpty else { return nil }
    let mine = token, context = try await context()
    var waits = false
    if await level() { waits = await passedOver() ? held.heard.map { now() - $0.at <= Self.newcomerTime } ?? true : false } else { waits = true }
    _ = try ready(mine)
    var hash = SHA256()
    func add(_ parts: [String]) { hash.update(data: Data((parts.joined(separator: "\u{0}") + "\n").utf8)) }
    add([mine.uuidString, String(saves), context.home.path, context.dataRoot.path, context.appID, context.device])
    for command in context.commands.sorted(by: { $0.key < $1.key }) { add([command.key, command.value]) }
    for place in context.places where place.kind != .project || place.chosen {
      add([place.sourceId, place.root.path, place.projectID ?? "", place.rootID ?? ""])
      guard CloudProjectFoldersRules.realFolder(place.root) else {
        if held.documents.values.contains(where: { $0.kind == place.kind && $0.identity == place.identity }) { return nil }
        continue
      }
      for relative in try Codec.files(place).keys.sorted() {
        let id = Codec.id(place, relative: relative)
        var info = stat()
        guard lstat(place.root.appendingPathComponent(relative).path, &info) == 0 else {
          guard errno == ENOENT || errno == ENOTDIR else { return nil }
          continue
        }
        if !waits, held.settled?.contains(id) != true, now() - (held.firstLook?[id] ?? 0) > Self.newcomerTime { return nil }
        add([relative, "\(info.st_dev) \(info.st_ino) \(info.st_size) \(info.st_mode) \(info.st_nlink)",
          "\(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec) \(info.st_ctimespec.tv_sec) \(info.st_ctimespec.tv_nsec)"])
      }
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
  public func capture() async throws -> [CloudSecretRecord] { try await capture(only: nil) }
  public func capture(recordIds: Set<String>) async throws -> [CloudSecretRecord] { try await capture(only: recordIds) }
  private func capture(only recordIds: Set<String>?) async throws -> [CloudSecretRecord] {
    do {
      _ = try ready()
      let mine = token, context = try await context()
      _ = try ready(mine)
      guard UUID(uuidString: context.device) != nil else { throw CloudFailure.unavailable }
      if let stamp = await serviceClock() {
        _ = try ready(mine)
        _ = try BackendCloudVersionKeeper(root: stateRoot.appendingPathComponent("versions")).sweepVersions(kind: "aiSettings", keptUntilBefore: stamp)
      }
      let level = await level()
      var unread = false
      if level { unread = await passedOver() }
      _ = try ready(mine)
      var captured: [CloudSecretRecord] = []
      for place in context.places where place.kind != .project || place.chosen {
        if let recordIds, !recordIds.contains(where: { $0.hasPrefix(Codec.id(place, relative: "")) }) { continue }
        if !CloudProjectFoldersRules.realFolder(place.root) {
          if held.documents.values.contains(where: { $0.kind == place.kind && $0.identity == place.identity }) { throw CloudFailure.unavailable }
          continue
        }
        let relatives: [String]
        if let recordIds {
          let prefix = Codec.id(place, relative: "")
          relatives = recordIds.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
            .filter { Codec.format(place.kind, relative: $0) != nil }.sorted()
        } else { relatives = try Codec.files(place).keys.sorted() }
        for relative in relatives {
          switch BackendCloudBootFilesDisk.read(root: place.root, relative: relative) {
          case .absent:
            let id = Codec.id(place, relative: relative)
            if held.documents[id] != nil { held.suppressed.insert(id) }
            continue
          case .blocked: throw CloudFailure.unavailable
          case .file(let found):
            let id = Codec.id(place, relative: relative)
            let previous = held.documents[id], at = now()
            var bytes = found
            if let format = Codec.format(place.kind, relative: relative) {
              do {
                if let repaired = try context.homes.repaired(found, held: previous?.record, format: format, device: context.device) {
                  try BackendArrivalW3Keys.withCurrentOwnerMutation {
                    try requireWriter()
                    try write(repaired, over: found, place: place, relative: relative, id: id, context: context)
                  }
                  bytes = repaired
                  CloudSyncDiagnostics.shared.info("AI settings: another computer's home folder in \(place.kind.rawValue)/\(relative) is now this Mac's own")
                }
                repairRefused.remove(id)
              } catch {
                // The file changed in this moment or cannot be written: what is held stays, the next look repairs it.
                if repairRefused.insert(id).inserted { CloudSyncDiagnostics.shared.info("AI settings: \(place.kind.rawValue)/\(relative) names another computer's home folder and could not be repaired now (\(type(of: error)))") }
                if let previous { captured.append(try record(previous, device: context.device)); continue }
              }
            }
            var document = try Codec.capture(place: place, relative: relative, bytes: bytes, context: context,
              previous: previous?.record, device: context.device, at: at, remade: held.suppressed.contains(id))
            if let previous, previous.record.normalizedSha256 == document.record.normalizedSha256 { document = previous }
            if previous == nil { held.firstLook = (held.firstLook ?? [:]).merging([id: at]) { old, _ in old } }
            // After a key change it is also an hour since another Mac sent the account's settings again.
            let heard = !unread || held.heard.map { at - $0.at > Self.newcomerTime } == true
            if level, heard, held.settled?.contains(id) != true, at - (held.firstLook?[id] ?? 0) > Self.newcomerTime {
              held.settled = (held.settled ?? []).union([id])
            }
            held.documents[id] = document
            held.suppressed.remove(id)
            captured.append(try record(document, device: context.device))
          }
        }
      }
      try save()
      await availability(true)
      _ = try ready(mine)
      return captured
    } catch {
      await availability(false)
      throw error
    }
  }
  private func local(_ document: Codec.Document, context: Context) throws -> (place: BackendCloudBootFilesPlace, bytes: Data?, clean: Data?, document: Codec.Document?) {
    guard let place = context.places.first(where: { $0.kind == document.kind && $0.identity == document.identity }),
      document.kind != .project || place.chosen,
      try context.paths().export(place.root.appendingPathComponent(document.relative).path) == document.record.files[0] else { throw CloudFailure.unavailable }
    switch BackendCloudBootFilesDisk.read(root: place.root, relative: document.relative) {
    case .absent: return (place, nil, nil, nil)
    case .blocked: throw CloudFailure.unavailable
    case .file(let bytes):
      // Another Mac's home folder in this file is no setting of this Mac; the merge writes the file without it.
      let clean = try context.homes.repaired(bytes, held: held.documents[document.id]?.record, format: document.record.format,
        device: context.device) ?? bytes
      let normalized = try Codec.capture(place: place, relative: document.relative, bytes: clean, context: context,
        previous: held.documents[document.id]?.record, device: context.device, at: now(), remade: held.suppressed.contains(document.id))
      return (place, bytes, clean, normalized)
    }
  }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await merge(record, restoring: false)
  }
  public func restore(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await merge(record, restoring: true)
  }
  private func merge(_ record: CloudSecretRecord, restoring: Bool) async throws -> CloudApplyStatus {
    let (incoming, newcomers) = try opened(record)
    _ = try ready()
    let mine = token
    if Codec.providerOwned(incoming.kind, relative: incoming.relative) {
      let bytes = try CloudSecretsCanonical.encode(incoming)
      let receipt = CloudSecretsCrypto.hash(bytes)
      held.providerHistory = held.providerHistory ?? [:]
      held.providerHistory?[receipt] = bytes
      try save()
      return .alreadyPresent
    }
    if incoming.kind != .project { try await resolveHome(incoming.kind, incoming.identity) }
    var paths = incoming.record.files
    for binding in incoming.record.fields.values.flatMap(\.bindings) {
      if case .path(let path) = binding.projection { paths.append(path) }
      if case .command(let command) = binding.projection {
        paths += command.arguments.compactMap { if case .path(let path) = $0 { return path }; return nil }
      }
    }
    for path in Set(paths).sorted(by: { $0.template < $1.template }) {
      if path.anchor == .project, let project = path.projectId, let root = path.rootId, UUID(uuidString: root) != nil {
        try await resolveProject(project, root)
      }
    }
    let context = try await context()
    _ = try ready(mine)
    let current = try local(incoming, context: context)
    if !restoring, current.bytes == nil, held.documents[incoming.id] != nil {
      // As in boot files, a known file missing here is a lasting local absence, not an empty first arrival.
      held.suppressed.insert(incoming.id)
      try save()
      return .alreadyPresent
    }
    if restoring { held.suppressed.remove(incoming.id) }
    var localRecord = current.document?.record
    // A record of an earlier version names the sending Mac's home folder; here it says "home", like today's records.
    var incomingRecord = try context.homes.travelling(incoming.record, device: context.device)
    // A file this Mac never looked at is looked at now; one held from before first looks were recorded is an existing Mac's.
    let firstHere = held.documents[incoming.id] == nil
    let lookedAt = firstHere ? now() : held.firstLook?[incoming.id] ?? 0
    // The first arrival of a file (Rule J of the one rule: a first saved copy loses to a version with history). A
    // first look's settings are what that Mac found, not a change: the Mac that looked LATER is the newcomer (a
    // rebuilt or freshly signed-in Mac) and its untouched settings give way, on both Macs. An existing Mac's own
    // settings keep their real stamps; only a newcomer's untouched defaults lose. A Mac that was level with the Cloud
    // and had this file for a while is no newcomer: a record that comes late (a Mac that was off, a kind just switched
    // on) replaces a setting here only when it is newer, also one this Mac never changed itself.
    // A Mac that is itself new says so (`Codec.saying`): what it found at its first look is no change of his, however late
    // that look was. It gives way to every Mac that has the account's settings or looked before it, and is no history.
    let news = newcomers.filter { $0.key != context.device }
    func untouchedThere(_ field: Fields.Field) -> Bool {
      !field.isRemoved && field.changedAt > 0 && news[field.by].map { field.changedAt <= $0 } == true
    }
    let knows = held.received.contains(incoming.id) || held.settled?.contains(incoming.id) == true
    if !news.isEmpty {
      let foreign = incomingRecord.fields.values.filter { $0.changedAt > 0 && $0.by != context.device }
      if !knows, let local = localRecord,
        foreign.contains(where: { (untouchedThere($0) ? news[$0.by] ?? 0 : $0.changedAt) <= lookedAt }) {
        localRecord = try Self.yielding(local) { !$0.isRemoved && $0.changedAt <= lookedAt }
      }
      incomingRecord = try Self.yielding(incomingRecord) { untouchedThere($0) && (knows || lookedAt < news[$0.by] ?? 0) }
    } else if !held.received.contains(incoming.id), let local = localRecord {
      let foreign = incomingRecord.fields.values.filter { $0.changedAt > 0 && $0.by != context.device }
      if let oldest = foreign.map(\.changedAt).min() {
        if oldest <= lookedAt, held.settled?.contains(incoming.id) != true {
          // The account had this file before this Mac first looked: this Mac's untouched settings give way. A removal
          // this Mac recorded, or a setting changed here since its first look, is his edit and keeps its stamp.
          localRecord = try Self.yielding(local) { !$0.isRemoved && $0.changedAt <= lookedAt }
        } else if oldest > lookedAt, Set(foreign.map(\.by)).count == 1,
          !incomingRecord.fields.values.contains(where: { $0.changedAt > 0 && $0.by == context.device }) {
          // Another Mac's first copy, looked at after this Mac's: its untouched settings (its first look's one stamp)
          // give way to this Mac's; a change it made after that look keeps its stamp.
          incomingRecord = try Self.yielding(incomingRecord) { !$0.isRemoved && $0.changedAt == oldest }
        }
      }
    }
    incomingRecord = try context.homes.agreeing(incomingRecord, with: localRecord)
    let merged: Settings.Record
    do { merged = try BackendCloudAISettingsSealed.$whole.withValue(true) { try Settings.merge(localRecord, incomingRecord) } }
    catch CloudFailure.versionChanged { return .keptBoth }
    let commands = context.commands
    let made = try await Settings.materialize(merged, paths: context.paths(referencesOnly: true),
      unlock: { _ in throw CloudFailure.invalidRequest },
      instanceHook: { id in guard let command = commands[id] else { throw CloudFailure.unavailable }; return command })
    _ = try ready(mine)
    let bytes = try context.homes.placed(made, over: current.clean, format: merged.format, removed: Fields.removed(merged.fields))
    let whole = try Self.retainLocalAuthentication(current.bytes, in: bytes, format: merged.format)
    // A settings file he can open keeps its form: only what arrived changes in it.
    let projected = merged.format == .json ? current.bytes.map { BackendCloudJSONText.keeping($0, now: whole) } ?? whole : whole
    let unchanged = projected == current.bytes
    await availability(true)
    _ = try ready(mine)
    try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try requireWriter()
      if !unchanged {
        if let old = current.bytes {
          try write(projected, over: old, place: current.place, relative: incoming.relative, id: incoming.id, context: context)
        } else {
          try BackendCloudBootFilesDisk.create(root: current.place.root, relative: incoming.relative, bytes: projected, mode: 0o600)
        }
      }
      guard case .file(let back) = BackendCloudBootFilesDisk.read(root: current.place.root, relative: incoming.relative), back == projected else { throw CloudFailure.checksumMismatch }
    }
    if firstHere { held.firstLook = (held.firstLook ?? [:]).merging([incoming.id: lookedAt]) { old, _ in old } }
    held.documents[incoming.id] = .init(kind: incoming.kind, identity: incoming.identity, relative: incoming.relative, record: merged)
    // History: something in it comes from a Mac that is not new to this file.
    if newcomers.isEmpty || incomingRecord.fields.values.contains(where: { $0.changedAt > 0 && $0.by != context.device && newcomers[$0.by] == nil }) {
      held.received.insert(incoming.id)
      if let keys, held.heard?.epoch != keys.epoch { held.heard = .init(epoch: keys.epoch, at: now()) }
    }
    // The file is here again and the held record now matches it, as after a look.
    held.suppressed.remove(incoming.id)
    try save()
    return unchanged ? .alreadyPresent : .applied
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    let incoming = try document(record)
    _ = try ready()
    if Codec.providerOwned(incoming.kind, relative: incoming.relative) {
      let bytes = try CloudSecretsCanonical.encode(incoming)
      return savedHeld?.providerHistory?[CloudSecretsCrypto.hash(bytes)] == bytes
    }
    let mine = token, context = try await context()
    _ = try ready(mine)
    let current = try local(incoming, context: context)
    guard current.bytes != nil else { return held.suppressed.contains(incoming.id) }
    if outcome == .keptBoth { return true }
    guard let expected = held.documents[incoming.id]?.record, let actual = current.document?.record else { return false }
    return expected.normalizedSha256 == actual.normalizedSha256
  }
  public func remove(_ record: CloudSecretRecord) async throws -> Bool {
    let document = try document(record)
    _ = try ready()
    if Codec.providerOwned(document.kind, relative: document.relative) { return true }
    let mine = token, context = try await context()
    _ = try ready(mine)
    let current = try local(document, context: context)
    guard let bytes = current.bytes else { return true }
    let wanted = try context.homes.travelling(document.record, device: context.device).normalizedSha256
    guard current.document?.record.normalizedSha256 == wanted else { return false }
    try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try requireWriter()
      try BackendCloudBootFilesDisk.removeCopy(root: current.place.root, relative: document.relative, expecting: CloudSecretsCrypto.hash(bytes))
    }
    return true
  }
  public func path(_ id: String) async -> URL? {
    guard let document = held.documents[id], let context = try? await context(),
      let place = context.places.first(where: { $0.kind == document.kind && $0.identity == document.identity }) else { return nil }
    return place.root.appendingPathComponent(document.relative)
  }
  /// Replaces a settings file; the version before is kept sealed.
  private func write(_ bytes: Data, over old: Data, place: BackendCloudBootFilesPlace, relative: String, id: String, context: Context) throws {
    try retain(old, id: id, context: context)
    try BackendCloudBootFilesDisk.replace(root: place.root, relative: relative, bytes: bytes,
      expecting: CloudSecretsCrypto.hash(old), mode: 0o600)
  }
  private func retain(_ bytes: Data, id: String, context: Context) throws {
    let keys = try ready()
    guard let encrypted = try AES.GCM.seal(bytes, using: keys.local).combined else { throw CloudFailure.secretsLocked }
    let keeper = BackendCloudVersionKeeper(root: stateRoot.appendingPathComponent("versions"))
    try keeper.keep(kind: "aiSettings", itemKey: keys.shared(Data(id.utf8)), name: "AI settings", place: nil,
      at: now(), device: context.device, content: encrypted, now: now())
  }
  /// The same record with the chosen settings stamped 0: an untouched first look that gives way to any real stamp.
  private static func yielding(_ record: Settings.Record, _ gives: (Fields.Field) -> Bool) throws -> Settings.Record {
    let fields = record.fields.mapValues { field -> Fields.Field in
      guard gives(field) else { return field }
      var field = field; field.changedAt = 0; return field
    }
    return try Settings.makeRecord(id: record.recordId, provider: record.provider, profileId: record.profileId, scope: record.scope,
      format: record.format, file: record.files[0], fields: fields, document: record.document,
      beforeSession: record.beforeSession, executable: record.executable, rawBytes: record.rawBytes, rawSha256: record.rawSha256,
      original: record.original)
  }
  private static func retainLocalAuthentication(_ local: Data?, in incoming: Data, format: Fields.Format) throws -> Data {
    guard let local else { return incoming }
    if format == .json {
      let original = try CloudWire.decode(CloudValue.self, from: local, maximumBytes: local.count).raw
      var output = try CloudWire.decode(CloudValue.self, from: incoming, maximumBytes: incoming.count).raw
      func keep(_ value: NativeRPCValue, pointer: String) throws {
        if let fields = value.fields {
          for field in fields {
            let next = pointer + "/" + Fields.escape(field.key)
            if Fields.isRotatingAuthentication(field.key) { output = try Fields.setting(output, pointer: next, value: field.value, create: true) }
            else { try keep(field.value, pointer: next) }
          }
        } else if let array = value.elements {
          for (index, child) in array.enumerated() { try keep(child, pointer: pointer + "/" + String(index)) }
        }
      }
      try keep(original, pointer: "")
      return try CloudWire.canonical(CloudValue(output))
    }
    let source = try Fields.parse(local, format: format)
    let target = try Fields.parse(incoming, format: format)
    var values = target.values
    for (pointer, value) in source.values {
      if try Fields.components(pointer).contains(where: Fields.isRotatingAuthentication) { values[pointer] = value }
      else {
        for leaf in try Fields.tokenLeaves(value) where leaf.keys.contains(where: Fields.isRotatingAuthentication) {
          if let current = values[pointer] { values[pointer] = try Fields.replacingToken(current, pointer: leaf.pointer, with: leaf.value) }
        }
      }
    }
    return try Fields.render(target, values: values)
  }
}
