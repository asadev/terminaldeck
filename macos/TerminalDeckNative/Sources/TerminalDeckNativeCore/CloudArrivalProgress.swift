import Foundation
import Observation

/// All presentation surfaces consume this answer. Counts and ETA belong to the service.
public enum CloudArrivalProgress {
  public enum Failure: Error, Equatable, Sendable {
    case incompletePages, snapshotChanged, invalidCounts, duplicateRow, unavailable
  }

  public enum State: String, Sendable { case checking, here, arriving, waiting, readyToOpen, requiredSetComplete }

  public enum Kind: String, CaseIterable, Sendable {
    case memory, rules, seats, projects, code, keys, aiPrograms, chats, settings, tasks
    case cloudFolder, artifacts, browser, serversAndDevices, background

    public var title: String {
      switch self {
      case .memory: "Memory"
      case .rules: "Rules and skills"
      case .seats: "Seats"
      case .projects: "Projects"
      case .code: "Code"
      case .keys: "Keys"
      case .aiPrograms: "AI programs"
      case .chats: "Chats"
      case .settings: "Settings"
      case .tasks: "Tasks"
      case .cloudFolder: "Cloud folder"
      case .artifacts: "Artifacts"
      case .browser: "Browser"
      case .serversAndDevices: "Servers and devices"
      case .background: "Background items"
      }
    }

    public static func owner(_ kind: String) -> Self? {
      switch kind {
      case "memory": .memory
      case "rules": .rules
      case "seats": .seats
      case "projects", "project-folders": .projects
      case "code": .code
      case "keys": .keys
      case "ai-settings", "ai-programs", "ai-signins": .aiPrograms
      case "chats", "app-chats": .chats
      case "settings": .settings
      case "tasks": .tasks
      case "cloud-folder": .cloudFolder
      case "artifacts": .artifacts
      case "browser", "browser-logins": .browser
      case "servers", "devices": .serversAndDevices
      case "background": .background
      default: nil
      }
    }
  }

  /// Additive service readiness is deliberately distinct from cached bytes. The pinned
  /// L2a transport predates this field; composition can decode its authenticated body here.
  public struct Page: Equatable, Sendable {
    public let snapshot: ArrivalProgressSnapshot
    public let readyToOpen: Bool
    public let deviceReadiness: [String: Bool]

    public init(snapshot: ArrivalProgressSnapshot, readyToOpen: Bool = false,
                deviceReadiness: [String: Bool] = [:]) {
      self.snapshot = snapshot
      self.readyToOpen = snapshot.readyToOpen ?? readyToOpen
      var readiness = deviceReadiness
      for device in snapshot.devices {
        if let ready = device.readyToOpen { readiness[device.deviceId] = ready }
      }
      self.deviceReadiness = readiness
    }

    public static func decode(_ data: Data) throws -> Self {
      guard data.count <= CloudArrivalWire.maximumControlBytes else { throw ArrivalFailure.invalidWire }
      let snapshot = try CloudArrivalWire.decode(ArrivalProgressSnapshot.self, from: data)
      var readiness: [String: Bool] = [:]
      var seen = Set<String>()
      for device in snapshot.devices {
        guard seen.insert(device.deviceId).inserted else { throw Failure.duplicateRow }
        readiness[device.deviceId] = device.readyToOpen
      }
      return Self(snapshot: snapshot, readyToOpen: snapshot.readyToOpen == true, deviceReadiness: readiness)
    }
  }

  /// Names are supplied only by the locally opened catalog and account roster, never guessed from ids.
  public struct Labels: Equatable, Sendable {
    public var kinds: [String: String]
    public var projects: [String: String]
    public var devices: [String: String]
    public init(kinds: [String: String] = [:], projects: [String: String] = [:], devices: [String: String] = [:]) {
      self.kinds = kinds
      self.projects = projects
      self.devices = devices
    }
  }

  /// The existing choice owner supplies the selected device's switches. Missing
  /// switches mean on. These explain local intent; they never shrink Cloud totals.
  public struct DeviceChoices: Equatable, Sendable {
    public let enabledKinds: [String: Bool]
    public init(enabledKinds: [String: Bool] = [:]) { self.enabledKinds = enabledKinds }
  }

