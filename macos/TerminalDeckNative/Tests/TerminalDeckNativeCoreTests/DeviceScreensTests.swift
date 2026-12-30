import Foundation
import Testing
@testable import TerminalDeckNativeCore

/// The Screens page (Asad, 26 Dec): its place in the side panel, which devices it shows, and who uses them.
@Suite("Screens page")
struct DeviceScreensTests {
    private func device(_ id: String, _ name: String, kind: String = "simulator", state: String = "ready", runtime: String = "iOS 27.0") -> DeviceEntry {
        let on = state == "ready"
        return .init(id: id, platform: kind == "emulator" || id.hasPrefix("android") ? "android" : "ios", kind: kind, state: state, available: on, name: name, runtime: runtime, canBoot: state == "shutdown", canShutDown: on)
    }

    @Test func thePageIsNamedScreensWithItsOwnIconAndOnlyWhereThereIsADevice() throws {
        let page = try #require(Sidebar21Pages.standard.first { $0.id == Sidebar21Pages.screensID })
        #expect(page.title == "Screens")
        #expect(Sidebar21Pages.standard.filter { $0.symbol == page.symbol }.count == 1, "no other page has its icon")
        #expect(Sidebar21Pages.screensID != "simulators", "the old id keeps opening the phone panel")
        #expect(Sidebar21Pages.catalogue(nil, cloud: true, screens: true).contains(page))
        #expect(!Sidebar21Pages.catalogue(nil, cloud: true, screens: false).contains(page))
        #expect(!Sidebar21Pages.defaults.contains(page.id) && !Sidebar21Pages.upgradeOrder.contains(page.id), "it joins once, by itself")
    }

    @Test func itJoinsAfterCloudOrTasksAndIsStillADefault() {
        #expect(Sidebar21Pages.addingScreens(["agents-all", "tasks", "cloud-page", "store"]) == ["agents-all", "tasks", "cloud-page", "screens", "store"])
        #expect(Sidebar21Pages.addingScreens(["agents-all", "tasks"]) == ["agents-all", "tasks", "screens"])
        #expect(Sidebar21Pages.addingScreens(["store"]) == ["store", "screens"])
        #expect(Sidebar21Pages.addingScreens(["screens", "store"]) == ["screens", "store"])
        func isDefault(_ ids: [String]) -> Bool { CloudBrainSettings.isDefault(.choice, "sidebar.pagePins.v1", .array(ids.map { .string($0) })) }
        #expect(isDefault(["agents-all", "tasks"]) && isDefault(["agents-all", "tasks", "cloud-page"]))
        #expect(isDefault(["agents-all", "tasks", "screens"]) && isDefault(["agents-all", "tasks", "cloud-page", "screens"]), "never sent as a choice of his")
        #expect(!isDefault(["screens", "tasks", "agents-all"]))
    }

    @Test func runningFirstThenTheOthersAlwaysInOneOrder() {
        let rows = [device("ios:B", "iPhone 17"), device("ios:OFF", "iPad", state: "shutdown"), device("android:1", "My phone", kind: "physical", runtime: ""),
                    device("mac:screen", "This Mac", kind: "mac"), device("avd:P", "Pixel 9", kind: "emulator", state: "booting", runtime: ""),
                    device("ios:A", "iPhone 16")]
        let listed = DeviceScreens.listed(rows)
        #expect(listed.running.map(\.id) == ["ios:A", "ios:B", "android:1", "avd:P"], "this Mac's own screen is no device here")
        #expect(listed.others.map(\.id) == ["ios:OFF"])
        #expect(DeviceScreens.listed(rows.reversed()) == listed, "a device never changes its place by itself")
        #expect(DeviceScreens.listed(rows, starting: ["ios:OFF"]).others.isEmpty, "started here: among the running at once")
        #expect(DeviceScreens.listed(rows, filter: .phones).all.map(\.id) == ["android:1"])
        #expect(!DeviceScreens.listed(rows, filter: .simulators).all.contains { $0.id == "android:1" })
        #expect(DeviceScreens.listed(rows, search: "17 ios").all.map(\.id) == ["ios:B"] && DeviceScreens.listed(rows, search: "emul").all.map(\.id) == ["avd:P"])
    }

    @Test func aRowSaysWhatItIsAndItsVersion() {
        let ios = device("ios:A", "iPhone 17"), android = device("avd:P", "Pixel 9", kind: "emulator", runtime: ""), own = device("ios:C", "My iPhone", kind: "physical")
        #expect([ios, android, own].map(DeviceScreens.kindLine) == ["Simulator", "Emulator", "iPhone"])
        #expect([ios, android].map(DeviceScreens.version) == ["27.0", ""])
        #expect([ios, android].map(DeviceScreens.system) == ["iOS 27.0", "Android"])
    }

