import SwiftUI
import TerminalDeckNativeCore

// The Screens page, part 1 and 2 (NativeScreensPage.swift has the model): the list of devices and the canvas.
// Measures are Xcode's Device Hub's (27 Dec 2026): parts from edge to edge, a 52 pt top row without a line under it,
// 36 pt capsules, 46 pt rows.

/// What the page shows, from the model alone.
struct NativeScreensBoard: View {
    let model: NativeScreensModel
    @State private var listOpen = false

    var body: some View {
        GeometryReader { page in
            let entry = model.showsGrid && DeviceScreens.offersGrid(model.everything) ? nil : model.selected
            let wide = model.annotating ? DeviceScreens.annotateWidth : DeviceScreens.sideWidth
            let parts = DeviceScreens.parts(width: page.size.width, side: entry != nil && (model.showsSide || model.annotating),
                                            asked: entry != nil && (model.asksForSide || model.annotating), sideWidth: wide)
            HStack(spacing: 0) {
                if parts.list {
                    NativeScreensEdge() // the app's own side panel has the same surface
                    NativeScreensList(model: model).frame(width: DeviceScreens.listWidth - 2).background(DeckSidebarMaterial())
                    NativeScreensEdge()
                }
                if model.list == nil {
                    Color.clear
                } else if let entry {
                    NativeScreensDevice(model: model, entry: entry, parts: parts, width: page.size.width) { listButton(parts) }.id(entry.id)
                } else if !model.running.isEmpty {
                    NativeScreensGrid(model: model) { listButton(parts) }
                } else {
                    NativeScreensNone(model: model) { listButton(parts) }
                }
            }
            .frame(width: page.size.width, height: page.size.height)
        }
        .background(DeckTokens.page)
        .onChange(of: model.selected?.id, initial: true) { _, id in model.nowShown(id) }
        .onChange(of: DeviceScreens.offersGrid(model.everything)) { _, offers in if !offers { model.showsGrid = false } }
        .onChange(of: model.menuPhone.problem) { _, said in if !said.isEmpty { model.problem = said; model.menuPhone.problem = "" } }
    }

    /// Too narrow for the list: it opens from here.
    @ViewBuilder private func listButton(_ parts: DeviceScreens.Parts) -> some View {
        if !parts.list {
            NativeScreensCapsule { NativeScreensButton("Devices", "sidebar.left", on: listOpen) { listOpen.toggle() } }
                .deckMenu(isPresented: $listOpen, width: DeviceScreens.listWidth + 12) {
                    NativeScreensList(model: model, picked: { listOpen = false }).frame(height: 460)
                }
        }
    }
}

// MARK: - Small parts

/// The hairline between two parts.
struct NativeScreensEdge: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.09)).frame(width: 1).accessibilityHidden(true) }
}

/// The surface of everything round on this page: solid, a thin outline, in the dark clearly lighter than what it lies on.
struct NativeScreensPill: View {
    @Environment(\.colorScheme) private var scheme
    static func fill(_ scheme: ColorScheme) -> Color { scheme == .dark ? Color(white: 0.225) : DeckTokens.card }
    var body: some View {
        // Two fills, not a stroke: a stroked capsule between two pixels gets a second edge at its ends.
        Capsule().fill(Color.primary.opacity(0.10)).background(Capsule().fill(Self.fill(scheme))).overlay(Capsule().fill(Self.fill(scheme)).padding(1))
    }
}

/// A quiet round capsule that floats.
struct NativeScreensCapsule<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        HStack(spacing: 0) { content() }
            .padding(.horizontal, 3)
            .frame(height: Self.height)
            .background {
                NativeScreensPill().shadow(color: .black.opacity(0.05), radius: 3, y: 1)
            }
    }
}
extension NativeScreensCapsule { static var height: CGFloat { 36 } }

