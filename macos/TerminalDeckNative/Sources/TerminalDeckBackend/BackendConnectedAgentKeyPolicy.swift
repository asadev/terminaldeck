import Foundation
import TerminalDeckNativeCore

public enum BackendConnectedAgentKeyPolicy {
    public struct PluginAllowance: Sendable {
        public let id: String
        public let input: NativeRPCValue
        let isCurrent: @Sendable () async -> Bool

        public init(id: String, input: NativeRPCValue, isCurrent: @escaping @Sendable () async -> Bool) {
            self.id = id; self.input = input; self.isCurrent = isCurrent
        }
    }

    // Only the two authenticated tool handlers establish this proof. The
    // plugin host binds it to the requested grant and validates it at apply.
    @TaskLocal public static var pluginAllowance: PluginAllowance?

    private struct Confirmation: Sendable {
        let request: NativeRPCValue
        let cancellation: BackendMCPCancellation
    }
    @TaskLocal private static var confirmation: Confirmation?

    public static func confirmAgentDoor(caller: BackendDeckCoreSecurityCaller, request: NativeRPCValue,
                                        cancellation: BackendMCPCancellation,
                                        invoke: () async throws -> NativeRPCValue) async throws -> NativeRPCValue {
        guard BackendDeckCoreCatalogueRules.isHoot(caller) else {
            throw NativeRPCError(code: "not-permitted", message: "Only the owner’s on-Mac assistant may give a key everything Hoot can do, or take it back.")
        }
        _ = try confirmationID(request)
        guard !cancellation.isCancelled else { throw CancellationError() }
        return try await $confirmation.withValue(.init(request: request, cancellation: cancellation), operation: invoke)
    }

    static func confirmedAgentDoorID(_ request: NativeRPCValue) throws -> String {
        guard let confirmation, confirmation.request == request, !confirmation.cancellation.isCancelled,
              !Task.isCancelled else {
            throw NativeRPCError(code: "not-permitted", message: "This confirmation has no current on-Mac assistant request.")
        }
        return try confirmationID(request)
    }

    private static func confirmationID(_ request: NativeRPCValue) throws -> String {
        guard request.fields?.count == 2, request["agentDoor"].bool != nil,
              let id = request["id"].string, !id.isEmpty else {
            throw NativeRPCError.invalidArguments("To turn everything Hoot can do on or off for a key, send only its id and agentDoor: true or false.")
        }
        return id
    }

    private static let accessTools: Set<String> = ["ai_apps.list", "plugins.manage", "app.debug_mode"]
    public static func allowsAccessTool(_ id: String, caller: BackendDeckCoreSecurityCaller) -> Bool {
        BackendDeckCoreCatalogueRules.isHoot(caller) || (caller.standsInForHoot && accessTools.contains(id))
    }
}
