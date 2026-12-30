import CryptoKit
import Darwin
import Foundation
import Testing
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: the small faults that waited for the next Mac build (lane/s31-small).
final class S31WaitingTimeTests: XCTestCase, @unchecked Sendable {
    /// "attentionForMs" said 84 hours for a session that waited 52 minutes: after an app start its status had no time, so
    /// every reader took the day the session was created.
    func testAKeptSessionsWaitingTimeGoesOnAfterAnAppStart() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("td-s31-" + UUID().uuidString.lowercased())
        let data = scratch.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .memory)
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: scratch.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in data.appendingPathComponent("hoot").path })
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: scratch,
            appName: "S31 Fixture", appID: "terminaldeck", helperExecutable: scratch.appendingPathComponent("never-run"),
            inheritedEnvironment: root.preparedSessions.environment)
        let authority = try BackendCompositionAuthority(prepared: root.preparedSessions, state: state, configuration: configuration,
            coreContexts: BackendDeckCoreToolContextAuthority(), gate: .init(authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in }), hidden: .init())
        addTeardownBlock { authority.close(); await state.stop(); try await root.shutdown(); try? FileManager.default.removeItem(at: scratch) }
        let manager = root.preparedSessions.manager
        for id in ["kept", "unknown", "worked"] {
            var input = BackendCreateSessionInput(cwd: scratch.path, provider: "claude"); input.chat = true
            let meta = BackendSessionMeta(id: id, input: input, spawn: .init(provider: "claude", command: "/never-run", args: [], path: "/usr/bin"))
            try manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        }
        // What the run before this one kept: it last did something 52 minutes ago.
        let ledger = try await BackendNativeLedger.activate(store: store)
        let earlier = Date().timeIntervalSince1970 * 1000 - 52 * 60_000
        try await store.ledgerNote("kept", saved: .object([.init("cwd", .string(scratch.path)), .init("tabKey", .string("kept-tab"))]))
        try await ledger.noteActivity("kept", at: earlier)
        for id in ["kept", "unknown"] { await manager.takeUpActivity(id, from: ledger) }
        XCTAssertEqual(manager.lastActivity("kept"), earlier)
        XCTAssertNil(manager.lastActivity("unknown"))

        // Nothing told yet, and then the host tells the same status again: both count from there, not from this start.
        XCTAssertEqual(authority.statusRecord("kept")?["at"].number, earlier)
        authority.note(.status(sessionID: "kept", status: .waiting, source: "fixture"))
        XCTAssertEqual(authority.statusRecord("kept")?["status"].string, "waiting")
        XCTAssertEqual(authority.statusRecord("kept")?["at"].number, earlier)
        // From then on a change counts from when it happens.
        let before = Date().timeIntervalSince1970 * 1000
        authority.note(.status(sessionID: "kept", status: .working, source: "fixture"))
        XCTAssertGreaterThanOrEqual(authority.statusRecord("kept")?["at"].number ?? 0, before)
        // Not known: not invented.
        XCTAssertTrue(authority.statusRecord("unknown")?["at"].number == nil)
        // Work first seen now began now, whatever happened days ago.
        manager.noteActivity("worked", at: earlier)
        authority.note(.status(sessionID: "worked", status: .working, source: "fixture"))
        XCTAssertGreaterThanOrEqual(authority.statusRecord("worked")?["at"].number ?? 0, before)
    }
    func testTheFirstStatusIsNeverInTheFuture() {
        XCTAssertEqual(BackendCompositionAuthority.firstStatusAt(.waiting, lastActivity: 500, now: 100), 100)
        XCTAssertEqual(BackendCompositionAuthority.firstStatusAt(.waiting, lastActivity: nil, now: 100), 100)
        XCTAssertEqual(BackendCompositionAuthority.firstStatusAt(.idle, lastActivity: 40, now: 100), 40)
        XCTAssertEqual(BackendCompositionAuthority.firstStatusAt(.working, lastActivity: 40, now: 100), 100)
    }
}

