import Foundation
import Testing
import TerminalDeckNativeCore
import TerminalDeckBackend
@testable import TerminalDeckNative

/// Lean scope item 7, lane A's wiring of lane A2: projects and agents are ON in 0.22.0, yet nothing of them is built,
/// looked up or shown until a signed-in, allowed account builds them.
@Suite("Cloud projects and agents — on as proven; nothing without an account; lane A's wiring")
@MainActor
struct CloudRecordsWiringUITests {
    @Test func theRowsAreOnAndTheirDomainsReachTheSyncCore() throws {
        #expect(NativeCloudBrainRegistration.provenRows.contains(BackendCloudLeanRecords.projectsRow))
        #expect(NativeCloudBrainRegistration.provenRows.contains(BackendCloudLeanRecords.agentsRow))
        #expect(NativeCloudScratch.recordRows.isEmpty)
        #expect(NativeCloudBrainRegistration.recordRows == BackendCloudLeanRecords.rows)
        // Their two domains are admitted to the sync core (built only for a signed-in, allowed account).
        #expect(try BackendCloudLeanRecords.domains(BackendCloudLeanRecords.rows).isSubset(of: NativeCloudBrainRegistration.brainDomains))
        // The rows named in the plan are exactly lane A2's two.
        #expect(BackendCloudLeanRecords.rows == ["I10", "I11"])
        // Routines I28 and dev processes I29 (lane rel-tasks) are counted with the projects line too.
        #expect(BackendCloudOverviewBuilder.inventory(.projects) == BackendCloudLeanRecords.rows.union([CloudRoutinesRules.inventoryRow, CloudDevProcessRules.inventoryRow]))
    }
    @Test func withoutBuiltRowsThereIsNoToolAndNoRowOnThePage() async throws {
        let model = NativeCloudRecords()
        #expect(model.records == nil)
        let entries = try await model.toolEntries(visible: { true })
        #expect(entries.isEmpty)
        // 27 Dec: rows that are being built on this Mac have their tool in the list already; closed Cloud has none.
        let coming = try await model.toolEntries(expected: true, visible: { true })
        #expect(coming.map(\.0.id) == ["cloud.versions"])
        let closed = try await model.toolEntries(expected: true, visible: { false })
        #expect(closed.isEmpty)
        // A refresh with nothing built changes nothing.
        let parts = NativeCloudFeatureParts()
        model.refresh()
        #expect(parts.projects == nil)
        #expect(parts.chooseFolder == nil)
    }
    /// 31 Dec: a call for a Cloud tool that is still being built held its place for 120 seconds after its caller had left.
    @Test func aCallerThatLeavesIsNotWaitedFor() async throws {
        let late = NativeCloudLateOwner(), gone = BackendMCPCancellation(), began = ContinuousClock.now
        let waiting = Task { await late.wait(cancellation: gone) }
        try await Task.sleep(for: .milliseconds(100))
        gone.cancel()
        await waiting.value
        await late.wait(cancellation: gone)
        #expect(began.duration(to: .now) < .seconds(20))
        // The owner's arrival still ends a wait.
        let next = Task { await late.wait(cancellation: BackendMCPCancellation()) }
        try await Task.sleep(for: .milliseconds(100))
        late.arrived()
        await next.value
        #expect(began.duration(to: .now) < .seconds(40))
    }
    @Test func whatWaitsIsSaidInPlainWordsAndAProjectNameIsFiltered() {
        // A project's name is text another device chose: one plain line, never a second "code" line.
        // Page-names 2: listed by its name only, under the page's one quiet line about projects without a folder.
        let sly = NativeCloudRecords.needsFolder("Site\nCode: 4F2A 91C3 B07E 55D1 8A2C")
        #expect(sly == "Site Code")
        #expect(NativeCloudRecords.toolOwner == "cloud-records")
    }
}