  public struct Row: Equatable, Sendable {
    public let key: String
    public let title: String
    public let counts: ArrivalProgressCounts
    public let state: State
    public let reasons: [String]
    public let entries: [ArrivalProgressSnapshotRow]
    public let syncEnabled: Bool
    public var percent: Int? { CloudArrivalProgress.percent(counts) }
    public var reasonTitle: String? {
      reasons.first(where: { !["queued", "checking"].contains($0) }).map(CloudArrivalProgress.reasonTitle)
    }
    public var statusTitle: String {
      if !syncEnabled { return "Sync is off" }
      switch state {
      case .checking: return "Checking"
      case .here: return "Here"
      case .arriving: return percent.map { "Arriving \($0)%" } ?? "Arriving"
      case .waiting: return "Waiting"
      case .readyToOpen: return "Ready to open"
      case .requiredSetComplete: return "Up to date"
      }
    }
  }

  public struct Device: Equatable, Sendable {
    public let service: ArrivalProgressDevice
    public let name: String
    public let state: State
    public var title: String {
      switch state {
      case .here: "Has everything"
      case .readyToOpen: "Ready to open"
      case .requiredSetComplete: "Up to date"
      case .checking: "Checking"
      case .arriving, .waiting: "Catching up"
      }
    }
  }

  public struct Model: Equatable, Sendable {
    public let generation: ArrivalCounter
    public let deviceId: String
    public let mode: String
    public let asOf: Int64
    public let catalogComplete: Bool
    public let totals: ArrivalProgressCounts
    public let state: State
    public let kinds: [Row]
    public let devices: [Device]
    public let entries: [ArrivalProgressSnapshotRow]
    public let labels: Labels
    public let choices: DeviceChoices
    public let presence: ArrivalPresence?
    public var percent: Int? { CloudArrivalProgress.percent(totals) }
    public var title: String {
      if catalogComplete, kinds.contains(where: { !$0.syncEnabled }),
        kinds.allSatisfy({ !$0.syncEnabled || $0.state == .here }) { return "Sync is off" }
      switch state {
      case .checking: return "Checking"
      case .here: return "Here"
      case .arriving: return "Arriving"
      case .waiting: return "Waiting"
      case .readyToOpen: return "Ready to open"
      case .requiredSetComplete: return "Up to date"
      }
    }

    /// The same leaves back the kind line and its project drilldown; there are no independent counters.
    public func projects(kind: String) throws -> [Row] {
      let selected = kinds.first { $0.key == kind }?.entries ?? []
      return try Dictionary(grouping: selected, by: { $0.projectId ?? "" }).sorted {
        let left = labels.projects[$0.key] ?? ""
        let right = labels.projects[$1.key] ?? ""
        return left == right ? $0.key < $1.key : left < right
      }.map { key, rows in
        try CloudArrivalProgress.row(key: key, title: key.isEmpty ? "Account" : labels.projects[key] ?? "Project",
                                    entries: rows, catalogComplete: catalogComplete, choices: choices,
                                    current: presence?.stale == false)
      }
    }
  }

