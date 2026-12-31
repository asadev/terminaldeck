import Foundation
import SwiftTerm

/// The clean redraws of this app's Claude Code sessions (24 Dec; the why: `BackendTerminalRedraw`). While a session
/// gets a new size nothing it prints goes out, for a second at most; then every viewer is given one finished screen: this
/// Mac's terminal as one piece of output (`BackendTerminalRedraw.mark`), the phones, the web and other computers as a
/// fresh saved screen. A program that needs longer is shown as it is meanwhile, without its half-done drawings, and its
/// clean screen follows by itself. The session host is asked only for what it always did: a size, a snapshot, typing.
/// Everything here runs on the manager's queue; only calls to the session host and the putting together do not.
final class BackendTerminalRedraws: @unchecked Sendable {
    struct Actions: Sendable {
        /// The session's saved screen as its keeper has it, and the sequence of the last output in it.
        var snapshot: @Sendable (String) -> (sequence: UInt64, screen: String)?
        var resize: @Sendable (_ id: String, _ cols: Int, _ rows: Int) throws -> Void
        var answer: @Sendable (_ id: String, _ bytes: [UInt8]) -> Void
        /// On the queue: an event that waited, as it would have gone out by itself.
        var forward: @Sendable (_ event: BackendSessionEvent, _ sequence: UInt64) -> Void
        /// On the queue: this Mac's terminal gets this text; `screen` (how many redraws it has had now): every other
        /// viewer needs the session afresh.
        var publish: @Sendable (_ id: String, _ text: String, _ screen: Int?) -> Void
        /// One line for the app's log: sizes and times, never text or names.
        var log: @Sendable (String) -> Void = { _ in }
        /// The same log: every finished redraw in numbers.
        var measured: @Sendable (String) -> Void = { _ in }
        /// The size the session's program really has, read from its terminal device; nil when that cannot be read.
        var actual: @Sendable (String) -> BackendTerminalSize? = { _ in nil }
        /// On the queue: the session's program has ended, also when that was before this app started (no event tells then).
        var over: @Sendable (String) -> Bool = { _ in false }
        /// Away from the queue: Claude Code is what runs in front in this plain terminal of this Mac.
        var runsClaude: @Sendable (String) -> Bool = { _ in false }
    }

    private final class Running: @unchecked Sendable {
        var cols: Int, rows: Int
        var flow: BackendTerminalRedrawFlow?
        /// Output before the flow begins, and what must follow the finished screen (the program's end).
        var held: [(event: BackendSessionEvent, sequence: UInt64)] = []
        var after: [(event: BackendSessionEvent, sequence: UInt64)] = []
        /// A size that came while this one was being put together.
        var next: (cols: Int, rows: Int)?
        var waiters: [CheckedContinuation<Bool, Never>] = []
        /// The viewers have a screen of the size it has now, and what the program prints goes out to them.
        var shown = false
        /// Such a screen is being made; what came since goes behind it.
        var showing = false, since = ""
        /// The session's saved screen did not come in time: who opens the session waits for it, there is nothing to show.
        var blind = false
        /// A plain terminal that Claude Code has left: its text gets the new size as it is, nobody is asked to draw it.
        var still = false
        /// The program is asked for its drawings once more, because the first pair did not tell how it belongs together: the screen that
        /// pair makes and what came behind it, for when it does not answer.
        var pair: (screen: String, cut: [[UInt32]], since: String)?
        /// An unsolicited whole page is composed through the same engine; no initial resize or retry is needed.
        var unsolicited = false
        let begun = DispatchTime.now()
        var milliseconds: Int { Int((DispatchTime.now().uptimeNanoseconds - begun.uptimeNanoseconds) / 1_000_000) }
        /// Calls to the session host, in order, away from the queue: one line for each session, so that a slow size
        /// of an earlier run cannot arrive after a newer one.
        let work: DispatchQueue
        /// Putting screens together, in order. Not behind a call to the session host that hangs: he sees something meanwhile.
        let paint = DispatchQueue(label: "dev.terminaldeck.native.redraw.paint", qos: .userInteractive)
        /// The last size of this run did not reach the program.
        var failed: (any Error)?
        init(cols: Int, rows: Int, work: DispatchQueue) { self.cols = cols; self.rows = rows; self.work = work }
    }
    /// A size the program does not have although it was given. It stays until the program is seen to have it, a newer
    /// size comes or the session ends.
    private struct Lost { let size: BackendTerminalSize; var tries = 0; var timer = 0 }
    /// A session whose program has not drawn for its size yet: the clean screen from before, for the next try.
    private struct Owed { var base: BackendTerminalKeptScreen; var tries: Int; var planned = false; let begun: DispatchTime; let ended = DispatchTime.now() }

