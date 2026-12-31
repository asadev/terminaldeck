import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Cloud carry: portable launch choices, tabs and AI-app settings")
struct AppCloud2PortableSettingsTests {
    @Test(arguments: [false, true]) func givingTheSameKeysAgainDoesNotLockAnInFlightCapture(changed: Bool) async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let owner = BackendCloudPortableSettingsStore(sourceId: "browser-tabs", stateRoot: root,
            read: {
                entered.continuation.yield()
                for await _ in release.stream { break }
                return Data("{}".utf8)
            }, apply: { _ in .applied }, verify: { _ in true })
        let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 3, count: 32)),
            local: SymmetricKey(data: Data(repeating: 4, count: 32)))
        await owner.use(keys: keys)
        let capture = Task { try await owner.capture() }
        for await _ in entered.stream { break }
        let next = changed ? CloudSecretsStoreKeys(epoch: 2, sharedKey: SymmetricKey(data: Data(repeating: 5, count: 32)),
            local: SymmetricKey(data: Data(repeating: 6, count: 32))) : keys
        await owner.use(keys: next)
        release.continuation.yield(); release.continuation.finish()
        do {
            let records = try await capture.value
            #expect(!changed && records.isEmpty)
        } catch CloudFailure.secretsLocked { #expect(changed, "only an actual key change invalidates the capture") }
        entered.continuation.finish()
    }
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(".app-cloud2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func keyInput(_ name: String, folder: String? = nil) -> NativeRPCValue {
        .object([.init("name", .string(name)), .init("level", .string("full")), .init("askFirst", .bool(false)),
            .init("folders", folder.map { .array([.string($0)]) } ?? .null)])
    }
    private func sealed(_ owner: BackendDeckCoreSecurityAccessKeys, root: URL, home: String) -> BackendCloudPortableSettingsStore {
        .init(sourceId: "ai-app-settings", stateRoot: root,
            read: { try await owner.cloudSettingsBytes(home: home) },
            apply: { try await owner.cloudSettingsApply($0, home: home) },
            verify: { try await owner.cloudSettingsVerify($0, home: home) })
    }
    @Test func settingsArriveSealedWithLocalCredentialsRealClockAndIdleRestart() async throws {
        let clock = ContinuousClock(), root = try scratch()
        let started = clock.now
        defer { try? FileManager.default.removeItem(at: root) }
        let source = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a/remote"))
        let receiver = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b/remote"))
        let made = try await source.create(keyInput("Duet", folder: "/Users/source/Projects"))
        let sourceID = try #require(made["view"]["id"].string)
        _ = try await source.setTasks(id: sourceID, on: .bool(true))
        _ = try await source.setCompact(id: sourceID, on: .bool(false))
        let sourceNotify = try await source.setNotify(id: sourceID, input: .object([.init("mode", .string("webhook")), .init("url", .string("https://callback.example.test/events"))]))
        let local = try await receiver.create(keyInput("Duet", folder: "/Users/receiver/Projects"))
        let localID = try #require(local["view"]["id"].string)
        // Source's later edit wins settings; the receiving Mac keeps its own credential and accepts the source's (30 Dec).
        _ = try await source.setCompact(id: sourceID, on: .bool(false))
        _ = try await source.setTasks(id: sourceID, on: .bool(false))
        _ = try await source.setTasks(id: sourceID, on: .bool(true))
        _ = try await source.create(keyInput("New app"), agentDoor: true)
        let sender = sealed(source, root: root.appendingPathComponent("a/cloud"), home: "/Users/source")
        let destination = sealed(receiver, root: root.appendingPathComponent("b/cloud"), home: "/Users/receiver")
        let common = SymmetricKey(data: Data(repeating: 7, count: 32))
        let aKeys = CloudSecretsStoreKeys(epoch: 1, sharedKey: common, local: SymmetricKey(data: Data(repeating: 8, count: 32)))
        let bKeys = CloudSecretsStoreKeys(epoch: 1, sharedKey: common, local: SymmetricKey(data: Data(repeating: 9, count: 32)))
        await sender.use(keys: aKeys); await destination.use(keys: bKeys)
        let records = try await sender.capture()
        #expect(!records.isEmpty)
        for record in records {
            try await destination.validate(record)
            let outcome = try await destination.merge(record)
            #expect(try await destination.verify(record, outcome: outcome))
        }
        let found = try #require(await receiver.get(id: localID))
        #expect(found["tasks"].bool == true)
        #expect(found["compact"].bool == false)
        #expect(found["folders"].elements?.first?.string == "/Users/receiver/Projects")
        let preservedCredential = await receiver.match(local["key"].string) != nil
        let sourceCredentialAccepted = await receiver.match(made["key"].string)?["id"].string == localID
        #expect(preservedCredential && sourceCredentialAccepted)
        let localNotify = await receiver.notifySettings(id: localID)
        let sameSigningSecret = localNotify?["secret"].string != nil && localNotify?["secret"] == sourceNotify["secret"]
        #expect(sameSigningSecret, "31 Dec: one key signs with one secret on every Mac")
        #expect(await receiver.list().count == 2)
        let linked = try await receiver.create(keyInput("New app"))
        #expect(await receiver.list().count == 2, "Making a key with that name here joins the one that arrived")
        let usableLocalLink = await receiver.match(linked["key"].string) != nil
        #expect(usableLocalLink)
        #expect(linked["view"]["level"].string == "full")
        #expect(linked["view"]["askFirst"].bool == false)
        #expect(linked["view"]["tasks"].bool == true)
        let linkedID = try #require(linked["view"]["id"].string)
        #expect(receiver.permitsLeadDelivery(id: linkedID), "The imported connection keeps the full agent door powers")
        let snapshot = try await source.cloudSettingsBytes(home: "/Users/source")
        let noCredential = !String(decoding: snapshot, as: UTF8.self).contains(made["key"].string ?? "never")
        #expect(noCredential)
        #expect(try await sender.capture() == records, "Idle capture must retain the same record versions")
        let restarted = sealed(receiver, root: root.appendingPathComponent("b/cloud"), home: "/Users/receiver")
        await restarted.use(keys: bKeys)
        for record in records { _ = try await restarted.merge(record) }
        #expect(await receiver.list().count == 2)
        print("AppCloud2PortableSettings live-shape: sealed key settings placed; 2 keys; idle/restart stable; elapsed \(started.duration(to: clock.now))")
    }
    @Test func webhookSettingsForNewNamesKeepTheSendersSigningValueAcrossClaimAndRestart() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let source = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let directory = root.appendingPathComponent("b")
        let receiver = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let made = try await source.create(keyInput("Webhook app"))
        let sourceID = try #require(made["view"]["id"].string)
        let sourceNotify = try await source.setNotify(id: sourceID, input: .object([
            .init("mode", .string("webhook")), .init("url", .string("https://callback.example.test/events"))]))
        let bytes = try await source.cloudSettingsBytes(home: "/Users/a")
        #expect(try await receiver.cloudSettingsApply(bytes, home: "/Users/b") == .applied)
        let row = try #require(await receiver.list().first)
        let id = try #require(row["id"].string)
        let before = try #require(await receiver.notifySettings(id: id))
        // 31 Dec: the service at that address knows one secret, so his other Mac signs with the same one.
        let sameSecret = before["secret"].string != nil && before["secret"] == sourceNotify["secret"]
        #expect(sameSecret)
        let shown = await receiver.list().first?["notify"]
        #expect(shown?["secret"].isNullish != false && shown?["hasSecret"].bool == true, "it is never shown")
        _ = try await receiver.create(keyInput("Webhook app"))
        let claimed = await receiver.notifySettings(id: id)
        let claimKeptLocalValue = claimed?["secret"] == before["secret"]
        #expect(claimKeptLocalValue)
        let reopened = BackendDeckCoreSecurityAccessKeys(directory: directory)
        let after = await reopened.notifySettings(id: id)
        #expect(after?["mode"].string == "webhook")
        let restartKeptLocalValue = after?["secret"] == before["secret"]
        #expect(restartKeptLocalValue)
        // A new secret made on one Mac is a change: it reaches the other one too.
        try await Task.sleep(nanoseconds: 5_000_000)
        let rotated = try await source.rotateWebhookSecret(id: sourceID)
        _ = try await reopened.cloudSettingsApply(source.cloudSettingsBytes(home: "/Users/a"), home: "/Users/b")
        let last = await reopened.notifySettings(id: id)
        let followed = last?["secret"].string != nil && last?["secret"] == rotated["secret"]
        #expect(followed)
        // The list of a version that does not send it: what is here stays.
        let old = try NativeRPCValue.parseJSON(await source.cloudSettingsBytes(home: "/Users/a")).elements ?? []
        let without = old.map { row in row["credentials"].elements.map { held in row.setting("credentials", .array(held.map { $0.removing("signing") })) } ?? row }
        _ = try await reopened.cloudSettingsApply(NativeRPCValue.array(without).encodedJSON(), home: "/Users/b")
        let kept = await reopened.notifySettings(id: id)?["secret"] == last?["secret"]
        #expect(kept)
    }
    @Test func newerLocalSettingsAndLocalRemovalSurviveOlderIncoming() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let source = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("a"))
        let destination = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        _ = try await source.create(keyInput("Duet"))
        let old = try await source.cloudSettingsBytes(home: "/Users/a")
        let local = try await destination.create(keyInput("Duet"))
        let id = try #require(local["view"]["id"].string)
        _ = try await destination.setLevel(id: id, level: .string("look"))
        #expect(try await destination.cloudSettingsApply(old, home: "/Users/b") == .keptBoth)
        #expect(await destination.get(id: id)?["level"].string == "look")
        _ = try await destination.revoke(id: id)
        #expect(try await destination.cloudSettingsApply(old, home: "/Users/b") == .keptBoth)
        let restart = BackendDeckCoreSecurityAccessKeys(directory: root.appendingPathComponent("b"))
        #expect(try await restart.cloudSettingsApply(old, home: "/Users/b") == .keptBoth)
        #expect(await restart.list().isEmpty)
    }
    @Test func tabsKeepOrderProfilesSelectionAndNewerLocalValues() throws {
        let list = BrowserTabList(tabs: [.init(id: "one", url: "https://example.test/a", title: "One", profile: "work"),
            .init(id: "two", url: "https://example.test/b", title: "Two"),
            .init(id: "private", url: "https://example.test/private", isolated: true)], selectedID: "two")
        let now = Date().timeIntervalSince1970 * 1000
        let document = CloudBrowserTabsDocument(list: list, at: now)
        let received = try CloudBrowserTabsDocument.decode(document.encoded())
        #expect(received.list.tabs.map(\.id) == ["one", "two"])
        #expect(received.list.tabs.first?.profile == "work")
        #expect(received.list.selectedID == "two")
        #expect(!received.mayReplace(.init(list: BrowserTabList(tabs: [.init(id: "local")]), at: now + 1)))
        #expect(!received.mayReplace(.init(list: BrowserTabList(), at: now + 1)))
        #expect(received.mayReplace(.init(list: BrowserTabList(), at: 0)))
    }
    @Test func agentLaunchIntentIsPlacedThroughItsRealOwnerWithReceiverHome() async throws {
        let clock = ContinuousClock(), started = ContinuousClock.now
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try BackendTaskConfiguration(persistence: try BackendTaskPersistence(directory: root.appendingPathComponent("a"), ownership: .exclusive), changed: {})
        let b = try BackendTaskConfiguration(persistence: try BackendTaskPersistence(directory: root.appendingPathComponent("b"), ownership: .exclusive), changed: {})
        try await a.start(); try await b.start()
        let input = NativeRPCValue.object([.init("id", .string("reviewer")), .init("name", .string("Reviewer")),
            .init("provider", .string("claude")), .init("defaultProject", .string("/Users/source/Projects/Deck")),
            .init("sourceDirectory", .string("/Users/source/.claude/agents")), .init("sourceFile", .string("/Users/source/.claude/agents/reviewer.md")),
            .init("sourcePath", .string("/Users/source/imports/reviewer.md")), .init("startIn", .string("/Users/source/Projects/Deck")),
            .init("verifyCommand", .string("/Users/source/bin/check")), .init("account", .string("portable-login"))])
        _ = try await a.saveAgent(input)
        _ = try await b.saveAgent(.object([.init("id", .string("reviewer")), .init("name", .string("Reviewer")), .init("provider", .string("claude"))]))
        let values = try await a.cloudLaunchRecords(home: "/Users/source")
        let incoming = try #require(values["reviewer"])
        try await b.cloudLaunchWrite(id: "reviewer", value: incoming["value"], expecting: nil,
            at: incoming["at"].number ?? 0, home: "/Users/receiver")
        let row = try #require(try await b.agent("reviewer"))
        #expect(row["defaultProject"].string == "/Users/receiver/Projects/Deck")
        #expect(row["startIn"].string == "/Users/receiver/Projects/Deck")
        #expect(row["sourcePath"].string == "/Users/receiver/imports/reviewer.md")
        #expect(row["sourceDirectory"].string == "/Users/receiver/.claude/agents")
        #expect(row["verifyCommand"].string == "/Users/receiver/bin/check")
        #expect(row["account"].string == "portable-login")
        #expect(try await a.cloudLaunchRecords(home: "/Users/source") == values, "Idle launch capture keeps the same clock")
        _ = try await b.saveAgent(row.setting("verifyCommand", .string("/Users/receiver/bin/local-check")))
        let receiver = BackendCloudPortableRecords(source: "agent-launch-settings",
            read: { try await b.cloudLaunchRecords(home: "/Users/receiver") },
            write: { id, value, expecting, at in try await b.cloudLaunchWrite(id: id, value: value, expecting: expecting, at: at, home: "/Users/receiver") })
        let incomingBytes = try NativeRPCValue.object(values.keys.sorted().map { .init($0, values[$0]!) }).encodedJSON()
        #expect(try await receiver.apply(incomingBytes) == .alreadyPresent, "Newer here is not a conflict copy (C21)")
        #expect(try await b.agent("reviewer")?["verifyCommand"].string == "/Users/receiver/bin/local-check")
        print("AppCloud2PortableSettings live-shape: agent launch/import placed through owner; elapsed \(started.duration(to: clock.now))")
    }
    @Test func agentLaunchAndImportIntentMapsHomeButNotDeviceOwnership() throws {
        let row = NativeRPCValue.object([.init("id", .string("reviewer")), .init("account", .string("portable-login")),
            .init("defaultProject", .string("/Users/source/Projects/Deck")), .init("startIn", .string("/Users/source/Projects/Deck/src")),
            .init("verifyCommand", .string("/Users/source/bin/check /Users/source/Projects/Deck")),
            .init("sourceDirectory", .string("/Users/source/.claude/agents")), .init("reviewerAgent", .string("reviewer")),
            .init("creatorKeyId", .string("local-owner")), .init("keyInitializedFields", .array([.string("name")]))])
        let portable = BackendCloudAgentLaunchSettings.value(row, home: "/Users/source")
        #expect(portable["account"].string == "portable-login")
        #expect(portable["creatorKeyId"].isNullish && portable["keyInitializedFields"].isNullish)
        #expect(BackendCloudPortableIntent.place(portable["defaultProject"].string!, home: "/Users/receiver") == "/Users/receiver/Projects/Deck")
        #expect(BackendCloudPortableIntent.place(portable["verifyCommand"].string!, home: "/Users/receiver") == "/Users/receiver/bin/check /Users/receiver/Projects/Deck")
    }
    actor WaitingDocument {
        var bytes: Data
        var available: Bool
        let refusal: Bool
        var attempts = 0
        init(_ bytes: Data, available: Bool, refusal: Bool = false) { self.bytes = bytes; self.available = available; self.refusal = refusal }
        func read() -> Data { bytes }
        func set(_ next: Data) { bytes = next }
        func ready() { available = true }
        func apply(_ incoming: Data) throws -> CloudApplyStatus {
            attempts += 1
            guard available else {
                if refusal { throw CloudRecordRefusal(reason: "The agent waits for its project.") }
                throw CloudFailure.unavailable
            }
            bytes = incoming; return .applied
        }
        func verify(_ incoming: Data) -> Bool { bytes == incoming }
    }
    private func waitingStore(_ owner: WaitingDocument, root: URL) -> BackendCloudPortableSettingsStore {
        .init(sourceId: "agent-launch-settings", stateRoot: root,
            read: { await owner.read() }, apply: { try await owner.apply($0) }, verify: { await owner.verify($0) })
    }
    @Test(arguments: [false, true]) func completeArrivalWaitsDurablyThenPlacesWithSourceOffline(refusal: Bool) async throws {
        let root = try scratch(), clock = ContinuousClock(), started = ContinuousClock.now
        defer { try? FileManager.default.removeItem(at: root) }
        let wanted = Data("{\"reviewer\":{\"at\":1,\"value\":{\"defaultProject\":\"${TD_HOME}/Projects/Deck\"}}}".utf8)
        let sourceOwner = WaitingDocument(wanted, available: true)
        let localOwner = WaitingDocument(Data("{}".utf8), available: false, refusal: refusal)
        let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 4, count: 32)), local: SymmetricKey(data: Data(repeating: 5, count: 32)))
        let source = waitingStore(sourceOwner, root: root.appendingPathComponent("source"))
        let localRoot = root.appendingPathComponent("receiver")
        let receiver = waitingStore(localOwner, root: localRoot)
        await source.use(keys: keys); await receiver.use(keys: keys)
        #expect(try await receiver.capture().isEmpty, "A fresh empty owner publishes no account parts")
        let incoming = try await source.capture()
        for part in incoming {
            let outcome = try await receiver.merge(part)
            #expect(outcome == .keptBoth)
            #expect(try await receiver.verify(part, outcome: outcome), "Durable pending custody is verified")
        }
        #expect(try await receiver.capture().isEmpty)
        let restarted = waitingStore(localOwner, root: localRoot)
        await restarted.use(keys: keys)
        // No source call from here: the project/agent appears after the originating Mac went offline.
        await localOwner.ready()
        let placed = try await restarted.capture()
        #expect(await localOwner.read() == wanted)
        let attempts = await localOwner.attempts
        #expect(try await restarted.capture() == placed)
        #expect(await localOwner.attempts == attempts, "Idle capture does not reapply a completed arrival")
        print("AppCloud2PortableSettings pending dependency: retained, restarted, placed with source offline; elapsed \(started.duration(to: clock.now))")
    }
    /// C20: only the newest arrival is kept; a replaced one is neither stored again nor reapplied.
    @Test func replacedArrivalsAreNotKeptOrReapplied() async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 4, count: 32)), local: SymmetricKey(data: Data(repeating: 5, count: 32)))
        func document(_ n: Int) -> Data { Data("{\"item\":{\"at\":\(1000 + n),\"value\":{\"n\":\(100 + n)}}}".utf8) }
        let sourceOwner = WaitingDocument(document(0), available: true), localOwner = WaitingDocument(Data("{}".utf8), available: true)
        let source = waitingStore(sourceOwner, root: root.appendingPathComponent("source"))
        let receiverRoot = root.appendingPathComponent("receiver")
        let receiver = waitingStore(localOwner, root: receiverRoot)
        await source.use(keys: keys); await receiver.use(keys: keys)
        func heldBytes() throws -> Int {
            try FileManager.default.contentsOfDirectory(at: receiverRoot, includingPropertiesForKeys: [.fileSizeKey])
                .reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        }
        var first: [CloudSecretRecord] = [], afterTwo = 0
        for n in 0..<12 {
            await sourceOwner.set(document(n))
            let parts = try await source.capture()
            if n == 0 { first = parts }
            for part in parts {
                let outcome = try await receiver.merge(part)
                #expect(try await receiver.verify(part, outcome: outcome))
            }
            if n == 1 { afterTwo = try heldBytes() }
        }
        #expect(try heldBytes() <= afterTwo + 256, "Held arrivals do not grow with every version")
        let attempts = await localOwner.attempts
        for part in first {
            #expect(try await receiver.merge(part) == .alreadyPresent)
            #expect(try await receiver.verify(part, outcome: .alreadyPresent))
        }
        #expect(await localOwner.read() == document(11))
        #expect(await localOwner.attempts == attempts, "A replaced arrival is not applied again")
    }
    @Test(arguments: ["{}", "[]"]) func anEmptyInitialCollectionPublishesNoParts(document: String) async throws {
        let root = try scratch(); defer { try? FileManager.default.removeItem(at: root) }
        let owner = WaitingDocument(Data(document.utf8), available: true)
        let store = waitingStore(owner, root: root)
        await store.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 4, count: 32)), local: SymmetricKey(data: Data(repeating: 5, count: 32))))
        #expect(try await store.capture().isEmpty)
        #expect(try await store.capture().isEmpty)
    }

}
