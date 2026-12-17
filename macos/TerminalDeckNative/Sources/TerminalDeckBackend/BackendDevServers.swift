import Foundation
import Darwin
import TerminalDeckNativeCore

public protocol BackendDevSessionAccess: Sendable {
    /// This actual opener must preserve the local/device grant and confinement
    /// path. A development command is typed into a real visible shell session.
    func openShell(folder: String, context: NativeRPCContext) async throws -> String
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws
    func output(sessionID: String, context: NativeRPCContext) async throws -> String
    func alive(sessionID: String) async -> Bool
    func processID(sessionID: String) async -> Int32?
}
public extension BackendDevSessionAccess {
    func processID(sessionID: String) async -> Int32? { nil }
}
public struct BackendDevSessionAdapter: BackendDevSessionAccess, Sendable {
    private let manager: BackendPTYManager
    private let open: @Sendable (String, NativeRPCContext) async throws -> String
    private let authorize: @Sendable (String, NativeRPCContext) async throws -> Void
    public init(manager: BackendPTYManager, openShell: @escaping @Sendable (String, NativeRPCContext) async throws -> String,
                authorizeSession: @escaping @Sendable (String, NativeRPCContext) async throws -> Void) {
        self.manager = manager; open = openShell; authorize = authorizeSession
    }
    public func openShell(folder: String, context: NativeRPCContext) async throws -> String { try await open(folder, context) }
    public func type(sessionID: String, text: String, context: NativeRPCContext) async throws { try await authorize(sessionID, context); try manager.write(sessionID, data: text) }
    public func output(sessionID: String, context: NativeRPCContext) async throws -> String { try await authorize(sessionID, context); return manager.scrollback(sessionID) }
    public func alive(sessionID: String) async -> Bool { manager.pidOf(sessionID) != nil }
    public func processID(sessionID: String) async -> Int32? { manager.pidOf(sessionID) }
}

/// dev-server.ts's real state machine: lockfile-selected declared scripts,
/// deduplicated starts, fresh baseline ports, actual loopback readiness and
/// useful failure sessions left intact. No job starts during construction.
/// What the dev-server job needs from port discovery; a test supplies a fake scan.
public protocol BackendDevPortScanning: Sendable {
    func scan(force: Bool) async throws -> [BackendDevPort]
}
extension BackendDevPortScanning {
    public func scan() async throws -> [BackendDevPort] { try await scan(force: false) }
}
extension BackendDevPortDiscovery: BackendDevPortScanning {}

