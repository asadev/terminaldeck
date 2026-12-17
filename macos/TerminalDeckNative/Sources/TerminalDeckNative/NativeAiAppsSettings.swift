import AppKit
import SwiftUI
import TerminalDeckNativeCore

/// Settings → AI apps (15 Nov 2026, items 51 and 60; design: notes/review-20261115/DESIGN.md section 6 "AI APPS").
///
/// Group 1: "Let AI apps use this Mac" (the keys' internet switch: the relay forwards to this Mac only while it is on)
/// and "Connection address", the ONE address through our own server, with Copy; the address on this Mac only in its
/// info popover; the address row only while the switch is on (DESIGN-FIXES A-2). Group 2 "Keys": one row per key (its
/// NAME only, what it may do, the date and time it was made at the right, chevron to its page); keys with the same name
/// are told apart by that date and time alone (DESIGN-FIXES A-1); "+ New key" last. Built only from the Settings kit (DeckSettingsKit).
/// Every control calls the channel it always called (`ai-apps:*`).
struct NativeAiAppsSettings: View {
    @State private var model = AiAppsSettingsModel.shared

    var body: some View {
        DeckSettingsScaffold(title: "AI apps") {
            if let state = model.state {
                AiAppsPageGroups(state: state, model: model)
            } else {
                DeckSettingsGroup {
                    if let problem = model.problem { DeckSettingsProblem(text: problem) }
                    else { DeckSettingsProblem(text: "Reading the keys…", warn: false) }
                }
            }
            // WhatsApp agents (DESIGN-WHATSAPP section 2): the new LAST group; the groups above are unchanged.
            NativeWhatsAppSettingsGroup()
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                model.now = Date().timeIntervalSince1970 * 1000
            }
        }
    }
}

/// The page's two groups for one state (also drawn by AIAppsPictures).
struct AiAppsPageGroups: View {
    let state: AiAppsState
    let model: AiAppsSettingsModel
    @State private var openKey: AiAccessKey?

    var body: some View {
        if NativeCloudOffers.shows(.aiAppsInternet) {
        DeckSettingsGroup {
            DeckSettingsToggleRow("Let AI apps use this Mac", info: AiAppsLines.switchInfo,
                                  isOn: Binding(get: { state.internetOn }, set: { model.setInternet($0) }))
                .disabled(model.busy)
            if state.internetOn {
                DeckSettingsRow("Connection address", subtitle: state.internetBase,
                                info: AiAppsLines.addressInfo(localURL: state.localURL),
                                state: state.internetBase == nil ? "Not connected" : nil) {
                    if let address = state.internetBase { AiCopyButton(id: "address", value: address) }
                }
            }
            if state.internetOn, state.internetBase != nil, !state.connected {
                DeckSettingsProblem(text: "Not connected to the server right now. It reconnects by itself.")
            }
            if let problem = model.problem ?? state.problem { DeckSettingsProblem(text: problem) }
        }
        }
        DeckSettingsGroup("Keys") {
            ForEach(state.keys) { key in
                DeckSettingsLinkRow(title: key.name, subtitle: AiAppsLines.mayDo(key),
                                    value: AiAppsLines.madeAt(key.createdAt)) { openKey = key }
                    .disabled(model.busy)
            }
            DeckSettingsButtonRow(title: "+ New key") { model.making = true }
                .disabled(model.busy)
        }
        .sheet(item: $openKey) { key in
            NativeAIKeySettingsEditor(key: key, state: state, model: model) { openKey = nil }
        }
        // Open while a key is being made or a made key waits to be copied (also one Hoot made).
        .sheet(isPresented: Binding(get: { model.making || model.made != nil }, set: { if !$0 { model.making = false; model.made = nil } })) {
            AiNewKeySheet(state: state, model: model) { model.making = false; model.made = nil }
        }
    }
}

