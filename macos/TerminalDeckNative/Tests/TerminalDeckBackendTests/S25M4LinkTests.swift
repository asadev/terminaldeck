import Foundation
import Testing
@testable import TerminalDeckBackend

/// 20c1d099ee76: a message on its way at the instant a direct link ends keeps its place behind the older ones.
struct S25M4LinkTests {
    private static func output(_ n: Int) -> String { #"{"t":"output","id":"s1","data":"\#(n)"}"# }

    @Test(arguments: [false, true]) func aMessageCaughtByTheEndOfALinkStaysInOrder(outbox: Bool) async throws {
        let relay = LinkKeepTests.Relay(), channel = LinkKeepTests.Channel()
        if outbox { channel.accepts = 2 }   // the outbox still holds 2 and 3 when the link ends
        let path = BackendRemoteLinkPath(relay: { await relay.carry($0) }, outboxOff: { !outbox })
        path.keeps = true
        path.set(.link(clientOnly: true))
        path.attach(channel, failure: nil)
        try await path.write(BackendRemoteLinkPath.movedText)
        for n in 0..<4 { try await path.write(Self.output(n)) }
        _ = path.beginBack()
        // The writer had already chosen the old link for this one; the channel would still take it.
        channel.accepts = 100
        try path.sendOnLink(.init(text: Self.output(4), grant: nil), channel, nil)
        try await path.write(Self.output(5))
        try await path.write(BackendRemoteLinkPath.backDonePrefix + "1")
        let sent = await relay.sent.dropFirst()
        #expect(Array(sent) == (1..<6).map(Self.output))
        #expect(!channel.handed.contains(Self.output(4)))
    }
}