  /// Refuse a mixed or partial page set rather than showing page-one totals as a whole account.
  public static func reduce(_ pages: [Page], labels: Labels = .init(), choices: DeviceChoices = .init()) throws -> Model {
    guard let first = pages.first, pages.last?.snapshot.nextCursor == nil else { throw Failure.incompletePages }
    let head = first.snapshot
    guard head.v == 2, ["full", "onDemand"].contains(head.mode) else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(head.deviceId)
    try CloudArrivalWire.integer(head.asOf)
    guard Set(head.devices.map(\.deviceId)).count == head.devices.count else { throw Failure.duplicateRow }
    for device in head.devices {
      try CloudArrivalWire.uuid(device.deviceId)
      try CloudArrivalWire.integer(device.lastReportAt)
      guard ["full", "onDemand"].contains(device.mode) else { throw ArrivalFailure.invalidWire }
    }
    try validate(head.totals)
    var seen: Set<String> = []
    var cursors: Set<String> = []
    var entries: [ArrivalProgressSnapshotRow] = []
    for (index, page) in pages.enumerated() {
      let s = page.snapshot
      guard s.v == head.v, s.generation == head.generation, s.deviceId == head.deviceId,
        s.mode == head.mode, s.catalogComplete == head.catalogComplete, s.totals == head.totals,
        s.devices == head.devices, s.requiredSetComplete == head.requiredSetComplete, s.presence == head.presence, page.readyToOpen == first.readyToOpen,
        page.deviceReadiness == first.deviceReadiness else { throw Failure.snapshotChanged }
      guard s.rows.count <= 200, index == pages.count - 1 || s.nextCursor != nil else { throw Failure.incompletePages }
      if let cursor = s.nextCursor, !cursors.insert(cursor).inserted { throw Failure.incompletePages }
      for entry in s.rows {
        // A tuple, rather than a delimiter in a user-defined id, defines row identity.
        let identity = try CloudSyncCanonical.encode([entry.kind, entry.projectId]).base64EncodedString()
        guard seen.insert(identity).inserted else { throw Failure.duplicateRow }
        try CloudArrivalWire.stableId(entry.kind)
        if let project = entry.projectId { try CloudArrivalWire.stableId(project) }
        try validate(counts(entry))
        try CloudArrivalWire.hash(entry.targetRoot)
        if let root = entry.verifiedRoot { try CloudArrivalWire.hash(root) }
        if entry.state == "here" {
          guard head.catalogComplete, entry.verifiedRoot == entry.targetRoot,
            entry.arrivingItems == .zero, entry.arrivingBytes == .zero,
            entry.waitingItems == .zero, entry.waitingBytes == .zero,
            entry.transferBytesDone == entry.transferBytesTotal else { throw Failure.invalidCounts }
        }
        entries.append(entry)
      }
    }
    let summed = try sum(entries)
    guard values(summed) == values(head.totals) else { throw Failure.invalidCounts }
    let grouped = Dictionary(grouping: entries) { Kind.owner($0.kind)?.rawValue ?? "unknown:" + $0.kind }
    let order = Kind.allCases.map(\.rawValue)
    let rows = try grouped.keys.sorted { a, b in
      let left = order.firstIndex(of: a) ?? order.count
      let right = order.firstIndex(of: b) ?? order.count
      return left == right ? a < b : left < right
    }.map { key -> Row in
      let leaves = grouped[key] ?? []
      let title = Kind(rawValue: key)?.title ?? leaves.first.flatMap { labels.kinds[$0.kind] }.map(safeLabel) ?? "Other"
      return try row(key: key, title: title, entries: leaves, catalogComplete: head.catalogComplete, choices: choices,
        current: head.presence?.stale == false)
    }
    let devices = head.devices.map { device -> Device in
      let current = device.generation == head.generation && head.catalogComplete && device.presence?.stale == false
      let state: State = !current ? .checking : device.mode == "onDemand"
        ? (first.deviceReadiness[device.deviceId] == true && head.catalogComplete ? .readyToOpen : .waiting)
        : (device.verified && head.catalogComplete ? .here : device.requiredSetComplete == true ? .requiredSetComplete : .arriving)
      return Device(service: device, name: labels.devices[device.deviceId].map(safeLabel) ?? "Computer", state: state)
    }
    let state: State
    if !head.catalogComplete { state = .checking }
    else if head.presence?.stale != false { state = .waiting }
    else if head.mode == "onDemand" { state = first.readyToOpen ? .readyToOpen : .waiting }
    else if head.requiredSetComplete == true && head.totals.notHereItems.value > 0 { state = .requiredSetComplete }
    else if rows.allSatisfy({ $0.state == .here }),
      devices.contains(where: { $0.service.deviceId == head.deviceId && $0.state == .here }) { state = .here }
    else { state = rows.contains(where: { $0.state == .arriving }) ? .arriving : .waiting }
    return Model(generation: head.generation, deviceId: head.deviceId, mode: head.mode,
                 asOf: pages.map(\.snapshot.asOf).max() ?? head.asOf, catalogComplete: head.catalogComplete,
                 totals: head.totals, state: state, kinds: rows, devices: devices, entries: entries, labels: labels,
                 choices: choices, presence: head.presence)
  }

