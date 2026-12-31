import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// AI app trash and download caches stay local. User skills, synced skills and plugins, marketplaces, agents and rules
/// can sync. These tests use fixture folders.
@Suite("Cloud AI files: an AI app's own bin and download cache never travel; his skills and plugins do")
struct CloudBootFilesAppsOwnTests {
    typealias F = CloudBootFilesFixture
    typealias Rules = CloudBootFilesRules

    @Test func theAppsOwnBinAndCacheAreLeftOutAndEverythingOfHisStillTravels() {
        let leftOut: [(CloudBootFilesPlaceKind, String)] = [
            (.claude, "skills/.trash/1801234567890-2135-23e4b628-4QZjR7/SKILL.md"), (.claude, "plugins/.trash/p/1.0/skills/x/SKILL.md"),
            (.claude, "skills/x/.Trash/old.md"), (.claude, "plugins/plugin-directory-cache-v2.json"),
            (.codex, "plugins/cache/openai-bundled/browser/25.1024.73168/docs/tab-shortcuts-ui.md"), (.codex, "skills/.trash/y/SKILL.md"),
            (.project, ".claude/skills/.trash/x/SKILL.md"), (.project, ".codex/plugins/cache/b/1/docs/a.md"),
            (.project, ".claude/plugins/plugin-directory-cache-v2.json"), (.gemini, "extensions/.trash/e/GEMINI.md"),
            // 31 Dec (row 35): Claude's running marks.
            (.claude, "plugins/synced/a_b/p~g2/.in_use/43135"), (.claude, "plugins/cache/m/p/1/.in_use/9"), (.project, ".claude/plugins/synced/a/p/.in_use/9"),
            (.claude, "plugins/marketplaces/official.staging/plugins/p/skills/z/SKILL.md"), (.claude, "skills/synced/a_b/.last-complete-round"),
            (.claude, "plugins/synced/a_b/.last-complete-round"), (.claude, "plugins/.last_inuse_sweep"), (.claude, "plugins/install-counts-cache.json")
        ]
        for (kind, path) in leftOut {
            #expect(Rules.refusal(kind: kind, relative: path) == .rebuildable, "\(kind) \(path)")
            #expect(Rules.appsOwn(kind: kind, relative: path), "\(kind) \(path)")
        }
        let travels: [(CloudBootFilesPlaceKind, String)] = [
            (.claude, "skills/synced/x/SKILL.md"), (.claude, "plugins/synced/p/skills/y/SKILL.md"),
            (.claude, "plugins/marketplaces/m/plugins/p/skills/z/SKILL.md"), (.claude, "plugins/known_marketplaces.json"),
            (.claude, "skills/cache-tips/SKILL.md"), (.claude, "skills/x/cache/notes.md"), (.claude, "plugins/cache/m/p/1/skills/s/SKILL.md"),
            (.codex, "skills/x/SKILL.md"), (.codex, "plugins/synced/p/SKILL.md"), (.codex, "skills/.system/s/SKILL.md"),
            (.project, ".claude/skills/review/SKILL.md"), (.project, ".codex/plugins/p/SKILL.md"), (.project, "CLAUDE.md"),
            (.agents, "skills/x/SKILL.md"),
            (.claude, "plugins/marketplaces/official/plugins/p.staging/SKILL.md"), (.claude, "plugins/synced/a_b/.marketplaces.json"),
            (.claude, "plugins/synced/a_b/manifest.json"), (.claude, "plugins/installed_plugins.json"), (.claude, "skills/in_use/SKILL.md")
        ]
        for (kind, path) in travels {
            #expect(Rules.refusal(kind: kind, relative: path) == nil, "\(kind) \(path)")
            #expect(!Rules.appsOwn(kind: kind, relative: path), "\(kind) \(path)")
        }
        // Folders: the walk does not go into them.
        #expect(Rules.appsOwnFolder(kind: .claude, relative: "skills/.trash"))
        #expect(Rules.appsOwnFolder(kind: .codex, relative: "plugins/cache"))
        #expect(Rules.appsOwnFolder(kind: .project, relative: ".codex/plugins/cache"))
        #expect(!Rules.appsOwnFolder(kind: .claude, relative: "plugins/cache"))
        #expect(!Rules.appsOwnFolder(kind: .claude, relative: "skills/synced"))
        #expect(!Rules.appsOwnFolder(kind: .codex, relative: "plugins"))
        #expect(Rules.appsOwnFolder(kind: .claude, relative: "plugins/synced/a_b/p/.in_use"))
        #expect(Rules.appsOwnFolder(kind: .claude, relative: "plugins/marketplaces/official.staging"))
        #expect(!Rules.appsOwnFolder(kind: .claude, relative: "plugins/marketplaces/official"))
    }

    @Test func queuedRecordIdsAreReadTheSameWay() {
        let claude = F.prefix(home: .claude, identity: "rowanexampleid-example-com"), codex = F.prefix(home: .codex)
        #expect(Rules.appsOwnRecord(claude + "skills/.trash/1801234567890-2135-x/SKILL.md"))
        #expect(Rules.appsOwnRecord(claude + "plugins/plugin-directory-cache-v2.json"))
        #expect(Rules.appsOwnRecord(codex + "plugins/cache/openai-bundled/browser/1/docs/a.md"))
        #expect(Rules.appsOwnRecord(F.prefix(project: "p-diy") + ".claude/skills/.trash/x/SKILL.md"))
        #expect(!Rules.appsOwnRecord(claude + "skills/synced/x/SKILL.md"))
        #expect(!Rules.appsOwnRecord(claude + "plugins/marketplaces/m/SKILL.md"))
        #expect(!Rules.appsOwnRecord(F.prefix(project: "p-diy") + ".claude/skills/md-wrap-safety/SKILL.md"))
        #expect(!Rules.appsOwnRecord(F.prefix(project: "p-diy") + "CLAUDE.md"))
        // Not a record of this row, or a malformed one: never named.
        #expect(!Rules.appsOwnRecord("file/home/project/x/skills/.trash/a.md"))
        #expect(!Rules.appsOwnRecord("note/abc"))
        #expect(!Rules.appsOwnRecord(""))
    }

