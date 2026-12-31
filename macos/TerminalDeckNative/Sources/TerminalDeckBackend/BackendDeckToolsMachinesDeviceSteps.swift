import Foundation
import TerminalDeckNativeCore

// devices_steps, devices_log, devices_set, and the wait in devices_find (26 Dec 2026). An agent that works from far
// away paid a whole round trip for every tap and guessed how long a screen takes: here it gives up to 25 steps at once,
// a wait among them, and gets the last screen back.

extension BackendDeckToolsMachinesDeviceRules {
    /// One step of devices_steps: the device tool it is, or a wait.
    struct Step: Sendable {
        /// "tap", "wait_for" …, as the caller named it.
        let kind: String
        /// The tool that does it (devices.tap …); empty for a wait.
        let tool: String
        let args: V
        /// A wait: until it is there (false) or gone (true).
        let gone: Bool?
        let seconds: Double
    }
    static let mostSteps = 25
    /// The longest one call waits, all its steps together: the relay ends any call at 150 seconds.
    static let longestWait = 90.0
    static let kinds = ["tap", "double_tap", "long_press", "type", "swipe", "button", "wait_for", "wait_gone"]

    static func seconds(_ raw: V, fallback: Double) throws -> Double {
        if raw.isNullish { return fallback }
        guard let number = raw.number, number.isFinite, number > 0 else { throw S.refused("seconds must be a number of seconds, at most \(Int(longestWait))") }
        return min(number, longestWait)
    }
    /// Every step read and checked before the first one is done: a mistake in the seventh does nothing at all.
    static func steps(_ args: V) throws -> [Step] {
        let id = try self.id(args)
        guard let rows = args["steps"].elements, !rows.isEmpty else { throw S.refused("Give steps: a list such as [{\"do\": \"tap\", \"name\": \"Sign in\"}, {\"do\": \"wait_for\", \"name\": \"Welcome\"}].") }
        guard rows.count <= mostSteps else { throw S.refused("\(rows.count) steps, and at most \(mostSteps) are done in one call. Send the rest in a second call.") }
        return try rows.enumerated().map { index, row in
            do { return try step(row, id: id) }
            catch { throw S.refused("Step \(index + 1): \(words(error)) Nothing was done.") }
        }
    }
    /// An error in the words the caller would have read.
    static func words(_ error: any Error) -> String {
        (error as? BackendDeckCoreSecurityRefusal)?.message ?? (error as? NativeRPCError)?.message ?? error.localizedDescription
    }
    private static func step(_ row: V, id: String) throws -> Step {
        let kind = row["do"].string ?? ""
        let args = row.removing("do").removing("seconds").setting("deviceId", .string(id))
        func tool(_ tool: String, _ args: V) -> Step { .init(kind: kind, tool: tool, args: args, gone: nil, seconds: 0) }
        switch kind {
        case "tap", "double_tap", "long_press":
            _ = try tapTarget(args)
            var args = args
            if kind == "double_tap" { args = args.setting("count", .number(2)) }
            if kind == "long_press", (try hold(args) ?? 0) < 400 { args = args.setting("holdMs", .number(800)) }
            _ = try hold(args); _ = try taps(args)
            return tool("devices.tap", args)
        case "type": _ = try typing(args); return tool("devices.type", args)
        case "swipe": if try gesture(args) == nil { _ = try swipe(args) }; return tool("devices.swipe", args)
        case "button":
            if let pressed = try button(args).button, BackendMacAppRules.windowButtons.contains(pressed) { throw S.refused("\(pressed) is a button of a Mac window; a phone has none.") }
            return tool("devices.button", args)
        case "wait_for", "wait_gone":
            guard try selector(args) != nil else { throw S.refused("Say what to wait for: a name, an identifier or a role.") }
            return .init(kind: kind, tool: "", args: args, gone: kind == "wait_gone", seconds: try seconds(row["seconds"], fallback: 20))
        default: throw S.refused("do is one of: \(kinds.joined(separator: ", ")).")
        }
    }
    /// How many taps: 1, or 2 for a double tap.
    static func taps(_ args: V) throws -> Int {
        if args["count"].isNullish { return 1 }
        guard let count = args["count"].number, count == 1 || count == 2 else { throw S.refused("count is 1, or 2 for a double tap.") }
        if count == 2, (try hold(args) ?? 0) > 0 { throw S.refused("A double tap is not held: give count 2 or holdMs, not both.") }
        return Int(count)
    }
    /// devices_swipe with pinch, or with holdMs: what a plain swipe is not. nil: a plain swipe.
    static func gesture(_ args: V) throws -> BackendAppDeviceGesture? {
        let hold = try hold(args) ?? 0
        if let pinch = try optText(args, "pinch") {
            guard ["in", "out"].contains(pinch) else { throw S.refused("pinch is in (smaller) or out (larger).") }
            guard args["to"].isNullish, args["direction"].isNullish, hold == 0 else { throw S.refused("A pinch takes pinch, from (its middle) and durationMs, not to, direction or holdMs.") }
            let middle = args["from"].isNullish ? nil : try point("from", args["from"])
            let ms = args["durationMs"].number.map { min(max($0, 200), 3_000) } ?? 500
            return .pinch(x: middle?["x"].number ?? 0.5, y: middle?["y"].number ?? 0.5, apart: pinch == "out", ms: Int(ms))
        }
        guard hold > 0 else { return nil }
        let path = try swipe(args)
        guard let fromX = path.from["x"].number, let fromY = path.from["y"].number, let toX = path.to["x"].number, let toY = path.to["y"].number else { return nil }
        return .drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY, holdMs: hold, ms: max(path.duration, 300))
    }
    /// devices_set's values, checked before anything is changed.
    static func change(_ args: V) throws -> BackendAppDeviceSettings.Change {
        var change = BackendAppDeviceSettings.Change()
        change.app = try optText(args, "app")
        for row in args["permissions"].elements ?? [] {
            guard let name = row["name"].string, let access = row["access"].string, BackendAppDeviceSettings.accesses.contains(access) else {
                throw S.refused("Each permission is {\"name\": \"photos\", \"access\": \"allow\" | \"deny\" | \"reset\"}.")
            }
            change.permissions.append(.init(name: name.lowercased().hasPrefix("android.") ? name : name.lowercased(), access: access))
        }
        let place = args["location"]
        if place["clear"].bool == true { change.clearLocation = true }
        else if !place.isNullish {
            guard let latitude = place["latitude"].number, let longitude = place["longitude"].number, abs(latitude) <= 90, abs(longitude) <= 180 else {
                throw S.refused("location is {\"latitude\": 25.2, \"longitude\": 55.3} or {\"clear\": true}.")
            }
            change.latitude = latitude; change.longitude = longitude
        }
        change.appearance = try optText(args, "appearance"); change.textSize = try optText(args, "textSize"); change.language = try optText(args, "language")
        if !args["push"].isNullish { change.push = args["push"]; _ = try BackendAppDeviceSettings.payload(args["push"]) }
        change.clipboard = try optText(args, "clipboard"); change.photo = try optText(args, "photo")
        if let text = change.clipboard, text.utf16.count > 20_000 { throw S.refused("clipboard takes at most 20,000 characters.") }
        guard !words(change).isEmpty else { throw S.refused("Say what to set: permissions, location, appearance, textSize, language, push, clipboard or photo.") }
        return change
    }
    /// What a change is about, never what is in it (a clipboard or a message can hold anything).
    static func words(_ change: BackendAppDeviceSettings.Change) -> [String] {
        var words = change.permissions.isEmpty ? [] : ["permissions"]
        if change.clearLocation || change.latitude != nil { words.append("location") }
        if let look = change.appearance { words.append(look == "dark" ? "dark appearance" : "light appearance") }
        if change.textSize != nil { words.append("text size") }
        if change.language != nil { words.append("language") }
        if change.push != nil { words.append("a push message") }
        if change.clipboard != nil { words.append("the phone's clipboard") }
        if change.photo != nil { words.append("a photo") }
        return words
    }
    /// The arguments as the activity log keeps them: never what is typed, sent as a message or put on a clipboard. A call
    /// whose value has another shape than asked for is refused later, but it is logged all the same: then only that it
    /// was there is kept, never the value.
    static func logged(_ tool: String, _ args: V) -> V {
        func hidden(_ row: V, _ key: String) -> V {
            if row[key].isNullish { return row }
            return row.setting(key, .string(row[key].string.map { "[\($0.utf16.count) characters]" } ?? "[\(key)]"))
        }
        func listed(_ key: String, _ rows: ([V]) -> V) -> V { args[key].isNullish ? args : args.setting(key, args[key].elements.map(rows) ?? .string("[\(key)]")) }
        switch tool {
        case "devices.type": return hidden(args, "text")
        case "devices.steps": return listed("steps") { rows in .array(rows.map { $0.fields == nil ? .string("[step]") : hidden($0, "text") }) }
        case "devices.set":
            let args = hidden(args, "clipboard")
            return args["push"].isNullish ? args : args.setting("push", .string("[a push message]"))
        case "devices.open_app": return listed("arguments") { .string("[\($0.count) arguments]") }
        default: return args
        }
    }
    /// How many device steps a call takes from the allowance.
    static func allowance(_ tool: String, _ args: V) -> Int {
        tool == "devices.steps" ? min(max(args["steps"].elements?.count ?? 1, 1), mostSteps) : 1
    }
}