  public typealias Fetch = @Sendable (_ deviceId: String, _ generation: ArrivalCounter?, _ cursor: String?) async throws -> Page

  /// Called on page open, reconnect or arrival.changed. No timer or background polling.
  public static func read(deviceId: String, generation: ArrivalCounter? = nil, labels: Labels = .init(),
                          choices: DeviceChoices = .init(), fetch: Fetch) async throws -> Model {
    var pages: [Page] = []
    var cursor: String?
    var pinned = generation
    var seen: Set<String> = []
    repeat {
      try Task.checkCancellation()
      let page = try await fetch(deviceId, pinned, cursor)
      guard page.snapshot.deviceId == deviceId, pinned == nil || page.snapshot.generation == pinned else { throw Failure.snapshotChanged }
      pinned = page.snapshot.generation
      pages.append(page)
      cursor = page.snapshot.nextCursor
      if let cursor, !seen.insert(cursor).inserted { throw Failure.incompletePages }
    } while cursor != nil
    return try reduce(pages, labels: labels, choices: choices)
  }

  /// Engine owners supply verified roots; transfer completion alone never creates one.
  /// Signing and delivery use the existing identity/transport ports at composition.
  public static func report(requestId: String, generation: ArrivalCounter, reportSeq: ArrivalCounter,
                            mode: String, direction: String, rows: [ArrivalProgressRow],
                            sample: ArrivalProgressSample, signature: String, readiness: ArrivalViewerReadiness? = nil) throws -> ArrivalProgressReport {
    guard ["full", "onDemand"].contains(mode), ["download", "upload"].contains(direction),
      rows.count <= 200, sample.at >= 0, sample.activeMilliseconds >= 0 else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(requestId)
    try CloudArrivalWire.signature(signature)
    try CloudArrivalWire.integer(sample.at)
    try CloudArrivalWire.integer(sample.activeMilliseconds)
    if let readiness {
      guard mode == "onDemand", direction == "download" else { throw Failure.invalidCounts }
      try CloudArrivalWire.hash(readiness.catalogRoot)
    }
    var seen: Set<String> = []
    for row in rows {
      let key = try CloudSyncCanonical.encode([row.kind, row.projectId]).base64EncodedString()
      guard seen.insert(key).inserted, row.transferBytesDone <= row.transferBytesTotal else { throw Failure.invalidCounts }
      try CloudArrivalWire.stableId(row.kind)
      if let project = row.projectId { try CloudArrivalWire.stableId(project) }
      try CloudArrivalWire.hash(row.targetRoot)
      _ = try add(add(row.arrivedItems.value, row.arrivingItems.value), row.waitingItems.value)
      _ = try add(add(row.arrivedBytes.value, row.arrivingBytes.value), row.waitingBytes.value)
      if let absence = row.localAbsence {
        try absence.validate()
        guard mode == "full", direction == "download", row.verifiedRoot == nil else { throw Failure.invalidCounts }
        if absence.reason == "sync_off" {
          guard row.arrivedItems == .zero, row.arrivedBytes == .zero,
            row.arrivingItems == .zero, row.arrivingBytes == .zero,
            row.waitingItems == .zero, row.waitingBytes == .zero else { throw Failure.invalidCounts }
        }
        if absence.verified {
          guard row.arrivingItems == .zero, row.arrivingBytes == .zero, row.waitingItems == .zero,
            row.waitingBytes == .zero, row.transferBytesDone == row.transferBytesTotal else { throw Failure.invalidCounts }
        }
      }
      if let root = row.verifiedRoot {
        guard root == row.targetRoot, row.arrivingItems == .zero, row.arrivingBytes == .zero,
          row.waitingItems == .zero, row.waitingBytes == .zero,
          row.transferBytesDone == row.transferBytesTotal else { throw Failure.invalidCounts }
      }
    }
    return ArrivalProgressReport(requestId: requestId, generation: generation, reportSeq: reportSeq, mode: mode,
                                 direction: direction, rows: rows, sample: sample, signature: signature, readiness: readiness)
  }

