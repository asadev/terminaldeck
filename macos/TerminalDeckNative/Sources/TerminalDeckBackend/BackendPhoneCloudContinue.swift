import Foundation
import TerminalDeckNativeCore

public enum BackendPhoneCloudContinue {
    public static let capability = "cloud.session.continue"
    public static let request = capability

    public static func feature(mover: @escaping @Sendable () async -> BackendCloudSessionMove?,
                               list: @escaping @Sendable (String, BackendRemoteHostContext) async throws -> BackendRemoteServerMessage)
        -> BackendRemoteHostFeature {
        .init(capability: capability, messageTypes: [request], policy: .ownerOnly) { message, context in
            guard context.kind == .mine, context.phoneAccess == .full else {
                throw NativeRPCError(code: "unauthorized", message: "Continuing a saved conversation needs your own device with Full control.")
            }
            guard let move = await mover() else {
                throw NativeRPCError(code: "unavailable", message: "Cloud conversations are off on this Mac.")
            }
            let ref = try message["ref"].requireString("saved conversation", nonempty: true)
            let id = try await move.continueSaved(ref: ref)
            try Task.checkCancellation()
            // The phone's normal row opener needs the live row to choose a chat or terminal.
            let sessions = try await list(id, context)
            return [sessions, try .init(.cloudSessionContinued, fields: [.init("rid", message["rid"]), .init("id", .string(id))])]
        }
    }
}
