import Foundation
import Testing
@testable import TerminalDeckBackend

/// 25 Dec: a switch never moves a chat history that is in use, and a move that stops half way is put back.
@Suite("S25 M5: chat histories at a switch")
struct S25M5SwitchHistoryTests {
    private final class Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("s25-m5-" + UUID().uuidString)
        var system: URL { root.appendingPathComponent("home/.claude") }
        var managed: URL { root.appendingPathComponent("accounts") }
        init() throws { try FileManager.default.createDirectory(at: system.appendingPathComponent("projects"), withIntermediateDirectories: true) }
        deinit {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: system.appendingPathComponent("projects/-w-shut").path)
            try? FileManager.default.removeItem(at: root)
        }
        var service: BackendAppSharedProjects { BackendAppSharedProjects(systemConfig: system, managedRoot: managed, writable: true, changed: {}) }
        func account(_ id: String, folders: [String], age: TimeInterval = 0) throws -> BackendAccountProfile {
            let config = managed.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            for folder in folders {
                let file = config.appendingPathComponent("projects").appendingPathComponent(folder).appendingPathComponent(id + ".jsonl")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{\"type\":\"user\"}\n".utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
            }
            return S5SwitchFixture.profile(id, name: id, configDir: config.path)
        }
    }

    @Test func aMoveThatStopsHalfWayIsPutBack() async throws {
        let rig = try Rig(), home = try rig.account("home", folders: ["-w-a", "-w-b", "-w-shut", "-w-z"])
        // One folder of the shared history takes nothing: the move stops there.
        let shut = rig.system.appendingPathComponent("projects/-w-shut")
        try FileManager.default.createDirectory(at: shut, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: shut.path)
        await #expect(throws: (any Error).self) { try await rig.service.share(home) }
        for folder in ["-w-a", "-w-b", "-w-shut", "-w-z"] {
            #expect(FileManager.default.fileExists(atPath: home.configDir + "/projects/" + folder + "/home.jsonl"), "\(folder)")
        }
        #expect(await rig.service.state(home).link == "separate")
    }
    @Test func aHistoryInUseOrJustWrittenIsNotMoved() async throws {
        let rig = try Rig(), history = BackendSessionSwitchSharedHistory.projects(rig.service)
        let own = try rig.account("own", folders: ["-w-a"], age: 3_600), fresh = try rig.account("fresh", folders: ["-w-a"])
        let old = try rig.account("old", folders: ["-w-a"], age: 3_600), empty = try rig.account("empty", folders: [])
        #expect(await history.isBusy(source: own, target: empty, using: []), "the switched session writes in its own history")
        #expect(await history.isBusy(source: empty, target: fresh, using: []))
        #expect(await history.isBusy(source: empty, target: old, using: ["old"]))
        #expect(!(await history.isBusy(source: empty, target: old, using: [])))
        #expect(!(await history.isBusy(source: empty, target: empty, using: ["empty"])))
    }
}
