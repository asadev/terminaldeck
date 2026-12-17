import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// Metadata in the retained version keeper's connection. Raw Code bytes stay in the account's
/// original-content owner. Even the keeper's content/Bin references contain encrypted handles,
/// never plaintext Git packs, working files or credentials from history.
final class BackendArrivalCodeCustody {
  struct Material: Codable, Equatable, Sendable {
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let members: [BackendArrivalCodeKeeper.MemberOriginal]
    let reference: String
  }

  struct Removal: Codable, Equatable, Sendable {
    let originalVersion: String
    let entry: ArrivalEntry
    let intent: CloudDeleteIntent
    var acceptedAt: Int64?
    var generation: ArrivalCounter?
    var applied: Bool
    var restored: Bool
  }

  struct Record: Codable, Equatable, Sendable {
    let identity: String
    var materials: [Material] = []
    var ancestry: [ArrivalEntry] = []
    var memberAncestry: [MemberVersion] = []
    var head: ArrivalEntry?
    var removals: [Removal] = []
    var deadlines: [String: Int64] = [:]
  }

  /// Causal metadata survives raw retirement without retaining a usable content handle.
  struct MemberVersion: Codable, Equatable, Sendable {
    let id: String
    let path: PortablePath?
    let parents: [String]
    let device: String
    let stamp: Int64
    let bytes: Int64
    let sha256: String
    init(_ member: BackendArrivalCodeKeeper.MemberOriginal) {
      id = member.versionId
      path = member.path
      parents = member.parents
      device = member.deviceId
      stamp = member.modifiedNanoseconds
      bytes = member.original.rawBytes
      sha256 = member.original.rawSha256
    }
  }

  struct Action: Codable, Equatable, Sendable {
    let pending: BackendArrivalW8Delete.PendingPublication
    let expected: [ArrivalEntry]
    let actor: CloudDeleteActor
    let caller: Caller
    var applied: Bool
    var receipt: ArrivalIndexPublished?
    var acknowledged: Bool
  }

  struct Restoration: Codable, Equatable, Sendable {
    let id: String
    let selected: [ArrivalEntry]
    let fresh: [ArrivalEntry]
    let authored: [Material]
    let group: String?
    let caller: Caller
    var applied: Bool
    var receipt: ArrivalIndexPublished?
  }

  /// A replay keeps the original RPC and the exact existing grant projection. This value is
  /// evidence to revalidate at the true issuer, never a grant/cancellation/approval by itself.
  struct Caller: Codable, Equatable, Sendable {
    let subject: String
    let revision: String
    let kind: String
    let owner: String
    let request: UUID
    let origin: URL?
    let capabilities: Set<String>
    let projects: Set<String>?
    let folders: [String]?
    let providers: Set<String>?
    init(_ scope: BackendArrivalB10Scope) {
      subject = scope.subject
      revision = scope.revision
      kind = scope.rpc.caller.rawValue
      owner = scope.rpc.ownerID
      request = scope.rpc.requestID
      origin = scope.rpc.origin
      capabilities = scope.rpc.capabilities
      projects = scope.projects
      folders = scope.folders
      providers = scope.providers
    }
    func scope() throws -> BackendArrivalB10Scope {
      guard let caller = NativeRPCContext.Caller(rawValue: kind), !revision.isEmpty else {
        throw BackendArrivalW8Delete.Failure.invalidAuthority
      }
      return .init(subject: subject, revision: revision,
        rpc: .init(caller: caller, ownerID: owner, requestID: request, origin: origin, capabilities: capabilities),
        projects: projects, folders: folders, providers: providers)
    }
  }

  struct Catalog: Codable, Equatable, Sendable {
    let entries: [ArrivalEntry]
    let publication: ArrivalIndexAnswer
  }

  struct Keys: Sendable {
    let currentEpoch: Int
    let roots: [Int: Data]
  }

  let keeper: BackendCloudVersionKeeper
  let database: BackendCloudBrainFilesDatabase
  let marks: CloudDeleteState
  let namespace: String

  init(keeper: BackendCloudVersionKeeper, subject: String) throws {
    try CloudArrivalWire.uuid(subject)
    self.keeper = keeper
    database = try keeper.database()
    namespace = CloudSyncBytes.hash(Data(("arrival-code\n" + subject).utf8))
    marks = try CloudDeleteState(files: database, arrivalScope: namespace)
    try database.exec("""
      CREATE TABLE IF NOT EXISTS arrival_code_custody(
        account TEXT NOT NULL, category TEXT NOT NULL, slot TEXT NOT NULL,
        epoch INTEGER NOT NULL, body BLOB NOT NULL,
        PRIMARY KEY(account,category,slot));
      """)
  }

