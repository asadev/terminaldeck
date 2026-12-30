import Foundation
import TerminalDeckNativeCore

/// The command line of a commands.run start. Set only in-process: a decoded value is always empty, so a window, a
/// phone or saved input can never bring a command of its own.
public struct BackendCommandLine: Codable, Equatable, Sendable {
    public let line: String?
    /// Its row's name from the start: a rename a moment later makes the session host skip output on the way to the app.
    public let title: String?
    init(_ line: String, title: String? = nil) { self.line = line; self.title = title }
    public init(from decoder: any Decoder) throws { line = nil; title = nil }
    public func encode(to encoder: any Encoder) throws { var container = encoder.singleValueContainer(); try container.encodeNil() }

    /// The person's shell as a login shell with this one command; its exit code is the command's own. PATH is the one
    /// their terminals have (also what only their interactive files add). No pager: nobody is there to turn the page.
    static func launch(shell: String, line: String, path: String) -> (command: String, arguments: [String]) {
        let known = ["zsh", "bash", "sh", "ksh", "dash", "fish"].contains(URL(fileURLWithPath: shell).lastPathComponent)
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return (known ? shell : "/bin/zsh", ["-l", "-c", "export PATH=" + quoted + " PAGER=cat GIT_PAGER=cat\n" + line])
    }
}

/// Who started a command and that it is one: carried as the session's own tab key, which every session host keeps with
/// the session. So a command that outlives an app update is recognised again without a file of ours.
public struct BackendCommandKey: Equatable, Sendable {
    static let prefix = "command~"
    public let owner: String
    public let value: String
    init(owner: String) { self.owner = owner; value = Self.prefix + owner + "~" + UUID().uuidString.lowercased() }
    public init?(_ tabKey: String?) {
        guard let tabKey, tabKey.hasPrefix(Self.prefix), let end = tabKey.lastIndex(of: "~") else { return nil }
        let start = tabKey.index(tabKey.startIndex, offsetBy: Self.prefix.count)
        guard start < end else { return nil }
        owner = String(tabKey[start..<end]); value = tabKey
    }
    public static func isCommand(_ tabKey: String?) -> Bool { BackendCommandKey(tabKey) != nil }
    /// One name for each caller: its key, its session, or Hoot and this Mac's window.
    static func owner(_ caller: BackendDeckCoreSecurityCaller) -> String {
        switch caller.kind {
        case .key: "key:" + (caller.keyID ?? "")
        case .session: "session:" + (caller.sessionID ?? "")
        case .remote: "device:" + (caller.deviceID ?? "")
        case .local: "hoot"
        }
    }
    /// The name the event news use for the key that started a session.
    var starter: String { owner.hasPrefix("key:") ? owner : "copilot" }
}

/// What the keeper of a session still holds of its output, and how far it goes. The numbers are the ones every piece of
/// output carries (`BackendTerminalNumbering`), so an older session host needs nothing new.
public struct BackendKeptOutput: Sendable {
    /// A session host lets go of the oldest output beyond 4,000 pieces or 16 MB.
    static let keptPieces: UInt64 = 4_000, keptBytes = 16_000_000
    public let text: String
    /// The number of the last piece in `text`.
    public let through: UInt64
    /// A number from before the session started, when known.
    public let since: UInt64?
    /// How often the stream to this app may have skipped output so far (a new snapshot, a new connection).
    public let cuts: Int
    public init(text: String, through: UInt64, since: UInt64? = nil, cuts: Int = 0) {
        self.text = text; self.through = through; self.since = since; self.cuts = cuts
    }
    /// Too few pieces and bytes for anything to have been let go.
    var surelyWhole: Bool {
        let size = text.utf8.count
        if UInt64(size) <= Self.keptPieces { return true }
        guard let since, through >= since else { return false }
        return through - since < Self.keptPieces && size < Self.keptBytes
    }
}

/// One command: its output so far and how it ended.
final class BackendCommandRun: @unchecked Sendable {
    enum End: Equatable, Sendable { case exited(Int), stopped, hostLost }
    struct State: Sendable { var id: String; var end: End?; var seconds: Double; var output: BackendCommandOutput; var doubts: Set<Doubt> }
    /// Why its output may not be whole; each is said in the answer.
    enum Doubt: String, CaseIterable, Sendable {
        case anew = "The app was started anew while this ran; the earliest output may be missing."
        case start = "The earliest output may be missing: it was more than the session host keeps."
        case hole = "The connection to the session host was interrupted while this ran: some output is missing where the output says so."
        case perhaps = "The connection to the session host was interrupted while this ran: some output may be missing."
        case unasked = "The session host could not be asked for the whole output at the end; some may be missing."
    }
    static let holeLine = "[some output is missing here; what follows is what the session host still held and may repeat lines from above]"
    let key: BackendCommandKey, folder: String, title: String, startedAt: Date
    private let lock = NSLock()
    private var identity = ""
    private var output = BackendCommandOutput()
    private var doubts: Set<Doubt> = []
    /// Bytes as they came, before they were cleaned; the first of them; and the number up to which all is in `output`.
    private var raw = 0, opening: [UInt8] = [], through: UInt64 = 0, cuts = 0
    /// While the session host is asked: what arrives meanwhile, with its numbers.
    private var reading = 0, held: [(number: UInt64, text: String)] = []
    private var ending = false
    private var ended: End?
    private var finishedAt: Date?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var over: Set<UUID> = []
    private var open = false, announced = false, closing = false

