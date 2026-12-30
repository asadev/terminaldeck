import Foundation
@preconcurrency import Network
import TerminalDeckNativeCore

/// Compatibility facade over the transferred, shared-contract connection
/// hubs. There is one active host transport and one process-wide budget.
public actor BackendRemoteGuestTunnelHost {
    public typealias Push = @Sendable (UUID, BackendRemoteServerMessage) async throws -> Void
    public nonisolated let transport: BackendRemoteServeTransport
    /// `scan` is told whether to look afresh (a list for a device) or may answer from its last look (each piece of data).
    public init(ownPorts: BackendDevOwnPorts, trust: BackendRemoteTrustStore,
                scan: @escaping @Sendable (Bool) async throws -> [BackendDevPort], push: @escaping Push, onChange: @escaping @Sendable () -> Void = {}) {
        transport = BackendRemoteServeTransport(ports: BackendRemoteGuestTunnelPortAdapter(ownPorts: ownPorts, trust: trust, scan: scan),
            wire: BackendRemoteServeTransportWireAdapter(send: push), onChange: onChange)
    }
    public init(ports: any BackendRemoteServeTransportPortSource, wire: any BackendRemoteServeTransportWire,
                sockets: any BackendRemoteServeTransportSocketFactory = BackendRemoteServeTransportTCPFactory(), onChange: @escaping @Sendable () -> Void = {}) {
        transport = BackendRemoteServeTransport(ports: ports, wire: wire, sockets: sockets, onChange: onChange)
    }
    public nonisolated func feature() -> BackendRemoteHostFeature { transport.feature() }
    public func handle(_ message: BackendRemoteClientMessage, context: BackendRemoteHostContext) async throws -> [BackendRemoteServerMessage] { try await transport.handle(message, context: context) }
    public func list(connectionID: UUID) async -> [BackendRemoteServeTransportTunnelInfo] { await transport.list(connectionID: connectionID) }
    public func stop(connectionID: UUID, tunnelID: String) async throws -> Bool { try await transport.stop(connectionID: connectionID, tunnelID: tunnelID) }
    public func close(connectionID: UUID) async { await transport.connectionClosed(connectionID) }
    public func stop() async { await transport.stop() }
}

/// The person's own device sees and opens every port the scan finds. A guest gets only a port whose every program runs
/// inside a folder it was given; a program nobody can place is not offered. Grants are read live each time.
struct BackendRemoteGuestTunnelPortAdapter: BackendRemoteServeTransportPortSource {
    let ownPorts: BackendDevOwnPorts
    let trust: BackendRemoteTrustStore
    let scan: @Sendable (Bool) async throws -> [BackendDevPort]
    var folderOf: @Sendable (Int32) -> String? = { BackendAGTProcessTable.cwd($0) }
    func reservedPorts() async -> Set<Int> { Set(await ownPorts.ports()) }
    /// Asked for every open and every piece of data, so lowering or removing a device stops what it has open.
    func permits(port: Int, context: BackendRemoteHostContext) async throws -> Bool {
        guard !(await reservedPorts()).contains(port), await trust.phoneAccess(context.deviceID)?.permits("net.open") == true,
              await trust.isApproved(context.deviceID) else { return false }
        if await trust.kindOf(context.deviceID) == .mine { return true }
        guard let found = try await scan(false).first(where: { $0.port == port }) else { return false }
        return await offers(found, to: context.deviceID)
    }
    func scan(context: BackendRemoteHostContext) async throws -> [BackendRemoteServeTransportPort] {
        let found = try await scan(true), reserved = await reservedPorts(); var result: [BackendRemoteServeTransportPort] = []
        for port in found where !reserved.contains(port.port) {
            if await offers(port, to: context.deviceID) { result.append(.init(port: port.port, process: port.process, guessed: port.guessed, ipv4: port.ipv4, ipv6: port.ipv6)) }
        }
        return result
    }
    private func offers(_ port: BackendDevPort, to deviceID: String) async -> Bool {
        guard await trust.isApproved(deviceID) else { return false }
        if await trust.kindOf(deviceID) == .mine { return true }
        guard !port.owners.isEmpty else { return false }
        for owner in port.owners {
            guard let folder = folderOf(owner), await trust.canReachFolder(deviceID, folder: folder) else { return false }
        }
        return true
    }
}
