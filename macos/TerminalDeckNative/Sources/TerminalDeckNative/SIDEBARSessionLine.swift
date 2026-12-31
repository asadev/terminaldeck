import AppKit
import SwiftUI
import TerminalDeckNativeCore

// A session row in the side panel, drawn as the phone's side panel draws it (Asad, 29 Oct, with both pictures: the
// phone's "this way profiles and titles look good", the Mac's "do the same for the Mac app too, they are too
// separate"): one picture (who works in it, with its project's badge on the corner), then the session's own name,
// and under it "Agent · AI". The Mac keeps its status dot and its "…", at the row's end.

/// What a session row says: the same title and line the paired phones show for it.
enum SIDEBARSessionLine {
    /// The session's own name, as the phones get it: a name given here (or announced), else the session's title
    /// from `session:list`, else the rail's; an empty one is its folder's name. Never the page's "Session 2", which
    /// stands in for a session still named after its folder.
    static func title(given: String?, own: String?, rail: String, folder: String?, retained: String? = nil) -> String {
        SessionNames.shown(given: given, own: own, rail: rail, folder: folder, retained: retained)
    }

    static func jobTitle(_ title: String) -> String { SessionNames.jobTitle(title) }

    /// Origin groups are not projects. Their old generic Hoot label must not become the window's subtitle.
    static func originSubtitle(group: String, title: String, sessionTitle: String?, starter: String?) -> String {
        guard !group.hasPrefix("/") else { return title }
        if let starter, !starter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Started by " + starter }
        if let sessionTitle, let arrow = sessionTitle.range(of: " → "),
           sessionTitle.range(of: " · ", range: arrow.upperBound..<sessionTitle.endIndex) != nil {
            return "Started by " + sessionTitle[..<arrow.lowerBound]
        }
        // A generic origin is not evidence that Hoot was the starter.
        return group == "hoot-started" || title == "Started by Hoot" ? "" : title
    }