    init(key: BackendCommandKey, folder: String, title: String, startedAt: Date) {
        self.key = key; self.folder = folder; self.title = title; self.startedAt = startedAt
    }
    var id: String { lock.withLock { identity } }
    var end: End? { lock.withLock { ended } }
    var endedAt: Date? { lock.withLock { finishedAt } }
    func bind(_ id: String) { lock.withLock { identity = id } }
    func state(at now: Date) -> State {
        lock.withLock { .init(id: identity, end: ended, seconds: (finishedAt ?? now).timeIntervalSince(startedAt), output: output, doubts: doubts) }
    }
    func take(_ text: String, number: UInt64) {
        lock.withLock {
            guard ended == nil, number > through else { return }
            if reading > 0 { held.append((number, text)) }
            add(text)
        }
    }
    private func add(_ text: String) {
        output.append(text); raw += text.utf8.count
        if opening.count < 256 { opening += text.utf8.prefix(256 - opening.count) }
    }
    /// Asks the session host what it holds and makes the output whole with it: the stream to the app can skip pieces (a
    /// rename, a new connection), the host's own copy never does. `last`: the command has ended and all has arrived.
    /// `anew`: found again after the app started anew.
    func compare(anew: Bool = false, last: Bool = false, with read: () -> BackendKeptOutput?) {
        lock.withLock { reading += 1 }
        let kept = read()
        defer { lock.withLock { reading -= 1; if reading == 0 { held.removeAll() } } }
        guard let kept else {
            if last || anew { lock.withLock { if ended == nil { doubts.insert(.unasked) } } }
            return
        }
        let size = kept.text.utf8.count
        let (whole, had, cutsBefore) = lock.withLock { () -> (Bool, Int, Int) in
            (kept.surelyWhole || (opening.count >= 64 && kept.text.utf8.starts(with: opening)),
             raw - held.reduce(0) { $0 + ($1.number > kept.through ? $1.text.utf8.count : 0) }, cuts)
        }
        if whole, size <= had { lock.withLock { cuts = max(cuts, kept.cuts) }; return }
        // The host has let go of its beginning: what the stream brought is more, unless it was cut.
        if !whole, !anew, had > 0, !last || kept.cuts <= cutsBefore { return }
        var fresh = BackendCommandOutput(); fresh.append(kept.text)
        lock.withLock {
            guard ended == nil, kept.through >= through else { return }
            cuts = max(cuts, kept.cuts)
            if !whole, !anew, had > 0 {
                if !output.endsLike(fresh) {
                    // Both are kept: the beginning from the stream, the end from the host.
                    doubts.insert(.hole); through = kept.through; raw += size
                    output.finish(); output.append("\n" + Self.holeLine + "\n"); output.append(kept.text)
                    return
                }
                if size <= had { doubts.insert(.perhaps); return }
            }
            if !whole { doubts.insert(anew ? .anew : .start) }
            output = fresh; raw = size; through = kept.through; opening = Array(kept.text.utf8.prefix(256))
            for piece in held where piece.number > through { add(piece.text) }
        }
    }
    /// True once: its process ended and nobody has told it yet. Its last output is still fetched.
    func claimEnd() -> Bool { lock.withLock { if ending || ended != nil { return false }; ending = true; return true } }
    var isEnding: Bool { lock.withLock { ending } }
    func finish(_ end: End, at now: Date) {
        let waiting: [CheckedContinuation<Void, Never>] = lock.withLock {
            // The first word counts: a stopped command's process still reports its own end afterwards.
            guard ended == nil else { return [] }
            ended = end; finishedAt = now; output.finish()
            defer { waiters.removeAll() }
            return Array(waiters.values)
        }
        for waiter in waiting { waiter.resume() }
    }
    /// Until it ended, the time is over, or the caller went away. The command goes on in the last two.
    func wait(seconds: Double) async {
        guard seconds > 0, end == nil else { return }
        let token = UUID()
        let timer = Task { if (try? await Task.sleep(for: .seconds(seconds))) != nil { self.release(token) } }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let already = lock.withLock { () -> Bool in
                    guard ended == nil, !over.contains(token) else { return true }
                    waiters[token] = continuation; return false
                }
                if already { continuation.resume() }
            }
        } onCancel: { self.release(token) }
        timer.cancel()
        _ = lock.withLock { over.remove(token) }
    }
    private func release(_ token: UUID) {
        lock.withLock { () -> CheckedContinuation<Void, Never>? in over.insert(token); return waiters.removeValue(forKey: token) }?.resume()
    }
    /// The caller was told it is still running, so its end is news.
    func announce() { lock.withLock { announced = true } }
    func opened() { lock.withLock { open = true } }
    /// True exactly once: the row is there and the command ended by itself. The flag says its end is still being told.
    func claimClose() -> (Bool, told: Bool) {
        lock.withLock {
            guard open, !closing, let ended, ended != .stopped else { return (false, false) }
            closing = true; return (true, announced)
        }
    }
}

