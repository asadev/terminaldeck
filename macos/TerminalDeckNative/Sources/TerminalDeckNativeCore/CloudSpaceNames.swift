import Foundation

// Cloud gives space back (step 2, the Mac half; CLOUD-SPACE-PLAN.md, 25 Dec). Once a day a Mac that is level tells the
// service which packs may go: every record in such a pack is a part of a project file's older version, and a newer
// version of that file is whole in the Cloud. What cannot be proven here is left out. Nothing is deleted by this list:
// the service checks it again, waits for every computer and has its own switch.

/// One project file, its versions held here from the newest to the oldest, each as the ids of its records. Versions
/// whose order is not certain are never handed over (the owner leaves the whole file out).
public struct CloudSpaceFile: Sendable, Equatable {
  public let versions: [[String]]
  public init(versions: [[String]]) { self.versions = versions }
}
public protocol CloudSpaceSource: CloudDomainAdapter {
  /// The files that have an older version, a page at a time in a fixed order. `next` nil: that was the last page.
  func replacedProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudSpaceFile], next: String?)
}

/// The body of `POST /v1/space/may-go` (the service): one page of positions of a level computer, or
/// the one word of a computer whose project folders are switched off (`off`).
public struct CloudSpaceNames: Codable, Equatable, Sendable {
  /// The service's page (SPACE_PAGE): `from` is always k * 4096 + 1 and the pages go up in order.
  public static let page: UInt64 = 4096
  public let state: String
  public let list: String
  public let through: CloudSequence
  public let from: CloudSequence
  /// Positions as "7" or "7-90", rising, never overlapping, inside the page.
  public let packs: [String]

  /// The question whether the service takes lists: it reaches no position (`through` 0). One that reached as far as this Mac
  /// read would say "none of these may go" and start the 30 days of every pack on the first page again.
  static func question() -> CloudSpaceNames {
    .init(state: "level", list: UUID().uuidString.lowercased(), through: .zero, from: CloudSequence(1), packs: [])
  }
  /// Project folders are switched off on this Mac: it needs none of these packs, and nobody waits for its list. The
  /// service takes this with no other field.
  static func off() -> CloudSpaceNames {
    .init(state: "off", list: "", through: .zero, from: CloudSequence(1), packs: [])
  }
  public func encode(to encoder: any Encoder) throws {
    var body = encoder.container(keyedBy: CodingKeys.self)
    try body.encode(state, forKey: .state)
    guard state != "off" else { return }
    try body.encode(list, forKey: .list)
    try body.encode(through, forKey: .through)
    try body.encode(from, forKey: .from)
    try body.encode(packs, forKey: .packs)
  }
  /// Every page up to `through`, the empty ones too: the service needs to know how far this Mac has looked.
  static func pages(_ names: [UInt64], through: UInt64, list: String) -> [CloudSpaceNames] {
    let sorted = Array(Set(names.filter { $0 > 0 && $0 <= through })).sorted()
    var pages: [CloudSpaceNames] = [], index = 0, from: UInt64 = 1
    while from <= through {
      let upTo = through - from < page ? through : from + page - 1
      var ranges: [String] = []
      while index < sorted.count, sorted[index] <= upTo {
        let first = sorted[index]
        var last = first
        while index + 1 < sorted.count, sorted[index + 1] == last + 1, last + 1 <= upTo { index += 1; last = sorted[index] }
        ranges.append(first == last ? String(first) : String(first) + "-" + String(last))
        index += 1
      }
      pages.append(.init(state: "level", list: list, through: CloudSequence(through), from: CloudSequence(from), packs: ranges))
      if upTo == through { break }
      from = upTo + 1
    }
    return pages
  }
}
public struct CloudSpaceAnswer: Codable, Equatable, Sendable {
  public let next: CloudSequence?
  public let named: Int
  public let refused: Int
  public init(next: CloudSequence?, named: Int, refused: Int) { self.next = next; self.named = named; self.refused = refused }
}
public protocol CloudSpaceNamesPort: Sendable {
  func nameSpace(_ names: CloudSpaceNames) async throws -> CloudSpaceAnswer
}

extension CloudChangeEntry {
  /// A position whose pack the service cleared: `{seq, class: "secrets", locked: true, keyEpoch: 0}`. An ordinary locked
  /// password pack carries no key number, and no real key has the number 0.
  var isClearedPosition: Bool {
    storageClass == .secrets && locked == true && keyEpoch == 0 && segmentId == nil && deviceId == nil
  }
}