    private let queue: DispatchQueue
    private let actions: Actions
    private let times: BackendTerminalRedrawFlow.Times
    private var running: [String: Running] = [:]
    private var kept: [String: BackendTerminalKeptScreen] = [:]
    private var owed: [String: Owed] = [:]
    private var pressing: Set<String> = []
    private var works: [String: DispatchQueue] = [:]
    /// The size each session's program should have, as last given here.
    private var given: [String: BackendTerminalSize] = [:]
    private var lost: [String: Lost] = [:]
    private var timers = 0
    /// Sessions whose program is not redrawn: they get the size and nothing else.
    private var sizeOnly: Set<String> = []
    private var ended: Set<String> = []
    private var checking: Set<String> = []
    private var counts: [String: Int] = [:]
    /// Plain terminals, and those of them in which Claude Code runs (`isClaude`).
    private var shells: Set<String> = [], guests: Set<String> = []
    /// Whether the program in a session asks to be told when its terminal is looked at. Claude Code does from its start to its
    /// end; without it no plain terminal is looked into. Nil: not seen since this app started.
    private var focus: [String: Bool] = [:]
    /// The end of a chunk that can be the beginning of that request.
    private var tails: [String: String] = [:]
    /// A full-page start split between two reads. Never more than six ASCII bytes per clean session.
    private var pagePrefixes: [String: String] = [:]
    /// One session draws at a time; the others wait in line, a slow one no longer than `times.turn`.
    private var drawing: Running?
    private var line: [(id: String, run: Running)] = []

    init(queue: DispatchQueue, actions: Actions, times: BackendTerminalRedrawFlow.Times = .init()) {
        self.queue = queue; self.actions = actions; self.times = times
    }

    // MARK: On the queue

    func isRunning(_ id: String) -> Bool { running[id] != nil }
    /// The session's clean saved screen, when this app made one.
    func keptScreen(_ id: String) -> BackendTerminalKeptScreen? { kept[id] }
    func count(_ id: String) -> Int { counts[id] ?? 0 }
    func isOwed(_ id: String) -> Bool { owed[id] != nil }
    func isLost(_ id: String) -> Bool { lost[id] != nil }
    private func work(_ id: String) -> DispatchQueue {
        if let work = works[id] { return work }
        let made = DispatchQueue(label: "dev.terminaldeck.native.redraw", qos: .userInteractive)
        works[id] = made
        return made
    }

    // MARK: Claude Code in a plain terminal, started by hand or on another computer through ssh

    /// This plain terminal can have Claude Code in it: its new size goes through `begin`, which looks. `sinceStart`: all it
    /// ever printed came through here.
    func canHoldClaude(_ id: String, sinceStart: Bool = false) -> Bool { kept[id] != nil || running[id] != nil || focus[id] ?? !sinceStart }
    /// Its clean screen is kept here, like that of a Claude Code session.
    func isClean(_ id: String) -> Bool { kept[id] != nil || guests.contains(id) }
    /// Its program asks for the focus, and the cursor stands in Claude Code's text box; while a question stands there instead
    /// of the box, it was seen before (`knew`). No shell and no other program leaves that picture: behind Claude Code's end, or
    /// that of its connection, the cursor is in the shell's line below the box. (Of a program on this Mac the process itself
    /// tells: `Actions.runsClaude`.)
    static func isClaude(_ terminal: Terminal, _ modes: BackendTerminalModes, knew: Bool) -> Bool {
        guard modes.privateModes[1004] == true else { return false }
        return BackendTerminalRedraw.isInTextBox(terminal) ?? knew
    }
    /// On all output. True: Claude Code has just left this plain terminal.
    private func watchFocus(_ id: String, _ text: String) -> Bool {
        let start = "\u{1b}[?1004"
        var all = text
        if let tail = tails.removeValue(forKey: id) { all = tail + text }
        if let escape = all.utf8.suffix(start.utf8.count).lastIndex(of: 0x1b) {
            let end = String(all[escape...])
            if start.hasPrefix(end) { tails[id] = end }
        }
        guard BackendTerminalRedraw.asksForFocus(all) else { return false }
        let on = all.range(of: start + "h", options: .backwards), off = all.range(of: start + "l", options: .backwards)
        if let off { if on.map({ $0.lowerBound < off.lowerBound }) ?? true { focus[id] = false } else { focus[id] = true } } else if on != nil { focus[id] = true }
        guard off != nil, guests.remove(id) != nil else { return false }
        owed[id] = nil // nobody is there to draw it
        return true
    }