    @Test func hisChoiceStaysAndNothingElseMovesTheCanvas() {
        let a = device("A", "A"), b = device("B", "B"), off = device("OFF", "C", state: "shutdown")
        func shown(_ rows: [DeviceEntry], chosen: String? = nil, last: String? = nil) -> String? {
            DeviceScreens.selected(DeviceScreens.listed(rows), chosen: chosen, shown: last)
        }
        #expect(shown([]) == nil)
        #expect(shown([off]) == "OFF" && shown([off, b]) == "B", "one that runs is there without a click")
        #expect(shown([a, b, off], last: "B") == "B", "a second one that starts moves nothing")
        #expect(shown([a, off], chosen: "OFF") == "OFF", "an off one he chose stays, with its Start")
        #expect(shown([a, off], chosen: "GONE", last: "OFF") == "A")
    }

    @Test func narrowFoldsTheSettingsFirstThenTheList() {
        typealias Parts = DeviceScreens.Parts
        #expect(DeviceScreens.parts(width: 1336, side: true) == Parts(list: true, side: true))
        #expect(DeviceScreens.parts(width: 1016, side: true) == Parts(list: true, side: true))
        #expect(DeviceScreens.parts(width: 1016, side: false) == Parts(list: true, side: false))
        #expect(DeviceScreens.parts(width: 736, side: true) == Parts(list: true, side: false), "a window of 1000")
        #expect(DeviceScreens.parts(width: 736, side: true, asked: true) == Parts(list: false, side: true), "he opened them: the list makes room")
        #expect(DeviceScreens.parts(width: 500, side: true) == Parts(list: false, side: false))
        #expect(DeviceScreens.parts(width: 500, side: true, asked: true) == Parts(list: false, side: false))
    }

    @Test func zoomGoesInStepsAndStops() {
        #expect(DeviceScreens.zoomed(0.8, larger: true) == .scale(1))
        #expect(DeviceScreens.zoomed(3, larger: true) == .scale(3) && DeviceScreens.zoomed(0.25, larger: false) == .scale(0.25))
    }

    @Test func aDeviceThatIsOffHasOnlyItsInfo() {
        #expect(DeviceScreens.sides(device("A", "A")) == [.settings, .apps, .info])
        #expect(DeviceScreens.sides(device("A", "A", state: "shutdown")) == [.info])
    }

    @Test func aSettingThatCannotBeReadHasNoRow() {
        let ios = DeviceScreenSettings(json: ["appearance": "dark", "textSize": ["value": "large", "steps": ["small", "medium", "large"]] as [String: Any], "language": "en-US"] as [String: Any])
        #expect(ios.rows == [.appearance, .textSize, .language] && ios.textSize?.at == 2)
        #expect(DeviceScreenSettings(json: ["appearance": "auto", "textSize": ["value": "huge", "steps": ["small", "large"]] as [String: Any]] as [String: Any]).rows.isEmpty)
        #expect(DeviceScreenSettings(json: ["appearance": "light"]).rows == [.appearance], "Android has no language for the whole phone")
        #expect(DeviceScreenSettings(json: NSNull()).rows.isEmpty)
        let codes = DeviceScreenSettings.languages(with: "en-US")
        #expect(DeviceScreenSettings.name("en-US") == "English (US)" && DeviceScreenSettings.name("ar") == "Arabic")
        #expect(DeviceScreens.short("AE0835B7-3AC6-467D-AB49-EF48CE064D22") == "AE0835B7…4D22" && DeviceScreens.short("emulator-5554") == "emulator-5554")
        #expect(codes.contains("en-US") && !codes.contains("en") && Set(codes).count == codes.count)
    }

    @Test func aNameGetsItsVersionOnlyWhenAnotherHasTheSameName() {
        let rows = [device("ios:A", "iPhone 17", runtime: "iOS 26.4"), device("ios:B", "iPhone 17"), device("ios:C", "iPad")]
        #expect(rows.map { DeviceScreens.title($0, among: rows) } == ["iPhone 17 · iOS 26.4", "iPhone 17 · iOS 27.0", "iPad"])
    }

    @Test func moreThanSixPlayOnlyInView() {
        #expect((0..<6).allSatisfy { DeviceScreens.isLive(index: $0, count: 6, inView: false) })
        #expect(DeviceScreens.isLive(index: 5, count: 9, inView: false))
        #expect(!DeviceScreens.isLive(index: 6, count: 9, inView: false))
        #expect(DeviceScreens.isLive(index: 6, count: 9, inView: true))
    }

    @Test func theGridFillsItsColumnAndNeverGetsUnreadable() {
        let page = CGSize(width: 1120, height: 832)
        for count in 1...12 {
            let grid = DeviceScreens.grid(count: count, in: page)
            #expect(grid.columns >= 1 && grid.columns <= count && grid.height >= 320)
            #expect(CGFloat(grid.columns) * grid.width + CGFloat(grid.columns - 1) * DeviceScreens.gridGap <= page.width + 1)
        }
        #expect(DeviceScreens.grid(count: 3, in: page).columns == 3)
        #expect(DeviceScreens.grid(count: 6, in: page).columns == 3, "two rows of three, never five and a lonely one")
        #expect(DeviceScreens.grid(count: 2, in: CGSize(width: 300, height: 400)).columns == 1, "narrow: under each other")
    }

