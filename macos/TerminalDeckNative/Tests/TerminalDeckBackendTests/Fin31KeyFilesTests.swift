import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane cloud, 31 Dec 2026: key files that did not reach the Cloud. Made-up values, scratch folders.
@Suite("fin31: every key file of his reaches the Cloud", .serialized)
struct Fin31KeyFilesTests {
    typealias Disk = AppCloud2PortableHomesTests.Disk
    private func store(_ disk: Disk, _ side: String) async throws -> BackendCloudLooseKeyFiles {
        let roots = [disk.url(side + "/home/keys"), disk.url(side + "/home/.gnupg")]
        for root in roots { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url(side + "/state"), paths: {
            try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: disk.url(side + "/home").path)])
        }, roots: { roots.map(\.path) }, requireWriter: {})
        await files.use(keys: disk.keys(side == "A" ? 71 : 72))
        return files
    }
    private func names(_ records: [CloudSecretRecord]) -> [String] {
        records.compactMap { $0.payload.raw["path"]["segments"].elements?.last?.string }.sorted()
    }

    @Test func showReadsTheLocalKeyTextAndDistinguishesMissingBinaryAndLocked() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let owner = try await store(disk, "A")
        let text = "fixture key text\nsecond line\n"
        try disk.write("A/home/keys/one.key", Data(text.utf8))
        let records = try await owner.capture()
        let record = try #require(records.first { $0.payload.raw["path"]["segments"].elements?.last?.string == "one.key" })
        #expect(try await owner.revealText(recordId: record.recordId) == text)
        // Show reads this Mac, even if it has changed since the last Cloud save.
        try disk.write("A/home/keys/one.key", Data("changed fixture".utf8))
        #expect(try await owner.revealText(recordId: record.recordId) == "changed fixture")
        try disk.write("A/home/keys/one.key", Data([0, 1, 2]))
        do { _ = try await owner.revealText(recordId: record.recordId); Issue.record("binary must have its own words") }
        catch BackendCloudLooseKeyFiles.RevealFailure.notText { }
        try FileManager.default.removeItem(at: disk.url("A/home/keys/one.key"))
        #expect(try await owner.revealText(recordId: record.recordId) == nil)
        await owner.use(keys: nil)
        do { _ = try await owner.revealText(recordId: record.recordId); Issue.record("locked must refuse Show") }
        catch CloudFailure.secretsLocked { }
    }

    // MARK: Row 19 - a second name of a backup program

    @Test func aKeyFileWithASecondNameTravelsAndGnuPGsLocksDoNot() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await store(disk, "A"), b = try await store(disk, "B")
        try disk.write("A/home/keys/one.key", Data("made up 1".utf8))
        try disk.write("A/home/.gnupg/pubring.db.lock", Data("lock".utf8))
        try FileManager.default.linkItem(at: disk.url("A/home/.gnupg/pubring.db.lock"), to: disk.url("A/home/.gnupg/.#lk0x0.fixture.1"))
        try FileManager.default.linkItem(at: disk.url("A/home/keys/one.key"), to: disk.url("A/second-name"))
        let sent = try await a.capture()
        #expect(names(sent) == ["one.key"])
        for record in sent { _ = try await b.merge(record) }
        #expect(try Data(contentsOf: disk.url("B/home/keys/one.key")) == Data("made up 1".utf8))
        // A new value that arrives is written under the one name; the backup's name keeps the old bytes.
        try FileManager.default.linkItem(at: disk.url("B/home/keys/one.key"), to: disk.url("B/second-name"))
        _ = try await b.capture()
        try disk.write("A/home/keys/one.key", Data("made up 2".utf8))
        for record in try await a.capture() { _ = try await b.merge(record) }
        #expect(try Data(contentsOf: disk.url("B/home/keys/one.key")) == Data("made up 2".utf8))
        #expect(try Data(contentsOf: disk.url("B/second-name")) == Data("made up 1".utf8))
    }

    // MARK: Row 18 - a key file that is a link

    private func link(_ disk: Disk, _ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(at: disk.url(name), withDestinationURL: disk.url(target))
    }

    @Test func theFileBehindALinkTravelsAndANewValueComesBackThroughTheLink() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await store(disk, "A"), b = try await store(disk, "B")
        try disk.write("A/dotfiles/deploy.pem", Data("made up 1".utf8))
        try link(disk, "A/home/keys/deploy.pem", to: "A/dotfiles/deploy.pem")
        let sent = try await a.capture()
        #expect(names(sent) == ["deploy.pem"])
        let mark = try await a.changeMark()
        #expect(try await a.changeMark() == mark)
        for record in sent { _ = try await b.merge(record) }
        let there = disk.url("B/home/keys/deploy.pem")
        #expect(try Data(contentsOf: there) == Data("made up 1".utf8))
        // Changed behind the link: seen at the next look, and it travels.
        try disk.write("A/dotfiles/deploy.pem", Data("made up 2, longer".utf8))
        #expect(try await a.changeMark() != mark)
        for record in try await a.capture() { _ = try await b.merge(record) }
        #expect(try Data(contentsOf: there) == Data("made up 2, longer".utf8))
        // Changed on the other Mac: the file behind the link takes it, and the link stays a link.
        _ = try await b.capture()
        try Data("made up 3".utf8).write(to: there)
        for record in try await b.capture() { _ = try await a.merge(record) }
        #expect(try Data(contentsOf: disk.url("A/dotfiles/deploy.pem")) == Data("made up 3".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: disk.url("A/home/keys/deploy.pem").path) == disk.url("A/dotfiles/deploy.pem").path)
    }

    @Test func aKeyPlaceOfTheHomeFolderThatIsALinkToAFileTravels() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try disk.write("A/dotfiles/netrc", Data("made up".utf8))
        try FileManager.default.createDirectory(at: disk.url("A/home"), withIntermediateDirectories: true)
        try link(disk, "A/home/.netrc", to: "A/dotfiles/netrc")
        let root = disk.url("A/home/.netrc").path
        let files = BackendCloudLooseKeyFiles(stateRoot: disk.url("A/state"), paths: {
            try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: disk.url("A/home").path)])
        }, roots: { [root] }, requireWriter: {})
        await files.use(keys: disk.keys(71))
        #expect(names(try await files.capture()) == [".netrc"])
    }

    /// One file is one saved item: a link to a key file that is saved from its own place is not a second one.
    @Test func aLinkToAKeyFileThatIsSavedAnywayIsNotSentTwiceAndDeletingALinkLeavesTheFileBehindIt() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        let a = try await store(disk, "A")
        try disk.write("A/home/keys/one.key", Data("made up 1".utf8))
        try link(disk, "A/home/keys/again.key", to: "A/home/keys/one.key")
        try disk.write("A/dotfiles/far.key", Data("made up 2".utf8))
        try link(disk, "A/home/keys/far.key", to: "A/dotfiles/far.key")
        let sent = try await a.capture()
        #expect(names(sent) == ["far.key", "one.key"])
        for record in sent where record.payload.raw["parent"].string != nil || names([record]) == ["far.key"] {
            if record.payload.raw["parent"].string == nil { #expect(try await a.remove(record)) }
        }
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: disk.url("A/home/keys/far.key").path)) == nil)
        #expect(try Data(contentsOf: disk.url("A/dotfiles/far.key")) == Data("made up 2".utf8))
        #expect(names(try await a.capture()) == ["one.key"])
    }

    @Test func aLinkInAFolderThatIsNotJudgedAgainIsStillKnown() async throws {
        let disk = try Disk(); defer { try? FileManager.default.removeItem(at: disk.root) }
        try disk.write("A/dotfiles/far.key", Data("made up 2".utf8))
        try FileManager.default.createDirectory(at: disk.url("A/home/keys/old"), withIntermediateDirectories: true)
        try link(disk, "A/home/keys/old/far.key", to: "A/dotfiles/far.key")
        let a = try await store(disk, "A")
        #expect(names(try await a.capture()) == ["far.key"])
        try disk.write("A/home/keys/new.key", Data("made up 3".utf8))
        await a.forgetWalkForTests()
        #expect(names(try await a.capture()) == ["far.key", "new.key"])
    }
}
