import AppKit
import SwiftUI
import TerminalDeckNativeCore

/// "Connect your agent" opens a sheet from the Hoot page header:
/// which agent, one Connect button (a Full-control AI-app key named after the agent), the address and the key with Copy,
/// three numbered steps, and the connected agents with last used and a bin.
///
/// The keys are the SAME keys as Settings › AI apps: every change goes through the same owner channels that page's model
/// calls (`ai-apps:state`, `ai-apps:internet`, `ai-apps:create`, `ai-apps:tasks`, `ai-apps:revoke`, see
/// NativeAiAppsSettings.swift `AiAppsSettingsModel`). This door does not use that page's shared model, so a key made here
/// never pops that page's "Key ready" sheet, and that page's own signature changes cannot break this one.
@MainActor
@Observable
final class AgentDoorModel {
    enum Agent: String, CaseIterable, Identifiable {
        case claude, chatgpt, other
        var id: String { rawValue }
        /// The picker's words.
        var label: String {
            switch self {
            case .claude: return "Claude (Duet)"
            case .chatgpt: return "ChatGPT"
            case .other: return "Other"
            }
        }
        /// The key's name, as it shows in Connected agents and in Settings › AI apps.
        var keyName: String {
            switch self {
            case .claude: return "Duet"
            case .chatgpt: return "ChatGPT"
            case .other: return "My agent"
            }
        }
        /// Three short steps, only what the app itself offers.
        var steps: [String] {
            switch self {
            case .claude:
                return ["In Claude or Duet: Plugins › Add › Add custom connector",
                        "Paste the link into Server URL, press Continue, then Add",
                        "Open Terminal Deck in the list and choose Always allow"]
            case .chatgpt:
                return ["In ChatGPT: Settings › Security and login › turn on Developer mode",
                        "At chatgpt.com/plugins choose +, paste the address and choose No Authentication",
                        "In a chat, choose Developer mode from the + menu and pick this app"]
            case .other:
                return ["In your agent, add an MCP server that uses HTTP",
                        "Paste the address",
                        "Use Authorization as the header name and paste the Bearer value"]
            }
        }
        /// Claude's proven dialog and ChatGPT both accept the link that carries the key.
        var keyInAddress: Bool { self != .other }

        /// Claude's custom connector settings also have a header field. The proven Duet flow uses Link.
        var supportsHeader: Bool { self != .chatgpt }
    }

    struct Made: Equatable { let agent: Agent; let id: String; let key: String; let name: String }

    /// "Live" = it called within the last hour.
    static let liveWindow: Double = 3_600_000

    var state: AiAppsState?
    var problem: String?
    var retryAgent: Agent?
    var busy = false
    var canDismiss: Bool { !busy }
    var made: Made?
    var now = Date().timeIntervalSince1970 * 1000

    typealias Invoke = @MainActor (String, [Any?]) async throws -> Any
    @ObservationIgnored private let invoke: Invoke
    @ObservationIgnored private let offersInternet: @MainActor () -> Bool
    @ObservationIgnored private let clock: @MainActor () -> Double
    @ObservationIgnored private let waitForRelay: @MainActor () async throws -> Void

