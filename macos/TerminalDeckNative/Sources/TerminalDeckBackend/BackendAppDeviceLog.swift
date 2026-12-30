import Foundation
import TerminalDeckNativeCore

/// What the app under test wrote and why it crashed (devices_log; devices_steps looks for a crash itself). Read only,
/// and every line goes through the app's one masker before it leaves this file.
public struct BackendAppDeviceLog: Sendable {
    public struct Question: Sendable, Equatable {
        /// nil: the app devices_open_app last opened on the device, else the one in front.
        public var app: String?
        /// nil: since that app was opened from here, else the last five minutes.
        public var since: Date?
        public var contains: String?
        public var lines: Int
        public init(app: String? = nil, since: Date? = nil, contains: String? = nil, lines: Int = 100) {
            self.app = app; self.since = since; self.contains = contains; self.lines = lines
        }
    }
    typealias V = NativeRPCValue
    typealias S = BackendDeckToolsMachinesShared
    static let usual: TimeInterval = 300, longest: TimeInterval = 3_600
    static let mostLines = 400, lineLength = 600, frames = 14

    let platform: BackendAppDevicePlatform
    let id: String
    private var apps: BackendAppDeviceApps { .init(platform: platform, id: id) }
    init(platform: BackendAppDevicePlatform, id: String) { self.platform = platform; self.id = id }

    // MARK: Lines

    func lines(_ question: Question) async throws -> V {
        guard let named = question.app else { throw S.refused("Say which app (app): none was opened here yet, and none is in front. devices_open_app with apps: true lists what is installed.") }
        let app = try BackendAppDeviceApps.identifier(named)
        let seconds = min(max(question.since.map { Date().timeIntervalSince($0) } ?? Self.usual, 1), Self.longest)
        var note = "", text = ""
        if let udid = apps.udid {
            let process = await executable(app, udid: udid)
            let quoted = process.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            text = try await apps.simctl(["spawn", udid, "log", "show", "--style", "compact", "--info", "--last", "\(Int(seconds.rounded(.up)))s",
                                          "--predicate", "process == \"\(quoted)\""], "The simulator's log could not be read.", timeout: 60_000, reads: true)
        } else {
            // "-T <seconds>" is a moment by the phone's own clock.
            let clock = Double(try await apps.adb(["shell", "date", "+%s"], "The phone's log could not be read.", timeout: 8_000, reads: true).trimmingCharacters(in: .whitespacesAndNewlines))
            let start = String(format: "%.3f", (clock ?? Date().timeIntervalSince1970) - seconds)
            let process = (try? await apps.adb(["shell", "pidof", app], "", timeout: 8_000, reads: true))?.split(whereSeparator: \.isWhitespace).first.map(String.init)
            var arguments = ["logcat", "-d", "-v", "time", "-T", start]
            if let process { arguments.append("--pid=" + process) } else { note = "\(app) is not running now, so these are the lines that name it." }
            text = try await apps.adb(arguments, "The phone's log could not be read.", timeout: 60_000, reads: true)
            if process == nil { text = text.components(separatedBy: .newlines).filter { $0.contains(app) }.joined(separator: "\n") }
        }
        let found = Self.last(text, contains: question.contains, lines: question.lines)
        var value: [V.Field] = [.init("deviceId", .string(id)), .init("app", .string(app)), .init("sinceSeconds", .number(seconds.rounded())),
                                .init("lines", .array(found.lines.map(V.string))), .init("matched", .number(Double(found.matched)))]
        if found.matched > found.lines.count { note = (note.isEmpty ? "" : note + " ") + "The newest \(found.lines.count) of \(found.matched) lines; contains narrows them." }
        if !note.isEmpty { value.append(.init("note", .string(note))) }
        return .object(value)
    }
    /// The newest lines that fit, oldest first, masked and cut.
    static func last(_ text: String, contains: String?, lines: Int) -> (lines: [String], matched: Int) {
        let wanted = contains?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let all = text.components(separatedBy: .newlines).filter { line in
            !line.trimmingCharacters(in: .whitespaces).isEmpty && !line.hasPrefix("Timestamp  ") && !line.hasPrefix("--------- beginning of")
                && (wanted.isEmpty || line.lowercased().contains(wanted))
        }
        // Masked together first: a key that runs over two lines is still one key.
        let masked = BackendSharedRedact.redact(all.suffix(min(max(lines, 1), mostLines)).joined(separator: "\n")).components(separatedBy: "\n")
        return (all.isEmpty ? [] : masked.map { $0.count > lineLength ? String($0.prefix(lineLength)) + "…" : $0 }, all.count)
    }
    /// The name an app's process has: its executable, which is not its bundle id.
    private func executable(_ app: String, udid: String) async -> String {
        if let text = try? await apps.simctl(["listapps", udid], "", timeout: 20_000, reads: true),
           let list = try? PropertyListSerialization.propertyList(from: Data(text.utf8), options: [], format: nil) as? [String: Any],
           let name = (list[app] as? [String: Any])?["CFBundleExecutable"] as? String { return name }
        return app.split(separator: ".").last.map(String.init) ?? app
    }

    // MARK: The crash

    /// `app` nil: the newest crash of any app somebody installed. `.null`: none.
    func crash(app: String?, since: Date?) async throws -> V {
        if let udid = apps.udid { return Self.simulatorCrash(udid: udid, app: app, since: since, folder: platform.home + "/Library/Logs/DiagnosticReports") }
        let text = try await apps.adb(["logcat", "-b", "crash", "-d", "-v", "epoch"], "The phone's crash log could not be read.", timeout: 30_000, reads: true)
        return Self.androidCrash(text, app: app, since: since)
    }
    static func value(app: String, at: Date?, reason: [String], stack: [String]) -> V {
        func masked(_ rows: [String]) -> [String] { rows.map { String(BackendSharedRedact.redact($0).prefix(lineLength)) } }
        var fields: [V.Field] = [.init("app", .string(app)), .init("reason", .string(masked(reason).joined(separator: "\n"))),
                                 .init("stack", .array(masked(Array(stack.prefix(frames))).map(V.string)))]
        if let at { fields.append(.init("at", .string(ISO8601DateFormatter().string(from: at)))) }
        return .object(fields)
    }

