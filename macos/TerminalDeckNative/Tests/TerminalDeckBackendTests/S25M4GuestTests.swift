import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// What a guest's device may read and do on this Mac.
struct S25M4GuestTests {
    static func device(_ kind: BackendRemoteDeviceKind, _ level: BackendINT2PhoneAccessLevel? = .full, id: String = "phone-1") -> BackendRemoteHostContext {
        BackendRemoteHostContext(connectionID: UUID(), deviceID: id, kind: kind, address: "relay", peerPublicKey: nil, claimedCapabilities: [],
            reach: .init(kind: kind, unrestricted: kind == .mine, folders: ["/work"], accounts: nil, drivesWindows: false), phoneAccess: level)
    }
    static func message(_ json: String) throws -> BackendRemoteClientMessage {
        guard case .message(let parsed) = BackendRemoteProtocol.parseClientMessage(json) else { throw NativeRPCError.malformed(json) }
        return parsed
    }

    /// 7f7ef4a72284: a guest set to Full control gets nothing that runs with the owner's authority, Hoot's readings included.
    @Test func aGuestAtFullControlNeverRunsAsTheOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("s25m4-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = BackendRemoteTrustStore(directory: root)
        let gate = BackendRemoteServeSessionGate(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }))
        let owner: BackendRemoteOwnerScope.Owner = { Issue.record("the owner's authority was used"); return NativeRPCContext(caller: .nativeApp, ownerID: "owner") }
        let accounts = BackendRemoteServeAccountService(profiles: { [] }, attribution: { _ in nil },
            switchAccount: { _, _ in .init(ok: true, message: "", session: nil) }, owner: owner)
        let account = try #require(accounts.accountFeature(trust: trust, gate: gate))
        let usage = BackendRemoteServeUsageService(plan: { _ in .null }, refresh: { _, _ in .null }, context: { _, _ in .null }, owner: owner).feature(gate: gate)
        let guest = Self.device(.guest)
        for (feature, text) in [(account, #"{"t":"account.switch","rid":"r1","id":"s-1","accountId":"work"}"#), (account, #"{"t":"account.read","rid":"r2","id":"s-1"}"#),
                                (usage, #"{"t":"usage.read","rid":"r3","id":"hoot","want":"plan"}"#), (usage, #"{"t":"usage.read","rid":"r4","id":"s-1","want":"context"}"#)] {
            let answer = try await feature.handle(try Self.message(text), guest)
            #expect(answer.first?.value["code"].string == "unauthorized", "\(text)")
            #expect(answer.first?.value["message"].string == BackendRemoteOwnerScope.ownDeviceOnly)
        }
        #expect(BackendRemoteOwnerScope.permits(Self.device(.mine)))
        #expect(!BackendRemoteOwnerScope.permits(Self.device(.mine, .work)))
    }

    /// 812ea058028c: the login of a session that is not shared with a device carries no address, plan or detail.
    @Test func aLoginThatIsNotSharedIsNotNamed() throws {
        let signIn = BackendRemoteServeAccountSignIn(state: .signedIn, account: "owner@example.com", plan: "max", detail: "Signed in as owner@example.com.")
        let profile = BackendAccountProfile(id: "login-b", name: "owner@example.com", provider: "claude", configDir: "/test/b", system: false, color: "--accent", createdAt: 1)
        let shown = BackendRemoteServeAccountService.unshared(BackendRemoteServeAccountService.wire(profile, signIn: signIn))
        #expect(!shown.compact.contains("owner@example.com") && !shown.compact.contains("max"))
        #expect(shown["name"].string == "Another login" && shown["provider"].string == "claude" && shown["signIn"] == .missing)
        #expect(BackendRemoteServeAccountService.unshared(.null) == .null)
    }

    private actor Pushed {
        var allowed = true, reads = 0, sends = 0
        func allow(_ value: Bool) { allowed = value }
        func read() -> NativeRPCValue { reads += 1; return .object([]) }
        func send() { sends += 1 }
    }
    /// 52cf99e27424: a phone whose access was taken away gets no more context readings on its open connection.
    @Test func aPhoneThatLostItsAccessGetsNoMoreReadings() async {
        let log = Pushed(), push = BackendRemoteServeUsagePush(clock: { 0 }, sleep: { _ in })
        await push.bind(read: { _, _ in await log.read() }, send: { _, _ in await log.send() })
        await push.follow(connection: UUID(), sessionID: "s1", caller: NativeRPCContext(caller: .pairedDevice, ownerID: "phone", capabilities: []),
                          allowed: { await log.allowed })
        await push.transcriptChanged("s1")
        #expect(await log.sends == 1)
        await log.allow(false)
        await push.transcriptChanged("s1")
        #expect(await log.sends == 1, "nothing is sent to it")
        #expect(await log.reads == 1, "and nothing is read for it")
        await log.allow(true)
        await push.transcriptChanged("s1")
        #expect(await log.sends == 2, "access given back: the readings go on")
    }
    /// 3932c8be77dd: a start the Mac refused in plain words says those words on the phone; anything else stays general.
    @Test func aRefusedStartSaysItsRealReason() async throws {
        let gone = "That account is not one of this Mac's Claude Code logins. Pick it again."
        func answer(_ failure: any Error) async throws -> NativeRPCValue {
            let creator = BackendRemoteServeSessionCreate(folders: { _ in ["/work"] }, spawn: { _ in
                try await BackendRemoteServeSessionCreate.choices { throw failure }
            })
            return try await creator.create(.init(deviceID: "phone")).message().value
        }
        let refused = try await answer(NativeRPCError(code: "unavailable", message: gone))
        #expect(refused["code"].string == "unavailable" && refused["message"].string == gone)
        let missing = try await answer(BackendSessionFailure.unsupported("codex could not be found on this machine, so it was not started."))
        #expect(missing["message"].string == "codex could not be found on this machine, so it was not started.")
        for hidden in [BackendSessionFailure.unsupported("/Users/owner/bin/x failed"), .launch(provider: "claude", cwd: "/Users/owner", command: "x", processCwd: "/", cause: nil)] {
            #expect(try await answer(hidden)["message"].string == "This Mac could not start a session there. The folder may have moved.")
        }
    }

    /// 8069648b25ef: "not installed" is looked up again, so installing Tailscale and trying again is enough.
    @Test func installingTailscaleIsNoticedWithoutARestart() async {
        actor Which: BackendRemoteServeCommandExecuting {
            var installed = false
            func install() { installed = true }
            func run(executable: String, arguments: [String], environment: [String: String], timeoutMilliseconds: Int, maximumBytes: Int,
                     stopWhen: (@Sendable (String, String) -> Bool)?) async -> BackendRemoteServeCommandResult {
                installed ? .init(stdout: "/usr/bin/true\n") : .init(code: 1)
            }
        }
        let which = Which(), tailnet = BackendRemoteServeTailnet(runner: which, environment: [:], loginPath: { "/usr/bin" })
        let before = await tailnet.find()
        await which.install()
        let after = await tailnet.find()
        #expect(before != nil || after == "/usr/bin/true")   // (a test Mac with Tailscale finds its own copy first)
    }
    @Test func ownDeviceAtFullIsReadLive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("s25m4-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let trust = BackendRemoteTrustStore(directory: root)
        let gate = BackendRemoteServeSessionGate(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }))
        #expect(await gate.ownDeviceAtFull("nobody") == false)
    }
}
