import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 27 Dec: the real lifecycle owner over real terminals and the real saved-launch ledger. An ended session's tab goes
/// on in a new session, and a new session that does not come up leaves the ended one with its tab.
final class EndedSessionTakeOverTests: XCTestCase, @unchecked Sendable {
    private struct Providers: BackendProviderLaunchResolver {
        let command: BackendF4Box<String>
        let readiness: BackendLaunchReadiness = .ready
        func loginPath() async throws -> String { "/usr/bin:/bin" }
        func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
            .init(id: "shell", command: "/bin/sh", args: ["-c", command.value], resumeArgs: [])
        }
    }
    private struct Confinement: BackendConfinementLaunchResolver {
        let readiness: BackendLaunchReadiness = .ready
        func resolve(command: String, args: [String], input: BackendCreateSessionInput,
            account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch { .init(command: command, args: args) }
    }
    private struct Instructions: BackendInstructionLaunchResolver {
        let readiness: BackendLaunchReadiness = .ready
        func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, context: BackendLaunchContext) async throws -> [String] { [] }
    }
    private struct ProjectTools: BackendProjectMCPSource {
        let readiness: BackendLaunchReadiness = .ready
        func resolve(cwd: String, provider: String, loginPath: String) async throws -> BackendProjectMCPDefinition? { nil }
    }
    private struct World {
        let lifecycle: BackendSessionLifecycleCoordinator, manager: BackendPTYManager, runtime: BackendF4Runtime
        let command: BackendF4Box<String>, replaced: BackendF4Box<[String]>, ends: AsyncStream<(String, Int)>
        /// An open tab whose program was ended by SIGTERM, as the wide pkill did.
        func endedTab() async throws -> (old: BackendSessionMeta, saved: BackendSessionSaved, code: Int) {
            let input = BackendCreateSessionInput(cwd: runtime.root.path, provider: "shell")
            let old = try await lifecycle.create(input, context: .init(rememberTab: true), holdOnFailure: false, announce: true, named: "Desk App")
            let pid = try XCTUnwrap(manager.pidOf(old.id))
            XCTAssertEqual(Darwin.kill(pid, SIGTERM), 0) // this test's own process, by its pid
            for await (id, code) in ends where id == old.id {
                try await runtime.state.ledgerNoteEnd(id, code: code)
                return (old, try BackendSessionSaved(try await runtime.state.ledgerGet(id)), code)
            }
            throw BackendSessionFailure.missingSession
        }
    }
    private func withWorld(_ body: (World) async throws -> Void) async throws {
        let runtime = try await BackendF4Runtime.wire()
        let (ends, input) = AsyncStream<(String, Int)>.makeStream()
        let manager = BackendPTYManager(inheritedEnvironment: [:]) { event in if case .exit(let id, let code) = event { input.yield((id, code)) } }
        // The empty prompt an AI shows when it is ready.
        let command = BackendF4Box("echo '>'; exec cat >/dev/null"), replaced = BackendF4Box<[String]>([])
        do {
            let ledger = try await BackendNativeLedger.activate(store: runtime.state), providers = Providers(command: command)
            let launcher = BackendSessionLauncher(manager: manager, dependencies: try .init(providers: providers,
                accounts: runtime.adapter, confinement: Confinement(), instructions: Instructions(), ledger: ledger))
            let endpoint = BackendTestMCPEndpoint(readiness: .ready, description: { nil }, catalogue: { [] },
                register: { _, _ in throw BackendAccountFailure("No tools in this test") }, bind: { _, _, _ in }, revoke: { _ in })
            let launch = try BackendCoordinatedSessionLaunch(launcher: launcher, providers: providers,
                sessionTools: try .init(endpoint: endpoint, userData: runtime.configuration.dataDirectory),
                projectTools: try .init(source: ProjectTools(), userData: runtime.configuration.dataDirectory, inheritedEnvironment: [:]),
                reach: BackendBrowserToolReachAdapter(readiness: .ready, reachesDeviceWindows: { _ in false }, hostHoldsWindows: { false }))
            let lifecycle = try BackendSessionLifecycleCoordinator(manager: manager, launch: launch, accounts: runtime.adapter,
                attribution: BackendAccountAttribution(configuration: runtime.configuration, profiles: await runtime.profiles),
                ledger: ledger, store: runtime.state, cleanup: .init(readiness: .ready, release: { _ in }),
                emit: { event in
                    // The windows swap the session in its tab while the ended one is still listed.
                    if case .replaced(let old, let next, _) = event {
                        replaced.update { $0 = [old, next.id, manager.list().contains { $0.id == old } ? "still listed" : "already gone"] }
                    }
                })
            try await body(World(lifecycle: lifecycle, manager: manager, runtime: runtime, command: command, replaced: replaced, ends: ends))
            manager.killAll(); _ = await manager.drain()
            await runtime.dispose(removeRoot: true)
        } catch {
            manager.killAll(); _ = await manager.drain()
            await runtime.dispose(removeRoot: true); throw error
        }
    }

    func testTheNewSessionTakesTheTabTheNameAndTheRecord() async throws {
        try await withWorld { world in
            let ended = try await world.endedTab()
            XCTAssertEqual(ended.code, 143)
            let born = try await world.lifecycle.takeOver(ended.old.id, saved: ended.saved,
                input: ended.saved.input(resume: false, replaces: ended.old.id), context: .init(rememberTab: true))
            XCTAssertEqual(born.tabKey, ended.old.tabKey); XCTAssertEqual(born.title, "Desk App")
            XCTAssertEqual(world.replaced.value, [ended.old.id, born.id, "still listed"])
            XCTAssertEqual(world.manager.list().map(\.id), [born.id])
            let row = try await world.runtime.state.ledgerGet(born.id), old = try await world.runtime.state.ledgerGet(ended.old.id)
            XCTAssertEqual(row["title"].string, "Desk App"); XCTAssertTrue(old.isNullish)
            let run = try await world.runtime.state.ledgerRun(born.id)
            XCTAssertEqual(run?.state, .running)
        }
    }

    func testASessionThatDoesNotComeUpLeavesTheEndedOneWithItsTab() async throws {
        try await withWorld { world in
            let ended = try await world.endedTab()
            world.command.value = "echo no such conversation; exit 1"
            do {
                _ = try await world.lifecycle.takeOver(ended.old.id, saved: ended.saved,
                    input: ended.saved.input(resume: false, replaces: ended.old.id), context: .init(rememberTab: true))
                XCTFail("A session that ended while starting took the tab")
            } catch { XCTAssertTrue(error.localizedDescription.contains("ended again while it was starting"), error.localizedDescription) }
            XCTAssertEqual(world.replaced.value, [])
            XCTAssertEqual(world.manager.list().map(\.id), [ended.old.id])
            let row = try await world.runtime.state.ledgerGet(ended.old.id), run = try await world.runtime.state.ledgerRun(ended.old.id)
            XCTAssertEqual(row["tabKey"].string, ended.old.tabKey)
            XCTAssertEqual(run?.state, .ended); XCTAssertEqual(run?.code, 143)
        }
    }

    func testClosingTheEndedTabWhileItStartsAgainStopsTheNewSession() async throws {
        try await withWorld { world in
            let ended = try await world.endedTab()
            try await world.lifecycle.close(sessionID: ended.old.id)
            do {
                _ = try await world.lifecycle.takeOver(ended.old.id, saved: ended.saved,
                    input: ended.saved.input(resume: false, replaces: ended.old.id), context: .init(rememberTab: true))
                XCTFail("A closed tab came back")
            } catch {}
            XCTAssertTrue(world.manager.list().isEmpty)
        }
    }
}