/// Every command of commands.run on this Mac: the running ones, and the ended ones that can still be read.
public final class BackendCommandRuns: @unchecked Sendable {
    /// The session owners it works through; a test supplies its own.
    public struct Host: Sendable {
        public var start: @Sendable (_ input: BackendCreateSessionInput, _ title: String, _ exposed: @escaping @Sendable (String) -> Void) async throws -> BackendSessionMeta
        public var close: @Sendable (_ id: String) async -> Void
        public var sessions: @Sendable () -> [BackendSessionMeta]
        /// What the session's keeper holds of its output; nil when it cannot be asked. It may wait for the session host.
        public var kept: @Sendable (_ id: String) -> BackendKeptOutput?
        /// Every event with its number.
        public var observe: @Sendable (_ event: @escaping @Sendable (BackendSessionEvent, UInt64) -> Void) -> NativeRPCSubscription
        public var noteStarter: @Sendable (_ id: String, _ starter: String) -> Void
        public init(start: @escaping @Sendable (BackendCreateSessionInput, String, @escaping @Sendable (String) -> Void) async throws -> BackendSessionMeta,
                    close: @escaping @Sendable (String) async -> Void, sessions: @escaping @Sendable () -> [BackendSessionMeta],
                    kept: @escaping @Sendable (String) -> BackendKeptOutput?,
                    observe: @escaping @Sendable (@escaping @Sendable (BackendSessionEvent, UInt64) -> Void) -> NativeRPCSubscription,
                    noteStarter: @escaping @Sendable (String, String) -> Void) {
            self.start = start; self.close = close; self.sessions = sessions; self.kept = kept
            self.observe = observe; self.noteStarter = noteStarter
        }
    }
    public static let mostRunning = 6, keptEnded = 20, keptSeconds = 3_600.0
    private let host: Host
    private let now: @Sendable () -> Date
    private let closeAfter: Double
    private let lock = NSLock()
    private var runs: [BackendCommandRun] = []
    private var subscription: NativeRPCSubscription?

    public init(host: Host, now: @escaping @Sendable () -> Date = { Date() }, closeAfterSeconds: Double = 2) {
        self.host = host; self.now = now; closeAfter = closeAfterSeconds
        subscription = host.observe { [weak self] event, number in self?.took(event, number) }
    }

    /// The session host sends these in order; nothing here waits for anything.
    private func took(_ event: BackendSessionEvent, _ number: UInt64) {
        switch event {
        case .data(let id, let text): run(id)?.take(text, number: number)
        case .exit(let id, let code):
            guard let run = run(id) else { Task { await self.findAgain() }; return }
            conclude(run, code: code)
        case .removed(let id, _):
            // Closed by hand while the last output of a command that ended by itself is fetched: it keeps its exit code.
            if let run = run(id), !run.isEnding { run.finish(.stopped, at: now()) }
        case .status: break
        }
    }
    /// The process ended: its whole output is fetched before the end is told and before its row leaves.
    private func conclude(_ run: BackendCommandRun, code: Int) {
        guard run.claimEnd() else { return }
        guard code >= 0 else { run.finish(.hostLost, at: now()); settle(run); return }
        let at = now(), id = run.id
        Task { [host] in
            run.compare(last: true) { host.kept(id) }
            run.finish(.exited(code), at: at); self.settle(run)
        }
    }
    /// Before an answer about a running command.
    func refresh(_ run: BackendCommandRun) {
        guard run.end == nil, !run.isEnding, !run.id.isEmpty else { return }
        let id = run.id
        run.compare { host.kept(id) }
    }
    private func run(_ id: String) -> BackendCommandRun? { lock.withLock { runs.first { $0.id == id } } }