public actor BackendDevServers {
    private let files: BackendFilesystemService
    private let sessions: any BackendDevSessionAccess
    private let ports: any BackendDevPortScanning
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private final class Entry: @unchecked Sendable {
        let id = UUID(); var state: NativeRPCValue; var task: Task<Void, Never>?
        init(_ state: NativeRPCValue) { self.state = state }
    }
    private var entries: [String: Entry] = [:]
    private var starts: [String: Task<NativeRPCValue, any Error>] = [:]
    private var listeners: [UUID: @Sendable (NativeRPCValue) async -> Void] = [:]
    private var logListeners: [UUID: @Sendable (String, String) async -> Void] = [:]
    private var arrivalKeeper: BackendCloudVersionKeeper?
    private var arrivalScope: BackendArrivalB8OwnerScope?
    private var arrivalFile: URL?
    private var arrivalRecords = BackendArrivalB8Records()
    private var arrivalAccount: String?
    private var arrivalBinding = UUID()
    private let arrivalNotices = BackendArrivalB8Notices()
    private enum ArrivalLease: Equatable {
        case legacy(BackendArrivalBackgroundLease)
        case v2(BackendArrivalBackgroundLeaseV2)
    }
    private struct ArrivalRun {
        let identity = UUID()
        let lease: ArrivalLease
        let invocation: BackendArrivalBackgroundInvocation
        var original: ArrivalEntry?
        var binding: UUID?
        var child: (any BackendArrivalB8Child)?
        var fenced = false
    }
    private var arrivalRuns: [String: ArrivalRun] = [:]
    private var arrivalExitTasks: [String: Task<Void, Never>] = [:]
    private var stopped = false
    private var preparation: (@Sendable (String, NativeRPCContext) async throws -> Void)?
    private var userStarted: (@Sendable (String) async -> Void)?
    public init(files: BackendFilesystemService, sessions: any BackendDevSessionAccess, ports: any BackendDevPortScanning,
                now: @escaping @Sendable () -> Date = { Date() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.files = files; self.sessions = sessions; self.ports = ports; self.now = now; self.sleep = sleep
    }
    public func status(folder: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        let key = Self.folderKey(folder)
        if let run = arrivalRuns.values.first(where: { Self.folderKey($0.invocation.cwd) == key }) {
            _ = try await files.authority.authorize(folder, context: context)
            let baseline = Self.state(folder: folder, status: "starting")
            guard let child = run.child, !child.confirmedExited else { return baseline.setting("note", .string("Checking ownership")) }
            let observed = try await ports.scan(force: true)
            if let pid = child.processID, let listening = observed.first(where: { $0.pid == pid || $0.parentPID == pid }) {
                return Self.state(folder: folder, status: "ready").setting("port", .number(Double(listening.port)))
                    .setting("url", .string("http://localhost:\(listening.port)"))
            }
            return baseline
        }
        if let entry = entries[key] {
            if ["starting", "ready"].contains(entry.state["status"].string ?? ""), let id = entry.state["sessionId"].string, !(await sessions.alive(sessionID: id)) {
                let state = try await resting(folder, context: context)
                // TS statusOf decides and sets in one synchronous step. Here the folder read
                // suspends, and the watcher may have recorded the failure meanwhile: a
                // `failed` is a report and must not be overwritten by the idle answer.
                guard Self.stillLive(entry, key: key, sessionID: id, in: entries) else { return entry.state }
                await set(entry, state); return state
            }
            return entry.state
        }
        return try await resting(folder, context: context)
    }
    /// Portable command structure only; package script text and local shell state never leave this runner.
    public func launchArguments(folder: String, context: NativeRPCContext) async throws -> [String] {
        _ = try await files.authority.authorize(folder, context: context)
        let value = try await resting(folder, context: context)
        let arguments = (value["command"].string ?? "").split(separator: " ").map(String.init)
        guard arguments.count == 3, ["npm", "pnpm", "yarn", "bun"].contains(arguments[0]), arguments[1] == "run",
              ["dev", "start", "serve"].contains(arguments[2]) else { throw NativeRPCError.invalidArguments("This project has no supported start command.") }
        return arguments
    }
    public func processID(folder: String, context: NativeRPCContext) async throws -> Int32? {
        _ = try await files.authority.authorize(folder, context: context)
        let value = try await status(folder: folder, context: context)
        guard let id = value["sessionId"].string, await sessions.alive(sessionID: id) else { return nil }
        return await sessions.processID(sessionID: id)
    }
    /// Composition may bind verified restored recipes. Ordinary projects retain their existing start path.
    public func setPreparationHandler(_ prepare: (@Sendable (String, NativeRPCContext) async throws -> Void)?) { preparation = prepare }
    public func start(folder: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        guard !stopped else { throw NativeRPCError(code: "closed", message: "Development services have stopped") }
        let key = Self.folderKey(folder)
        if arrivalRuns.values.contains(where: { Self.folderKey($0.invocation.cwd) == key }) {
            return try await status(folder: folder, context: context)
        }
        if let pending = starts[key] { return try await pending.value }
        let task = Task { try await self.begin(folder: folder, context: context) }
        starts[key] = task
        defer { starts[key] = nil }
        let value = try await task.value
        // Sign in and everything comes (27 Nov): a dev server he started is remembered for his other Macs (row I29).
        if context.ownerID != Self.releasedBackgroundOwner, ["starting", "ready"].contains(value["status"].string ?? ""), let userStarted {
            await userStarted(folder)
        }
        return value
    }
    /// The owner id of a start made by the released background owner (a dev process claimed on this Mac).
    public static let releasedBackgroundOwner = "released-background"
    public func setUserStartHandler(_ handler: (@Sendable (String) async -> Void)?) { userStarted = handler }
    private func begin(folder: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        let state = try await status(folder: folder, context: context)
        if ["starting", "ready"].contains(state["status"].string ?? "") { return state }
        let rest = try await resting(folder, context: context)
        if rest["status"].string == "no-dev-script" { return rest }
        let key = Self.folderKey(folder), entry = Entry(rest)
        entries[key]?.task?.cancel(); entries[key] = entry
        if let preparation {
            await set(entry, rest.setting("status", .string("starting")).setting("note", .string("Preparing project libraries")))
            do { try await preparation(folder, context) }
            catch { await fail(entry, sessionID: nil, message: "The project libraries could not be prepared. No server was started."); return entry.state }
        }
        let before: Set<Int>
        do { before = Set(try await ports.scan(force: true).map(\.port)) }
        catch { await fail(entry, sessionID: nil, message: "This machine could not say which ports are already in use, so nothing was started."); return entry.state }
        try Task.checkCancellation()
        let id: String
        do { id = try await sessions.openShell(folder: folder, context: context) }
        catch { await fail(entry, sessionID: nil, message: (error as? LocalizedError)?.errorDescription ?? "The session could not be opened."); return entry.state }
        let starting = rest.setting("status", .string("starting")).setting("sessionId", .string(id))
        await set(entry, starting)
        entry.task = Task { [weak self] in await self?.run(entry: entry, key: key, sessionID: id, before: before, context: context) }
        return starting
    }
    private func run(entry: Entry, key: String, sessionID: String, before: Set<Int>, context: NativeRPCContext) async {
        do {
            let promptDeadline = now().addingTimeInterval(3)
            while now() < promptDeadline {
                try Task.checkCancellation()
                guard current(entry, key: key) else { return }
                guard await sessions.alive(sessionID: sessionID) else { await fail(entry, sessionID: sessionID, message: "The session ended before the command could be run."); return }
                if !(try await sessions.output(sessionID: sessionID, context: context)).isEmpty { break }
                try await sleep(.milliseconds(50))
            }
            guard current(entry, key: key) else { return }
            guard await sessions.alive(sessionID: sessionID) else { await fail(entry, sessionID: sessionID, message: "The session ended before the command could be run."); return }
            try await sessions.type(sessionID: sessionID, text: (entry.state["command"].string ?? "") + "\r", context: context)
            let deadline = now().addingTimeInterval(90)
            while now() < deadline {
                try await sleep(.milliseconds(750)); try Task.checkCancellation()
                guard current(entry, key: key) else { return }
                let output = try await sessions.output(sessionID: sessionID, context: context)
                let tail = String(output.suffix(16 * 1024))
                if let note = Self.latestLine(tail), note != entry.state["note"].string { await set(entry, entry.state.setting("note", .string(note))) }
                var candidates = Self.portsInOutput(tail).filter { !before.contains($0) }.map { (port: $0, v4: true, v6: true) }
                if let scanned = try? await ports.scan() {
                    for port in scanned where !before.contains(port.port) && !candidates.contains(where: { $0.port == port.port }) {
                        candidates.append((port.port, port.ipv4, port.ipv6))
                    }
                }
                for candidate in candidates {
                    for host in (candidate.v4 ? ["127.0.0.1"] : []) + (candidate.v6 ? ["::1"] : []) {
                        guard current(entry, key: key) else { return }
                        if await BackendDevDialer.dial(port: candidate.port, host: host, timeoutMilliseconds: 1_000) {
                            let ready = Self.state(folder: entry.state["folder"].string ?? key, status: "ready", script: entry.state["script"].string,
                                command: entry.state["command"].string, sessionID: sessionID).setting("port", .number(Double(candidate.port))).setting("url", .string("http://localhost:\(candidate.port)"))
                            await set(entry, ready); return
                        }
                    }
                }
                if !(await sessions.alive(sessionID: sessionID)) {
                    // TS dev-server.ts watch: `${entry.state.command ?? 'The command'} exited without anything listening. …`
                    await fail(entry, sessionID: sessionID, message: (entry.state["command"].string ?? "The command") + " exited without anything listening. Its output is in the session it ran in."); return
                }
            }
            if current(entry, key: key) { await fail(entry, sessionID: sessionID, message: "Nothing accepted a connection within 90 seconds. The command is still running, so its output will say why.") }
        } catch is CancellationError { return }
        catch { if current(entry, key: key) { await fail(entry, sessionID: sessionID, message: "This machine stopped being able to tell whether the dev server came up.") } }
    }
    /// Root forwards real PTY data/exit events here. Logs remain per session;
    /// subscribers are authorized by the integration factory's actual scope.
    public func received(sessionID: String, text: String) async {
        guard entries.values.contains(where: { $0.state["sessionId"].string == sessionID }) else { return }
        for listener in logListeners.values { await listener(sessionID, text) }
    }
    public func noteExit(sessionID: String, context: NativeRPCContext) async {
        for entry in entries.values where entry.state["sessionId"].string == sessionID && ["starting", "ready"].contains(entry.state["status"].string ?? "") {
            entry.task?.cancel()
            let key = Self.folderKey(entry.state["folder"].string ?? "")
            if let state = try? await resting(entry.state["folder"].string ?? "", context: context),
               Self.stillLive(entry, key: key, sessionID: sessionID, in: entries) { await set(entry, state) }
        }
    }
    public func onChange(_ listener: @escaping @Sendable (NativeRPCValue) async -> Void) -> UUID { let id = UUID(); listeners[id] = listener; return id }
    public func onLog(_ listener: @escaping @Sendable (String, String) async -> Void) -> UUID { let id = UUID(); logListeners[id] = listener; return id }
    public func removeListener(_ id: UUID) { listeners[id] = nil; logListeners[id] = nil }
    public func stop() { stopped = true; starts.values.forEach { $0.cancel() }; starts.removeAll(); entries.values.forEach { $0.task?.cancel() }; listeners.removeAll(); logListeners.removeAll() }
    private func current(_ entry: Entry, key: String) -> Bool { !stopped && entries[key]?.id == entry.id }
    /// Still the folder's entry, still starting or ready on that same session.
    private static func stillLive(_ entry: Entry, key: String, sessionID: String, in entries: [String: Entry]) -> Bool {
        entries[key]?.id == entry.id && ["starting", "ready"].contains(entry.state["status"].string ?? "") && entry.state["sessionId"].string == sessionID
    }
    private func set(_ entry: Entry, _ value: NativeRPCValue) async { entry.state = value; arrivalNotices.yield("background"); for listener in listeners.values { await listener(value) } }
    private func fail(_ entry: Entry, sessionID: String?, message: String) async {
        await set(entry, Self.state(folder: entry.state["folder"].string ?? "", status: "failed", script: entry.state["script"].string,
            command: entry.state["command"].string, sessionID: sessionID).setting("message", .string(message)))
    }
    private func resting(_ folder: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        _ = try await files.authority.authorize(folder, context: context)
        let package = try? await files.read(root: folder, relative: "package.json", context: context)
        guard package?["kind"].string == "text", (package?["bytes"].number ?? .infinity) <= 1_024 * 1_024,
              let text = package?["text"].string, let body = try? NativeRPCValue.parseJSON(Data(text.utf8), maximumBytes: 1_024 * 1_024), body["scripts"].fields != nil else { return Self.state(folder: folder, status: "no-dev-script") }
        guard let script = ["dev", "start", "serve"].first(where: { !(body["scripts"][$0].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return Self.state(folder: folder, status: "no-dev-script") }
        var manager = "npm"
        for (file, candidate) in [("pnpm-lock.yaml", "pnpm"), ("yarn.lock", "yarn"), ("bun.lockb", "bun"), ("bun.lock", "bun"), ("package-lock.json", "npm"), ("npm-shrinkwrap.json", "npm")] {
            if (try? await files.authority.resolve(root: folder, relative: file, context: context)) != nil { manager = candidate; break }
        }
        return Self.state(folder: folder, status: "idle", script: script, command: manager + " run " + script)
    }
    private static func state(folder: String, status: String, script: String? = nil, command: String? = nil, sessionID: String? = nil) -> NativeRPCValue {
        var fields: [NativeRPCValue.Field] = [.init("folder", .string(folder)), .init("status", .string(status))]
        if let script { fields.append(.init("script", .string(script))) }; if let command { fields.append(.init("command", .string(command))) }; if let sessionID { fields.append(.init("sessionId", .string(sessionID))) }
        return .object(fields)
    }
    private static func folderKey(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }
    public static func portsInOutput(_ text: String) -> [Int] {
        var found: [Int] = []
        for pattern in [#"https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]|::1?):(\d{1,5})"#, #"\bport\s+(\d{1,5})\b"#] {
            guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { continue }
            for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let range = Range(match.range(at: 1), in: text), let port = Int(text[range]), (1...65_535).contains(port), !found.contains(port) { found.append(port) }
            }
        }
        return found
    }
    public static func latestLine(_ text: String) -> String? {
        let clean = text.replacingOccurrences(of: #"\x1b\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#, with: "", options: .regularExpression).replacingOccurrences(of: "\r", with: "\n")
        return clean.components(separatedBy: "\n").reversed().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }.map { String($0.prefix(200)) }
    }
}


extension BackendDevServers {
  /// G80. This is the same reservation checked by ordinary starts and legacy Arrival.
  /// Renewal/release belong to G30's one coordinator; this owner never reconstructs
  /// a lease from a version identifier or releases a claim on a parent-exit hint.
  public func arrivalLaunchV2(_ invocation: BackendArrivalBackgroundInvocation,
    lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit,
    account: String, fence: BackendArrivalW6Background.Fence,
    currentInvocation: @Sendable () async throws -> BackendArrivalBackgroundInvocation,
    required: @Sendable () throws -> Bool,
    spawn: @Sendable (BackendArrivalBackgroundInvocation, String,
      BackendArrivalBackgroundLeaseV2, any BackendArrivalBackgroundLaunchPermit) throws -> any BackendArrivalB8Child) async throws -> BackendArrivalBackgroundStart {
    try BackendDevProcessExecutor.arrivalValidate(lease, invocation: invocation)
    try await fence.check()
    guard !stopped, let scope = arrivalScope, account == arrivalAccount, scope.subject == account,
      scope.device == lease.deviceId, scope.fence.account === fence.account else {
      throw CancellationError()
    }
    let binding = arrivalBinding
    try await scope.fence.check()
    guard arrivalBinding == binding else { throw BackendArrivalB8Failure.changed }
    guard let original = arrivalRecords.active["background:" + lease.itemId], original.removed == nil,
      arrivalRecords.disposition(original) == .required else { throw BackendArrivalB8Failure.changed }
    try Self.arrivalDevOriginal(original, lease: lease, invocation: invocation)
    if let run = arrivalRuns[lease.itemId] {
      guard run.lease == .v2(lease), run.invocation == invocation, run.original == original else {
        throw BackendArrivalB8Failure.busy
      }
      guard !run.fenced, let child = run.child, !child.confirmedExited else {
        throw BackendArrivalB8Failure.unconfirmedStart
      }
      guard try await currentInvocation() == invocation else { throw BackendArrivalB8Failure.changed }
      try await fence.check()
      return try scope.fence.withMutation {
        try arrivalV2Check(lease, identity: run.identity, original: original, account: account,
          fence: fence, required: required)
        // A historical .started response is not new execution authority.
        return try permit.withLaunch {
          guard !child.confirmedExited else { throw BackendArrivalB8Failure.unconfirmedStart }
          return .started(runId: child.runId)
        }
      }
    }
    let key = Self.folderKey(invocation.cwd)
    guard starts[key] == nil else { throw BackendArrivalB8Failure.busy }
    guard !arrivalRuns.values.contains(where: { Self.folderKey($0.invocation.cwd) == key }) else {
      throw BackendArrivalB8Failure.busy
    }
    if let entry = entries[key], ["starting", "ready"].contains(entry.state["status"].string ?? "") {
      throw BackendArrivalB8Failure.busy
    }
    let run = ArrivalRun(lease: .v2(lease), invocation: invocation, original: original,
      binding: binding, child: nil)
    arrivalRuns[lease.itemId] = run
    var attempted = false
    do {
      try permit.withLaunch {}
      guard try await currentInvocation() == invocation else { throw BackendArrivalB8Failure.changed }
      let occupied = Set(try await ports.scan(force: true).map(\.port))
      // Resolve again after the port await; neither snapshot can authorize a spawn alone.
      guard try await currentInvocation() == invocation else { throw BackendArrivalB8Failure.changed }
      try await fence.check()
      try Task.checkCancellation()
      return try scope.fence.withMutation {
        try arrivalV2Check(lease, identity: run.identity, original: original, account: account,
          fence: fence, required: required)
        guard !invocation.ports.contains(where: occupied.contains),
          FileManager.default.isExecutableFile(atPath: invocation.executable) else {
          arrivalRuns[lease.itemId] = nil
          return .notStarted
        }
        // G31 consumes the SAME permit immediately around the synchronous physical
        // boundary. Do not enter it here and recursively enter it in that callback.
        attempted = true
        let child = try spawn(invocation, lease.leaseId, lease, permit)
        arrivalRuns[lease.itemId]?.child = child
        guard child.runId == lease.leaseId else { throw BackendArrivalB8Failure.unconfirmedStart }
        child.onExit { [weak self] in
          Task { await self?.arrivalV2ExitNotice(lease, identity: run.identity) }
        }
        arrivalNotices.yield("background")
        guard !child.confirmedExited else { throw BackendArrivalB8Failure.unconfirmedStart }
        return .started(runId: child.runId)
      }
    } catch {
      // The real G31 refusal is explicitly before spawn. A generic throw may be
      // a lost spawn acknowledgement, so it keeps this exact folder/item reserved.
      if !attempted || error is BackendDevProcessExecutor.ArrivalSpawnUnavailable {
        if arrivalRuns[lease.itemId]?.identity == run.identity { arrivalRuns[lease.itemId] = nil }
        return .notStarted
      }
      throw error
    }
  }

  private func arrivalV2Check(_ lease: BackendArrivalBackgroundLeaseV2, identity: UUID,
    original: ArrivalEntry, account: String, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool) throws {
    guard !stopped, account == arrivalAccount, arrivalScope?.subject == account,
      arrivalScope?.device == lease.deviceId, arrivalScope?.fence.account === fence.account,
      try arrivalScope?.required("background") == true, try required(),
      arrivalRecords.active["background:" + lease.itemId] == original,
      arrivalRecords.disposition(original) == .required,
      let run = arrivalRuns[lease.itemId], run.identity == identity,
      run.binding == arrivalBinding, run.lease == .v2(lease), !run.fenced else { throw BackendArrivalB8Failure.changed }
  }

  private static func arrivalDevOriginal(_ original: ArrivalEntry,
    lease: BackendArrivalBackgroundLeaseV2, invocation: BackendArrivalBackgroundInvocation) throws {
    try original.validate()
    let definition = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self,
      from: CloudWire.canonical(original.payload))
    try definition.validate()
    // Q4: an admitted arbitrary command is not a registered dev recipe.
    guard definition.platform == "macos", definition.itemId == lease.itemId,
      definition.cwd.anchor == .project, let root = definition.cwd.rootId,
      definition.cwd.projectId != nil, definition.itemId == "dev-" + root,
      definition.cwd.segments.isEmpty, definition.env.isEmpty, definition.schedule == nil,
      ["npm", "pnpm", "yarn", "bun"].contains(definition.program.toolId),
      definition.args.count == 2, definition.args.first == .literal("run"),
      ["dev", "start", "serve"].contains(where: { definition.args.last == .literal($0) }),
      invocation.arguments.map({ PortableArg.literal($0) }) == definition.args,
      invocation.environment.isEmpty, invocation.ports == definition.ports,
      original.kind == "background", original.recordId == lease.itemId,
      original.rawSha256 == lease.definitionHash,
      BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition)) == lease.definitionHash else {
      throw BackendArrivalB8Failure.changed
    }
  }

  private func arrivalV2ExitNotice(_ lease: BackendArrivalBackgroundLeaseV2, identity: UUID) {
    guard let run = arrivalRuns[lease.itemId], run.identity == identity, run.lease == .v2(lease),
      run.child?.confirmedExited == true else { return }
    // Keep the child until the common coordinator asks for confirmation. No
    // request UUID/generation is available here and no second release is invented.
    arrivalRuns[lease.itemId]?.fenced = true
    arrivalNotices.yield("background")
  }

  /// G31. This remains callable after attachment/account revocation. Only the exact
  /// retained child may prove exit; a PID lookup or a parent-exit callback cannot.
  public func arrivalFenceAndConfirmExit(lease: BackendArrivalBackgroundLeaseV2) async throws {
    guard let run = arrivalRuns[lease.itemId] else { return }
    guard run.lease == .v2(lease) else { throw BackendArrivalB8Failure.changed }
    arrivalRuns[lease.itemId]?.fenced = true
    guard let child = run.child else { throw BackendArrivalB8Failure.unconfirmedStart }
    if let owned = child as? any BackendArrivalB8FencedChild {
      try await owned.fenceAndConfirmExit()
      guard arrivalRuns[lease.itemId]?.identity == run.identity else { throw BackendArrivalB8Failure.changed }
    }
    guard child.confirmedExited else {
      // NativeChild's current API cannot fence an exact surviving descendant group
      // across expiry/wake. Retain custody rather than signal an unverified PID.
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    arrivalRuns[lease.itemId] = nil
    arrivalNotices.yield("background")
  }
}

