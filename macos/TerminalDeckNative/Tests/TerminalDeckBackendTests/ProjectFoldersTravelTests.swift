import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Folders that travel with a project (19 Nov): two Macs, each with the same project in a DIFFERENT folder, one owner
/// over many project folders each, records passed as the sync core passes them. Scratch folders only.
struct ProjectFoldersTravelTests {
    struct Two {
        let f: CloudFolderFixture
        let key = CloudProjectFoldersRules.key(projectId: "project-deck")
        func project(_ mac: String) -> URL { f.base.appendingPathComponent(mac + "/home/" + (mac == "a" ? "Deck Dev" : "Work/Deck"), isDirectory: true) }
        func owner(_ mac: String, device: String, roots: [String: URL]? = nil) async throws -> BackendCloudFolder {
            try FileManager.default.createDirectory(at: project(mac), withIntermediateDirectories: true)
            let clock = f.clock
            let made = try BackendCloudFolder(deviceId: device, folder: f.base.appendingPathComponent(mac + "/data/root"),
                                              stateRoot: f.base.appendingPathComponent(mac + "/data/project-folders"), kind: .projectFolders,
                                              roots: CloudFolderRoots(many: roots ?? [key: project(mac)]),
                                              everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
            await made.setDeleteRuleAnnounced { _ in false }
            try await made.markCloudRead()
            return made
        }
        func git(_ mac: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", project(mac).path, "-c", "user.name=t", "-c", "user.email=t@example.invalid"] + arguments
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            try #require(process.terminationStatus == 0, "git \(arguments)")
        }
        func write(_ mac: String, _ path: String, _ data: Data) throws {
            let url = project(mac).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(f.clock.ms) / 1000)], ofItemAtPath: url.path)
        }
        func data(_ mac: String, _ path: String) -> Data? { try? Data(contentsOf: project(mac).appendingPathComponent(path)) }
    }

    @Test func everyFolderOfAProjectArrivesInThatProjectsFolderOnTheOtherMac() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let picture = Data([0x89, 0x50, 0x4e, 0x47, 0, 0, 0, 1, 2, 3])
        let large = Data((0..<200_000).map { UInt8($0 % 251) })   // several parts
        try t.write("a", "team/cloud/card.md", Data("seat card\n".utf8))
        try t.write("a", "notes/shot.png", picture)
        try t.write("a", "logs/run/big.bin", large)
        try t.write("a", "notes/.env", Data("KEY=secret-value\n".utf8))
        // Left out: built, checked out, scratch.
        try t.write("a", "code/app/main.swift", Data("code\n".utf8))
        try t.write("a", "notes/web/node_modules/p/index.js", Data("pkg\n".utf8))
        try t.write("a", "tools/repo/.git/HEAD", Data("ref\n".utf8))
        try t.write("a", "tools/repo/readme.md", Data("checkout\n".utf8))
        try t.write("a", "notes/.DS_Store", Data([0, 1]))
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        let sent = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(!sent.isEmpty)
        try await b.look()
        #expect(t.data("b", "team/cloud/card.md") == Data("seat card\n".utf8))
        #expect(t.data("b", "notes/shot.png") == picture)
        #expect(t.data("b", "logs/run/big.bin") == large)
        #expect(t.data("b", "notes/.env") == Data("KEY=secret-value\n".utf8))
        for path in ["code/app/main.swift", "notes/web/node_modules/p/index.js", "tools/repo/readme.md", "notes/.DS_Store"] {
            #expect(t.data("b", path) == nil, "\(path)")
        }
        // No path of either Mac travels: only the project key and the path inside the project.
        for op in sent { #expect(!op.source.recordId.contains("Deck Dev") && !op.source.recordId.contains("/Work/")) }
    }

    @Test func anEditComesBackAndAFileOfAProjectNotOnThisMacWaits() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try t.write("a", "notes/plan.md", Data("one\n".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        // Mac b does not have the project yet.
        let b = try await t.owner("b", device: f.deviceB, roots: [:])
        try await f.settle(a)
        var toB: String?, toA: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &toB)
        try await b.look()
        #expect(t.data("b", "notes/plan.md") == nil)
        // The project appears on b: its file is placed at the next look.
        await b.setRoots([t.key: t.project("b")])
        try await b.look()
        #expect(t.data("b", "notes/plan.md") == Data("one\n".utf8))
        // An edit on b travels back to a; a's older file is replaced (and kept as a version).
        f.clock.advance(60_000)
        try t.write("b", "notes/plan.md", Data("two\n".utf8))
        try await f.settle(b)
        try await f.send(b, device: f.deviceB, to: a, cursor: &toA)
        try await a.look()
        #expect(t.data("a", "notes/plan.md") == Data("two\n".utf8))
    }

    @Test func aFirstUploadGoesInStepsAndNeverWaitsForADayCap() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        #expect(CloudFileKind.projectFolders.dailySendBytes == nil && !CloudFileKind.projectFolders.obeysRoomFloor)
        #expect(CloudFileKind.projectFolders.maximumFileBytes == .max)
        for index in 0..<5 { try t.write("a", "notes/n\(index).md", Data("note \(index)\n".utf8)) }
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let journal = try await CloudFolderFixture.journal(a)
        #expect(Set(journal.compactMap { op -> String? in
            let id = op.source.recordId
            return id.hasPrefix("file/projects/") ? String(id.dropFirst("file/projects/".count)) : nil
        }) == Set((0..<5).map { t.key + "/notes/n\($0).md" }))
    }

    @Test func inAProjectThatIsACodeCheckoutTrackedFilesStayAndUntrackedOnesTravel() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        try FileManager.default.createDirectory(at: t.project("a"), withIntermediateDirectories: true)
        try t.write("a", "src/app.ts", Data("code\n".utf8))
        try t.write("a", "docs/guide.md", Data("in git\n".utf8))
        try t.git("a", ["init", "-q"])
        try t.git("a", ["add", "src/app.ts", "docs/guide.md"])
        try t.git("a", ["commit", "-q", "-m", "x"])
        // Not in git: they travel.
        try t.write("a", "src/.env", Data("LOCAL=1\n".utf8))
        try t.write("a", "docs/evidence.png", Data([0x89, 0x50, 0, 1]))
        try t.write("a", "storage/upload.pdf", Data("%PDF\n".utf8))
        try t.write("a", "src/web/node_modules/p/index.js", Data("pkg\n".utf8))
        let a = try await t.owner("a", device: f.deviceA)
        try await f.settle(a)
        let journal = try await CloudFolderFixture.journal(a)
        let paths = Set(journal.compactMap { op -> String? in
            let id = op.source.recordId
            return id.hasPrefix("file/projects/" + t.key + "/") ? String(id.dropFirst(("file/projects/" + t.key + "/").count)) : nil
        })
        #expect(paths == ["src/.env", "docs/evidence.png", "storage/upload.pdf"])
    }
    @Test(arguments: ["tracked", "nested", "unreadable"])
    func replayRespectsTheReceivingCheckoutBeforeCapturingOrPlacingFiles(checkout: String) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let path = "src/util.swift", gone = "src/gone.swift", note = "notes/can-travel.md"
        let remote = Data("sender's untracked file".utf8), local = Data("receiver's code".utf8)
        for name in [path, gone, note] { try t.write("a", name, remote) }
        try t.git("a", ["init", "-q"])
        for name in [path, gone] { try t.write("b", name, local) }
        switch checkout {
        case "tracked":
            try t.git("b", ["init", "-q"])
            try t.git("b", ["add", path, gone])
        case "nested":
            try t.git("b", ["-C", "src", "init", "-q"])
        default:
            try t.write("b", ".git", Data("gitdir: missing".utf8))
        }
        try FileManager.default.removeItem(at: t.project("b").appendingPathComponent(gone))

        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        var cursor: String?
        let sent = try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        for name in [path, gone, note] {
            #expect(sent.contains { $0.source.recordId == "file/projects/" + t.key + "/" + name })
        }
        try await f.settle(b)

        #expect(t.data("b", path) == local)
        #expect(t.data("b", gone) == nil)
        #expect(t.data("b", note) == (checkout == "unreadable" ? nil : remote))
        #expect(try await CloudFolderFixture.journal(b).isEmpty)
    }

    private final class IndexChange: @unchecked Sendable {
        private let lock = NSLock()
        private var selected: String?
        var path: String? { lock.withLock { selected } }
        func choose(_ path: String) -> Bool {
            lock.withLock {
                guard selected == nil else { return false }
                selected = path
                return true
            }
        }
    }

    @Test(arguments: [false, true])
    func replayDefersFilesAddedToGitBetweenReadsOrDuringTheRead(_ samePath: Bool) async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let t = Two(f: f)
        let paths = ["src/a.swift", "src/b.swift"]
        let local = Data("receiver bytes that must stay local".utf8), remote = Data("sender bytes".utf8)
        for path in paths {
            try t.write("a", path, remote)
            try t.write("b", path, local)
        }
        try t.git("b", ["init", "-q"])
        let a = try await t.owner("a", device: f.deviceA), b = try await t.owner("b", device: f.deviceB)
        try await f.settle(a)
        let change = IndexChange()
        await b.setAfterReadForTests { fullPath in
            let current = String(fullPath.dropFirst(t.key.count + 1))
            guard let other = paths.first(where: { $0 != current }), paths.contains(current) else { return }
            let tracked = samePath ? current : other
            guard change.choose(tracked) else { return }
            do { try t.git("b", ["add", tracked]) } catch { Issue.record(error) }
        }
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        await b.setAfterReadForTests(nil)
        let tracked = try #require(change.path)
        #expect(CloudProjectFoldersRules.trackedFiles(projectRoot: t.project("b"))?.contains(tracked) == true)
        #expect(t.data("b", tracked) == local)
        let journal = try await CloudFolderFixture.journal(b)
        #expect(!journal.contains { $0.source.recordId == "file/projects/" + t.key + "/" + tracked })
    }

    @Test func everywhereRemovalPreservesAFileAddedToGitDuringCommitPreparation() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let two = Two(f: f)
        let name = "notes/keep.md", bytes = Data("same on both Macs".utf8)
        let a = try await two.owner("a", device: f.deviceA), b = try await two.owner("b", device: f.deviceB)
        try two.git("b", ["init", "-q"])
        try two.write("a", name, bytes)
        try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(two.data("b", name) == bytes)
        await a.setDeleteRuleGate { true }
        let path = two.key + "/" + name
        let actor = await a.personActor(), item = await a.deleteItem(path)
        _ = try await a.deleteItems([item], scope: .everywhere, by: actor)
        let staged = IndexChange()
        await b.setMacName { _ in
            if staged.choose(name) {
                do { try two.git("b", ["add", name]) } catch { Issue.record(error) }
            }
            return "Other Mac"
        }
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(staged.path == name)
        #expect(two.data("b", name) == bytes)
        #expect(CloudProjectFoldersRules.trackedFiles(projectRoot: two.project("b"))?.contains(name) == true)
    }

    @Test func everywhereRemovalRestoresTheAtomicallyReplacedFileItDisplaces() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let two = Two(f: f)
        let name = "notes/plan.md", old = Data("agreed file".utf8), edit = Data("new editor save".utf8)
        let a = try await two.owner("a", device: f.deviceA), b = try await two.owner("b", device: f.deviceB)
        try two.git("b", ["init", "-q"])
        try two.write("a", name, old)
        try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(two.data("b", name) == old)
        await a.setDeleteRuleGate { true }
        let actor = await a.personActor(), item = await a.deleteItem(two.key + "/" + name)
        _ = try await a.deleteItems([item], scope: .everywhere, by: actor)
        let file = two.project("b").appendingPathComponent(name)
        let replaced = IndexChange()
        await b.setCrashPointForTests { point in
            if point == "arrival:beforeLocalRemoval", replaced.choose(name) { try edit.write(to: file, options: .atomic) }
        }
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(replaced.path == name)
        #expect(two.data("b", name) == edit)
        let names = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
        #expect(names == ["plan.md"])
    }

    @Test func deferredCapitalsClashIsPlacedBesideTheExistingFileAfterGitRecovers() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let two = Two(f: f)
        let local = Data("receiver file".utf8), remote = Data("sender file".utf8)
        let a = try await two.owner("a", device: f.deviceA), b = try await two.owner("b", device: f.deviceB)
        try two.git("b", ["init", "-q"])
        try two.write("a", "plan.md", remote)
        try two.write("b", "Plan.md", local)
        let lock = two.project("b").appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(two.data("b", "plan (from another device).md") == nil)
        try FileManager.default.removeItem(at: lock)
        try await f.settle(b)
        #expect(two.data("b", "Plan.md") == local)
        #expect(two.data("b", "plan (from another device).md") == remote)
    }

    @Test func failedGitRootIsRetriedOnTheNextPlacementPass() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let two = Two(f: f)
        let a = try await two.owner("a", device: f.deviceA), b = try await two.owner("b", device: f.deviceB)
        let remote = Data("sender file".utf8)
        try two.write("a", "a.md", remote)
        try two.write("a", "b.md", remote)
        try two.write("b", ".git", Data("gitdir: missing".utf8))
        var permissions = CloudProjectFoldersRules.LocalPaths()
        let roots = CloudFolderRoots(many: [two.key: two.project("b")])
        let failed = permissions.allows(two.key + "/a.md", in: roots)
        #expect(!failed)
        try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(two.data("b", "a.md") == nil)
        try FileManager.default.removeItem(at: two.project("b").appendingPathComponent(".git"))
        try two.git("b", ["init", "-q"])
        let samePass = permissions.allows(two.key + "/b.md", in: roots)
        #expect(!samePass)
        try await f.settle(b)
        #expect(two.data("b", "a.md") == remote)
        #expect(two.data("b", "b.md") == remote)
    }

    @Test func onlyOnThisMacArrivalRejoinsAfterGitRecovers() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let two = Two(f: f)
        let a = try await two.owner("a", device: f.deviceA), b = try await two.owner("b", device: f.deviceB)
        try two.git("b", ["init", "-q"])
        let name = "notes/plan.md", path = two.key + "/" + name
        let first = Data("first".utf8), local = Data("my local edit".utf8), latest = Data("latest".utf8)
        try two.write("a", name, first)
        try await f.settle(a)
        var cursor: String?
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        await a.setDeleteRuleGate { true }
        let actor = await a.personActor(), item = await a.deleteItem(path)
        _ = try await a.deleteItems([item], scope: .cloud, by: actor)
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(try await b.localMark(path: path) == .onlyOnThisMac)
        try two.write("b", name, local)
        let lock = two.project("b").appendingPathComponent(".git/index.lock")
        try Data().write(to: lock)
        try two.write("a", name, latest)
        // Restoring Cloud travel on the source produces a new version after the Cloud-only removal.
        _ = try await a.bringBack([item], to: .cloud)
        try await f.settle(a)
        try await f.send(a, device: f.deviceA, to: b, cursor: &cursor)
        #expect(try await b.localMark(path: path) == .onlyOnThisMac)
        #expect(two.data("b", name) == local)
        try FileManager.default.removeItem(at: lock)
        try await f.settle(b)
        #expect(try await b.localMark(path: path) == nil)
        #expect(two.data("b", name) == latest)
    }

}
