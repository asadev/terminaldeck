import Foundation
import TerminalDeckNativeCore

/// One ordered queue per authenticated wire; independent peers never share a
/// send lock. The source socket's 8 MiB backpressure ceiling remains bounded.
actor BackendRemoteServeWireWriter {
    private let write: @Sendable (String, BackendMCPCancellation?) async throws -> Void
    private var tail: (UUID, Task<Bool, Error>)?
    private var queuedBytes = 0
    private var closed = false
    init(authorizedWrite: @escaping @Sendable (String, BackendMCPCancellation?) async throws -> Void) { write = authorizedWrite }
    func send(_ text: String, grant: BackendMCPCancellation? = nil) async throws {
        guard !closed else { throw NativeRPCError(code: "unavailable", message: "The remote connection is closed.") }
        let bytes = text.utf8.count
        guard queuedBytes + bytes <= 8 * 1024 * 1024 else {
            throw NativeRPCError(code: "unavailable", message: "The remote connection is not reading its output.")
        }
        let id = UUID(), previous = tail?.1
        queuedBytes += bytes
        let task = Task { [self] in
            if let previous { _ = try await previous.value }
            try Task.checkCancellation()
            return try await writeIfOpen(text, grant: grant)
        }
        tail = (id, task)
        defer { queuedBytes -= bytes; if tail?.0 == id { tail = nil } }
        guard try await task.value else {
            throw NativeRPCError(code: "unauthorized", message: "This device’s access changed before the reply was sent.")
        }
    }
    private func writeIfOpen(_ text: String, grant: BackendMCPCancellation?) async throws -> Bool {
        guard !closed else { throw NativeRPCError(code: "unavailable", message: "The remote connection is closed.") }
        // Check after earlier writes drain, at the last point before this frame is handed off.
        guard grant?.isCancelled != true else { return false }
        try await write(text, grant)
        return true
    }
    func close() { closed = true; tail?.1.cancel(); tail = nil }
}
