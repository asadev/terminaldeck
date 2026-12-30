import Foundation
import TerminalDeckNativeCore

/// Per-peer FIFO with one actual socket write outstanding. NWConnection's
/// callbacks may arrive after teardown; tokens prevent double settlement.
final class BackendRemoteServeHostServiceOutput: @unchecked Sendable {
    typealias Write = @Sendable (Data, @escaping @Sendable (Error?) -> Void) -> Void
    private struct Entry {
        let id: UUID, data: Data, grant: BackendMCPCancellation?, longest: Double?, completion: CheckedContinuation<Void, Error>
    }
    private let queue = DispatchQueue(label: "native.remote.peer.output", qos: .userInitiated)
    private let write: Write
    private var pending: [Entry] = []
    private var current: Entry?
    private var ended: Error?
    /// When the write now on the socket began, and whether its end is being watched for (one timer at a time).
    private var began = DispatchTime.now(), watching = false
    private let stuck: @Sendable () -> Void
    /// `stuck`: a write outlasted its `longest`; everything waiting has failed and the socket is to be dropped.
    init(write: @escaping Write, stuck: @escaping @Sendable () -> Void = {}) { self.write = write; self.stuck = stuck }
    /// `longest`: the seconds this one write may take on the socket (nil: as long as it needs). A peer that stopped reading
    /// never finishes it, and whoever sends to all devices would wait for that one.
    func send(_ data: Data, grant: BackendMCPCancellation? = nil, longest: Double? = nil) async throws {
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, any Error>) -> Void in
            queue.async { [self] in
                if let ended { completion.resume(throwing: ended); return }
                pending.append(.init(id: UUID(), data: data, grant: grant, longest: longest, completion: completion)); advance()
            }
        }
    }
    func stop() async {
        await withCheckedContinuation { completion in
            queue.async { [self] in
                let error = NativeRPCError(code: "disconnected", message: "The remote socket closed")
                ended = error
                let old = pending; pending = []
                let active = current; current = nil
                active?.completion.resume(throwing: error)
                for entry in old { entry.completion.resume(throwing: error) }
                completion.resume()
            }
        }
    }
    private func advance() {
        guard current == nil, ended == nil else { return }
        while let next = pending.first, next.grant?.isCancelled == true {
            pending.removeFirst().completion.resume()
        }
        guard !pending.isEmpty else { return }
        let entry = pending.removeFirst(); current = entry
        began = .now()
        if let longest = entry.longest { watch(longest) }
        write(entry.data) { [weak self] error in
            guard let self else { return }
            self.queue.async { [self] in
                guard current?.id == entry.id else { return }
                current = nil
                if let error {
                    ended = error; entry.completion.resume(throwing: error)
                    let old = pending; pending = []; for next in old { next.completion.resume(throwing: error) }
                } else { entry.completion.resume(); advance() }
            }
        }
    }
    private func watch(_ seconds: Double) {
        guard !watching else { return }
        watching = true
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self else { return }
            watching = false
            guard ended == nil, let current, let longest = current.longest else { return }
            let left = longest - Double(DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1e9
            guard left <= 0.001 else { watch(left); return }
            let error = NativeRPCError(code: "disconnected", message: "The remote device stopped taking data")
            ended = error; self.current = nil
            let old = pending; pending = []
            current.completion.resume(throwing: error)
            for entry in old { entry.completion.resume(throwing: error) }
            stuck()
        }
    }
}
