import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// fix9 stage B, lane "account" (22 Dec): C53 re-sign-in keeps this Mac's sign-in and device keys on failure; C60/D05
/// Gemini's upgraded copy is the one the app runs; C84 a shell-form hook command carries ${HOME}, never this Mac's home.
@Suite("fix9 account lane")
struct Fix9AccountLaneTests {
    actor Hooks {
        var values: [BackendCloudAccountSessionChange] = []
        func add(_ value: BackendCloudAccountSessionChange) { values.append(value) }
    }
    private func reSignIn(_ f: CloudAccountFixture) async throws {
        let url = try await f.account.beginAppSignIn()
        try await f.server.authorize(url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        _ = try? await f.account.finishAppReturn(token: items.first { $0.name == "callback" }!.value!, code: "fixture-code",
                                                 state: items.first { $0.name == "state" }!.value!)
    }

    // C53: a fresh website sign-in over a saved one that fails after the session was saved (here: Cloud cannot be
    // reached for the status read) puts the saved sign-in and the same device keys back, and never signs this Mac out.
    @Test func aFailedReSignInKeepsTheSavedSignInAndDeviceKeys_C53() async throws {
        let f = try CloudAccountFixture.make(), hooks = Hooks()
        _ = try await f.signin()
        let saved = try #require(try await f.identity.existing())
        let device = try await f.identity.deviceRegistration().deviceId
        await f.account.setSessionHook { await hooks.add($0) }
        await f.transport.setOffline(true)
        try await reSignIn(f)
        let after = try #require(try await f.identity.existing())
        #expect(after.accessToken == saved.accessToken)
        #expect(after.refreshToken == saved.refreshToken)
        #expect(try await f.identity.deviceRegistration().deviceId == device)
        #expect(!(await hooks.values.contains(.signedOut)))
        // Cloud's own "this device was removed" still clears the sign-in and keys, as before.
        await f.transport.setOffline(false)
        await f.server.set("registration", true)
        try await reSignIn(f)
        #expect(try await f.identity.existing() == nil)
        #expect(await hooks.values.last == .signedOut)
    }

    // C60/D05: an older Gemini earlier on the PATH (Homebrew, nvm) no longer hides the newer copy the app's Upgrade put
    // in ~/.local/bin; a newer copy on the PATH still wins over an older official one.
    @Test func theUpgradedGeminiIsTheCopyTheAppRuns_C60() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fix9-gemini-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let official = root.appendingPathComponent(".local/bin"), brew = root.appendingPathComponent("brew-bin")
        for folder in [official, brew] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("gemini")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        final class Versions: @unchecked Sendable {
            let lock = NSLock(); var map: [String: String] = [:]
            func set(_ path: String, _ version: String) { lock.withLock { map[path] = version } }
            func get(_ path: String) -> String? { lock.withLock { map[path] } }
        }
        let versions = Versions()
        let officialCopy = official.appendingPathComponent("gemini").path, brewCopy = brew.appendingPathComponent("gemini").path
        versions.set(brewCopy, "0.19.4"); versions.set(officialCopy, "0.21.0")
        let providers = try BackendNativeProviders(store: NativeStateStore(), dataRoot: root, inheritedEnvironment: [:], home: root.path,
            runner: BackendCommandRunner(), binaryProbe: { command, _ in (versions.get(command) != nil, versions.get(command)) })
        let path = brew.path + ":/usr/bin:/bin:" + official.path
        let upgraded = await providers.resolveBinary("gemini", path: path, refresh: true)
        #expect(upgraded.runnable == officialCopy)
        #expect(upgraded.version == "0.21.0")
        versions.set(brewCopy, "0.22.0")
        let newerOnPath = await providers.resolveBinary("gemini", path: path, refresh: true)
        #expect(newerOnPath.runnable == brewCopy)
        #expect(BackendNativeProviders.isNewer("0.21.0", than: "0.9.9"))
        #expect(!BackendNativeProviders.isNewer("0.21.0", than: "0.21.0"))
        #expect(!BackendNativeProviders.isNewer(nil, than: "0.1.0"))
    }

    // C84: the shell rewrite keeps the line's meaning in every quoting and touches nothing that is not the home folder.
    @Test func homeFoldersInAShellLineBecomeHome_C84() {
        let home = "/Users/riley"
        #expect(BackendCloudAISettingsDocument.homeShellPortable(#"[ "$X" = "/Users/riley/P" ] || exit 0; python3 "/Users/riley/P/h.py" read"#, home: home)
                == #"[ "$X" = "${HOME}/P" ] || exit 0; python3 "${HOME}/P/h.py" read"#)
        #expect(BackendCloudAISettingsDocument.homeShellPortable("cd /Users/riley && ls /Users/riley/x|wc", home: home)
                == #"cd "${HOME}" && ls "${HOME}"/x|wc"#)
        #expect(BackendCloudAISettingsDocument.homeShellPortable("echo '/Users/riley/a b'", home: home) == #"echo ''"${HOME}"'/a b'"#)
        #expect(BackendCloudAISettingsDocument.homeShellPortable("ls /Users/rileypie /x/Users/riley", home: home) == "ls /Users/rileypie /x/Users/riley")
    }

    // C84 end to end: Mac A's shell-form hook arrives on Mac B with ${HOME}, never with A's own home folder.
    @Test func aShellHookCommandArrivesWithoutTheSendersHome_C84() async throws {
        let f = try CloudBootFilesFixture(); defer { f.close() }
        let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
        let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
        let homeA = a.context.home.path
        let command = "[ \\\"$CLAUDE_PROJECT_DIR\\\" = \\\"\(homeA)/P\\\" ] || exit 0; python3 \\\"\(homeA)/P/h.py\\\" read"
        try f.write("a/home/.claude/settings.json",
                    #"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":""# + command + #""}]}]}}"#)
        await a.store.use(keys: ReleasedAISettingsArrivalTests.keys())
        await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
        let record = try #require(await a.store.capture().first { $0.recordId.hasSuffix("/settings.json") })
        try await b.store.validate(record)
        #expect(try await b.store.merge(record) == .applied)
        let arrived = try #require(f.text("b/home/.claude/settings.json"))
        #expect(!arrived.contains(homeA))
        #expect(arrived.contains("${HOME}/P/h.py"))
    }
}
