import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Mac phone screen rules")
struct MacPhoneScreenRulesTests {
    private let saved = [BackendAppDeviceDiskSimulator(udid: "A", name: "Saved simulator", runtime: "iOS", state: "ready"),
                         BackendAppDeviceDiskSimulator(udid: "B", name: "Another simulator", runtime: "iOS", state: "shutdown")]

    @Test func currentCoreSimulatorStateOverridesSavedRunningFlag() {
        let json = #"{"devices":{"iOS":[{"udid":"A","state":"Shutdown"},{"udid":"B","state":"Booted"}]}}"#
        let rows = BackendAppDeviceInventoryParsing.verifiedSimulators(saved, json: json)
        #expect(rows.map(\.state) == ["shutdown", "ready"])
        #expect(rows.map(\.name) == saved.map(\.name))
    }

    @Test func emptyOrFailedLiveReadNeverReportsSavedRunningDevice() {
        #expect(BackendAppDeviceInventoryParsing.verifiedSimulators(saved, json: #"{"devices":{}}"#).allSatisfy { $0.state == "shutdown" })
        for json in [nil, "bad JSON", "{}"] as [String?] {
            #expect(BackendAppDeviceInventoryParsing.verifiedSimulators(saved, json: json).allSatisfy { $0.state == "unknown" })
        }
    }

    @Test func onlyMultipleDisplaysNeedAChooser() {
        for count in [0, 1] { #expect(!MacDisplaySelection.needsChooser(displayCount: count)) }
        for count in [2, 3, 8] { #expect(MacDisplaySelection.needsChooser(displayCount: count)) }
    }
}
