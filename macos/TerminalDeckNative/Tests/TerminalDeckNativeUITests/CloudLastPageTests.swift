import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// 24 Dec, the Cloud page and Settings › Cloud: the page opens at once with what it last showed, one row for each real
/// file in plain words, and a number that counts what its words say. Made-up records and a scratch folder only: no app,
/// account service, Keychain or real folder is opened.
@Suite("Cloud page: last known state, plain words, honest numbers")
@MainActor
struct CloudLastPageTests {
    typealias F = BackendCloudContentsFixture
    typealias Change = BackendCloudBootFilesChange
    let now = Int64(Date().timeIntervalSince1970 * 1000)

    private func account() -> NativeCloudAccount {
        let account = NativeCloudAccount()
        account.fixtureSnapshot(F.snapshot(now: now))
        return account
    }
    private func model(_ read: @escaping @MainActor () async -> CloudSyncContents?) -> NativeCloudContentsModel {
        NativeCloudContentsModel(account: account(), read: read, deletions: NativeCloudDeleteOps())
    }
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-cloud-last-page-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    @Test func thePageOpensWithItsLastStateWhileTheReadIsStillRunning() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("page.plist")
        let at = now
        // One earlier run of the app: the page was read, and its state kept for this Mac user only.
        let before = model { F.contents(now: at) }
        before.attachLastPage(.at(file))
        await before.refresh()
        await before.lastPageSaving?.value
        let known = try #require(before.model)
        #expect(!known.items.isEmpty)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)