extension BackendDevServers {
  /// This state belongs to the retained dev lifecycle, not a replacement launch owner.
  private func arrivalB8Attach(account: String, file: URL) throws {
    if arrivalAccount == account, arrivalFile == file { return }
    let records: BackendArrivalB8Records
    if FileManager.default.fileExists(atPath: file.path) {
      records = try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: file))
    } else { records = .init() }
    arrivalRecords = records
    arrivalAccount = account
    arrivalFile = file
  }
  private func arrivalSave(_ records: BackendArrivalB8Records) throws {
    guard let file = arrivalFile else { throw BackendArrivalB8Failure.ownerUnavailable }
    try BackendArrivalB8Keep.retain(records, keeper: arrivalKeeper)
    try BackendAccountFiles.writeAtomic(CloudWire.canonical(records), to: file)
    try BackendCloudBrainMemoryHash.synchronize(file)
    guard try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: file)).active == records.active else {
      throw CloudFailure.checksumMismatch
    }
    arrivalRecords = records
    arrivalNotices.yield("background")
  }
  public func arrivalB8Definitions() throws -> [BackendArrivalBackgroundDefinition] {
    guard !stopped, arrivalAccount != nil, arrivalScope != nil else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try arrivalRecords.active.values.filter { $0.kind == "background" && $0.removed == nil }
      .sorted { $0.recordId < $1.recordId }.map {
        try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: CloudWire.canonical($0.payload))
      }
  }
  public func arrivalB8Revision(_ record: BackendArrivalDefinitionSource.Record) throws -> BackendArrivalDefinitionSource.Revision {
    try arrivalRecords.revision(record)
  }
  public func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @Sendable () throws -> Bool) throws -> ArrivalPlacementReceipt {
    let definition = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: CloudWire.canonical(entry.payload))
    try definition.validate()
    guard entry.kind == "background", entry.recordId == definition.itemId else { throw ArrivalFailure.invalidWire }
    guard definition.cwd.anchor == .project, let root = definition.cwd.rootId,
      definition.itemId == "dev-" + root, definition.cwd.segments.isEmpty,
      ["npm", "pnpm", "yarn", "bun"].contains(definition.program.toolId), definition.args.count == 2,
      definition.args.first == .literal("run"), ["dev", "start", "serve"].contains(where: { definition.args.last == .literal($0) }),
      definition.env.isEmpty, definition.schedule == nil else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try fence.withMutation {
      guard !stopped, arrivalScope?.fence.account === fence.account, try required(), arrivalRecords.disposition(entry) == .required else { throw BackendArrivalB8Failure.changed }
      guard arrivalRuns[entry.recordId] == nil else { throw BackendArrivalB8Failure.busy }
      var next = arrivalRecords
      let won = try next.adopt(entry)
      try arrivalSave(next)
      guard won else { throw BackendArrivalB8Failure.changed }
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
  }
  public func arrivalB8Admit(_ definition: BackendArrivalBackgroundDefinition, device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence) throws -> ArrivalEntry {
    try definition.validate()
    return try fence.withMutation {
      guard !stopped, arrivalScope?.fence.account === fence.account else { throw CancellationError() }
      var next = arrivalRecords
      let entry = try next.admit(kind: "background", id: definition.itemId,
        value: BackendArrivalB8Records.payload(definition), device: device, epoch: epoch, at: CloudSyncBytes.now(),
        original: BackendArrivalB8Keep.original(arrivalKeeper, kind: "background", id: definition.itemId,
          payload: BackendArrivalB8Records.payload(definition)))
      if next.active != arrivalRecords.active { try arrivalSave(next) }
      return entry
    }
  }
  public func arrivalB8Launch(_ invocation: BackendArrivalBackgroundInvocation,
    lease: BackendArrivalBackgroundLease, account: String, fence: BackendArrivalW6Background.Fence,
    claims: any BackendArrivalBackgroundLeasePort,
    currentInvocation: @Sendable () async throws -> BackendArrivalBackgroundInvocation,
    required: @Sendable () throws -> Bool,
    spawn: @Sendable (BackendArrivalBackgroundInvocation, String) throws -> any BackendArrivalB8Child) async throws -> BackendArrivalBackgroundStart {
    try await fence.check()
    guard account == arrivalAccount else { throw CancellationError() }
    guard !stopped else { throw CancellationError() }
    guard arrivalScope != nil else { throw BackendArrivalB8Failure.ownerUnavailable }
    if let existing = arrivalRuns[lease.itemId] {
      guard existing.lease == .legacy(lease), existing.invocation == invocation else { throw BackendArrivalB8Failure.busy }
      if let child = existing.child {
        if child.confirmedExited { arrivalB8Exited(lease, claims: claims); throw BackendArrivalB8Failure.unconfirmedStart }
        return .started(runId: child.runId)
      }
      throw BackendArrivalB8Failure.unconfirmedStart
    }
    guard let definition = arrivalRecords.active["background:" + lease.itemId], definition.removed == nil,
      definition.rawSha256 == lease.definitionHash, definition.versionId == lease.requestId,
      starts[Self.folderKey(invocation.cwd)] == nil else { throw BackendArrivalB8Failure.changed }
    let key = Self.folderKey(invocation.cwd)
    guard !arrivalRuns.values.contains(where: { Self.folderKey($0.invocation.cwd) == key }) else {
      throw BackendArrivalB8Failure.busy
    }
    if let entry = entries[key], ["starting", "ready"].contains(entry.state["status"].string ?? "") {
      throw BackendArrivalB8Failure.busy
    }
    // Reserve before any await. Ordinary dev starts check this SAME owner table.
    arrivalRuns[lease.itemId] = ArrivalRun(lease: .legacy(lease), invocation: invocation, child: nil)
    var attemptedSpawn = false
    do {
      guard try await claims.isCurrent(lease), try await currentInvocation() == invocation else {
        arrivalRuns[lease.itemId] = nil
        return .notStarted
      }
      let occupied = Set(try await ports.scan(force: true).map(\.port))
      guard try await claims.isCurrent(lease) else {
        arrivalRuns[lease.itemId] = nil
        return .notStarted
      }
      try await fence.check()
      return try fence.withMutation {
        guard !stopped, account == arrivalAccount, try required(), arrivalRecords.active["background:" + lease.itemId] == definition,
          arrivalRecords.disposition(definition) == .required,
          arrivalRuns[lease.itemId]?.lease == .legacy(lease) else { throw BackendArrivalB8Failure.changed }
        guard !invocation.ports.contains(where: occupied.contains),
          FileManager.default.isExecutableFile(atPath: invocation.executable) else {
          arrivalRuns[lease.itemId] = nil
          return .notStarted
        }
        // The process primitive rechecks ports at this synchronous spawn point too.
        attemptedSpawn = true
        let child = try spawn(invocation, lease.leaseId)
        arrivalRuns[lease.itemId]?.child = child
        child.onExit { [weak self] in
          Task { await self?.arrivalB8Exited(lease, claims: claims) }
        }
        return .started(runId: child.runId)
      }
    } catch {
      // Before spawn, absence is known. After a throwing spawn it is uncertain: retain the reservation.
      if !attemptedSpawn, arrivalRuns[lease.itemId]?.lease == .legacy(lease) {
        arrivalRuns[lease.itemId] = nil
        return .notStarted
      }
      throw error
    }
  }
  private func arrivalB8Exited(_ lease: BackendArrivalBackgroundLease,
    claims: any BackendArrivalBackgroundLeasePort) {
    guard let run = arrivalRuns[lease.itemId], run.lease == .legacy(lease), run.child?.confirmedExited == true,
      arrivalExitTasks[lease.leaseId] == nil else { return }
    arrivalExitTasks[lease.leaseId] = Task { [weak self] in
      do {
        try await claims.release(lease)
        await self?.arrivalB8Released(lease)
      } catch {
        // The exact exited claim remains retained and visible; detach is never permission to release it.
        await self?.arrivalB8ReleaseFailed(lease)
      }
    }
  }
  private func arrivalB8Released(_ lease: BackendArrivalBackgroundLease) {
    if arrivalRuns[lease.itemId]?.lease == .legacy(lease) { arrivalRuns[lease.itemId] = nil }
    arrivalExitTasks[lease.leaseId] = nil
    arrivalNotices.yield("background")
  }
  private func arrivalB8ReleaseFailed(_ lease: BackendArrivalBackgroundLease) {
    arrivalExitTasks[lease.leaseId] = nil
    arrivalNotices.yield("background")
  }
  public func arrivalB8Changes() -> AsyncStream<String> { arrivalNotices.stream() }
  public func arrivalB8Contents(deviceNames: [String: String] = [:], projectNames: [String: String] = [:]) -> [BackendCloudContents.Item] { arrivalRecords.contents(deviceNames: deviceNames, projectNames: projectNames) }
  public func arrivalB8Open(_ id: String, version: String?) throws -> Data? {
    try arrivalRecords.original(id, version: version).map { try CloudWire.canonical($0.payload) }
  }
  public func arrivalB8Mark(_ entry: ArrivalEntry) -> CloudDeleteMark? { arrivalRecords.marks[BackendArrivalB8Records.key(entry)] }
  public func arrivalB8OwnedRuns() -> Int { arrivalRuns.count }
  /// Detach removes observations at the adapter. This owner deliberately keeps every running/uncertain child.
}


