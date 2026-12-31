import Darwin
import Foundation
import TerminalDeckNativeCore

/// Read the existing owner's disk view, not its upload coverage or accepted-parts ledger.
public enum BackendCloudReleasedMeasurements {
  public static func memory(_ store: DeckMemoryStore) async throws -> CloudReleasedProgress.Measurement {
    let page = try await store.cloudPageRead(withTitles: false, includeBin: false)
    // Readiness only decides whether this subset is still being checked. An unreadable answer is "checking",
    // never done, and never hides the notes that are on this Mac's disk.
    let verified = (try? await store.cloudMemoryReadiness())?.verified == true
    let here = page.here.values.reduce(0, +)
    let coming = page.arriving.values.reduce(0, +)
    let missing = page.missing.values.reduce(0, +)
    // The page counts live notes/diary/topics/settings. Readiness is the owner's own word that no I01–I06 original is
    // left unplaced, so once it is verified and nothing is coming or missing the row settles (28 Nov: a row that never
    // settles kept "Some things are still coming to this Mac" for ever).
    return try .init(kind: .memory, here: Int64(here), coming: Int64(coming), waiting: Int64(missing),
      complete: verified, reason: verified ? nil : "checking")
  }

  public static func tasks(_ owner: BackendCloudKinds) async throws -> CloudReleasedProgress.Measurement? {
    guard let count = await owner.counts().tasks else { return nil }
    // Task rows are placed; attachment bytes/run data have their own still-coming owner.
    // The task owner holds every task row it was handed; its count is the whole kind (28 Nov: settles when caught up).
    return try .init(kind: .tasks, here: Int64(count), complete: true)
  }
}

extension BackendCloudBootFiles {
  /// boot_base says what was placed, but a moved/deleted/changed file is no longer here.
  /// Use the same no-follow disk reader as this owner uses at its final write.
  public func releasedPlacementMeasurement() throws -> CloudReleasedProgress.Measurement {
    var here: Int64 = 0, bytes: Int64 = 0
    var waiting = Set<String>()
    let kept = looks()
    var answers: [String: [String: BackendCloudBootFilesLooks.Verdict]] = [:]
    for row in try state().rows("SELECT source_id,path,hash FROM boot_base") {
      let key = row.text(0) + "\n" + row.text(1)
      guard let place = places[row.text(0)], place.kind != .project || place.chosen else { waiting.insert(key); continue }
      // 15 Dec (SYNC-CPU.md): a file that did not change since the last look keeps that look's fingerprint. Before, this
      // count read all 26,860 files (1.18 GB), and it was asked every two seconds while anything was sending.
      if answers[row.text(0)] == nil { answers[row.text(0)] = kept?.answers(place.root, place.kind) ?? [:] }
      if let known = BackendCloudBootFilesLooks.current(answers[row.text(0)]?[row.text(1)], root: place.root, relative: row.text(1)), known.travels {
        if known.hash == row.text(2) { here += 1; bytes += known.stamp.size } else { waiting.insert(key) }
        continue
      }
      // 31 Dec (idle load): a file that is not there needs no reading; before, every folder on the way to it was listed,
      // for each of the thousands of placed files he no longer has here.
      var info = stat()
      if lstat(place.root.path + "/" + row.text(1), &info) != 0, errno == ENOENT || errno == ENOTDIR { waiting.insert(key); continue }
      switch BackendCloudBootFilesDisk.read(root: place.root, relative: row.text(1)) {
      case .file(let data) where BackendCloudBrainMemoryHash.bytes(data) == row.text(2):
        here += 1
        bytes += Int64(data.count)
      default: waiting.insert(key)
      }
    }
    // Count pending paths once; a needs-accept and blocked notice may describe the same file.
    let pending = Set(try items().filter { [.needsAccept, .blocked, .waitingFolder].contains($0.kind) }
      .map { $0.sourceId + "\n" + $0.relative })
    waiting.formUnion(pending)
    // Every file this owner was handed is either here (same bytes on disk) or counted as waiting, so the counts are
    // the whole kind: the row settles when nothing waits (28 Nov).
    return try .init(kind: .rules, here: here, waiting: Int64(waiting.count), bytesHere: bytes, complete: true, bytesKnown: true)
  }
}
