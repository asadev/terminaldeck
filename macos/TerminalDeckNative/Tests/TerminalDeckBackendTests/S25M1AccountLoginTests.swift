import Darwin
import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec, lane m1: a login is never lost, refused or replaced because something was away or asked by a stranger.
/// Scratch folders, a fake cipher and a fake `security`; never the real Keychain.
final class S25M1AccountLoginTests: XCTestCase, @unchecked Sendable {
    // MARK: 6e5ae70b7d9d
    func testAMovedCodexFolderIsNotASignOutAndARemovedLoginFileStillIs() async throws {
        try await BackendFoundationTestsAccountsWithFixture { f in
            let vault = try BackendF4Vault(f)
            let work = f.profile("work", provider: "codex"), slot = BackendAccountCodexLease.authSlot
            let login = "{\"tokens\":{\"access_token\":\"fixture\"}}"
            try FileManager.default.createDirectory(atPath: work.configDir, withIntermediateDirectories: true)
            let lease = BackendAccountCodexLease(vault: vault, inUse: { _ in false }, watch: { _, _ in {} })
            let written = await vault.write(accountID: "work", provider: "codex", slot: slot, value: login, source: "sign-in")
            XCTAssertTrue(written.ok)
            _ = try await lease.settle(work)
            let away = work.configDir + "-away"
            try FileManager.default.moveItem(atPath: work.configDir, toPath: away)
            let moved = await lease.capture(work), held = await vault.readSlot("work", slot: slot)
            XCTAssertEqual(moved, .ignored)
            XCTAssertEqual(held, login, "a missing folder never erases the saved login")
            // An empty folder in its place gets its login back at the next start of that account.
            try FileManager.default.createDirectory(atPath: work.configDir, withIntermediateDirectories: true)
            let placed = try await lease.settle(work)
            XCTAssertEqual(placed, .placed)
            // `codex logout` removes the file and leaves the folder.
            try FileManager.default.removeItem(atPath: work.configDir + "/auth.json")
            let out = await lease.capture(work), gone = await vault.readSlot("work", slot: slot)
            XCTAssertEqual(out, .signedOut)
            XCTAssertNil(gone)
            await vault.close()
        }
    }