/// "+ New key": the form, then the key shown once with its setup.
private struct AiNewKeySheet: View {
    let state: AiAppsState
    let model: AiAppsSettingsModel
    let done: () -> Void
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(model.made == nil ? "New key" : "Key ready").font(.headline)
                Spacer()
                NativeSessionButton(model.made == nil ? "Cancel" : "Done", action: done).buttonStyle(.bordered)
            }.padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = model.problem { NativeCodingAINotice(tone: .error, text: problem) }
                    if let made = model.made { AiNewKeyMade(made: made, state: model.state ?? state, model: model) }
                    else { AiNewKeyForm(folders: state.folders, model: model) }
                }.padding(16)
            }
        }
        .frame(width: 560, height: 520)
        .background(NativeSettingsStyle.page)
    }
}

// MARK: - Rows

/// A label with its help line and ⓘ (`Row` in the web controls).
private struct AiLabel: View {
    let label: String
    let help: String?
    var more: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(label)
                if let more { NativeCodingAIInfo(label: label, text: more) }
            }
            if let help {
                Text(help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(help)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }
}

private struct AiSwitchRow: View {
    let label: String
    let help: String
    let more: String
    let isOn: Bool
    let disabled: Bool
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { onChange($0) })) {
            AiLabel(label: label, help: help, more: more)
        }
        .toggleStyle(.switch)
        .disabled(disabled)
    }
}

/// `CopyButton`: Copy → Copied (or "Select and copy it by hand") for a moment.
private struct AiCopyButton: View {
    let id: String
    let value: String
    @State private var copied: String?

    var body: some View {
        NativeSessionButton(copied == id ? "Copied" : copied == "\(id):failed" ? "Select and copy it by hand" : "Copy") {
            let board = NSPasteboard.general
            board.clearContents()
            copied = board.setString(value, forType: .string) ? id : "\(id):failed"
            let mark = copied
            Task {
                try? await Task.sleep(for: .milliseconds(1600))
                if copied == mark { copied = nil }
            }
        }
        .help("Copy to the clipboard")
    }
}

/// The actual key editor used by the sheet and hidden render driver.
/// No sheet/window is created here; the caller owns presentation and dismissal.
struct NativeAIKeySettingsEditor: View {
    let originalKey: AiAccessKey
    let originalState: AiAppsState
    let model: AiAppsSettingsModel
    let done: () -> Void
    @State private var revoking: Bool
    @State private var name: String

    init(key: AiAccessKey, state: AiAppsState, model: AiAppsSettingsModel,
         initiallyRevoking: Bool = false, done: @escaping () -> Void) {
        originalKey = key
        originalState = state
        self.model = model
        self.done = done
        _revoking = State(initialValue: initiallyRevoking)
        _name = State(initialValue: key.name)
    }
    private var state: AiAppsState { model.state ?? originalState }
    private var key: AiAccessKey { state.keys.first { $0.id == originalKey.id } ?? originalKey }