/// A chat an agent started whose model was changed before its first message was closed at once ("The AI stopped before
/// receiving its brief"): its AI is stopped to start again with that model, and the stop was taken for its end.
@Suite("S31: a model picked before the first message", .serialized)
struct S31ModelBeforeFirstMessageTests {
    private static let fake = #"""
    #!/bin/sh
    read init
    id=$(printf '%s' "$init" | /usr/bin/sed -E 's/.*"request_id":"([^"]*)".*/\1/')
    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"
    while read line; do
      printf '{"type":"system","subtype":"init","session_id":"fake-s31"}\n'
      printf '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Read the brief"}]}}\n'
      printf '{"type":"result","subtype":"success","is_error":false,"session_id":"fake-s31","result":"Read the brief"}\n'
    done
    """#

    @Test func theChatStaysAndAnswersWithTheNewModel() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s31-model-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("claude")
        try Data(Self.fake.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        let manager = BackendPTYManager(inheritedEnvironment: ["PATH": "/usr/bin:/bin"]) { _ in }
        let spawn = BackendSpawnSpec(provider: "claude", command: cli.path, args: [], path: "/usr/bin:/bin", tabKey: "s31-tab")
        let chats = BackendSessionChats(manager: manager, directory: root.appendingPathComponent("chats"), publish: { _, _ in })
        var input = BackendCreateSessionInput(cwd: root.path, provider: "claude")
        input.chat = true; input.projectId = "deck"; input.agentProfileID = "release"
        input.teamJob = .init(fromID: "deputy", fromName: "Deputy", agentID: "release", agentName: "Release", title: "Short job")
        input.teamJob?.keepOpen = true
        let job = try await chats.launch(input, spawn: spawn)
        _ = try await chats.setOptions(job.id, .object([.init("model", .string("claude:haiku"))]))
        #expect(await chats.conversation(job.id)?.isFinished == false)
        _ = try await chats.say(job.id, text: "The brief")
        #expect(try await chats.waitForTurn(job.id, timeout: .seconds(8)).state == .done(answer: "Read the brief"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(await chats.conversation(job.id)?.isFinished == false)
        #expect(await chats.conversation(job.id)?.result == nil)
        #expect(manager.pidOf(job.id) != nil)
        try await chats.finishJob(job.id, result: "Done", failed: false)
        manager.killAll()
    }
}

/// Key files: one odd line never stops the source, and copies are not his keys.
@Suite("S31: key files", .serialized)
struct S31KeyFilesTests {
    private func scratch(_ body: (URL, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-s31-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("Home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try await body(root, home)
    }
    private func owner(_ root: URL, _ home: URL, _ folder: URL) async throws -> BackendCloudLooseKeyFiles {
        let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path)])
        let owner = BackendCloudLooseKeyFiles(stateRoot: root.appendingPathComponent("Data/project-secret-files"), paths: { paths },
            roots: { [folder.path] }, requireWriter: {})
        await owner.use(keys: CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
                                                    local: SymmetricKey(data: Data(repeating: 9, count: 32))))
        return owner
    }
    private func texts(_ records: [CloudSecretRecord]) -> [String] {
        records.compactMap { $0.payload.raw["data"].string }.compactMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test(arguments: ["IdentityFile \"~/.ssh/open", "IdentityFile ~/.ssh/not-there", "IdentityFile ~someone/key", "IdentityFile keys/relative",
        "Include /etc/ssh/elsewhere", "Include ~/.ssh/nowhere/*", "UserKnownHostsFile /dev/null", "ProxyCommand sh -c \"open", "IdentityFile ~/.ssh/ends\\"])
    func anyOddSSHLineIsLeftAsWrittenAndTheRestGoesOn(_ odd: String) async throws {
        try await scratch { root, home in
            let ssh = home.appendingPathComponent(".ssh")
            try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
            try Data("fixture-key".utf8).write(to: ssh.appendingPathComponent("id_ed25519"))
            try Data("Host vm\n  \(odd)\n  IdentityFile ~/.ssh/id_ed25519\n".utf8).write(to: ssh.appendingPathComponent("config"))
            let found = texts(try await owner(root, home, ssh).capture())
            #expect(found.contains("fixture-key"))
            let settings = try #require(found.first { $0.contains("Host vm") })
            // A place in his own folders that is not there (yet) is still named portably; anything else stays as written.
            if !["not-there", "relative", "nowhere"].contains(where: { odd.contains($0) }) { #expect(settings.contains(odd)) }
            #expect(!settings.contains("  IdentityFile ~/.ssh/id_ed25519"))      // his own key is still named portably
        }
    }
    @Test func settingsThatAreNoTextTravelAsTheyAre() async throws {
        try await scratch { root, home in
            let ssh = home.appendingPathComponent(".ssh")
            try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
            try Data("fixture-key".utf8).write(to: ssh.appendingPathComponent("id_ed25519"))
            try Data([0x48, 0xff, 0xfe, 0x0a]).write(to: ssh.appendingPathComponent("config"))
            let records = try await owner(root, home, ssh).capture()
            #expect(texts(records).contains("fixture-key"))
            #expect(records.compactMap { $0.payload.raw["data"].string }.contains(Data([0x48, 0xff, 0xfe, 0x0a]).base64EncodedString()))
        }
    }

    private func git(_ arguments: [String], in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false"] + arguments
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": folder.path, "GIT_CONFIG_NOSYSTEM": "1"]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    @Test func onlyUnchangedCopiesInALinkedWorktreeAreLeftOut() async throws {
        try await scratch { root, home in
            let code = home.appendingPathComponent("code"), main = code.appendingPathComponent("app"), lane = code.appendingPathComponent("lane")
            try FileManager.default.createDirectory(at: main.appendingPathComponent("Tests"), withIntermediateDirectories: true)
            for name in ["Tests/server.pem", "changed.pem"] { try Data(("fixture " + name).utf8).write(to: main.appendingPathComponent(name)) }
            try git(["init", "-q"], in: main); try git(["add", "."], in: main); try git(["commit", "-qm", "fixture"], in: main)
            try git(["worktree", "add", "-q", lane.path], in: main)
            try Data("his own words".utf8).write(to: lane.appendingPathComponent("changed.pem"))
            try Data("his own key".utf8).write(to: lane.appendingPathComponent("own.pem"))
            let index = try #require(BackendGitWorktreeIndex(worktree: lane.path, among: ["Tests/server.pem", "changed.pem", "own.pem"]))
            #expect(index.holdsUnchanged(lane.appendingPathComponent("Tests/server.pem").path))
            #expect(!index.holdsUnchanged(lane.appendingPathComponent("changed.pem").path))
            #expect(!index.holdsUnchanged(lane.appendingPathComponent("own.pem").path))
            #expect(BackendGitWorktreeIndex(worktree: main.path, among: ["changed.pem"]) == nil)            // his ordinary checkout: every file as before
            let found = texts(try await owner(root, home, code).capture()).sorted()
            #expect(found == ["fixture Tests/server.pem", "fixture changed.pem", "his own key", "his own words"])

            // Tracked in the worktree only, staged and then committed there: the one copy there is.
            try git(["add", "own.pem"], in: lane)
            #expect(texts(try await owner(root.appendingPathComponent("staged"), home, code).capture()).contains("his own key"))
            try git(["commit", "-qm", "lane", "own.pem"], in: lane)
            #expect(texts(try await owner(root.appendingPathComponent("committed"), home, code).capture()).contains("his own key"))
            // The main checkout holds other bytes under that name: both go.
            try Data("another key".utf8).write(to: main.appendingPathComponent("own.pem"))
            let both = texts(try await owner(root.appendingPathComponent("both"), home, code).capture())
            #expect(both.contains("his own key") && both.contains("another key"))
            // The main checkout is outside the folders looked in: the worktree's copy is the only one found.
            let alone = texts(try await owner(root.appendingPathComponent("alone"), home, lane).capture()).sorted()
            #expect(alone == ["fixture Tests/server.pem", "his own key", "his own words"])
        }
    }
    @Test func aWorktreeOfABareRepositoryKeepsItsKeyFiles() async throws {
        try await scratch { root, home in
            let code = home.appendingPathComponent("code"), seed = home.appendingPathComponent("seed"), lane = code.appendingPathComponent("lane")
            for folder in [code, seed] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data("fixture-bare".utf8).write(to: seed.appendingPathComponent("server.pem"))
            try git(["init", "-q"], in: seed); try git(["add", "."], in: seed); try git(["commit", "-qm", "fixture"], in: seed)
            let bare = code.appendingPathComponent("app.git")
            try git(["clone", "-q", "--bare", seed.path, bare.path], in: seed)
            try git(["worktree", "add", "-q", "-b", "lane", lane.path], in: bare)
            #expect(BackendGitWorktreeIndex(worktree: lane.path, among: ["server.pem"]) == nil)
            #expect(texts(try await owner(root, home, code).capture()) == ["fixture-bare"])
        }
    }
    /// 143 logs and lists of our own tests stood in "r14-keys-evidence" folders.
    @Test func aFolderOfEvidenceAboutKeysIsNoKeyFolder() throws {
        typealias Keys = BackendArrivalKeys
        #expect(!Keys.keyFilesClaim(relative: "notes/r14-keys-evidence/run.log"))
        #expect(!Keys.keyFilesClaim(relative: "notes/keys-fixtures/list.tsv"))
        #expect(Keys.keyFilesClaim(relative: "notes/r14-keys-evidence/server.pem"))   // by its own name
        #expect(Keys.keyFilesClaim(relative: "api-keys/token.txt"))
        #expect(Keys.keyFilesClaim(relative: "keys/run.log"))
    }
}
