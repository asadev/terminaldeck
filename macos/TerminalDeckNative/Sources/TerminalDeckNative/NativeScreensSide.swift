import AppKit
import SwiftUI
import TerminalDeckBackend
import TerminalDeckNativeCore
import UniformTypeIdentifiers

// The Screens page, part 3 (27 Dec 2026): Settings, Apps and Info of the device on the canvas, as Xcode's Device Hub has
// them. Every value is read from the device itself, again after every change; what cannot be read has no row.

/// What is known about one device now.
@MainActor @Observable
final class NativeScreensFacts {
    private(set) var settings = DeviceScreenSettings()
    private(set) var apps: [DeviceScreenApp]?
    private(set) var about = DeviceScreenAbout()
    /// Being installed, opened or taken off.
    private(set) var working = false
    var pickedApp: String?

    @ObservationIgnored let id: String
    @ObservationIgnored private let model: NativeScreensModel
    @ObservationIgnored private var changes = 0
    init(id: String, model: NativeScreensModel) { self.id = id; self.model = model }

    func read(_ side: DeviceScreens.Side) async {
        do {
            switch side {
            case .settings:
                let before = changes
                let next = DeviceScreenSettings(json: try await model.call("devices:settings", [id]))
                // Changed meanwhile: that change reads again itself.
                if before == changes, !Task.isCancelled { settings = next }
            case .apps:
                let rows = (try await model.call("devices:apps", [id]) as? [Any] ?? []).compactMap(DeviceScreenApp.init(json:))
                if !Task.isCancelled { apps = rows; if !rows.contains(where: { $0.id == pickedApp }) { pickedApp = nil } }
            case .info:
                let next = DeviceScreenAbout(json: try await model.call("devices:about", [id]))
                if !Task.isCancelled { about = next }
            }
        } catch { if !Task.isCancelled { model.problem = NativeScreensModel.words(error) } }
    }

    /// Shown at once, set on the device, then read from it: what stands there is what the device says.
    func set(_ row: DeviceScreenSettings.Row, _ value: String) async {
        changes += 1
        model.problem = ""
        switch row {
        case .appearance: settings.appearance = value
        case .textSize: if let at = settings.textSize?.steps.firstIndex(of: value) { settings.textSize?.at = at }
        case .language: settings.language = value
        }
        do { _ = try await model.call("devices:set", [id, [row.rawValue: value]]) } catch { model.problem = NativeScreensModel.words(error) }
        await read(.settings)
    }
    func app(_ asked: [String: Any]) async {
        guard !working else { return }
        working = true; model.problem = ""
        defer { working = false }
        do { _ = try await model.call("devices:app", [id, asked]) } catch { model.problem = NativeScreensModel.words(error) }
        await read(.apps)
    }
}

struct NativeScreensSide<Toggle: View>: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    @ViewBuilder let toggle: () -> Toggle
    @State private var held: NativeScreensFacts

    init(model: NativeScreensModel, entry: DeviceEntry, @ViewBuilder toggle: @escaping () -> Toggle) {
        self.model = model; self.entry = entry; self.toggle = toggle
        _held = State(initialValue: NativeScreensFacts(id: entry.id, model: model))
    }

    /// Read again: another part shown, the device started or ended, or an AI changed something on it.
    private struct Turn: Equatable { var side: DeviceScreens.Side; var on: Bool; var step: Int }
    private var touched: Int {
        guard let step = model.uses.current(entry.id), step.words.hasPrefix("set ") || step.words.hasPrefix("installed ") else { return 0 }
        return step.id
    }

    var body: some View {
        let sides = DeviceScreens.sides(entry)
        let side = sides.contains(model.side) ? model.side : .info
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Spacer(minLength: 0)
                if sides.count > 1 {
                    NativeScreensCapsule {
                        tab(.settings, "slider.horizontal.3", side)
                        tab(.apps, "square.grid.2x2", side)
                        tab(.info, "info", side)
                    }
                }
                toggle()
            }
            .padding(.horizontal, 9).frame(height: 52)
            ScrollView {
                Group {
                    switch side {
                    case .settings: NativeScreensSettings(facts: held)
                    case .apps: NativeScreensApps(facts: held, entry: entry)
                    case .info: NativeScreensInfo(facts: held, entry: entry)
                    }
                }
                .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .task(id: Turn(side: side, on: entry.available, step: touched)) { await held.read(side) }
    }
    private func tab(_ side: DeviceScreens.Side, _ symbol: String, _ now: DeviceScreens.Side) -> some View {
        NativeScreensButton(side.rawValue, symbol, on: side == now) { model.side = side }
    }
}

// MARK: - Rows

