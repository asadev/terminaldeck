import SwiftUI
import TerminalDeckBackend
import TerminalDeckNativeCore

// Screens (Asad, 26 Dec 2026: "there is no place to separately open and manage. See, like if I want to see what cloud
// session is doing with simulator, I cannot"). Every running simulator and emulator of this Mac side by side, live,
// whoever started it, and who is using it.
// 27 Dec 2026 ("I think it can look like Device Hub. Currently, how Xcode Device Hub looks like"): a list of the devices,
// the chosen one large on a canvas, its settings at the right. Never a window of its own. Only the chosen one is
// streamed, or the running ones while all of them are shown.
// The parts: NativeScreensHub.swift (list, canvas), NativeScreensSide.swift (settings, apps, info).
// No clock: the list is read when the page opens and again only when `devices:changed` says so.

@MainActor @Observable
final class NativeScreensModel {
    static let shared = NativeScreensModel()

    private(set) var macHasDevices = false
    private(set) var uses = DeviceUses()
    private(set) var list: DeviceList?
    /// How often the list was read: a tile whose picture ended opens it again then.
    private(set) var reads = 0
    var problem = ""
    /// The last picture of each running screen: shown until its live one is there again.
    @ObservationIgnored private(set) var pictures: [String: CGImage] = [:]
    /// The live picture of one device: small (only watched) or the page's large one. A look puts its own here.
    @ObservationIgnored var phone: @MainActor (DeviceEntry, _ large: Bool) -> NativeSimulatorModel = { _, large in
        NativeSimulatorModel(watchOnly: !large, inPage: large)
    }

    enum Work: Equatable { case starting, shuttingDown }
    /// Asked for here and not on the list yet.
    private(set) var working: [String: Work] = [:]
    /// Asked for and answered; the next list says it.
    @ObservationIgnored private var answered: Set<String> = []
    @ObservationIgnored private var open = false
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var readAgain = false
    @ObservationIgnored private var subscriptions: [EngineSubscription] = []

    // What the page shows. Kept while the app runs, so coming back finds it as it was.
    /// His own choice in the list. Without one the page chooses (`DeviceScreens.selected`).
    private(set) var chosen: String?
    /// What stood on the canvas last.
    @ObservationIgnored private var shown: String?
    /// All running screens as a grid.
    var showsGrid = false
    var search = ""
    var filter = DeviceScreens.Filter.all
    /// The right part is wanted; remembered.
    var showsSide: Bool { didSet { defaults.set(showsSide, forKey: Self.sideKey) } }
    /// He opened it himself in a window too narrow for all three parts.
    var asksForSide = false
    var side: DeviceScreens.Side { didSet { defaults.set(side.rawValue, forKey: Self.tabKey) } }
    /// The elements of the screen are being marked: that card takes the right part's place.
    var annotating = false
    private(set) var creating = false
    /// An emulator has another id while it runs.
    @ObservationIgnored private var otherID: [String: String] = [:]
    /// Carries out the device menu's changes for a device that is not streamed.
    @ObservationIgnored lazy var menuPhone = NativeSimulatorModel(watchOnly: true)
    static let sideKey = "screens.side.v1", tabKey = "screens.side-tab.v1"
    @ObservationIgnored private let defaults: UserDefaults

    typealias Invoke = @MainActor (String, [Any?]) async throws -> Any
    @ObservationIgnored private let invoke: Invoke
    @ObservationIgnored private let ready: @MainActor () -> Bool
    @ObservationIgnored private let look: @Sendable () -> Bool

    init(invoke: @escaping Invoke = { try await EngineBridge.shared.invoke($0, $1) },
         ready: @escaping @MainActor () -> Bool = { EngineBridge.shared.isReady },
         look: @escaping @Sendable () -> Bool = { BackendAppDeviceListWatch.macHasDevices() }, defaults: UserDefaults = .standard) {
        self.invoke = invoke; self.ready = ready; self.look = look; self.defaults = defaults
        showsSide = defaults.object(forKey: Self.sideKey) as? Bool ?? true
        side = defaults.string(forKey: Self.tabKey).flatMap(DeviceScreens.Side.init) ?? .settings
    }