/// One control in a capsule; `on` is the grey round fill Device Hub gives the chosen one.
struct NativeScreensButton: View {
    let label: String
    let symbol: String
    var on: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    init(_ label: String, _ symbol: String, on: Bool = false, action: @escaping () -> Void) {
        self.label = label; self.symbol = symbol; self.on = on; self.action = action
    }
    var body: some View {
        Button(action: action) { NativeScreensIcon(symbol: symbol, on: on) }
            .buttonStyle(.plain).opacity(enabled ? 1 : 0.35)
            .help(label).accessibilityLabel(label).accessibilityAddTraits(on ? .isSelected : [])
    }
}
struct NativeScreensIcon: View {
    let symbol: String
    var on = false
    var body: some View {
        Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(.primary)
            .frame(width: 34, height: 30)
            .background(on ? Color.primary.opacity(0.10) : .clear, in: .capsule)
            .contentShape(.rect)
    }
}
/// The line between two controls of one capsule.
struct NativeScreensTick: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 18).padding(.horizontal, 1) }
}

/// A device's own small drawing: its outline and a screen, blue while it runs.
struct NativeScreensShape: View {
    let shape: DeviceScreens.Shape
    var lit = false
    /// The height of the drawing; everything else follows.
    let height: CGFloat

    var body: some View {
        switch shape {
        case .watch: symbol("applewatch")
        case .tv: symbol("appletv")
        case .headset: symbol("vision.pro")
        default: device
        }
    }
    private func symbol(_ name: String) -> some View {
        Image(systemName: name).resizable().aspectRatio(contentMode: .fit).fontWeight(.thin)
            .foregroundStyle(lit ? AnyShapeStyle(Self.blue) : AnyShapeStyle(Color.primary.opacity(0.28))).frame(height: height * 0.8)
    }
    private static let blue = LinearGradient(colors: [Color(red: 0.36, green: 0.55, blue: 0.95), Color(red: 0.38, green: 0.68, blue: 0.86)],
                                             startPoint: .top, endPoint: .bottom)
    private var device: some View {
        let wide = height * (shape == .tablet ? 0.72 : 0.49)
        let line = max(1, height * 0.012), radius = height * (shape == .tablet ? 0.055 : shape == .homePhone ? 0.07 : 0.085)
        let body = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let ink = lit ? Color(red: 0.10, green: 0.12, blue: 0.16) : Color.primary.opacity(height > 60 ? 0.16 : 0.26)
        return body.fill(lit ? AnyShapeStyle(Self.blue) : AnyShapeStyle(Color.primary.opacity(height > 60 ? 0.045 : 0.09)))
            .overlay(body.strokeBorder(ink, lineWidth: lit ? max(1.4, line) : line))
            .overlay(alignment: .top) {
                switch shape {
                case .phone: Capsule().fill(ink).frame(width: wide * 0.30, height: max(1.2, height * 0.034)).padding(.top, height * (height > 60 ? 0.032 : 0.07))
                case .android: Circle().fill(ink).frame(width: max(1.6, height * 0.026)).padding(.top, height * (height > 60 ? 0.032 : 0.08))
                default: EmptyView()
                }
            }
            .overlay(alignment: .bottom) {
                if shape == .homePhone { Circle().strokeBorder(ink, lineWidth: line).frame(width: wide * 0.18).padding(.bottom, height * 0.03) }
                else if shape == .tablet { Capsule().fill(ink).frame(width: wide * 0.3, height: max(1, height * 0.012)).padding(.bottom, height * 0.03) }
            }
            .frame(width: wide, height: height)
    }
}

// MARK: - 1. The list

struct NativeScreensList: View {
    let model: NativeScreensModel
    var picked: () -> Void = {}
    @State private var adding = false
    @State private var filtering = false
    @State private var new: (system: String, names: [String])?