    init(invoke: @escaping Invoke, offersInternet: @escaping @MainActor () -> Bool,
         clock: @escaping @MainActor () -> Double = { Date().timeIntervalSince1970 * 1000 },
         waitForRelay: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(3)) }) {
        self.invoke = invoke
        self.offersInternet = offersInternet
        self.clock = clock
        self.waitForRelay = waitForRelay
    }

    /// The app's own door: the in-process owner channels, the person's plan for the internet road.
    static func live() -> AgentDoorModel {
        AgentDoorModel(invoke: { try await EngineBridge.shared.invoke($0, $1) },
                       offersInternet: { NativeCloudOffers.shows(.aiAppsInternet) })
    }

    /// Every key, newest first (made here or in Settings › AI apps).
    var agents: [AiAccessKey] { (state?.keys ?? []).sorted { $0.createdAt > $1.createdAt } }

    func isLive(_ key: AiAccessKey) -> Bool {
        guard let last = key.lastUsedAt else { return false }
        return now - last < Self.liveWindow
    }

    /// "Used 5 minutes ago", or "Not used yet".
    func lastUsed(_ key: AiAccessKey) -> String {
        guard let last = key.lastUsedAt else { return "Not used yet" }
        return "Used " + AiAppsLines.ago(last, now: now)
    }

    private func baseAddress(for agent: Agent) -> String? {
        if offersInternet(), state?.internetOn == true, state?.connected == true, let base = state?.internetBase {
            return base
        }
        return agent.keyInAddress ? nil : state?.localURL
    }

    /// The address the agent pastes: the relay when ready, or this Mac for a local connector.
    func address(for made: Made) -> String? {
        baseAddress(for: made.agent).map { base in
            made.agent.keyInAddress ? AiAppsSetup.secretLink(base, key: made.key) : base
        }
    }

    func headerSetup(for made: Made) -> (address: String, bearer: String)? {
        guard made.agent.supportsHeader, let address = baseAddress(for: made.agent) else { return nil }
        return (address, "Bearer " + made.key)
    }

    func load() async {
        do {
            let next = AiAppsState.from(CodingAIJSON(try await invoke("ai-apps:state", [])))
            if next == nil { problem = AiAppsCopy.unreadable } else if !busy, retryAgent == nil { problem = nil }
            if let next { state = next }
        } catch {
            problem = CodingAIErrorText.from(error, fallback: "Could not read the keys.")
        }
        now = clock()
    }

    /// Resolve the route first so a connection that cannot be used never mints a new key.
    func connect(_ agent: Agent) async {
        guard !busy else { return }
        busy = true
        defer { busy = false; now = clock() }
        problem = nil
        retryAgent = nil
        let internet = offersInternet()
        if agent.keyInAddress, !internet {
            problem = "\(agent.label) needs an internet connection option on this account."
            retryAgent = agent
            return
        }
        if state == nil { await load() }
        guard state != nil else { retryAgent = agent; return }
        if internet, state?.internetOn != true {
            guard await run("ai-apps:internet", [true]) != nil else { retryAgent = agent; return }
        }
        guard await awaitAddress(for: agent) else { return }
        if made?.agent == agent { return }

        let input: [String: Any] = ["name": agent.keyName, "level": AiAccessLevel.full.rawValue, "askFirst": false, "folders": NSNull(), "agentDoor": true]
        guard let result = await run("ai-apps:create", [input]), let key = result.key, let id = result.id else { return }
        // A route can disappear while the owner is issuing the key. The Retry button keeps this key.
        made = Made(agent: agent, id: id, key: key, name: agent.keyName)
        _ = await run("ai-apps:tasks", [id, true])
        if baseAddress(for: agent) == nil { _ = await awaitAddress(for: agent) }
    }

    private func awaitAddress(for agent: Agent) async -> Bool {
        for _ in 0..<10 {
            if baseAddress(for: agent) != nil { return true }
            guard offersInternet(), state?.internetOn == true else { break }
            do { try await waitForRelay() } catch { return false }
            await load()
        }
        if baseAddress(for: agent) != nil { return true }
        problem = agent.keyInAddress ? "This Mac could not connect to the relay. Try again." : "An address is unavailable. Try again."
        retryAgent = agent
        return false
    }

    /// The bin: the same revoke as Settings › AI apps. The agent stops working at once.
    func revoke(_ id: String) async {
        guard !busy else { return }
        busy = true
        defer { busy = false; now = clock() }
        if await run("ai-apps:revoke", [id]) != nil, made?.id == id { made = nil }
    }

    /// One owner call; its answer's state taken, its refusal shown. Nil when it did not go through.
    private func run(_ channel: String, _ args: [Any?]) async -> AiAppsResult? {
        do {
            let result = AiAppsResult.from(CodingAIJSON(try await invoke(channel, args)))
            if let next = result.state { state = next }
            guard result.ok else { problem = result.message; return nil }
            return result
        } catch {
            problem = CodingAIErrorText.from(error, fallback: "That did not go through.")
            return nil
        }
    }
}

// MARK: - The entry beside Hoot

/// The Hoot header's "Connect your agent" button and its sheet.
struct AgentDoorButton: View {
    @State private var open = false
    var body: some View {
        Button("Connect your agent", systemImage: "link") { open = true }
            .buttonStyle(.bordered)
            .help("Connect your own AI agent (Claude, ChatGPT or another) to this Mac")
            .sheet(isPresented: $open) { AgentDoorPresentation { open = false } }
    }
}

// MARK: - The sheet

/// Each sheet owns its one-time setup value for exactly one presentation.
private struct AgentDoorPresentation: View {
    @State private var model = AgentDoorModel.live()
    let done: () -> Void

    var body: some View { AgentDoorSheet(model: model, watches: true, done: done) }
}

