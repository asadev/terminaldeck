import Foundation
import TerminalDeckNativeCore

/// Startup joins over real retained owners. Missing bindings refuse; these
/// adapters never allocate another Store, PTY, caller table or policy gate.
public final class BackendCompositionProductionBindings: BackendDeckCoreEventsMCPProvider,
    BackendDeckCoreFeatureLifecycle, BackendDeckCoreProjectEvidence, BackendDeckCoreSecurityTaskHTTP, @unchecked Sendable {
    public let root: BackendCompositionRoot
    public let state: BackendCompositionState
    public let configuration: BackendAccountConfiguration
    public let contexts = BackendDeckCoreToolContextAuthority()
    public let hidden = BackendRemoteServeSessionHidden()
    private let lock = NSLock()
    private var sessionOwner: BackendCompositionSessions?
    private var authorityOwner: BackendCompositionAuthority?
    private var fileOwner: BackendCompositionFiles?
    private var usageOwner: BackendCompositionUsage?
    private var clientOwner: BackendCompositionClients?
    private var clientAuthorityOwner: BackendCompositionClientsSecurityAuthority?
    private var clientMCPOwner: BackendCompositionClientsMCPProvider?
    private var clientPolicies: [String: BackendDeckCoreSecurityToolPolicy] = [:]
    /// Contributions by owner (clients, deck-tools, …); replacing one never drops another.
    private var contributionOrder: [String] = []
    private var extraMetadataByOwner: [String: [BackendDeckCoreCatalogueMetadata]] = [:]
    private var extraPoliciesByOwner: [String: [BackendDeckCoreSecurityToolPolicy]] = [:]
    private var coreControl: BackendDeckCoreSecurityControl?
    private var agentControl: (@Sendable (String, String, String) async throws -> Void)?
    private var taskWake: (@Sendable () async -> Void)?
    private var taskHTTP: (any BackendDeckCoreSecurityTaskHTTP)?
    private var taskStop: (@Sendable () async -> Void)?
    private var coreEndpoint: BackendDeckCoreSecurityEndpoint?
    private var arrivalSessionAuthority: BackendDeckCoreSessionEndpoint?
    private var arrivalKeyAuthority: BackendDeckCoreSecurityAccessKeys?
    private var remoteTrust: BackendRemoteTrustStore?
    private var remoteHost: BackendRemoteHost?
    private var remoteWindows: BackendRemoteServeWindowGrants?
    private var machineCoordinator: BackendMachineCoordinator?
    private var releaseBrowser: (@Sendable (String) async throws -> Void)?
    private var windowRows: [String: [NativeRPCValue]] = [:]
    private var hookAdditional: (@Sendable (BackendSessionHookEvent) async throws -> String?)?
    private var taskMonitor: BackendTaskTurnMonitor?
    private var reportTask: (@Sendable (String) -> Void)?
    private var closed = false
    private struct GrantScope: Sendable {
        let grant: BackendDeckCoreSecurityGrant
        let cancellation: BackendMCPCancellation
        let requestID: UUID
    }
    private enum Exchange { @TaskLocal static var scope: GrantScope? }
    private final class Invocation: @unchecked Sendable {
        let tool: String, arguments: NativeRPCValue, callID: String
        private let lock = NSLock()
        private var receipt: (tier: BackendMCPTier, owner: Bool)?
        private var noted: NativeRPCValue?
        private var arrivalActor: CloudDeleteActor?
        func capturedArrivalActor(_ make: () throws -> CloudDeleteActor) rethrows -> CloudDeleteActor {
            try lock.withLock {
                if let arrivalActor { return arrivalActor }
                let actor = try make()
                arrivalActor = actor
                return actor
            }
        }
        func note(_ summary: NativeRPCValue) { lock.withLock { noted = summary } }
        var summary: NativeRPCValue? { lock.withLock { noted } }
        init(tool: String, arguments: NativeRPCValue, callID: String) { self.tool = tool; self.arguments = arguments; self.callID = callID }
        func covers(_ tier: BackendMCPTier, owner: Bool) -> Bool {
            lock.withLock {
                guard let receipt else { return false }
                let rank: (BackendMCPTier) -> Int = { $0 == .alter ? 2 : $0 == .act ? 1 : 0 }
                return rank(receipt.tier) >= rank(tier) && (!owner || receipt.owner)
            }
        }
        var entered: Bool { lock.withLock { receipt != nil } }
        func accept(_ tier: BackendMCPTier, owner: Bool) { lock.withLock { receipt = (tier, owner) } }
    }
    private enum NativeCall { @TaskLocal static var invocation: Invocation? }
    public func invokeNative(tool: String, handler: BackendNativeMCPServer.Handler, arguments: NativeRPCValue,
                             context: BackendDeckCoreSecurityCallContext) async throws -> BackendMCPToolReply {
        try await NativeCall.$invocation.withValue(Invocation(tool: tool, arguments: arguments, callID: context.callID)) {
            try await contexts.invoke(handler: { [self] native, args in
                #if TD_HOST_ACCOUNT_BRIDGE
                let original = try await authority().rpc(native)
                return try await BackendHOSTProfileScope.withContext(original) { try await handler(native, args) }
                #else
                return try await handler(native, args)
                #endif
            }, arguments: arguments, context: context)
        }
    }
    public func prepareNative(_ native: BackendMCPCallContext, tier: BackendMCPTier, sentence: String, ownerMustAnswer: Bool = false) async throws {
        let context = try await authority().resolve(native)
        guard let call = NativeCall.invocation, call.callID == context.callID else { throw missing("the running native policy arguments") }
        if call.entered {
            guard call.covers(tier, owner: ownerMustAnswer) else { throw NativeRPCError(code: "consent-required", message: "This operation exceeds its already accepted effect.") }
            return
        }
        try await authority().authorize(native, tool: call.tool, arguments: call.arguments,
            tier: tier, sentence: sentence, ownerMustAnswer: ownerMustAnswer)
        call.accept(ownerMustAnswer ? .alter : tier, owner: ownerMustAnswer)
    }
    public func nativeTool(_ native: BackendMCPCallContext) async throws -> (String, NativeRPCValue) {
        let context = try await authority().resolve(native)
        guard let call = NativeCall.invocation, call.callID == context.callID else { throw missing("the running native tool") }
        return (call.tool, call.arguments)
    }
    public init(root: BackendCompositionRoot, state: BackendCompositionState, configuration: BackendAccountConfiguration) {
        self.root = root; self.state = state; self.configuration = configuration
    }
    private func missing(_ name: String) -> NativeRPCError {
        .init(code: "composition-incomplete", message: "The production graph has not bound its actual " + name + ".")
    }
    public func bind(core: BackendDeckCoreRuntime) {
        lock.withLock {
            coreEndpoint = core.endpoint; coreControl = core.control
            arrivalSessionAuthority = core.sessionEndpoint; arrivalKeyAuthority = core.keys
        }
    }

    /// Re-enter the existing serving owners; catalogue replacement never replaces these grants.
    public func arrivalB10Grant(_ native: BackendMCPCallContext) async throws -> BackendArrivalB10CallerScope.Grant {
        let context = try await authority().resolve(native)
        guard let exchange = Exchange.scope, !exchange.cancellation.isCancelled,
              !exchange.grant.cancellation.isCancelled else { throw missing("the current serving Arrival grant") }
        let caller: BackendDeckCoreSecurityCaller
        switch context.caller.kind {
        case .session:
            caller = try await BackendToolUseRestrictions.authenticatedSessionCaller(context,
                endpoint: lock.withLock({ arrivalSessionAuthority }))
        case .key:
            guard let keys = lock.withLock({ arrivalKeyAuthority }), let id = context.caller.keyID,
                  exchange.grant.keyID == id, let via = exchange.grant.via, ["this-mac", "internet"].contains(via) else {
                throw missing("the serving key grant")
            }
            caller = await keys.caller(id: id, nameAtArrival: context.caller.keyName ?? "", via: via)
        case .local, .remote:
            caller = await exchange.grant.caller()
        }
        let revision = try BackendArrivalB10CallerScope.revision(identity: exchange.grant.identity,
            caller: caller, tools: exchange.grant.tools, native: native, limits: context.sessionLimits)
        let entered = try BackendArrivalB10CallerScope.revision(identity: exchange.grant.identity,
            caller: context.caller, tools: exchange.grant.tools, native: native, limits: context.sessionLimits)
        guard revision == entered else {
            throw NativeRPCError(code: "scope-changed", message: "The serving caller grant changed during this call.")
        }
        _ = try await authority().resolve(native)
        guard !exchange.cancellation.isCancelled, !exchange.grant.cancellation.isCancelled else { throw CancellationError() }
        return .init(caller: caller, revision: revision)
    }

    /// Bind the real key/session owner capability to this same invocation and original
    /// RPC. Missing session/Hoot/remote writer handoffs stay unavailable, not emulated.
    public func arrivalB10Commit(_ native: BackendMCPCallContext, rpc: NativeRPCContext,
                                expected: BackendArrivalB10CallerScope.Grant) async throws -> BackendArrivalB10GrantCommit? {
        let fresh = try await arrivalB10Grant(native)
        guard fresh.revision == expected.revision else { throw CancellationError() }
        guard fresh.caller.arrivalCommit != nil else { return nil }
        let context = try await authority().resolve(native)
        guard let exchange = Exchange.scope, let invocation = NativeCall.invocation,
              invocation.callID == context.callID else { throw missing("the original Arrival action") }
        let commit = try authority().arrivalB10Commit(native, rpc: rpc, caller: fresh.caller)
        return .init { operation in
            guard !exchange.cancellation.isCancelled, !exchange.grant.cancellation.isCancelled,
                  !native.cancellation.isCancelled else { throw CancellationError() }
            try commit.withCurrentGrant(operation)
        }
    }

    /// Keep one captured actor on the existing call, shared by all kind writers in that call.
    public func arrivalB10DeletionActor(_ native: BackendMCPCallContext,
        deviceID: String, deviceName: String) async throws -> CloudDeleteActor {
        let grant = try await arrivalB10Grant(native)
        let context = try await authority().resolve(native)
        guard let invocation = NativeCall.invocation, invocation.callID == context.callID else {
            throw missing("the captured Arrival tool action")
        }
        let session = try authority().prepared.manager.list().first { $0.id == grant.caller.sessionID }
        let stamp = context.now()
        guard stamp.isFinite, stamp >= 0, stamp < Double(Int64.max) else { throw ArrivalFailure.invalidWire }
        let actor = try invocation.capturedArrivalActor {
            try BackendArrivalB10CallerScope.actor(caller: grant.caller, session: session,
                deviceID: deviceID, deviceName: deviceName, at: Int64(stamp), group: UUID().uuidString.lowercased())
        }
        guard actor.mac == deviceID else { throw missing("the same-account captured Arrival action") }
        let fresh = try await arrivalB10Grant(native)
        guard fresh.revision == grant.revision else { throw CancellationError() }
        return actor
    }
    /// The source result summary of the running native tool call, for its one action-log row.
    public func noteNative(_ native: BackendMCPCallContext, summary: NativeRPCValue) async {
        guard let call = NativeCall.invocation, let context = try? await authority().resolve(native), call.callID == context.callID else { return }
        call.note(summary)
    }
    /// The one gate every deck-tools production adapter uses (prepareEffect once per call; summary to the same row).
    public func deckToolsGate() throws -> BackendCompositionDeckToolsGate {
        BackendCompositionDeckToolsGate(authority: try authority(), authorize: { [self] native, tier, sentence, owner in
            try await prepareNative(native, tier: tier, sentence: sentence, ownerMustAnswer: owner)
        }, noteResult: { [self] native, summary in await noteNative(native, summary: summary) })
    }
    /// A deck-tools definition entered through the ONE core door: deck-core checks grant, base tier,
    /// budget and consent; the handler may raise its effective tier once through prepareNative.
    public func nativePolicy(_ definition: BackendDeckToolsDefinition) -> BackendDeckCoreSecurityToolPolicy {
        mcpPolicy(definition.catalogueMetadata, handler: definition.handler)
    }
    /// Working on a device and running commands is many small steps: they spend the 300 in five minutes, not the
    /// allowance for changes to the app (26 Dec: 82 taps of his connected agent were refused in one day).
    public static let deviceAllowance: Set<String> = ["devices.tap", "devices.swipe", "devices.type", "devices.button",
        "devices.open_app", "devices.record", "devices.steps", "devices.set", BackendCommandTools.id]
    /// Any native MCP handler (deck-tools, Safari, tasks, servers) behind the ONE core door,
    /// with its source catalogue row; the same invocation/redaction/summary rules for all.
    public func mcpPolicy(_ metadata: BackendDeckCoreCatalogueMetadata, handler: @escaping BackendNativeMCPServer.Handler) -> BackendDeckCoreSecurityToolPolicy {
        let tool = metadata.tool
        return wrapped(BackendDeckCoreSecurityToolPolicy(tool: tool, aliases: metadata.aliases, audience: metadata.audience,
            spendsDeviceInput: Self.deviceAllowance.contains(tool.id),
            summary: { _, _ in metadata.title.isEmpty ? "Run " + tool.id : metadata.title },
            redactArgs: { args in Self.redacted(tool.id, args) },
            run: { [self] args, context in
                let call = Invocation(tool: tool.id, arguments: args, callID: context.callID)
                let reply = try await NativeCall.$invocation.withValue(call) {
                    try await contexts.invoke(handler: { [self] native, args in
                #if TD_HOST_ACCOUNT_BRIDGE
                let original = try await authority().rpc(native)
                return try await BackendHOSTProfileScope.withContext(original) { try await handler(native, args) }
                #else
                return try await handler(native, args)
                #endif
            }, arguments: args, context: context)
                }
                let text = reply.content.compactMap { $0["text"].string }.joined(separator: "\n")
                if reply.isError {
                    throw NativeRPCError(code: reply.structuredContent?["refusal"].string ?? "tool-error", message: text.isEmpty ? "that could not be done." : text)
                }
                let value = reply.structuredContent ?? (try? NativeRPCValue.parseJSON(Data(text.utf8))) ?? .string(text)
                return BackendDeckCoreSecurityToolOutput(value: value, summary: call.summary)
            }))
    }
    /// What the one action-log row keeps of a deck-tools call's arguments (TS: asset-tools scrubUrlArgs,
    /// files.upload's content replaced by its size, app-tools' own redaction list).
    public static func redacted(_ id: String, _ args: NativeRPCValue) -> NativeRPCValue {
        if id == "ai_apps.change", args.has("agentDoor") { return args.removing("id") }
        if id.hasPrefix("assets.") { return BackendDeckToolsAssets.redact(args) }
        if id == "browser.page" { return BackendBrowserFactories.loggedPageArguments(args) }
        if ["devices.type", "devices.steps", "devices.set", "devices.open_app", "servers.manage"].contains(id) { return BackendDeckToolsMachinesFactory.loggedArguments(toolID: id, arguments: args) }
        if id == "files.upload", let content = args["contentBase64"].string {
            return args.setting("contentBase64", .string("[\(content.count) base64 characters]"))
        }
        return BackendDeckToolsAppKit.redacted(id, args)
    }
    /// TS window-serve.ts serveWindowCall: a paired machine's session acts on a window here through
    /// the same control door, as a session caller keyed <machineID, sessionID>, attended as asked.
    public func machineWindowCall(_ tool: String, arguments: NativeRPCValue, caller: BackendMachineWindowCaller) async throws -> NativeRPCValue {
        guard let control = lock.withLock({ coreControl }) else {
            throw NativeRPCError(code: "unavailable", message: "this computer’s control endpoint is not running yet. Try again in a moment; it comes up shortly after the app window does.")
        }
        let result = await control.call(name: tool, arguments: arguments, options: .init(
            caller: .init(kind: .session, tiers: caller.tiers, sessionID: caller.sessionID, machineID: caller.machineID), attended: caller.attended))
        guard result.ok else { throw NativeRPCError(code: "refused", message: result.error ?? "that could not be done.") }
        return result.value
    }
    /// The live agent-controls owner (TS agent-controls.ts applyControl), bound once it exists.
    public func bindAgentControls(_ apply: @escaping @Sendable (String, String, String) async throws -> Void) { lock.withLock { agentControl = apply } }
    public func setAgentControl(sessionID: String, control: String, value: String) async throws {
        guard let apply = lock.withLock({ agentControl }) else { throw missing("agent controls owner") }
        try await apply(sessionID, control, value)
    }
    public func withPolicyContext<T: Sendable>(_ context: BackendDeckCoreSecurityCallContext,
        operation: @Sendable () async throws -> T) async throws -> T {
        if Exchange.scope != nil { return try await operation() }
        // L8 (11 Oct, proof 6): a session that runs in the session HELPER calls the app's tools through the helper's
        // relay, which re-enters the core gate directly (BackendHOSTSessionToolRelay → control.call), not through the
        // app's own MCP door. Every such call failed here ("the actual in-process unattended credential"; in his action
        // log since 9 Oct). By now the gate has checked this exact session caller, its grant and its tiers; the scope only
        // carries that same caller (and the same grant) to the joins, so nothing is wider than the session's own grant.
        if context.caller.kind == .session, let session = context.caller.sessionID, !session.isEmpty {
            let caller = context.caller
            let grant = BackendDeckCoreSecurityGrant(identity: "helper-relay:" + session, attended: context.attended, tools: context.granted,
                cancellation: context.native.cancellation, caller: { caller })
            return try await Exchange.$scope.withValue(.init(grant: grant, cancellation: context.native.cancellation, requestID: UUID())) { try await operation() }
        }
        guard context.caller.kind == .local, !context.attended,
              let endpoint = lock.withLock({ coreEndpoint }),
              let grant = await endpoint.callers.match(authorization: "Bearer " + endpoint.unattendedToken),
              !grant.attended else { throw missing("the actual in-process unattended credential") }
        let observer = grant.cancellation.observe { context.cancellation.cancel() }
        defer { grant.cancellation.removeObserver(observer) }
        let clientAuthority = lock.withLock { clientAuthorityOwner }
        return try await Exchange.$scope.withValue(.init(grant: grant, cancellation: context.cancellation, requestID: UUID())) {
            guard let clientAuthority else { return try await operation() }
            return try await clientAuthority.withAuthenticatedGrant(grant: grant, cancellation: context.cancellation, operation: operation)
        }
    }
    public func wrapped(_ original: BackendDeckCoreSecurityToolPolicy) -> BackendDeckCoreSecurityToolPolicy {
        .init(tool: original.tool, aliases: original.aliases, audience: original.audience,
            keyRequiresTasks: original.keyRequiresTasks, spendsDeviceInput: original.spendsDeviceInput,
            summary: original.summary, precheck: original.precheck,
            precheckAsync: { [self] args, context in try await withPolicyContext(context) { try await original.precheckAsync?(args, context) } },
            escalate: original.escalate, ownerMustAnswer: original.ownerMustAnswer, redactArgs: original.redactArgs,
            run: { [self] args, context in try await withPolicyContext(context) { try await original.run(args, context) } })
    }
    public func bind(authority: BackendCompositionAuthority) throws {
        try lock.withLock { guard !closed, authorityOwner == nil else { throw missing("authority") }; authorityOwner = authority }
        authority.setEvidenceScope { [weak self] context in
            guard let self else { throw NativeRPCError(code: "unavailable", message: "The app is closing.") }
            return try await self.evidenceFilesystemScope(context)
        }
    }
    public func bind(sessions: BackendCompositionSessions) throws {
        try lock.withLock { guard !closed, sessionOwner == nil else { throw missing("sessions") }; sessionOwner = sessions }
    }
    public func bind(files: BackendCompositionFiles, usage: BackendCompositionUsage) {
        lock.withLock { fileOwner = files; usageOwner = usage }
    }
    public func bind(clients: BackendCompositionClients, authority: BackendCompositionClientsSecurityAuthority,
                     mcp: BackendCompositionClientsMCPProvider) throws {
        let policies = try mcp.policies()
        try lock.withLock {
            guard !closed, clientOwner == nil else { throw missing("clients") }
            clientOwner = clients; clientAuthorityOwner = authority; clientMCPOwner = mcp
            clientPolicies = Dictionary(uniqueKeysWithValues: policies.map { ($0.tool.id, $0) })
        }
    }
    public func sessions() throws -> BackendCompositionSessions {
        try lock.withLock { guard !closed, let sessionOwner else { throw missing("sessions") }; return sessionOwner }
    }
    public func authority() throws -> BackendCompositionAuthority {
        try lock.withLock { guard !closed, let authorityOwner else { throw missing("authority") }; return authorityOwner }
    }
    public func clients() throws -> BackendCompositionClients {
        try lock.withLock { guard !closed, let clientOwner else { throw missing("clients") }; return clientOwner }
    }
    private func clientMCP() throws -> BackendCompositionClientsMCPProvider {
        try lock.withLock { guard !closed, let clientMCPOwner else { throw missing("MCP clients") }; return clientMCPOwner }
    }
    public func authenticated(grant: BackendDeckCoreSecurityGrant, cancellation: BackendMCPCancellation,
                              operation: @escaping @Sendable () async -> Void) async throws {
        let observer = grant.cancellation.observe { cancellation.cancel() }
        defer { grant.cancellation.removeObserver(observer) }
        let clientAuthority = lock.withLock { clientAuthorityOwner }
        try await Exchange.$scope.withValue(.init(grant: grant, cancellation: cancellation, requestID: UUID())) {
            guard !cancellation.isCancelled, !grant.cancellation.isCancelled else { throw CancellationError() }
            if let clientAuthority {
                await clientAuthority.withAuthenticatedGrant(grant: grant, cancellation: cancellation, operation: operation)
            } else { await operation() }
        }
    }
    private func grant() async throws -> BackendDeckCoreSecurityCaller {
        let caller: BackendDeckCoreSecurityCaller
        if let scope = Exchange.scope, !scope.cancellation.isCancelled, !scope.grant.cancellation.isCancelled {
            caller = await scope.grant.caller()
        } else {
            guard let endpoint = lock.withLock({ coreEndpoint }),
                  let actual = await endpoint.callers.match(authorization: "Bearer " + endpoint.unattendedToken), !actual.cancellation.isCancelled else {
                throw missing("authenticated core exchange")
            }
            caller = await actual.caller()
        }
        guard !caller.tiers.isEmpty else { throw NativeRPCError(code: "access-denied", message: "The core caller's grant has expired.") }
        return caller
    }
    public func withSessionStartContext(_ context: BackendDeckCoreSecurityCallContext,
        operation: @escaping @Sendable () async throws -> BackendDeckCoreSecurityToolOutput) async throws -> BackendDeckCoreSecurityToolOutput {
        #if TD_HOST_ACCOUNT_BRIDGE
        return try await contexts.withContext(context) { [self] native in
            let rpc = try await authority().rpc(native)
            return try await BackendHOSTProfileScope.withContext(rpc) { try await operation() }
        }
        #else
        return try await operation()
        #endif
    }
    public func startSession(_ raw: NativeRPCValue) async throws -> NativeRPCValue {
        let caller = try await grant()
        guard caller.kind != .remote else { throw missing("device-aware session starter") }
        var input = try JSONDecoder().decode(BackendCreateSessionInput.self, from: raw.encodedJSON())
        if input.chat != false && BackendCreateSessionInput.chatProviders.contains(input.provider ?? "claude") {
            let graph = try sessions()
            let sender = await graph.lifecycle.conversationSender(caller)
            input = Self.chatJobInput(input, sender: sender, title: raw["title"].string)
        }
        // An AI's own start: a chat unless it asked for a terminal (mode: "terminal").
        // A terminal carries the title it was given (a chat has it in its job above).
        let session = try await sessions().lifecycle.create(input, context: .init(rememberTab: true, fromAI: true),
            named: Self.terminalTitle(input, title: raw["title"].string))
        return try NativeRPCValue.parseJSON(JSONEncoder().encode(session))
    }
    static func terminalTitle(_ input: BackendCreateSessionInput, title: String?) -> String? {
        let given = (title ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return input.teamJob != nil || given.isEmpty ? nil : String(given.prefix(80))
    }
    /// The starter of a command that outlived the app, for the news of its end.
    public func noteStarted(sessionID: String, starter: String) {
        lock.withLock { coreControl }?.noteStarted(sessionID: sessionID, starter: starter)
    }
    static func chatJobInput(_ original: BackendCreateSessionInput, sender: BackendTeamChatSender, title: String?) -> BackendCreateSessionInput {
        guard original.chat != false, BackendCreateSessionInput.chatProviders.contains(original.provider ?? "claude") else { return original }
        var input = original
        input.chat = true; input.resume = false; input.resumeConversationId = nil
        input.teamJob = BackendTeamChatJob(fromID: sender.id, fromName: sender.name,
            agentID: input.agentProfileID ?? input.provider ?? "agent", agentName: input.agentProfileID ?? input.provider ?? "Agent",
            title: title ?? URL(fileURLWithPath: input.cwd).lastPathComponent)
        input.origin = .copilot
        return input
    }
    public func writeSession(_ id: String, _ data: String) async throws {
        _ = try await grant(); try await sessions().lifecycle.write(sessionID: id, data: data)
    }
    public func closeSession(_ id: String) async throws {
        _ = try await grant(); try await sessions().lifecycle.close(sessionID: id)
    }
    public func accountTranscriptScope() async throws -> NativeTranscriptScope {
        let graph = try sessions()
        #if TD_HOST_ACCOUNT_BRIDGE
        // L8 (10 Oct): deck-core's own tools (sessions_get / sessions_transcript / sessions.start) reach
        // here with an authenticated core caller (grant()) but no profile-read scope, so every transcript
        // read refused with "the original authorized profile-read context has not been fully connected".
        // The caller is already narrowed by transcriptScope; the account list itself is read as the app
        // owner, exactly as the task transcript locator and startup do.
        // HELPER DOWN (11 Oct): while the helper's line is down the last list it gave is used
        // (BackendTranscriptAccountFolders), so transcript readers keep reading.
        let accountFolders: [String]
        do {
            if BackendHOSTProfileScope.context == nil, NativeCompositionCallContext.rpc == nil {
                accountFolders = try await BackendHOSTProfileScope.withContext(try authority().localContext()) { try await graph.profiles.list(provider: "claude") }.map(\.configDir)
            } else { accountFolders = try await graph.profiles.list(provider: "claude").map(\.configDir) }
            BackendTranscriptAccountFolders.shared.remember(accountFolders)
        } catch { accountFolders = try BackendTranscriptAccountFolders.shared.whileHelperIsAway(error) }
        #else
        let accountFolders = try await graph.profiles.list(provider: "claude").map(\.configDir)
        #endif
        var scope = NativeTranscriptScope(configDirectory: configuration.systemDirectory("claude"),
            deviceHomesRoot: root.dataRoot.appendingPathComponent("remote/device-home").path,
            homeScopes: configuration.homeScopes, additionalConfigDirectories: accountFolders)
        scope.homeScopes.append(BackendCopilotSessionRuntime.homeScope(userData: root.dataRoot.path))
        return scope
    }
    /// The scope that reads one session's record (`recordScope`): the caller's grant, a session in a subfolder included.
    public func transcriptScope(record path: String) async throws -> NativeTranscriptScope {
        try await BackendCompositionAuthorityTranscripts.recordScope(path, granted: transcriptScope())
    }
    /// An open project, or the folder of a session this app holds: the tools ask for a session only after the caller may
    /// see it. Inside the caller's granted folders either way.
    static func readsTranscripts(in folder: String, projects: [String], sessionFolders: [String], granted: [String]?) -> Bool {
        (projects.contains(folder) || sessionFolders.contains(folder)) &&
            (granted == nil || granted!.contains { BackendCompositionAuthority.within(folder, $0) })
    }
    public func transcriptScope(project: String? = nil) async throws -> NativeTranscriptScope {
        let caller = try await grant()
        var scope = try await accountTranscriptScope()
        switch caller.kind {
        case .local: break
        case .key: scope.projectFolders = caller.folders
        case .session:
            guard let id = caller.sessionID,
                  let record = await (try sessions()).lifecycle.metadata(sessionID: id),
                  record.session.provider == "claude", let configuration = record.transcriptConfiguration else { throw missing("session transcript attribution") }
            scope.configDirectory = configuration; scope.additionalConfigDirectories = []; scope.deviceHomesRoot = nil
            scope.projectFolders = caller.projectRoot.map { [$0] } ?? []
        case .remote:
            guard let id = caller.deviceID else { throw missing("remote transcript caller") }
            scope = try await remoteTranscriptScope(deviceID: id)
        }
        if let project {
            let known = state.listProjects().compactMap { $0["path"].string } + [state.copilotRoot()]
            let held = (try? authority().prepared.manager.list().map(\.cwd)) ?? []
            guard Self.readsTranscripts(in: project, projects: known, sessionFolders: held, granted: scope.projectFolders) else {
                throw NativeRPCError(code: "access-denied", message: "The transcript folder is outside this core caller's grant.")
            }
            scope.projectFolders = [project]
        }
        return scope
    }
    public func evidenceContext() throws -> NativeRPCContext {
        guard let scope = Exchange.scope, !scope.cancellation.isCancelled, !scope.grant.cancellation.isCancelled else { throw missing("evidence caller") }
        return .init(caller: .page, ownerID: "core-evidence:" + scope.requestID.uuidString,
            requestID: scope.requestID, capabilities: ["files.read", "git.read", "projects.read"])
    }
    public func filesystemScope(_ context: NativeRPCContext) async throws -> BackendFilesystemScope {
        if context.caller == .nativeApp { return try await authority().filesystemScope(context) }
        if context.ownerID.hasPrefix("core-evidence:") { return try await evidenceFilesystemScope(context) }
        return try await authority().filesystemScope(context)
    }
    /// The read-only folders of the call this evidence context was made for (never a widening; gone when the call is).
    func evidenceFilesystemScope(_ context: NativeRPCContext) async throws -> BackendFilesystemScope {
        if let exchange = Exchange.scope, context.requestID == exchange.requestID,
           context.ownerID == "core-evidence:" + exchange.requestID.uuidString {
            let caller = try await grant()
            let known = state.listProjects().compactMap { $0["path"].string } + [state.copilotRoot()]
            let paths: [String]
            switch caller.kind {
            case .local: paths = known
            case .key: paths = caller.folders ?? known
            case .session: paths = caller.projectRoot.map { [$0] } ?? []
            case .remote: throw missing("remote filesystem authority")
            }
            return .init(readRoots: caller.tiers.contains(.read) ? paths.map { URL(fileURLWithPath: $0) } : [], writeRoots: [],
                         keyClosed: BackendCompositionAuthority.keyClosed(caller, dataRoot: configuration.dataDirectory))
        }
        throw missing("evidence caller")
    }
    /// Policies passed here are ALREADY wrapped by their owner (nativePolicy/wrapped).
    public func replaceContributions(owner: String, _ bundles: [BackendDeckCoreCatalogueBundle], policiesWrapped: Bool = false) throws {
        let metadata = bundles.flatMap(\.metadata), policies = bundles.flatMap(\.policies)
        let others = lock.withLock { extraMetadataByOwner.filter { $0.key != owner }.values.flatMap { $0 } }
        _ = try BackendDeckCoreCatalogueRegistry(metadata: others + metadata)
        lock.withLock {
            if extraMetadataByOwner[owner] == nil { contributionOrder.append(owner) }
            extraMetadataByOwner[owner] = metadata
            extraPoliciesByOwner[owner] = policiesWrapped ? policies : policies.map(wrapped)
        }
    }
    public func liveMetadata() -> [BackendDeckCoreCatalogueMetadata] {
        let values = lock.withLock { (contributionOrder.flatMap { extraMetadataByOwner[$0] ?? [] }, clientAuthorityOwner) }
        return values.0 + (values.1?.liveMetadata() ?? [])
    }
    public func livePolicies() -> [BackendDeckCoreSecurityToolPolicy] {
        let values = lock.withLock { (contributionOrder.flatMap { extraPoliciesByOwner[$0] ?? [] }, clientAuthorityOwner) }
        return values.0 + (values.1?.livePolicies() ?? []).map(wrapped)
    }
    public func beforeListing() async throws { try await clients().refreshPluginTools() }
    private func policy(_ id: String) throws -> BackendDeckCoreSecurityToolPolicy {
        try lock.withLock { guard !closed, let policy = clientPolicies[id] else { throw missing("MCP policy " + id) }; return policy }
    }
    public func mcpPolicies() throws -> [BackendDeckCoreSecurityToolPolicy] {
        try BackendDeckCoreEventsTools.mcpPolicies(provider: self).map { seed in
            let id = seed.tool.id
            return wrapped(BackendDeckCoreSecurityToolPolicy(tool: seed.tool, aliases: seed.aliases, audience: seed.audience,
                keyRequiresTasks: seed.keyRequiresTasks, spendsDeviceInput: seed.spendsDeviceInput,
                summary: { [self] args, context in try policy(id).summary(args, context) },
                precheck: { [self] args, context in try policy(id).precheck?(args, context) },
                precheckAsync: { [self] args, context in try await policy(id).precheckAsync?(args, context) },
                escalate: { [self] args, context in try policy(id).escalate?(args, context) },
                ownerMustAnswer: { [self] args in try policy(id).ownerMustAnswer?(args) ?? false },
                redactArgs: { [self] args in try policy(id).redactArgs?(args) ?? args },
                run: { [self] args, context in try await policy(id).run(args, context) }))
        }
    }
    public func bindRemote(trust: BackendRemoteTrustStore, host: BackendRemoteHost, windows: BackendRemoteServeWindowGrants) {
        lock.withLock { remoteTrust = trust; remoteHost = host; remoteWindows = windows }
    }
    public func bindMachines(_ coordinator: BackendMachineCoordinator) { lock.withLock { machineCoordinator = coordinator } }
    public func bindBrowser(release: @escaping @Sendable (String) async throws -> Void) { lock.withLock { releaseBrowser = release } }
    /// Lane BR: the hook endpoint's extra context (attached browser windows, TS index.ts contextFor).
    public func bindHookContext(_ hook: @escaping @Sendable (BackendSessionHookEvent) async throws -> String?) { lock.withLock { hookAdditional = hook } }
    public func updateBrowserWindows(_ rows: [String: [NativeRPCValue]]) { lock.withLock { windowRows = rows } }
    public func browserWindows(sessionID: String) -> [NativeRPCValue] { lock.withLock { windowRows[sessionID] ?? [] } }
    public func reachesDeviceWindows(_ id: String) async -> Bool {
        guard let windows = lock.withLock({ remoteWindows }) else { return false }
        return (try? await windows.drives(id)) == true
    }
    public func remoteBrowserPrincipal(_ context: NativeRPCContext) async throws -> BackendBrowserPrincipal {
        guard context.caller == .pairedDevice, let trust = lock.withLock({ remoteTrust }),
              await trust.isApproved(context.ownerID), await trust.kindOf(context.ownerID) == .mine,
              await reachesDeviceWindows(context.ownerID) else { throw missing("the live My-device window grant") }
        return .init(ownerID: context.ownerID, managesWindows: true)
    }
    /// A paired device passes one of the owner-only browser window checks (BackendRemoteOwnerScope.browserWindowChecks):
    /// approved, the person's own, its live window grant, Full control (27 Oct walk, h).
    public func remoteBrowserOwnerCheck(_ context: NativeRPCContext, operation: String, file: URL?) async -> Bool {
        guard context.caller == .pairedDevice, let trust = lock.withLock({ remoteTrust }), await trust.isApproved(context.ownerID) else { return false }
        return BackendRemoteOwnerScope.opensBrowserWindows(level: await trust.phoneAccess(context.ownerID), kind: await trust.kindOf(context.ownerID),
            drivesWindows: await reachesDeviceWindows(context.ownerID), operation: operation, file: file)
    }
    public func hostHoldsWindows() async -> Bool { lock.withLock { !windowRows.isEmpty } }
    public func releaseSession(_ id: String) async throws {
        if let release = lock.withLock({ releaseBrowser }) { try await release(id) }
        if let host = lock.withLock({ remoteHost }) { await host.sessionsChanged() }
    }
    /// A session got a new name on this Mac: paired phones get the session list again (they read names from it).
    public func sessionsRenamed() async {
        if let host = lock.withLock({ remoteHost }) { await host.sessionsChanged() }
    }
    /// 28 Oct (bug C): a session started or came back on this Mac (by hand, a restore, a held row, a restart of the
    /// session helper, an account switch): paired phones get the session list at once (`BackendRemoteSessionListNotice`).
    public func sessionStartedHere(_ event: BackendSessionLifecycleEvent) async {
        guard BackendRemoteSessionListNotice.announces(event), let host = lock.withLock({ remoteHost }) else { return }
        await host.sessionsChanged()
    }
    public func hookContext(_ event: BackendSessionHookEvent) async throws -> String? {
        if let hook = lock.withLock({ hookAdditional }) { return try await hook(event) }
        // The native hook server still supplies its provider context; extra
        // context is optional until a task/routine is actually attached.
        return nil
    }
    public func remoteAuthority() -> BackendCompositionRemoteAuthority {
        .init(filesystem: { [self] context in
            guard let id = context.caller.deviceID else { throw missing("remote identity") }
            return try await remoteFilesystem(deviceID: id, tiers: context.caller.tiers)
        }, transcripts: { [self] project, context in
            guard let id = context.caller.deviceID else { throw missing("remote identity") }
            var scope = try await remoteTranscriptScope(deviceID: id)
            if let project {
                guard scope.projectFolders?.contains(where: { BackendCompositionAuthority.within(project, $0) }) == true else { throw missing("remote project grant") }
                scope.projectFolders = [project]
            }
            return scope
        }, requireSession: { [self] id, context in
            guard let trust = lock.withLock({ remoteTrust }), let device = context.caller.deviceID,
                  await trust.isApproved(device), await trust.sessionShared(device, session: id) else { throw missing("remote session grant") }
        }, launch: { [self] input, context in
            guard let id = context.caller.deviceID else { throw missing("remote identity") }
            return .init(deviceBoundary: try await deviceBoundary(deviceID: id, folder: input.cwd), rememberTab: true)
        })
    }
    /// The folder sandbox a phone's chat or session start runs in, or nil for the person's own device at Full control
    /// (27 Oct, Decker D2: it gets what a start on this Mac gets; #27: a guest keeps its sandbox at any level). The
    /// device's approval and its reach of the folder are checked either way.
    public func phoneStartBoundary(deviceID: String, folder: String) async throws -> BackendDeviceBoundary? {
        let boundary = try await deviceBoundary(deviceID: deviceID, folder: folder)
        guard let trust = lock.withLock({ remoteTrust }) else { return boundary }
        return BackendINT2PhoneAccessLevel.sandboxesStarts(await trust.phoneAccess(deviceID), kind: await trust.kindOf(deviceID)) ? boundary : nil
    }
    public func deviceBoundary(deviceID: String, folder: String) async throws -> BackendDeviceBoundary {
        guard let trust = lock.withLock({ remoteTrust }), await trust.isApproved(deviceID), await trust.canReachFolder(deviceID, folder: folder) else {
            throw NativeRPCError(code: "access-denied", message: "The device no longer has this folder grant.")
        }
        return .init(deviceKey: deviceID, folder: folder)
    }
    private func remoteFilesystem(deviceID: String, tiers: Set<BackendMCPTier>) async throws -> BackendFilesystemScope {
        guard let trust = lock.withLock({ remoteTrust }), await trust.isApproved(deviceID) else { throw missing("approved device") }
        let offered = state.listProjects().compactMap { $0["path"].string }
        let reach = await trust.reach(deviceID, offered: offered, home: configuration.homeDirectory.path)
        let paths = reach.folders.map { URL(fileURLWithPath: $0) }
        return .init(readRoots: tiers.contains(.read) ? paths : [], writeRoots: tiers.contains(.act) || tiers.contains(.alter) ? paths : [])
    }
    private func remoteTranscriptScope(deviceID: String) async throws -> NativeTranscriptScope {
        guard let trust = lock.withLock({ remoteTrust }), await trust.isApproved(deviceID) else { throw missing("approved device") }
        let offered = state.listProjects().compactMap { $0["path"].string }
        let reach = await trust.reach(deviceID, offered: offered, home: configuration.homeDirectory.path)
        var scope = try await accountTranscriptScope()
        scope.projectFolders = reach.folders
        // Guest callers never inherit the desktop's account transcript roots.
        if await trust.kindOf(deviceID) == .guest {
            scope.configDirectory = root.dataRoot.appendingPathComponent("remote/device-home").appendingPathComponent(deviceID).appendingPathComponent(".claude").path
            scope.additionalConfigDirectories = []; scope.deviceHomesRoot = nil
        }
        return scope
    }
    public func guestGitPlanner() -> BackendGitRunner.DevicePlanner {
        { [self] context, plan in
            let device: String?
            if context.caller == .pairedDevice { device = context.ownerID }
            else if let exchange = Exchange.scope, context.requestID == exchange.requestID {
                device = try await grant().deviceID
            } else { device = try await authority().rpcCaller(context).deviceID }
            guard let device else { return plan }
            let boundary = try await deviceBoundary(deviceID: device, folder: plan.cwd)
            guard let confinement = await (try sessions()).macConfinement else { throw missing("the session owner's Mac confinement") }
            // Guest Git keeps no owner's token, SSH agent or account-home env.
            let path = plan.environment["PATH"] ?? configuration.inheritedEnvironment["PATH"] ?? ""
            let account = BackendAccountLaunch(profile: nil, environment: [:], path: path)
            let confined = try await confinement.resolve(command: plan.command, args: plan.arguments,
                input: .init(cwd: plan.cwd, provider: "shell"), account: account, context: .init(deviceBoundary: boundary))
            var environment = ["PATH": path, "LC_ALL": "C", "GIT_TERMINAL_PROMPT": "0", "GIT_PAGER": "cat", "PAGER": "cat"]
            environment.merge(confined.environment) { _, value in value }
            for key in confined.removeEnvironment { environment[key] = nil }
            return .init(command: confined.command, arguments: confined.args, environment: environment,
                cwd: confined.hostCwd ?? plan.cwd)
        }
    }
    // The shared lifecycle fanout already delivers these to usage. Tasks'
    // monitor follows that same lifecycle directly, so no duplicate PTY parse.
    public func noteStatus(sessionID: String, status: String) async {
        let fields = lock.withLock { (taskMonitor, reportTask) }
        guard let monitor = fields.0, let status = BackendSessionStatus(rawValue: status) else { return }
        do { try await monitor.noteStatus(sessionID: sessionID, status: status) } catch { fields.1?(error.localizedDescription) }
    }
    public func noteExit(sessionID: String, exitCode: Int) async {
        let fields = lock.withLock { (taskMonitor, reportTask) }
        do { try await fields.0?.noteExit(sessionID: sessionID, exitCode: exitCode) } catch { fields.1?(error.localizedDescription) }
    }
    public func bindTaskMonitor(_ monitor: BackendTaskTurnMonitor, report: @escaping @Sendable (String) -> Void) {
        lock.withLock { taskMonitor = monitor; reportTask = report }
    }
    public func noteTaskSend(_ id: String) async { if let monitor = lock.withLock({ taskMonitor }) { await monitor.noteSend(sessionID: id) } }
    public func bindTasks(wake: @escaping @Sendable () async -> Void, stop: @escaping @Sendable () async -> Void,
                          http: any BackendDeckCoreSecurityTaskHTTP) { lock.withLock { taskWake = wake; taskStop = stop; taskHTTP = http } }
    public func answer(method: String, path: String, authorization: String?, body: String) async throws -> BackendDeckCoreSecurityHTTPResponse {
        guard let actual = lock.withLock({ taskHTTP }) else { throw missing("the task HTTP owner") }
        return try await actual.answer(method: method, path: path, authorization: authorization, body: body)
    }
    public func tasksWake() async { if let wake = lock.withLock({ taskWake }) { await wake() } }
    public func stopTasks() async { if let stop = lock.withLock({ taskStop }) { await stop() } }
    public func stopPlugins() async { if let clients = lock.withLock({ clientOwner }) { await clients.plugins?.stopAll() } }
    public func gitStatus(cwd: String) async throws -> NativeRPCValue {
        guard let files = lock.withLock({ fileOwner }) else { throw missing("Git") }
        return try await files.git.status(cwd: cwd, context: evidenceContext())
    }
    public func alerts(projectPath: String) async throws -> NativeRPCValue {
        guard let usage = lock.withLock({ usageOwner }) else { throw missing("alerts") }
        return try await usage.alerts.project(projectPath, context: evidenceContext())
    }
    public func collectFolderDiff(sessions: [NativeRPCValue], cwd: String, path: String?, maxFiles: Int) async throws -> NativeRPCValue {
        guard let files = lock.withLock({ fileOwner }) else { throw missing("Git review") }
        return try await BackendDeckToolsFleetDiff.collect(review: files.review, cwd: cwd, path: path, maxFiles: maxFiles, context: evidenceContext())
    }

    public func knownFolder(_ path: String, context: BackendDeckCoreSecurityCallContext) throws -> String { try clientMCP().knownFolder(path, context: context) }
    public func resolveAdd(_ request: NativeRPCValue) throws -> NativeRPCValue { try clientMCP().resolveAdd(request) }
    public func resolveEdit(_ request: NativeRPCValue) throws -> NativeRPCValue { try clientMCP().resolveEdit(request) }
    public func resolveRemove(_ request: NativeRPCValue) throws -> NativeRPCValue { try clientMCP().resolveRemove(request) }
    public func resolveInstall(_ request: NativeRPCValue) throws -> NativeRPCValue { try clientMCP().resolveInstall(request) }
    public func list(projectPath: String?) async throws -> [NativeRPCValue] { try await clientMCP().list(projectPath: projectPath) }
    public func add(_ request: NativeRPCValue) async throws -> NativeRPCValue { try await clientMCP().add(request) }
    public func edit(_ request: NativeRPCValue) async throws -> NativeRPCValue { try await clientMCP().edit(request) }
    public func remove(_ request: NativeRPCValue) async throws -> NativeRPCValue { try await clientMCP().remove(request) }
    public func inventory(id: String, projectPath: String?) async throws -> NativeRPCValue { try await clientMCP().inventory(id: id, projectPath: projectPath) }
    public func disconnect(id: String) async throws -> NativeRPCValue? { try await clientMCP().disconnect(id: id) }
    public func call(id: String, tool: String, arguments: NativeRPCValue, projectPath: String?) async throws -> NativeRPCValue { try await clientMCP().call(id: id, tool: tool, arguments: arguments, projectPath: projectPath) }
    public func store(projectPath: String?) async throws -> NativeRPCValue { try await clientMCP().store(projectPath: projectPath) }
    public func store(projectPath: String?, refreshEnvironment: Bool) async throws -> NativeRPCValue { try await clientMCP().store(projectPath: projectPath, refreshEnvironment: refreshEnvironment) }
    public func install(_ request: NativeRPCValue) async throws -> NativeRPCValue { try await clientMCP().install(request) }
    public func toolFile(name: String, scope: String, projectPath: String?) async throws -> NativeRPCValue? { try await clientMCP().toolFile(name: name, scope: scope, projectPath: projectPath) }
}