    var body: some View {
            VStack(spacing: 0) {
                HStack {
                    Text(key.name).font(.headline)
                    Spacer()
                    NativeSessionButton("Done", action: done).buttonStyle(.bordered)
                }.padding(16)
                Divider()
                ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let problem = model.problem {
                        NativeCodingAINotice(tone: .error, text: problem)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Name").font(.callout)
                        HStack {
                            NativeSessionTextField("Name", text: $name)
                                .labelsHidden()
                                .disabled(model.busy)
                                .onChange(of: name) { _, value in if value.count > 60 { name = String(value.prefix(60)) } }
                            NativeSessionButton("Rename") { model.rename(key.id, name.trimmingCharacters(in: .whitespaces)) }
                                .disabled(model.busy || name.trimmingCharacters(in: .whitespaces).isEmpty
                                          || name.trimmingCharacters(in: .whitespaces) == key.name)
                        }
                    }

                    AiLevelPicker(level: Binding(get: { key.level }, set: { model.setLevel(key.id, $0) }), disabled: model.busy)

                    AiSwitchRow(label: "Your tasks", help: AiAppsLines.tasksHelp(key.tasks, limited: key.folders != nil),
                                more: AiAppsLines.tasksMore, isOn: key.tasks, disabled: model.busy) { model.setTasks(key.id, $0) }

                    AiSwitchRow(label: "Compact tool list", help: "Show the everyday tools first.",
                                more: "All other allowed tools stay available through tools_describe and tools_run.",
                                isOn: key.compact, disabled: model.busy) { model.setCompact(key.id, $0) }

                    AiFolderPicker(available: state.folders, chosen: key.folders, busy: model.busy) { model.setFolders(key.id, $0) }

                    AiNotifyBlock(key: key, model: model)

                    if let subs = state.subscriptions[key.id], !subs.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Pushes this app asked for").font(.callout)
                            ForEach(subs) { sub in
                                HStack(alignment: .top) {
                                    Text(AiAppsLines.subscription(sub, now: model.now))
                                        .font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 8)
                                    NativeSessionButton("Stop") { model.stopPush(key.id, sub.id) }.disabled(model.busy)
                                }
                            }
                        }
                    }

                    if revoking {
                        HStack {
                            Text("Revoke “\(key.name)”? The app stops working right away.")
                            Spacer(minLength: 8)
                            NativeSessionButton("Revoke", role: .destructive) { model.revoke(key.id) }.disabled(model.busy)
                            NativeSessionButton("Keep it") { revoking = false }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Revoke \(key.name)")
                    } else {
                        NativeSessionButton("Revoke…", role: .destructive) { revoking = true }.disabled(model.busy)
                    }
                }
                .padding(16)
                }
            }.frame(width: 560, height: 520)
        .background(NativeSettingsStyle.page)
        .onChange(of: key.name) { _, value in name = value }
        .onChange(of: model.state?.keys.contains(where: { $0.id == originalKey.id })) { _, exists in
            if exists == false { done() }
        }
    }
}

