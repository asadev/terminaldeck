import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor final class DeployBoardPersistenceTests: XCTestCase {
    func testNearbyChangesShareBackgroundSaveAndLatestLedgerWins() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/part53-test-scratch/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = DeployBoard()
        board.configure(dataRoot: root)
        for index in 0..<15 { board.change { $0.imports.append("run-\(index)") } }
        XCTAssertEqual(board.ledger.imports.count, 15)
        XCTAssertEqual(board.saveCount, 0)
        await board.waitForSave()
        XCTAssertEqual(board.saveCount, 1)
        let file = root.appendingPathComponent(DeployLedgerFile.name)
        XCTAssertEqual(DeployLedgerFile.load(file).ledger, board.ledger)
        board.change { $0.imports.append("last") }
        await board.waitForSave()
        XCTAssertEqual(board.saveCount, 2)
        XCTAssertEqual(DeployLedgerFile.load(file).ledger.imports.last, "last")
    }

    func testArrivingHistoryWaitsForPendingSaveAndRefreshesLiveBoard() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("deploy-board-cloud-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = DeployBoard(); board.configure(dataRoot: root)
        board.change { $0.imports.append("local-pending") }
        let incoming = DeployLedger(imports: ["other-mac"])
        let outcome = try await board.cloudHistoryApply(DeployCloudHistory.encode(incoming))
        XCTAssertEqual(outcome, .applied)
        XCTAssertEqual(Set(board.ledger.imports), ["local-pending", "other-mac"])
        let saved = DeployLedgerFile.load(root.appendingPathComponent(DeployLedgerFile.name)).ledger
        XCTAssertEqual(saved, board.ledger)
        let bytes = try await board.cloudHistoryBytes()
        XCTAssertEqual(try DeployCloudHistory.decode(bytes), DeployCloudHistory.portable(saved))
    }

    /// C21: a lagging snapshot this Mac already holds (or holds newer) is not a conflict copy.
    func testOlderSnapshotAlreadyHereIsNotAConflict() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("deploy-board-ahead-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = DeployBoard(); board.configure(dataRoot: root)
        let older = DeployRun(id: "run-1", projectID: "deck", source: "reported", by: .init(kind: "agent", name: "Release"),
            state: .running, startedAt: 100, updatedAt: 100)
        var newer = older; newer.updatedAt = 200; newer.result = "Step two"
        board.change { $0.runs = [newer] }
        await board.waitForSave()
        let lagging = try DeployCloudHistory.encode(DeployLedger(runs: [older]))
        let outcome = try await board.cloudHistoryApply(lagging)
        XCTAssertEqual(outcome, .alreadyPresent)
        XCTAssertEqual(board.ledger.runs.first?.result, "Step two")
        var concurrent = newer; concurrent.result = "Other Mac at the same moment"
        let clash = try await board.cloudHistoryApply(DeployCloudHistory.encode(DeployLedger(runs: [concurrent])))
        XCTAssertEqual(clash, .keptBoth)
    }

    func testExpiredWriterCannotPlaceHistory() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("deploy-board-expired-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = DeployBoard(); board.configure(dataRoot: root)
        let incoming = try DeployCloudHistory.encode(DeployLedger(imports: ["other-mac"]))
        do {
            _ = try await board.cloudHistoryApply(incoming, requiringWriter: { throw CancellationError() })
            XCTFail("A signed-out account cannot write")
        } catch is CancellationError {}
        XCTAssertTrue(board.ledger.imports.isEmpty)
    }
}
