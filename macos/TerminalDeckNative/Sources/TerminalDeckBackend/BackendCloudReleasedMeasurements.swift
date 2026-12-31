import Darwin
import Foundation
import TerminalDeckNativeCore

/// Read the existing owner's disk view, not its upload coverage or accepted-parts ledger.
public enum BackendCloudReleasedMeasurements {
  public static func memory(_ store: DeckMemoryStore) async throws -> CloudReleasedProgress.Measurement {
    let (here, coming, missing, verified) = try await store.cloudPlacementNumbers()
    // The page counts live notes/diary/topics/settings. Readiness is the owner's own word that no I01–I06 original is
    // left unplaced, so once it is verified and nothing is coming or missing the row settles (28 Nov: a row that never
    // settles kept "Some things are still coming to this Mac" for ever).
    return try .init(kind: .memory, here: Int64(here), coming: Int64(coming), waiting: Int64(missing),
      complete: verified, reason: verified ? nil : "checking")
  }

  public static func tasks(_ owner: BackendCloudKinds) async throws -> CloudReleasedProgress.Measurement? {
    guard let count = await owner.tasks?.count() else { return nil }
    // Task rows are placed; attachment bytes/run data have their own still-coming owner.
    // The task owner holds every task row it was handed; its count is the whole kind (28 Nov: settles when caught up).
    return try .init(kind: .tasks, here: Int64(count), complete: true)
  }
}

extension BackendCloudBootFiles {
  /// Idle load (31 Dec): the progress line asks this every few seconds for as long as anything waits to go up (often for
  /// days), and each time all 29,000 placed files were looked at on the disk: half of the app's work at rest. A folder is
  /// counted again only after something in it was reported, or its rows changed; an AI's own work counts anew after ten
  /// minutes and everything after an hour, as in `keptCount`. A folder without file events is looked at every time.
  struct PlacedCount {
    let place: BackendCloudBootFilesPlace, moves: BackendCloudBootFilesWatch.Moves, at: Int64, rows: Int
    let here: Int64, bytes: Int64, waiting: Set<String>
  }
  /// The whole answer, while no row of this owner's state changed and every folder's count still stands.
  struct PlacedAnswer { let changes: Int64, places: [String: BackendCloudBootFilesPlace], folders: Set<String>, value: CloudReleasedProgress.Measurement }
  /// The fingerprint of a placed file whose bytes had to be read, for as long as it is the same file.
  struct PlacedRead { let stamp: BackendCloudBootFilesLooks.Stamp, hash: String }

