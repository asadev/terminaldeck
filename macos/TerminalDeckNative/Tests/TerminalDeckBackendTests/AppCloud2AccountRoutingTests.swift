import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Account choices on two scratch Macs, without credentials, Keychain or network.
final class AppCloud2AccountRoutingTests: XCTestCase, @unchecked Sendable {
    private struct Cipher: BackendAccountVaultCipher {
        func available() -> Bool { true }
        func prepareForWrites(existingVault: Bool) throws {}
        func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8) }
        func decrypt(_ blob: Data) throws -> String { String(decoding: blob, as: UTF8.self) }
    }
    private struct Side {
        let home: URL
        let profiles: BackendAccountProfileStore
        let vault: BackendAccountVault
    }
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/app-cloud2-routing-scratch/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func side(_ root: URL, _ name: String) throws -> Side {
        let disk = root.appendingPathComponent(name), data = disk.appendingPathComponent("Data"), home = disk.appendingPathComponent("Home")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home,
            appName: "CloudRoutingFixture", appID: "cloud_routing_fixture", helperExecutable: disk.appendingPathComponent("helper"), inheritedEnvironment: [:])
        let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive)
        return Side(home: home, profiles: try BackendAccountProfileStore(configuration: configuration, stateStore: state),
            vault: try BackendAccountVault(configuration: configuration, stateStore: state, vaultCipher: Cipher()))
    }
    private func profile(_ id: String = "work-account") -> BackendAccountProfile {
        .init(id: id, name: id == "work-account" ? "Work account" : "Local account", provider: "claude", configDir: "",
            system: false, color: "--accent", createdAt: Date().timeIntervalSince1970 * 1000)
    }
    private func choose(_ side: Side, profile: BackendAccountProfile) async throws {
        try await side.profiles.setLevel(.app, provider: "claude", id: profile.id)
        try await side.profiles.setLevel(.project(path: side.home.appendingPathComponent("Projects/Work").path), provider: "claude", id: profile.id)
        try await side.profiles.setLevel(.seat(key: "lead:project-work"), provider: "claude", id: profile.id)
    }

    func testHomeRelativeRoutingArrivesAtNewHomeAndSelectsAllLevels() async throws {
        let started = ContinuousClock.now, root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try side(root, "MacA"), b = try side(root, "MacB")
        let original = try await a.profiles.cloudImportLoginProfile(profile())
        try await choose(a, profile: original)
        let routing = try await a.profiles.cloudRouting(original)
        XCTAssertTrue(routing.app)
        XCTAssertEqual(routing.projects, ["~/Projects/Work"])
        XCTAssertEqual(routing.seats, ["lead:project-work"])
        let encoded = try JSONEncoder().encode(routing)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(a.home.path))
        var portable = original; portable.configDir = ""
        let received = try await b.profiles.cloudImportLoginProfile(portable)
        XCTAssertTrue(received.configDir.hasPrefix(b.profiles.configuration.profilesRoot.path + "/"))
        let status = try await b.profiles.cloudImportRouting(routing, profile: received)
        XCTAssertEqual(status, .applied)
        let levels = try await b.profiles.snapshot().levels
        XCTAssertEqual(levels.app["claude"], received.id)
        XCTAssertEqual(levels.projects[b.home.appendingPathComponent("Projects/Work").path]?["claude"], received.id)
        XCTAssertNil(levels.projects[a.home.appendingPathComponent("Projects/Work").path])
        XCTAssertEqual(levels.seats["lead:project-work"]?["claude"], received.id)
        let again = try await b.profiles.cloudImportRouting(routing, profile: received)
        XCTAssertEqual(again, .alreadyPresent)
        print("Account routing live-shape: levels=3, placement=\(started.duration(to: ContinuousClock.now)), credentials=0")
    }

    /// 25 Dec: a choice for an API account that is not on this Mac makes no empty account under its id.
    func testAChoiceForAnAbsentAPIAccountMakesNoLookAlike() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let b = try side(root, "MacB"), id = "api-key-" + String(repeating: "c", count: 24)
        do { _ = try await b.profiles.cloudImportLoginProfile(profile(id)); XCTFail("No account may be made under an API account's id") }
        catch { XCTAssertTrue(error is CloudRecordRefusal, "kept and tried again: \(error)") }
        let missing = try await b.profiles.find(id)
        XCTAssertNil(missing)
    }
    /// 25 Dec: a local model without a key never travels, so its choice is not sent: it would wait there for ever.
    func testAChoiceForAKeylessLocalAccountIsNotSent() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try side(root, "MacA")
        func account(_ letter: String, _ kind: BackendAPIAccountRecord.Kind) async throws -> BackendAccountProfile {
            let id = "api-key-" + String(repeating: letter, count: 24)
            let made = try await a.profiles.create(name: id, provider: "codex",
                configDir: a.profiles.configuration.accountLoginsRoot.appendingPathComponent(id).path, vaultManaged: false)
            let local = kind == .compatibleLocal
            try BackendAPIAccountRecord(profile: made, appName: a.profiles.configuration.appName, kind: kind,
                baseURL: local ? "http://127.0.0.1:11434/v1" : nil, model: local ? "fixture-model" : nil).save()
            return made
        }
        let local = try await account("a", .compatibleLocal), keyed = try await account("b", .openai)
        try await a.profiles.setLevel(.app, provider: "codex", id: local.id)
        try await a.profiles.setLevel(.seat(key: "lead:project-work"), provider: "codex", id: keyed.id)
        let sent = try await BackendCloudProviderLogins(profiles: a.profiles, vault: a.vault).capture().map(\.recordId)
        XCTAssertFalse(sent.contains(local.id))
        XCTAssertTrue(sent.contains(keyed.id))
    }
    /// 25 Dec: the look-alikes an earlier version made are gone at the next read, with the choice that pointed at them.
    func testAnEarlierLookAlikeAndItsChoiceAreCleanedUp() throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendAccountConfiguration(dataDirectory: root, homeDirectory: root.appendingPathComponent("Home"),
            appName: "CloudRoutingFixture", appID: "cloud_routing_fixture", helperExecutable: root.appendingPathComponent("helper"), inheritedEnvironment: [:])
        let fake = "api-key-" + String(repeating: "c", count: 24), real = "api-key-" + String(repeating: "d", count: 24)
        func row(_ id: String, _ folder: URL) -> [String: Any] { ["id": id, "name": id, "provider": "claude", "configDir": folder.path] }
        let file = root.appendingPathComponent("profiles.json")
        try JSONSerialization.data(withJSONObject: ["version": 1, "providerDefaults": ["claude": fake],
            "profiles": [row(fake, configuration.profilesRoot.appendingPathComponent(fake)), row(real, configuration.accountLoginsRoot.appendingPathComponent("api-real"))]] as [String: Any]).write(to: file)
        let loaded = BackendAccountProfileStore.load(file: file, configuration: configuration)
        XCTAssertEqual(loaded.profiles.map(\.id), [real])
        XCTAssertNil(loaded.levels.app["claude"])
    }

    func testPopulatedReceivingChoicesKeepLocalAccount() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let b = try side(root, "MacB")
        let local = try await b.profiles.cloudImportLoginProfile(profile("local-account"))
        try await choose(b, profile: local)
        let incoming = try await b.profiles.cloudImportLoginProfile(profile())
        let routing = BackendCloudAccountRouting(app: true, projects: ["~/Projects/Work"], seats: ["lead:project-work"])
        let status = try await b.profiles.cloudImportRouting(routing, profile: incoming)
        XCTAssertEqual(status, .keptBoth)
        let levels = try await b.profiles.snapshot().levels
        XCTAssertEqual(levels.app["claude"], local.id)
        XCTAssertEqual(levels.projects[b.home.appendingPathComponent("Projects/Work").path]?["claude"], local.id)
        XCTAssertEqual(levels.seats["lead:project-work"]?["claude"], local.id)
    }

    /// fix9 join C23: with edit times the newer choice wins on both Macs, a cleared choice travels, and an older one
    /// never replaces a newer choice made here.
    func testNewerChoiceWinsAndAClearTravels() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try side(root, "MacA"), b = try side(root, "MacB")
        let workA = try await a.profiles.cloudImportLoginProfile(profile()), localA = try await a.profiles.cloudImportLoginProfile(profile("local-account"))
        var portableWork = workA; portableWork.configDir = ""
        var portableLocal = localA; portableLocal.configDir = ""
        let workB = try await b.profiles.cloudImportLoginProfile(portableWork), localB = try await b.profiles.cloudImportLoginProfile(portableLocal)
        try await b.profiles.setLevel(.app, provider: "claude", id: localB.id)
        try await Task.sleep(nanoseconds: 5_000_000)
        try await a.profiles.setLevel(.app, provider: "claude", id: workA.id)
        let newer = try await a.profiles.cloudRouting(workA)
        XCTAssertNotNil(newer.edited?["app"])
        let v1 = try await b.profiles.cloudImportRouting(newer, profile: workB)
        XCTAssertEqual(v1, .applied, "the newer choice on the other Mac wins")
        let v2 = try await b.profiles.snapshot().levels.app["claude"]
        XCTAssertEqual(v2, workB.id)
        let v3 = try await b.profiles.cloudRoutingSettled(newer, profile: workB)
        XCTAssertTrue(v3)
        try await Task.sleep(nanoseconds: 5_000_000)
        try await a.profiles.setLevel(.app, provider: "claude", id: nil)
        let cleared = try await a.profiles.cloudRouting(workA)
        XCTAssertFalse(cleared.app)
        XCTAssertFalse(cleared.carriesNothing, "a cleared choice still travels")
        let v4 = try await b.profiles.cloudImportRouting(cleared, profile: workB)
        XCTAssertEqual(v4, .applied)
        let v5 = try await b.profiles.snapshot().levels.app["claude"]
        XCTAssertNil(v5, "the clear reaches the other Mac")
        try await Task.sleep(nanoseconds: 5_000_000)
        try await b.profiles.setLevel(.app, provider: "claude", id: localB.id)
        let v6 = try await b.profiles.cloudImportRouting(newer, profile: workB)
        XCTAssertEqual(v6, .alreadyPresent, "an older choice never replaces a newer one here")
        let v7 = try await b.profiles.snapshot().levels.app["claude"]
        XCTAssertEqual(v7, localB.id)
        let v8 = try await b.profiles.cloudRoutingSettled(newer, profile: workB)
        XCTAssertTrue(v8)
    }

    func testSourcePublishesRoutingWithoutCredentialSlots() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try side(root, "MacA"), b = try side(root, "MacB")
        let selected = try await a.profiles.cloudImportLoginProfile(profile())
        try await choose(a, profile: selected)
        let source = BackendCloudProviderLogins(profiles: a.profiles, vault: a.vault)
        let records = try await source.capture()
        let record = try XCTUnwrap(records.first { $0.recordId == selected.id })
        let value = try BackendCloudSecretsRecords.decode(BackendCloudProviderLogins.Value.self, record, source: "provider-logins", domain: .app)
        XCTAssertTrue(value.slots.isEmpty)
        XCTAssertFalse(value.needsSignIn)
        XCTAssertTrue(value.profile.configDir.isEmpty)
        XCTAssertEqual(value.routing?.projects, ["~/Projects/Work"])
        let destination = BackendCloudProviderLogins(profiles: b.profiles, vault: b.vault)
        let outcome = try await destination.merge(record)
        XCTAssertEqual(outcome, .applied)
        let levels = try await b.profiles.snapshot().levels
        XCTAssertEqual(levels.app["claude"], selected.id)
        XCTAssertEqual(levels.projects[b.home.appendingPathComponent("Projects/Work").path]?["claude"], selected.id)
        XCTAssertEqual(levels.seats["lead:project-work"]?["claude"], selected.id)
        let verified = try await destination.verify(record, outcome: outcome)
        XCTAssertTrue(verified)
    }

    func testTraversalRoutingIsRejectedBeforeAnyPlacement() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let b = try side(root, "MacB")
        let selected = try await b.profiles.cloudImportLoginProfile(profile())
        let malformed = BackendCloudAccountRouting(app: true, projects: ["~/../outside"], seats: [])
        XCTAssertThrowsError(try malformed.validate())
        do {
            _ = try await b.profiles.cloudImportRouting(malformed, profile: selected)
            XCTFail("A path outside home must be refused")
        } catch {}
        let levels = try await b.profiles.snapshot().levels
        XCTAssertTrue(levels.app.isEmpty && levels.projects.isEmpty && levels.seats.isEmpty)
        let value = BackendCloudProviderLogins.Value(profile: profile(), slots: [:], needsSignIn: false, routing: malformed)
        let record = try BackendCloudSecretsRecords.record("provider-logins", selected.id, .app, value)
        let destination = BackendCloudProviderLogins(profiles: b.profiles, vault: b.vault)
        do {
            try await destination.validate(record)
            XCTFail("The sealed source must also refuse a traversal route")
        } catch {}
    }
}