    /// C20 (23 Dec): the name the tab strip and the window title give a session tab: the side panel's own name for it,
    /// so one session has one name on every screen and device. The page's title is a stand-in: "Session 1", or (24 Dec)
    /// words it read off the terminal's screen ("to start a session…"). nil keeps the tab's title: it is the side
    /// panel's name already, or nothing better is known yet.
    static func standIn(_ tabTitle: String, given: String?, own: String?, folder: String?, retained: String? = nil) -> String? {
        let known = [given, retained.flatMap { isPlaceholder($0) ? nil : $0 }, own, folder]
            .contains { !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
        guard known else { return nil }
        let name = title(given: given, own: own, rail: tabTitle, folder: folder, retained: retained)
        return name == tabTitle ? nil : name
    }

    /// A list's own label without the number it gave: "Desk App · Session 2" is "Desk App", a bare "Session 2" says nothing.
    static func unnumbered(_ label: String) -> String {
        let text = label.replacingOccurrences(of: #"(^|\s+·\s+)Session [0-9]+$"#, with: "", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled session" : text
    }

    /// The side panel's name of a session by its id; `page` is the hidden page's title for it. nil: nothing but the
    /// page's number is known.
    @MainActor
    static func name(of id: String, page: String?, store: SIDEBARProjectStore) -> String? {
        let known: [String?] = [NativeSessionNames.shared.names[id], store.sessionTitles[id], store.sessionProjects[id]?.cwd,
                               NativeSessionRailContinuity.shared.title(id).flatMap { isPlaceholder($0) ? nil : $0 },
                               page.flatMap { isPlaceholder($0) ? nil : $0 }]
        guard known.contains(where: { !($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }) else { return nil }
        return title(SidebarItem(id: id, title: page ?? "", kind: .session), store: store)
    }

    private static func isPlaceholder(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).range(of: #"^Session [0-9]+$"#, options: .regularExpression) != nil
    }

    @MainActor
    static func title(_ session: SidebarItem, store: SIDEBARProjectStore) -> String {
        let given = NativeSessionNames.shared.names[session.id]
        let folder = store.sessionProjects[session.id]?.cwd ?? nil
        let shown = title(given: given, own: store.sessionTitles[session.id], rail: session.title, folder: folder,
                          retained: NativeSessionRailContinuity.shared.title(session.id))
        // LANDING-FIX-3: a session still named after its project's folder reads as the project ("CRM", not
        // "ClaudeCRM"); a name he gave stays exactly as he gave it.
        return given?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? shown
            : NativeProjectNames.sessionTitle(shown, folder: folder, registry: store.projects.isEmpty ? nil : store.projects)
    }

    /// The AI or shell name, written in full beneath the session title.
    static func aiName(_ provider: String?) -> String? {
        let id = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !id.isEmpty else { return nil }
        return ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini", "shell": "Shell", "powershell": "PowerShell", "pwsh": "PowerShell"][id] ?? id.capitalized
    }

    /// "Decker · Claude Code"; no agent means just the AI or shell name.
    static func subtitle(agent: String?, ai: String?) -> String? {
        let agent = agent?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ai = ai?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if agent.isEmpty { return ai.isEmpty ? nil : ai }
        return ai.isEmpty || ai == agent ? agent : agent + " · " + ai
    }

    /// Small fixes item 5: the second line of a session that runs on another machine, a Cloud row and a live one alike:
    /// "Claude Code · Mac mini" (the AI, a middle dot, the machine). No tag.
    static func machineLine(ai: String?, machine: String) -> String {
        [ai, machine].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The machine a session tab runs on: its name for a `machine <id> <session>` tab ("Another Mac" while the name is
    /// not known yet); nil for this Mac's own and a server's shell.
    static func machineName(_ tabId: String, names: [String: String]) -> String? {
        guard let id = SessionTarget(tabId: tabId)?.machineId else { return nil }
        let name = names[id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty || name == id ? "Another Mac" : name
    }
}

/// Session rows in the side panel (Asad, 15 Nov: "only keep session names and chat and terminal icon to identify
/// session type only which will be also very simple liner icon"; DESIGN-SESSION-ROWS SR-1 to SR-8): a session row is
/// this one outline glyph and the session's name. No agent or project picture, no AI, no machine, no tool marks.
struct SIDEBARSessionTypeIcon: View {
    /// A chat session; anything else (an AI in a terminal, a shell) is a terminal.
    let chat: Bool
    var onAccent = false
    /// 18 Nov (Asad: "if something is running inside a session, so it can keep blinking"): the session's AI is at work.
    var working = false
    static let size: CGFloat = 14
    /// SR-2: the outline symbols, never the filled ones. (The terminal is drawn by `DeckPromptGlyph`, without its box.)
    static func symbol(chat: Bool) -> String { chat ? "bubble.left" : "terminal" }
    static func words(chat: Bool) -> String { chat ? "Chat" : "Terminal" }
    /// A row's own status word says the AI in it is working.
    static func working(status: String?) -> Bool { StatusMeaning(status) == .working }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.nativePresentationRunning) private var running

    var body: some View {
        if DeckWorkingBreathView.breathes(on: working, reduceMotion: reduceMotion, running: running) {
            DeckWorkingBreath(content: glyph.accessibilityHidden(true))
                .frame(width: 18, height: 18)
                .accessibilityElement()
                .accessibilityLabel(Self.words(chat: chat) + ", working")
        } else {
            glyph.accessibilityLabel(Self.words(chat: chat) + (working ? ", working" : ""))
        }
    }

    private var glyph: some View {
        Group {
            if chat {
                Image(systemName: Self.symbol(chat: true))
                    .symbolVariant(.none)
                    .font(.system(size: Self.size, weight: .regular))
            } else {
                DeckPromptGlyph().stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
        }
        .foregroundStyle(onAccent ? AnyShapeStyle(Color.white.opacity(working ? 1 : 0.85))
                         : working ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        .frame(width: 18, height: 18)
    }
}

/// The terminal's mark (Asad, 18 Nov: "don't give this full box ... only that arrow shape and line under that ...
/// make that one bigger"): a prompt chevron and an underline, 14 x 9, centred. Stroked at 1.6 it weighs the same as
/// the chat bubble's outline beside it.
struct DeckPromptGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let width: CGFloat = 14, height: CGFloat = 9
        let x = rect.midX - width / 2, y = rect.midY - height / 2
        var path = Path()
        path.move(to: CGPoint(x: x, y: y))
        path.addLine(to: CGPoint(x: x + 6, y: y + height / 2))
        path.addLine(to: CGPoint(x: x, y: y + height))
        path.move(to: CGPoint(x: x + 8, y: y + height))
        path.addLine(to: CGPoint(x: x + width, y: y + height))
        return path
    }
}

/// A slow breath (opacity 1 to 0.35 and back, 1.1 s each way) while something is at work. Still with Reduce Motion.
/// 25 Dec: the breath belongs to the glyph's own layer (as `SessionStatusDot`'s pulse does), so the window server runs it.
/// A repeating SwiftUI animation made the whole window's view tree update on every display frame while any session worked.
struct DeckWorkingBreath<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> DeckWorkingBreathView { DeckWorkingBreathView(NSHostingView(rootView: content)) }
    func updateNSView(_ view: DeckWorkingBreathView, context: Context) {
        (view.glyph as? NSHostingView<Content>)?.rootView = content
    }
}

final class DeckWorkingBreathView: NSView {
    static let key = "session-working-breath"
    static let low: Float = 0.35
    static let seconds: CFTimeInterval = 1.1
    let glyph: NSView

    init(_ glyph: NSView) {
        self.glyph = glyph
        super.init(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        wantsLayer = true
        glyph.frame = bounds
        glyph.autoresizingMask = [.width, .height]
        addSubview(glyph)
    }
    required init?(coder: NSCoder) { return nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }   // the row underneath keeps every click
    // A layer loses its animations when the view leaves the window; put the breath back when it returns.
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); breathe() }

    private func breathe() {
        guard let layer else { return }
        layer.removeAnimation(forKey: Self.key)
        guard window != nil else { return }
        layer.add(Self.animation(), forKey: Self.key)
    }
    static func breathes(on: Bool, reduceMotion: Bool, running: Bool) -> Bool { on && !reduceMotion && running }
    static func animation() -> CABasicAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = Float(1); fade.toValue = low
        fade.duration = seconds
        fade.autoreverses = true
        fade.repeatCount = .infinity
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.isRemovedOnCompletion = false
        return fade
    }
    var isBreathing: Bool { layer?.animation(forKey: Self.key) != nil }
}

/// SR-6: the one signal a session row keeps: a small orange dot while the session needs him (an approval or an
/// answer, or a page waiting for him); nothing in any other state. A waiting page's dot is its own click, which
/// opens that page; the row under it keeps opening the session.
struct SIDEBARNeedsYouDot: View {
    let needsYou: Bool
    var waitingPage: String? = nil
    var onAccent = false
    static func needsYou(status: String?) -> Bool { StatusMeaning(status) == .needsInput }

    var body: some View {
        if let waitingPage {
            Button { NativeWaitingPages.open(waitingPage) } label: { dot.frame(width: 16, height: 16).contentShape(.rect) }
                .buttonStyle(.plain).help(NativeWaitingPages.words).accessibilityLabel(NativeWaitingPages.words)
        } else if needsYou {
            dot.help("Needs you").accessibilityLabel("Needs you")
        }
    }

    private var dot: some View {
        Circle().fill(onAccent ? Color.white : Color(nsColor: .systemOrange)).frame(width: 8, height: 8)
    }
}

/// One session picture for sidebars, history, search, project cards and pickers.
struct SIDEBARSessionPicture: View {
    let agent: AGTAgent?
    let provider: String?
    let project: PROJProject?
    var onAccent = false
    var size: CGFloat = 26
    var chat = false
    var surface: Color = DeckTokens.frame
    var mutedSelected = false

    var body: some View {
        Group {
            if let agent {
                if agent.isHoot || AGTAgentsStore.shared.profiles.first(where: { $0.id == (agent.profileID ?? agent.id) })?.icon.flatMap(AGTIcon.parse) != nil {
                    AgentAvatar(agent: agent, size: size)
                } else {
                    let initials = String(agent.name.split(whereSeparator: { $0.isWhitespace }).prefix(2).compactMap(\.first)).uppercased()
                    Text(initials.isEmpty ? "?" : initials)
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(AgentColour.color(id: agent.profileID ?? agent.id, chosen: agent.iconColour, icon: agent.icon))
                        .frame(width: size, height: size)
                        .background(DeckTokens.avatarTile, in: .rect(cornerRadius: size * 0.28))
                }
            } else {
                Image(systemName: chat ? "bubble.left" : "terminal")
                    .font(.system(size: size * 0.58, weight: .regular))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .overlay(alignment: .bottomTrailing) {
            if let project, project.id != PROJProjects.independentID {
                let badge = (size * 0.52).rounded()
                ProjectLogoView(project: project, size: badge)
                    .padding(1.5)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: max(3, badge * 0.25) + 1.5, style: .continuous)
                        shape.fill(onAccent ? Color.accentColor : surface)
                            .overlay { if mutedSelected { shape.fill(Color.primary.opacity(0.12)) } }
                    }
                    .offset(x: size * 0.2, y: size * 0.2)
                    .help(project.name)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Reads the same identities the phone receives. A missing owner stays a plain session.
@MainActor
struct NativeSessionRowIdentity {
    let agent: AGTAgent?
    let project: PROJProject?
    let provider: String?
    let chat: Bool
    private static var turnAgents: [String: AGTAgent]?

    private static func agentsThisTurn() -> [String: AGTAgent] {
        if let turnAgents { return turnAgents }
        let agents = SIDEBARSessionAgents.all()
        turnAgents = agents
        // Search can show a hundred hits; build the directory once for the whole view update.
        Task { @MainActor in turnAgents = nil }
        return agents
    }

    init(id: String, folder: String? = nil, provider: String? = nil, chat: Bool = false,
         agent: AGTAgent? = nil, project: PROJProject? = nil) {
        let store = SIDEBARProjectStore.shared
        self.agent = agent ?? AGTAgentsStore.shared.sender(of: id)
            ?? NativeSessionRailContinuity.shared.agent(id) ?? Self.agentsThisTurn()[id]
        self.provider = provider ?? store.sessionProviders[id]
        self.chat = chat || store.sessionChats.contains(id)
        let location = store.sessionProjects[id]
        let projectID = PROJProjects.resolve(projectID: project?.id ?? location?.projectID,
                                             folder: folder ?? location?.cwd, projects: store.projects)
        self.project = projectID == PROJProjects.independentID ? nil : project ?? store.projects.first { $0.id == projectID }
    }

    var subtitle: String? { SIDEBARSessionLine.subtitle(agent: agent?.name, ai: SIDEBARSessionLine.aiName(provider)) }

    func picture(size: CGFloat = 26, surface: Color = DeckTokens.card) -> some View {
        SIDEBARSessionPicture(agent: agent, provider: provider, project: project, size: size, chat: chat, surface: surface)
    }
}
