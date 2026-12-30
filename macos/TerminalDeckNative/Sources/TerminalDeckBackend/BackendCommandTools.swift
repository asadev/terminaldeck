import Foundation
import TerminalDeckNativeCore

/// commands.run (26 Dec, Asad: "even Terminal Deck is able to run terminal sessions, even with a normal terminal
/// session"): one command line in a folder of this Mac, its output and its exit code, with no AI in between.
public enum BackendCommandTools {
    public static let id = "commands.run"
    static let defaultWait = 60, mostWait = 90, longestCommand = 100_000, longestTitle = 40

    /// What the handler asks the app's one gate; a test supplies its own.
    public struct Gate: Sendable {
        public var resolve: @Sendable (BackendMCPCallContext) async throws -> BackendDeckCoreSecurityCallContext
        public var knownFolder: @Sendable (String, BackendMCPCallContext) async throws -> String
        public var authorize: @Sendable (BackendMCPCallContext, String) async throws -> Void
        public var noteResult: @Sendable (BackendMCPCallContext, NativeRPCValue) async -> Void
        public init(resolve: @escaping @Sendable (BackendMCPCallContext) async throws -> BackendDeckCoreSecurityCallContext,
                    knownFolder: @escaping @Sendable (String, BackendMCPCallContext) async throws -> String,
                    authorize: @escaping @Sendable (BackendMCPCallContext, String) async throws -> Void,
                    noteResult: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async -> Void) {
            self.resolve = resolve; self.knownFolder = knownFolder; self.authorize = authorize; self.noteResult = noteResult
        }
        public init(_ gate: BackendCompositionDeckToolsGate) {
            self.init(resolve: { try await gate.authority.resolve($0) }, knownFolder: { try await gate.authority.knownFolder($0, native: $1) },
                authorize: { try await gate.authorize($0, .act, $1, false) }, noteResult: { await gate.noteResult($0, $1) })
        }
    }

    public static func tool() throws -> BackendMCPTool {
        func field(_ type: String, _ text: String, _ more: [(String, NativeRPCValue)] = []) -> NativeRPCValue {
            BackendDeckToolsSupport.object([("type", .string(type)), ("description", .string(text))] + more)
        }
        let whole: [(String, NativeRPCValue)] = [("minimum", .number(0))]
        let properties = BackendDeckToolsSupport.object([
            ("folder", field("string", "The folder it starts in, as a full path. That is only where it begins: like in a terminal, the command can read and change other folders of this Mac too.")),
            ("command", field("string", "The command line, as typed in a terminal; several lines are a small script.")),
            ("timeoutSeconds", field("integer", "How long this call waits for the end: default 60, at most 90. With id it answers at once unless this is given.", whole + [("maximum", .number(Double(mostWait)))])),
            ("title", field("string", "Its name in the app; left out, the command's first words.")),
            ("id", field("string", "Instead of folder and command: the id of an earlier command, to read its output and whether it still runs.")),
            ("offset", field("integer", "With id: read the output from this byte on (nextOffset or omitted.from of an earlier answer).", whole))
        ])
        return try BackendMCPTool(id: id, wireName: "commands_run",
            description: "Run a command line in a folder of this Mac, in the owner's own login shell with no AI in between, and get what it printed and its exit code. A command that needs longer than timeoutSeconds goes on by itself: the answer says it is still running and gives its id, with which you read it again or stop it (sessions_stop). You need not keep asking: notifications_wait answers as soon as it ends. With neither id nor command it lists your own commands, running and ended.",
            inputSchema: BackendDeckToolsSupport.object([("type", .string("object")), ("properties", properties), ("required", .array([])), ("additionalProperties", .bool(false))]),
            tier: .act)
    }