  public static func minutes(_ seconds: Int64?) -> String? {
    guard let seconds, seconds >= 0 else { return nil }
    if seconds == 0 { return "0 min" }
    return "\(seconds / 60 + (seconds % 60 == 0 ? 0 : 1)) min"
  }

  public static func gigabytes(_ bytes: ArrivalCounter) -> String {
    let value = bytes.value
    return "\(value / 1_000_000_000).\((value % 1_000_000_000) / 100_000_000) GB"
  }

  public static func reasonTitle(_ reason: String) -> String {
    switch reason {
    case "offline": "Offline"
    case "space": "Needs space on this computer"
    case "cloud_space", "storage_full", "metadata_full", "service_room": "Cloud is full"
    case "sign_in", "provider_signin": "Sign in"
    case "device_approval_required": "Needs approval"
    case "keys": "Opening keys"
    case "unsupported": "Needs an update"
    case "mac_only": "Needs this computer"
    case "checksum_mismatch": "Checking again"
    case "sync_off": "Sync is off"
    case "not_here", "not_on_this_device": "Not on this computer"
    case "only_here": "Only on this computer"
    case "checking": "Checking"
    case "queued", "waiting": "Waiting"
    default: "Waiting"
    }
  }

  static func safeLabel(_ label: String) -> String {
    let scalars = label.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
    let value = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? "Other" : String(value.prefix(100))
  }

  private static func values(_ c: ArrivalProgressCounts) -> [ArrivalCounter] {
    [c.items, c.bytes, c.arrivedItems, c.arrivedBytes, c.arrivingItems, c.arrivingBytes,
     c.waitingItems, c.waitingBytes, c.transferBytesDone, c.transferBytesTotal, c.notHereItems, c.notHereBytes]
  }

  private static func counts(_ row: ArrivalProgressSnapshotRow) -> ArrivalProgressCounts {
    ArrivalProgressCounts(items: row.items, bytes: row.bytes, arrivedItems: row.arrivedItems, arrivedBytes: row.arrivedBytes,
                          arrivingItems: row.arrivingItems, arrivingBytes: row.arrivingBytes, waitingItems: row.waitingItems,
                          waitingBytes: row.waitingBytes, transferBytesDone: row.transferBytesDone,
                          transferBytesTotal: row.transferBytesTotal, etaSeconds: row.etaSeconds,
                          notHereItems: row.localAbsence?.items ?? .zero, notHereBytes: row.localAbsence?.bytes ?? .zero)
  }

  private static func add(_ a: Int64, _ b: Int64) throws -> Int64 {
    let result = a.addingReportingOverflow(b)
    guard !result.overflow else { throw Failure.invalidCounts }
    return result.partialValue
  }

  private static func validate(_ c: ArrivalProgressCounts) throws {
    guard try add(add(add(c.arrivedItems.value, c.arrivingItems.value), c.waitingItems.value), c.notHereItems.value) == c.items.value,
      try add(add(add(c.arrivedBytes.value, c.arrivingBytes.value), c.waitingBytes.value), c.notHereBytes.value) == c.bytes.value,
      c.transferBytesDone <= c.transferBytesTotal, c.etaSeconds.map({ $0 >= 0 }) ?? true else { throw Failure.invalidCounts }
  }