extension BackendDevServers: BackendArrivalB8DeleteOwner {
  public func arrivalB8Bind(_ scope: BackendArrivalB8OwnerScope, file: URL) throws {
    try scope.fence.withMutation {
      arrivalBinding = UUID()
      arrivalScope = nil
      try arrivalB8Attach(account: scope.subject, file: file)
      arrivalKeeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
        _ = try arrivalKeeper?.database()
      arrivalScope = scope
    }
  }
  private func arrivalB8Perform(_ action: BackendArrivalW8Delete.OwnerAction) throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    var next = arrivalRecords
    let answer: BackendArrivalW8Delete.OwnerAnswer
    if case .useVersion(let id, let version) = action {
      _ = try next.selectVersion(id, version: version, device: scope.device, epoch: scope.epoch)
      answer = .done
    } else { answer = try next.perform(action, device: scope.device, epoch: scope.epoch) }
    switch action {
    case .notHere, .binGroups, .pending: return answer
    default: try arrivalSave(next)
    }
    return answer
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try scope.withMutation(lease, kind: "background") { try arrivalB8Perform(action) }
  }
  func arrivalB8Legacy(_ action: BackendArrivalW8Delete.OwnerAction) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try scope.fence.withMutation { try arrivalB8Perform(action) }
  }
  func arrivalB8Current(_ items: [CloudDeleteItem]) async throws -> [ArrivalEntry] {
    try items.map { item in
      guard let entry = arrivalRecords.active[item.id] else { throw BackendArrivalB8Failure.changed }
      return entry
    }
  }
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    entry.kind == "background" && !entry.recordId.hasPrefix("routine-") ? BackendArrivalB8Records.item(entry) : nil
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    guard let scope = arrivalScope else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try scope.withMutation(lease, kind: "background") { arrivalRecords.marks[BackendArrivalB8Records.key(entry)] }
  }
  public func arrivalB8Use(_ id: String, version: String, fence: BackendArrivalW6Background.Fence) async throws {
    guard arrivalScope?.fence.account === fence.account else { throw CancellationError() }
    _ = try fence.withMutation { try arrivalB8Perform(.useVersion(id, version)) }
  }
}