/// "What it may do": the three levels, and the chosen one's help.
private struct AiLevelPicker: View {
    @Binding var level: AiAccessLevel
    let disabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("What it may do").font(.callout)
            Picker("What this key may do", selection: $level) {
                ForEach(AiAccessLevel.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).nativeUIGGreyControl()
            .labelsHidden()
            .fixedSize()
            .disabled(disabled)
            Text(level.help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Where it may start sessions": the summary and Choose…, or the ticks with Save/Cancel.
private struct AiFolderPicker: View {
    let available: [String]
    let chosen: [String]?
    let busy: Bool
    let onSave: ([String]?) -> Void
    @State private var editing = false
    @State private var picked: Set<String> = []

    private var all: [String] {
        var seen = Set<String>()
        return ((chosen ?? []) + available).filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Where it may start sessions").font(.callout)
            if !editing {
                HStack {
                    Text(AiAppsLines.folders(chosen)).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    NativeSessionButton("Choose…") {
                        picked = Set(chosen ?? [])
                        editing = true
                    }
                    .disabled(busy || all.isEmpty)
                    .help(all.isEmpty ? "Open a project first" : "")
                }
            } else {
                Text("Tick none for any project. This decides where it may start one, not what that session can touch.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(all, id: \.self) { folder in
                    Toggle(isOn: Binding(get: { picked.contains(folder) },
                                         set: { if $0 { picked.insert(folder) } else { picked.remove(folder) } })) {
                        Text(folder).font(.system(.callout, design: .monospaced))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(busy)
                }
                HStack {
                    NativeSessionButton("Save") {
                        onSave(picked.isEmpty ? nil : all.filter(picked.contains))
                        editing = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                    NativeSessionButton("Cancel") { editing = false }
                }
            }
        }
        .onChange(of: chosen) { _, value in picked = Set(value ?? []) }
    }
}

/// "Notify this app": Off / When it asks / Webhook, and for a webhook its address, Test and secret.
private struct AiNotifyBlock: View {
    let key: AiAccessKey
    let model: AiAppsSettingsModel
    @State private var mode: AiNotifyMode = .wait
    @State private var url = ""
    @State private var secret: String?
    @State private var tested: (ok: Bool, message: String)?
    @State private var testing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Notify this app").font(.callout)
            Picker("How this app hears about its sessions", selection: Binding(get: { mode }, set: { choose($0) })) {
                ForEach(AiNotifyMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented).nativeUIGGreyControl()
            .labelsHidden()
            .fixedSize()
            .disabled(model.busy)
            Text(mode.help).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if mode == .webhook {
                HStack {
                    NativeSessionTextField("https://…", text: $url)
                        .labelsHidden()
                        .accessibilityLabel("Notify this app")
                        .disabled(model.busy)
                    NativeSessionButton("Save") { save() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || url.trimmingCharacters(in: .whitespaces).isEmpty
                                  || url.trimmingCharacters(in: .whitespaces) == key.notifyURL)
                    NativeSessionButton(testing ? "Testing…" : "Test") { test() }
                        .disabled(model.busy || testing || key.notifyURL == nil || key.notifyMode != .webhook)
                        .help(key.notifyURL == nil ? "Save an address first" : "Send one signed test notification now")
                }
                if let tested {
                    NativeCodingAINotice(tone: tested.ok ? .info : .warn, text: tested.message)
                }
                if let secret {
                    NativeCodingAINotice(tone: .warn, text: "Copy the signing secret now — it is shown only this once. The receiver uses it to check each post came from this Mac.")
                    HStack {
                        Text(secret).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Spacer(minLength: 8)
                        AiCopyButton(id: "secret-\(key.id)", value: secret)
                    }
                } else if key.hasSecret {
                    HStack {
                        Text("Posts are signed (Standard Webhooks).").font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        NativeSessionButton("New secret") {
                            model.newSecret(key.id) { if let shown = $0 { secret = shown } }
                        }
                        .disabled(model.busy)
                    }
                }
            }
        }
        .onAppear {
            mode = key.notifyMode
            url = key.notifyURL ?? ""
        }
        .onChange(of: key.notifyMode) { _, value in mode = value }
        .onChange(of: key.notifyURL) { _, value in url = value ?? "" }
    }

    private func choose(_ next: AiNotifyMode) {
        mode = next
        tested = nil
        if next != .webhook || key.notifyURL != nil {
            model.notify(key.id, mode: next, url: nil) { if let shown = $0 { secret = shown } }
        }
    }

    private func save() {
        tested = nil
        model.notify(key.id, mode: .webhook, url: url.trimmingCharacters(in: .whitespaces)) { if let shown = $0 { secret = shown } }
    }

    private func test() {
        testing = true
        model.testNotify(key.id) { result in
            tested = result
            testing = false
        }
    }
}

// MARK: - A new key

private struct AiNewKeyForm: View {
    let folders: [String]
    let model: AiAppsSettingsModel
    @State private var name = ""
    @State private var level: AiAccessLevel = .work
    @State private var limit: [String]?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New key").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                Text("Name").font(.callout)
                NativeSessionTextField("Which app is this for?", text: $name)
                    .labelsHidden()
                    .sessionFocused($focused)
                    .sessionOnSubmit(make)
                    .onChange(of: name) { _, value in if value.count > 60 { name = String(value.prefix(60)) } }
            }
            AiLevelPicker(level: $level, disabled: false)
            AiFolderPicker(available: folders, chosen: limit, busy: model.busy) { limit = $0 }
            HStack {
                NativeSessionButton("Make key", action: make)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy || name.trimmingCharacters(in: .whitespaces).isEmpty)
                NativeSessionButton("Cancel") { model.making = false }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .onAppear { focused = true }
    }

    private func make() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        model.create(name: trimmed, level: level, folders: limit)
    }
}

private struct AiNewKeyMade: View {
    let made: AiAppsSettingsModel.Made
    let state: AiAppsState
    let model: AiAppsSettingsModel
    @State private var app: AiApp = .claudeWeb
    @State private var place: AiSetupWhere = .thisMac