    /// Give the session this size. `from`: the size its saved screen has, when known. `shell`: a plain terminal.
    func begin(_ id: String, cols: Int, rows: Int, from: BackendTerminalSize?, shell: Bool = false) {
        if let prefix = pagePrefixes.removeValue(forKey: id) { pass(id, prefix) }
        given[id] = .init(cols: cols, rows: rows); lost[id] = nil; sizeOnly.remove(id)
        if shell { shells.insert(id) }
        if actions.over(id) { ended.insert(id) }
        if let run = running[id] {
            run.unsolicited = false
            run.cols = cols; run.rows = rows
            guard let flow = run.flow else { return } // not begun yet: it begins with this size
            if let tall = BackendTerminalRedraw.tallRows(cols: cols, rows: rows), flow.change(cols: cols, rows: rows, tall: tall) {
                if run.shown { show(id, run) } // it is slow: nobody waits for this size either
                return
            }
            run.next = (cols, rows)
            return
        }
        start(id, Running(cols: cols, rows: rows, work: work(id)), from: from)
    }

    /// This session was looked at and nothing about its size changed: a size that got lost is given again now, a
    /// screen it still owes is tried again unless it was just tried; else its program's size is checked.
    func looked(_ id: String) {
        guard running[id] == nil else { return }
        if lost[id] != nil { giveAgain(id); return }
        guard redraw(id) else { check(id); return }
    }
    private func redraw(_ id: String) -> Bool {
        guard running[id] == nil, let debt = owed[id], let kept = kept[id] else { return false }
        let pause = times.again[min(debt.tries, times.again.count) - 1]
        guard DispatchTime.now() >= debt.ended + .milliseconds(pause) else { return false }
        let run = Running(cols: kept.cols, rows: kept.rows, work: work(id))
        run.shown = true // it is on screen as it is: nothing is held back
        start(id, run, from: nil)
        return true
    }

    // MARK: A size that got lost (24 Dec, 20:12: a session drawn 65 columns wide in a room for 147)

    /// A program that is not redrawn is about to get its size (`BackendPTYManager.decide`), on the returned line.
    func gives(_ id: String, _ size: BackendTerminalSize) -> DispatchQueue {
        given[id] = size; lost[id] = nil; sizeOnly.insert(id)
        return work(id)
    }
    /// It got it. `error`: it did not.
    func gave(_ id: String, _ size: BackendTerminalSize, error: (any Error)?) {
        guard given[id] == size else { return } // a newer one is on its way
        if let error { missed(id, size, error); checkLater(id) }
    }
    /// The call failed: it is given again after a while, for as long as the session lives.
    private func missed(_ id: String, _ size: BackendTerminalSize, _ error: any Error) {
        guard !ended.contains(id), given[id] == size else { return }
        let debt = lost[id] ?? .init(size: size)
        if case BackendSessionFailure.missingSession = error, debt.tries >= times.lost.count - 1 { lost[id] = nil; return } // it is gone
        let wait = times.lost[min(debt.tries, times.lost.count - 1)]
        actions.log("terminal redraw: \(size.cols)x\(size.rows) could not be given (\(Self.reason(error))), tried again in \(Self.seconds(wait))")
        clock(id, debt, wait)
    }
    private func clock(_ id: String, _ debt: Lost, _ wait: Int) {
        var debt = debt
        timers += 1; debt.tries += 1; debt.timer = timers
        lost[id] = debt
        queue.asyncAfter(deadline: .now() + .milliseconds(wait)) { [self, timer = timers] in
            if lost[id]?.timer == timer { giveAgain(id) }
        }
    }
    private func giveAgain(_ id: String) {
        guard running[id] == nil, let debt = lost[id] else { return } // a run under way gives the size itself
        lost[id]!.timer = 0
        let run = Running(cols: debt.size.cols, rows: debt.size.rows, work: work(id))
        run.shown = kept[id] != nil // it is on screen as it is
        if sizeOnly.contains(id) { plain(id, run); return }
        start(id, run, from: nil)
    }
    /// Compares what the program really has with what it was given. The session host does not tell; the program's own
    /// terminal device does.
    private func check(_ id: String) {
        guard let size = given[id], !ended.contains(id), checking.insert(id).inserted else { return }
        work(id).async { [self] in
            let actual = actions.actual(id)
            queue.async { [self] in
                checking.remove(id)
                guard running[id] == nil, given[id] == size, !ended.contains(id) else { return }
                guard let actual, actual != size else { if actual != nil || lost[id]?.timer == 0 { lost[id] = nil }; return }
                if let debt = lost[id], debt.timer != 0 { return } // it is given again soon anyway
                let debt = lost[id] ?? .init(size: size)
                // Something else keeps setting it: no more until it is looked at.
                guard debt.tries < times.lost.count else { lost[id] = nil; return }
                let wait = debt.tries == 0 ? 0 : times.lost[debt.tries - 1]
                actions.log("terminal redraw: \(size.cols)x\(size.rows) given, the program has \(actual.cols)x\(actual.rows); given again" + (wait == 0 ? "" : " in \(Self.seconds(wait))"))
                clock(id, debt, wait)
            }
        }
    }
    private func checkLater(_ id: String) {
        for wait in times.late { queue.asyncAfter(deadline: .now() + .milliseconds(wait)) { [self] in check(id) } }
    }
    private static func seconds(_ milliseconds: Int) -> String { milliseconds % 1_000 == 0 ? "\(milliseconds / 1_000) s" : "\(milliseconds) ms" }
    /// Never the words of a remote error: they can name a session.
    private static func reason(_ error: any Error) -> String {
        let code = (error as NSError).code
        switch error {
        case BackendHOSTFailure.io(let status): return "POSIX status \(status)"
        case BackendSessionFailure.operatingSystem(_, let status): return "POSIX status \(status)"
        default: return "\(type(of: error)) \(code)"
        }
    }

