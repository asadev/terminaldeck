import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// fix9 join (23 Dec 2026): what the lanes could not finish in their own files. Scratch folders only.
@Suite("fix9 join: picture gate, sealed scope, not-ready stores", .serialized)
struct Fix9JoinTests {
    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock(); private var stored: T
        init(_ value: T) { stored = value }
        var value: T { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
    }

    /// C47/C56: Hoot screenshots, browser screenshots and project pictures wait until every recent Mac understands them;
    /// chats go on. Waiting is never a removal, and once it opens the next walk sends them.
    @Test func newPicturePathsWaitForEveryRecentMacWhileChatsTravel() async throws {
        let f = try CloudBrainFilesFixture(); defer { f.close() }
        #expect(BackendReleasedChatPictures.isNew(source: "hoot-chat", relative: "screenshots/a.png"))
        #expect(!BackendReleasedChatPictures.isNew(source: "hoot-chat", relative: "chat.json"))
        #expect(!BackendReleasedChatPictures.isNew(source: "hoot-chat", relative: "media/a.png"))
        #expect(BackendReleasedChatPictures.isNew(source: "browser-screenshots", relative: "x/y.png"))
        #expect(BackendReleasedChatPictures.isNew(source: "project-logos", relative: "p.png"))
        try f.write("a/hoot/chat.json", "{\"events\":[]}")
        try f.write("a/hoot/screenshots/s.png", data: Data([0x89, 1, 2]))
        try f.write("a/shots/b.png", data: Data([0x89, 3]))
        try f.write("a/logos/p.png", data: Data([0x89, 4]))
        let pictures = BackendReleasedChatPictures()
        let a = try BackendCloudBrainFiles(inventoryRow: "I20", deviceId: f.deviceA, stateRoot: f.url("a/state"), sources: [
            .init(sourceId: "hoot-chat", root: f.url("a/hoot"), include: ["chat.json", "screenshots/**"], exclude: BackendCloudBrainFilesNames.locks,
                  localOnlyRemovals: ["screenshots/**"], leanParts: ["screenshots/**"], projection: .createOnly(transform: nil)),
            .init(sourceId: "browser-screenshots", root: f.url("a/shots"), include: ["**"], exclude: BackendCloudBrainFilesNames.locks,
                  localOnlyRemovals: ["**"], leanParts: ["**"], projection: .createOnly(transform: nil)),
            .init(sourceId: "project-logos", root: f.url("a/logos"), include: ["*"], exclude: BackendCloudBrainFilesNames.locks,
                  localOnlyRemovals: ["*"], leanParts: ["*"], projection: .createOnly(transform: nil))
        ], captureAdmission: { source, relative in !BackendReleasedChatPictures.isNew(source: source, relative: relative) || pictures.open })
        try await a.reconcile()
        try await a.reconcile()
        let closed = try await CloudBrainFilesFixture.local(a)
        #expect(closed.operations.contains { $0.source.recordId.hasSuffix("chat.json") }, "chats still travel")
        #expect(!closed.operations.contains { op in ["s.png", "b.png", "p.png"].contains { op.source.recordId.hasSuffix($0) } },
                "no picture goes while a recent Mac cannot read it")
        #expect(!closed.operations.contains { $0.kind == .archive }, "waiting is never a removal")
        pictures.open = true
        try await a.reconcile()
        let opened = try await CloudBrainFilesFixture.local(a, after: closed.cursor)
        for name in ["s.png", "b.png", "p.png"] { #expect(opened.operations.contains { $0.source.recordId.hasSuffix(name) }, "\(name) goes once open") }
        #expect(!opened.operations.contains { $0.kind == .archive })
    }

