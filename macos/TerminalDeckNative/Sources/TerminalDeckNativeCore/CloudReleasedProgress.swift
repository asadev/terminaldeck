import Foundation

/// Local measurements from the released owners. No catalogue, transport or second sync path.
public enum CloudReleasedProgress {
  /// The kinds of his data that arrive on a Mac. The Bin, this progress view and the built-in AI tools are not
  /// data that arrives, so they have no row: a row that can never settle is a defect (Decker, 27 Nov).
  public enum Kind: String, CaseIterable, Codable, Sendable {
    case memory, seats, rules, projectFolders, code, keys, ssh, signing, passwords, browser
    case aiSettings, aiPrograms, aiSignIns, providerChats, appChats, background, tasks

    public var title: String {
      switch self {
      case .memory: "Memory"
      case .seats: "Agents"
      case .rules: "Rules and skills"
      case .projectFolders: "Project folders"
      case .code: "Code"
      case .keys: "Keys and key files"
      case .ssh: "SSH keys"
      case .signing: "Signing identities"
      case .passwords: "Saved passwords"
      case .browser: "Browser history and site data"
      case .aiSettings: "AI program settings"
      case .aiPrograms: "AI program installs"
      case .aiSignIns: "AI sign-ins"
      case .providerChats: "AI program chats"
      case .appChats: "App and Hoot chats"
      case .background: "Background items"
      case .tasks: "Tasks"
      }
    }
  }

  /// Counts are owner-placed originals/items, never downloaded packs, parts or retained copies.
  /// `complete` means the owner covers the entire kind, including its empty case. A partial
  /// owner may report its real placed subset without inventing the missing denominator.
  public struct Measurement: Equatable, Sendable {
    public let kind: Kind
    public let counts: ArrivalProgressCounts
    public let complete: Bool
    public let bytesKnown: Bool
    public let reason: String?
    /// Said beside the number and never a reason to wait: what of the counted items is not whole ("1 folder saved without its history").
    public let note: String?

    public init(kind: Kind, here: Int64, coming: Int64 = 0, waiting: Int64 = 0,
                bytesHere: Int64 = 0, bytesComing: Int64 = 0, bytesWaiting: Int64 = 0,
                complete: Bool = false, bytesKnown: Bool = false, reason: String? = nil, note: String? = nil) throws {
      func sum(_ values: [Int64]) throws -> ArrivalCounter {
        var total: Int64 = 0
        for value in values {
          let next = total.addingReportingOverflow(value)
          guard value >= 0, !next.overflow else { throw CloudArrivalProgress.Failure.invalidCounts }
          total = next.partialValue
        }
        return try ArrivalCounter(total)
      }
      self.kind = kind
      counts = try .init(items: sum([here, coming, waiting]), bytes: sum([bytesHere, bytesComing, bytesWaiting]),
        arrivedItems: ArrivalCounter(here), arrivedBytes: ArrivalCounter(bytesHere),
        arrivingItems: ArrivalCounter(coming), arrivingBytes: ArrivalCounter(bytesComing),
        waitingItems: ArrivalCounter(waiting), waitingBytes: ArrivalCounter(bytesWaiting),
        transferBytesDone: .zero, transferBytesTotal: .zero, etaSeconds: nil)
      self.complete = complete
      self.bytesKnown = bytesKnown
      self.reason = reason
      self.note = note
    }
  }

  public struct Row: Equatable, Sendable, Identifiable {
    public enum State: String, Sendable { case here, coming, off }
    public let kind: Kind
    public let measurement: Measurement?
    public let state: State
    public let checked: Bool
    public var id: String { kind.rawValue }
    public var title: String { kind.title }
    public var text: String {
      if state == .off { return CloudArrivalProgress.reasonTitle("sync_off") }
      guard let measurement else { return "Still coming" }
      let here = measurement.counts.arrivedItems.value
      let pending = measurement.counts.arrivingItems.value + measurement.counts.waitingItems.value
      var words = here == 0 && state == .here ? "Nothing to bring" : "\(here.formatted()) here"
      if pending > 0 {
        words += " · " + (measurement.complete && checked ? "" : "at least ") + "\(pending.formatted()) still coming"
      }
      if state == .coming && pending == 0 { words += " · still coming" }
      if let reason = measurement.reason { words += " · " + CloudArrivalProgress.reasonTitle(reason) }
      if let note = measurement.note { words += " · " + note }
      return words
    }
    public var wireValue: NativeRPCValue {
      func count(_ value: ArrivalCounter?) -> NativeRPCValue { value.map { .string(String($0.value)) } ?? .null }
      return .object([.init("kind", .string(kind.rawValue)), .init("title", .string(title)),
        .init("state", .string(state.rawValue)), .init("line", .string(text)),
        .init("here", count(measurement?.counts.arrivedItems)),
        .init("coming", count(measurement?.counts.arrivingItems)),
        .init("waiting", count(measurement?.counts.waitingItems)),
        .init("expected", measurement?.complete == true && checked ? count(measurement?.counts.items) : .null),
        .init("bytesHere", measurement?.bytesKnown == true ? count(measurement?.counts.arrivedBytes) : .null)])
    }
  }

  /// No feed-head or no owner is unknown, including 0/0. Switch-off is intentional absence.
  public static func rows(_ measurements: [Measurement], caughtUp: Bool, disabled: Set<Kind> = []) -> [Row] {
    let grouped = Dictionary(grouping: measurements, by: \.kind)
    return Kind.allCases.map { kind in
      // Two owners claiming a whole kind is ambiguous; neither gets a completion claim.
      let measurement = grouped[kind]?.count == 1 ? grouped[kind]?.first : nil
      let state: Row.State = disabled.contains(kind) ? .off
        : caughtUp && measurement?.complete == true && measurement?.counts.arrivingItems == .zero
          && measurement?.counts.waitingItems == .zero && measurement?.reason == nil ? .here : .coming
      return Row(kind: kind, measurement: disabled.contains(kind) ? nil : measurement, state: state, checked: caughtUp)
    }
  }

  public typealias Read = @Sendable () async throws -> [Measurement]

  /// The row of a registered owner's source, read from the identity it already gives the sync engine (its domain and
  /// source id). Memory, agents, instruction files and tasks have their own bound owners and are not named here.
  /// Nil: not one of the rows (Cloud folder, artifacts, task files, projects and app settings have no row).
  public static func kind(sourceId: String, domain: String) -> Kind? {
    switch sourceId {
    case "signing": return .signing
    case "ai-settings": return .aiSettings
    case "provider-logins", "github": return .aiSignIns
    case "code-backup": return nil // the sum of the per-project sources below; counting it too would count twice
    default: break
    }
    if let secret = CloudSecretsDomain(rawValue: domain) {
      switch secret {
      case .ssh: return .ssh
      case .browserPassword: return .passwords
      case .browserCookies: return .browser
      case .aiSubscription: return .aiSignIns
      case .apiKey, .server, .mcp, .taskConnection, .receiver, .project, .app, .whatsapp: return .keys
      }
    }
    switch domain {
    case "backup": return .code
    case CloudBrainFilesFormat.domain("I26"): return .projectFolders
    case CloudBrainFilesFormat.domain("I28"), CloudBrainFilesFormat.domain("I29"): return .background
    case "ai-programs": return .aiPrograms
    case CloudBrainFilesFormat.domain("I08"), CloudBrainFilesFormat.domain("I20"): return .appChats
    default: return CloudConversationProvider.allCases.contains { $0.domain == domain } ? .providerChats : nil
    }
  }
}