    private func start(_ id: String, _ run: Running, from: BackendTerminalSize?) {
        running[id] = run
        let known = kept[id], clean = owed[id]?.base, shell = shells.contains(id), knew = guests.contains(id)
        if !run.shown {
            queue.asyncAfter(deadline: .now() + .milliseconds(times.hold)) { [self] in
                guard running[id] === run, !run.shown else { return }
                if run.flow == nil { release(id, run) } else { show(id, run) }
            }
        }
        (known == nil ? run.work : run.paint).async { [self] in
            // The program stands on the tall screen (a call carried out late): the same size again would not make it draw.
            let actual = actions.actual(id)
            // A clean screen this app kept, or the session's own.
            var saved = known, sequence: UInt64 = 0
            if saved == nil, let snapshot = actions.snapshot(id) {
                sequence = snapshot.sequence
                saved = BackendTerminalKeptScreen(cols: from?.cols ?? run.cols, rows: from?.rows ?? run.rows, screen: snapshot.screen)
            }
            let opened = saved?.open()
            let state = (saved, opened?.modes, opened?.sheet.isBlank ?? true)
            let claude = !shell || opened.map { Self.isClaude($0.sheet.terminal, $0.modes, knew: knew) || $0.modes.privateModes[1004] == true && actions.runsClaude(id) } ?? false
            queue.async { [self] in open(id, run, saved: state.0, clean: clean, modes: state.1, blank: state.2, after: sequence, actual: actual, claude: claude) }
        }
    }

    /// This Mac's terminal waits for this size. Unless a screen is on its way (it ends with its own mark) nothing will
    /// change: it gets the clean screen of that size when there is one, or else is told to go on with its own text.
    func answer(_ id: String, cols: Int, rows: Int) {
        guard running[id].map({ $0.shown && !$0.showing }) ?? true else { return }
        if let screen = kept[id], screen.cols == cols, screen.rows == rows {
            actions.publish(id, BackendTerminalRedraw.mark(cols: cols, rows: rows, screen: true)
                + BackendTerminalRedraw.clear + "\u{1b}[<99u" + screen.shown(), nil)
        } else {
            actions.publish(id, BackendTerminalRedraw.mark(cols: cols, rows: rows, screen: false), nil)
        }
    }

    private func open(_ id: String, _ run: Running, saved: BackendTerminalKeptScreen?, clean: BackendTerminalKeptScreen?,
                      modes: BackendTerminalModes?, blank: Bool, after sequence: UInt64, actual: BackendTerminalSize?, claude: Bool) {
        guard running[id] === run else { return }
        guard var saved, let modes, var tall = BackendTerminalRedraw.tallRows(cols: run.cols, rows: run.rows) else { plain(id, run); return }
        if actual == .init(cols: run.cols, rows: tall) { tall -= 1 }
        let held = run.held.compactMap { item -> String? in if item.sequence > sequence, case .data(_, let text) = item.event { text } else { nil } }
        // The history was wiped in this moment: his /clear, or only for a drawing of the program's own. Written into the saved
        // screen it would take his text away at once; the redraw takes it as what came while it waits, and judges it.
        let wiped = BackendTerminalRedraw.wipes(held.joined())
        var now = modes
        for text in held { now.scan(Array(text.utf8)); if !wiped { saved.add(text) } }
        // A program with the whole screen to itself draws all of it at any size, and has no history to clean.
        // Nor has one that has not drawn anything yet (a session just started).
        // Looked at now, also when nothing stands there yet: a plain terminal gets its next size alone.
        if shells.contains(id) { focus[id] = now.privateModes[1004] == true }
        guard now.alternate != true, !blank || !held.isEmpty else { plain(id, run); return }
        if shells.contains(id) {
            if claude, focus[id] == true { guests.insert(id) } else {
                guests.remove(id)
                guard kept[id] != nil else { plain(id, run); return } // a plain terminal as ever
                run.still = true // its clean text stays that, though Claude Code has left
            }
        }
        run.held = []
        let flow = BackendTerminalRedrawFlow(base: clean ?? saved, current: clean == nil ? nil : saved, modes: wiped ? modes : now,
                                             cols: run.cols, rows: run.rows, tall: tall, times: times)
        run.flow = flow
        if wiped { for text in held {
            let answer = flow.received(text).answer
            if !run.shown, !answer.isEmpty { run.work.async { [actions] in actions.answer(id, answer) } }
        } }
        if run.blind { run.blind = false; if run.after.isEmpty { show(id, run) } } // at last: his text, before anything is asked
        // Nobody is there to draw (25 Dec: an ended session waited 30 s for it): its text at this size, at once.
        if !run.after.isEmpty || ended.contains(id) || run.still { stop(id, run, flow); return }
        if drawing == nil { draw(id, run, flow) } else { line.append((id, run)) }
    }

