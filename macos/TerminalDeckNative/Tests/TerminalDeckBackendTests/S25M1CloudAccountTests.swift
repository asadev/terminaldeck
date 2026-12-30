import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 25 Dec, lane m1: what travels with an account, the hand-over book, the keychain list and Claude's settings file.
/// Scratch folders and synthetic values only; never the real Keychain.
final class S25M1CloudAccountTests: XCTestCase, @unchecked Sendable {
    // MARK: d713b43495d6
    func testOneUnusualProjectNameLeavesOutOnlyItself() async throws {
        try await BackendFoundationTestsAccountsWithFixture { f in
            let work = try await f.create("Work"), home = f.configuration.homeDirectory
            try await f.profiles.setLevel(.app, provider: "claude", id: work.id)
            for name in ["Projects/Plain", "Projects/Cafe\u{301}", "Projects/a\u{200d}b", "Projects/back\\slash"] {
                try await f.profiles.setLevel(.project(path: home.appendingPathComponent(name).path), provider: "claude", id: work.id)
            }
            let routing = try await f.profiles.cloudRouting(work)
            XCTAssertNoThrow(try routing.validate(), "the receiving Mac takes the record")
            XCTAssertTrue(routing.app)
            XCTAssertEqual(Set(routing.projects), ["~/Projects/Plain", "~/Projects/Caf\u{e9}"])
            XCTAssertTrue(routing.projects.contains { $0.utf8.elementsEqual("~/Projects/Caf\u{e9}".utf8) }, "the composed form travels")
            XCTAssertNotNil(routing.edited?["~/Projects/Plain"], "the edit times are kept")
            let settled = try await f.profiles.cloudRoutingSettled(routing, profile: work)
            XCTAssertTrue(settled)
        }
    }

    // MARK: be63fa6fb4c4
    func testAFullHandOverBookIsStillSaved() async throws {
        let box = KeychainBox(), subject = CloudSubject(issuer: CloudWire.issuer, sub: CloudSecretsFixtureServer.sub)
        let store = BackendCloudSecretsProtectedStore(subject: subject, deviceId: "dev-1", read: { nil }, write: { _ in },
            bookRead: { box.get("book") }, bookWrite: { box.put("book", $0) })
        let ids = (0..<256).map { _ in UUID().uuidString.lowercased() }, hash = String(repeating: "a", count: 64)
        var book = CloudSecretsHandOverBook(answered: ids.map { CloudSecretsHandOverBook.key($0, 12) })
        book.verifiedWrapKeys = Dictionary(uniqueKeysWithValues: ids.map { ($0, hash + "|" + hash) })
        try await store.saveHandOverBook(book)
        let read = try await store.handOverBook()
        XCTAssertEqual(read, book)
    }

    // MARK: d89f3025b265
    private struct Signing: BackendNativeSigningOwner.Operations {
        let good: String, status: OSStatus
        func sourceKeychains() throws -> [String] { [good] }
        func hasLockedSigningCertificates(in source: String) throws -> Bool {
            if source != good { throw BackendNativeSigningOwner.Failure.nativeStatus(status) }
            return false
        }
        func identities(in source: String) throws -> [BackendNativeSigningOwner.LogicalIdentity] {
            [.init(source: source, certificateDER: Data([4]), chainDER: [Data([4])], purpose: .codeSigning)]
        }
        func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) throws -> Data { identity.certificateDER }
        func inspectExport(_ bytes: Data, password: Data) throws -> BackendNativeSigningOwner.ExportInspection {
            .init(identityCertificateDER: [bytes], chainDER: [bytes])
        }
        func randomPassword() throws -> Data { Data("fixture".utf8) }
        func createIsolated(at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
        func unlock(at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
        func importIdentity(_ bytes: Data, at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
        func addCertificate(_ bytes: Data, at path: String) throws { throw CloudFailure.unsupportedFormat }
        func inspect(at path: String) throws -> BackendNativeSigningOwner.Inspection { throw CloudFailure.unsupportedFormat }
        func remove(certificateDER: Data, identity: Bool, at path: String) throws { throw CloudFailure.unsupportedFormat }
    }
    func testAMissingKeychainFileIsSkippedAndAnExistingOneThatFailsStillStopsTheLook() async throws {
        let f = try CloudReleasedCredentialsFixture(); defer { f.close() }
        let dead = f.base.appendingPathComponent("a-gone.keychain-db"), good = f.base.appendingPathComponent("z-login.keychain-db").path
        let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init { .init(keychains: [dead.path, good]) },
            cipher: CloudReleasedCredentialsFixture.cipher(11), operations: Signing(good: good, status: errSecNoSuchKeychain), requireWriter: {})
        let rows = try await store.capture(), problems = await store.captureProblems()
        XCTAssertEqual(rows.map(\.recordId), ["identity/" + CloudSecretsCrypto.hash(Data([4]))])
        XCTAssertTrue(problems.isEmpty, "nothing of his is missing from Cloud")
        try Data("there".utf8).write(to: dead)
        do { _ = try await store.capture(); XCTFail("an existing keychain that cannot be read is not skipped") } catch {}
    }

    // MARK: 318f47299423
    func testTheKeptMCPListFollowsEveryChangeOfTheSettingsFile() async throws {
        let f = try CloudReleasedCredentialsFixture(); defer { f.close() }
        let configuration = BackendMcpClientConfiguration(home: f.base.path, environment: [:])
        let file = URL(fileURLWithPath: configuration.claudeJSONPath)
        func command() throws -> String? { try configuration.cloudDefinitionsRead(scope: "user", project: nil)?["one"]["command"].string }
        XCTAssertNil(try configuration.cloudDefinitionsRead(scope: "user", project: nil), "no file")
        try Data(#"{"mcpServers":{"one":{"command":"aa"}}}"#.utf8).write(to: file)
        XCTAssertEqual(try command(), "aa")
        XCTAssertEqual(try command(), "aa")
        // Same length, written in place, then replaced by another file.
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(#"{"mcpServers":{"one":{"command":"bb"}}}"#.utf8)); try handle.close()
        XCTAssertEqual(try command(), "bb")
        try Data(#"{"mcpServers":{"one":{"command":"cc"}}}"#.utf8).write(to: file, options: .atomic)
        XCTAssertEqual(try command(), "cc")
        try Data("not json".utf8).write(to: file)
        XCTAssertThrowsError(try command())
        try FileManager.default.removeItem(at: file)
        XCTAssertNil(try configuration.cloudDefinitionsRead(scope: "user", project: nil), "a removed file is \"cannot tell\", never the old list")
    }
}