/// The time one call may take, all of it: the steps or the wait, the look for a crash, and the last screen.
struct BackendAppDeviceCallTime: Sendable {
    let started = Date()
    let total: Double
    /// The moment `kept` (a part of the whole) is all that is left.
    func end(keeping kept: Double = 0) -> Date { started.addingTimeInterval(total * (1 - kept)) }
    func left(keeping kept: Double = 0) -> Double { end(keeping: kept).timeIntervalSinceNow }
    /// Kept for the look for a crash and the last screen (20 of 90 seconds), or for the crash alone.
    static let forTheEnd = 0.22, forTheCrash = 0.13
    /// Kept in a wait for its last reading of the screen, and the longest one look for a crash takes (5 of 90 seconds).
    static let oneLook = 0.055
}

extension BackendDeckToolsMachinesDevices {
    /// Until the element is on the screen, or gone from it. The screen is read when the device's picture changed and
    /// has come to rest, once more a moment later (an app's words can come after its picture), and at the end. It is
    /// over by `limit`, however long the device takes to answer a reading.
    func wait(_ id: String, _ query: R.Selector, gone: Bool, within seconds: Double, until limit: Date, _ changes: BackendAppDeviceChanges)
        async throws -> (met: Bool, answer: BackendDeckToolsMachinesDeviceTreeAnswer?) {
        let look = max(limit.timeIntervalSinceNow, 0) * BackendAppDeviceCallTime.oneLook
        let deadline = min(Date().addingTimeInterval(seconds), limit.addingTimeInterval(-look))
        // A short wait gives a slow reading ten seconds more, never past the limit.
        let end = min(limit, deadline.addingTimeInterval(10)), service = self.service
        var again = true, last = false, answer: BackendDeckToolsMachinesDeviceTreeAnswer?, why: (any Error)?
        while true {
            try Task.checkCancellation()
            let seen = await changes.count
            do {
                let read = try await BackendAppDeviceDeadline.run(within: end.timeIntervalSinceNow, "The screen") { try await service.tree(id, scope: "visible") }
                answer = read; why = nil
                let there = R.find(R.scoped(read.tree.root, "visible"), query).contains(where: R.onScreen)
                if there != gone { return (true, read) }
            } catch let error where !(error is CancellationError) { why = error } // an app that is starting has no words yet
            let left = deadline.timeIntervalSinceNow
            if last || left <= 0 { if let why, answer == nil { throw why }; return (false, answer) }
            if again {
                again = false
                guard await changes.next(after: seen, within: min(1, left)) else { continue }
            } else if await !changes.next(after: seen, within: left) { last = true; continue }
            await changes.settled(quiet: 0.3, most: 1.5)
            again = true
        }
    }
    func changes(_ id: String, within seconds: Double) async -> BackendAppDeviceChanges {
        let changes = BackendAppDeviceChanges(), service = self.service
        await changes.follow(try? await BackendAppDeviceDeadline.run(within: seconds, "The picture") { await service.pictures(id) }); return changes
    }
    /// The newest crash since the call began, if the phone says it in time.
    private func crashed(_ id: String, _ time: BackendAppDeviceCallTime) async -> V? {
        let within = min(time.left(), time.total * BackendAppDeviceCallTime.oneLook), service = self.service
        guard within > 0 else { return nil }
        let found = try? await BackendAppDeviceDeadline.run(within: within, "The crash log") { try await service.more(id, .crash(app: nil, since: time.started)) }
        return found?.isNullish == false ? found : nil
    }