struct AgentDoorSheet: View {
    let model: AgentDoorModel
    /// Live only: follow key changes made elsewhere (Settings, an agent's last call).
    var watches = false
    let done: () -> Void
    @State private var agent: AgentDoorModel.Agent = .claude
    @State private var changed: EngineSubscription?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Connect your agent").font(.headline)
                Spacer()
                NativeSessionButton("Done", action: done)
                    .buttonStyle(.bordered)
                    .disabled(!model.canDismiss)
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Which agent?").font(.callout)
                        Picker("Which agent?", selection: $agent) {
                            ForEach(AgentDoorModel.Agent.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented).nativeUIGGreyControl()
                        .labelsHidden()
                        .fixedSize()
                    }
                    if let problem = model.problem, model.retryAgent == nil || model.retryAgent == agent {
                        NativeCodingAINotice(tone: .error, text: problem)
                    }
                    if let made = model.made, made.agent == agent, model.address(for: made) != nil {
                        AgentDoorMade(made: made, model: model)
                    } else {
                        let retry = model.retryAgent == agent || model.made?.agent == agent
                        NativeSessionButton(model.busy ? "Connecting…" : retry ? "Try Again" : "Connect") {
                            let selected = agent
                            Task { await model.connect(selected) }
                        }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.busy)
                    }
                    if !model.agents.isEmpty { AgentDoorList(model: model) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .interactiveDismissDisabled(!model.canDismiss)
        .frame(width: 520, height: 560)
        .background(NativeSettingsStyle.page)
        .task { await model.load() }
        .task {
            // The green dot and "used ... ago" move on while the sheet is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                model.now = Date().timeIntervalSince1970 * 1000
            }
        }
        .onAppear {
            guard watches, changed == nil else { return }
            changed = EngineBridge.shared.on("ai-apps:changed") { [model] _ in Task { await model.load() } }
        }
        .onDisappear {
            changed?.cancel(); changed = nil
            // The key is shown this once: closing the sheet forgets it.
            model.made = nil; model.problem = nil
        }
    }

}

/// Keep the proven one-link flow first; optional headers appear only for compatible connectors.
private struct AgentDoorMade: View {
    let made: AgentDoorModel.Made
    let model: AgentDoorModel
    @State private var showHeader = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if made.agent.keyInAddress, let link = model.address(for: made) {
                AgentDoorValue(label: "Link", value: link, id: "address", secret: true)
                Text("Keep this link secret. It’s shown only once.").font(.caption).foregroundStyle(.secondary)
            } else if let setup = model.headerSetup(for: made) {
                headerValues(address: setup.address, bearer: setup.bearer)
                Text("Keep the Bearer value secret. It’s shown only once.").font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(made.agent.steps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)").fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 4)
            if made.agent.keyInAddress, let setup = model.headerSetup(for: made) {
                DisclosureGroup("Claude connector with a header field", isExpanded: $showHeader) {
                    VStack(alignment: .leading, spacing: 8) {
                        headerValues(address: setup.address, bearer: setup.bearer)
                        Text("Use Authorization as the header name. Keep the Bearer value secret.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    private func headerValues(address: String, bearer: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            AgentDoorValue(label: "Address", value: address, id: "server-address")
            AgentDoorValue(label: "Bearer", value: bearer, id: "key", secret: true)
        }
    }
}

@MainActor
enum AgentDoorClipboard {
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func copy(_ value: String, secret: Bool, to board: NSPasteboard = .general, expiresAfter: Duration = .seconds(90))
        -> (copied: Bool, expiry: Task<Void, Never>?) {
        let item = NSPasteboardItem()
        guard item.setString(value, forType: .string) else { return (false, nil) }
        if secret {
            _ = item.setData(Data(), forType: concealed)
            _ = item.setData(Data(), forType: transient)
        }
        board.clearContents()
        guard board.writeObjects([item]) else { return (false, nil) }
        guard secret else { return (true, nil) }

        let generation = board.changeCount
        return (true, Task { @MainActor in
            do { try await Task.sleep(for: expiresAfter) } catch { return }
            // The pasteboard may now contain something the person copied elsewhere.
            if board.changeCount == generation { board.clearContents() }
        })
    }
}

/// Credential copy goes through the expiring pasteboard path, including keyboard and accessibility activation.
private struct AgentDoorValue: View {
    let label: String
    let value: String
    let id: String
    var secret = false
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.callout).frame(width: 64, alignment: .leading)
            Group {
                if secret { text } else { text.textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            NativeSessionButton(copied ? "Copied" : "Copy") {
                copied = AgentDoorClipboard.copy(value, secret: secret).copied
                Task {
                    try? await Task.sleep(for: .milliseconds(1600))
                    copied = false
                }
            }
            .accessibilityIdentifier("agent-door-copy-\(id)")
        }
    }

    private var text: some View {
        Text(value).font(.system(.callout, design: .monospaced)).lineLimit(1).truncationMode(.middle)
    }
}

/// "Connected agents": one line each: a green dot while it called within the hour, the name, last used, the bin.
private struct AgentDoorList: View {
    let model: AgentDoorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Connected agents").font(.callout)
            ForEach(model.agents) { key in
                HStack(spacing: 10) {
                    Circle()
                        .fill(model.isLive(key) ? DeckTokens.good : Color.secondary.opacity(0.25))
                        .frame(width: 8, height: 8)
                        .accessibilityLabel(model.isLive(key) ? "Active" : "Quiet")
                    Text(key.name).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(model.lastUsed(key)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Button { Task { await model.revoke(key.id) } } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                        .disabled(model.busy)
                        .help("Disconnect \(key.name)")
                        .accessibilityLabel("Disconnect \(key.name)")
                }
                .frame(minHeight: 28)
            }
        }
    }
}