  func epochs() throws -> Set<Int> {
    Set(try database.rows("SELECT DISTINCT epoch FROM arrival_code_custody WHERE account=?", [.text(namespace)])
      .map { Int($0.int(0)) })
  }

  private func slot(_ category: String, _ id: String) -> String {
    CloudSyncBytes.hash(Data((namespace + "\n" + category + "\n" + id).utf8))
  }

  func itemKey(_ entry: ArrivalEntry) -> String {
    namespace + ":" + slot("record", BackendArrivalW8Delete.identity(entry))
  }

  private func key(_ root: Data, epoch: Int) throws -> SymmetricKey {
    guard root.count == 32, epoch > 0 else { throw ArrivalUnlockFailure.missingRoot }
    return SymmetricKey(data: CloudSecretsCrypto.derive(root, salt: Data(namespace.utf8),
      info: "TD-ARRIVAL-CODE-CUSTODY-1\nsecrets\n\(epoch)"))
  }

  private func aad(_ category: String, _ slot: String, _ epoch: Int) -> Data {
    Data((namespace + "\n" + category + "\n" + slot + "\n" + String(epoch)).utf8)
  }

  private func seal<T: Encodable>(_ value: T, category: String, slot: String, keys: Keys) throws -> Data {
    guard let root = keys.roots[keys.currentEpoch] else { throw ArrivalUnlockFailure.missingRoot }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let bytes = try encoder.encode(value)
    let box = try AES.GCM.seal(bytes, using: key(root, epoch: keys.currentEpoch),
      authenticating: aad(category, slot, keys.currentEpoch))
    guard let combined = box.combined else { throw ArrivalFailure.unavailable }
    return combined
  }