    /// The session's saved screen does not come: what the program prints goes out as it is, and this Mac's terminal
    /// goes on with its own text at the new size. A device that opens the session has none and waits for the screen: the
    /// session host's own could be the cleared one.
    private func release(_ id: String, _ run: Running) {
        run.shown = true; run.blind = true
        actions.log("terminal redraw: \(run.cols)x\(run.rows) not drawn after \(run.milliseconds) ms, shown as it is")
        actions.publish(id, BackendTerminalRedraw.mark(cols: run.cols, rows: run.rows, screen: false), nil)
        for item in run.held {
            if case .data(_, let text) = item.event { kept[id]?.add(text) }
            actions.forward(item.event, item.sequence)
        }
    }
    /// Its turn to be asked for its drawings.
    private func draw(_ id: String, _ run: Running, _ flow: BackendTerminalRedrawFlow) {
        drawing = run
        queue.asyncAfter(deadline: .now() + .milliseconds(times.turn)) { [self] in done(run) }
        perform(flow.begin(), id, run)
    }
    private func done(_ run: Running) {
        guard drawing === run else { return }
        drawing = nil
        while !line.isEmpty {
            let next = line.removeFirst()
            if running[next.id] === next.run, let flow = next.run.flow, flow.isWaiting { draw(next.id, next.run, flow); return }
        }
    }

    /// The size alone: what waited goes out, then the program gets its size.
    private func plain(_ id: String, _ run: Running) {
        running[id] = nil; kept[id] = nil; owed[id] = nil
        if !run.shown { for item in run.held { actions.forward(item.event, item.sequence) } } // shown: it went out already
        actions.publish(id, BackendTerminalRedraw.mark(cols: run.cols, rows: run.rows, screen: false), nil)
        let size = BackendTerminalSize(cols: run.cols, rows: run.rows), over = !run.after.isEmpty
        run.work.async { [self] in
            let error = resized(id, size)
            queue.async { [self] in
                wake(run, false)
                guard !over, running[id] == nil, given[id] == size else { return }
                if let error { missed(id, size, error) } else { check(id) }
            }
        }
        for item in run.after { actions.forward(item.event, item.sequence) }
    }
    private func wake(_ run: Running, _ clean: Bool) {
        for waiter in run.waiters { waiter.resume(returning: clean) }
        run.waiters = []
    }