    public static func definition(runs: BackendCommandRuns, gate: Gate, storageRoot: String,
                                  workspaceFolders: @escaping @Sendable () async -> [String] = { [] },
                                  now: @escaping @Sendable () -> Date = { Date() }) throws -> BackendDeckToolsDefinition {
        BackendDeckToolsDefinition(spec: try tool(), title: "Run a command") { native, args in
            await BackendDeckToolsSupport.reply {
                let context = try await gate.resolve(native), caller = context.caller
                try requireCaller(caller)
                if ["id", "command", "folder", "title", "offset"].allSatisfy({ args[$0].isNullish }) {
                    try await gate.authorize(native, "List its commands")
                    let mine = await runs.listing(caller).map { $0.row(at: now()) }
                    await gate.noteResult(native, BackendDeckToolsSupport.object([("commands", .number(Double(mine.count)))]))
                    return .value(BackendDeckToolsSupport.object([("commands", .array(mine)), ("note", .string(mine.isEmpty
                        ? "You have no commands here. To run one, give folder and command."
                        : "Read the output of one with its id; stop a running one with sessions_stop and its id as sessionId. An ended one can be read for one hour."))]))
                }
                let run: BackendCommandRun, wait: Int, offset: Int?
                if let wanted = try BackendDeckToolsArgs.optStr(args, "id") {
                    guard args["command"].isNullish, args["folder"].isNullish, args["title"].isNullish else {
                        throw BackendDeckToolsArgs.bad("Pass either folder and command to run one, or the id of an earlier command.")
                    }
                    wait = try BackendDeckToolsArgs.optInt(args, "timeoutSeconds", 0, 0, mostWait)
                    offset = args["offset"].isNullish ? nil : try BackendDeckToolsArgs.optInt(args, "offset", 0, 0, Int.max / 2)
                    guard let found = await runs.find(wanted, caller: caller) else {
                        throw NativeRPCError(code: "not-found", message: "You have no command with the id \(wanted) here. A command that ended can be read for one hour, while no more than \(BackendCommandRuns.keptEnded) newer ones have ended, and not after the app was started anew.")
                    }
                    try await gate.authorize(native, "Read the command “\(found.title)”")
                    run = found
                } else {
                    guard args["offset"].isNullish else { throw BackendDeckToolsArgs.bad("offset belongs to the id of an earlier command.") }
                    let folder = NSString(string: try BackendDeckToolsArgs.str(args, "folder")).expandingTildeInPath
                    let command = try BackendDeckToolsArgs.str(args, "command")
                    guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !command.contains("\0") else { throw BackendDeckToolsArgs.bad("command must be a command line.") }
                    guard command.utf8.count <= longestCommand else { throw BackendDeckToolsArgs.bad("command may be at most \(longestCommand) bytes; put a longer script in a file and run that.") }
                    wait = try BackendDeckToolsArgs.optInt(args, "timeoutSeconds", defaultWait, 0, mostWait); offset = nil
                    let known = try await gate.knownFolder(folder, native)
                    try BackendDeckCoreCatalogueBuiltins.requireExistingFolder(known)
                    try BackendAgentStartSelection.requireSafeFolder(known, storageRoot: storageRoot, workspaceFolders: await workspaceFolders())
                    let title = title(try BackendDeckToolsArgs.optStr(args, "title"), command: command)
                    try await gate.authorize(native, "Run the command “\(title)” in \(known)")
                    run = try await runs.start(folder: known, command: command, title: title, caller: caller)
                }
                await run.wait(seconds: Double(wait))
                if run.end == nil {
                    if !run.isEnding {
                        // From here on its end is news for whoever started it.
                        run.announce()
                        if run.key.owner == BackendCommandKey.owner(caller) { context.noteStarted(run.id) }
                        runs.refresh(run)
                    }
                    // It ended before that was noted and only its last output is still fetched: this answer tells the end,
                    // because no news will.
                    if run.isEnding { await run.wait(seconds: 15) }
                }
                let state = run.state(at: now())
                await gate.noteResult(native, summary(run, state))
                return .value(answer(run, state, offset: offset, caller: caller))
            }
        }
    }

    /// The gate already hides the tool from lower keys; nothing here depends on that.
    static func requireCaller(_ caller: BackendDeckCoreSecurityCaller) throws {
        switch caller.kind {
        case .local, .session: return
        case .key where caller.isFullControlKey: return
        default: throw BackendDeckCoreSecurityRefusal(.notGranted, "Running commands needs a key set to Full control. Nothing was run. Only the owner can change what a key allows, in Settings on their Mac.")
        }
    }
    static func title(_ given: String?, command: String) -> String {
        func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        // Masked before it is cut: half a key would no longer be recognised.
        let named = oneLine(BackendDeckCoreSecurityActionLog.hideSecrets(given ?? ""))
        if !named.isEmpty { return String(named.prefix(80)) }
        let first = command.split(whereSeparator: \.isNewline).first { !$0.allSatisfy(\.isWhitespace) && !$0.drop(while: \.isWhitespace).hasPrefix("#") } ?? "Command"
        var title = ""
        for word in oneLine(BackendDeckCoreSecurityActionLog.hideSecrets(String(first))).split(separator: " ") {
            let next = title.isEmpty ? String(word) : title + " " + word
            if next.count > longestTitle { break }
            title = next
        }
        return title.isEmpty ? String(oneLine(BackendDeckCoreSecurityActionLog.hideSecrets(String(first))).prefix(longestTitle)) : title
    }