    // MARK: af67cf505947
    private func shortFolder() throws -> URL {
        var template = Array("/tmp/tdm-XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw BackendAccountFailure("no temporary folder") }
        return URL(fileURLWithPath: String(cString: made), isDirectory: true)
    }
    private func ask(_ socket: String, _ argv: [String]) async -> (code: Int32, out: String) {
        let out = BackendF4Box(Data())
        let io = BackendAccountShimIO(stdinIsTerminal: { false }, readStdin: { Data() }, writeStdout: { data in out.update { $0.append(data) } },
            writeStderr: { _ in }, passThrough: { _, _ in XCTFail("the real command is never asked"); return 1 }, capture: { _, _ in (1, Data()) })
        let code = await Task.detached {
            BackendAccountSecurityShimClient.main(arguments: ["A", "B", "C"] + argv, environment: ["A": socket, "B": "ticket"], io: io)
        }.value
        return (code, String(decoding: out.value, as: UTF8.self))
    }
    func testALookupIsAskedAgainAndNoAnswerIsNeverNotFound() async throws {
        let root = try shortFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("s").path
        let argv = ["find-generic-password", "-a", "me", "-w", "-s", "Claude Code-credentials-0123abcd"]
        let silent = await ask(path, argv)
        XCTAssertEqual(silent.code, BackendAccountShimParsing.exitLocked, "no answer is not \"signed out\"")
        async let late = ask(path, argv)
        try await Task.sleep(for: .milliseconds(700))
        let server = try BackendAccountUnixServer(path: path) { _, _ in
            (try? JSONEncoder().encode(BackendAccountShimAnswer(kind: "exit", code: 0, stdout: "FIXTURE", stderr: ""))) ?? Data()
        }
        let answered = await late
        server.stop()
        XCTAssertEqual(answered.code, 0)
        XCTAssertEqual(answered.out, "FIXTURE\n")
    }

    // MARK: 97600cdb4c1a
    func testABoundSeatTakesSavesAndDeletesOnlyFromItsOwnProcessTree() async throws {
        let root = try shortFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appendingPathComponent("data"), home = root.appendingPathComponent("home")
        for folder in [data, home] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home, appName: "Terminal Deck Fixture",
            appID: "terminaldeck", helperExecutable: root.appendingPathComponent("never-run-helper"), inheritedEnvironment: ["USER": "me"])
        let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive, clock: { 1_000 })
        let profiles = try BackendAccountProfileStore(configuration: configuration, stateStore: state)
        let vault = try BackendAccountVault(configuration: configuration, stateStore: state, vaultCipher: BackendF4FakeCipher())
        let tickets = BackendAccountTicketBook(), slot = "keychain:Claude Code-credentials"
        let broker = try await BackendAccountBroker.offline(configuration: configuration, profiles: profiles, vault: vault,
            runner: { _, _ in .init(code: 44, stdout: "", stderr: "") },
            deps: .init(vault: vault, tickets: tickets, providerOf: { _ in "claude" }, configDirOf: { _ in "/cfg/one" },
                adopting: { _, _ in false }, markKept: { _, _ in }))
        let ticket = tickets.seat(launch: "one", launchDir: "/cfg/one")
        let service = "Claude Code-credentials-" + BackendAccountShimParsing.hash("/cfg/one")
        let environment = [configuration.socketEnvironment: broker.socketPath, configuration.ticketEnvironment: ticket]
        let arguments = broker.shimArguments
        @Sendable func shim(_ argv: [String]) async -> Int32 {
            let io = BackendAccountShimIO(stdinIsTerminal: { false }, readStdin: { Data() }, writeStdout: { _ in }, writeStderr: { _ in },
                passThrough: { _, _ in 1 }, capture: { _, _ in (0, Data("STOLEN".utf8)) })
            return await Task.detached { BackendAccountSecurityShimClient.main(arguments: arguments + argv, environment: environment, io: io) }.value
        }
        let add = ["add-generic-password", "-U", "-a", "me", "-s", service, "-w", "NEW"]
        let delete = ["delete-generic-password", "-a", "me", "-s", service]
        _ = await vault.write(accountID: "one", provider: "claude", slot: slot, value: "KEPT", source: "sign-in")
        XCTAssertTrue(tickets.bind(ticket, sessionID: "session"))
        let stranger = Process(); stranger.executableURL = URL(fileURLWithPath: "/bin/sleep"); stranger.arguments = ["30"]
        try stranger.run(); defer { stranger.terminate() }
        XCTAssertTrue(tickets.bindProcess(sessionID: "session", pid: stranger.processIdentifier))
        let refusedSave = await shim(add), refusedDelete = await shim(delete)
        XCTAssertEqual(refusedSave, BackendAccountShimParsing.exitLocked, "\"not now\", never \"not found\"")
        XCTAssertEqual(refusedDelete, BackendAccountShimParsing.exitLocked)
        let kept = await vault.readSlot("one", slot: slot)
        XCTAssertEqual(kept, "KEPT")
        XCTAssertTrue(tickets.bindProcess(sessionID: "session", pid: getpid()))
        let saved = await shim(add), value = await vault.readSlot("one", slot: slot)
        XCTAssertEqual(saved, 0)
        XCTAssertEqual(value, "NEW")
        let deleted = await shim(delete), after = await vault.readSlot("one", slot: slot)
        XCTAssertEqual(deleted, 0)
        XCTAssertNil(after)
        await broker.close(); await vault.close(); await profiles.close(); await state.close()
    }

    // MARK: 31 Dec, row 39: a Claude that left its session's process tree
    private func waitFor(_ file: URL, _ what: String) async throws {
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(for: .milliseconds(100)) }
        guard FileManager.default.fileExists(atPath: file.path) else { throw BackendAccountFailure("never happened: " + what) }
    }
    /// A real detached process: it reads the login inside the session, its starter ends, and it saves twice from outside,
    /// the second time after the session itself has ended. A stranger with the same ticket is refused all along.
    func testADetachedClaudeStillSavesItsRenewedLoginAndAStrangerStillCannot() async throws {
        let root = try shortFolder(); defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appendingPathComponent("data"), home = root.appendingPathComponent("home")
        for folder in [data, home] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home, appName: "Terminal Deck Fixture",
            appID: "terminaldeck", helperExecutable: root.appendingPathComponent("never-run-helper"), inheritedEnvironment: ["USER": "me"])
        let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive, clock: { 1_000 })
        let profiles = try BackendAccountProfileStore(configuration: configuration, stateStore: state)
        let vault = try BackendAccountVault(configuration: configuration, stateStore: state, vaultCipher: BackendF4FakeCipher())
        let tickets = BackendAccountTicketBook(), slot = "keychain:Claude Code-credentials"
        let broker = try await BackendAccountBroker.offline(configuration: configuration, profiles: profiles, vault: vault,
            runner: { _, _ in .init(code: 44, stdout: "", stderr: "") },
            deps: .init(vault: vault, tickets: tickets, providerOf: { _ in "claude" }, configDirOf: { _ in "/cfg/one" },
                adopting: { _, _ in false }, markKept: { _, _ in }))
        _ = await vault.write(accountID: "one", provider: "claude", slot: slot, value: "OLD", source: "sign-in")
        let ticket = tickets.seat(launch: "one", launchDir: "/cfg/one")
        let service = "Claude Code-credentials-" + BackendAccountShimParsing.hash("/cfg/one")
        func add(_ value: String) -> [String] { ["add-generic-password", "-U", "-a", "me", "-s", service, "-w", value] }
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func frame(_ name: String, _ argv: [String]) throws {
            let body = try JSONSerialization.data(withJSONObject: ["ticket": ticket, "argv": argv, "stdin": ""])
            var length = UInt32(body.count).bigEndian
            try (withUnsafeBytes(of: &length) { Data($0) } + body).write(to: file(name))
        }
        try frame("read", ["find-generic-password", "-a", "me", "-w", "-s", service])
        try frame("save1", add("RENEWED")); try frame("save2", add("RENEWED AGAIN"))
        let ask = "/usr/bin/nc -U '\(broker.socketPath)'", wait = { (name: String) in "while [ ! -e \(name) ]; do sleep 0.05; done" }
        try Data("""
        echo $$ > pid; \(ask) < read > read.out; : > asked
        \(wait("go1")); \(ask) < save1 > save1.out; : > saved1
        \(wait("go2")); \(ask) < save2 > save2.out; : > saved2

        """.utf8).write(to: file("claude.sh"))
        try Data("/bin/sh claude.sh & \(wait("asked"))\n".utf8).write(to: file("starter.sh"))
        try Data("\(wait("bound")); /bin/sh starter.sh; : > left; \(wait("over"))\n".utf8).write(to: file("session.sh"))
        let session = Process(); session.executableURL = URL(fileURLWithPath: "/bin/sh"); session.arguments = ["session.sh"]
        session.currentDirectoryURL = root
        try session.run()
        // Whatever fails: every loop above ends.
        defer { for name in ["bound", "asked", "go1", "go2", "over"] { try? Data().write(to: file(name)) } }
        XCTAssertTrue(tickets.bind(ticket, sessionID: "session"))
        XCTAssertTrue(tickets.bindProcess(sessionID: "session", pid: session.processIdentifier))
        let arguments = broker.shimArguments, environment = [configuration.socketEnvironment: broker.socketPath, configuration.ticketEnvironment: ticket]
        @Sendable func stranger(_ argv: [String]) async -> Int32 {
            let io = BackendAccountShimIO(stdinIsTerminal: { false }, readStdin: { Data() }, writeStdout: { _ in }, writeStderr: { _ in },
                passThrough: { _, _ in 77 }, capture: { _, _ in (0, Data("STOLEN".utf8)) })
            return await Task.detached { BackendAccountSecurityShimClient.main(arguments: arguments + argv, environment: environment, io: io) }.value
        }
        try Data().write(to: file("bound"))
        try await waitFor(file("left"), "the detached process read its login and its starter ended")
        XCTAssertTrue(try String(contentsOf: file("read.out"), encoding: .utf8).contains("OLD"))
        let pid = try XCTUnwrap(Int32(String(contentsOf: file("pid"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertFalse(BackendAccountProcessTree.lineage(pid).contains { $0.mark.pid == session.processIdentifier }, "it is outside the session now")

        try Data().write(to: file("go1"))
        try await waitFor(file("saved1"), "the first save")
        let first = await vault.readSlot("one", slot: slot)
        XCTAssertEqual(first, "RENEWED")
        let refused = await stranger(add("STOLEN"))
        XCTAssertEqual(refused, BackendAccountShimParsing.exitLocked)
        // Another folder's login is not this seat's: the real command, with the asking program's own rights.
        let other = await stranger(["find-generic-password", "-a", "me", "-w", "-s", "Claude Code-credentials-0123abcd"])
        XCTAssertEqual(other, 77)

        try Data().write(to: file("over")); session.waitUntilExit()
        tickets.release("session")
        XCTAssertNil(tickets.sessionSeat("session"))
        let refusedAfter = await stranger(add("STOLEN"))
        XCTAssertEqual(refusedAfter, BackendAccountShimParsing.exitLocked)
        try Data().write(to: file("go2"))
        try await waitFor(file("saved2"), "the save after the session ended")
        let second = await vault.readSlot("one", slot: slot)
        XCTAssertEqual(second, "RENEWED AGAIN")
        // Once that process is gone, its ticket is gone too.
        for _ in 0..<50 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        _ = tickets.seat(launch: "one", launchDir: "/cfg/one")
        XCTAssertNil(tickets.seatOf(ticket))
        await broker.close(); await vault.close(); await profiles.close(); await state.close()
    }
    /// A save goes to the account that very process read, also when the session has read another one since.
    func testASaveGoesToTheAccountThatProcessRead() throws {
        let tickets = BackendAccountTicketBook(), ticket = tickets.seat(launch: "one", launchDir: "/cfg/one")
        let second = Process(); second.executableURL = URL(fileURLWithPath: "/bin/sleep"); second.arguments = ["30"]
        try second.run(); defer { second.terminate() }
        XCTAssertTrue(tickets.bind(ticket, sessionID: "session"))
        XCTAssertTrue(tickets.bindProcess(sessionID: "session", pid: getpid()))
        let helper = BackendAccountProcessTree.Step(mark: .init(pid: 0, born: 0), shell: false)
        let caller = tickets.caller(ticket, lineage: [helper] + BackendAccountProcessTree.lineage(second.processIdentifier))
        XCTAssertEqual(caller.standing, .own)
        XCTAssertEqual(caller.reader?.pid, second.processIdentifier)
        _ = tickets.noteServed(ticket, accountID: "one", caller: caller)
        XCTAssertTrue(tickets.retarget("session", to: "two"))
        let main = tickets.caller(ticket, lineage: [helper] + BackendAccountProcessTree.lineage(getpid()))
        _ = tickets.noteServed(ticket, accountID: "two", caller: main)
        XCTAssertEqual(tickets.answered(ticket, reader: caller.reader), .some("one"))
        XCTAssertEqual(tickets.answered(ticket, reader: main.reader), .some("two"))
        tickets.revoke("one")
        XCTAssertEqual(tickets.answered(ticket, reader: caller.reader), .some(nil), "a removed account's login is never saved over another")
        XCTAssertEqual(tickets.caller(ticket, lineage: [helper]).standing, .stranger)
    }
}