    /// Away from the queue. Nil: the program has it.
    private func resized(_ id: String, _ size: BackendTerminalSize) -> (any Error)? {
        do { try actions.resize(id, size.cols, size.rows); return nil } catch {
            queue.async { [self] in checkLater(id) }
            return error
        }
    }
    private func perform(_ action: BackendTerminalRedrawFlow.Action, _ id: String, _ run: Running) {
        guard let flow = run.flow else { return }
        switch action {
        case .none: return
        case .give(let cols, let rows, let wait):
            run.unsolicited = false // a late tall page now needs the real size, like any managed redraw
            let step = flow.step
            run.work.async { [self] in
                // A size that could not be given: its time runs out at once.
                let error = resized(id, .init(cols: cols, rows: rows))
                queue.async { [self] in
                    guard running[id] === run, run.flow === flow else { return }
                    run.failed = error
                    if error != nil { perform(flow.timedOut(step: step), id, run); return }
                    queue.asyncAfter(deadline: .now() + .milliseconds(wait)) { [self] in
                        guard running[id] === run, run.flow === flow else { return }
                        perform(flow.timedOut(step: step), id, run)
                    }
                }
            }
        case .end:
            let rest = flow.takeRest()
            if run.shown { pass(id, rest) }
            if run.showing { run.since += rest }
            // Nothing was drawn and all of it is on screen already: there is nothing to put together.
            if run.shown, !run.showing, !flow.drewTall, !flow.drewReal { finish(id, run, flow, screen: nil); return }
            let compose = flow.compose(), size = "\(flow.cols)x\(flow.rows)"
            run.paint.async { [self] in
                let (sheet, modes, measure, again) = compose()
                let screen = BackendTerminalRemount.render(sheet.terminal, modes: modes, links: true)
                if let measure { actions.measured("terminal redraw: \(size) \(measure.line)") }
                queue.async { [self, cut = sheet.cut, bare = sheet.bare] in
                    if let again, askAgain(id, run, flow, from: again, screen, cut) { return }
                    finish(id, run, flow, screen: screen, cut: cut, bare: bare)
                }
            }
        }
    }
    /// Its two drawings do not tell how they belong together: it is asked for both once more, before anything is shown (it answers in
    /// some milliseconds; nobody waits longer than `times.hold` in all).
    private func askAgain(_ id: String, _ run: Running, _ flow: BackendTerminalRedrawFlow, from base: BackendTerminalKeptScreen, _ screen: String, _ cut: [[UInt32]]) -> Bool {
        guard running[id] === run, run.flow === flow, run.pair == nil, run.next == nil, run.after.isEmpty, !run.still, !run.showing, !ended.contains(id), run.failed == nil,
              let tall = BackendTerminalRedraw.tallRows(cols: flow.cols, rows: flow.rows) else { return false }
        run.pair = (screen, cut, flow.late)
        actions.log("terminal redraw: \(flow.cols)x\(flow.rows) asked once more, its text changed between the two drawings")
        let next = BackendTerminalRedrawFlow(base: base, current: nil, modes: flow.modes, cols: flow.cols, rows: flow.rows, tall: tall, times: times)
        let answer = next.skip(flow.late)
        if !run.shown, !answer.isEmpty { run.work.async { [actions] in actions.answer(id, answer) } }
        run.flow = next
        perform(next.begin(), id, run)
        return true
    }
    /// The program ended, or took the whole screen for itself.
    private func stop(_ id: String, _ run: Running, _ flow: BackendTerminalRedrawFlow) {
        guard let rest = flow.stop() else { return }
        if run.shown { pass(id, rest) }
        if run.showing { run.since += rest }
        let size = BackendTerminalSize(cols: run.cols, rows: run.rows), over = !run.after.isEmpty // it may have the tall one, or still wait for its turn
        run.work.async { [self] in
            let error = resized(id, size)
            queue.async { [self] in
                if running[id] === run { run.failed = error }
                else if let error, !over, running[id] == nil { missed(id, size, error) }
            }
        }
        perform(.end, id, run)
    }
    /// Output that is shown while the clean screen is still to come.
    private func pass(_ id: String, _ text: String, sequence: UInt64 = 0) {
        guard !text.isEmpty else { return }
        kept[id]?.add(text)
        actions.forward(.data(id: id, text: text), sequence > 0 ? sequence : last)
    }
    /// The sequence of the newest output.
    private var last: UInt64 = 0

    /// It takes longer than anyone should wait: the screen as it is now, at the size it has now.
    private func show(_ id: String, _ run: Running) {
        guard let flow = run.flow, !flow.hasEnded, !run.showing else { return }
        run.showing = true; run.since = ""
        let (cols, rows) = (run.cols, run.rows)
        // Asked once more it is slow: what its first pair of drawings makes, and what it printed since. Its new tall drawing has all of that.
        let pair = flow.drewTall ? nil : run.pair.map { BackendTerminalKeptScreen(cols: flow.base.cols, rows: flow.base.rows, screen: $0.screen, since: $0.since + flow.undrawn, cut: $0.cut) }
        let again = run.shown ? kept[id] : pair, compose = flow.compose()
        if !run.shown { actions.log("terminal redraw: \(cols)x\(rows) not drawn after \(run.milliseconds) ms, shown as it is") }
        run.paint.async { [self] in
            let (sheet, modes) = again?.open() ?? { let made = compose(); return (made.sheet, made.modes) }()
            if sheet.terminal.cols != cols || sheet.terminal.rows != rows { sheet.terminal.resize(cols: cols, rows: rows) }
            let screen = BackendTerminalRemount.render(sheet.terminal, modes: modes, links: true)
            queue.async { [self, cut = sheet.cut, bare = again == nil ? sheet.bare : again?.bareScreen()] in
                guard running[id] === run else { return }
                run.showing = false
                if run.cols != cols || run.rows != rows, !flow.hasEnded {
                    // Another size meanwhile. What was printed since belongs to the screen the next one is made from.
                    if run.shown || again != nil { show(id, run); return }
                    kept[id] = .init(cols: cols, rows: rows, screen: screen, since: run.since, cut: cut, bare: bare)
                    run.shown = true; show(id, run); return
                }
                run.shown = true
                kept[id] = .init(cols: cols, rows: rows, screen: screen, since: run.since, cut: cut, bare: bare)
                counts[id, default: 0] += 1
                give(id, cols, rows, screen + run.since)
                wake(run, true)
            }
        }
    }
    /// The keyboard modes of `screen` replace those the terminal has instead of going on top of them.
    private func give(_ id: String, _ cols: Int, _ rows: Int, _ screen: String) {
        actions.publish(id, BackendTerminalRedraw.mark(cols: cols, rows: rows, screen: true)
            + BackendTerminalRedraw.clear + "\u{1b}[<99u" + screen, counts[id])
    }

