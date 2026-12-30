import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Two isolated Mac-shaped disks, real time, the production sealed-piece owner,
/// and the production history placement. No network or installed app is used.
final class CloudDeployHistoryTests: XCTestCase, @unchecked Sendable {
    private actor Disk {
        let file: URL
        init(_ root: URL, ledger: DeployLedger = DeployLedger()) throws {
            file = root.appendingPathComponent(DeployLedgerFile.name)
            try DeployLedgerFile.save(ledger, to: file)
        }
        func read() throws -> Data { try DeployCloudHistory.encode(DeployLedgerFile.load(file).ledger) }
        func apply(_ bytes: Data) throws -> CloudApplyStatus {
            let local = DeployLedgerFile.load(file).ledger
            let next = DeployCloudHistory.merging(try DeployCloudHistory.decode(bytes), into: local)
            guard next != local else { return .alreadyPresent }
            try DeployLedgerFile.save(next, to: file)
            return .applied
        }
        func ledger() -> DeployLedger { DeployLedgerFile.load(file).ledger }
    }
    private func run(_ id: String = "run-a", updated: Double = Date().timeIntervalSince1970) -> DeployRun {
        .init(id: id, projectID: "project-a", title: "Released build", source: "reported",
            by: .init(kind: "agent", name: "Release agent", sessionID: "source-only-session"),
            origin: .init(kind: "session", name: "Project conversation", sessionID: "source-only-session", at: updated),
            state: .done, result: "Checks passed", startedAt: updated - 2, updatedAt: updated, endedAt: updated,
            steps: [.init(id: "test", name: "Tests", tool: "swift test", state: .done, log: String(repeating: "fixture log ", count: 4000), passed: 7, failed: 0)])
    }
    private func store(_ root: URL, disk: Disk) -> BackendCloudDeployHistoryStore {
        .init(stateRoot: root.appendingPathComponent("sealed"), read: { try await disk.read() }, apply: { try await disk.apply($0) })
    }
    func testRealClockSecondMacPlacementRestartAndIdleCapture() async throws {
        let start = ContinuousClock.now
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("cloud-deploy-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = DeployLedger(runs: [run()], imports: ["route:project-a"])
        let diskA = try Disk(root.appendingPathComponent("MacA/Data"), ledger: original)
        let diskB = try Disk(root.appendingPathComponent("MacB/Data"))
        let a = store(root.appendingPathComponent("MacA"), disk: diskA)
        var b = store(root.appendingPathComponent("MacB"), disk: diskB)
        let keysA = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let keysB = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
        await a.use(keys: keysA); await b.use(keys: keysB)
        let records = try await a.capture()
        XCTAssertGreaterThan(records.count, 1)
        let first = try XCTUnwrap(records.last)
        _ = try await b.merge(first)
        b = store(root.appendingPathComponent("MacB"), disk: diskB)
        await b.use(keys: keysB)
        for record in records.dropLast().reversed() { _ = try await b.merge(record) }
        let arrived = await diskB.ledger()
        XCTAssertEqual(DeployCloudHistory.portable(arrived), DeployCloudHistory.portable(original))
        XCTAssertNil(arrived.runs.first?.by.sessionID)
        XCTAssertNil(arrived.runs.first?.origin?.sessionID)
        for record in records { let verified = try await b.verify(record, outcome: .applied); XCTAssertTrue(verified) }
        let idle = try await a.capture()
        XCTAssertEqual(idle, records, "An idle capture produces no changed piece")
        print("Deployment history live-shape: pieces=\(records.count), placement=\(start.duration(to: ContinuousClock.now)), idleChanged=0")
    }
    func testNewerLocalRunSurvivesAndOtherHistoryStillArrives() throws {
        let now = Date().timeIntervalSince1970
        let local = DeployLedger(runs: [run(updated: now)], imports: ["local"])
        var older = run(updated: now - 10); older.result = "Older result"
        let incoming = DeployLedger(runs: [older, run("run-b", updated: now - 5)], imports: ["remote"])
        let result = DeployCloudHistory.merging(incoming, into: local)
        XCTAssertEqual(result.runs.first { $0.id == "run-a" }?.result, "Checks passed")
        XCTAssertEqual(result.runs.count, 2)
        XCTAssertEqual(Set(result.imports), ["local", "remote"])
        XCTAssertTrue(DeployCloudHistory.contains(DeployCloudHistory.portable(incoming), in: result))
    }
    func testMalformedHistoryIsRejected() throws {
        let duplicate = DeployLedger(runs: [run(), run()])
        XCTAssertThrowsError(try DeployCloudHistory.decode(DeployCloudHistory.encode(duplicate)))
    }
}
