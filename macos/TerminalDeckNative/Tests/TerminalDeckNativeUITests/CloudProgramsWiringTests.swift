import Foundation
import Testing
@testable import TerminalDeckNative
import TerminalDeckBackend
import TerminalDeckNativeCore

@Suite("Released AI program wiring")
struct CloudProgramsWiringTests {
  @Test func theReleasedEngineAdmitsProgramsUnderTheExistingSettingsSwitch() {
    #expect(NativeCloudBrainRegistration.brainDomains.contains(BackendCloudPrograms.domain))
    #expect(CloudSyncKind.settings.rows.contains(BackendCloudPrograms.inventoryRow))
  }
  @Test @MainActor func testCompositionsDoNotAcquireARealInstaller() {
    #expect(NativeCloudPrograms.factory == nil)
  }
  @Test func signInSetupAndStopUseTheSameReleasedRunningOwner() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent("Sources/TerminalDeckNative/NativeCloudBrainRegistration.swift"), encoding: .utf8)
    #expect(source.contains("try await self.programs.enable(context, account: self.accountBinding)"))
    #expect(source.components(separatedBy: "await programs.pause()").count == 3)
    let factory = try String(contentsOf: root.appendingPathComponent("Sources/TerminalDeckNative/NativeCloudPrograms.swift"), encoding: .utf8)
    #expect(!factory.contains("capabilities.enabled"))
    #expect(!factory.contains("arrivalContent"))
    #expect(!factory.contains("ArrivalEntry"))
  }
}
