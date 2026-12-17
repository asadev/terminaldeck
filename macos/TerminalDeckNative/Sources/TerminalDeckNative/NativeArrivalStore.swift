import Foundation
import Observation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// L2g binds the same page/action owner as deck-tools. Constructing this store is inert.
@MainActor @Observable
final class NativeArrivalStore {
  static let shared = NativeArrivalStore()

  struct SignIn: Identifiable, Equatable, Sendable {
    let provider: String
    let name: String
    var id: String { provider }
  }

  private(set) var page: ArrivalPagePort
  private(set) var attached: Bool
  private(set) var bindingRevision = 0
  private(set) var selectedKind: String?
  private(set) var problem: String?
  private(set) var acting = false
  /// A transient projection of W7's retained facts, never an inventory or report journal.
  private(set) var localCode: [BackendArrivalCode.Status]?
  private(set) var localCodeProblem: String?
  @ObservationIgnored private var readRevision: UInt64 = 0
  @ObservationIgnored private var requiredSignIns: @MainActor () -> [SignIn]
  @ObservationIgnored private let findCodeOwner: @MainActor () -> NativeArrivalB10ProgressOwner?
  @ObservationIgnored private weak var codeOwner: NativeArrivalB10ProgressOwner?

  convenience init(page: ArrivalPagePort? = nil, signIns: @escaping @MainActor () -> [SignIn] = { [] }) {
    let usesLiveCodeOwner = page == nil
    self.init(page: page, codeOwner: {
      // An injected page has no implicit authority over the production account.
      guard usesLiveCodeOwner else { return nil }
      return NativeArrivalWave.liveOwners?()?.production.arrivalB10ProgressOwner
    }, signIns: signIns)
  }

  init(page: ArrivalPagePort? = nil,
    codeOwner: @escaping @MainActor () -> NativeArrivalB10ProgressOwner?,
    signIns: @escaping @MainActor () -> [SignIn] = { [] }) {
    self.page = page ?? ArrivalPagePort()
    attached = page != nil
    requiredSignIns = signIns
    findCodeOwner = codeOwner
    self.codeOwner = page == nil ? nil : codeOwner()
  }

  var model: CloudArrivalProgress.Model? { attached ? page.model : nil }
  var signIns: [SignIn] {
    guard model != nil else { return [] }
    var seen = Set<String>()
    // The provider owner supplies only actual machine-bound sign-ins still needed (U02).
    return requiredSignIns().filter { !$0.name.isEmpty && seen.insert($0.provider).inserted }
  }

  func attach(page: ArrivalPagePort, signIns: @escaping @MainActor () -> [SignIn] = { [] }) {
    if self.page !== page { self.page.reset() }
    self.page = page
    requiredSignIns = signIns
    codeOwner = findCodeOwner()
    attached = true
    changedBinding()
  }

  /// Account composition must detach on sign-out/account change, before binding the next account.
  func detach() {
    page.reset()
    page = ArrivalPagePort()
    requiredSignIns = { [] }
    codeOwner = nil
    attached = false
    changedBinding()
  }

  private func changedBinding() {
    bindingRevision &+= 1
    readRevision &+= 1
    selectedKind = nil
    problem = nil
    acting = false
    localCode = nil
    localCodeProblem = nil
  }

  func select(kind: String?) {
    guard kind == nil || model?.kinds.contains(where: { $0.key == kind }) == true else { return }
    selectedKind = kind
  }

  func projects() throws -> [CloudArrivalProgress.Row] {
    guard let selectedKind, let model else { return [] }
    return try model.projects(kind: selectedKind)
  }

  /// Page open and arrival.changed/reconnect call this; the legacy counts timer never does.
  func refresh(_ query: ArrivalPageQuery = .init()) async {
    guard attached else { return }
    let revision = bindingRevision
    readRevision &+= 1
    let read = readRevision
    let owner = page
    problem = nil
    localCode = nil
    localCodeProblem = nil
    do {
      try await owner.refresh(query)
      try Task.checkCancellation()
      guard revision == bindingRevision, read == readRevision else { return }
      if let selectedKind, model?.kinds.contains(where: { $0.key == selectedKind }) != true { self.selectedKind = nil }
      // These facts describe this attachment's computer, never a selected remote device.
      if query.deviceId == nil {
        await refreshLocalCode(page: owner, binding: revision, read: read)
      }
    } catch is CancellationError {
      // A closed view or replaced account has no error to show.
    } catch {
      guard revision == bindingRevision, read == readRevision else { return }
      problem = "Could not read Cloud progress"
    }
  }

  private func refreshLocalCode(page: ArrivalPagePort, binding: Int, read: UInt64) async {
    guard let owner = codeOwner, findCodeOwner() === owner else {
      localCodeProblem = "Local code details are unavailable"
      return
    }
    do {
      let facts = try await owner.progress.codeStatuses()
      try Task.checkCancellation()
      // The real account lifetime fences the final synchronous UI projection. Page/revision
      // checks also reject replaced attachments within the same account, after any await.
      try owner.lifetime.withMutation {
        guard attached, self.page === page, bindingRevision == binding, readRevision == read,
          codeOwner === owner, findCodeOwner() === owner else { throw CancellationError() }
        localCode = facts
      }
    } catch is CancellationError {
      // A retiring attachment cannot publish its last read into the next page.
    } catch {
      guard attached, self.page === page, bindingRevision == binding, readRevision == read else { return }
      localCodeProblem = "Could not read local code details"
    }
  }