    /// A previously recorded trash or cache copy stays out of the send queue on the next start.
    @Test func aBinCopyAnOlderBuildRecordedIsNeverHandedToTheQueue() async throws {
        let f = try F(); defer { f.close() }
        try f.write("a/home/.claude/skills/review/SKILL.md", "his skill\n")
        let a = try await f.mac("a", device: f.deviceA, places: [f.home(.claude, "a/home/.claude")])
        let his = try #require(try await F.local(a).operations.first), claude = F.prefix(home: .claude)
        func copy(_ relative: String, _ kind: CloudOperationKind) -> CloudOperation {
            let id = UUID().uuidString.lowercased()
            return .init(v: his.v, opId: id, originDevice: his.originDevice, domain: his.domain, entityId: id, revision: id, parents: [], kind: kind,
                         projectId: his.projectId, rootId: his.rootId, source: .init(sourceId: his.source.sourceId, recordId: claude + relative, offset: his.source.offset),
                         createdAt: his.createdAt, payload: his.payload, payloadHash: his.payloadHash)
        }
        let bin = copy("skills/.trash/1801234567890-2135-a/SKILL.md", .put), cache = copy("plugins/plugin-directory-cache-v2.json", .put)
        let binGone = copy("skills/.trash/1801234567890-2135-b/SKILL.md", .archive)
        // His own goes, the app's copies do not, and no removal of one is sent either.
        #expect(try await a.travelOperations([bin, his, cache, binGone]) == [his])
        #expect(try await a.travelOperations([bin, cache]).isEmpty)
    }

    /// 31 Dec: marks an earlier build recorded are not taken for files he removed once they are no longer looked at.
    @Test func aRunningMarkThatWasKnownIsNeverTakenForARemovedFile() async throws {
        let f = try F(); defer { f.close() }
        let mark = "plugins/synced/a_b/p/.in_use/43135"
        try f.write("a/home/.claude/skills/review/SKILL.md", "his skill\n")
        let home = f.home(.claude, "a/home/.claude")
        let a = try await f.mac("a", device: f.deviceA, places: [home])
        // An earlier build agreed on it; the program has removed it since.
        try await a.setBase(home.sourceId, mark, String(repeating: "a", count: 64))
        let first = try await F.local(a)
        try await a.lookAgainAtMissing()
        let later = try await F.local(a, after: first.cursor)
        #expect(!F.keys(first.operations + later.operations).contains(F.prefix(home: .claude) + mark))
        #expect(try await a.marksForTests().isEmpty)
    }

    @Test func aMacSendsItsSkillsButNotTheAppsBinOrCache() async throws {
        let f = try F(); defer { f.close() }
        let claudeTravels = ["CLAUDE.md", "skills/review/SKILL.md", "skills/synced/x/SKILL.md", "plugins/synced/p/skills/y/SKILL.md",
                             "plugins/marketplaces/m/plugins/p/skills/z/SKILL.md", "plugins/known_marketplaces.json"]
        let claudeLeftOut = ["skills/.trash/1801234567890-2135-a/SKILL.md", "skills/.trash/1801234567890-2135-b/scripts/run.md",
                             "plugins/.trash/p/1.0/skills/x/SKILL.md", "plugins/plugin-directory-cache-v2.json"]
        let codexTravels = ["AGENTS.md", "skills/x/SKILL.md"]
        let codexLeftOut = ["plugins/cache/openai-bundled/browser/26.1120.50957/docs/a.md"]
        for path in claudeTravels + claudeLeftOut { try f.write("a/home/.claude/" + path, "text of " + path + "\n") }
        for path in codexTravels + codexLeftOut { try f.write("a/home/.codex/" + path, "text of " + path + "\n") }
        let before = f.listing("a/home")
        let a = try await f.mac("a", device: f.deviceA, places: [f.home(.claude, "a/home/.claude"), f.home(.codex, "a/home/.codex")])
        let snapshot = try await F.snapshot(a)
        let claude = F.prefix(home: .claude), codex = F.prefix(home: .codex)
        #expect(F.keys(snapshot.operations) == Set(claudeTravels.map { claude + $0 } + codexTravels.map { codex + $0 }))
        // Nothing of the app's own was touched on disk: left exactly as it was.
        #expect(f.listing("a/home") == before)
        // The walk does not go into the bin or the cache and counts them as left out on purpose.
        let walk = BackendCloudBootFilesDisk.walk(root: f.url("a/home/.claude"), kind: .claude)
        #expect(walk.files.map(\.relative).allSatisfy { !Rules.appsOwn(kind: .claude, relative: $0) })
        #expect((walk.excluded["rebuildable"] ?? 0) >= 3, "skills/.trash, plugins/.trash and the cache file: \(walk.excluded)")
        #expect(walk.reliable)
    }
}

private extension BackendCloudBootFiles {
    func marksForTests() throws -> [CloudDeleteMark] { try deleteState().marks() }
}