/// A rounded group of rows with a hairline between them.
struct NativeScreensGroup<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(spacing: 0) { content() }
            .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 10, style: .continuous))
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
    }
}
struct NativeScreensRule: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1).padding(.horizontal, 10) }
}
/// An icon, a label, and the value or control at the right.
struct NativeScreensSetting<Value: View>: View {
    let symbol: String
    let label: String
    @ViewBuilder let value: () -> Value
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 18)
            Text(label).font(.system(size: 13)).fixedSize()
            Spacer(minLength: 8)
            value()
        }
        .padding(.horizontal, 11).frame(height: 43)
    }
}
/// The value and a small round button with two arrows: the menu opens from both.
struct NativeScreensChoice: View {
    let label: String
    let value: String
    let options: [(id: String, title: String)]
    let chosen: String
    let choose: (String) -> Void
    @State private var open = false
    var body: some View {
        Button { open.toggle() } label: {
            HStack(spacing: 10) {
                Text(value).font(.system(size: 13)).lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .bold))
                    .frame(width: 20, height: 20).background(Color.primary.opacity(0.08), in: .circle)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityLabel(label).accessibilityValue(value)
        .deckMenu(isPresented: $open, alignment: .trailing) {
            if options.count > 10 {
                ScrollView { rows }.frame(height: 330).scrollBounceBehavior(.basedOnSize)
            } else { rows }
        }
    }
    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(options, id: \.id) { option in DeckMenuRow(option.title, checked: option.id == chosen) { choose(option.id) } }
        }
    }
}
/// A slider that stops at the device's own steps: a dot under each, as many as there are.
struct NativeScreensSlider: View {
    let label: String
    let steps: Int
    let at: Int
    let set: (Int) -> Void
    @State private var dragged: Int?
    private let knob = CGSize(width: 21, height: 15)

    var body: some View {
        GeometryReader { room in
            let track = max(1, room.size.width - knob.width), place = CGFloat(dragged ?? at) / CGFloat(max(1, steps - 1)) * track
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10)).frame(height: 5)
                Capsule().fill(Color.accentColor).frame(width: place + knob.width / 2, height: 5)
                ForEach(0..<steps, id: \.self) { step in
                    Circle().fill(Color.primary.opacity(0.22)).frame(width: 2, height: 2)
                        .offset(x: knob.width / 2 - 1 + CGFloat(step) / CGFloat(max(1, steps - 1)) * track, y: 9)
                }
                Capsule().fill(Color.white).frame(width: knob.width, height: knob.height)
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5).offset(x: place)
            }
            .frame(maxHeight: .infinity).contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in dragged = min(max(Int(((drag.location.x - knob.width / 2) / track * CGFloat(steps - 1)).rounded()), 0), steps - 1) }
                .onEnded { _ in if let dragged, dragged != at { set(dragged) }; dragged = nil })
        }
        .frame(width: 122, height: 28)
        .accessibilityElement().accessibilityLabel(label).accessibilityValue("\(at + 1) of \(steps)")
        .accessibilityAdjustableAction { way in
            let next = way == .increment ? at + 1 : at - 1
            if (0..<steps).contains(next) { set(next) }
        }
    }
}

// MARK: - Settings

struct NativeScreensSettings: View {
    let facts: NativeScreensFacts
    var body: some View {
        let settings = facts.settings
        if !settings.rows.isEmpty {
            NativeScreensGroup {
                ForEach(Array(settings.rows.enumerated()), id: \.element) { index, row in
                    if index > 0 { NativeScreensRule() }
                    line(row, settings)
                }
            }
        }
    }
    @ViewBuilder private func line(_ row: DeviceScreenSettings.Row, _ settings: DeviceScreenSettings) -> some View {
        switch row {
        case .appearance:
            NativeScreensSetting(symbol: "circle.lefthalf.filled", label: "Appearance") {
                NativeScreensChoice(label: "Appearance", value: settings.appearance == "dark" ? "Dark" : "Light", options: [("light", "Light"), ("dark", "Dark")],
                                    chosen: settings.appearance ?? "") { value in Task { await facts.set(.appearance, value) } }
            }
        case .textSize:
            if let size = settings.textSize {
                NativeScreensSetting(symbol: "textformat.size", label: "Text Size") {
                    NativeScreensSlider(label: "Text size", steps: size.steps.count, at: size.at) { step in Task { await facts.set(.textSize, size.steps[step]) } }
                }
            }
        case .language:
            if let own = settings.language {
                NativeScreensSetting(symbol: "globe", label: "Language") {
                    NativeScreensChoice(label: "Language", value: DeviceScreenSettings.name(own),
                                        options: DeviceScreenSettings.languages(with: own).map { ($0, DeviceScreenSettings.name($0)) }, chosen: own) { value in Task { await facts.set(.language, value) } }
                }
                .help("An app takes it when it opens again")
            }
        }
    }
}

// MARK: - Apps

struct NativeScreensApps: View {
    let facts: NativeScreensFacts
    let entry: DeviceEntry
    @State private var removing: DeviceScreenApp?