  private static func sum(_ entries: [ArrivalProgressSnapshotRow]) throws -> ArrivalProgressCounts {
    var totals = Array(repeating: Int64(0), count: 12)
    for entry in entries {
      for (index, value) in values(counts(entry)).enumerated() { totals[index] = try add(totals[index], value.value) }
    }
    let c = try totals.map { try ArrivalCounter($0) }
    // A grouped ETA is the last service queue ETA, never a client throughput estimate.
    let eta = entries.allSatisfy({ $0.etaSeconds != nil }) ? entries.compactMap(\.etaSeconds).max() : nil
    return ArrivalProgressCounts(items: c[0], bytes: c[1], arrivedItems: c[2], arrivedBytes: c[3], arrivingItems: c[4],
                                 arrivingBytes: c[5], waitingItems: c[6], waitingBytes: c[7], transferBytesDone: c[8],
                                 transferBytesTotal: c[9], etaSeconds: eta, notHereItems: c[10], notHereBytes: c[11])
  }

  private static func row(key: String, title: String, entries: [ArrivalProgressSnapshotRow], catalogComplete: Bool,
                          choices: DeviceChoices, current: Bool) throws -> Row {
    let state: State = !catalogComplete ? .checking : !current ? .waiting : entries.allSatisfy({ $0.state == "here" }) ? .here
      : entries.contains(where: { $0.state == "arriving" }) ? .arriving : .waiting
    let disabled = entries.filter { choices.enabledKinds[$0.kind] == false }
    var reasons = Set(entries.map(\.reason).filter { !$0.isEmpty })
    if !current { reasons.insert("offline") }
    if !disabled.isEmpty { reasons.insert("sync_off") }
    return Row(key: key, title: safeLabel(title), counts: try sum(entries), state: state,
               reasons: reasons.sorted(), entries: entries, syncEnabled: disabled.count != entries.count)
  }

  private static func percent(_ counts: ArrivalProgressCounts) -> Int? {
    let total = counts.bytes.value == 0 ? counts.items.value : counts.bytes.value
    let done = counts.bytes.value == 0 ? counts.arrivedItems.value : counts.arrivedBytes.value
    guard total > 0 else { return nil }
    // Full-width integer division preserves exact values even near Int64.max.
    let product = UInt64(done).multipliedFullWidth(by: 100)
    return Int(UInt64(total).dividingFullWidth(product).quotient)
  }
}

public struct ArrivalPageQuery: Equatable, Sendable {
  public var deviceId: String?
  public var generation: ArrivalCounter?
  public init(deviceId: String? = nil, generation: ArrivalCounter? = nil) {
    self.deviceId = deviceId
    self.generation = generation
  }
}

public enum ArrivalPageAction: Equatable, Sendable {
  case open
  case retry(kind: String?, projectId: String?)
  case runHere(projectId: String)
  case providerSignIn(provider: String)
}

/// L6b injects this directly. L2g binds the account lifecycle and existing person-approved
/// action owners. The inert default starts no task, reads no disk and changes nothing.
@MainActor @Observable public final class ArrivalPagePort {
  public private(set) var model: CloudArrivalProgress.Model?
  public private(set) var isReading = false
  public private(set) var unavailable = false
  @ObservationIgnored private let readPort: @Sendable (ArrivalPageQuery) async throws -> CloudArrivalProgress.Model
  @ObservationIgnored private let actionPort: @Sendable (ArrivalPageAction) async throws -> Void
  @ObservationIgnored private var revision: UInt64 = 0

  public init(read: @escaping @Sendable (ArrivalPageQuery) async throws -> CloudArrivalProgress.Model = { _ in throw CloudArrivalProgress.Failure.unavailable },
              action: @escaping @Sendable (ArrivalPageAction) async throws -> Void = { _ in throw CloudArrivalProgress.Failure.unavailable }) {
    readPort = read
    actionPort = action
  }

  public func refresh(_ query: ArrivalPageQuery = .init()) async throws {
    revision &+= 1
    let ticket = revision
    isReading = true
    model = nil
    unavailable = false
    do {
      let next = try await readPort(query)
      try Task.checkCancellation()
      guard revision == ticket else { return }
      model = next
      isReading = false
    } catch {
      if revision == ticket {
        isReading = false
        unavailable = true
      }
      throw error
    }
  }

  public func perform(_ action: ArrivalPageAction) async throws {
    try Task.checkCancellation()
    try await actionPort(action)
  }

  public func reset() {
    revision &+= 1
    model = nil
    isReading = false
    unavailable = false
  }
}