  private func open<T: Decodable>(_ type: T.Type, body: Data, category: String, slot: String,
    epoch: Int, keys: Keys) throws -> T {
    guard let root = keys.roots[epoch] else { throw ArrivalUnlockFailure.missingRoot }
    let bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: body), using: key(root, epoch: epoch),
      authenticating: aad(category, slot, epoch))
    return try JSONDecoder().decode(type, from: bytes)
  }

  func read<T: Decodable>(_ type: T.Type, category: String, id: String, keys: Keys) throws -> T? {
    let slot = slot(category, id)
    guard let row = try database.first("SELECT epoch,body FROM arrival_code_custody WHERE account=? AND category=? AND slot=?",
      [.text(namespace), .text(category), .text(slot)]), let body = row.data(1) else { return nil }
    return try open(type, body: body, category: category, slot: slot, epoch: Int(row.int(0)), keys: keys)
  }

  func all<T: Decodable>(_ type: T.Type, category: String, keys: Keys) throws -> [T] {
    try database.rows("SELECT slot,epoch,body FROM arrival_code_custody WHERE account=? AND category=? ORDER BY slot",
      [.text(namespace), .text(category)]).map { row in
      guard let body = row.data(2) else { throw ArrivalFailure.invalidWire }
      return try open(type, body: body, category: category, slot: row.text(0), epoch: Int(row.int(1)), keys: keys)
    }
  }

  func write<T: Codable & Equatable>(_ value: T, category: String, id: String, keys: Keys) throws {
    let slot = slot(category, id), body = try seal(value, category: category, slot: slot, keys: keys)
    try database.run("""
      INSERT INTO arrival_code_custody(account,category,slot,epoch,body) VALUES (?,?,?,?,?)
      ON CONFLICT(account,category,slot) DO UPDATE SET epoch=excluded.epoch,body=excluded.body
      """, [.text(namespace), .text(category), .text(slot), .int(Int64(keys.currentEpoch)), .blob(body)])
    guard let back = try read(T.self, category: category, id: id, keys: keys), back == value else {
      throw ArrivalReceiveFailure.ownerVerification
    }
  }

  func record(_ entry: ArrivalEntry, keys: Keys) throws -> Record? {
    try read(Record.self, category: "record", id: BackendArrivalW8Delete.identity(entry), keys: keys)
  }

  func save(_ record: Record, keys: Keys) throws {
    try write(record, category: "record", id: record.identity, keys: keys)
  }

  func material(_ entry: ArrivalEntry, keys: Keys) throws -> Material {
    guard let record = try record(entry, keys: keys),
      let material = record.materials.first(where: { $0.entry == entry }) else {
      throw BackendArrivalCodeKeeper.Failure.missingOriginal
    }
    // A handle is useful only while its real owner still has independently verifiable bytes.
    guard keeper.content(kind: "code", sha256: material.reference) != nil else {
      throw ArrivalReceiveFailure.ownerVerification
    }
    return material
  }

  func retain(_ entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    members: [BackendArrivalCodeKeeper.MemberOriginal], keys: Keys) throws -> Material {
    var record = try record(entry, keys: keys) ?? Record(identity: BackendArrivalW8Delete.identity(entry))
    if let prior = record.materials.first(where: { $0.entry.versionId == entry.versionId }) {
      guard prior.entry == entry, prior.original == original, prior.members == members else {
        throw CloudFailure.versionChanged
      }
      _ = try material(entry, keys: keys)
      return prior
    }
    // Only sealed immutable references enter the ordinary keeper's content namespace.
    struct Reference: Encodable {
      let entry: ArrivalEntry
      let original: ArrivalPinnedRangeStage.Original
      let members: [BackendArrivalCodeKeeper.MemberOriginal]
    }
    let body = try seal(Reference(entry: entry, original: original, members: members),
      category: "reference", slot: slot("reference", entry.versionId), keys: keys)
    let hash = CloudSyncBytes.hash(body)
    try keeper.store(kind: "code", sha256: hash, content: body)
    let value = Material(entry: entry, original: original, members: members, reference: hash)
    record.materials.append(value)
    try save(record, keys: keys)
    return value
  }

  func keepVersion(_ material: Material, until: Int64) throws {
    let entry = material.entry
    try database.run("""
      INSERT INTO versions(item_key,kind,name,place,at,device,bytes,sha256,kept_until) VALUES (?,?,?,?,?,?,?,?,?)
      ON CONFLICT(item_key,sha256) DO UPDATE SET kept_until=MAX(versions.kept_until,excluded.kept_until)
      """, [.text(itemKey(entry)), .text("code"), .text("Code"), .null, .int(entry.modifiedAt),
      .text(entry.originDeviceId), .int(entry.rawBytes.value), .text(material.reference), .int(until)])
  }

  func pin(_ material: Material, action: String, until: Int64? = nil) throws {
    try database.run("""
      INSERT INTO arrival_retained(action,item_key,kind,sha256,kept_until) VALUES (?,?,?,?,?)
      ON CONFLICT(action,item_key,sha256) DO UPDATE SET kept_until=excluded.kept_until
      """, [.text(namespace + ":" + action), .text(itemKey(material.entry)), .text("code"),
      .text(material.reference), until.map(DeckMemorySQL.int) ?? .null])
  }

  func unpin(_ material: Material, action: String) throws {
    try database.run("DELETE FROM arrival_retained WHERE action=? AND item_key=? AND sha256=?",
      [.text(namespace + ":" + action), .text(itemKey(material.entry)), .text(material.reference)])
  }

  func replaceCurrent(_ material: Material, until: Int64) throws {
    try keepVersion(material, until: until)
    try pin(material, action: "version:" + material.entry.versionId, until: until)
    try unpin(material, action: "current:" + material.entry.versionId)
    try unpin(material, action: "original:" + material.entry.versionId)
  }

  func bin(_ material: Material, removal: Removal) throws {
    let entry = material.entry
    let until = try removal.acceptedAt.map(BackendArrivalW8Delete.retentionEnd) ?? Int64.max
    try pin(material, action: "bin:" + removal.intent.group, until: removal.acceptedAt == nil ? nil : until)
    if removal.acceptedAt != nil {
      try unpin(material, action: "current:" + entry.versionId)
      try unpin(material, action: "original:" + entry.versionId)
    }
    try database.run("""
      INSERT INTO bin(item_key,kind,name,place,path,removed_at,device,bytes,sha256,kept_until,shown)
      VALUES (?,?,?,?,?,?,?,?,?,?,1)
      ON CONFLICT(item_key) DO UPDATE SET removed_at=excluded.removed_at,device=excluded.device,
        bytes=excluded.bytes,sha256=excluded.sha256,kept_until=excluded.kept_until,shown=1
      """, [.text(itemKey(entry)), .text("code"), .text("Code"), .null, .text(itemKey(entry)),
      .int(removal.intent.at), .text(removal.intent.mac), .int(entry.rawBytes.value),
      .text(material.reference), .int(until)])
  }

  func removeBin(_ entry: ArrivalEntry) throws {
    try database.run("DELETE FROM bin WHERE item_key=? AND kind='code'", [.text(itemKey(entry))])
  }

  /// No invented parent/author/stamp is admitted here. Incomplete ancestry refuses selection.
  func preferred(_ incoming: ArrivalEntry, over current: ArrivalEntry, record: Record) throws -> Bool {
    try BackendArrivalB9KeeperTransactions.preferred(incoming, over: current,
      known: record.ancestry + record.materials.map(\.entry) + record.removals.map(\.entry))
  }

  func retireVersionMetadata(_ material: Material, before: Int64) throws {
    let key = itemKey(material.entry)
    for table in ["versions", "bin"] {
      try database.run("DELETE FROM \(table) WHERE item_key=? AND sha256=? AND kept_until<=?",
        [.text(key), .text(material.reference), .int(before)])
    }
  }
}
