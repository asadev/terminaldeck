import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 25 Dec 2026: coming to the app looked at every AI instruction file again (20 s at 100 to 250 %), with nothing changed.
@Suite("AI instruction files: coming to the front", .serialized)
struct BootFilesFront1225Tests {
    typealias F = CloudBootFilesFixture

    /// One Mac with file events and a clock of the test's own. `front`: what the app does when he comes to it.
    struct Mac {
        let boot: BackendCloudBootFiles, places: [BackendCloudBootFilesPlace], clock: CloudFolderClock
        init(_ f: F, _ places: [BackendCloudBootFilesPlace]) async throws {
            let clock = CloudFolderClock()
            boot = try BackendCloudBootFiles(deviceId: f.deviceA, stateRoot: f.url("a/cloud/boot-files"), now: { clock.ms })
            self.places = places; self.clock = clock
            await boot.setDeleteRuleAnnounced { _ in false }
            await boot.setLookSettling(0)
            await boot.watchPlaces()
            try await boot.setPlaces(places)
        }
        func front() async throws { if await boot.lookIsDue() { try await boot.setPlaces(places) } }
        /// Waits until the events of what the test just wrote were taken in (at most 10 s).
        func eventsArrive(_ place: BackendCloudBootFilesPlace) async throws {
            for _ in 0..<100 where await boot.watch?.state(place.sourceId) == nil { try await Task.sleep(nanoseconds: 100_000_000); await boot.watch?.flush() }
        }
        /// Comes to the front until the fixture's own files are old news to the file events.
        func calm() async throws {
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 500_000_000)
                let before = await boot.placesLooked
                try await boot.setPlaces(places)
                if await boot.placesLooked == before { return }
            }
            Issue.record("the events never became quiet")
        }
    }

    @Test func tenTimesToTheFrontInAMinuteIsOneLookAndLookingReadsOnlyDates() async throws {
        let f = try F(); defer { f.close() }
        for n in 0..<12_000 { try f.write("app/.claude/skills/s\(n / 100)/n\(n).md", "note \(n)\n") }
        try f.write("app/CLAUDE.md", "rules\n")
        let project = f.project("p", "app"), a = try await Mac(f, [project])
        try await a.calm()
        let looked = await a.boot.placesLooked, settled = await a.boot.settledFiles, cursor = try await F.local(a.boot).cursor
        for _ in 0..<10 { try await a.front(); a.clock.advance(6_000) }
        #expect(await a.boot.placesLooked <= looked + 1)
        // The hourly net visits the folder: no file is read or settled, nothing goes up.
        a.clock.advance(BackendCloudBootFiles.netGap)
        let before = await a.boot.placesLooked
        try await a.front()
        #expect(await a.boot.placesLooked == before + 1)
        #expect(await a.boot.settledFiles == settled)
        #expect(try await F.local(a.boot, after: cursor).operations.isEmpty)
        await a.boot.stop()
    }

    @Test func aChangeMadeInTheBackgroundIsFoundAtOnceAndOnlyItsFolderIsRead() async throws {
        let f = try F(); defer { f.close() }
        try f.write("one/CLAUDE.md", "one\n"); try f.write("two/CLAUDE.md", "two\n")
        let one = f.project("p1", "one"), two = f.project("p2", "two"), a = try await Mac(f, [one, two])
        try await a.calm()
        try await a.front()
        let looked = await a.boot.placesLooked, cursor = try await F.local(a.boot).cursor
        try f.write("two/CLAUDE.md", "two, edited in the background\n")
        try await a.eventsArrive(two)
        a.clock.advance(5_000)
        try await a.front()
        #expect(await a.boot.placesLooked == looked + 1)
        #expect(try await F.local(a.boot, after: cursor).operations.map { try F.body($0) } == ["two, edited in the background\n"])
        // A file that does not travel asks for nothing.
        try f.write("one/src/main.swift", "code\n")
        try await Task.sleep(nanoseconds: 1_000_000_000)
        try await a.front()
        #expect(await a.boot.placesLooked <= looked + 2)
        #expect(await a.boot.watch?.state(one.sourceId) == nil)
        await a.boot.stop()
    }

    /// Idle load (31 Dec): "what do you hold" walks a place again only when something in it changed.
    @Test func whatIsHeldIsCountedAgainOnlyAfterAChange() async throws {
        let f = try F(); defer { f.close() }
        try f.write("one/CLAUDE.md", "one\n"); try f.write("one/.claude/skills/s/SKILL.md", "skill\n"); try f.write("two/CLAUDE.md", "two\n")
        let one = f.project("p1", "one"), two = f.project("p2", "two"), a = try await Mac(f, [one, two])
        try await a.calm()
        let first = try await a.boot.coverage(), walks = await a.boot.coverageWalks
        #expect(first.map(\.items) == [2, 1])
        for _ in 0..<5 { #expect(try await a.boot.coverage() == first) }
        #expect(await a.boot.coverageWalks == walks)
        // A new, a changed and a removed file are counted at the next question.
        try f.write("two/AGENTS.md", "more\n"); try f.write("two/CLAUDE.md", "two, longer\n")
        try await a.eventsArrive(two)
        #expect(try await a.boot.coverage().map(\.items) == [2, 2])
        #expect(await a.boot.coverageWalks == walks + 1)
        try FileManager.default.removeItem(at: f.url("one/.claude/skills/s/SKILL.md"))
        try await a.eventsArrive(one)
        #expect(try await a.boot.coverage().map(\.items) == [1, 2])
        // A lost event and the hourly net count again; a folder that went away is not answered from what was kept.
        let watch = try #require(await a.boot.watch), before = await a.boot.coverageWalks
        watch.note(one.sourceId, base: "/anything", paths: [], lost: true)
        _ = try await a.boot.coverage()
        #expect(await a.boot.coverageWalks == before + 1)
        a.clock.advance(BackendCloudBootFiles.netGap)
        _ = try await a.boot.coverage()
        #expect(await a.boot.coverageWalks == before + 3)
        try FileManager.default.removeItem(at: f.url("two"))
        #expect(try await a.boot.coverage().map(\.complete) == [true, false])
        await a.boot.stop()
    }

    /// What an AI writes while it works waits for the ten minutes; an instruction, a lost event and a moved folder do not.
    @Test func whichEventsAskForALookAtOnce() {
        typealias W = BackendCloudBootFilesWatch
        #expect(W.counts("/h/.claude/CLAUDE.md", base: "/h/.claude", kind: .claude) == .now)
        #expect(W.counts("/h/.claude/skills/s/SKILL.md", base: "/h/.claude", kind: .claude) == .now)
        #expect(W.counts("/h/.claude/skills", base: "/h/.claude", kind: .claude) == .now)
        #expect(W.counts("/h/.claude/file-history/x/1", base: "/h/.claude", kind: .claude) == .atWork)
        #expect(W.counts("/h/.claude/projects/x/chat.jsonl", base: "/h/.claude", kind: .claude) == nil)
        #expect(W.counts("/p/.claude", base: "/p", kind: .project) == .now)
        #expect(W.counts("/p/claude.md", base: "/p", kind: .project) == .now)
        #expect(W.counts("/p/code/a/CLAUDE.md", base: "/p", kind: .project) == nil)
        #expect(W.counts("/p", base: "/p", kind: .project) == .now)
        #expect(W.counts("/other/CLAUDE.md", base: "/p", kind: .project) == nil)
    }

    @Test func anAIsOwnWorkIsLookedAtAfterTenMinutesAndALostEventAtOnce() async throws {
        let f = try F(); defer { f.close() }
        try f.write("home/CLAUDE.md", "rules\n")
        let home = f.home(.claude, "home"), a = try await Mac(f, [home])
        try await a.calm()
        try await a.front()
        let looked = await a.boot.placesLooked
        let watch = try #require(await a.boot.watch)
        watch.putBack(home.sourceId, .atWork)
        try await a.front()
        #expect(await a.boot.placesLooked == looked)
        a.clock.advance(BackendCloudBootFiles.calmGap)
        try await a.front()
        #expect(await a.boot.placesLooked == looked + 1)
        watch.note(home.sourceId, base: "/anything", paths: [], lost: true)
        try await a.front()
        #expect(await a.boot.placesLooked == looked + 2)
        await a.boot.stop()
    }

    /// 26 Dec (s39): files that are gone here and marked "Not on this Mac" were settled one by one at every look (4,738 in one
    /// AI account), and kept their place from ever resting. Red before that change: 3 more files settled, and the place due.
    @Test func filesHeDoesNotWantHereAreNotLookedForAndTheirPlaceRests() async throws {
        let f = try F(); defer { f.close() }
        try f.write("home/CLAUDE.md", "rules\n"); try f.write("home/skills/s/SKILL.md", "skill\n")
        for n in 0..<3 { try f.write("home/plugins/synced/old/v\(n).md", "old version \(n)\n") }
        let home = f.home(.claude, "home"), a = try await Mac(f, [home])
        await a.boot.setDeleteWitness(CloudDeleteWitnessSlot())
        try await a.calm()
        try FileManager.default.removeItem(at: f.url("home/plugins/synced/old"))
        try await a.boot.refresh(); a.clock.advance(3_000); try await a.boot.refresh()
        #expect(try await a.boot.notHere().map(\.mark) == [.notOnThisMac, .notOnThisMac, .notOnThisMac])
        // One whole look at a folder with three marked, gone files and two in step.
        let settled = await a.boot.settledFiles
        try await a.boot.refresh()
        #expect(await a.boot.settledFiles == settled, "nothing is settled")
        try await a.calm()
        let looked = await a.boot.placesLooked
        a.clock.advance(BackendCloudBootFiles.calmGap)
        #expect(await a.boot.placeDue(home, at: a.clock.ms) == false, "ten minutes later, with no event, it still rests")
        try await a.front()
        #expect(await a.boot.placesLooked == looked)
        // Once an hour it is looked at whole, and still settles nothing.
        a.clock.advance(BackendCloudBootFiles.netGap)
        try await a.front()
        #expect(await a.boot.placesLooked == looked + 1)
        #expect(await a.boot.settledFiles == settled)
        #expect(try await a.boot.notHere().count == 3)
        // A file event asks for a look at once.
        try f.write("home/CLAUDE.md", "other rules\n")
        try await a.eventsArrive(home)
        #expect(await a.boot.placeDue(home, at: a.clock.ms))
        await a.boot.stop()
    }

    /// 30 Dec: macOS did not report the removal of an instruction file. The hourly look finds it, also with nobody at the Mac.
    @Test func aRemovalNoEventToldIsFoundWithinTheHour() async throws {
        let f = try F(); defer { f.close() }
        try f.write("app/CLAUDE.md", "rules\n"); try f.write("app/AGENTS.md", "other rules\n")
        let project = f.project("p", "app"), a = try await Mac(f, [project])
        await a.boot.setDeleteWitness(CloudDeleteWitnessSlot())
        try await a.calm()
        try FileManager.default.removeItem(at: f.url("app/CLAUDE.md"))
        try await a.eventsArrive(project)
        await a.boot.watch?.flush()
        _ = await a.boot.watch?.take(project.sourceId)                       // the event that did not come
        a.clock.advance(BackendCloudBootFiles.calmGap)
        #expect(await a.boot.netIsDue() == false)
        #expect(await a.boot.placeDue(project, at: a.clock.ms) == false)
        a.clock.advance(3_600_000 - BackendCloudBootFiles.calmGap)
        #expect(await a.boot.netIsDue())
        // 31 Dec (row 53): the look names itself in the log, and only the hourly one does.
        let lines = ArriveRelLines()
        CloudSyncDiagnostics.shared.setSink { lines.add($0) }
        try await a.boot.setPlaces([project])
        try await a.boot.setPlaces([project])
        CloudSyncDiagnostics.shared.setSink(nil)
        #expect(lines.all.filter { $0.contains("AI instruction files: the hourly look visited 1 of 1 folders") }.count == 1)
        #expect(await a.boot.netIsDue() == false)
        a.clock.advance(BackendCloudBootFiles.calmGap)                       // ten minutes later: the second look marks it
        #expect(await a.boot.lookIsDue())
        try await a.boot.setPlaces([project])
        #expect(try await a.boot.notHere().map(\.mark) == [.notOnThisMac])
        await a.boot.stop()
    }

    /// 30 Dec: a file that is never in step while nothing changes ("Only on this Mac", or one that cannot be read) kept its
    /// place due every ten minutes for ever. Red before that change: the place is due again after the second look too.
    @Test(arguments: [false, true]) func aPlaceWithAFileThatStaysOutOfStepRests(unreadable: Bool) async throws {
        let f = try F(); defer { f.close() }
        try f.write("app/CLAUDE.md", "rules\n"); try f.write("app/AGENTS.md", "other rules\n")
        let project = f.project("p", "app"), a = try await Mac(f, [project])
        try await a.calm()
        let file = f.url("app/AGENTS.md").path
        if unreadable { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file) }
        else { try await a.boot.keepOnlyHereForFixture(project.sourceId + "\nAGENTS.md") }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file) }
        try await a.boot.refresh()
        try await a.calm()
        a.clock.advance(BackendCloudBootFiles.calmGap)
        try await a.boot.setPlaces([project])                                // at most this one round more
        let looked = await a.boot.placesLooked
        for _ in 0..<4 {
            a.clock.advance(BackendCloudBootFiles.calmGap)
            #expect(await a.boot.placeDue(project, at: a.clock.ms) == false)
            try await a.boot.setPlaces([project])
        }
        #expect(await a.boot.placesLooked == looked)
        a.clock.advance(BackendCloudBootFiles.netGap)                        // the hourly look still comes
        try await a.boot.setPlaces([project])
        #expect(await a.boot.placesLooked == looked + 1)
        await a.boot.stop()
    }

    /// Without file events (as every other user of this owner) each look visits every place, as before.
    @Test func withoutEventsEveryLookVisitsEveryPlace() async throws {
        let f = try F(); defer { f.close() }
        try f.write("a/app/CLAUDE.md", "rules\n")
        let place = f.project("p", "a/app"), a = try await f.mac("a", device: f.deviceA, places: [place])
        let looked = await a.placesLooked
        for _ in 0..<3 { try await a.setPlaces([place]) }
        #expect(await a.placesLooked == looked + 3)
        #expect(await a.lookIsDue())
    }
}

extension BackendCloudBootFiles {
    func keepOnlyHereForFixture(_ key: String) throws { try deleteState().putMark(.init(place: key, mark: .onlyOnThisMac, at: now())) }
}