extension BackendDevServers {
  /// Only declared scripts of registered roots. A session's cwd is never discovery authority.
  public func arrivalB8CaptureRecipes(_ known: BackendArrivalDiscovery.KnownProjects, paths: BackendArrivalPaths,
    context: NativeRPCContext, scope: BackendArrivalB8OwnerScope) async throws {
    for location in known.locations {
      try await scope.fence.check()
      let status = try await resting(location.path, context: context)
      if status["status"].string == "no-dev-script" {
        if arrivalRecords.active["background:dev-" + location.rootId] != nil { throw BackendArrivalB8Failure.ownerUnavailable }
        continue
      }
      let argv = try await launchArguments(folder: location.path, context: context)
      guard let manager = argv.first,
        let project = known.records.first(where: { $0.projectId == location.projectId }) else {
        throw BackendArrivalB8Failure.incompleteInventory
      }
      let definition = try BackendArrivalBackground.capture(itemId: "dev-" + location.rootId,
        name: project.name, platform: "macos", program: ToolRef(toolId: manager),
        args: argv.dropFirst().map { .literal($0) }, localCwd: location.path, paths: paths)
      _ = try arrivalB8Admit(definition, device: scope.device, epoch: scope.epoch, fence: scope.fence)
    }
  }
}

extension BackendDevServers {
  public func arrivalB8DrainExits() async {
    let tasks = Array(arrivalExitTasks.values)
    for task in tasks { await task.value }
  }
}

extension BackendDevServers {
  public func arrivalB8ReadDefinitions(paths: BackendArrivalPaths, projects: Set<String>?, folders: [String]?) throws -> [BackendArrivalBackgroundDefinition] {
    try arrivalB8Definitions().filter { definition in
      if let projects, definition.cwd.projectId.map(projects.contains) != true { return false }
      if let folders {
        let path = try paths.project(definition.cwd)
        if !folders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
      }
      return true
    }
  }
}

extension BackendDevServers {
  public func arrivalB8Catalog(_ index: ArrivalVerifiedIndex, fence: BackendArrivalW6Background.Fence) throws {
      guard arrivalScope?.fence.account === fence.account, let subject = arrivalScope?.subject else { throw CancellationError() }
      try fence.withMutation {
        try BackendArrivalB8Keep.rememberVerified(index, keeper: arrivalKeeper, subject: subject,
          accepts: { entry in entry.kind == "background" && !entry.recordId.hasPrefix("routine-") })
      }
  }
}