    var body: some View {
        @Bindable var model = model
        let listed = model.listed
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                NativeScreensCapsule {
                    NativeScreensButton("New simulator", "plus", on: adding) { adding.toggle() }.disabled(model.creating)
                        .deckMenu(isPresented: $adding, width: 250) { models }
                    NativeScreensButton("Show", "line.3.horizontal.decrease", on: filtering || model.filter != .all) { filtering.toggle() }
                        .deckMenu(isPresented: $filtering) {
                            ForEach(DeviceScreens.Filter.allCases, id: \.self) { filter in
                                DeckMenuRow(filter.rawValue, checked: model.filter == filter) { model.filter = filter }
                            }
                        }
                }
                Spacer(minLength: 0)
                if DeviceScreens.offersGrid(model.everything) {
                    NativeScreensCapsule {
                        NativeScreensButton("All running", "rectangle.split.2x2", on: model.showsGrid) { model.showsGrid.toggle(); picked() }
                    }
                }
            }
            .padding(.horizontal, 10).frame(height: 52)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(.secondary)
                // 31 Dec: the shared field, as on every page that stays loaded behind another: a hidden page never takes his typing.
                NativeSessionTextField("", text: $model.search, prompt: Text("Search").font(.system(size: 13)).foregroundStyle(.secondary))
                    .textFieldStyle(.plain).font(.system(size: 13)).accessibilityLabel("Search devices")
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.secondary) }
                        .buttonStyle(.plain).help("Clear").accessibilityLabel("Clear the search")
                }
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background { NativeScreensPill() }
            .padding(.horizontal, 10).padding(.top, 9)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    group("Running", listed.running)
                    group("Available", listed.others)
                }
                .padding(.horizontal, 10).padding(.bottom, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, 8)
        }
    }

    @ViewBuilder private func group(_ title: String, _ rows: [DeviceEntry]) -> some View {
        if !rows.isEmpty {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).padding(.leading, 6).frame(height: 30)
            ForEach(rows) { entry in
                NativeScreensRow(model: model, entry: entry, on: !model.showsGrid && model.selected?.id == entry.id) { model.choose(entry.id); picked() }
            }
        }
    }

    @ViewBuilder private var models: some View {
        if let new, !new.names.isEmpty {
            DeckMenuSection("New · " + new.system)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(new.names, id: \.self) { name in DeckMenuRow(name) { picked(); Task { await model.create(name, system: new.system) } } }
                }
            }
            .frame(height: min(CGFloat(new.names.count) * DeckMenuMetrics.rowHeight, 330)).scrollBounceBehavior(.basedOnSize)
        } else {
            DeckMenuNote(new == nil ? "Reading the models…" : "No iOS for simulators is installed. Xcode › Settings › Components installs it.")
                .task { new = await model.newModels() }
        }
    }
}