    /// 2b (C46): a file that leaves the sealed store's scope (an ordinary skill file, sealed by 0.23.7.8) is never removed,
    /// marked vanished or deleted Everywhere, even with a witness that would call it an AI's delete; and its stale sealed
    /// record never takes the place of the plain copy on another Mac, nor creates it on a new one. In-scope files still place.
    @Test func aFileLeavingTheSealedScopeIsNeverRemovedAndItsStaleRecordNeverPlaced() async throws {
        let disk = try AppCloud2PortableHomesTests.Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        for side in ["A", "B", "C"] { for place in disk.places(side) { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) } }
        let skill = "home/.claude/skills/s/SKILL.md", hook = "home/.claude/hooks/call.sh"
        try disk.write("A/" + skill, Data("Use Basic authentication with a token v1".utf8))
        try disk.write("A/" + hook, Data("#!/bin/sh\necho made-up\n".utf8))
        let listed = Box<[String]>([disk.url("A/" + skill).path, disk.url("A/" + hook).path])
        func store(_ side: String, explicit: Box<[String]>? = nil) -> BackendCloudLooseKeyFiles {
            BackendCloudLooseKeyFiles(stateRoot: disk.url(side + "/state"), paths: { try disk.paths(side) }, roots: { [] },
                sourceId: "instruction-secrets", inventoryRow: "I09", domain: .app,
                explicitFiles: { explicit?.value ?? [] }, placeable: { BackendCloudInstructionSecrets.sealedScope($0) }, requireWriter: {})
        }
        let aiWitness = BackendCloudKeysVanished(who: { _, _, _ in .ai(session: "Night work", agent: nil, command: Date(), group: UUID().uuidString) },
            device: { "a" }, deviceName: { "Mac A" }, judgesAbsence: false)
        let owner = store("A", explicit: listed).deleteRuleStore(stateRoot: disk.url("A/delete-owner"), gate: { true },
            serviceClock: { CloudSyncBytes.now() }, vanished: aiWitness)
        await owner.use(keys: disk.keys(61))
        let sealed = try await owner.capture()
        #expect(sealed.count >= 4)
        listed.value = [disk.url("A/" + hook).path]   // the released scope again: the skill is no longer sealed
        _ = try await owner.capture()
        _ = try await owner.capture()
        #expect(try await owner.captureRemovals().isEmpty, "leaving the sealed scope sends no removal")
        #expect(try await owner.binGroups().isEmpty)
        #expect(FileManager.default.fileExists(atPath: disk.url("A/" + skill).path))
        // B has the newer plain copy; C has none. The stale sealed skill record places on neither; the hook does.
        try disk.write("B/" + skill, Data("v2 from the plain path".utf8))
        let b = store("B"), c = store("C")
        await b.use(keys: disk.keys(62)); await c.use(keys: disk.keys(63))
        for record in sealed.reversed() { _ = try await b.merge(record); _ = try await c.merge(record) }
        #expect(String(decoding: try Data(contentsOf: disk.url("B/" + skill)), as: UTF8.self) == "v2 from the plain path")
        #expect(!FileManager.default.fileExists(atPath: disk.url("C/" + skill).path))
        #expect(FileManager.default.fileExists(atPath: disk.url("C/" + hook).path), "a file still in scope places as before")
        _ = try await c.capture()
        #expect(!FileManager.default.fileExists(atPath: disk.url("C/" + skill).path), "a later look never places it either")
    }

    /// C66 (rest): a store whose part of the app is not ready yet waits by itself (a waiting error the hand-over skips),
    /// never "not available", which ended the whole saved-password hand-over on a new Mac.
    @Test func aStoreWhoseOwnerIsNotReadyWaitsAlone() async throws {
        let disk = try AppCloud2PortableHomesTests.Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let portable = BackendCloudPortableSettingsStore(sourceId: "ai-app-settings", inventoryRow: "I21", stateRoot: disk.url("P"),
            read: { throw CloudFailure.unavailable }, apply: { _ in .alreadyPresent }, verify: { _ in true })
        let history = BackendCloudDeployHistoryStore(stateRoot: disk.url("H"), read: { throw CloudFailure.unavailable }, apply: { _ in .alreadyPresent })
        await portable.use(keys: disk.keys(61)); await history.use(keys: disk.keys(61))
        for capture in [{ _ = try await portable.capture() }, { _ = try await history.capture() }] as [@Sendable () async throws -> Void] {
            do { try await capture(); Issue.record("expected a wait") }
            catch { #expect(error is any CloudSecretsSourceWaiting, "\(error)") }
        }
    }
}
