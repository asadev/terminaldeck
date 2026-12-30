import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Server guests require the direct link", .serialized)
struct BackendServerDirectGuestTests {
    @Test("a server without the link is refused instead of keeping relay data")
    func oldServerIsRefused() async throws {
        let guest = BackendRemoteServeMachinesTestsFixture.guest()
        try await guest.feedForTest(#"{"t":"welcome","protocol":1,"deviceId":"device-1","deviceName":"Test Mac","token":null,"sessions":[],"capabilities":["create"],"hostKind":"headless","hostPlatform":"linux"}"#)
        let state = await guest.state()
        #expect(state.phase == .error)
        #expect(state.reason == "Update the host on your server to connect directly.")
        #expect(state.sessions.isEmpty)
    }

    @Test("the direct link's messages are handled in the order they came, also around the host's marker")
    func linkMessagesStayInOrder() async throws {
        actor Seen { var texts: [String] = []; func add(_ text: String) { texts.append(text) } }
        for hostOnly in [true, false] {
            let seen = Seen()
            let guest = BackendRemoteGuest(id: "machine-1", secrets: BackendRemoteServeMachinesTestsFixture.secrets(), localName: "Fixture Mac",
                onState: { _ in }, onOutput: { _, text, _ in
                    // Some pieces take longer than the next one: the order must not depend on it.
                    if (Int(text) ?? 0) % 7 == 0 { try? await Task.sleep(for: .milliseconds(2)) }
                    await seen.add(text)
                }, onWelcome: { _ in })
            try await guest.feedForTest(#"{"t":"welcome","protocol":1,"deviceId":"d","deviceName":"Office","token":null,"sessions":[],"capabilities":[]}"#)
            let arrive = await guest.linkForTest(hostOnly: hostOnly)
            for piece in 0..<300 {
                arrive(Data(#"{"t":"output","id":"s-1","data":"\#(piece)"}"#.utf8), .control)
                if piece == 150, !hostOnly { try await guest.feedForTest(#"{"t":"link.moved"}"#) }
            }
            for _ in 0..<500 { if await seen.texts.count >= 300 { break }; try await Task.sleep(for: .milliseconds(10)) }
            #expect(await seen.texts == (0..<300).map(String.init), "link only: \(hostOnly)")
            await guest.disconnect()
        }
    }

    @Test("a server cannot use relay data when this computer has no usable link")
    func serverWithoutUsableLinkIsRefused() async throws {
        let guest = BackendRemoteServeMachinesTestsFixture.guest()
        try await guest.feedForTest(#"{"t":"welcome","protocol":1,"deviceId":"device-1","deviceName":"Test Mac","token":null,"sessions":[],"capabilities":["link.dc2","link.only"],"hostKind":"headless","hostPlatform":"linux"}"#)
        let state = await guest.state()
        #expect(state.phase == .error)
        #expect(state.reason == "Can't reach your server — this network blocks the direct connection.")
        #expect(state.linkPath.isEmpty)
    }
}