  func signIn(_ required: SignIn) async {
    guard attached, !acting, signIns.contains(required) else { return }
    let revision = bindingRevision
    let owner = page
    acting = true
    problem = nil
    defer { if revision == bindingRevision { acting = false } }
    do {
      // Approval and provider launch stay with the existing action owner, also used by MCP.
      try await owner.perform(.providerSignIn(provider: required.provider))
      try Task.checkCancellation()
      guard revision == bindingRevision else { return }
      await refresh()
    } catch is CancellationError {
      // Closing the page cancels its pending sign-in task.
    } catch {
      guard revision == bindingRevision else { return }
      problem = "Could not open sign-in"
    }
  }

  /// C19: the existing Profile device owner can draw this projection in its one list/detail.
  func deviceProgress(_ deviceId: String) -> CloudArrivalProgress.Device? {
    model?.devices.first { $0.service.deviceId == deviceId }
  }
}

/// Final cross-platform word fixture. It formats the shared reducer's counters, never recounts files.
enum NativeArrivalWords {
  static let title = "On this Mac"
  static let everywhere = "Everywhere"
  static let info = "Counts and time come from Cloud. Here means checked on this computer. Intentionally absent items stay separate. Devices are managed in Profile."
  static let localCodeInfo = "Repository activity on this Mac. These details do not change Cloud counts, time estimates or whether the required set is complete."

  static func codeProject(_ fact: BackendArrivalCode.Status, model: CloudArrivalProgress.Model) -> String {
    let name = model.labels.projects[fact.key.projectId] ?? ""
    let scalars = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
    let title = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? "Project" : title
  }

  static func code(_ fact: BackendArrivalCode.Status) -> String {
    if let reason = fact.reason {
      switch reason {
      case .notOnThisDevice: return "Not on this Mac"
      case .syncOff: return "Sync is off"
      case .onlyOnThisDevice: return "Only on this Mac"
      case .unlock: return "Waiting · unlock"
      case .source: return "Waiting · source unavailable"
      case .authentication: return "Waiting · repository sign-in"
      case .objects: return "Waiting · repository objects"
      case .disk: return "Waiting · space"
      case .busy: return "Waiting · repository in use"
      case .submodule: return "Waiting · submodule"
      case .transfer: return "Waiting · transfer"
      }
    }
    switch fact.phase {
    case .queued: return fact.direction == .upload ? "Queued for upload" : "Queued for download"
    case .capturing: return "Reading repository"
    case .publishing: return "Uploading repository"
    case .restoring: return "Restoring repository"
    case .available: return fact.publication == nil ? "Checking Cloud receipt" : "Available in Cloud"
    case .restored: return fact.publication == nil ? "Checking restore receipt" : "Restored on this Mac"
    case .waiting: return "Waiting"
    }
  }

  static func counts(_ counts: ArrivalProgressCounts) -> String {
    "\(counts.items.value.formatted(.number.locale(Locale(identifier: "en_US")))) items · \(CloudArrivalProgress.gigabytes(counts.bytes))"
  }

  static func status(_ row: CloudArrivalProgress.Row) -> String {
    if !row.syncEnabled { return "Sync is off" }
    if row.state == .arriving { return row.statusTitle }
    if row.reasons.contains("sync_off") { return "Sync is off" }
    if row.reasons.contains("not_on_this_device") || row.reasons.contains("not_here") { return "Not on this Mac" }
    if row.reasons.contains("only_here") { return "Only on this Mac" }
    if row.state == .waiting {
      if row.reasons.contains("space") { return "Waiting · space" }
      if row.reasons.contains("offline") { return "Waiting · offline" }
      if row.reasons.contains("provider_signin") || row.reasons.contains("sign_in") { return "Waiting · sign-in" }
    }
    return row.statusTitle
  }

  static func summary(_ model: CloudArrivalProgress.Model) -> String {
    guard model.catalogComplete else { return "Checking" }
    let cloud = CloudArrivalProgress.gigabytes(model.totals.bytes)
    let here = CloudArrivalProgress.gigabytes(model.totals.arrivedBytes)
    if model.mode == "onDemand" { return "\(model.title) · \(cloud) in Cloud · \(here) cached" }
    var text = model.totals.bytes.value == 0
      ? "\(model.totals.arrivedItems.value) of \(model.totals.items.value) items here"
      : "\(here.replacingOccurrences(of: " GB", with: "")) of \(cloud) here"
    if model.totals.notHereItems.value > 0 {
      text += " · \(CloudArrivalProgress.gigabytes(model.totals.notHereBytes)) not on this Mac"
    } else if model.state == .arriving, let time = CloudArrivalProgress.minutes(model.totals.etaSeconds), model.totals.etaSeconds != 0 {
      text += " · \(time) left"
    } else if model.state == .waiting || model.state == .checking {
      let stale = model.devices.first { $0.service.deviceId == model.deviceId }?.service.presence?.stale == true
      text += " · " + (stale ? "Offline" : model.title)
    }
    return text
  }

  static func details(_ row: CloudArrivalProgress.Row) -> String {
    var parts = [counts(row.counts), status(row)]
    if let reason = row.reasonTitle { parts.append(reason) }
    if let needed = row.entries.compactMap(\.neededBytes).max() {
      parts.append(CloudArrivalProgress.gigabytes(needed) + " more needed")
    }
    if let time = CloudArrivalProgress.minutes(row.counts.etaSeconds) { parts.append(time + " left") }
    if row.counts.notHereItems.value > 0 { parts.append("\(row.counts.notHereItems.value) items intentionally not on this Mac") }
    return parts.joined(separator: " · ")
  }

  static func device(_ device: CloudArrivalProgress.Device) -> String {
    if device.state == .arriving || device.state == .waiting {
      return device.title + " · " + CloudArrivalProgress.gigabytes(device.service.remainingBytes) + " to go"
    }
    return device.title
  }
}