/// When the next list is due (kept in the store, so a restart never asks again the same day).
struct CloudSpaceDue: Codable, Equatable {
  static let key = "space-names-due"
  /// The same for the word "off": kept apart, so the first list after the folders are on again waits for nothing.
  static let offKey = "space-off-due"
  static let day: Int64 = 24 * 60 * 60_000
  /// After a list that could not go up because of the network or a busy service. A refusal waits the whole day.
  static let again: Int64 = 6 * 60 * 60_000
  /// After a list that gave way to this Mac's own work.
  static let soon: Int64 = 60 * 60_000
  let nextAt: Int64
  /// The service took a list before. Until then an empty first page asks whether it takes them at all, so a service
  /// without this costs one small question a day and never the reading of his files' versions.
  let taken: Bool
  static func gap(after error: any Error) -> Int64 {
    if case .remote(let detail)? = error as? CloudFailure, !detail.retryable { return day }
    return again
  }
  /// A clock set back never postpones the list for longer than a day.
  func isDue(_ now: Int64) -> Bool { now >= nextAt || nextAt - now > Self.day }
}

extension CloudSyncStore {
  /// The packs of which every record is in one of the replaced versions. `files` in any order; the caller adds them up.
  struct SpaceCount {
    /// Records of replaced versions, per position.
    var replaced: [UInt64: Int] = [:]
  }
  /// Adds one page of files. A file counts from its newest version that is whole in the Cloud (every record has its
  /// receipt, none past `through`): only versions older than that one are replaced.
  func countReplaced(_ files: [CloudSpaceFile], through: UInt64, into count: inout SpaceCount) throws {
    for file in files {
      guard let whole = try file.versions.firstIndex(where: { version in
        guard !version.isEmpty else { return false }
        let known = try spacePositions(version)
        return known.count == Set(version).count && known.values.allSatisfy { $0 <= through }
      }) else { continue }
      // A record that is also in a version that stays is never counted as replaced.
      let staying = Set(file.versions[...whole].joined())
      let old = Set(file.versions[(whole + 1)...].joined()).subtracting(staying)
      for position in try spacePositions(Array(old)).values { count.replaced[position, default: 0] += 1 }
    }
  }
  func spacePositions(_ ids: [String]) throws -> [String: UInt64] {
    var found: [String: UInt64] = [:]
    for start in stride(from: 0, to: ids.count, by: 200) {
      let slice = ids[start..<min(ids.count, start + 200)].map { Data($0.utf8) }
      let marks = Array(repeating: "?", count: slice.count).joined(separator: ",")
      for row in try rows("SELECT opId,seq FROM op_receipts WHERE opId IN (" + marks + ")", slice) {
        guard let n = UInt64(String(decoding: row[1], as: UTF8.self)), n > 0 else { continue }
        found[String(decoding: row[0], as: UTF8.self)] = n
      }
    }
    return found
  }
  /// Which of these positions hold nothing but replaced records: a pack this Mac applied or sent, all of whose records
  /// have their receipt at this position and were counted. One with a record set aside here is left out (`setAside`).
  func spaceNames(_ count: SpaceCount, setAside: Set<UInt64> = [], positions: ArraySlice<UInt64>) throws -> [UInt64] {
    try positions.filter { n in
      guard let replaced = count.replaced[n], replaced > 0, !setAside.contains(n) else { return false }
      let key = [Data(String(n).utf8)]
      guard let pack = try rows("SELECT segmentId FROM applied WHERE seq=?", key).first else { return false }
      let records = try rows("SELECT CAST(count(*) AS TEXT) FROM op_receipts WHERE seq=?", key)
      guard Int(String(decoding: records[0][0], as: UTF8.self)) == replaced else { return false }
      // One of this Mac's own packs also has its full list of records here: each must have a receipt.
      return try rows("""
        SELECT 1 FROM segment_ops so WHERE so.segmentId=? AND NOT EXISTS (SELECT 1 FROM op_receipts r WHERE r.opId=so.opId) LIMIT 1
        """, [pack[0]]).isEmpty
    }
  }
  /// Positions with a record this Mac could not use (kept aside here). An origin that cannot be read stops the list.
  func spaceSetAside() throws -> Set<UInt64> {
    Set(try rows("SELECT origin FROM parked_ops").compactMap {
      UInt64(try JSONDecoder().decode(CloudImportOrigin.self, from: $0[0]).sequence.rawValue)
    })
  }
  func prepareSpaceNames() throws { try execute("CREATE INDEX IF NOT EXISTS op_receipts_seq ON op_receipts(seq)") }
}