    /// devices_find with waitFor.
    func find(_ id: String, _ query: R.Selector, gone: Bool, _ args: V, total: Double = R.longestWait) async throws -> BackendDeckToolsMachinesOutput {
        let time = BackendAppDeviceCallTime(total: total)
        let seconds = try R.seconds(args["seconds"], fallback: 30), pictures = await changes(id, within: total * BackendAppDeviceCallTime.oneLook)
        defer { Task { await pictures.stop() } }
        let result = try await wait(id, query, gone: gone, within: seconds, until: time.end(keeping: BackendAppDeviceCallTime.oneLook), pictures)
        let waited = Date().timeIntervalSince(time.started), said = Int(waited.rounded())
        let found = result.answer.map { R.find(R.scoped($0.tree.root, "visible"), query) } ?? [], rows = found.prefix(20).map(R.element)
        var value = S.object(["deviceId": .string(id), "waitFor": .string(gone ? "goes" : "appears"), "met": .bool(result.met),
                              "waitedSeconds": .number(R.round3(waited)), "foreground": result.answer?.foreground ?? .null,
                              "matches": .array(rows), "count": .number(Double(found.count)), "truncated": .bool(found.count > rows.count)])
        if !result.met, let crash = await crashed(id, time) { value = value.setting("crashed", crash) }
        let words = R.words(query)
        return .init(S.empty(value, count: result.met ? max(rows.count, 1) : 0,
                             reason: gone ? "the \(words) was still on the screen after \(said) seconds." : "the \(words) did not appear in \(said) seconds. Names are matched whole and ignoring case — try partial: true, or devices.tree to see what is there."),
                     S.emptySummary(found.count).setting("deviceId", .string(id)).setting("met", .bool(result.met)))
    }