/// One device: its picture, its name, what it is or who uses it now, its version.
struct NativeScreensRow: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    let on: Bool
    let choose: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let lit = DeviceScreens.runs(entry) || model.working[entry.id] == .starting
        let step = model.uses.current(entry.id)
        Button(action: choose) {
            HStack(spacing: 8) {
                Circle().fill(lit ? AnyShapeStyle(scheme == .dark ? Color(white: 0.32) : DeckTokens.card) : AnyShapeStyle(Color.primary.opacity(0.06)))
                    .shadow(color: .black.opacity(lit ? 0.10 : 0), radius: 1.5, y: 0.5)
                    .overlay { NativeScreensShape(shape: DeviceScreens.shape(entry), lit: lit, height: 21) }
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                        .lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 4) {
                        if step != nil { Circle().fill(Color.accentColor).frame(width: 6, height: 6) }
                        Text(step.map(model.line) ?? DeviceScreens.kindLine(entry)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Text(DeviceScreens.version(entry)).font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.leading, 6).padding(.trailing, 7).frame(height: 46)
            .background(on ? Color.primary.opacity(0.075) : .clear, in: .rect(cornerRadius: 8, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .modifier(NativeFIXESDeviceContextMenu(entry: entry, model: model.menuPhone, start: { choose(); Task { await model.startDevice(entry) } }, readsEnabled: false,
                                               sections: FIXESDeviceContextAction.screenSections(for: entry, inRow: true), look: .rightClick,
                                               shutDown: { Task { await model.shutDown(entry) } }))
        .help(step.map(model.line) ?? "")
        .accessibilityElement(children: .combine).accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - 2. The canvas

/// The canvas's top row: a name with a grey line under it, then the capsules.
private struct NativeScreensTop<Lead: View, Controls: View>: View {
    let title: String
    let line: String
    @ViewBuilder let lead: () -> Lead
    @ViewBuilder let controls: () -> Controls
    var body: some View {
        HStack(spacing: 9) {
            lead()
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                if !line.isEmpty { Text(line).font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).truncationMode(.tail).padding(.leading, 11)
            Spacer(minLength: 0)
            controls()
        }
        .padding(.horizontal, 9).frame(height: 52)
    }
}

/// One device on the canvas, and its settings at the right. It holds the device's live picture, so it is made anew for
/// each device: the one before is no longer streamed.
struct NativeScreensDevice<Lead: View>: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    let parts: DeviceScreens.Parts
    /// The whole page.
    let width: CGFloat
    @ViewBuilder let lead: () -> Lead
    @State private var held = NativeScreensPhone()
    private var phone: NativeSimulatorModel { held.phone(model, entry, large: true) }
    @State private var still = NativeScreensStill()
    /// A dropped picture, once the list was read again and the device still runs. One that was shut down just goes.
    @State private var dropped: NativeSimulatorModel.DirectFailure?
    @State private var zoom = DeviceScreens.Zoom.fit

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { canvas in
                VStack(spacing: 0) {
                    top(canvas.size)
                    if entry.available { screen(canvas.size) } else { NativeScreensOff(model: model, entry: entry) }
                }
            }
            if parts.side {
                NativeScreensEdge()
                Group {
                    if phone.inspecting { InspectPanel(model: phone).padding(.vertical, 10) }
                    else { NativeScreensSide(model: model, entry: entry) { sideButton } }
                }
                .frame(width: (phone.inspecting ? DeviceScreens.annotateWidth : DeviceScreens.sideWidth) - 1)
                .frame(maxHeight: .infinity).background(DeckSidebarMaterial())
            }
        }
        .modifier(NativeScreensPlaying(model: model, entry: entry, phone: phone, still: still, live: true))
        .onChange(of: phone.inspecting) { _, on in model.annotating = on }
        .onDisappear { model.annotating = false; held.left() }
        .onChange(of: phone.directFailure) { _, failure in
            dropped = nil
            guard let failure else { return }
            Task { await model.changed(); dropped = failure }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: The top

    private func top(_ canvas: CGSize) -> some View {
        NativeScreensTop(title: entry.name, line: DeviceScreens.system(entry), lead: lead) {
            if entry.available {
                let place = place(canvas)
                NativeScreensCapsule {
                    NativeScreensButton("Zoom out", "minus.magnifyingglass") { zoom = DeviceScreens.zoomed(place.scale, larger: false) }
                    NativeScreensButton("Fit", "arrow.up.left.and.down.right.magnifyingglass", on: zoom == .fit) { zoom = .fit }
                    NativeScreensButton("Actual size", "1.magnifyingglass", on: zoom == .scale(1)) { zoom = .scale(1) }
                    NativeScreensTick()
                    NativeScreensButton("Zoom in", "plus.magnifyingglass") { zoom = DeviceScreens.zoomed(place.scale, larger: true) }
                }
            }
            let sections = FIXESDeviceContextAction.screenSections(for: entry, inRow: false)
            if !sections.isEmpty {
                NativeScreensCapsule {
                    NativeScreensIcon(symbol: "ellipsis")
                        .modifier(NativeFIXESDeviceContextMenu(entry: entry, model: model.menuPhone, start: {}, readsEnabled: false, sections: sections,
                                                               look: .button, shutDown: { Task { await model.shutDown(entry) } }))
                        .help("More").accessibilityLabel("Actions for \(entry.name)")
                }
            }
            if !parts.side { sideButton }
        }
    }

    /// Always the last thing at the page's top right, whether the part is open or not.
    private var sideButton: some View {
        NativeScreensCapsule {
            NativeScreensButton(parts.side ? "Hide settings" : "Show settings", "sidebar.right") {
                if parts.side { model.showsSide = false; model.asksForSide = false; return }
                model.showsSide = true
                // Too narrow for all three: the list makes room.
                model.asksForSide = !DeviceScreens.parts(width: width, side: true).side
            }
        }
    }

    // MARK: The device

    /// Between the device and the capsules: the room of the line that says who uses it.
    private static var below: CGFloat { 10 + 28 + 10 + NativeDevicePageBar.height + 16 }
    private var details: DeviceDetails { phone.device ?? NativeScreensGuess.details(entry) }
    private var content: CGSize { phone.frameContent ?? NativeScreensGuess.points(entry) }

    /// The device's drawing in the room there is, and how large that is beside its own points.
    private func place(_ canvas: CGSize) -> (size: CGSize, scale: CGFloat) {
        let inset = NativeDevicePageStage.inset * 2
        let outer = NativePhoneFrame.spec(for: details, content: content)?.outerSize(content: content) ?? content
        let room = CGSize(width: max(1, canvas.width - inset - 24), height: max(1, canvas.height - 52 - inset - Self.below))
        let fitted = DeviceGeometry.fitted(content: outer, in: room).size
        let own = min(NativeScreensGuess.points(entry).width, NativeScreensGuess.points(entry).height)
        let points = details.platform == "ios" && details.pointWidth > 0 ? min(details.pointWidth, details.pointHeight) : own
        // The drawing at its own size: the picture may be in pixels, the device's points say how large it is meant.
        let one = points / max(1, min(content.width, content.height))
        switch zoom {
        case .fit: return (fitted, fitted.width / max(1, outer.width * one))
        case .scale(let scale): return (CGSize(width: outer.width * one * scale, height: outer.height * one * scale), scale)
        }
    }

    private func screen(_ canvas: CGSize) -> some View {
        let place = place(canvas), inset = NativeDevicePageStage.inset * 2
        // Under his own hand he sees what is there; the last picture stays only while an AI drives.
        let hides = still.covers && model.uses.current(entry.id) != nil
        let failed = dropped != nil && dropped == phone.directFailure
        let room = CGSize(width: canvas.width, height: max(1, canvas.height - 52 - Self.below))
        return VStack(spacing: 0) {
            // One structure for every size: a rebuilt screen view would end the picture.
            ScrollView([.horizontal, .vertical]) {
                NativeDevicePageStage(model: phone, look: .init(
                    screens: model, device: details, shape: content, picture: NativeScreensCover.picture(entry, phone, hides, model),
                    word: failed ? "" : NativeScreensCover.word(entry, phone, hides), showsFailure: failed))
                    .frame(width: place.size.width + inset, height: place.size.height + inset)
                    .frame(minWidth: room.width, minHeight: room.height)
            }
            .scrollDisabled(zoom == .fit).scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
            .defaultScrollAnchor(.center)
            .frame(width: room.width, height: room.height)
            NativeScreensNotice(model: model, entry: entry, said: phone.device == nil ? "" : phone.problem.isEmpty ? phone.said : phone.problem)
                .padding(.vertical, 10)
            NativeDevicePageBar(model: phone).padding(.bottom, 16)
        }
    }
}

/// Over the device's buttons, a small capsule: who uses it and what was done last (a click shows the last steps), or a
/// word of the page itself, which a click takes away.
struct NativeScreensNotice: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    var said = ""
    @State private var steps = false

    var body: some View {
        ZStack {
            Color.clear.frame(width: 1, height: 28) // its room is there without a word too: nothing moves
            if model.working[entry.id] == .shuttingDown {
                capsule { Text("Shutting down…") }
            } else if !model.problem.isEmpty {
                Button { model.problem = "" } label: { capsule { Text(model.problem); Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) } }
                    .buttonStyle(.plain).help(model.problem)
            } else if !said.isEmpty {
                capsule { Text(said) }.help(said)
            } else if let step = model.uses.current(entry.id) {
                Button { steps.toggle() } label: {
                    capsule {
                        Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                        Text(model.line(step))
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help(model.line(step)).accessibilityHint("Shows the last steps")
                .deckMenu(isPresented: $steps, alignment: .center, width: 320) { NativeScreensSteps(model: model, deviceID: entry.id) }
            }
        }
        .frame(height: 28).frame(maxWidth: 420).padding(.horizontal, 16)
    }
    private func capsule<Words: View>(@ViewBuilder _ words: () -> Words) -> some View {
        HStack(spacing: 7) { words() }
            .font(.system(size: 12)).foregroundStyle(.primary).lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, 13).frame(height: 28)
            .background { NativeScreensPill() }
            .contentShape(.capsule)
    }
}

/// A device that is off: its shape, its name, and one button.
struct NativeScreensOff: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    var body: some View {
        GeometryReader { room in
            VStack(spacing: 0) {
                NativeScreensShape(shape: DeviceScreens.shape(entry), height: min(360, max(120, room.size.height * 0.46)))
                Text(entry.name).font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.middle).padding(.top, 30)
                Text(DeviceScreens.system(entry)).font(.system(size: 13)).foregroundStyle(.secondary).padding(.top, 5)
                ZStack {
                    Color.clear.frame(width: 1, height: 30)
                    if entry.state == "booting" || model.working[entry.id] == .starting {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Starting") }.font(.system(size: 13)).foregroundStyle(.secondary)
                    } else if entry.canBoot {
                        Button { Task { await model.startDevice(entry) } } label: {
                            Label("Start", systemImage: "play.fill").font(.system(size: 13)).foregroundStyle(.primary)
                                .padding(.horizontal, 22).frame(height: 30).background(Color.primary.opacity(0.11), in: .capsule).contentShape(.capsule)
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("screens.start")
                    } else {
                        Text(entry.stateLine).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 20)
                if !model.problem.isEmpty { NativeScreensNotice(model: model, entry: entry).padding(.top, 16) }
            }
            .padding(.horizontal, 20)
            .frame(width: room.size.width, height: room.size.height)
            .offset(y: -20) // the middle of the whole canvas, not of what is under its top row
        }
    }
}

/// All running screens, evenly; a click opens one.
struct NativeScreensGrid<Lead: View>: View {
    let model: NativeScreensModel
    @ViewBuilder let lead: () -> Lead
    var body: some View {
        let rows = model.running
        VStack(spacing: 0) {
            NativeScreensTop(title: "All running", line: "\(rows.count) devices", lead: lead) { EmptyView() }
            GeometryReader { page in
                let side: CGFloat = 24, bottom: CGFloat = 20
                let grid = DeviceScreens.grid(count: rows.count, in: CGSize(width: page.size.width - side * 2, height: page.size.height - 8 - bottom))
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(grid.width), spacing: DeviceScreens.gridGap, alignment: .top), count: grid.columns),
                              spacing: DeviceScreens.gridGap) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, entry in
                            NativeScreensTile(model: model, entry: entry, title: DeviceScreens.title(entry, among: rows),
                                              index: index, count: rows.count, height: grid.height) { model.choose(entry.id) }
                        }
                    }
                    .padding(.top, 8).padding(.bottom, bottom).padding(.horizontal, side)
                    .frame(maxWidth: .infinity, minHeight: page.size.height)
                }
                .scrollBounceBehavior(.basedOnSize).scrollIndicators(.never)
            }
        }
    }
}

/// No device at all on this Mac.
struct NativeScreensNone<Lead: View>: View {
    let model: NativeScreensModel
    @ViewBuilder let lead: () -> Lead
    var body: some View {
        VStack(spacing: 0) {
            NativeScreensTop(title: "", line: "", lead: lead) { EmptyView() }
            VStack(spacing: 0) {
                NativeScreensShape(shape: .phone, height: 200)
                Text("No devices").font(.system(size: 17, weight: .semibold)).padding(.top, 30)
                if !model.problem.isEmpty {
                    Text(model.problem).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3).padding(.top, 5)
                }
            }
            .padding(.horizontal, 24).offset(y: -26)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
