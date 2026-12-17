import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

enum AgentDoorTestSupport {
    static func object(_ fields: [(String, NativeRPCValue)]) -> NativeRPCValue { .object(fields.map { .init($0.0, $0.1) }) }
    static func context(_ caller: BackendDeckCoreSecurityCaller = .init(kind: .key, tiers: [.read, .act, .alter], keyID: "test-agent", askFirst: false, agentDoor: true),
                        cancellation: BackendMCPCancellation = .init()) -> BackendDeckCoreSecurityCallContext {
        .init(native: .init(sessionID: caller.sessionID ?? "", machineID: "", projectRoot: caller.projectRoot, attended: true,
            allowedTools: Set(BackendAgentDoorTools.ids), allowedTiers: caller.tiers, cancellation: cancellation),
            caller: caller, callID: UUID().uuidString, attended: true, granted: nil, sessionLimits: .missing,
            now: { 10_000 }, startedByCopilot: { _ in false }, noteStarted: { _ in })
    }
    static let project = PROJProject(id: "moss-lab", name: "Moss Lab", folders: ["/test/moss"], lead: "session:lead-session", leadName: "Marble")
    static let session = BackendAgentDoorTools.Session(id: "lead-session", title: "A title", projectID: "moss-lab")
    static func ticket(_ id: String = "t-test", owner: String = "key:test-agent") -> BackendAgentDoorTickets.Ticket {
        .init(id: id, owner: owner, requestID: "request-one", projectName: "Moss Lab", leadName: "Marble", sessionID: "lead-session", sentAt: 10_000, hasTurnMarker: true)
    }
    static func dependencies(tickets: BackendAgentDoorTickets = .init(directory: nil), inbox: BackendAgentDoorInbox = .init(directory: nil),
                             call: @escaping @Sendable (String, NativeRPCValue, BackendDeckCoreSecurityCallContext, BackendMCPCancellation) async throws -> NativeRPCValue = { _, _, _, _ in .null },
                             inspect: @escaping @Sendable (BackendAgentDoorTickets.Ticket, BackendAgentDoorTurn?, BackendDeckCoreSecurityCallContext) async throws -> BackendAgentDoorTurn = { _, _, _ in .init(.unconfirmed) }) -> BackendAgentDoorTools.Dependencies {
        .init(projects: { [project] }, sessions: { [session] }, call: call, tickets: tickets, inbox: inbox, inspect: inspect)
    }
    static func run(_ name: String, _ args: NativeRPCValue, deps: BackendAgentDoorTools.Dependencies,
                    context: BackendDeckCoreSecurityCallContext = context()) async throws -> NativeRPCValue {
        let policy = try XCTUnwrap(BackendAgentDoorTools.policies(deps).first { $0.tool.id == name })
        try BackendDeckCoreCatalogueSchema.check(tool: policy.tool, arguments: args)
        try policy.precheck?(args, context)
        return try await policy.run(args, context).value
    }
    static func directory(_ test: XCTestCase) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-door-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
}

actor AgentDoorTestCalls {
    private(set) var values: [(String, NativeRPCValue, String?)] = []
    func append(_ name: String, _ args: NativeRPCValue, _ caller: String? = nil) { values.append((name, args, caller)) }
}

actor AgentDoorTestBarrier {
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func hold() async {
        entered = true
        let waiters = entryWaiters; entryWaiters = []
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseWaiter = $0 }
    }
    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
}