    // MARK: devices.steps

    func steps(_ args: V, _ context: BackendDeckToolsMachinesContext, total: Double = R.longestWait) async throws -> BackendDeckToolsMachinesOutput {
        let id = try R.id(args), steps = try R.steps(args), user = BackendAppDeviceUser.of(context)
        let time = BackendAppDeviceCallTime(total: total), form = args["answer"].string ?? "text"
        let kept = form == "none" ? BackendAppDeviceCallTime.forTheCrash : BackendAppDeviceCallTime.forTheEnd
        var said: [String] = [], failed: (step: Int, why: String)?
        // One picture stream for all the waits of the call.
        let pictures = steps.contains { $0.gone != nil } ? await changes(id, within: total * BackendAppDeviceCallTime.oneLook) : nil
        defer { if let pictures { Task { await pictures.stop() } } }
        for (index, step) in steps.enumerated() {
            try Task.checkCancellation()
            // A step is not begun when there is no time left to finish it.
            let left = time.left(keeping: kept), began = Date()
            guard left > total * 0.02 else { failed = (index + 1, "It was not begun: the \(Int(R.longestWait)) seconds one call may take, the last screen among them, were used up. Send the rest in another call."); break }
            do {
                let done: BackendAppDeviceStep
                if let gone = step.gone, let query = try R.selector(step.args), let pictures {
                    let words = R.words(query)
                    guard try await wait(id, query, gone: gone, within: step.seconds, until: time.end(keeping: kept), pictures).met else {
                        failed = (index + 1, "The \(words) \(gone ? "was still there" : "did not appear") after \(Int(Date().timeIntervalSince(began).rounded())) seconds."); break
                    }
                    done = .init(gone ? "waited until the \(words) was gone" : "waited for the \(words)")
                } else {
                    let output: BackendDeckToolsMachinesOutput
                    do { output = try await BackendAppDeviceDeadline.run(within: left, "This step") { try await self.perform(step.tool, step.args, context) } }
                    catch let late as BackendAppDeviceDeadline.Expired where late.what == "This step" {
                        failed = (index + 1, "It did not end in the time this call had left, so it may or may not have reached the phone. Look at the screen before trying it again."); break
                    }
                    done = BackendAppDeviceStep.of(step.tool, step.args, answer: output.value)?.step ?? .init(step.kind)
                }
                said.append(done.words)
                await service.used(id, by: user, done)
            } catch is CancellationError { throw CancellationError() }
            catch { failed = (index + 1, R.words(error)); break }
        }
        var value = S.object(["deviceId": .string(id), "ok": .bool(failed == nil), "done": .number(Double(said.count)), "of": .number(Double(steps.count)),
                              "steps": .array(said.map(V.string))])
        var summary = S.emptySummary(said.count).setting("deviceId", .string(id)).setting("steps", .array(said.map(V.string)))
        if let failed {
            value = value.setting("failed", S.object(["step": .number(Double(failed.step)), "do": .string(steps[failed.step - 1].kind), "why": .string(failed.why)]))
            summary = summary.setting("failedStep", .number(Double(failed.step)))
        }
        // macOS and Android write a crash down a moment after it: asked twice when a step failed.
        var crash = await crashed(id, time)
        if failed != nil, crash == nil {
            try? await Task.sleep(for: .seconds(min(2, max(time.left(), 0) / 4))); crash = await crashed(id, time)
        }
        if let crash { value = value.setting("crashed", crash); summary = summary.setting("crashed", crash["app"]) }
        return .init(await lastScreen(id, form, value, within: time.left(), context), summary)
    }
    /// The screen the steps ended on, as its elements or as a picture. Never what fails the steps that were done.
    private func lastScreen(_ id: String, _ form: String, _ value: V, within seconds: Double, _ context: BackendDeckToolsMachinesContext) async -> V {
        guard form != "none" else { return value }
        guard seconds > 0 else { return value.setting("screenProblem", .string("The time one call may take was used up before the last screen could be read. Read it with devices.tree.")) }
        let device = S.object(["deviceId": .string(id), "limit": .number(120)]), tool = form == "picture" ? "devices.screenshot" : "devices.tree"
        do {
            let screen = try await BackendAppDeviceDeadline.run(within: seconds, "The last screen") { try await self.perform(tool, device, context).value }
            return (screen.fields ?? []).filter { value[$0.key] == .missing }.reduce(value) { $0.setting($1.key, $1.value) }
        } catch { return value.setting("screenProblem", .string(R.words(error))) }
    }

