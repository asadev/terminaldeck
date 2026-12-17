import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class MemoryCloudIdleChecksTests: XCTestCase, @unchecked Sendable {
    func testLeanProjectsListsOnceAndSeesFolderCreationRemovalAndReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let cache = DeckMemoryLeanProjectsCache(memoryRoot: root)
        XCTAssertEqual(cache.read(), [])
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("first"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent(".hidden"), withIntermediateDirectories: true)
        try Data().write(to: projects.appendingPathComponent("file"))
        XCTAssertEqual(cache.read(), ["first"])
        let scans = cache.scans
        for _ in 0..<1_000 { XCTAssertEqual(cache.read(), ["first"]) }
        XCTAssertEqual(cache.scans, scans)
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("second"), withIntermediateDirectories: true)
        XCTAssertEqual(cache.read(), ["first", "second"])
        try FileManager.default.removeItem(at: projects.appendingPathComponent("first"))
        try Data().write(to: projects.appendingPathComponent("first"))
        XCTAssertEqual(cache.read(), ["second"])
        let target = root.appendingPathComponent("external")
        try FileManager.default.createSymbolicLink(at: projects.appendingPathComponent("linked"), withDestinationURL: target)
        XCTAssertEqual(cache.read(), ["second"])
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertEqual(cache.read(), ["second", "linked"])
        try FileManager.default.removeItem(at: target)
        XCTAssertEqual(cache.read(), ["second"])
    }

    func testUnchangedProgressAndPlacementDoNotRepeatPasses() async throws {
        let f = try CloudBrainMemoryFixture()
        try await f.activate("I01")
        _ = try await f.store.cloudUseLeanProjectRule()
        _ = try await f.store.cloudMemoryReadiness()
        _ = try await f.store.cloudReleaseWaitingProjects()
        let readiness = await f.store.cloudReadinessPasses
        let placement = await f.store.cloudPlacementPasses
        for _ in 0..<10 {
            _ = try await f.store.cloudMemoryReadiness()
            _ = try await f.store.cloudReleaseWaitingProjects()
        }
        let readinessAfter = await f.store.cloudReadinessPasses
        let placementAfter = await f.store.cloudPlacementPasses
        XCTAssertEqual(readinessAfter, readiness)
        XCTAssertEqual(placementAfter, placement)
        // A new project folder is noticed without a restart or a Cloud write.
        let root = await f.store.cloudRootURL()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("projects/arrived"), withIntermediateDirectories: true)
        _ = try await f.store.cloudMemoryReadiness()
        _ = try await f.store.cloudReleaseWaitingProjects()
        let readinessChanged = await f.store.cloudReadinessPasses
        let placementChanged = await f.store.cloudPlacementPasses
        XCTAssertEqual(readinessChanged, readiness + 1)
        XCTAssertEqual(placementChanged, placement + 1)
        // A database change also invalidates readiness, including an unfinished arrival.
        try await f.store.idleCheckAddProblem()
        let blocked = try await f.store.cloudMemoryReadiness()
        XCTAssertFalse(blocked.verified)
        await f.close()
    }

    func testResolverChangeIsSeenEvenWithNoDatabaseOrFolderChange() async throws {
        let f = try CloudBrainMemoryFixture()
        try await f.activate("I05")
        let known = MemoryCheckProjects()
        _ = try await f.store.cloudUseLeanProjectRule(then: { project, _ in known.has(project) ? project : nil })
        _ = try await f.store.cloudProjectTarget("later", origin: "other")
        let before = try await f.store.cloudCheckStamp()
        known.add("later")
        let after = try await f.store.cloudCheckStamp()
        XCTAssertNotEqual(before, after)
        await f.close()
    }
}

extension DeckMemoryStore {
    fileprivate func idleCheckAddProblem() throws {
        try db.run("INSERT INTO cloud_memory_control(key,value) VALUES ('pumpProblem:idle-fixture','unplaced')")
    }
}

private final class MemoryCheckProjects: @unchecked Sendable {
    private let lock = NSLock()
    private var projects: Set<String> = []
    func add(_ project: String) { lock.withLock { _ = projects.insert(project) } }
    func has(_ project: String) -> Bool { lock.withLock { projects.contains(project) } }
}