    /// One question or change about a device (`devices:*`), for the page's own parts.
    func call(_ channel: String, _ args: [Any?]) async throws -> Any { try await invoke(channel, args) }

    // MARK: Messages

    /// Once, when the app is ready: who uses a phone is known before the page is ever opened.
    func start() {
        guard subscriptions.isEmpty else { return }
        subscriptions = ["devices:changed", "devices:used"].map { channel in
            EngineBridge.shared.on(channel) { [weak self] args in self?.received(channel, args) }
        }
        Task { await lookForDevices() }
    }
    func received(_ channel: String, _ args: [Any]) {
        if channel == "devices:used" { uses.receive(args); return }
        Task { await changed() }
    }
    func changed() async {
        await lookForDevices()
        if open { await read() }
    }
    func lookForDevices() async {
        let look = self.look
        let has = await Task.detached(priority: .utility) { look() }.value
        if has != macHasDevices { macHasDevices = has }
    }

    // MARK: The list

    func opened() async { open = true; await read() }
    func left() { open = false; problem = "" }

    private func read() async {
        guard ready() else { return }
        if reading { readAgain = true; return }
        reading = true
        repeat {
            readAgain = false
            do {
                if let next = DeviceList(json: try await invoke("devices:list", [])) { list = next; reads += 1; settle() }
            } catch { problem = Self.words(error) }
        } while readAgain
        reading = false
    }
    /// A start or shut down is over once it was answered and the list (or the list already read) says so.
    private func settle() {
        for id in answered { working[id] = nil }
        answered = []
        let on = Set((list?.devices ?? []).filter(\.available).map(\.id))
        pictures = pictures.filter { on.contains($0.key) }
    }
    func keep(_ picture: CGImage, of id: String) {
        // Small enough to hold for every running screen.
        let width: CGFloat = 640
        pictures[id] = ScreenPixelFitter.fit(picture, to: CGSize(width: width, height: width * CGFloat(picture.height) / CGFloat(max(1, picture.width))))
    }
    private var starting: Set<String> { Set(working.filter { $0.value == .starting }.keys) }
    /// Every device, and the ones the search and the filter leave in the list.
    var everything: DeviceScreens.Listed { DeviceScreens.listed(list?.devices ?? [], starting: starting) }
    var listed: DeviceScreens.Listed { DeviceScreens.listed(list?.devices ?? [], starting: starting, filter: filter, search: search) }
    var running: [DeviceEntry] { everything.running }

    // MARK: The one on the canvas

    /// A search or a filter never takes the device off the canvas.
    var selected: DeviceEntry? {
        let all = everything
        let mine = chosen.map { id in all.all.contains { $0.id == id } ? id : otherID[id] ?? id }
        let id = DeviceScreens.selected(all, chosen: mine, shown: shown)
        return all.all.first { $0.id == id }
    }
    func choose(_ id: String) { chosen = id; showsGrid = false; problem = "" }
    func nowShown(_ id: String?) { shown = id }

    /// The models a new simulator can be, newest first, and their system.
    func newModels() async -> (system: String, names: [String]) {
        let answer = (try? await invoke("devices:models", [])) as? [String: Any]
        return (answer?["system"] as? String ?? "", answer?["models"] as? [String] ?? [])
    }
    /// It is made and shown, not started.
    func create(_ model: String, system: String) async {
        guard !creating else { return }
        creating = true; problem = ""
        defer { creating = false }
        do {
            let answer = try await invoke("devices:create", [model, system]) as? [String: Any]
            await read()
            if let id = answer?["id"] as? String { choose(id) }
        } catch { problem = Self.words(error) }
    }