    /// `screen`: nil when everything is on screen already.
    private func finish(_ id: String, _ run: Running, _ flow: BackendTerminalRedrawFlow, screen: String?, cut: [[UInt32]] = [], bare: String? = nil) {
        guard running[id] === run else { return }
        running[id] = nil
        let before = owed[id]
        if let pair = run.pair, !flow.drewTall, !flow.drewReal, flow.cols == flow.base.cols, flow.rows == flow.base.rows {
            // Asked once more it did not draw: what it drew before is what there is.
            let since = pair.since + flow.undrawn
            kept[id] = .init(cols: flow.cols, rows: flow.rows, screen: pair.screen, since: since, cut: pair.cut)
            counts[id, default: 0] += 1
            give(id, flow.cols, flow.rows, pair.screen + since)
        } else if let screen {
            kept[id] = .init(cols: flow.cols, rows: flow.rows, screen: screen, since: flow.late, cut: cut, bare: bare)
            counts[id, default: 0] += 1
            give(id, flow.cols, flow.rows, screen + flow.late)
        }
        if run.unsolicited {
            // A late page is now canonical too. Existing resize debt keeps its own retry policy.
            if !flow.drewReal { actions.log("terminal redraw: \(flow.cols)x\(flow.rows) live page unfinished, earlier text kept") }
        } else if flow.drewTall, !flow.stopped {
            owed[id] = nil
            if run.shown || before != nil {
                let since = before?.begun ?? run.begun
                actions.log("terminal redraw: \(flow.cols)x\(flow.rows) made good after \((DispatchTime.now().uptimeNanoseconds - since.uptimeNanoseconds) / 1_000_000) ms")
            }
        } else if shells.contains(id), run.still || !flow.drewReal && !flow.stopped {
            owed[id] = nil; guests.remove(id) // it is not there (any more), and a shell has nothing to make good
        } else if run.after.isEmpty, !ended.contains(id) {
            if before == nil { actions.log("terminal redraw: \(flow.cols)x\(flow.rows) \(flow.stopped ? "cleared and left empty" : flow.drewReal ? "drawn too late" : "unanswered") after \(run.milliseconds) ms, its text from before stays") }
            owed[id] = .init(base: flow.base, tries: (before?.tries ?? 0) + 1, begun: before?.begun ?? run.begun)
            if flow.drewReal || flow.stopped { plan(id) } // it answers, only too late
        } else { owed[id] = nil }
        for item in run.after {
            if case .removed = item.event { forget(id) }
            actions.forward(item.event, item.sequence)
        }
        if let next = run.next, run.after.isEmpty {
            begin(id, cols: next.cols, rows: next.rows, from: nil)
            running[id]?.waiters = run.waiters
            run.waiters = []
        } else {
            wake(run, true)
            // Drawn for it, so it has it, whatever became of the answer.
            if run.after.isEmpty {
                if let error = run.failed, !flow.drewReal { missed(id, .init(cols: flow.cols, rows: flow.rows), error) } else { check(id) }
            }
        }
        done(run)
    }
    private func forget(_ id: String) {
        kept[id] = nil; counts[id] = nil; owed[id] = nil; given[id] = nil; works[id] = nil; sizeOnly.remove(id)
        shells.remove(id); guests.remove(id); focus[id] = nil; tails[id] = nil
        pagePrefixes[id] = nil
    }

    /// The program is alive: it is asked again after a while, a few times; after that only when he looks at it.
    private func plan(_ id: String) {
        guard let debt = owed[id], !debt.planned, debt.tries <= times.again.count else { return }
        owed[id]!.planned = true
        queue.asyncAfter(deadline: .now() + .milliseconds(times.again[debt.tries - 1])) { [self] in
            guard owed[id]?.planned == true else { return }
            owed[id]!.planned = false
            _ = redraw(id)
        }
    }