        // The next start: the read hangs behind the sync. The rows are there without it, and nothing can be deleted yet.
        let gate = AsyncStream<Void>.makeStream()
        let after = model { for await _ in gate.stream { break }; return F.contents(now: at) }
        after.attachLastPage(.at(file))
        await after.showLast()
        let refresh = Task { await after.refresh() }
        await Task.yield()
        let shown = try #require(after.model)
        #expect(after.showingLast)
        #expect(shown.items.map(\.name) == known.items.map(\.name))
        #expect(shown.items.map(\.folder) == known.items.map(\.folder))
        #expect(shown.items.allSatisfy { !$0.canRemove && $0.deleteItems.isEmpty && !$0.canPutBack })
        // The real read takes its place.
        gate.continuation.yield(); gate.continuation.finish()
        await refresh.value
        #expect(!after.showingLast)
        #expect(after.model?.items == known.items)
    }

    @Test func aFailedReadAndAnotherIdentityNeverChangeWhatIsKept() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("page.plist")
        let at = now
        let before = model { F.contents(now: at) }
        before.attachLastPage(.at(file))
        await before.refresh()
        await before.lastPageSaving?.value
        let kept = try Data(contentsOf: file)

        // Nothing could be read: the last known rows stay, and the empty answer is not kept over them.
        let failed = model { nil }
        failed.attachLastPage(.at(file))
        await failed.showLast()
        await failed.refresh()
        #expect(failed.showingLast && failed.model?.items.isEmpty == false)
        failed.stop()
        await failed.lastPageSaving?.value
        #expect(failed.model == nil, "leaving releases the list; its saved copy is kept")
        #expect(try Data(contentsOf: file) == kept)
        // The identity goes: nothing of it stays on the page. Another one has its own file, so it starts with none.
        failed.attachLastPage(nil)
        #expect(failed.model == nil && !failed.showingLast)
        failed.attachLastPage(.at(folder.appendingPathComponent("other.plist")))
        await failed.showLast()
        #expect(failed.model == nil)

        // A probe (the tools' and the phones' own reads) has no such file.
        try FileManager.default.removeItem(at: file)
        let probe = model { F.contents(now: at) }
        await probe.refresh()
        #expect(probe.lastPageSaving == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    private func change(_ place: CloudBootFilesPlaceKind, _ path: String, how: String = "updated", at: Int64, project: String? = nil) -> Change {
        Change(place: place, identity: project, relative: path, hash: "h\(at)", originDevice: "d1", how: how, at: at, previousHash: "p\(at)")
    }

    @Test func eachRealFileIsOneRowInPlainWords() throws {
        let changes = [
            change(.claude, "plugins/store/made-up_builtin-1a2b.json", how: "newer", at: 90),
            change(.claude, "skills/synced/.last-complete-round", how: "newer", at: 80),
            change(.claude, ".in_use/4711", how: "created", at: 70),
            change(.gemini, "settings.json", how: "newer", at: 60),
            change(.gemini, "settings.json", how: "newer", at: 50),
            change(.project, "CLAUDE.md", at: 40, project: "p1"),
            change(.claude, "skills/release/SKILL.md", at: 30),
        ]
        let listed = NativeCloudBoot.listed(changes)
        #expect(listed.files.map(\.at) == [60, 40, 30], "one row for a file, its newest change; the programs' own files are no rows")
        #expect(listed.ownFiles)
        let names = listed.files.map { NativeCloudBoot.plainFile($0, projects: ["p1": "Island"]) }
        #expect(names == ["Gemini settings", "Instructions for Claude in Island", "release · Skill"])
        let kept = try #require(NativeCloudBoot.keptLine(listed.files[0], from: "Asad’s MacBook Pro", projects: [:]))
        #expect(kept.sentence().hasPrefix("Asad's MacBook Pro's newer Gemini settings is in use"))
        let line = NativeCloudBoot.changeLine(listed.files[1], root: URL(fileURLWithPath: "/fixture/site"), from: "MacBook Air", name: names[1])
        #expect(line.hasPrefix("Changed Instructions for Claude in Island · from “MacBook Air” · "))
        // A project's own hidden folders are his work, never the programs' own files.
        #expect(!NativeCloudBoot.isOwnFile(change(.project, ".claude/agents/helper.md", at: 1, project: "p1")))
    }

    @Test func whatIsNotSavedIsSaidOnceWithoutCodeWords() {
        var page = BackendCloudSecretsPage()
        page.gaps = [NativeCloudBrowserSiteData.indexedDBProblem, NativeCloudBrowserSiteData.otherStorageProblem, NativeCloudBrowserSiteData.readProblem,
                     NativeCloudBrowserData.cookieProblem, BackendCloudSigningStore.waitingForOK,
                     "Signing certificates are waiting because these keychains are locked: made-up-a, made-up-b.",
                     "An API key is too large to save in Cloud. It stays on this Mac."]
        let lines = NativeCloudCalm.passwordLines(page)
        #expect(lines == [NativeCloudCalm.browserNotCarried, NativeCloudCalm.browserThisTime + " " + NativeCloudCalm.triedAgain,
                          NativeCloudCalm.certificates, "An API key is too large to save in Cloud. It stays on this Mac."])
        let info = NativeCloudSecretsSection.savedPasswordsInfo(page) ?? ""
        for code in ["IndexedDB", "keychain", "made-up", "engine"] {
            #expect(!lines.joined().contains(code) && !info.contains(code), "\(code)")
        }
    }

    @Test func thePlaceIsNamedForEverythingItCounts() throws {
        func record(_ domain: CloudSecretsDomain, _ source: String, _ id: String) -> CloudSyncContents.Item {
            .init(key: .init(domain: domain.rawValue, sourceId: source, recordId: id, projectId: nil), changes: [.init(deviceId: F.mac, at: now)], standing: .inCloud)
        }
        let items = [record(.project, "key-files", "k1"), record(.project, "key-files", "k2"), record(.project, BackendProjectSecretFilesRules.sourceId, "s1"),
                     record(.app, "provider-logins", "a1"), record(.browserPassword, "browser-passwords", "b1")]
        let built = try #require(BackendCloudContentsBuilder.build(contents: CloudSyncContents(thisDevice: F.mac, items: items),
                                                                   snapshot: F.snapshot(now: now), now: now)).model
        #expect(BackendCloudManagerTree.count(built, kind: .passwords) == 5)
        let folders = BackendCloudManagerTree.listing(built, kind: .passwords, path: []).folders.map(\.name)
        #expect(Set(folders) == ["Key files", "Project secret files", "AI sign-ins", "Browser passwords"])
        let page = NativeCloudContentsModel(account: account(), read: { .empty }, deletions: NativeCloudDeleteOps())
        page.chooseShelf(kind: .passwords)
        #expect(page.crumbs.first?.title == "Passwords and keys", "never \"Saved passwords\" over key files")
        #expect(BackendCloudContents.Kind.passwords.title == "Saved passwords", "the tools keep the name they answer to")
    }
}