    // MARK: Start and shut down

    func startDevice(_ entry: DeviceEntry) async { await ask("devices:boot", entry, .starting, refused: "It would not start.") }
    func shutDown(_ entry: DeviceEntry) async { await ask("devices:shutdown", entry, .shuttingDown, refused: "It would not shut down.") }

    private func ask(_ channel: String, _ entry: DeviceEntry, _ work: Work, refused: String) async {
        guard working[entry.id] == nil else { return }
        problem = ""; working[entry.id] = work
        do {
            switch DeviceOutcome(json: try await invoke(channel, [entry.id]), fallback: refused) {
            case .refused(let message): working[entry.id] = nil; problem = message
            case .ok(let id):
                if let id, id != entry.id { otherID[entry.id] = id; otherID[id] = entry.id }
                // The message that it is done may have come, and been read, before this answer.
                let row = list?.devices.first { $0.id == entry.id }
                if (row?.available ?? false) == (work == .starting) { working[entry.id] = nil } else { answered.insert(entry.id) }
            }
        } catch { working[entry.id] = nil; problem = Self.words(error) }
    }
    static func words(_ error: any Error) -> String {
        let text = error.localizedDescription
        return text.isEmpty ? "The simulators could not be read." : text
    }

    // MARK: Who

    func person(_ step: DeviceUseStep) -> String { step.person(session: Self.sessionName) }
    func line(_ step: DeviceUseStep) -> String { step.line(session: Self.sessionName) }
    private static func sessionName(_ id: String) -> String? {
        SIDEBARSessionLine.name(of: id, page: nil, store: .shared)
    }
}

struct NativeScreensPage: View {
    @State private var model = NativeScreensModel.shared
    @State private var app = AppModel.shared

    var body: some View {
        NativeScreensBoard(model: model)
            .task(id: app.canRun) { await model.opened() }
            .onDisappear { model.left() }
    }
}

/// The side panel's mark while an AI drives a screen: the size and place of a session row's dot. Blue, because the
/// orange one says "needs you" (15 Nov), and nothing here does.
struct NativeScreensDot: View {
    var onAccent = false
    var body: some View {
        Circle().fill(onAccent ? Color.white : Color.accentColor).frame(width: 8, height: 8)
            .frame(width: 22).padding(.trailing, -2)
            .help("An AI is using a screen").accessibilityLabel("An AI is using a screen")
    }
}

// MARK: - Several: a tile each

/// One screen in the grid: its live picture in its frame, its name, and who is using it.
struct NativeScreensTile: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    let title: String
    let index: Int
    let count: Int
    let height: CGFloat
    let open: () -> Void
    @State private var inView = false
    @State private var hovered = false
    @FocusState private var closeFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Button(action: open) {
                NativeScreensPicture(model: model, entry: entry, live: DeviceScreens.isLive(index: index, count: count, inView: inView))
                    .frame(height: height).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Show large")
            .accessibilityLabel(title).accessibilityHint("Shows it large")
            .accessibilityAction(named: "Shut down") { shutDown() }
            HStack(spacing: 6) {
                Color.clear.frame(width: 20, height: 20) // the name stays in the middle
                Text(title).font(DeckTokens.Typography.rowTitle).lineLimit(1).truncationMode(.middle)
                Button(action: shutDown) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 20, height: 20).background(Color.primary.opacity(0.08), in: .circle).contentShape(.circle)
                }
                .buttonStyle(.plain).focused($closeFocused)
                .opacity(hovered || closeFocused ? 1 : 0.011) // never 0: the keyboard and VoiceOver still reach it
                .disabled(!entry.canShutDown || model.working[entry.id] != nil)
                .help("Shut down").accessibilityLabel("Shut down")
            }
            .padding(.top, 12)
            NativeScreensLine(model: model, deviceID: entry.id).padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .onHover { hovered = $0 }
        .onScrollVisibilityChange(threshold: 0.05) { inView = $0 }
        .accessibilityElement(children: .contain)
    }

    private func shutDown() { Task { await model.shutDown(entry) } }
}

