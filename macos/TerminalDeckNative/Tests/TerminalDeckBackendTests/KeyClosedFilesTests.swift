import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: the file tools never hand an access key a file that holds a key, a password or a sign-in, at any level. Hoot
/// and the sessions on this Mac read what they read before. Every name and content here is invented.
final class KeyClosedFilesTests: XCTestCase {
    private typealias Files = BackendDeckToolsFiles
    private typealias Authority = BackendCompositionAuthority
    private static let all: Set<BackendMCPTier> = [.read, .act, .alter]
    private let fullKey = BackendDeckCoreSecurityCaller(kind: .key, tiers: KeyClosedFilesTests.all, keyID: "full")
    private let lookKey = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read], keyID: "look")
    private let hootKey = BackendDeckCoreSecurityCaller(kind: .key, tiers: KeyClosedFilesTests.all, keyID: "hoot", askFirst: false, agentDoor: true)
    private let session = BackendDeckCoreSecurityCaller(kind: .session, tiers: KeyClosedFilesTests.all, sessionID: "s")
    private var keys: [BackendDeckCoreSecurityCaller] { [fullKey, lookKey, hootKey, .init(kind: .key, tiers: [.read], keyID: "folder", folders: ["/"])] }

    private struct Runtime: BackendDeckToolsFilesRuntime {
        let closed: BackendKeyClosedFiles?, handed: Bool
        func rpc(_ caller: BackendMCPCallContext) async throws -> NativeRPCContext { .init(caller: .page, ownerID: "fixture") }
        func knownFolder(_ path: String, caller: BackendMCPCallContext) async throws -> String { path }
        func requireSession(_ id: String, caller: BackendMCPCallContext) async throws -> NativeRPCValue { .object([.init("id", .string(id))]) }
        func startedByCopilot(_ id: String, caller: BackendMCPCallContext) async throws -> Bool { false }
        func answered(_ path: String, caller: BackendMCPCallContext) async throws -> Bool { handed }
        func keyClosed(_ caller: BackendMCPCallContext) async throws -> BackendKeyClosedFiles? { closed }
        func boundary(_ id: String) async throws -> BackendDeviceBoundary? { nil }
        func authorize(_ caller: BackendMCPCallContext, tool: String, tier: BackendMCPTier, summary: String, arguments: NativeRPCValue) async throws {}
        func completed(_ caller: BackendMCPCallContext, tool: String, summary: NativeRPCValue) async throws {}
    }
    /// The app's own scope compares its data folder as it was given: those pieces get the plain temporary folder, as in the app.
    private func folder(canonical: Bool = true) throws -> URL {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("key-closed-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: made) }
        return canonical ? try BackendFilesystemAuthority.canonical(made) : made
    }
    private func write(_ path: String, in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: file)
    }
    /// The scope and the closed files the app itself makes for this caller.
    private func authority(_ caller: BackendDeckCoreSecurityCaller, root: URL) -> BackendFilesystemAuthority {
        let data = root.appendingPathComponent("AppData")
        return .init { _ in .init(readRoots: [root], keyClosed: Authority.keyClosed(caller, dataRoot: data)) }
    }
    private func call(_ id: String, _ args: [(String, NativeRPCValue)], as caller: BackendDeckCoreSecurityCaller, in root: URL, handed: Bool = false) async throws -> BackendMCPToolReply {
        let authority = self.authority(caller, root: root)
        let service = BackendDeckToolsFilesService(files: .init(authority: authority), transfers: .init(authority: authority, uploadsDirectory: { root.appendingPathComponent("uploads") }))
        let runtime = Runtime(closed: Authority.keyClosed(caller, dataRoot: root.appendingPathComponent("AppData")), handed: handed)
        let tools = try Files.definitions(service: service, runtime: runtime), tool = try XCTUnwrap(tools.first { $0.spec.id == id })
        let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
            allowedTools: Set(tools.map(\.spec.id)), allowedTiers: Self.all, cancellation: .init())
        return await BackendDeckToolsSupport.reply { try await tool.handler(context, BackendDeckToolsSupport.object(args)) }
    }
    /// By cwd and path, by the full path, in parts, and as a path a tool of ours answered.
    private func reads(_ path: String, as caller: BackendDeckCoreSecurityCaller, in root: URL) async throws -> [BackendMCPToolReply] {
        let full = NativeRPCValue.string(root.path + "/" + path)
        return [try await call("files.read", [("cwd", .string(root.path)), ("path", .string(path))], as: caller, in: root),
                try await call("files.read", [("path", full)], as: caller, in: root),
                try await call("files.read", [("path", full), ("part", .number(1))], as: caller, in: root),
                try await call("files.read", [("path", full)], as: caller, in: root, handed: true)]
    }
    private func text(_ reply: BackendMCPToolReply) -> String { reply.content.first?["text"].string ?? "" }
    private func assertClosedToKeysOnly(_ paths: [String], in root: URL, line: UInt = #line) async throws {
        for path in paths {
            try write(path, in: root)
            for key in keys {
                for reply in try await reads(path, as: key, in: root) {
                    XCTAssertTrue(reply.isError, path + " for " + (key.keyID ?? ""), line: line)
                    XCTAssertTrue(text(reply).contains("a key with Full control can use it in a command (commands_run)"), path + ": " + text(reply), line: line)
                    XCTAssertFalse(text(reply).contains("inside"), line: line)
                }
            }
            for other in [BackendDeckCoreSecurityCaller.local, session] {
                for reply in try await reads(path, as: other, in: root) { XCTAssertFalse(reply.isError, path + ": " + text(reply), line: line) }
            }
        }
    }
    private func assertOpen(_ paths: [String], in root: URL, line: UInt = #line) async throws {
        for path in paths {
            try write(path, in: root)
            for caller in keys + [.local, session] {
                for reply in try await reads(path, as: caller, in: root) { XCTAssertFalse(reply.isError, path + ": " + text(reply), line: line) }
            }
        }
    }

    // MARK: who

    func testEveryKeyIsClosedAndNobodyElse() {
        let data = URL(fileURLWithPath: "/data")
        XCTAssertTrue(hootKey.standsInForHoot)
        for key in keys { XCTAssertNotNil(Authority.keyClosed(key, dataRoot: data)) }
        for other in [BackendDeckCoreSecurityCaller.local, session, .init(kind: .remote, tiers: Self.all, deviceID: "d")] { XCTAssertNil(Authority.keyClosed(other, dataRoot: data)) }
    }

    // MARK: the four groups

    func testFilesNamedLikeSecretsAreClosedToKeysOnly() async throws {
        try await assertClosedToKeysOnly(["shop-live.env", "bridge.token", "mail-pw", "site-password.txt", "google-service-account.json", "android/keystore.properties",
                                          ".sample-token", "Shop.ENV"], in: folder())
    }
    func testAFolderOfCredentialsIsClosedExceptItsSourceCode() async throws {
        let root = try folder()
        try await assertClosedToKeysOnly(["credentials/INDEX.md", "credentials/deploy-env.sh", "Secrets/shop/link.url", "app/CREDENTIALS/notes.txt", "secrets/picture.png", "web/credentials/keys.json", "secret/plan.md",
                                          "app/Credential/plan.md", "db/secrets/seed.sql"], in: root)
        try await assertOpen(["src/credentials/Store.swift", "src/secrets/reader.ts", "src/Credentials/view.py", "docs/environment.md", "docs/credentials.md", "web/credentials/login.html", "web/secrets/schema.graphql",
                              "app/secret/icon.svg", "keys/deploy-key.pub"], in: root)
    }
    func testTheAppsOwnStoresAreClosedAndItsOtherFilesAreNot() async throws {
        let root = try folder()
        try await assertClosedToKeysOnly(["AppData/account-vault/account-vault.bin", "AppData/servers/server-credentials.bin", "AppData/Signing/signing-secrets.bin",
            "AppData/cloud-secret-known/a.json", "AppData/cloud-secret-conflicts/a.json", "AppData/project-secret-files/files-a.json", "AppData/remote/access-keys.json",
            "AppData/remote/relay-identity.json", "AppData/remote/reach-guest-key.json", "AppData/session-tools/native-a/b/deck-control.token", "AppData/before-0.1/remote/access-keys.json",
            "AppData/host/secret", "AppData/receiver/receiver.json", "AppData/hook/hook-endpoint.conf", "AppData/mcp-launch/hoot.json", "AppData/cloud/a1/sync.sqlite", "AppData/cloud/a1/sync.sqlite-wal", "AppData/cloud/a1/sync.sqlite-shm", "AppData/hoot/deck-control.json",
            "AppData/account-logins/one/claude/.claude.json", "Library/Application Support/terminaldeck-copy/remote/access-keys.json"], in: root)
        try await assertOpen(["AppData/logs/terminaldeck.log", "AppData/settings.json", "AppData/browser-screenshots/marked-a.png", "AppData/servers/servers.json", "AppData/routines/night.md",
            "AppData/account-logins/one/claude/projects/-work/chat.jsonl", "AppData/hoot/screenshots/a.png", "AppData/remote/goals.json"], in: root)
    }
    func testSignInFilesOfTheToolsAreClosedToKeysOnly() async throws {
        let root = try folder()
        try await assertClosedToKeysOnly([".codex/auth.json", ".claude.json", ".claude.json.backup", ".config/gh/hosts.yml", ".gemini/oauth_creds.json", ".config/gcloud/legacy/a.json",
            "Library/Preferences/.wrangler/config/default.toml", "AppData/account-logins/two/codex/auth.json", ".android/adbkey", ".config/sample/env"], in: root)
        try await assertOpen([".codex/config.toml", ".config/gh/config.yml", "web/locales/auth.json", ".claude/settings.json", ".android/adbkey.pub", "tools/env"], in: root)
    }

    // MARK: the real path

    func testCapitalsAndLinksDoNotOpenASecretFile() async throws {
        let root = try folder(), files = FileManager.default
        try write("Credentials/plan.md", in: root); try write("signing/Shop.PEM", in: root)
        try files.createSymbolicLink(at: root.appendingPathComponent("plain.md"), withDestinationURL: root.appendingPathComponent("Credentials/plan.md"))
        try files.createSymbolicLink(at: root.appendingPathComponent("docs"), withDestinationURL: root.appendingPathComponent("Credentials"))
        for path in ["Credentials/plan.md", "CREDENTIALS/PLAN.md", "plain.md", "docs/plan.md", "signing/../Credentials/plan.md", "signing/Shop.PEM"] {
            for key in keys {
                for reply in try await reads(path, as: key, in: root) { XCTAssertTrue(reply.isError, path) }
            }
        }
        // The disk reader alone, without the tool's own check before it.
        let reader = BackendFilesystemService(authority: authority(lookKey, root: root)), context = NativeRPCContext(caller: .page, ownerID: "fixture")
        do { _ = try await reader.read(root: root.path, relative: "plain.md", context: context); XCTFail("read through a link") } catch {}
        do { _ = try await reader.readFile(root.path + "/plain.md", context: context); XCTFail("read through a link") } catch {}
        do { _ = try await reader.part(root: root.path, path: "docs/plan.md", number: 1, context: context); XCTFail("read through a link") } catch {}
        do { _ = try await BackendCompositionFileBytes.read(root.path + "/plain.md", authority: authority(lookKey, root: root), context: context, maximumBytes: 100); XCTFail("attached") } catch {}
        let closed = BackendKeyClosedFiles(dataRoot: URL(fileURLWithPath: "/Users/me/Data"))
        XCTAssertTrue(closed.closes("/System/Volumes/Data/Users/me/Data/host/secret")); XCTAssertTrue(closed.closes("/users/ME/data/Host/Secret"))
    }

    // MARK: the other ways out

    func testNamesAreStillListedAndNoSecretFileIsGivenToASession() async throws {
        let root = try folder(); try write("credentials/INDEX.md", in: root); try write("notes.md", in: root)
        let folder = NativeRPCValue.string(root.path + "/credentials")
        let listed = try await call("files.list", [("cwd", folder)], as: lookKey, in: root)
        XCTAssertFalse(listed.isError, text(listed)); XCTAssertEqual(listed.structuredContent?["entries"].elements?.first?["name"], .string("INDEX.md"))
        let given = try await call("sessions.attach", [("sessionId", .string("s")), ("paths", .array([.string(root.path + "/credentials/INDEX.md"), .string(root.path + "/notes.md")]))], as: fullKey, in: root)
        XCTAssertEqual(given.structuredContent?["attached"].elements?.count, 1); XCTAssertEqual(given.structuredContent?["refused"].elements?.count, 1)
        XCTAssertEqual(given.structuredContent?["refused"].elements?.first?["why"], .string(BackendKeyClosedFiles.sentence(root.path + "/credentials/INDEX.md")))
        // A folder is not judged by its own name; what a key reads in it is checked file by file.
        for route in ["reset-password", "forgot-password"] { try write("web/" + route + "/page.md", in: root) }
        let routes = ["credentials", "web/reset-password", "web/forgot-password"].map { NativeRPCValue.string(root.path + "/" + $0) }
        let folders = try await call("sessions.attach", [("sessionId", .string("s")), ("paths", .array(routes))], as: fullKey, in: root)
        XCTAssertEqual(folders.structuredContent?["attached"].elements?.count, 3, text(folders))
        let hoot = try await call("sessions.attach", [("sessionId", .string("s")), ("paths", .array([.string(root.path + "/credentials/INDEX.md")]))], as: .local, in: root)
        XCTAssertEqual(hoot.structuredContent?["attached"].elements?.count, 1)
    }
    func testAChangedSecretFileIsNamedWithoutItsLines() async throws {
        let root = try folder(); for path in ["shop.env", "a.swift"] { try write(path, in: root) }
        func rows(_ caller: BackendDeckCoreSecurityCaller) async throws -> [NativeRPCValue] {
            let git = BackendDeckToolsFleetDiffTests.Git(root: root.path, paths: ["shop.env", "credentials/gone.md", "a.swift"], diff: "+inside\n")
            let review = BackendGitReview(git: .init(authority: authority(caller, root: root), runner: git), sessionViews: { [] })
            let value = try await review.collect(cwd: root.path, context: .init(caller: .page, ownerID: "fixture"))
            return try XCTUnwrap(value["files"].elements)
        }
        let key = try await rows(fullKey)
        XCTAssertEqual(key.map { $0["omitted"] }, [.string("secret-file"), .string("secret-file"), .null])
        XCTAssertEqual(key[0]["omittedWhy"], .string(BackendKeyClosedFiles.sentence("shop.env")))
        XCTAssertEqual(key.map { $0["diff"] }, [.null, .null, .string("+inside\n")])
        for other in [BackendDeckCoreSecurityCaller.local, session] {
            let seen = try await rows(other)
            XCTAssertEqual(seen.map { $0["diff"] }, Array(repeating: .string("+inside\n"), count: 3))
        }
    }

    /// git names a new folder and not its files; "credentials" stays closed, since git's diff can show a file named "null" in it.
    func testANewFolderIsNotASecretFileByItsName() async throws {
        let root = try folder(); for path in ["reset-password/page.md", "credentials/page.md"] { try write(path, in: root) }
        let git = BackendDeckToolsFleetDiffTests.Git(root: root.path, paths: ["reset-password/", "credentials/"], diff: "")
        let review = BackendGitReview(git: .init(authority: authority(fullKey, root: root), runner: git), sessionViews: { [] })
        let value = try await review.collect(cwd: root.path, context: .init(caller: .page, ownerID: "fixture"))
        XCTAssertEqual(value["files"].elements?.map { $0["omitted"] }, [.string("empty"), .string("secret-file")])
    }

    func testAFileMentionedInAChatOrAttachedToATaskIsClosedToKeysOnly() async throws {
        let root = try folder(), context = NativeRPCContext(caller: .page, ownerID: "fixture"); try write("shop.env", in: root)
        let mention = [NativeRPCValue.object([.init("path", .string("shop.env"))])]
        func both(_ caller: BackendDeckCoreSecurityCaller) async throws -> (String?, Data) {
            let authority = self.authority(caller, root: root)
            let read = try await BackendChatReferences.read(mention, root: root.path, service: .init(authority: authority), context: context)
            return (read.first?["text"].string, try await BackendCompositionFileBytes.read(root.path + "/shop.env", authority: authority, context: context, maximumBytes: 100))
        }
        for caller in [BackendDeckCoreSecurityCaller.local, session] {
            let (text, bytes) = try await both(caller)
            XCTAssertEqual(text, "inside"); XCTAssertEqual(bytes, Data("inside".utf8))
        }
        let closed = authority(fullKey, root: root)
        do { _ = try await BackendChatReferences.read(mention, root: root.path, service: .init(authority: closed), context: context); XCTFail("mentioned") }
        catch { XCTAssertTrue(error.localizedDescription.contains("not handed out to an access key"), error.localizedDescription) }
        do { _ = try await BackendCompositionFileBytes.read(root.path + "/shop.env", authority: closed, context: context, maximumBytes: 100); XCTFail("attached") }
        catch { XCTAssertTrue(error.localizedDescription.contains("not handed out to an access key"), error.localizedDescription) }
    }
    func testTheCloudsCopyOfASecretFileIsClosedToKeysOnly() async throws {
        let item = BackendCloudContents.Item(id: "a", kind: .cloudFolder, name: "shop.env", place: "work", changedBy: "Studio Mac", changedAt: 1, presence: [],
                                             onDevices: [], history: [], bytes: 6, entries: nil, note: nil, isText: true)
        let actions = BackendCloudManagerTools.Actions(
            contents: { .init(contents: .init(devices: [], counts: [:], items: [item], activity: []), handles: [:]) },
            read: { _, _ in .init(item: item, versions: [], text: "inside") }, change: { _ in "done" })
        func open(_ kind: BackendDeckToolsAppCaller.Kind) async throws -> NativeRPCValue {
            let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: kind) }, knownFolder: { _, folder in folder }, session: { _, _ in .null }, runnableProject: { _, folder in folder },
                rpc: { _ in throw NativeRPCError.invalidArguments("Unused") }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
            let tool = try XCTUnwrap(try BackendCloudManagerTools.definitions(access: access, actions: actions).first { $0.spec.id == BackendCloudManagerTools.openID })
            let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
                allowedTools: BackendCloudManagerTools.allIDs, allowedTiers: Self.all, cancellation: .init())
            let reply = try await tool.handler(context, .object([.init("name", .string("shop.env"))]))
            return try XCTUnwrap(reply.structuredContent)
        }
        let key = try await open(.key), hoot = try await open(.local), session = try await open(.session)
        XCTAssertEqual(key["text"], .null); XCTAssertEqual(key["note"], .string(BackendKeyClosedFiles.sentence("shop.env")))
        XCTAssertEqual(hoot["text"], .string("inside")); XCTAssertEqual(session["text"], .string("inside"))
    }

    /// "cp .env notes.txt" in a synced folder. A key with Full control, the person's own assistant's too, keeps the text.
    func testTheCloudsCopyOfASecretUnderAPlainNameIsClosedToKeysWithoutFullControl() async throws {
        let secret = "# live\nPORT=80\nexport SHOP_API_KEY=\"abcd1234efgh\" # new\n"
        func open(_ name: String, _ text: String, as caller: BackendDeckCoreSecurityCaller) async throws -> NativeRPCValue {
            let item = BackendCloudContents.Item(id: "a", kind: .cloudFolder, name: name, place: "work", changedBy: "Studio Mac", changedAt: 1, presence: [],
                                                 onDevices: [], history: [], bytes: 6, entries: nil, note: nil, isText: true)
            let actions = BackendCloudManagerTools.Actions(
                contents: { .init(contents: .init(devices: [], counts: [:], items: [item], activity: []), handles: [:]) },
                read: { _, _ in .init(item: item, versions: [], text: text) }, change: { _ in "done" })
            let who: BackendDeckToolsAppCaller = caller.kind == .key
                ? .init(kind: .key, keyID: caller.keyID, fullControlKey: caller.standsInForHoot, folders: caller.folders)
                : .init(kind: caller.kind == .local ? .local : .session, sessionID: caller.sessionID)
            let access = BackendDeckToolsAppAccess(caller: { _ in who }, knownFolder: { _, folder in folder }, session: { _, _ in .null }, runnableProject: { _, folder in folder },
                rpc: { _ in throw NativeRPCError.invalidArguments("Unused") }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
            let tool = try XCTUnwrap(try BackendCloudManagerTools.definitions(access: access, actions: actions).first { $0.spec.id == BackendCloudManagerTools.openID })
            // As the tool door makes it: the levels of the call are the caller's own.
            let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
                allowedTools: BackendCloudManagerTools.allIDs, allowedTiers: caller.tiers, cancellation: .init())
            let reply = try await tool.handler(context, .object([.init("name", .string(name))]))
            return try XCTUnwrap(reply.structuredContent)
        }
        let limited: [BackendDeckCoreSecurityCaller] = [lookKey, .init(kind: .key, tiers: [.read, .act], keyID: "act"), .init(kind: .key, tiers: [.read], keyID: "folder", folders: ["/work"])]
        for key in limited {
            let copy = try await open("notes.txt", secret, as: key)
            XCTAssertEqual(copy["text"], .null, key.keyID ?? ""); XCTAssertEqual(copy["note"], .string(BackendKeyClosedFiles.sentence("notes.txt")), key.keyID ?? "")
            for (name, text) in [("notes.txt", "Set SHOP_API_KEY=abcd1234efgh first.\nThen start.\n"), ("shop.py", "API_KEY = \"abcd1234efgh\"\n")] {
                let plain = try await open(name, text, as: key); XCTAssertEqual(plain["text"], .string(text), name)
            }
        }
        XCTAssertTrue(hootKey.standsInForHoot && fullKey.isFullControlKey)
        for other in [fullKey, hootKey, .local, session] {
            let copy = try await open("notes.txt", secret, as: other); XCTAssertEqual(copy["text"], .string(secret), other.keyID ?? "")
        }
    }

    // MARK: the app's own wiring

    /// The scope comes from the app's own authority, made for a call as every tool call is: `filesystemScope` must hand the
    /// closed files to the disk reader.
    @MainActor func testTheAppsOwnScopeClosesSecretFilesToAKey() async throws {
        let scratch = try folder(canonical: false), data = scratch.appendingPathComponent("data"), project = scratch.appendingPathComponent("project")
        for path in ["project/shop.env", "project/notes.md"] { try write(path, in: scratch) }
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .memory)
        _ = try await store.addProject(project.path)
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: scratch.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in data.appendingPathComponent("hoot").path })
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: scratch, appName: "Key Fixture", appID: "terminaldeck",
            helperExecutable: scratch.appendingPathComponent("never-run"), inheritedEnvironment: root.preparedSessions.environment)
        let contexts = BackendDeckCoreToolContextAuthority()
        let authority = try BackendCompositionAuthority(prepared: root.preparedSessions, state: state, configuration: configuration,
            coreContexts: contexts, gate: .init(authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in }), hidden: .init())
        authority.accountFoldersInTests = []
        addTeardownBlock { authority.close(); await state.stop(); try await root.shutdown() }
        var input = BackendCreateSessionInput(cwd: project.path, provider: "codex"); input.chat = true
        let meta = BackendSessionMeta(id: "s", input: input, spawn: .init(provider: "codex", command: "/never-run", args: [], path: "/usr/bin"))
        try root.preparedSessions.manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        let files = BackendFilesystemService(authority: .init { try await authority.filesystemScope($0) })
        func read(_ path: String, _ caller: BackendDeckCoreSecurityCaller) async throws -> String {
            let core = BackendDeckCoreSecurityCallContext(native: .init(sessionID: caller.sessionID ?? "", machineID: "", projectRoot: nil, attended: true,
                allowedTools: [], allowedTiers: caller.tiers, cancellation: .init()), caller: caller, callID: UUID().uuidString, attended: true, granted: nil,
                sessionLimits: .object([]), now: { 0 }, startedByCopilot: { _ in false }, noteStarted: { _ in })
            let full = scratch.path + "/" + path
            return try await contexts.withContext(core) { native in
                do { return try await files.readFile(full, context: try await authority.rpc(native))["text"].string ?? "no text" }
                catch { return error.localizedDescription }
            }
        }
        for key in [fullKey, lookKey, hootKey, .init(kind: .key, tiers: [.read], keyID: "folder", folders: [project.path])] {
            let secret = try await read("project/shop.env", key), note = try await read("project/notes.md", key)
            XCTAssertTrue(secret.contains("not handed out to an access key"), secret); XCTAssertEqual(note, "inside")
        }
        try write("data/remote/access-keys.json", in: scratch)
        let kept = try await read("data/remote/access-keys.json", lookKey)
        XCTAssertTrue(kept.contains("not handed out to an access key"), kept)
        for other in [BackendDeckCoreSecurityCaller.local, session] {
            let secret = try await read("project/shop.env", other); XCTAssertEqual(secret, "inside")
        }
    }

    // MARK: a copy under a plain name (31 Dec)

    /// "cp .env notes.txt": the name says nothing, so a file that is nothing but a secret is known by its content.
    func testACopyOfASecretUnderAPlainNameIsClosedToKeysOnly() async throws {
        let root = try folder(), key = "-----BEGIN OPENSSH PRIVATE" + " KEY-----\nAAAA\n-----END OPENSSH PRIVATE" + " KEY-----\n", token = "Zq7" + "xT4mB9vK2sLw8Rj5Nc3Yd6Fh1Gp0Ae"
        let secret = ["a.txt": key, "b.json": "{\"type\": \"x\", \"private_key\": \"" + key.prefix(20) + "\"}", "c.txt": "# live\nPORT=80\nexport SHOP_API_KEY=\"abcd1234efgh\" # new\n",
                      "d": "[default]\nregion = eu\naws_secret_access_key = abcd1234/efgh\n", "e.txt": "DATABASE_URL=postgres://shop:pw@db/shop\n", "f.txt": token + "\n"]
        for (name, text) in secret {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
            for caller in keys {
                for reply in try await reads(name, as: caller, in: root) { XCTAssertTrue(reply.isError, name + " for " + (caller.keyID ?? "")) }
            }
            for other in [BackendDeckCoreSecurityCaller.local, session] {
                for reply in try await reads(name, as: other, in: root) { XCTAssertFalse(reply.isError, name + ": " + self.text(reply)) }
            }
        }
        let plain = ["g.txt": "SHOP_API_KEY=\nDB_PASSWORD=<your password>\nTOKEN=$SHOP_TOKEN\n", "h.txt": "API_URL=https://api2.example.com/v1\nMAX_TOKENS=4096\nTOKENIZER=gpt2-bpe50k\n",
                     "i.md": "Set SHOP_API_KEY=abcd1234efgh first.\nThen start.\n", "j.txt": String(repeating: "0a1b", count: 16), "k.txt": "/Users/me/Projects/shop2/build-0042/output.log",
                     "l.py": "API_KEY = \"abcd1234efgh\"\n", "m.json": "{\"token\": \"abcd1234efgh\"}", "n.txt": "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n", "o.txt": ""]
        for (name, text) in plain {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
            for reply in try await reads(name, as: fullKey, in: root) { XCTAssertFalse(reply.isError, name + ": " + self.text(reply)) }
        }
    }

    // MARK: a folder of names like a real one

    func testTheNameRuleOverAFolderOfNames() {
        let closed = BackendKeyClosedFiles(), home = "/Users/me/"
        let secret = ["shop-production.env", "shop.staging.env", ".env", ".env.local", "relay-admin-pw", "mail-pw", "stable-password.txt", "old_password_list.txt", "bridge.token", "deploy-token",
                      "maps-key", "play-service-account.json", "Upload.JKS", "AuthKey_A1.P8", "cert.PEM", "release.keystore", "keystore.properties", ".site_session_cookie", ".mail-creds.md",
                      ".samplepw", ".mail-login", "shop-creds-2026.md", "credentials", "secrets.yml", "id_ed25519",
                      "passwords.csv", "Chrome Passwords.csv", "client_secret_12-ab.apps.json", "X_SECRET.txt", "github-token.txt", "api-keys.txt", "deploy-pw.txt", "recovery-codes.txt", "cookies.txt",
                      "vault.kdbx", "office.ovpn", "key.pem.bak", "id_rsa.bak", "shop-token.old", "accessKeys.csv", "x_secret.txt.before", "a.pem.before", "special-token.txt.bak", "shop_special_tokens.txt", "foreign-api-keys.txt",
                      "primary_key.txt", "translation_key.txt"]
        let open = ["environment.md", "README.md", "tokens.md", "token-counter.swift", "password-reset.tsx", "PasswordField.kt", "keyboard.json", "monkey", "package.json", ".env.example", "shop.env.example",
                    ".gitignore", ".zshrc", "keys.ts", "secretary.txt", "design-tokens.css", "service-account.md", "report.pdf", "tokens.txt", "tokens.json",
                    "password.json", "special_tokens.txt", "added_tokens.txt", "foreign-keys.txt", "translation_keys.csv", "id_rsa.pub", "design-tokens.txt", "Token.graphql", "reset-password.html"]
        XCTAssertEqual(secret.filter { !closed.closes(home + "work/" + $0) }, []); XCTAssertEqual(open.filter { closed.closes(home + "work/" + $0) }, [])
        // In a folder of credentials only the source code stays readable.
        let inside = (secret + open).filter { closed.closes(home + "Credentials/" + $0) }
        XCTAssertEqual(Set(open).subtracting(inside), ["token-counter.swift", "password-reset.tsx", "PasswordField.kt", "keys.ts", "design-tokens.css",
                                                           "id_rsa.pub", "Token.graphql", "reset-password.html"])
        XCTAssertEqual(inside.count, secret.count + open.count - 8)
    }
}