    @Test func aPlainWhiteSheetIsToldFromAScreen() {
        func screen(_ body: UInt8, dot: UInt8? = nil) -> ScreenSignature {
            var samples = [UInt8](repeating: body, count: ScreenSignature.columns * ScreenSignature.rows)
            samples[ScreenSignature.columns + 4] = 0 // the clock
            if let dot { samples[ScreenSignature.columns * 20 + 12] = dot }
            return ScreenSignature(columns: ScreenSignature.columns, rows: ScreenSignature.rows, samples: samples)
        }
        #expect(screen(255).isPlainWhite && screen(243).isPlainWhite)
        #expect(!screen(255, dot: 90).isPlainWhite && !screen(20).isPlainWhite)
    }

    private func used(_ id: String, _ who: String, _ name: String, _ words: String, session: String? = nil, at: Double = 1_000, more: [String: Any] = [:]) -> [Any] {
        var row: [String: Any] = ["who": who, "name": name, "words": words, "at": at]
        if let session { row["sessionId"] = session }
        return [id, row.merging(more) { $1 }]
    }

    @Test func theLineSaysWhoAndTheLastStepUntilTheUseEnds() throws {
        var uses = DeviceUses()
        #expect(uses.current("ios:A") == nil && !uses.aiInUse)
        uses.receive(used("ios:A", "agent", "Claude", "tapped “Sign in”"))
        let step = try #require(uses.current("ios:A"))
        #expect(step.line { _ in nil } == "Claude · tapped “Sign in”")
        #expect(uses.aiInUse)
        uses.receive(["ios:A", NSNull()])
        #expect(uses.current("ios:A") == nil && !uses.aiInUse, "the line goes when the use ends")
        #expect(uses.steps("ios:A").count == 1)
        uses.receive(used("ios:A", "hoot", "Hoot", "typed 12 characters"))
        #expect(uses.current("ios:A")?.line { _ in nil } == "Hoot · typed 12 characters")
        #expect(uses.aiInUse, "Hoot is an AI too")
        uses.receive(used("ios:B", "session", "", "opened Settings", session: "s1"))
        #expect(uses.current("ios:B")?.line { $0 == "s1" ? "Desk App" : nil } == "Desk App · opened Settings")
        #expect(uses.current("ios:B")?.person { _ in nil } == "A session", "never an id")
        #expect(uses.current("ios:A")?.name == "Hoot", "each phone has its own")
    }

    @Test func aRecordedPhoneSaysSoBesideEveryStep() {
        var uses = DeviceUses()
        uses.receive(used("ios:A", "agent", "Claude", "started recording", more: ["recording": true]))
        #expect(uses.current("ios:A")?.line { _ in nil } == "Claude · started recording")
        uses.receive(used("ios:A", "agent", "Claude", "swiped up", more: ["recording": true]))
        #expect(uses.current("ios:A")?.line { _ in nil } == "Claude · swiped up · recording")
        uses.receive(used("ios:A", "agent", "Claude", "stopped recording"))
        #expect(uses.current("ios:A")?.line { _ in nil } == "Claude · stopped recording")
    }

    @Test func fiftyStepsAreKeptNewestFirst() {
        var uses = DeviceUses()
        for n in 1...60 { uses.receive(used("ios:A", "agent", "Claude", "typed \(n) characters")) }
        #expect(uses.steps("ios:A").count == 50)
        #expect(uses.steps("ios:A").first?.words == "typed 60 characters" && uses.steps("ios:A").last?.words == "typed 11 characters")
        #expect(Set(uses.steps("ios:A").map(\.id)).count == 50)
        uses.receive([]); uses.receive([7])
        #expect(uses.steps("ios:A").count == 50, "a message that says nothing changes nothing")
    }

    @Test func aFingerIsMarkedForASecondWhereItWas() throws {
        var uses = DeviceUses()
        uses.receive(used("ios:A", "agent", "Claude", "swiped up", at: 5_000, more: ["from": ["x": 0.5, "y": 0.8], "to": ["x": 0.5, "y": 0.2]]))
        let step = try #require(uses.current("ios:A"))
        #expect(step.from == CGPoint(x: 0.5, y: 0.8) && step.to == CGPoint(x: 0.5, y: 0.2))
        #expect(step.marks(at: Date(timeIntervalSince1970: 5.5)) && !step.marks(at: Date(timeIntervalSince1970: 6.5)))
        uses.receive(used("ios:A", "agent", "Claude", "read the screen", at: 5_000))
        #expect(uses.current("ios:A")?.marks(at: Date(timeIntervalSince1970: 5)) == false)
    }
}
