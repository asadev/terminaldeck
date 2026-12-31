import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane s71 (28 Dec 2026): a folder with a known key file was replaced by a link, and from that minute no key file of the
/// Mac was saved any more. The owner is put together as the app does it (walk, delete rule). Made-up values, scratch folders.
@Suite("s71: a key file whose folder became a link holds nothing back")
@MainActor
struct S71KeyFilesBehindALinkTests {
    typealias Disk = AppCloud2PortableHomesTests.Disk
    private func owner(_ disk: Disk, _ side: String, clock: S71Clock = S71Clock()) async throws -> BackendProjectSecretFilesSavedDeleteOwner {
        let roots = [disk.url(side + "/home/Work"), disk.url(side + "/home/keys")]
        for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url(side + "/state"), paths: {
            try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: disk.url(side + "/home").path)])
        }, roots: { roots.map(\.path) }, requireWriter: {}, now: { clock.now })
        let owner = files.deleteRuleStore(stateRoot: disk.url(side + "/marks"), gate: { true }, serviceClock: { CloudSyncBytes.now() })
        await owner.use(keys: disk.keys(side == "A" ? 71 : 72))
        return owner
    }
    private func names(_ records: [CloudSecretRecord]) -> [String] {
        records.compactMap { $0.payload.raw["path"]["segments"].elements?.last?.string }.sorted()
    }
    /// The folder moves out of the walked places and a link takes its name, as on 26 Dec.
    private func link(_ disk: Disk, _ side: String) throws {
        let folder = disk.url(side + "/home/Work/build-cache"), away = disk.url(side + "/away")
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.moveItem(at: folder, to: away) }
        else { try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: away)
    }

    @Test func theOtherKeyFilesAreSavedAndNothingIsMarkedGone() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let clock = S71Clock(), a = try await owner(disk, "A", clock: clock)
        try disk.write("A/home/Work/build-cache/server.pem", Data("made up 1".utf8))
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        let first = try await a.capture()
        #expect(names(first) == ["one.key", "server.pem"])
        let behind = try #require(first.first { names([$0]) == ["server.pem"] })
        try link(disk, "A")
        try disk.write("A/home/keys/two.key", Data("made up 3".utf8))
        #expect(names(try await a.capture()) == ["one.key", "two.key"])
        // Read back by its id: not found, and no refusal of the others.
        let ids = Set(first.map(\.recordId))
        #expect(names(try await a.capture(recordIds: ids)) == ["one.key"])
        // Nobody said it is gone: its folder is back, and it is saved as before.
        let folder = disk.url("A/home/Work/build-cache")
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: disk.url("A/away"), to: folder)
        clock.pass(BackendCloudLooseKeyFiles.walkGap + 1)   // the next regular look walks again
        let again = try await a.capture()
        #expect(names(again) == ["one.key", "server.pem", "two.key"])
        #expect(again.contains { $0.recordId == behind.recordId })
    }

    @Test func aFolderThatIsAPlainFileNowHoldsNothingBack() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await owner(disk, "A")
        try disk.write("A/home/Work/keys/old.key", Data("made up 5".utf8))
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        #expect(names(try await a.capture()) == ["old.key", "one.key"])
        try FileManager.default.removeItem(at: disk.url("A/home/Work/keys"))
        try disk.write("A/home/Work/keys", Data("a note".utf8))
        try disk.write("A/home/keys/two.key", Data("made up 3".utf8))
        // The plain file "keys" is a key file by its name now, as before.
        #expect(names(try await a.capture()).filter { $0 != "keys" } == ["one.key", "two.key"])
    }

    @Test func aKeyPlaceThatIsItselfALinkHoldsNothingBack() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await owner(disk, "A")
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        try disk.write("A/home/Work/keys/work.key", Data("made up 6".utf8))
        #expect(names(try await a.capture()) == ["one.key", "work.key"])
        try FileManager.default.moveItem(at: disk.url("A/home/keys"), to: disk.url("A/dotfiles"))
        try FileManager.default.createSymbolicLink(at: disk.url("A/home/keys"), withDestinationURL: disk.url("A/dotfiles"))
        #expect(names(try await a.capture()) == ["work.key"])
        _ = try await a.changeMark()   // the 10-minute look does not stop either
    }

    /// 30 Dec: a key file that is itself a link, in a key folder. Since 31 Dec the file behind it travels under its name.
    @Test func aKeyFileThatIsItselfALinkHoldsNothingBack() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await owner(disk, "A")
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        try disk.write("A/dotfiles/linked.key", Data("made up 7".utf8))
        try FileManager.default.createSymbolicLink(at: disk.url("A/home/keys/linked.key"), withDestinationURL: disk.url("A/dotfiles/linked.key"))
        #expect(names(try await a.capture()) == ["linked.key", "one.key"])
        _ = try await a.changeMark()
    }

    /// 31 Dec: a link with no file behind it is not sent, and that is counted (the count goes to the log).
    @Test func linksWithNothingBehindThemAreCounted() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        try disk.write("A/dotfiles/linked.key", Data("made up 7".utf8))
        let keys = disk.url("A/home/keys").path
        for (name, target) in [("linked.key", "linked.key"), ("gone.pem", "never-there")] {
            try FileManager.default.createSymbolicLink(at: disk.url("A/home/keys/" + name), withDestinationURL: disk.url("A/dotfiles/" + target))
        }
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state"), paths: {
            try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: disk.url("A/home").path)])
        }, roots: { [keys] }, requireWriter: {})
        await files.use(keys: disk.keys(71))
        #expect(names(try await files.capture()) == ["linked.key", "one.key"])
        #expect(await files.linksPassedOver == 1)
    }

    /// 30 Dec: the 10-minute look reads everything only when its mark moved. A link that is gone moved nothing it stood on,
    /// so what waited behind it came at the daily whole look.
    @Test func aRemovedLinkMovesTheMarkSoWhatWaitedBehindItComesAtTheNextLook() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await owner(disk, "A"), b = try await owner(disk, "B")
        try disk.write("A/home/Work/build-cache/server.pem", Data("made up 1".utf8))
        let sent = try await a.capture()
        try link(disk, "B")
        try disk.write("B/home/keys/own.key", Data("made up 4".utf8))
        for record in sent { _ = try? await b.merge(record) }
        #expect(names(try await b.capture()) == ["own.key"])
        let blocked = try #require(try await b.changeMark())
        #expect(try await b.changeMark() == blocked, "while the link is there nothing is read again")
        try FileManager.default.removeItem(at: disk.url("B/home/Work/build-cache"))
        #expect(try await b.changeMark() != blocked)
        #expect(names(try await b.capture()) == ["own.key", "server.pem"])
    }

    @Test func anArrivalForAPlaceBehindALinkWaitsAlone() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await owner(disk, "A"), b = try await owner(disk, "B")
        try disk.write("A/home/Work/build-cache/server.pem", Data("made up 1".utf8))
        let sent = try await a.capture()
        try link(disk, "B")
        try disk.write("B/home/keys/own.key", Data("made up 4".utf8))
        for record in sent { _ = try? await b.merge(record) }
        #expect(!FileManager.default.fileExists(atPath: disk.url("B/away/server.pem").path))   // never through the link
        #expect(names(try await b.capture()) == ["own.key"])
        try FileManager.default.removeItem(at: disk.url("B/home/Work/build-cache"))
        #expect(names(try await b.capture()) == ["own.key", "server.pem"])
        #expect(try Data(contentsOf: disk.url("B/home/Work/build-cache/server.pem")) == Data("made up 1".utf8))
    }
}

private final class S71Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var ahead: Int64 = 0
    var now: Int64 { lock.withLock { CloudSyncBytes.now() + ahead } }
    func pass(_ ms: Int64) { lock.withLock { ahead += ms } }
}
