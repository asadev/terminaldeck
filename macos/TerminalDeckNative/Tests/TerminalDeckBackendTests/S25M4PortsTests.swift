import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 5af9d4f178e3: the Mac hears when a device opens or closes a port here, and the port is on its list with its id.
struct S25M4PortsTests {
    private final class Count: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func add() { lock.withLock { value += 1 } }
        var now: Int { lock.withLock { value } }
    }
    private struct Ports: BackendRemoteServeTransportPortSource {
        func scan(context: BackendRemoteHostContext) async throws -> [BackendRemoteServeTransportPort] { [.init(port: 5173, process: "node", guessed: false, ipv4: true)] }
        func reservedPorts() async -> Set<Int> { [] }
    }
    private struct Wire: BackendRemoteServeTransportWire { func send(connectionID: UUID, message: BackendRemoteServerMessage) async throws {} }
    private struct Sockets: BackendRemoteServeTransportSocketFactory {
        func probe(port: Int, host: BackendRemoteServeTransportLoopback, timeoutMilliseconds: Int) async -> Bool { true }
        func connect(port: Int, host: BackendRemoteServeTransportLoopback) throws -> any BackendRemoteServeTransportSocket { throw CancellationError() }
    }
    @Test func openingAndClosingAPortIsTold() async throws {
        let connection = UUID(), told = Count()
        let host = BackendRemoteGuestTunnelHost(ports: Ports(), wire: Wire(), sockets: Sockets(), onChange: { told.add() })
        let phone = BackendRemoteHostContext(connectionID: connection, deviceID: "phone-1", kind: .mine, address: "relay", peerPublicKey: nil, claimedCapabilities: [],
            reach: .init(kind: .mine, unrestricted: true, folders: [], accounts: nil, drivesWindows: false), phoneAccess: .full)
        _ = try await host.handle(try S25M4GuestTests.message(#"{"t":"tunnel.open","id":"t1","port":5173}"#), context: phone)
        #expect(told.now == 1)
        #expect(await host.list(connectionID: connection).first?.value["id"].string == "t1")
        #expect(try await host.stop(connectionID: connection, tunnelID: "t1"))
        #expect(told.now == 2)
        #expect(await host.list(connectionID: connection).isEmpty)
        await host.stop()
    }
}