    /// macOS writes a simulator app's crash beside the Mac's own (`<name>-<date>.ips`): one line about it, then the report.
    static func simulatorCrash(udid: String, app: String?, since: Date?, folder: String) -> V {
        let files = FileManager.default
        var reports: [(path: String, at: Date)] = []
        for place in [folder, folder + "/Retired"] {
            for name in (try? files.contentsOfDirectory(atPath: place)) ?? [] where name.hasSuffix(".ips") {
                guard let at = (try? files.attributesOfItem(atPath: place + "/" + name))?[.modificationDate] as? Date, since.map({ at >= $0 }) ?? true else { continue }
                reports.append((place + "/" + name, at))
            }
        }
        for report in reports.sorted(by: { $0.at > $1.at }).prefix(60) {
            guard let text = try? String(contentsOfFile: report.path, encoding: .utf8), text.contains(udid),
                  let found = simulatorReport(text, udid: udid, app: app, at: report.at) else { continue }
            return found
        }
        return .null
    }
    static func simulatorReport(_ text: String, udid: String, app: String?, at: Date) -> V? {
        guard let cut = text.firstIndex(of: "\n"), let body = try? NativeRPCValue.parseJSON(Data(text[text.index(after: cut)...].utf8)) else { return nil }
        let path = body["procPath"].string ?? "", bundle = body["bundleInfo"]["CFBundleIdentifier"].string ?? ""
        guard path.contains(udid) || body["coalitionName"].string?.contains(udid) == true else { return nil }
        if let app { guard bundle == app else { return nil } } else { guard path.contains("/Containers/Bundle/Application/") else { return nil } }
        var reason: [String] = []
        // Swift's own last words ("Fatal error: …, file …") and an uncaught exception are here.
        for notes in (body["asi"].fields ?? []).map(\.value) { reason += (notes.elements ?? []).compactMap(\.string) }
        let kind = [body["exception"]["type"].string, body["exception"]["signal"].string.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        if !kind.isEmpty { reason.append(kind) }
        if let ended = body["termination"]["indicator"].string { reason.append(ended) }
        if let details = body["termination"]["details"].elements { reason += details.compactMap(\.string) }
        let images = body["usedImages"].elements ?? []
        func words(_ frame: V) -> String {
            let image = frame["imageIndex"].number.flatMap { images.indices.contains(Int($0)) ? images[Int($0)]["name"].string : nil } ?? "?"
            var line = image + "  " + (frame["symbol"].string ?? "+\(Int(frame["imageOffset"].number ?? 0))")
            if let file = frame["sourceFile"].string { line += "  " + file + (frame["sourceLine"].number.map { ":\(Int($0))" } ?? "") }
            return line
        }
        let threads = body["threads"].elements ?? []
        let faulting = body["faultingThread"].number.flatMap { threads.indices.contains(Int($0)) ? threads[Int($0)]["frames"].elements : nil }
        let stack = body["lastExceptionBacktrace"].elements ?? faulting ?? []
        return value(app: bundle.isEmpty ? body["procName"].string ?? "" : bundle, at: at, reason: reason.isEmpty ? ["It ended by itself."] : reason, stack: stack.map(words))
    }

    /// `logcat -b crash -v epoch`: a "FATAL EXCEPTION" (Java and Kotlin) or a "*** ***" block (native code), the newest last.
    static func androidCrash(_ text: String, app: String?, since: Date?) -> V {
        var blocks: [(at: Date?, lines: [String])] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("---------") else { continue }
            // "1798290000.123  1234  1250 E AndroidRuntime: java.lang…"
            let at = line.split(separator: " ", maxSplits: 1).first.flatMap { Double($0) }.map(Date.init(timeIntervalSince1970:))
            let words = line.range(of: #" [VDIWEF] [^:]*: ?"#, options: .regularExpression).map { String(line[$0.upperBound...]) } ?? line
            if words.contains("FATAL EXCEPTION") || words.hasPrefix("*** *** ***") { blocks.append((at, [words])) }
            else if !blocks.isEmpty { blocks[blocks.count - 1].lines.append(words) }
        }
        for block in blocks.reversed() {
            if let since, let at = block.at, at < since { break }
            var name = ""
            for line in block.lines {
                if let found = line.range(of: #"^Process: [^,\s]+"#, options: .regularExpression) { name = String(line[found].dropFirst(9)); break }
                if let found = line.range(of: #">>> \S+ <<<"#, options: .regularExpression) { name = String(line[found].dropFirst(4).dropLast(4)); break }
            }
            if let app, name != app, !name.hasPrefix(app + ":") { continue }
            let isFrame: (String) -> Bool = { $0.hasPrefix("at ") || $0.hasPrefix("#") }
            let trimmed = block.lines.map { $0.trimmingCharacters(in: .whitespaces) }
            let reason = trimmed.filter { !isFrame($0) && !$0.hasPrefix("***") && !$0.hasPrefix("Process:") && !$0.contains("FATAL EXCEPTION") && !$0.hasPrefix("...") }
            return value(app: name, at: block.at, reason: Array(reason.prefix(6)), stack: trimmed.filter(isFrame))
        }
        return .null
    }
}