    // MARK: devices.log, devices.set, devices.open create

    func log(_ args: V) async throws -> BackendDeckToolsMachinesOutput {
        let id = try R.id(args), app = try R.optText(args, "app")
        let since = args["since"].number.map { Date().addingTimeInterval(-min(max($0, 1), 86_400)) }
        if args["crash"].bool == true {
            let crash = try await service.more(id, .crash(app: app, since: since)), found = !crash.isNullish
            return .init(S.empty(S.object(["deviceId": .string(id), "crash": found ? crash : .null]), count: found ? 1 : 0,
                                 reason: "no crash of \(app ?? "an installed app") is on record\(since == nil ? "" : " in that time"). A crash is written down a second or two after it happens."),
                         S.emptySummary(found ? 1 : 0).setting("deviceId", .string(id)).setting("crash", .bool(found)))
        }
        let value = try await service.more(id, .log(.init(app: app, since: since, contains: try R.optText(args, "contains"),
                                                          lines: R.limit(args["lines"], fallback: 100, max: BackendAppDeviceLog.mostLines))))
        let count = value["lines"].elements?.count ?? 0
        return .init(S.empty(value, count: count, reason: "the app wrote nothing to the system log in that time\(args["contains"].isNullish ? "" : " with those words"). On an iOS Simulator only NSLog, Logger and os_log arrive there, not print."),
                     S.emptySummary(count).setting("deviceId", .string(id)).setting("lines", .number(Double(count))))
    }
    func set(_ args: V) async throws -> BackendDeckToolsMachinesOutput {
        let id = try R.id(args), change = try R.change(args), value = try await service.more(id, .set(change))
        let done = value["done"].elements?.count ?? 0
        return .init(S.empty(value, count: done, reason: "nothing was changed."),
                     S.emptySummary(done).setting("deviceId", .string(id)).setting("set", .string(R.words(change).joined(separator: ", "))))
    }
    /// A photo is a file of this Mac: only somebody who may read it here can put it on a phone and look at it there.
    static func mayRead(_ path: String, _ context: BackendDeckToolsMachinesContext) -> Bool {
        guard context.machineID.isEmpty, context.kind == .local || context.kind == .key || context.kind == .session else { return false }
        guard let folders = context.folders else { return true }
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        return folders.contains { folder in
            let folder = URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardizedFileURL.path
            return real == folder || real.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
        }
    }
    static func creates(_ tool: String, _ args: V) -> Bool { tool == "devices.open" && args["create"].bool == true }
    func create(_ args: V, _ context: BackendDeckToolsMachinesContext) async throws -> BackendDeckToolsMachinesOutput {
        let made = try await service.create(.init(owner: BackendAppDeviceUser.of(context).name, model: try R.optText(args, "model"), system: try R.optText(args, "system")))
        let id = try made["id"].requireString("the new device's id")
        let boot = try await service.boot(id)
        guard boot["ok"].bool == true else { throw NativeRPCError(code: "device-fault", message: "\(made["name"].string ?? "The simulator") was made (\(id)) but did not start. " + (boot["message"].string ?? "")) }
        let details = try await service.open(id)
        var value = S.object(["id": .string(id), "started": .bool(true), "created": made, "device": details])
        if let note = BackendDeckDeviceStart.note(boot) { value = value.setting("note", .string(note)) }
        return .init(S.empty(value, count: 1, reason: ""), S.emptySummary(1).setting("id", .string(id)).setting("created", made["name"]))
    }
}