    /// Its row leaves the side panel; the short wait lets the news of its end read the row's name.
    private func settle(_ run: BackendCommandRun) {
        let (close, told) = run.claimClose()
        guard close else { return }
        let id = run.id, wait = told ? closeAfter : 0
        Task { [host] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            await host.close(id)
        }
    }

    /// Commands that went on in the session host while the app was closed or updated: known again, and the ended ones
    /// leave the side panel. Called once the kept sessions are back.
    public func findAgain() async {
        for meta in host.sessions() {
            guard let key = BackendCommandKey(meta.tabKey), run(meta.id) == nil else { continue }
            let found = BackendCommandRun(key: key, folder: meta.cwd, title: meta.title, startedAt: Date(timeIntervalSince1970: meta.createdAt / 1000))
            found.bind(meta.id)
            let mine = lock.withLock { () -> Bool in
                guard !runs.contains(where: { $0.id == meta.id || $0.key == key }) else { return false }
                runs.append(found); return true
            }
            guard mine else { continue }
            host.noteStarter(meta.id, key.starter)
            found.compare(anew: true) { host.kept(meta.id) }
            found.announce(); found.opened(); settle(found)
            // Asked again: it may have ended between the list and the entry above.
            if let code = host.sessions().first(where: { $0.id == meta.id })?.exitCode {
                conclude(found, code: code)
            }
        }
    }

    private func prune() {
        let limit = now().addingTimeInterval(-Self.keptSeconds)
        lock.withLock {
            var newer: [String: Int] = [:]
            let old = runs.filter { $0.endedAt != nil }.sorted { $0.endedAt! > $1.endedAt! }.filter { run in
                newer[run.key.owner, default: 0] += 1
                return newer[run.key.owner]! > Self.keptEnded || run.endedAt! < limit
            }
            runs.removeAll { run in old.contains { $0 === run } }
        }
    }
    func running(_ owner: String) -> [BackendCommandRun] { lock.withLock { runs.filter { $0.key.owner == owner && $0.end == nil } } }

    /// The caller's own commands, newest first: running, and ended ones that can still be read.
    func listing(_ caller: BackendDeckCoreSecurityCaller) async -> [BackendCommandRun] {
        await findAgain(); prune()
        let owner = BackendCommandKey.owner(caller)
        return lock.withLock { runs.filter { $0.key.owner == owner && !$0.id.isEmpty } }.sorted { $0.startedAt > $1.startedAt }
    }

    /// Hoot, and the key that stands in for it, read every command; anyone else its own.
    func find(_ id: String, caller: BackendDeckCoreSecurityCaller) async -> BackendCommandRun? {
        await findAgain(); prune()
        guard let run = run(id), caller.reachesLikeHoot || run.key.owner == BackendCommandKey.owner(caller) else { return nil }
        return run
    }

    func start(folder: String, command: String, title: String, caller: BackendDeckCoreSecurityCaller) async throws -> BackendCommandRun {
        await findAgain(); prune()
        let run = BackendCommandRun(key: .init(owner: BackendCommandKey.owner(caller)), folder: folder, title: title, startedAt: now())
        let busy = lock.withLock { () -> [BackendCommandRun] in
            let mine = runs.filter { $0.key.owner == run.key.owner && $0.end == nil }
            if mine.count < Self.mostRunning { runs.append(run); return [] }
            return mine
        }
        guard busy.isEmpty else {
            let names = busy.map { "“\($0.title)” (\($0.id.isEmpty ? "starting" : $0.id))" }.joined(separator: ", ")
            throw BackendDeckCoreSecurityRefusal(.notPermitted, "You already have \(busy.count) commands running, which is the most at once: \(names). Nothing was started. Wait for one to end, or stop one with sessions_stop and its id.")
        }
        // A plain terminal of the person's own shell: nothing in it says AI, so it lives in the session host.
        var input = BackendCreateSessionInput(cwd: folder, cols: 200, rows: 50, provider: "shell")
        input.chat = false; input.tabKey = run.key.value; input.commandLine = .init(command, title: title)
        do {
            let meta = try await host.start(input, title) { run.bind($0) }
            if run.id.isEmpty { run.bind(meta.id) }
            run.opened(); settle(run)
            // The start itself makes the stream skip what was printed meanwhile. Compared while the host surely still
            // holds the beginning, so that a very long output is whole too.
            Task { [weak self] in
                self?.refresh(run)
                try? await Task.sleep(for: .seconds(1))
                self?.refresh(run)
            }
            return run
        } catch {
            lock.withLock { runs.removeAll { $0 === run } }
            throw error
        }
    }
}