  func keptPlacedCount(_ id: String) -> PlacedCount? {
    guard let held = placedCounts[id], let place = places[id], held.place == place, let moves = watch?.moves(id), moves.now == held.moves.now else { return nil }
    let gone = abs(now() - held.at)
    guard gone < Self.netGap, moves.atWork == held.moves.atWork || gone < Self.calmGap, rootAvailable(place) else { return nil }
    return held
  }
  /// boot_base says what was placed, but a moved/deleted/changed file is no longer here.
  /// Use the same no-follow disk reader as this owner uses at its final write.
  public func releasedPlacementMeasurement() throws -> CloudReleasedProgress.Measurement {
    let db = try state()
    let changes = try db.first("SELECT total_changes()")?.int(0) ?? 0
    if let held = placedAnswer, held.changes == changes, held.places == places, held.folders.allSatisfy({ keptPlacedCount($0) != nil }) { return held.value }
    var here: Int64 = 0, bytes: Int64 = 0
    var waiting = Set<String>()
    var rows: [String: [(path: String, hash: String)]] = [:]
    for row in try db.rows("SELECT source_id,path,hash FROM boot_base") { rows[row.text(0), default: []].append((row.text(1), row.text(2))) }
    placedCounts = placedCounts.filter { rows[$0.key] != nil }
    var folders = Set<String>(), standing = true
    for (id, files) in rows {
      guard let place = places[id], place.kind != .project || place.chosen else {
        waiting.formUnion(files.map { id + "\n" + $0.path }); continue
      }
      var digest = Hasher()
      for file in files { digest.combine(file.path); digest.combine(file.hash) }
      let same = digest.finalize()
      let counted: PlacedCount
      if let held = keptPlacedCount(id), held.rows == same { counted = held } else {
        // Read before the look, so a change made during it counts again.
        let moves = watch?.moves(id), at = now()
        let found = countPlaced(id, place, files)
        countedFolder()
        counted = .init(place: place, moves: moves ?? .init(), at: at, rows: same, here: found.here, bytes: found.bytes, waiting: found.waiting)
        placedCounts[id] = moves == nil ? nil : counted
        if moves == nil { standing = false }
      }
      folders.insert(id)
      here += counted.here; bytes += counted.bytes; waiting.formUnion(counted.waiting)
    }
    // Count pending paths once; a needs-accept and blocked notice may describe the same file.
    let pending = Set(try items().filter { [.needsAccept, .blocked, .waitingFolder].contains($0.kind) }
      .map { $0.sourceId + "\n" + $0.relative })
    waiting.formUnion(pending)
    // Every file this owner was handed is either here (same bytes on disk) or counted as waiting, so the counts are
    // the whole kind: the row settles when nothing waits (28 Nov).
    let value = try CloudReleasedProgress.Measurement(kind: .rules, here: here, waiting: Int64(waiting.count), bytesHere: bytes, complete: true, bytesKnown: true)
    placedAnswer = standing ? .init(changes: changes, places: places, folders: folders, value: value) : nil
    return value
  }
  private func countPlaced(_ id: String, _ place: BackendCloudBootFilesPlace, _ files: [(path: String, hash: String)]) -> (here: Int64, bytes: Int64, waiting: Set<String>) {
    var here: Int64 = 0, bytes: Int64 = 0
    var waiting = Set<String>()
    let answers = looks()?.answers(place.root, place.kind) ?? [:]
    var time = timespec()
    clock_gettime(CLOCK_REALTIME, &time)
    let settled = Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec) &- 2_000_000_000
    for file in files {
      let key = id + "\n" + file.path
      // 31 Dec (idle load): a file that is not there needs no reading; before, every folder on the way to it was listed,
      // for each of the thousands of placed files he no longer has here.
      var info = stat()
      if lstat(place.root.path + "/" + file.path, &info) != 0, errno == ENOENT || errno == ENOTDIR { waiting.insert(key); placedReads[key] = nil; continue }
      let stamp = BackendCloudBootFilesLooks.Stamp(info), plain = (info.st_mode & S_IFMT) == S_IFREG && BackendCloudBootFilesDisk.oneName(info)
      // 15 Dec (SYNC-CPU.md): a file that did not change since the last look keeps that look's fingerprint. Before, this
      // count read all 26,860 files (1.18 GB), and it was asked every two seconds while anything was sending.
      if plain, let known = answers[file.path], known.travels, known.stamp == stamp {
        if known.hash == file.hash { here += 1; bytes += stamp.size } else { waiting.insert(key) }
        continue
      }
      // One whose answer the looks do not give (it holds a password, or is not among what travels) is read once, not at every count.
      if plain, let read = placedReads[key], read.stamp == stamp {
        if read.hash == file.hash { here += 1; bytes += stamp.size } else { waiting.insert(key) }
        continue
      }
      placedReads[key] = nil
      guard case .file(let data) = BackendCloudBootFilesDisk.read(root: place.root, relative: file.path) else { waiting.insert(key); continue }
      let hash = BackendCloudBrainMemoryHash.bytes(data)
      var after = stat()
      if plain, stamp.changed < settled, lstat(place.root.path + "/" + file.path, &after) == 0, BackendCloudBootFilesLooks.Stamp(after) == stamp { placedReads[key] = .init(stamp: stamp, hash: hash) }
      if hash == file.hash { here += 1; bytes += Int64(data.count) } else { waiting.insert(key) }
    }
    return (here, bytes, waiting)
  }
}