    private static func seconds(_ value: Double) -> NativeRPCValue { .number((max(0, value) * 10).rounded() / 10) }
    private static func code(_ state: BackendCommandRun.State) -> NativeRPCValue {
        if case .exited(let code)? = state.end { return .number(Double(code)) }
        return .null
    }
    /// For the activity log: never the output itself.
    static func summary(_ run: BackendCommandRun, _ state: BackendCommandRun.State) -> NativeRPCValue {
        BackendDeckToolsSupport.object([("sessionId", .string(state.id)), ("title", .string(run.title)), ("folder", .string(run.folder)),
            ("running", .bool(state.end == nil)), ("exitCode", code(state)), ("seconds", seconds(state.seconds)), ("outputBytes", .number(Double(state.output.total)))])
    }
    static func answer(_ run: BackendCommandRun, _ state: BackendCommandRun.State, offset: Int?, caller: BackendDeckCoreSecurityCaller) -> NativeRPCValue {
        let shown = state.output.answer(from: offset)
        func range(_ range: Range<Int>) -> NativeRPCValue {
            BackendDeckToolsSupport.object([("from", .number(Double(range.lowerBound))), ("to", .number(Double(range.upperBound)))])
        }
        var output = shown.parts.first?.text ?? "", notes: [String] = []
        if shown.parts.count > 1 {
            let left = shown.omitted ?? shown.parts[0].to..<shown.parts[1].from
            output += "\n[\(left.count) bytes left out here: offsets \(left.lowerBound) to \(left.upperBound)]\n\n" + shown.parts[1].text
            notes.append("The middle of the output is left out; read it with this id and offset \(left.lowerBound).")
        }
        if let gone = shown.gone { notes.append("The output is very long: bytes \(gone.lowerBound) to \(gone.upperBound) are no longer kept. Send a long output to a file.") }
        for doubt in BackendCommandRun.Doubt.allCases where state.doubts.contains(doubt) { notes.append(doubt.rawValue) }
        switch state.end {
        case nil:
            notes.insert("Still running after \(Int(state.seconds)) s; it goes on by itself. " + (caller.kind == .key
                ? "Do not keep asking: notifications_wait answers at once with the exit code when it ends."
                : "Call again with this id and timeoutSeconds 90 to wait for its end.")
                + " Read on with id and offset \(shown.next); stop it with sessions_stop and this id as sessionId. If it waits for an answer (yes or no, a choice, a line of text), sessions_keys with this id as sessionId answers it.", at: 0)
        case .stopped: notes.insert("It was stopped before it ended by itself, so there is no exit code. The last output before the stop may be missing.", at: 0)
        case .hostLost: notes.insert("The session host ended while it ran, and the command with it. There is no exit code; it may have done part of its work.", at: 0)
        case .exited(let code) where code > 128 && code < 160: notes.insert("It was ended by signal \(code - 128).", at: 0)
        case .exited: break
        }
        var fields: [(String, NativeRPCValue)] = [("id", .string(state.id)), ("title", .string(run.title)), ("folder", .string(run.folder)),
            ("running", .bool(state.end == nil)), ("exitCode", code(state)), ("seconds", seconds(state.seconds)), ("output", .string(output)),
            ("outputBytes", .number(Double(shown.total))), ("nextOffset", .number(Double(shown.next)))]
        if let omitted = shown.omitted { fields.append(("omitted", range(omitted))) }
        if !shown.unfinished.isEmpty { fields.append(("unfinishedLine", .string(shown.unfinished))) }
        if !notes.isEmpty { fields.append(("note", .string(notes.joined(separator: " ")))) }
        return BackendDeckToolsSupport.object(fields)
    }
}

extension BackendCommandRun {
    /// One line of the list of commands: never its output.
    func row(at now: Date) -> NativeRPCValue {
        let state = state(at: now)
        var fields: [(String, NativeRPCValue)] = [("id", .string(state.id)), ("title", .string(title)), ("folder", .string(folder)), ("running", .bool(state.end == nil)),
            ("startedAt", .string(BackendDeckCoreEventsSupport.iso(startedAt.timeIntervalSince1970 * 1_000))), ("seconds", .number(max(0, state.seconds).rounded()))]
        switch state.end {
        case nil: fields.append(("exitCode", .null))
        case .exited(let code): fields.append(("exitCode", .number(Double(code))))
        case .stopped: fields += [("exitCode", .null), ("ended", .string("stopped"))]
        case .hostLost: fields += [("exitCode", .null), ("ended", .string("lost with the session host"))]
        }
        return BackendDeckToolsSupport.object(fields)
    }
}
