import Foundation
import TerminalDeckNativeCore

/// The Mac policy from session-create.ts. Lifecycle, account/profile resolution,
/// guest Git and Seatbelt stay in the supplied native launch path.
public struct BackendRemoteServeSessionCreate: Sendable {
    public struct Request: Sendable {
        public let deviceID: String
        public let cwd: String?, provider: String?
        public let cols: Int?, rows: Int?
        public var choices = BackendRemoteStartChoices()
        public init(deviceID: String, cwd: String? = nil, provider: String? = nil, cols: Int? = nil, rows: Int? = nil) {
            self.deviceID = deviceID; self.cwd = cwd; self.provider = provider; self.cols = cols; self.rows = rows
        }
        public init(message: BackendRemoteClientMessage, deviceID: String) {
            self.init(deviceID: deviceID, cwd: message["cwd"].string, provider: message["provider"].string,
                cols: message["cols"].number.map(Int.init), rows: message["rows"].number.map(Int.init))
            choices = BackendRemoteStartChoices(message: message)
        }
    }
    public struct Refusal: Error, Equatable, Sendable {
        public let code: String, message: String
        public init(code: String, message: String) { self.code = code; self.message = message }
    }
    /// The session/provider owner must wrap its typed failures at their source;
    /// raw CLI paths or Seatbelt stderr are never guessed from string matching.
    public enum SpawnFailure: Error, Sendable { case confinement(detail: String), agent(message: String) }
    public enum Outcome: Sendable {
        case created(BackendSessionMeta), refused(Refusal)
        public var session: BackendSessionMeta? { if case .created(let meta) = self { return meta }; return nil }
        /// `rid` (14 Nov, `start.rid`): the phone's own request id, as the session row's `rid` (the phones' row
        /// decoders read it there). Only for a phone that claimed `start.rid` (`BackendRemoteHost.createdFrame`); nil is
        /// the frame exactly as before.
        public func message(rid: String? = nil) throws -> BackendRemoteServerMessage {
            switch self {
            case .refused(let failure): return try .error(code: failure.code, message: failure.message)
            case .created(let meta):
                var row: [NativeRPCValue.Field] = [.init("id", .string(meta.id)), .init("title", .string(meta.title)),
                    .init("cwd", .string(meta.cwd)), .init("provider", .string(meta.provider)), .init("status", .string("idle")),
                    .init("exitCode", meta.exitCode.map { .number(Double($0)) } ?? .null),
                    // Just started: its start is its last activity (the phone's Recent, 27 Oct).
                    .init("lastActivityAt", .number(meta.createdAt))]
                // A chat says so, as its row in the session list does (27 Oct walk, c: the phone had to guess).
                if meta.chat == true { row.append(.init("chat", .bool(true))) }
                if let rid { row.append(.init("rid", .string(rid))) }
                // The id join (15 Nov): the same `tab` as its row in the session list (BackendRemoteHost.withTab).
                if let tab = BackendCloudChats.liveTab(meta) { row.append(.init("tab", .string(tab))) }
                return try .init(.created, fields: [.init("session", .object(row))])
            }
        }
    }
    public typealias Spawn = @Sendable (BackendRemoteCreateRequest) async throws -> BackendSessionMeta
    private let offer: @Sendable (String) async throws -> [String]
    private let unrestricted: (@Sendable (String) async throws -> Bool)?
    private let spawn: Spawn?
    private let noteStarted: (@Sendable (String, String) async throws -> Void)?
    private let report: @Sendable (String) -> Void
    public init(folders: @escaping @Sendable (String) async throws -> [String],
                unrestricted: (@Sendable (String) async throws -> Bool)? = nil, spawn: Spawn? = nil,
                noteStarted: (@Sendable (String, String) async throws -> Void)? = nil,
                report: @escaping @Sendable (String) -> Void = { _ in }) {
        offer = folders; self.unrestricted = unrestricted; self.spawn = spawn; self.noteStarted = noteStarted; self.report = report
    }
    public var available: Bool { spawn != nil }
    public func folders(_ deviceID: String) async throws -> [String] { try await offer(deviceID) }
    public static let providers = ["claude", "codex", "gemini", "shell"]
    public static func knownProvider(_ value: String) -> String? { providers.first { $0 == value } }
    public static func plan(_ request: Request, offered: [String], unrestricted: Bool = false) -> Result<BackendRemoteCreateRequest, Refusal> {
        let cwd: String
        if let named = request.cwd {
            guard named.hasPrefix("/"), unrestricted || offered.contains(where: { BackendRemoteServeSessionPolicy.sameFolder($0, named) }) else {
                return .failure(.init(code: "unauthorized", message: "This Mac is not offering that folder to this device. Pick one from the list it sent."))
            }
            cwd = named
        } else {
            guard let first = offered.first else {
                return .failure(.init(code: "unauthorized", message: "This Mac has no folders chosen for this device. Choose one in its remote access settings."))
            }
            cwd = first
        }
        if let provider = request.provider, knownProvider(provider) == nil {
            return .failure(.init(code: "unauthorized", message: "This Mac does not have an agent by that name. It can start: \(providers.joined(separator: ", "))."))
        }
        var planned = BackendRemoteCreateRequest(deviceID: request.deviceID, cwd: cwd, provider: request.provider, cols: request.cols ?? 80, rows: request.rows ?? 24)
        planned.choices = request.choices
        return .success(planned)
    }
    public static func refusal(_ error: any Error) -> Refusal {
        switch error {
        case let said as Refusal: return said
        // A start the Mac refused in its own plain words (an agent that is not installed). Never one that names a path.
        case BackendSessionFailure.unsupported(let words) where !words.contains("/"): return .init(code: "unavailable", message: words)
        case SpawnFailure.confinement:
            return .init(code: "unavailable", message: "This Mac could not keep a session inside that folder, so it did not start one. Settings → Remote on that Mac says what it can hold.")
        case SpawnFailure.agent(let message):
            return .init(code: "unauthorized", message: message + " Install it on that Mac, or choose a different one in its settings.")
        // A choice this device may not make says so in its own words (NativePhoneStart.sharedLogin).
        case let refused as NativeRPCError where refused.code == "unauthorized": return .init(code: refused.code, message: refused.message)
        default: return .init(code: "unavailable", message: "This Mac could not start a session there. The folder may have moved.")
        }
    }
    /// Reads a phone's New session choices: what it refuses (a login, agent, model or effort this Mac no longer has) is
    /// already a plain sentence for the person, so it reaches the phone as it is.
    public static func choices<T: Sendable>(_ read: @Sendable () async throws -> T) async throws -> T {
        do { return try await read() }
        catch let said as NativeRPCError where (said.code == "unavailable" || said.code == "unauthorized") && !said.message.contains("/") { // never one that names a path
            throw Refusal(code: said.code, message: said.message)
        }
    }
    public func create(_ request: Request) async -> Outcome {
        guard let spawn else { return .refused(.init(code: "unavailable", message: "This host cannot start a session.")) }
        let planned: BackendRemoteCreateRequest
        do {
            let offered = try await offer(request.deviceID), anywhere = try await unrestricted?(request.deviceID) ?? false
            switch Self.plan(request, offered: offered, unrestricted: anywhere) {
            case .failure(let refusal): return .refused(refusal)
            case .success(let input): planned = input
            }
        } catch { report("[remote] could not read the session folder rule: " + error.localizedDescription); return .refused(Self.refusal(error)) }
        do {
            let meta = try await spawn(planned)
            // A failed include must never turn an already-spawned live session
            // into a failed create. Source logs it and retains the true result.
            do { try await noteStarted?(request.deviceID, meta.id) }
            catch { report("[remote] could not record the session this device started: " + error.localizedDescription) }
            return .created(meta)
        } catch {
            if case SpawnFailure.confinement(let detail) = error { report("[remote] refusing to start an unconfined session: " + detail) }
            else { report("[remote] could not start a session: " + ((error as? Refusal)?.message ?? error.localizedDescription)) }
            return .refused(Self.refusal(error))
        }
    }
}
