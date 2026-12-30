import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// fix11 (owner, 23 Dec: "this button in the corner is always showing something needs me about cloud ... sending six
/// thousand eight eighty three changes"): what the Cloud line says while saved items wait by themselves, and what it
/// counts as a change. Fixtures only: no network, no Keychain, no file.
@Suite("fix11: the Cloud line never cries wolf and counts changes, not file pieces")
struct CloudCornerLineFix11Tests {
    static let gate = CloudGate(features: ["cloud"], storageEntitled: true)
    static let at = Date(timeIntervalSince1970: 1_794_000_000)

    private func snapshot(waiting: Int = 0, fileParts: Int = 0) -> CloudAccountSnapshot {
        var made = CloudAccountSnapshot(phase: .signedIn, gate: Self.gate, displayName: "Fixture person",
                                        coverage: [CloudCoverage(sourceId: "fixture-I01", inventoryRow: "I01", complete: true, items: 3, bytes: 10, blockedReasons: [])],
                                        waitingRecords: waiting, cloudHead: CloudSequence(4), fetched: CloudSequence(4))
        made.waitingFileParts = fileParts
        return made
    }
    private func line(_ snapshot: CloudAccountSnapshot, waiting: [BackendCloudOverview.Waiting] = [],
                      passwords: BackendCloudSecretsPage? = nil) -> BackendCloudStatusLine {
        let input = BackendCloudOverviewInput(snapshot: snapshot, memory: .init(included: true),
                                              bootFiles: waiting.isEmpty ? nil : .init(waiting: waiting), passwords: passwords)
        let overview = BackendCloudOverviewBuilder.build(input)
        return BackendCloudStatusLineBuilder.build(.init(snapshot: snapshot, overview: overview, levelAt: Self.at), now: Self.at)
    }
    private func entry(_ id: String) -> BackendCloudOverview.Waiting { .init(id: id, text: "fixture words") }

    /// C03/C19: saved passwords not in the Cloud yet (held for an older Mac, or tried again by this Mac itself) and
    /// instruction files that wait by themselves never make the line "needs you"; real asks still do.
    @Test func waitsThatClearByThemselvesNeverNeedHim() {
        let sending = line(snapshot(waiting: 5), waiting: [entry("passwords:gaps")])
        #expect(sending.kind == .sending)
        #expect(sending.text == "Sending 5 changes…")
        #expect(sending.needs.isEmpty)
        let still = line(snapshot(), waiting: [entry("passwords:gaps")])
        #expect(still.kind == .checking)
        #expect(still.text == BackendCloudStatusLineWords.passwordsNotYet)
        for id in ["files:blocked", "files:home"] {
            let shown = line(snapshot(), waiting: [entry(id)])
            #expect(shown.kind != .needsYou, "\(id)")
            #expect(shown.needs.isEmpty, "\(id)")
        }
        // A real saved-passwords page whose only gaps are saves this Mac tries again by itself.
        var page = BackendCloudSecretsPage()
        page.standing = .protected
        page.gaps = ["Not saved to Cloud from this Mac: Browser data. It is tried again at the next sync."]
        page.gapKinds = ["Browser data"]
        let fromPage = line(snapshot(), passwords: page)
        #expect(fromPage.kind != .needsYou)
        #expect(BackendCloudStatusLineWords.short(fromPage.kind) != "Needs you")
        // What only he can do still needs him.
        let ask = BackendCloudOverview.Waiting(id: "passwords:approval:r1", text: "x", action: .reviewApproval(id: "r1"))
        let asked = line(snapshot(waiting: 5), waiting: [entry("passwords:gaps"), ask])
        #expect(asked.kind == .needsYou)
        #expect(asked.text == "Something needs you: a device asks for saved passwords")
        #expect(line(snapshot(), waiting: [entry("passwords:locked")]).kind == .needsYou)
    }

    /// C05: 32 KB pieces of files are not changes. The line and the Cloud page say the real count, and "your files".
    @Test func filePiecesAreNeverCountedAsChanges() {
        #expect(line(snapshot(waiting: 43, fileParts: 40)).text == "Sending 3 changes and your files…")
        #expect(line(snapshot(waiting: 41, fileParts: 40)).text == "Sending 1 change and your files…")
        #expect(line(snapshot(waiting: 40, fileParts: 40)).text == "Sending your files…")
        #expect(line(snapshot(waiting: 12)).text == "Sending 12 changes…")
        #expect(BackendCloudOverviewWords.goingUp(3, files: true) == "3 changes and your files on this Mac are still going up.")
        #expect(BackendCloudOverviewWords.goingUp(0, files: true) == "Your files on this Mac are still going up.")
        #expect(BackendCloudOverviewWords.goingUp(3, files: false) == BackendCloudOverviewWords.goingUp(3))
        // A local re-read keeps the count it was given, never more pieces than rows; other copies carry it.
        let read = snapshot().withLocalProgress(coverage: [], waitingRecords: 43, blockedRecords: 0, baseline: nil,
                                                fetched: CloudSequence(4), waitingFileParts: 40)
        #expect(read.waitingChanges == 3)
        #expect(snapshot().withLocalProgress(coverage: [], waitingRecords: 2, blockedRecords: 0, baseline: nil,
                                             fetched: CloudSequence(4), waitingFileParts: 9).waitingChanges == 0)
        #expect(read.carried(phase: .signedIn, problem: nil).waitingFileParts == 40)
        // An outbox that does not count pieces: every row is a change, as before.
        #expect(snapshot().withLocalProgress(coverage: [], waitingRecords: 7, blockedRecords: 0, baseline: nil,
                                             fetched: CloudSequence(4)).waitingChanges == 7)
    }
}