/// The one quiet line under a tile: who uses it and what was done last. A click shows the last steps.
struct NativeScreensLine: View {
    let model: NativeScreensModel
    let deviceID: String
    @State private var steps = false

    var body: some View {
        ZStack {
            Color.clear.frame(width: 1, height: 18) // its room is there without a line too: nothing moves
            if model.working[deviceID] == .shuttingDown {
                Text("Shutting down…")
            } else if let step = model.uses.current(deviceID) {
                Button { steps.toggle() } label: { Text(model.line(step)).contentShape(.rect) }
                    .buttonStyle(.plain)
                    .help(model.line(step)).accessibilityHint("Shows the last steps")
                    .deckMenu(isPresented: $steps, width: 320) { NativeScreensSteps(model: model, deviceID: deviceID) }
            }
        }
        .font(DeckTokens.Typography.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        .frame(height: 18)
    }
}

// MARK: - The picture

enum NativeScreensGuess {
    /// The shape before the picture arrives, so nothing jumps when it does.
    static func points(_ entry: DeviceEntry) -> CGSize {
        if entry.name.contains("iPad") { return CGSize(width: 820, height: 1180) }
        return entry.platform == "android" ? CGSize(width: 412, height: 915) : CGSize(width: 402, height: 874)
    }
    static func details(_ entry: DeviceEntry) -> DeviceDetails {
        DeviceDetails(id: entry.id, name: entry.name, platform: entry.platform, kind: entry.kind)
    }
}

/// Makes a view's device model once, the first time it is drawn, not each time the view is described again.
@MainActor final class NativeScreensPhone {
    private var made: NativeSimulatorModel?
    /// The Record button of the large one: it is there as long as somebody holds it.
    private(set) var recorder: NativeSimRecorder?
    func phone(_ model: NativeScreensModel, _ entry: DeviceEntry, large: Bool) -> NativeSimulatorModel {
        if let made { return made }
        let phone = model.phone(entry, large)
        made = phone
        if large { recorder = NativeDeviceDirectRecorder.attach(to: phone) }
        return phone
    }
    /// Left while it records: the video is finished and saved.
    func left() {
        guard let recorder, recorder.isRecording else { return }
        Task { await recorder.stop() }
    }
}

/// A small live picture in its device's frame, only watched.
struct NativeScreensPicture: View {
    let model: NativeScreensModel
    let entry: DeviceEntry
    let live: Bool
    @State private var held = NativeScreensPhone()
    private var phone: NativeSimulatorModel { held.phone(model, entry, large: false) }
    @State private var still = NativeScreensStill()

