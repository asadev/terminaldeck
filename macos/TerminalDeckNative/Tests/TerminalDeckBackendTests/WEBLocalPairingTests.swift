import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Local web pairing", .serialized)
struct WEBLocalPairingTests {
    private actor Capture {
        var frames: [NativeRPCValue] = []
        func receive(_ text: String) throws { frames.append(try NativeRPCValue.parseJSON(Data(text.utf8))) }
    }
    private func withTrust(_ run: (BackendRemoteTrustStore, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WEBPair-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let trust = BackendRemoteTrustStore(directory: directory)
        try await trust.open()
        do { try await run(trust, directory); await trust.close() }
        catch { await trust.close(); throw error }
    }
    private func hello(_ token: String) -> String {
        NativeRPCValue.object([.init("t", .string("hello")), .init("protocol", .number(1)), .init("token", .string(token)),
            .init("device", .object([.init("name", .string("Test browser")), .init("platform", .string("web"))])),
            .init("capabilities", .array([.string("device.access")]))]).compact
    }

    @Test func offersAreRandomSingleUseExpireAndCancelIndependentlyOfPhoneCodes() throws {
        var offers = BackendRemoteLocalWebPairing()
        let first = try offers.create(now: 0), second = try offers.create(now: 0)
        #expect(first.token.utf8.count == 43)
        let distinct = first.token != second.token
        #expect(distinct)
        let outcomes = [offers.consume(String(repeating: "x", count: 43), now: 1),
            offers.consume(first.token, now: 2), offers.consume(first.token, now: 3), offers.consume(second.token, now: 60_000)]
        #expect(outcomes == [false, true, false, false])
        let third = try offers.create(now: 60_001)
        offers.cancel()
        let cancelled = offers.consume(third.token, now: 60_002)
        #expect(!cancelled)
    }

    @Test func localApprovalUsesOrdinaryPersistentTrustAndRespectsRevoke() async throws {
        try await withTrust { trust, _ in
            let phone = try await trust.createPairingOffer()
            let offer = try await trust.createLocalWebOffer()
            let issued = try await trust.redeemLocalWeb(offer.token, name: "Safari")
            let id = issued.device.id
            #expect(issued.device.approved && issued.device.platform == "web")
            #expect(await trust.kindOf(id) == .mine)
            #expect(await trust.phoneAccess(id) == .full)
            let verifiedID = try await trust.verify(issued.credential, address: "localhost", peerKey: nil).id
            #expect(verifiedID == id)
            let pairedPhone = try await trust.redeem(phone.token, name: "Phone", address: "relay", publicKey: nil)
            #expect(!pairedPhone.device.approved)
            do { _ = try await trust.redeemLocalWeb(offer.token, name: "Replay"); Issue.record("Bootstrap was reusable") } catch {}
            try await trust.setPhoneAccess(id, level: .look)
            #expect(await trust.phoneAccess(id) == .look)
            do { try await trust.requirePhoneAccess(id, message: "create"); Issue.record("Look allowed a mutation") } catch {}
            _ = try await trust.revoke(id)
            do { _ = try await trust.verify(issued.credential, address: "localhost", peerKey: nil); Issue.record("Revoked browser authenticated") } catch {}
        }
    }

    /// Every direct connection has this Mac's own address: a removed browser that keeps trying locks out itself only.
    @Test func aStaleSignInOnTheDirectPathNeverLocksTheOthersOut() async throws {
        try await withTrust { trust, _ in
            var issued: [BackendRemoteCredential] = []
            for name in ["Old browser", "Laptop"] {
                issued.append(try await trust.redeemLocalWeb(try await trust.createLocalWebOffer().token, name: name))
            }
            _ = try await trust.revoke(issued[0].device.id)
            func refusal(_ credential: String, _ address: String = "127.0.0.1") async -> String? {
                do { _ = try await trust.verify(credential, address: address, peerKey: nil); return nil }
                catch BackendRemoteTrustFailure.denied(let why) { return why } catch { return "\(error)" }
            }
            for _ in 0 ..< 6 { _ = await refusal(issued[0].credential) }
            #expect(await refusal(issued[0].credential) == "Too many failed attempts. Try again later.")
            #expect(await refusal(issued[1].credential) == nil, "another device is not locked out with it")
            // Devices this Mac does not know still share one count, and lock out nobody it knows.
            var last: String?
            for n in 0 ..< 6 { last = await refusal("AAAAAAAAAAAAAAAAAAAA\(n)A.AAAA") }
            #expect(last == "Too many failed attempts. Try again later.")
            #expect(await refusal(issued[1].credential) == nil)
            // An address of its own keeps its own count, as before.
            for n in 0 ..< 6 { _ = await refusal("AAAAAAAAAAAAAAAAAAAA\(n)A.AAAA", "100.64.0.9") }
            #expect(await refusal(issued[1].credential, "100.64.0.9") == "Too many failed attempts. Try again later.")
        }
    }

    @Test func aStrangersKeyIsRefusedAndNeverLocksTheNamedDeviceOut() async throws {
        try await withTrust { trust, _ in
            let mine = Data(repeating: 7, count: 32), stranger = Data(repeating: 8, count: 32)
            let offer = try await trust.createPairingOffer()
            let paired = try await trust.redeem(offer.token, name: "Phone", address: "relay:mine", publicKey: mine)
            _ = try await trust.approve(paired.device.id, kind: .mine)
            for n in 0 ..< 6 {
                do { _ = try await trust.verify(paired.device.id + ".AAAA", address: "relay:stranger-\(n)", peerKey: stranger); Issue.record("A stranger's key was let in") } catch {}
            }
            // Even the right password does not pass with a foreign key.
            do { _ = try await trust.verify(paired.credential, address: "relay:stranger", peerKey: stranger); Issue.record("A foreign key was let in") } catch {}
            let back = try await trust.verify(paired.credential, address: "relay:mine", peerKey: mine).id
            #expect(back == paired.device.id)
        }
    }

    @Test func bootstrapRequiresListenerProvenLocalOriginAndReconnectUsesOrdinaryHello() async throws {
        try await withTrust { trust, directory in
            let capture = Capture(), clock = INT2PhoneHostClock()
            let host = BackendRemoteHost(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }),
                state: NativeStateStore(), home: directory.path, hostName: "Test", appVersion: "test", privateRoots: [],
                sleep: { try await clock.sleep($0) }, clock: { clock.now() })
            try await host.start()
            do {
                let offer = try await trust.createLocalWebOffer()
                let remote = try #require(await host.accept(.init(address: "relay", send: { try await capture.receive($0) }, close: { _, _ in })))
                await host.receive(remote, text: hello(offer.token))
                #expect(await trust.listDevices().isEmpty)
                let local = try #require(await host.accept(.init(address: "127.0.0.1", localWebBootstrap: true,
                    send: { try await capture.receive($0) }, close: { _, _ in })))
                await host.receive(local, text: hello(offer.token))
                let frame = try #require(await capture.frames.first { $0["t"].string == "welcome" })
                let credential = try #require(frame["token"].string)
                let browser = try #require(await host.accept(.init(address: "127.0.0.1", send: { try await capture.receive($0) }, close: { _, _ in })))
                await host.receive(browser, text: hello(credential))
                #expect(await host.connections().count == 1)
                let id = try #require(frame["deviceId"].string)
                try await trust.setPhoneAccess(id, level: .hoot)
                await host.phoneAccessChanged(id)
                let access = try #require(await capture.frames.last { $0["t"].string == "device.access" })
                #expect(access["level"].string == "work")
                #expect(access["effectiveLevel"].string == "hoot")
                await host.stop()
            } catch { await host.stop(); throw error }
        }
    }
}
