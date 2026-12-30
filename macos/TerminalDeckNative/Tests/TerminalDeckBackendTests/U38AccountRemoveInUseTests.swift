import Foundation
import XCTest
@testable import TerminalDeckBackend

/// 18 Oct (#89, #527): removing an account while a session runs as it is refused, naming that session; a tab
/// whose agent has ended no longer counts, so it never blocks the removal.
final class U38AccountRemoveInUseTests: XCTestCase, @unchecked Sendable {
    func testRemoveIsRefusedNamingTheRunningSessionAndAllowedOnceItsAgentEnded() async throws {
        let r = try await BackendF4Runtime.wire()
        do {
            let account = try await r.create("work@example.com")
            _ = await r.put(account.id, BackendF4ClaudeLogin("fixture-work"))
            var input = BackendCreateSessionInput(cwd: r.root.path, provider: "claude")
            input.profileId = account.id
            let launch = try await r.adapter.resolve(input, provider: BackendProviderSpec(id: "claude", command: "/fixture/never-run", args: [], resumeArgs: []),
                loginPath: "/usr/bin:/bin", context: BackendLaunchContext(isAppComposed: true))
            let meta = BackendSessionMeta(id: "fixture-live", input: input,
                spawn: BackendSpawnSpec(provider: "claude", command: "/fixture/never-run", args: [], path: "/usr/bin:/bin"))
            try await r.adapter.bind(launch, session: meta)

            do { _ = try await r.rpc.invoke("profiles:delete", args: [.string(account.id)], context: BackendF4Runtime.context); XCTFail("A running account must stay") }
            catch { XCTAssertTrue(error.localizedDescription.contains("This account is in use by “\(meta.title)”"), error.localizedDescription) }
            let kept = try await r.profiles.find(account.id), held = await r.vault.has(account.id)
            XCTAssertNotNil(kept); XCTAssertTrue(held)
            let renamed = await BackendAccountRPC.use(account.id, accounts: r.adapter, title: { _ in "Fix login" })
            XCTAssertEqual(renamed, BackendAccountUse(sessions: ["Fix login"]))

            // The tab finished; its helpers may still be closing, but the account is no longer in use.
            await r.adapter.agentEnded(sessionID: meta.id)
            let inUse = await r.adapter.apiProfileInUse(account.id)
            XCTAssertFalse(inUse)
            let removed = try await r.rpc.invoke("profiles:delete", args: [.string(account.id)], context: BackendF4Runtime.context)
            XCTAssertEqual(removed["removed"].bool, true)
            await r.adapter.exited(sessionID: meta.id)
        } catch { await r.dispose(removeRoot: true); throw error }
        await r.dispose(removeRoot: true)
    }

    // 25 Dec: a session switched onto the account while it ran counts as using it.
    func testRemoveIsRefusedWhenARunningSessionWasSwitchedOntoTheAccount() async throws {
        let r = try await BackendF4Runtime.wire()
        do {
            let first = try await r.create("first@example.com"), second = try await r.create("second@example.com")
            _ = await r.put(first.id, BackendF4ClaudeLogin("fixture-first")); _ = await r.put(second.id, BackendF4ClaudeLogin("fixture-second"))
            var input = BackendCreateSessionInput(cwd: r.root.path, provider: "claude")
            input.profileId = first.id
            let launch = try await r.adapter.resolve(input, provider: BackendProviderSpec(id: "claude", command: "/fixture/never-run", args: [], resumeArgs: []),
                loginPath: "/usr/bin:/bin", context: BackendLaunchContext(isAppComposed: false))
            let meta = BackendSessionMeta(id: "fixture-switched", input: input,
                spawn: BackendSpawnSpec(provider: "claude", command: "/fixture/never-run", args: [], path: "/usr/bin:/bin"))
            try await r.adapter.bind(launch, session: meta)
            let before = await r.adapter.apiProfileInUse(second.id)
            XCTAssertFalse(before)
            let switched = try await r.adapter.retargetSeat(sessionID: meta.id, accountID: second.id)
            XCTAssertTrue(switched)
            do { _ = try await r.rpc.invoke("profiles:delete", args: [.string(second.id)], context: BackendF4Runtime.context); XCTFail("The account in use must stay") }
            catch { XCTAssertTrue(error.localizedDescription.contains("This account is in use by"), error.localizedDescription) }
            await r.adapter.exited(sessionID: meta.id)
            let removed = try await r.rpc.invoke("profiles:delete", args: [.string(second.id)], context: BackendF4Runtime.context)
            XCTAssertEqual(removed["removed"].bool, true)
        } catch { await r.dispose(removeRoot: true); throw error }
        await r.dispose(removeRoot: true)
    }

    // 25 Dec: one account's file trouble never stops the others, nor a session that has started.
    func testOneAccountsFileTroubleStopsNeitherTheStartNorALaunch() async throws {
        let r = try await BackendF4Runtime.wire()
        let file = r.configuration.dataDirectory.appendingPathComponent("profiles.json")
        let unlock = { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        do {
            let broken = try await r.create("broken@example.com", provider: "codex")
            _ = await r.put(broken.id, "{\"tokens\":{\"access_token\":\"fixture\"}}", provider: "codex", slot: "file:auth.json")
            // A file where the account's folder belongs: nothing can be written into it.
            try FileManager.default.removeItem(atPath: broken.configDir)
            try Data("x".utf8).write(to: URL(fileURLWithPath: broken.configDir))
            try await r.adapter.prepareExistingAccounts()

            let account = try await r.create("work@example.com")
            _ = await r.put(account.id, BackendF4ClaudeLogin("fixture-work"))
            var input = BackendCreateSessionInput(cwd: r.root.path, provider: "claude")
            input.profileId = account.id
            let launch = try await r.adapter.resolve(input, provider: BackendProviderSpec(id: "claude", command: "/fixture/never-run", args: [], resumeArgs: []),
                loginPath: "/usr/bin:/bin", context: BackendLaunchContext(isAppComposed: true))
            let meta = BackendSessionMeta(id: "fixture-note", input: input,
                spawn: BackendSpawnSpec(provider: "claude", command: "/fixture/never-run", args: [], path: "/usr/bin:/bin"))
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
            try await r.adapter.bind(launch, session: meta)
            unlock()
            let inUse = await r.adapter.apiProfileInUse(account.id)
            XCTAssertTrue(inUse)
            await r.adapter.exited(sessionID: meta.id)
        } catch { unlock(); await r.dispose(removeRoot: true); throw error }
        await r.dispose(removeRoot: true)
    }
}