    var body: some View {
        let internet = NativeCloudOffers.shows(.aiAppsInternet)
        let shownApp: AiApp = !internet && app.web ? .claudeCode : app
        let setup = AiAppsSetup.setup(shownApp, key: made.key, name: made.name, internetBase: internet ? state.internetBase : nil,
                                      localURL: state.localURL, where: internet ? place : .thisMac, channelBridge: state.channelBridge)
        VStack(alignment: .leading, spacing: 12) {
            Text("“\(made.name)” is ready").font(.headline)
            NativeCodingAINotice(tone: .warn, text: "Copy the key now. It is shown only this once — lose it and you make a new one.")
            Text("Key").font(.callout)
            HStack {
                Text(made.key).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Spacer(minLength: 8)
                AiCopyButton(id: "key", value: made.key)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Set it up in").font(.callout)
                Picker("Which app to set it up in", selection: Binding(get: { shownApp }, set: { app = $0 })) {
                    ForEach(AiApp.allCases.filter { NativeCloudOffers.shows(.aiAppsInternet) || !$0.web }) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented).nativeUIGGreyControl()
                .labelsHidden()
            }

            if !app.web && NativeCloudOffers.shows(.aiAppsInternet) {
                Picker("Where that app runs", selection: $place) {
                    Text("On this Mac").tag(AiSetupWhere.thisMac)
                    Text("On another computer").tag(AiSetupWhere.elsewhere)
                }
                .pickerStyle(.segmented).nativeUIGGreyControl()
                .labelsHidden()
                .fixedSize()
            }

            if internet, setup.needsInternet, !state.internetOn {
                HStack {
                    Text("This needs internet reach, which is off.")
                    Spacer(minLength: 8)
                    NativeSessionButton("Turn it on") { model.setInternet(true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(setup.steps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)").fixedSize(horizontal: false, vertical: true)
                }
            }

            if let address = setup.address {
                Text("Address").font(.callout)
                AiSnippet(text: address)
                AiCopyButton(id: "address", value: address)
            }
            if let header = setup.header {
                Text("Header").font(.callout)
                AiSnippet(text: header)
                AiCopyButton(id: "header", value: header)
            }

            if let snippet = setup.snippet {
                AiSnippet(text: snippet)
                HStack {
                    AiCopyButton(id: "snippet-\(app.rawValue)-\(place.rawValue)", value: snippet)
                    if shownApp == .chatgpt {
                        Text("The link holds the key. Treat it like a password.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else if let missing = setup.missing {
                NativeCodingAINotice(tone: .warn, text: missing)
            }

            if let after = setup.after, setup.snippet != nil {
                Text(after).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if let extra = setup.extra {
                VStack(alignment: .leading, spacing: 6) {
                    Text(extra.title).font(.callout.weight(.medium))
                    ForEach(extra.steps, id: \.self) { step in
                        Text(step).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    AiSnippet(text: extra.snippet)
                    AiCopyButton(id: "extra-\(app.rawValue)", value: extra.snippet)
                    Text(extra.caution).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }

            NativeSessionButton("I’ve copied the key") { model.made = nil }
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct AiSnippet: View {
    let text: String

    var body: some View {
        ScrollView(.horizontal) {
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .padding(8)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - The model

@MainActor
@Observable
final class AiAppsSettingsModel {
    /// One model: a key Hoot makes shows its secret here, on the person's screen, never in the tool result.
    static let shared = AiAppsSettingsModel()
    struct Made: Equatable { let key: String; let id: String; let name: String }

    var state: AiAppsState?
    var problem: String?
    var busy = false
    var making = false
    var made: Made?
    var now = Date().timeIntervalSince1970 * 1000
    @ObservationIgnored private var changed: EngineSubscription?
    /// The banner came from a failed read (not a refused change), so the next good read clears it.
    @ObservationIgnored private var readFailed = false

    func start() {
        load()
        changed = EngineBridge.shared.on("ai-apps:changed") { [weak self] _ in self?.load() }
    }

    func stop() {
        changed?.cancel()
        changed = nil
    }

    func load() {
        Task {
            do {
                let next = AiAppsState.from(CodingAIJSON(try await EngineBridge.shared.invoke("ai-apps:state")))
                if next == nil { problem = AiAppsCopy.unreadable; readFailed = true }
                else if readFailed { problem = nil; readFailed = false }
                state = next
                now = Date().timeIntervalSince1970 * 1000
                followConnection(next)
            } catch {
                problem = CodingAIErrorText.from(error, fallback: "Could not read the keys.")
                readFailed = true
            }
        }
    }

    /// review-fixes 1: the switch starts the relay link by itself; the link's own connect raises no "ai-apps:changed",
    /// so while the switch is on and the link is not up yet the page reads again every 3 s (at most 20 times).
    @ObservationIgnored private var followTries = 0
    @ObservationIgnored private var followPending = false
    private func followConnection(_ next: AiAppsState?) {
        guard let next, next.internetOn, !next.connected else { followTries = 0; return }
        guard changed != nil, !followPending, followTries < 20 else { return }
        followTries += 1; followPending = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self else { return }
            self.followPending = false
            if self.changed != nil { self.load() }
        }
    }

    func setInternet(_ on: Bool) { if NativeCloudOffers.shows(.aiAppsInternet) { run("ai-apps:internet", [on]) } }
    func rename(_ id: String, _ name: String) { run("ai-apps:rename", [id, name]) }
    func setLevel(_ id: String, _ level: AiAccessLevel) { run("ai-apps:level", [id, level.rawValue]) }
    func setCompact(_ id: String, _ on: Bool) { run("ai-apps:compact", [id, on]) }
    func setTasks(_ id: String, _ on: Bool) { run("ai-apps:tasks", [id, on]) }
    func setFolders(_ id: String, _ folders: [String]?) { run("ai-apps:folders", [id, folders.map { $0 as Any } ?? NSNull()]) }
    func revoke(_ id: String) { run("ai-apps:revoke", [id]) }
    func stopPush(_ id: String, _ subscription: String) { run("ai-apps:events-stop", [id, subscription]) }

    func create(name: String, level: AiAccessLevel, folders: [String]?) {
        let input: [String: Any] = ["name": name, "level": level.rawValue, "folders": folders.map { $0 as Any } ?? NSNull()]
        run("ai-apps:create", [input]) { [weak self] result in
            guard let self, let result, result.ok, let key = result.key, let id = result.id else { return }
            self.making = false
            self.made = Made(key: key, id: id, name: name)
        }
    }

    func notify(_ id: String, mode: AiNotifyMode, url: String?, secret: @escaping (String?) -> Void) {
        var input: [String: Any] = ["mode": mode.rawValue]
        if let url { input["url"] = url }
        run("ai-apps:notify", [id, input]) { secret($0?.secret) }
    }

    func newSecret(_ id: String, secret: @escaping (String?) -> Void) {
        run("ai-apps:notify-secret", [id]) { secret($0?.secret) }
    }

    /// Test sends one notification; its answer is shown under the row, not as the pane's problem.
    func testNotify(_ id: String, done: @escaping ((ok: Bool, message: String)) -> Void) {
        Task {
            do {
                let result = AiAppsResult.from(CodingAIJSON(try await EngineBridge.shared.invoke("ai-apps:notify-test", [id])))
                done((result.ok, result.message ?? (result.ok ? "Delivered." : "Not delivered.")))
            } catch {
                done((false, CodingAIErrorText.from(error, fallback: "Not delivered.")))
            }
        }
    }

    /// `run`: one change at a time, its answer's state taken, its refusal shown.
    private func run(_ channel: String, _ args: [Any?], then: ((AiAppsResult?) -> Void)? = nil) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = AiAppsResult.from(CodingAIJSON(try await EngineBridge.shared.invoke(channel, args)))
                if let next = result.state { state = next }
                problem = result.ok ? nil : result.message
                readFailed = false
                then?(result)
            } catch {
                problem = CodingAIErrorText.from(error, fallback: "That did not go through.")
                readFailed = false
                then?(nil)
            }
        }
    }
}