    /// An event of a session, before it goes out. True: it waits here.
    func absorb(_ event: BackendSessionEvent, sequence: UInt64) -> Bool {
        last = max(last, sequence)
        switch event {
        case .data(let id, let text):
            if !ended.isEmpty { ended.remove(id) }
            let left = watchFocus(id, text)
            if let run = running[id] {
                guard let flow = run.flow else {
                    run.held.append((event, sequence))
                    if run.shown { kept[id]?.add(text) }
                    return !run.shown
                }
                let (action, answer, live) = flow.received(text)
                if run.shown { pass(id, live, sequence: sequence) }
                else if !answer.isEmpty, !run.showing { run.work.async { [actions] in actions.answer(id, answer) } }
                if run.showing { run.since += live }
                if flow.modes.alternate == true, !flow.hasEnded { stop(id, run, flow); return true }
                if left, !flow.hasEnded { run.still = true; stop(id, run, flow); return true }
                if flow.isDrawing { listen(id, run, flow) }
                perform(action, id, run)
                return true
            }
            if owed[id] != nil {
                if text.contains("\u{1b}[3J") { owed[id] = nil } else { plan(id) }
            }
            if kept[id] != nil {
                let prefix = pagePrefixes.removeValue(forKey: id) ?? ""
                let all = prefix.isEmpty ? text : prefix + text
                if BackendTerminalRedraw.beginsDrawing(all) {
                    if let screen = kept[id] { capture(id, screen, .data(id: id, text: all), sequence) }
                    return true
                }
                let held = BackendTerminalRedraw.drawingPrefix(all)
                if held > 0 { pagePrefixes[id] = String(decoding: all.utf8.suffix(held), as: UTF8.self) }
                let plain = held == 0 ? all : String(decoding: all.utf8.dropLast(held), as: UTF8.self)
                if !prefix.isEmpty || held > 0 {
                    pass(id, plain, sequence: sequence); press(id)
                    return true
                }
                kept[id]!.add(text); press(id)
            }
            return false
        case .exit(let id, _), .removed(let id, _):
            if let prefix = pagePrefixes.removeValue(forKey: id) { pass(id, prefix, sequence: sequence) }
            ended.insert(id); lost[id] = nil
            guard let run = running[id] else {
                if case .removed = event { forget(id) } else { owed[id] = nil }
                return false
            }
            run.after.append((event, sequence))
            if let flow = run.flow { stop(id, run, flow) }
            return true
        case .status: return false
        }
    }
    /// Hold a whole redraw and all updates behind it until its exact layout is published. This also prevents the
    /// Mac's live terminal from keeping the old page while the phone's later snapshot happens to look clean.
    private func capture(_ id: String, _ base: BackendTerminalKeptScreen, _ event: BackendSessionEvent, _ sequence: UInt64) {
        let run = Running(cols: base.cols, rows: base.rows, work: work(id))
        run.unsolicited = true; run.held = [(event, sequence)]; running[id] = run
        run.paint.async { [self] in
            let flow = BackendTerminalRedrawFlow.capturing(base, times: times)
            queue.async { [self] in
                guard running[id] === run else { return }
                run.flow = flow
                if (run.cols != base.cols || run.rows != base.rows), let tall = BackendTerminalRedraw.tallRows(cols: run.cols, rows: run.rows) {
                    _ = flow.change(cols: run.cols, rows: run.rows, tall: tall)
                }
                let held = run.held; run.held = []
                for item in held { _ = absorb(item.event, sequence: item.sequence) }
                guard !flow.hasEnded else { return }
                queue.asyncAfter(deadline: .now() + .milliseconds(max(0, times.hold - run.milliseconds))) { [self] in
                    guard running[id] === run, !run.shown, !flow.hasEnded else { return }
                    show(id, run)
                }
                guard run.unsolicited else { return } // a captured tall page now has the normal real-size deadline
                let step = flow.step
                queue.asyncAfter(deadline: .now() + .milliseconds(times.long)) { [self] in
                    guard running[id] === run, run.flow === flow else { return }
                    perform(flow.timedOut(step: step), id, run)
                }
            }
        }
    }
    /// A drawing without marks ends when nothing more comes for a moment.
    private func listen(_ id: String, _ run: Running, _ flow: BackendTerminalRedrawFlow) {
        let pieces = flow.pieces
        for long in [false, true] {
            queue.asyncAfter(deadline: .now() + .milliseconds(long ? times.long : times.quiet)) { [self] in
                guard running[id] === run, run.flow === flow else { return }
                let (action, live) = flow.quiet(pieces: pieces, long: long)
                if run.shown { pass(id, live) }
                if run.showing { run.since += live }
                perform(action, id, run)
            }
        }
    }

    /// Much was printed since: it is written into the kept screen, away from the queue.
    private func press(_ id: String) {
        guard let screen = kept[id], screen.sinceBytes > BackendTerminalKeptScreen.mostSince, pressing.insert(id).inserted else { return }
        let count = screen.since.count
        DispatchQueue.global(qos: .utility).async { [self] in
            let pressed = screen.render(), bare = screen.bareScreen()
            queue.async { [self] in
                pressing.remove(id)
                // Only into the same screen: a redraw in between made a new one.
                if running[id] == nil, kept[id]?.screen == screen.screen { kept[id]!.press(pressed, bare: bare, count: count) }
            }
        }
    }

    func drop(_ id: String) { kept[id] = nil; owed[id] = nil; pagePrefixes[id] = nil }
    func dropAll() { kept = [:]; owed = [:]; guests = []; focus = [:]; tails = [:]; pagePrefixes = [:] }

    // MARK: From anywhere

    /// Returns once the viewers of this session have a screen of its size: true when one was made for it.
    func finished(_ id: String) async -> Bool {
        await withCheckedContinuation { waiter in
            queue.async { [self] in
                if let run = running[id], !run.shown || run.showing || run.blind { run.waiters.append(waiter) } else { waiter.resume(returning: false) }
            }
        }
    }
}
