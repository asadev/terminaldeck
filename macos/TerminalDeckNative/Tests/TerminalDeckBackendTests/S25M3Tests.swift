import CoreVideo
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec, lane m3: reaching the Mac before sign-in, phones, guests, the account door. One test per repair.
@Suite("S25 m3")
struct S25M3Tests {
    private actor Gate {
        private(set) var entered = 0
        private(set) var calls: [String] = []
        private var released = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            entered += 1
            if !released { await withCheckedContinuation { waiters.append($0) } }
        }
        func release() { released = true; for waiter in waiters { waiter.resume() }; waiters = [] }
        func note(_ call: String) { calls.append(call) }
    }
    private func until(_ condition: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NativeRPCError(code: "fixture-timeout", message: "The fixture did not finish.")
    }
    private func context(_ kind: BackendRemoteDeviceKind, level: BackendINT2PhoneAccessLevel = .full, connection: UUID = UUID(),
                         device: String = "phone-1") -> BackendRemoteHostContext {
        .init(connectionID: connection, deviceID: device, kind: kind, address: "fixture", peerPublicKey: nil, claimedCapabilities: [],
              reach: .init(kind: kind, unrestricted: kind == .mine, folders: ["/Projects/Phone"], accounts: nil, drivesWindows: false), phoneAccess: level)
    }
    private func message(_ json: String) throws -> BackendRemoteClientMessage { .init(try NativeRPCValue.parseJSON(Data(json.utf8))) }

    // MARK: [64365ae7f644] [e9941bce9df1]

    /// The answer of the helper's door to one password while `busy` is still being answered.
    private func passwordBeside(_ busy: String) async throws -> Bool {
        let gate = Gate()
        let receiver = BackendMacReachRequest { command, _ in
            if command == "password" { await gate.note(command) } else { await gate.wait() }
            return Data()
        }
        receiver.request(busy, id: UUID().uuidString, payload: Data()) { _, _ in }
        try await until { await gate.entered == 1 }
        let payload = try NativeRPCValue.object([.init("expiresAt", .number(ProcessInfo.processInfo.systemUptime + 1.5)),
            .init("password", .string("fixture"))]).encodedJSON()
        let typed: Bool = await withCheckedContinuation { continuation in
            receiver.request("password", id: UUID().uuidString, payload: payload) { data, _ in continuation.resume(returning: data != nil) }
        }
        let calls = await gate.calls
        #expect(calls == (typed ? ["password"] : []))
        await gate.release()
        return typed
    }
    @Test func aPasswordPassesBesideAPictureAndNeverBesideInput() async throws {
        for read in ["frame", "rows", "status", "cursor"] { #expect(try await passwordBeside(read), "refused beside \(read)") }
        for change in ["input", "open", "wake"] { #expect(try await passwordBeside(change) == false, "typed beside \(change)") }
    }

    // MARK: [962555d3cb44] [77a04ac3df03]

    private actor StillScreen {
        let id = UUID()
        private(set) var since: [Double] = []
        func request(_ command: String, _ value: NativeRPCValue) throws -> Data {
            guard command == "frame" else { return Data() }
            since.append(value["since"].number ?? -1)
            if value["since"].number == 7 { return Data() }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(nil, 4, 2, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer else { throw CancellationError() }
            return try BackendMacReachPixels.encode(buffer, capturedAt: 7)
        }
    }
    @Test func aWatchTellsTheHelperWhichPictureItHas() async throws {
        let screen = StillScreen()
        let stream = BackendMacReachStream(display: "mac:main", agent: { .init(id: screen.id) { command, value, _ in try await screen.request(command, value) } })
        guard case .pixels(let first) = await stream.pixels(within: 0) else { Issue.record("No first picture"); return }
        #expect(first.capturedAt == 7)
        guard case .unchanged = await stream.pixels(within: 0) else { Issue.record("A still screen is not a new picture"); return }
        #expect(await screen.since == [0, 7])
        await stream.stop()
    }

    // MARK: [reviewer-1]

    /// Three failed screenshots say "ended", but the view that still waits for the direct screen may ask again.
    @Test func screenshotsThatFailedShowAgainWhenTheViewStays() async throws {
        actor Shots {
            private var tries = 0
            let picture: Data
            init(_ picture: Data) { self.picture = picture }
            func take() throws -> Data {
                tries += 1
                if tries <= 3 { throw NativeRPCError(code: "gone", message: "The device is gone.") }
                return picture
            }
        }
        // A 2 x 2 picture.
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let canvas = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let png = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(canvas.makeImage()), nil)
        #expect(CGImageDestinationFinalize(target))
        let shots = Shots(png as Data)
        let stream = BackendPhoneDeviceStillStream(interval: 10) { try await shots.take() }
        guard case .ended = await stream.pixels(within: 1) else { Issue.record("Three failures end the pictures"); return }
        #expect(await stream.endReason() == "The device is gone.")
        guard case .pixels = await stream.pixels(within: 1) else { Issue.record("The next good picture is shown"); return }
        await stream.stop()
        guard case .ended = await stream.pixels(within: 0) else { Issue.record("Stopped is stopped"); return }
    }

    // MARK: [a3068c38890b]

    /// A chat longer than one stored read is read back to its real beginning, without a gap and without a repeat.
    @Test func aLongChatIsReadBackToItsBeginning() async throws {
        let stored = (1...1300).map { number in
            HootChatEvent(conversationID: "conv-1", turnID: "turn-1", sequence: number, provider: .codex,
                          record: .text(.message, id: "m\(number)", "Line \(number)"), at: 1).wireValue
        }
        @Sendable func snapshot(_ rows: [NativeRPCValue]) -> NativeRPCValue {
            .object([.init("conversationId", .string("conv-1")), .init("sequence", .number(1300)), .init("events", .array(rows))])
        }
        let newest = snapshot(Array(stored.suffix(BackendPhoneChats.storedPage)))
        var engine = BackendPhoneChats.Engine(read: { _ in newest }, isChat: { _ in true }, say: { _, _ in }, interrupt: { _ in },
            answer: { _, _, _ in }, start: { _ in throw NativeRPCError(code: "unused", message: "unused") })
        engine.readAfter = { _, sequence in snapshot(Array(stored.dropFirst(sequence).prefix(BackendPhoneChats.storedPage))) }
        let chats = BackendPhoneChats(engine: engine, host: .init(send: { _, _ in }, stillSees: { _, _ in true }, admitStarted: { _, _ in }), beat: .zero)
        func numbers(_ page: BackendRemoteServerMessage) -> [Int] { (page.value["events"].elements ?? []).compactMap { $0["sequence"].number.map { Int($0) } } }
        var page = try await chats.conversation("chat-1")
        var seen = numbers(page), first = Int(try #require(page.value["first"].number))
        #expect(seen.last == 1300 && first == seen[0] - 1 && first > 0)
        for _ in 0..<20 where first > 0 {
            page = try await chats.conversation("chat-1", before: first)
            #expect(page.value["older"].bool == true)
            seen = numbers(page) + seen
            let next = Int(try #require(page.value["first"].number))
            #expect(next < first)
            first = next
        }
        #expect(first == 0 && seen == Array(1...1300))
    }

    // MARK: [b7b1384f4fc4]

    @Test func onlyTheOwnersOwnDevicesHearWhatIsBusyByName() async throws {
        let stream = BackendPhoneActivity(reader: BackendSystemActivity(), beat: .seconds(60)) { _, _ in }
        let watch = try message(#"{"t":"activity.watch","top":true}"#)
        let own = try #require(try await stream.handle(watch, context: context(.mine)).first)
        #expect(own.value["topMemory"] != .missing)
        for asker in [context(.guest), context(.mine, level: .hoot)] {
            let frame = try #require(try await stream.handle(watch, context: asker).first)
            #expect(frame.value["memory"]["total"].number != nil, "the totals stay")
            #expect(frame.value["topCPU"] == .missing && frame.value["topMemory"] == .missing)
        }
        await stream.stop()
    }

    // MARK: [10d7e5680d59]

    /// Browsing led a guest to folders where Start is always refused: only the owner's own devices are offered it.
    @Test func choosingAFolderIsOfferedToTheOwnersDevicesOnly() {
        #expect(BackendPhoneFolders(home: "/Users/fixture").feature().policy == .ownerOnly)
    }

    // MARK: [6d59b805b769]

    @Test func aRemovedPhoneIsForgottenAndHearsNoTestAlert() async throws {
        actor Devices {
            var approved = true, removed = false, posted = 0
            func set(approved: Bool, removed: Bool) { self.approved = approved; self.removed = removed }
            func post() { posted += 1 }
        }
        let devices = Devices()
        var host = BackendPhonePush.Host(mayHear: { _, _ in true }, relay: { ("HOSTID", Data(repeating: 7, count: 32), URL(string: "https://relay.example")!) },
            post: { url, _, _ in
                if url.path.hasSuffix("/status") { return (200, Data(#"{"ok":true,"apns":true,"fcm":false}"#.utf8)) }
                await devices.post()
                return (200, Data(#"{"ok":true,"apns":true,"fcm":false,"results":[{"mailbox":true,"apns":"sent","fcm":"off"}]}"#.utf8))
            }, macName: "Studio")
        host.approved = { _ in await devices.approved }
        host.removed = { _ in await devices.removed }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("s25-m3-alerts-" + UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let push = BackendPhonePush(file: file, host: host)
        let key = BackendRemoteTrustStorage.base64URL(Data(repeating: 9, count: 32))
        _ = try await push.handle(try message(#"{"t":"push.register","mailbox":"\#(String(repeating: "ab", count: 16))","key":"\#(key)","platform":"ios"}"#), context: context(.mine))
        let test = BackendPhonePush.Notice(kind: .needsYou, session: "test", agent: "Terminal Deck", title: "Test", folder: "")
        #expect(await push.notify(test, only: "phone-1") == 1)
        // Not let in at the moment (an account phone after a restart): no alert, its registration stays.
        await devices.set(approved: false, removed: false)
        #expect(await push.notify(test, only: "phone-1") == 0)
        #expect(await push.rows().count == 1)
        // Removed: nothing is sent, and its key leaves the file.
        await devices.set(approved: false, removed: true)
        #expect(await push.notify(test, only: "phone-1") == 0)
        #expect(await push.rows().isEmpty)
        #expect(await devices.posted == 1)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(key))
    }

    // MARK: [d159f7bf5530] [909ad88ee9b4]

    private actor Account: BackendReachAccountService {
        nonisolated let phone = StaticKeyPair.generate()
        private(set) var fetches = 0, withdrawals = 0, listed = false
        private var offline = false, devices: [BackendReachRosterDevice] = []
        private var holdPublish: Gate?
        func set(offline: Bool) { self.offline = offline }
        func set(devices: [BackendReachRosterDevice]) { self.devices = devices }
        func hold(_ gate: Gate) { holdPublish = gate }
        func signedInAccount() async -> String? { "acct-A" }
        func reachEntitled() async throws -> Bool { true }
        func machineDeviceId() async -> String? { BackendReachAccountTests.macId }
        func roster() async throws -> BackendReachRoster {
            fetches += 1
            return .init(account: "acct-A", version: "1", devices: devices)
        }
        func relayToken() async throws -> BackendReachRelayToken { .init(token: "a.b.c", expiresAtMs: Date().timeIntervalSince1970 * 1000 + 900_000) }
        func publish(_ presence: BackendReachPresenceRecord) async throws {
            if let gate = holdPublish { holdPublish = nil; await gate.wait() }
            listed = true
        }
        func withdraw(deviceId: String) async throws {
            withdrawals += 1
            if offline { throw URLError(.notConnectedToInternet) }
            listed = false
        }
        func removeDevice(_ deviceId: String) async throws {}
    }
    private struct Door {
        let account = Account(), relay = BackendReachAccountTests.FakeRelay(), clock = BackendReachAccountTests.Clock()
        let gate: BackendReachAccountGate, presence: BackendReachPresence
        init() {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("s25-m3-reach-" + UUID().uuidString + ".noindex")
            let clock = self.clock
            let gate = BackendReachAccountGate(directory: directory, service: account, notices: BackendReachAccountTests.Notices(),
                                               inputGuard: BackendReachAccountTests.inputGuard(posted: false), now: { clock.now() })
            self.gate = gate
            presence = BackendReachPresence(gate: gate, service: account, relay: relay, host: { .init(hostId: "HOST", hostKey: "k", name: "Studio Mac") })
        }
    }
    @Test func switchedOffWhileOfflineIsAskedAgainUntilTheAccountKnows() async throws {
        let door = Door()
        try await door.gate.setEnabled(true)
        #expect(await door.presence.sync() == .published)
        await door.account.set(offline: true)
        try await door.gate.setEnabled(false)
        #expect(await door.presence.sync() == .off)
        #expect(await door.account.listed, "the request did not arrive")
        await door.account.set(offline: false)
        #expect(await door.presence.sync() == .off)
        #expect(await !door.account.listed)
        let asked = await door.account.withdrawals
        #expect(await door.presence.sync() == .off)
        #expect(await door.account.withdrawals == asked, "confirmed: not asked again")
    }
    @Test func aPublishOvertakenByTheSwitchIsTakenBack() async throws {
        let door = Door(), held = Gate()
        try await door.gate.setEnabled(true)
        await door.account.hold(held)
        let publishing = Task { await door.presence.sync() }
        try await until { await held.entered == 1 }
        try await door.gate.setEnabled(false)
        #expect(await door.presence.sync() == .off)
        await held.release()
        #expect(await publishing.value == .off)
        #expect(await !door.account.listed && !door.relay.attached)
    }

    @Test func aKnownPhoneIsNotHeldUpAndANewOneIsFoundAtOnce() async throws {
        let door = Door(), host = BackendSealedIdentity.generate(), newcomer = StaticKeyPair.generate()
        func frame(_ key: StaticKeyPair) throws -> Data {
            BackendRelayPacketCodec.withSealedVersion(try SealedHandshake.start(deviceStatic: key, responderStaticPublic: host.publicKey).message)
        }
        let phone = BackendReachRosterDevice(deviceId: BackendReachAccountTests.phoneId, label: "iPhone", platform: "ios", reachKey: door.account.phone.publicKey)
        await door.account.set(devices: [phone])
        try await door.gate.setEnabled(true)
        let entrance = BackendReachAccountDoor(gate: door.gate)
        _ = try await entrance.answer(identity: host, frame: try frame(door.account.phone))
        #expect(await door.account.fetches == 1)
        door.clock.advance(30_000)
        _ = try await entrance.answer(identity: host, frame: try frame(door.account.phone))
        #expect(await door.account.fetches == 1, "a phone on the held list waits for nothing")
        // Signed in after the list was read: found by its first knock, not up to a minute later.
        await door.account.set(devices: [phone, .init(deviceId: BackendReachAccountTests.otherId, label: "iPad", platform: "ios", reachKey: newcomer.publicKey)])
        let opened = try await entrance.answer(identity: host, frame: try frame(newcomer))
        #expect(opened.admission.deviceId == BackendReachAccountTests.otherId)
        #expect(await door.account.fetches == 2)
        // A key of nobody asks at most once in ten seconds.
        for _ in 0..<3 {
            await #expect(throws: BackendReachFailure.refused(.unknownDevice)) {
                _ = try await entrance.answer(identity: host, frame: try frame(StaticKeyPair.generate()))
            }
        }
        #expect(await door.account.fetches == 2)
        // A removal still counts at once.
        await door.gate.devicesRemoved([BackendReachAccountTests.phoneId], version: "2")
        await #expect(throws: BackendReachFailure.refused(.unknownDevice)) {
            _ = try await entrance.answer(identity: host, frame: try frame(door.account.phone))
        }
    }

    // MARK: [b37f8168e041]

    /// A program on the SSH port with a host key of its own: it speaks the protocol up to the client's "new keys",
    /// which the client sends only once it has taken the host key (and only after that anything secret).
    private final class FakeSSHD: @unchecked Sendable {
        let port: Int
        let keyLine: String
        private let listener: Int32
        private let key = Curve25519.Signing.PrivateKey()
        private let lock = NSLock()
        private var trusted = false
        private let finished = DispatchSemaphore(value: 0)
        private var blob: [UInt8] {
            var writer = BackendNodelessSSHWriter(); writer.string("ssh-ed25519"); writer.string(Array(key.publicKey.rawRepresentation)); return writer.bytes
        }
        init() throws {
            var blob = BackendNodelessSSHWriter(); blob.string("ssh-ed25519"); blob.string(Array(key.publicKey.rawRepresentation))
            keyLine = "ssh-ed25519 " + Data(blob.bytes).base64EncodedString() + " root@fixture\n"
            listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
            address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
            let descriptor = listener
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            guard bound == 0, Darwin.listen(descriptor, 1) == 0 else { throw NativeRPCError(code: "fixture", message: "No loopback port.") }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
            port = Int(UInt16(bigEndian: address.sin_port))
            Thread.detachNewThread { [self] in serve(); finished.signal() }
        }
        /// Whether the client took this server for the Mac's own.
        func wasTrusted() -> Bool { _ = finished.wait(timeout: .now() + 10); return lock.withLock { trusted } }
        private func serve() {
            let fd = Darwin.accept(listener, nil, nil)
            Darwin.close(listener)
            guard fd >= 0 else { return }
            defer { Darwin.close(fd) }
            var quiet: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &quiet, socklen_t(MemoryLayout<Int32>.size))
            func send(_ bytes: [UInt8]) { _ = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } }
            func read(_ count: Int) -> [UInt8]? {
                var out: [UInt8] = []
                while out.count < count {
                    var piece = [UInt8](repeating: 0, count: count - out.count)
                    let got = Darwin.read(fd, &piece, piece.count)
                    guard got > 0 else { return nil }
                    out += piece.prefix(got)
                }
                return out
            }
            func packet() -> [UInt8]? {
                guard let head = read(5) else { return nil }
                let length = head[..<4].reduce(0) { $0 << 8 | Int($1) }, padding = Int(head[4])
                guard length > padding, let rest = read(length - 1) else { return nil }
                return Array(rest.prefix(length - 1 - padding))
            }
            var packets = BackendNodelessSSHPackets()
            let version = "SSH-2.0-Fixture"
            send(Array((version + "\r\n").utf8))
            var line: [UInt8] = []
            while line.last != 10 { guard let byte = read(1) else { return }; line += byte }
            let client = String(decoding: line.dropLast(2), as: UTF8.self)
            var hello = BackendNodelessSSHWriter()
            hello.byte(20); hello.raw([UInt8](repeating: 3, count: 16)); hello.nameList(["curve25519-sha256"]); hello.nameList(["ssh-ed25519"])
            for _ in 0..<2 { hello.nameList(["aes128-gcm@openssh.com"]) }
            for _ in 0..<2 { hello.nameList(["hmac-sha2-256"]) }
            for _ in 0..<2 { hello.nameList(["none"]) }
            for _ in 0..<2 { hello.nameList([]) }
            hello.bool(false); hello.uint32(0)
            do {
                send(try packets.seal(hello.bytes))
                guard let clientHello = packet(), let start = packet(), start.first == 30 else { return }
                var asked = BackendNodelessSSHReader(start); _ = try asked.byte()
                let theirs = try asked.string(), mine = Curve25519.KeyAgreement.PrivateKey()
                let secret = try mine.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs)).withUnsafeBytes { Array($0) }
                let ours = Array(mine.publicKey.rawRepresentation)
                var exchange = BackendNodelessSSHWriter()
                exchange.string(client); exchange.string(version); exchange.string(clientHello); exchange.string(hello.bytes)
                exchange.string(blob); exchange.string(theirs); exchange.string(ours); exchange.mpint(secret)
                let hash = Array(SHA256.hash(data: Data(exchange.bytes)))
                var signature = BackendNodelessSSHWriter(); signature.string("ssh-ed25519"); signature.string(Array(try key.signature(for: hash)))
                var reply = BackendNodelessSSHWriter(); reply.byte(31); reply.string(blob); reply.string(ours); reply.string(signature.bytes)
                send(try packets.seal(reply.bytes))
                if packet() == [21] { lock.withLock { trusted = true } }
            } catch {}
        }
    }
    @Test func onlyThisMacsOwnSSHServerHearsThePassword() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("s25-m3-ssh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let verifier = BackendRemoteServeSSHVerifier(transport: BackendNodelessSSHAuthTransport(hostKeyDirectory: folder))
        // No key of this Mac, then only another one: the program on the port is not the Mac's server.
        for own in [nil, "ssh-ed25519 " + Data("another key".utf8).base64EncodedString() + "\n"] {
            if let own { try Data(own.utf8).write(to: folder.appendingPathComponent("ssh_host_ed25519_key.pub")) }
            let stranger = try FakeSSHD()
            let answer = try await verifier.verify(username: "fixture", secret: "never sent", method: "password", port: stranger.port, timeoutMilliseconds: 5_000)
            #expect(answer == .noSSHD)
            #expect(!stranger.wasTrusted())
        }
        // The Mac's own key: the exchange goes on.
        let own = try FakeSSHD()
        try Data(own.keyLine.utf8).write(to: folder.appendingPathComponent("ssh_host_ed25519_key.pub"))
        _ = try await verifier.verify(username: "fixture", secret: "fixture", method: "password", port: own.port, timeoutMilliseconds: 5_000)
        #expect(own.wasTrusted())
    }

    // MARK: [b63d872ae977]

    @Test func aMachineThatIsNotLetInAsksMoreAndMoreRarelyAndSaysSo() async throws {
        func most(_ attempts: Int, waiting: Bool = false, refused: Bool = false) -> Int {
            BackendRemoteGuest.retryCeiling(attempts: attempts, awaitingApproval: waiting, refused: refused)
        }
        #expect(most(0, waiting: true) == 2_000 && most(39, waiting: true) == 2_000, "somebody may be approving it now")
        #expect(most(41, waiting: true) == 4_000 && most(10_000, waiting: true) == 300_000)
        #expect(most(0, refused: true) == 1_000 && most(10_000, refused: true) == 300_000)
        #expect(most(0) == 1_000 && most(10_000) == 30_000, "any other lost link as before")

        func phase(_ words: String) async throws -> BackendMachineLinkState {
            let guest = BackendRemoteServeMachinesTestsFixture.guest()
            try await guest.feedForTest(#"{"t":"error","code":"unauthorized","message":"\#(words)"}"#)
            let state = await guest.state()
            await guest.disconnect()
            return state
        }
        #expect(try await phase("This device is waiting to be approved. Approve it in the app on this Mac, then reconnect.").phase == .awaitingApproval)
        let removed = try await phase("This device is not allowed in.")
        #expect(removed.phase == .error && removed.reason == "This device is not allowed in.")
    }
}