    var body: some View {
        GeometryReader { geometry in
            let shape = phone.frameContent ?? NativeScreensGuess.points(entry)
            let frame = NativePhoneFrame.spec(for: phone.device ?? NativeScreensGuess.details(entry), content: shape)
            let layout = frame?.layout(content: shape, in: geometry.size)
            let hole = layout?.screen ?? DeviceGeometry.fitted(content: shape, in: geometry.size)
            let radius = layout.map { $0.unit * (frame?.screenRadius ?? 0) } ?? 12
            ZStack(alignment: .topLeading) {
                if let frame, let layout { NativePhoneFrameView(frame: frame, layout: layout) }
                ZStack(alignment: .topLeading) {
                    DeviceScreenSurface(model: phone, cornerRadius: radius)
                    NativeScreensCover(picture: NativeScreensCover.picture(entry, phone, still.covers, model), word: NativeScreensCover.word(entry, phone, still.covers))
                    NativeScreensTouchMark(deviceID: entry.id, model: model,
                                           fitted: DeviceGeometry.fitted(content: phone.fitSize ?? hole.size, in: hole.size))
                }
                .background(NativePhoneFrameView.deviceBlack)
                .overlay(alignment: .top) {
                    if frame?.punchHole == true {
                        let side = max(4, hole.width * 0.034)
                        Circle().fill(NativePhoneFrameView.deviceBlack).frame(width: side, height: side).padding(.top, hole.width * 0.03)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .frame(width: hole.width, height: hole.height)
                .position(x: hole.midX, y: hole.midY)
            }
        }
        .modifier(NativeScreensPlaying(model: model, entry: entry, phone: phone, still: still, live: live))
        .accessibilityHidden(true)
    }
}

/// What lies on a device's screen while its own picture is not there: the last one, or one quiet word on black.
struct NativeScreensCover: View {
    let picture: CGImage?
    let word: String

    /// `hides`: the live picture is there and is a plain white sheet for a moment.
    @MainActor static func picture(_ entry: DeviceEntry, _ phone: NativeSimulatorModel, _ hides: Bool, _ model: NativeScreensModel) -> CGImage? {
        entry.available && (hides || phone.videoSize == nil) ? model.pictures[entry.id] : nil
    }
    @MainActor static func word(_ entry: DeviceEntry, _ phone: NativeSimulatorModel, _ hides: Bool) -> String {
        guard hides || phone.videoSize == nil else { return "" }
        return entry.available && (phone.directFailure != nil || !phone.problem.isEmpty) ? "No picture" : "Starting"
    }
    var body: some View {
        Group {
            if let picture {
                Image(decorative: picture, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(NativePhoneFrameView.deviceBlack)
            } else if !word.isEmpty {
                Text(word).font(DeckTokens.Typography.callout).foregroundStyle(Color.white.opacity(0.7)).lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(NativePhoneFrameView.deviceBlack)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Never a blank white screen: an app that is opening has drawn nothing yet, so for that moment (four seconds at most,
/// then the truth) the last picture stays. The pictures themselves arrive as ever.
@MainActor @Observable
final class NativeScreensStill {
    private(set) var covers = false
    @ObservationIgnored private var white = false
    @ObservationIgnored private var tired = false
    @ObservationIgnored private var end: Task<Void, Never>?
    @ObservationIgnored private var keeping: Task<Void, Never>?
    @ObservationIgnored private let most: Duration

    init(most: Duration = .seconds(4)) { self.most = most }

    func follow(_ phone: NativeSimulatorModel, _ id: String, in model: NativeScreensModel) {
        phone.player.onScreensSignature = { [weak self, weak phone, weak model] signature in
            guard let self, let phone, let model else { return }
            self.saw(signature) { self.keep(phone, id, in: model) }
        }
    }
    func stop(_ phone: NativeSimulatorModel, _ id: String, in model: NativeScreensModel) {
        keep(phone, id, in: model)
        phone.player.onScreensSignature = nil
        keeping?.cancel(); keeping = nil
        end?.cancel(); end = nil
        covers = false; white = false; tired = false
    }

    func saw(_ signature: ScreenSignature, keep: @escaping @MainActor () -> Void) {
        white = signature.isPlainWhite
        guard white else {
            end?.cancel(); end = nil; tired = false
            if covers { covers = false }
            // The picture a moment after a change, once for all the changes of that moment.
            if keeping == nil {
                keeping = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    self.keeping = nil
                    keep()
                }
            }
            return
        }
        guard !covers, !tired else { return }
        covers = true
        end = Task { [weak self, most] in
            try? await Task.sleep(for: most)
            guard let self, !Task.isCancelled else { return }
            self.tired = true; self.covers = false
        }
    }
    private func keep(_ phone: NativeSimulatorModel, _ id: String, in model: NativeScreensModel) {
        guard !white, phone.device != nil, let picture = phone.player.currentPicture() else { return }
        model.keep(picture, of: id)
    }
}

/// Opens a screen's picture and ends it. On: the picture and its helper. Off: both end and the last picture stays. One
/// that ended by itself is opened again when the list was read anew, three times at most without a picture.
struct NativeScreensPlaying: ViewModifier {
    let model: NativeScreensModel
    let entry: DeviceEntry
    let phone: NativeSimulatorModel
    let still: NativeScreensStill
    let live: Bool
    @State private var openings = 0

    /// What makes it look at its picture again: playing or not, running or not, and the list read anew.
    private struct Turn: Equatable { var live: Bool; var running: Bool; var reads: Int }

    func body(content: Content) -> some View {
        content
            .task(id: Turn(live: live, running: entry.available, reads: model.reads)) { await play() }
            .onChange(of: phone.videoSize != nil) { _, shown in if shown { openings = 0 } }
            .onDisappear { end() }
    }

    private func end() { still.stop(phone, entry.id, in: model); phone.disappear() }

    private func play() async {
        guard live, entry.available else { end(); return }
        phone.appear()
        still.follow(phone, entry.id, in: model)
        guard phone.device == nil, phone.busy.isEmpty, openings < 4 else { return }
        openings += 1
        await phone.open(entry.id)
        if Task.isCancelled, phone.device == nil { openings -= 1 } // left before it opened: not a try
    }
}

/// The last steps on a phone, newest first, each with its time.
struct NativeScreensSteps: View {
    let model: NativeScreensModel
    let deviceID: String
    var body: some View {
        let steps = model.uses.steps(deviceID)
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(steps) { step in
                    HStack(spacing: 12) {
                        Text(model.line(step)).font(.system(size: DeckMenuMetrics.text)).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 0)
                        Text(step.at, format: .dateTime.hour().minute().second())
                            .font(.system(size: DeckMenuMetrics.detailText)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, DeckMenuMetrics.rowHorizontal).frame(height: DeckMenuMetrics.rowHeight)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(height: min(CGFloat(steps.count) * DeckMenuMetrics.rowHeight, 300))
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Where an agent just tapped (a ring) or swiped (a line), for about a second, on the live picture.
struct NativeScreensTouchMark: View {
    let deviceID: String
    var model: NativeScreensModel = .shared
    /// The picture's place in the view.
    let fitted: CGRect
    var body: some View {
        if let step = model.uses.current(deviceID), step.marks(at: Date()) {
            Mark(step: step, fitted: fitted).id(step.id).allowsHitTesting(false).accessibilityHidden(true)
        }
    }
    private struct Mark: View {
        let step: DeviceUseStep
        let fitted: CGRect
        @State private var gone = false
        @Environment(\.agkitOffscreenSolid) private var drawnForALook
        var body: some View {
            Canvas { context, _ in
                guard let from = step.from.map(place) else { return }
                let radius = max(9, fitted.width * 0.06)
                let end = step.to.map(place) ?? from
                if step.to != nil {
                    var path = Path(); path.move(to: from); path.addLine(to: end)
                    context.stroke(path, with: .color(.white.opacity(0.7)), style: .init(lineWidth: radius * 0.55, lineCap: .round))
                    context.stroke(path, with: .color(.accentColor), style: .init(lineWidth: radius * 0.35, lineCap: .round))
                }
                let ring = Path(ellipseIn: CGRect(x: end.x - radius, y: end.y - radius, width: radius * 2, height: radius * 2))
                context.fill(ring, with: .color(.accentColor.opacity(0.25)))
                context.stroke(ring, with: .color(.white.opacity(0.7)), lineWidth: 4)
                context.stroke(ring, with: .color(.accentColor), lineWidth: 2)
            }
            .opacity(gone ? 0 : 1)
            .onAppear { if !drawnForALook { withAnimation(.easeIn(duration: 1)) { gone = true } } }
        }
        private func place(_ point: CGPoint) -> CGPoint {
            CGPoint(x: fitted.minX + point.x * fitted.width, y: fitted.minY + point.y * fitted.height)
        }
    }
}