    var body: some View {
        NativeScreensGroup {
            ForEach(Array((facts.apps ?? []).enumerated()), id: \.element.id) { index, app in
                if index > 0 { NativeScreensRule().padding(.leading, 36) }
                row(app)
            }
            HStack(spacing: 0) {
                foot("Install an app from a file", "plus", facts.apps != nil) { install() }
                Rectangle().fill(Color.primary.opacity(0.10)).frame(width: 1, height: 14)
                foot("Remove", "minus", picked != nil) { removing = picked }
                Spacer(minLength: 0)
                if facts.working || facts.apps == nil { ProgressView().controlSize(.mini).padding(.trailing, 10) }
                else { foot("Open", "play.fill", picked != nil) { if let picked { open(picked) } }.padding(.trailing, 2) }
            }
            .frame(height: 24).background(Color.primary.opacity(0.05))
        }
        .alert("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { app in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { Task { await facts.app(["app": app.id, "remove": true]) } }
        } message: { _ in Text("Its data on \(entry.name) goes too.") }
    }

    private var picked: DeviceScreenApp? { facts.apps?.first { $0.id == facts.pickedApp } }

    private func row(_ app: DeviceScreenApp) -> some View {
        HStack(spacing: 10) {
            icon(app).frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                if app.name != app.id { Text(app.id).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head).help(app.id) }
            }
            Spacer(minLength: 4)
            Text(app.version).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, 11).frame(height: 46)
        .background(facts.pickedApp == app.id ? Color.primary.opacity(0.08) : .clear)
        .contentShape(.rect)
        .onTapGesture(count: 2) { facts.pickedApp = app.id; open(app) }
        .simultaneousGesture(TapGesture().onEnded { facts.pickedApp = app.id })
        .contextMenu {
            Button("Open") { open(app) }
            Button("Remove…", role: .destructive) { removing = app }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(facts.pickedApp == app.id ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { facts.pickedApp = app.id }
    }
    @ViewBuilder private func icon(_ app: DeviceScreenApp) -> some View {
        if let file = app.icon, let image = NSImage(contentsOfFile: file) {
            Image(nsImage: image).resizable().interpolation(.high).clipShape(.rect(cornerRadius: 6, style: .continuous))
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.08))
                .overlay { Image(systemName: "app.dashed").font(.system(size: 14)).foregroundStyle(.secondary) }
        }
    }
    private func foot(_ label: String, _ symbol: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary).frame(width: 28, height: 24).contentShape(.rect) }
            .buttonStyle(.plain).disabled(!on || facts.working).opacity(on && !facts.working ? 1 : 0.35)
            .help(label).accessibilityLabel(label)
    }
    private func open(_ app: DeviceScreenApp) { Task { await facts.app(["app": app.id]) } }
    private func install() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.allowedContentTypes = entry.platform == "ios" ? [.applicationBundle] : [UTType(filenameExtension: "apk") ?? .data]
        panel.prompt = "Install"
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        Task { await facts.app(["install": path]) }
    }
}

// MARK: - Info

struct NativeScreensInfo: View {
    let facts: NativeScreensFacts
    let entry: DeviceEntry
    @State private var copied = false

    var body: some View {
        let rows = [("Name", entry.name), ("Model", facts.about.model ?? ""), ("System", entry.runtime.isEmpty ? facts.about.system ?? "" : entry.runtime),
                    ("Screen", facts.about.screen ?? "")].filter { !$0.1.isEmpty }
        VStack(spacing: 10) {
            NativeScreensGroup {
                ForEach(Array(rows.enumerated()), id: \.element.0) { index, row in
                    if index > 0 { NativeScreensRule() }
                    line(row.0) { Text(row.1).foregroundStyle(.secondary).lineLimit(3).multilineTextAlignment(.trailing).textSelection(.enabled) }
                }
            }
            NativeScreensGroup {
                line("Device ID") {
                    let id = FIXESDeviceIdentity.copiedID(entry.id)
                    Text(DeviceScreens.short(id)).foregroundStyle(.secondary).fixedSize().help(id)
                    Button {
                        copied = NativeFIXESDeviceMenuServices.copyID(entry.id)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 11)).frame(width: 20, height: 20)
                            .background(Color.primary.opacity(0.08), in: .circle).contentShape(.circle)
                    }
                    .buttonStyle(.plain).help("Copy").accessibilityLabel("Copy the device ID")
                }
                if entry.kind != "physical" {
                    NativeScreensRule()
                    Button { show() } label: {
                        line("Show in Finder") { Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 20) }.contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
    private func line<Value: View>(_ label: String, @ViewBuilder _ value: () -> Value) -> some View {
        HStack(spacing: 8) { Text(label).fixedSize(); Spacer(minLength: 12); value() }
            .font(.system(size: 13)).padding(.horizontal, 11).padding(.vertical, 6).frame(minHeight: 43)
    }
    private func show() {
        Task {
            do {
                let path = try await NativeFIXESDeviceMenuServices.folder(entry.id)
                NativeFront.onlyForPerson("show device in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } // person-ok: his own click on the Screens page
            } catch { NativeScreensModel.shared.problem = NativeScreensModel.words(error) }
        }
    }
}
