import Foundation
import Testing
import TerminalDeckNativeCore
import TerminalDeckBackend
@testable import TerminalDeckNative

/// 15 Dec (idle CPU, 15 Dec review): the open Cloud page re-read its records and rebuilt its whole model every 3 s even
/// when nothing had changed. Its timer now rebuilds only when the account's sync state moved, or after
/// `quietRebuildSeconds` with nothing moving. No window is shown, no Keychain item or network is used.
@Suite("Cloud page: rebuilt only when something changed")
@MainActor
struct CloudContentsQuietTimerTests {
    typealias F = BackendCloudContentsFixture
    let now = Int64(Date().timeIntervalSince1970 * 1000)

    @Test func leavingReleasesListsAndALateOwnerCannotRefillThem() async throws {
        let account = NativeCloudAccount()
        account.fixtureSnapshot(F.snapshot(now: now))
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let at = now
        let model = NativeCloudContentsModel(account: account, read: { F.contents(now: at) },
            deletions: NativeCloudDeleteOps(read: { _ in
                entered.continuation.yield()
                for await _ in release.stream { break }
                return .init()
            }))
        let read = Task { await model.refresh() }
        for await _ in entered.stream { break }
        #expect(model.model != nil)
        model.opened = .init(itemId: "fixture", versionId: nil, text: "fixture text")
        model.revealed = .init(itemId: "fixture", value: "fixture value")
        model.stop()
        #expect(model.model == nil && model.handles.isEmpty)
        #expect(model.opened == nil && model.revealed == nil)
        #expect(model.fileVersions.isEmpty && model.binGroups.isEmpty)
        release.continuation.yield(); release.continuation.finish()
        await read.value
        #expect(model.model == nil && model.handles.isEmpty)
        entered.continuation.finish()
    }

    @Test func aSlowOwnerDoesNotHoldTheNextListing() async throws {
        let account = NativeCloudAccount()
        account.fixtureSnapshot(F.snapshot(now: now))
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var asked = 0
        let at = now
        let model = NativeCloudContentsModel(account: account, read: {
            asked += 1
            return F.contents(now: at + Int64(asked))
        }, deletions: NativeCloudDeleteOps(read: { _ in
            entered.continuation.yield()
            for await _ in release.stream { break }
            return .init()
        }))
        await model.refresh(waitForDetails: false)
        for await _ in entered.stream { break }
        #expect(model.model?.items.isEmpty == false)
        #expect(model.readingDetails)
        await model.refresh(waitForDetails: false)
        #expect(asked == 2, "a new feed listing finishes while the first owner read is held")
        release.continuation.yield(); release.continuation.finish()
        await model.refresh()
        #expect(!model.readingDetails)
        entered.continuation.finish()
        model.stop()
    }

    @Test func theTimerRebuildsOnlyOnAChangeOrAfterTheQuietWait() async {
        let account = NativeCloudAccount()
        account.fixtureSnapshot(F.snapshot(now: now))
        var asked = 0
        let model = NativeCloudContentsModel(account: account, read: { asked += 1; return F.contents(now: 0) })
        // Never built: the first look builds.
        #expect(model.refreshDue())
        await model.refresh()
        #expect(asked == 1)
        let built = Date()
        // Nothing moved: the next looks (every 3 s) read and build nothing.
        #expect(!model.refreshDue(at: built.addingTimeInterval(3)))
        #expect(!model.refreshDue(at: built.addingTimeInterval(NativeCloudContentsModel.quietRebuildSeconds - 3)))
        // Nothing moved for the quiet wait: it builds once more (names, settings and times without a signal).
        #expect(model.refreshDue(at: built.addingTimeInterval(NativeCloudContentsModel.quietRebuildSeconds + 1)))
        // A change arrived from the Cloud (the feed's head moved): the very next look builds, then waits again.
        account.fixtureSnapshot(F.snapshot(now: now, behind: 3))
        #expect(model.refreshDue(at: built.addingTimeInterval(3)))
        await model.refresh()
        #expect(asked == 2)
        #expect(!model.refreshDue(at: Date().addingTimeInterval(3)))
        // 31 Dec: a build that took 2 s is not followed by the next one after 3 s, although something moved; a clock that was set
        // back an hour does not hold the page still.
        account.fixtureSnapshot(F.snapshot(now: now, behind: 5))
        model.lastBuildTook = 2
        #expect(!model.refreshDue(at: Date().addingTimeInterval(3)))
        #expect(model.refreshDue(at: Date().addingTimeInterval(2 * NativeCloudContentsModel.buildShare + 1)))
        #expect(model.refreshDue(at: Date().addingTimeInterval(-3_600)))
        model.lastBuildTook = 0
        // Signing out is a change too: the page clears at once, as before.
        account.fixtureSnapshot(CloudAccountSnapshot(phase: .signedOut, gate: .closed))
        #expect(model.refreshDue(at: Date().addingTimeInterval(3)))
        await model.refresh()
        #expect(model.model == nil)
        #expect(asked == 2)
    }

    @Test func openingThePageAgainAlwaysBuildsOnce() async {
        let account = NativeCloudAccount()
        account.fixtureSnapshot(F.snapshot(now: now))
        let model = NativeCloudContentsModel(account: account, read: { F.contents(now: 0) })
        await model.refresh()
        #expect(!model.refreshDue(at: Date().addingTimeInterval(3)))
        model.start()
        #expect(model.refreshDue(at: Date().addingTimeInterval(3)))
        model.stop()
    }
}
