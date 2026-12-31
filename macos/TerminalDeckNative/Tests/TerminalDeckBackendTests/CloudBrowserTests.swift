import XCTest
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private actor CloudBrowserFixtureCookies: CloudBrowserCookiePort {
    var values: [CloudBrowserCookie]
    var active = false
    var writes = 0
    init(_ values: [CloudBrowserCookie] = []) { self.values = values }
    func cookies(profileId: String) -> [CloudBrowserCookie] { values.filter { $0.profileId == profileId } }
    func insertKeepingLocal(_ cookie: CloudBrowserCookie) throws -> CloudApplyStatus {
        if let existing = values.first(where: { $0.identity == cookie.identity }) { return existing.sameAttributes(as: cookie) ? .alreadyPresent : .keptBoth }
        if active { return .keptBoth }
        guard cookie.partitionKey == nil else { throw CloudFailure.unsupportedFormat }
        writes += 1; values.append(cookie); return .applied
    }
    func needsSignInSites(profileId: String) -> Set<String> { ["local-storage.invalid", "indexed-db.invalid"] }
    func navigate() { active = true }
}
@MainActor
final class CloudBrowserTests: XCTestCase {
    var assertions = 0
    override func tearDown() async throws { print("CloudBrowserTests assertions=\(assertions)") }
    func check(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) { assertions += 1; XCTAssertTrue(condition, "Browser assertion", file: file, line: line) }
    func cookie(_ value: String = "fixture-cookie", name: String = "session", expiry: Double? = nil, hostOnly: Bool = true) -> CloudBrowserCookie {
        .init(profileId: "default", domain: hostOnly ? "example.invalid" : ".example.invalid", path: "/", name: name,
              value: value, hostOnly: hostOnly, httpOnly: true, secure: true, sameSite: .lax, expires: expiry, session: expiry == nil)
    }
    func record(_ cookie: CloudBrowserCookie) throws -> CloudSecretRecord {
        .init(sourceId: "browser-default", recordId: cookie.identity, domain: "browser-cookies",
              payload: .init(try NativeRPCValue.parseJSON(JSONEncoder().encode(cookie))))
    }
    func testCookieConflictPreservesActiveProfileAndAllAttributes() async throws {
        let old = cookie("local-fixture-cookie"), remote = cookie("remote-fixture-cookie", hostOnly: false)
        let owner = CloudBrowserFixtureCookies([old]); await owner.navigate()
        let store = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: owner, now: { 100 })
        check(old.identity == remote.identity)
        check(try await store.merge(record(remote)) == .keptBoth)
        check(await owner.values.first == old)
        check(await owner.writes == 0)
        let absent = cookie(name: "different-session")
        check(try await store.merge(record(absent)) == .keptBoth)
        check(await owner.writes == 0)
        let expired = cookie(name: "expired", expiry: 10)
        check(try await store.merge(record(expired)) == .alreadyPresent)
        let coverage = try await store.coverage()
        check(coverage.expired == 1)
        check(coverage.conflicts == 2)
        check(coverage.needsSignIn == 2)
        check(await owner.values.count == 1)
    }
    /// 24 Dec: a site with the same cookie for its exact host and for its subdomains stopped all browser data
    /// ("a request was used twice").
    func testOneNameForHostAndSubdomainsIsSavedOnceAndStopsNothing() async throws {
        let wide = cookie("wide-fixture", hostOnly: false), exact = cookie("exact-fixture"), other = cookie(name: "other")
        let owner = CloudBrowserFixtureCookies([wide, exact, other])
        let store = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: owner, now: { 100 })
        let records = try await store.capture()
        check(records.map(\.recordId) == [exact.identity, other.identity])
        check(records.first?.payload.raw["value"].string == "exact-fixture")
        check(await owner.values == [wide, exact, other]) // nothing is removed from his browser
        let chosen = CloudBrowserCookie.onePerIdentity([exact, wide, other], now: 100)
        check(chosen.kept == [exact, other]); check(chosen.beside == [exact.identity: wide]); check(chosen.differing == 0)
        // Two of the very same kind cannot be told apart: one of them is left out, and that is said.
        check(CloudBrowserCookie.onePerIdentity([exact, cookie("second-fixture"), wide], now: 100).differing == 1)
        check(CloudBrowserCookie.onePerIdentity([cookie("same"), cookie("same", hostOnly: false)], now: 100).differing == 0)
        // The one that can travel wins over an expired exact one.
        let expired = cookie("old", expiry: 10)
        check(CloudBrowserCookie.onePerIdentity([expired, wide], now: 100).kept == [wide])
        check(CloudBrowserCookie.onePerIdentity([expired, wide], now: 100).beside.isEmpty)
    }
    /// 31 Dec: the subdomains' cookie travels beside the exact host's one, and an older version leaves that item alone.
    func testTheSubdomainsCookieTravelsBesideTheExactOne() throws {
        let wide = cookie("wide-fixture", expiry: 5_000_000_000, hostOnly: false), exact = cookie("exact-fixture")
        check(wide.identity == exact.identity) // unchanged: older Macs prove it
        check(wide.besideIdentity != wide.identity && wide.besideIdentity == exact.besideIdentity)
        let bytes = try wide.material(beside: true)
        let back = try CloudBrowserCookie.received(bytes, id: wide.besideIdentity)
        check(back.cookie == wide && back.beside)
        let plain = try CloudBrowserCookie.received(exact.material(beside: false), id: exact.identity)
        check(plain.cookie == exact && !plain.beside)
        do { _ = try CloudBrowserCookie.received(bytes, id: wide.identity); check(false) } catch { check(true) }
        do { _ = try CloudBrowserCookie.received(exact.material(beside: true), id: exact.besideIdentity); check(false) } catch { check(true) }
        // What 0.23.8 and before do with the item: decode, validate, prove the id, and place nothing that has ended.
        let old = try JSONDecoder().decode(CloudBrowserCookie.self, from: bytes)
        try old.validate()
        check(old.identity == wide.besideIdentity && old.partitionKey == nil && old.profileId == wide.profileId)
        check(old.expires == 1 && old.value.isEmpty)
    }
    func testDifferingLocalCookieGetsEncryptedConflictExport() async throws {
        let server = CloudSecretsFixtureServer(), client = try await CloudSecretsFixtureClient(server: server)
        try await client.coordinator.setup()
        let localCookie = cookie("local-fixture-cookie"), remoteCookie = cookie("remote-fixture-cookie")
        let owner = CloudBrowserFixtureCookies([localCookie])
        let journal = CloudSecretsFixtureJournal()
        let local = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: owner)
        let adapter = CloudSecretsLogicalAdapter(store: local, content: client.content, policy: client.policy,
            deviceId: client.device.deviceId, keepConflicts: { try await journal.enqueue($0) }, retainIncomingConflict: { await journal.retain($0) })
        let snapshot = try await adapter.snapshot(records: [record(remoteCookie)], cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:]))
        let preparation = try await adapter.validateIncoming(snapshot.operations, files: [])
        let result = try await adapter.applyPrepared(preparation, origin: .init(deviceId: client.device.deviceId, sequence: CloudSequence(1)))
        check(result.results.first?.status == .keptBoth)
        check(await owner.values == [localCookie])
        let conflict = await journal.operations
        check(conflict.count == 1)
        let bytes = try CloudSecretsCanonical.encode(conflict)
        check(bytes.range(of: Data(localCookie.value.utf8)) == nil)
        let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(conflict[0].payload))
        let decoded = try CloudWire.decode(CloudSecretRecord.self, from: await client.content.open(envelope))
        check(decoded.payload.raw["value"].string == localCookie.value)
    }
    func testFreshCookieImportReadbackAndUnsupportedPartition() async throws {
        let owner = CloudBrowserFixtureCookies()
        let store = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: owner, now: { 100 })
        for incoming in [cookie(), cookie(name: "persistent", expiry: 500), cookie(name: "domain", hostOnly: false)] {
            let row = try record(incoming)
            try await store.validate(row)
            check(try await store.merge(row) == .applied)
            check(try await store.verify(row, outcome: .applied))
        }
        check(try await store.capture().count == 3)
        let original = cookie()
        let partitioned = CloudBrowserCookie(profileId: original.profileId, domain: original.domain, path: original.path,
            name: "partitioned", value: original.value, partitionKey: "https://top.invalid", hostOnly: true,
            httpOnly: true, secure: true, sameSite: .none, expires: nil, session: true)
        do { _ = try await store.merge(record(partitioned)); check(false) } catch { check(true) }
        check(await owner.writes == 3)
    }
    func testCookieSecurityAttributesCannotBeDowngraded() throws {
        let original = cookie(name: "__Host-fixture")
        let raw = try NativeRPCValue.parseJSON(JSONEncoder().encode(original))
        let changes: [(String, NativeRPCValue)] = [("secure", .bool(false)), ("hostOnly", .bool(false)),
            ("path", .string("/other")), ("session", .bool(false)), ("domain", .string("bad/host"))]
        for (field, value) in changes {
            let modified = try JSONDecoder().decode(CloudBrowserCookie.self, from: raw.setting(field, value).encodedJSON())
            do { try modified.validate(); check(false) } catch { check(true) }
        }
    }
    func testSessionCookieCanAlsoHaveAnExpiryWithoutLosingEitherAttribute() async throws {
        let expiry = Date().timeIntervalSince1970 + 86_400.25
        let incoming = CloudBrowserCookie(profileId: "default", domain: "example.invalid", path: "/", name: "dated-session",
            value: "synthetic-cookie", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: expiry, session: true)
        // This valid Foundation shape failed the old equality check and stopped the whole capture.
        check(incoming.session != (incoming.expires == nil))
        try incoming.validate()
        let owner = CloudBrowserFixtureCookies([incoming])
        let source = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: owner)
        let rows = try await source.capture()
        check(rows.count == 1)
        let destination = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default", store: CloudBrowserFixtureCookies())
        check(try await destination.merge(rows[0]) == .applied)
        check(try await destination.verify(rows[0], outcome: .applied))
        let reopened = try JSONDecoder().decode(CloudBrowserCookie.self, from: rows[0].payload.raw.encodedJSON())
        check(reopened.session && reopened.expires == expiry)
        // A native destination drops the session flag on dated cookies, including older saved records.
        let persistent = cookie("synthetic-cookie", name: "dated-session", expiry: expiry)
        let normalized = CloudBrowserCookieStore(sourceId: "browser-default", profileId: "default",
            store: CloudBrowserFixtureCookies([persistent]))
        check(try await normalized.merge(rows[0]) == .alreadyPresent)
        check(try await normalized.verify(rows[0], outcome: .alreadyPresent))
        check(!incoming.sameAttributes(as: cookie("different-cookie", name: "dated-session", expiry: expiry)))
        check(!incoming.sameAttributes(as: cookie("synthetic-cookie", name: "dated-session", expiry: expiry + 10)))
    }
    func passwordStore(_ root: URL) throws -> BackendBrowserPasswords {
        try .init(dataRoot: root,
            cipher: .init(available: { true }, decrypt: { data in
                guard data.starts(with: Data("fixture:".utf8)) else { throw CloudFailure.secretsLocked }
                return String(decoding: data.dropFirst(8), as: UTF8.self)
            }, encrypt: { plain, _ in Data("fixture:".utf8) + Data(plain.utf8) }),
            host: .init(tab: { _ in nil }, fill: { _, _, _ in false }, copy: { _ in throw CloudFailure.unavailable }, reveal: { _ in throw CloudFailure.unavailable }),
            requireWriter: {}, requireProfile: { id in guard id == "default" else { throw CloudFailure.invalidRequest } })
    }
    func testSavedPasswordOwnerAddOnlyAndUnreadableFilePreserved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-browser-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try passwordStore(root)
        let adapter = BackendCloudBrowserPasswordStore(sourceId: "passwords-default", profileId: "default", store: owner)
        let password = BackendCloudBrowserPassword(profileId: "default", origin: "https://example.invalid", username: "fixture-user", password: "fixture-password", updatedAt: 1)
        let row = try BackendCloudSecretsRecords.record("passwords-default", password.identity, .browserPassword, password)
        check(try await adapter.merge(row) == .applied)
        check(try await adapter.verify(row, outcome: .applied))
        let saved = try Data(contentsOf: owner.file)
        let other = BackendCloudBrowserPassword(profileId: password.profileId, origin: password.origin, username: password.username, password: "other-fixture-password", updatedAt: 2)
        let conflicting = try BackendCloudSecretsRecords.record("passwords-default", other.identity, .browserPassword, other)
        check(try await adapter.merge(conflicting) == .keptBoth)
        check(try Data(contentsOf: owner.file) == saved)
        await owner.close()
        check(try await adapter.capture().count == 1)
        await owner.close()
        let unreadable = Data("unreadable-fixture-ciphertext".utf8)
        try unreadable.write(to: owner.file)
        do { _ = try await adapter.merge(row); check(false) } catch { check(true) }
        check(try Data(contentsOf: owner.file) == unreadable)
    }
    func testBrowserProjectionExcludesPrivateTabsAndProtectsURLCredentials() throws {
        check(try CloudBrowserProjection.page(url: "https://example.invalid/private", profileId: "default", recordId: "one", privateTab: true) == nil)
        let page = try XCTUnwrap(CloudBrowserProjection.page(url: "https://fixture:fixture@example.invalid/path?token=fixture#fragment", profileId: "default", recordId: "one", privateTab: false))
        check(page.publicURL == "https://example.invalid/path")
        check(page.secret != nil)
    }
}
