import Foundation
import TerminalDeckNativeCore

public protocol BackendBrowserToolReach: BackendLaunchCapability {
    func reachesDeviceWindows(_ deviceKey: String) async -> Bool
    func hostHoldsWindows() async -> Bool
}
public struct BackendBrowserToolReachAdapter: BackendBrowserToolReach, Sendable {
    public let readiness: BackendLaunchReadiness
    private let device: @Sendable (String) async -> Bool
    private let host: @Sendable () async -> Bool
    public init(readiness: BackendLaunchReadiness, reachesDeviceWindows: @escaping @Sendable (String) async -> Bool,
                hostHoldsWindows: @escaping @Sendable () async -> Bool) {
        self.readiness = readiness; device = reachesDeviceWindows; host = hostHoldsWindows
    }
    public func reachesDeviceWindows(_ deviceKey: String) async -> Bool { await device(deviceKey) }
    public func hostHoldsWindows() async -> Bool { await host() }
}

/// The actual ready session-tools/project-tools seam. Prepare, compose, spawn,
/// bind and unwind are one transaction; root sends process events here so a
/// fast child exit cannot race binding into a leaked caller/seat/config.
public actor BackendCoordinatedSessionLaunch {
    public struct Result: Sendable {
        public let session: BackendSessionMeta
        public let notices: [String]
        public let browserTools: Bool
        public let projectTools: Bool
        public let implementations: Set<BackendMCPImplementation>
    }
    private let launcher: BackendSessionLauncher
    private let providers: any BackendProviderLaunchResolver
    #if TD_HOST_ACCOUNT_BRIDGE
    private let sessionTools: any BackendHOSTOrdinaryToolLeaseOwner
    private let projectTools: any BackendHOSTProjectToolLeaseOwner
    private let hostMachineID: String
    #else
    private let sessionTools: BackendSessionToolLeases
    private let projectTools: BackendProjectToolComposition
    #endif
    private let reach: any BackendBrowserToolReach
    private var chatSurvival = false
    public func setChatSurvival(_ enabled: Bool) { chatSurvival = enabled }
    private let gate = BackendSessionAsyncGate()
    private var arrivalReadiness: (id: UUID, lifetime: CloudArrivalWriteLifetime, admitted: (@Sendable () async throws -> Bool)?, action: @Sendable () async throws -> Void)?
    public func bindArrivalReadiness(id: UUID, admitted: (@Sendable () async throws -> Bool)? = nil,
        action: @escaping @Sendable () async throws -> Void) {
        arrivalReadiness?.lifetime.invalidate()
        arrivalReadiness = (id, CloudArrivalWriteLifetime(), admitted, action)
    }
    public func clearArrivalReadiness(id: UUID) {
        if arrivalReadiness?.id == id {
            arrivalReadiness?.lifetime.invalidate()
            arrivalReadiness = nil
        }
    }
    public typealias ArrivalLaunchValidator = @Sendable (BackendArrivalResolvedLaunch, BackendLaunchContext) async throws -> BackendArrivalLaunchRevalidation
    private var arrivalLaunchValidator: ArrivalLaunchValidator?
    public func setArrivalLaunchValidator(_ validator: @escaping ArrivalLaunchValidator) throws {
        guard arrivalLaunchValidator == nil, launches == 0, !stopped else { throw BackendArrivalW4AI.Failure.busy }
        arrivalLaunchValidator = validator
    }
    public typealias ArrivalProfileResolver = @Sendable (BackendCreateSessionInput, BackendProviderSpec, BackendLaunchContext) async throws -> BackendCreateSessionInput
    public typealias ArrivalProjectRequirements = @Sendable (BackendCreateSessionInput, BackendLaunchContext) async throws -> Set<String>
    private var arrivalProfileResolver: ArrivalProfileResolver?
    private var arrivalProjectRequirements: (id: UUID, resolve: ArrivalProjectRequirements)?
    public func setArrivalProfileResolver(_ resolver: @escaping ArrivalProfileResolver) throws {
        guard arrivalProfileResolver == nil, launches == 0, !stopped else { throw BackendArrivalW4AI.Failure.busy }
        arrivalProfileResolver = resolver
    }
    public func bindArrivalProjectRequirements(id: UUID, resolve: @escaping ArrivalProjectRequirements) {
        arrivalProjectRequirements = (id, resolve)
    }
    public func clearArrivalProjectRequirements(id: UUID) {
        if arrivalProjectRequirements?.id == id { arrivalProjectRequirements = nil }
    }
    private var launches = 0
    private var stopped = false
    private var agsBinding: BackendAGSLaunchBinding?
    private var agsChoices: BackendAGSSessionChoices?
    private var agsTabs: [String: String] = [:]
    /// The tool rules of the sessions this run of the app started, by session id (see BackendLaunchedToolRules).
    private var toolRules: [String: BackendLaunchedToolRules] = [:]
    public func launchedToolRules(sessionID: String, tabKey: String?) async -> BackendLaunchedToolRules {
        if let known = toolRules[sessionID] { return known }
        return await BackendLaunchedToolRules.saved(tabKey: tabKey, choices: agsChoices)
    }
    /// 22 Oct (Reviewer, finding 5): the tabs on the saved restore list (and held to start again). Their choices are
    /// kept when the 512-entry store is full, so a tab not restored yet keeps its model, effort and permission.
    private var agsSavedTabs: (@Sendable () async -> Set<String>)?
    public func setAgentSettingsBinding(_ binding: BackendAGSLaunchBinding, choices: BackendAGSSessionChoices,
                                        savedTabs: (@Sendable () async -> Set<String>)? = nil) throws {
        guard !gate.isBusy, launches == 0, !stopped, agsBinding == nil else { throw BackendSessionFailure.invalidInput("Agent settings launch binding already has an owner.") }
        agsBinding = binding; agsChoices = choices; agsSavedTabs = savedTabs
    }
    public var hasAgentSettingsBinding: Bool { agsBinding != nil }
    private var agentSettingsResolver: (@Sendable (BackendCreateSessionInput, BackendLaunchContext) async throws -> BackendCreateSessionInput)?
    public func setAgentSettingsResolver(_ resolver: @escaping @Sendable (BackendCreateSessionInput, BackendLaunchContext) async throws -> BackendCreateSessionInput) throws {
        guard !gate.isBusy, launches == 0, !stopped, agentSettingsResolver == nil else { throw BackendSessionFailure.invalidInput("The agent settings launch resolver already has an owner or active launch.") }
        agentSettingsResolver = resolver
    }
    /// session-verbs.ts noteNoVerbs: why a session was launched without the browser verbs,
    /// for the "cannot drive" line its agent is told (host-core.ts:1779).
    private var verbs: BackendAppSessionVerbsRegistry?
    public func setVerbsRegistry(_ registry: BackendAppSessionVerbsRegistry?) { verbs = registry }
    public init(launcher: BackendSessionLauncher, providers: any BackendProviderLaunchResolver,
                sessionTools: BackendSessionToolLeases, projectTools: BackendProjectToolComposition,
                reach: any BackendBrowserToolReach) throws {
        for (name, state) in [("provider resolution", providers.readiness), ("session MCP endpoint", sessionTools.readiness),
                              ("project MCP composition", projectTools.readiness), ("browser window reach", reach.readiness)] {
            guard state == .ready else { throw BackendSessionFailure.missingCapability(name) }
        }
        #if TD_HOST_ACCOUNT_BRIDGE
        hostMachineID = "" // Original local constructor preserves its existing identity.
        #endif
        self.launcher = launcher; self.providers = providers; self.sessionTools = sessionTools
        self.projectTools = projectTools; self.reach = reach
    }

    #if TD_HOST_ACCOUNT_BRIDGE
    public init(launcher: BackendSessionLauncher, providers: any BackendProviderLaunchResolver,
                sessionTools: any BackendHOSTOrdinaryToolLeaseOwner, projectTools: any BackendHOSTProjectToolLeaseOwner,
                reach: any BackendBrowserToolReach, machineID: String) throws {
        guard providers.readiness == .ready, sessionTools.readiness == .ready,
              projectTools.readiness == .ready, reach.readiness == .ready else {
            throw BackendSessionFailure.missingCapability("actual hosted tool and provider owners")
        }
        self.launcher = launcher; self.providers = providers; self.sessionTools = sessionTools
        self.projectTools = projectTools; self.reach = reach; hostMachineID = machineID
    }
    #endif
    public func create(_ input: BackendCreateSessionInput, context: BackendLaunchContext = BackendLaunchContext()) async throws -> Result {
        try await create(input, context: context, holding: BackendSessionHeldGates())
    }
    /// `held`: the caller's own gate, left while the start waits or a chat's AI starts up, and entered again before this
    /// returns. A start that had to wait is prepared again from the beginning: its login, seat and tools were given back.
    func create(_ input: BackendCreateSessionInput, context: BackendLaunchContext, holding held: BackendSessionHeldGates) async throws -> Result {
        try await launcher.starts.inTurn(leaving: held) { turn in
            try await BackendAGSLaunchBinding.retryingSelection {
                try await self.createWithSelection(input, context: context, held: held, turn: turn)
            }
        }
    }
    private func createWithSelection(_ input: BackendCreateSessionInput, context: BackendLaunchContext, held: BackendSessionHeldGates, turn: BackendSessionStarts.Turn) async throws -> Result {
        #if TD_HOST_ACCOUNT_BRIDGE
        return try await BackendHOSTMixedLeaseRoute.$hosted.withValue((input.chat == true && chatSurvival && context.deviceBoundary == nil && context.appFenceID == nil && !context.isAppComposed) || BackendHOSTMixedLeaseRoute.eligible(input, context)) {
            try await createRouted(input, context: context, held: held, turn: turn)
        }
        #else
        return try await createRouted(input, context: context, held: held, turn: turn)
        #endif
    }
    private func createRouted(_ input: BackendCreateSessionInput, context: BackendLaunchContext, held: BackendSessionHeldGates, turn: BackendSessionStarts.Turn) async throws -> Result {
        try Task.checkCancellation()
        // 18 Oct (#413): preparing a launch's tools (which can wait on MCP or project endpoints) runs outside the gate, so
        // several starts (a tab restore) prepare side by side and an ended session is cleaned up meanwhile. Only
        // spawn-to-bind stays one transaction with process events, so a fast exit still cannot race the binding.
        launches += 1; defer { launches -= 1 }
        guard !stopped else { throw BackendSessionFailure.closed }
        try Task.checkCancellation()
        // One setup for every AI (19 Nov): the project's skills, rule files, agents and guards are made the same for
        // Claude, Codex and Gemini when a session opens in it (background, at most once per project every 5 s).
        var requested = input
        // This key comes from the existing authorized saved ledger restore path.
        var ownSavedChoice = false
        if requested.agentSettings == nil, BackendAGSLaunchScope.restoring, let key = requested.tabKey {
            requested.agentSettings = try await agsChoices?.choice(tabKey: key)
            ownSavedChoice = requested.agentSettings != nil
        }
        let resolving = requested
        let input = try await BackendAGSLaunchScope.$ownSavedChoice.withValue(ownSavedChoice) {
            try await agentSettingsResolver?(resolving, context)
        } ?? requested
        guard let readiness = arrivalReadiness else {
            return try await createPrepared(input, context: context, held: held, turn: turn, ownSavedChoice: ownSavedChoice)
        }
        let admitted = try await readiness.admitted?()
        try Task.checkCancellation()
        guard arrivalReadiness?.id == readiness.id, !stopped else { throw CancellationError() }
        try readiness.lifetime.check()
        if admitted == false {
            return try await createPrepared(input, context: context, held: held, turn: turn, ownSavedChoice: ownSavedChoice, resolveArrivalProfile: false)
        }
        let pending: BackendArrivalPendingLaunch?
        do {
            // G52 is metadata-only: no PATH/binary probe, tools or account-seat
            // allocation is permitted until this exact requirement set is ready.
            let resolved = try await providers.arrivalResolve(input, context: context)
            try Self.requireResolved(resolved, requested: input, context: context)
            guard let validator = arrivalLaunchValidator else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
            let validation = try await validator(resolved, context)
            let project = arrivalProjectRequirements
            let verifyProject: @Sendable () async throws -> Void = {
                if let project {
                    let helpers = try await project.resolve(resolved.input, context)
                    var expected = helpers
                    if let provider = resolved.input.provider, provider != "shell" { expected.insert(provider) }
                    guard expected == resolved.requirements.programs else { throw BackendArrivalW4AI.Failure.staleCatalog }
                    try await self.requireProjectBinding(project.id)
                }
            }
            try await verifyProject()
            let checked = BackendArrivalLaunchRevalidation(check: {
                try await validation.check()
                try await verifyProject()
            }, finalCheck: validation.finalCheck, rpc: validation.rpc)
            pending = .init(resolved: resolved, validation: checked, attachment: readiness.lifetime)
        } catch BackendArrivalW4AI.Failure.ownerBindingUnavailable {
            if admitted == true { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
            // Older injected barriers perform their own off/free/legacy admission.
            // The native account supplies explicit admission before metadata resolution.
            pending = nil
        }
        let selected = pending?.resolved.input ?? input
        return try await BackendArrivalLaunchScope.$pending.withValue(pending) {
            try await BackendArrivalB5LaunchScope.$requirements.withValue(pending?.resolved.requirements) {
                try await readiness.action()
                try Task.checkCancellation()
                guard self.arrivalReadiness?.id == readiness.id, !self.stopped else { throw CancellationError() }
                try readiness.lifetime.check()
                if let pending { try await pending.recheck(selected) }
                return try await self.createPrepared(selected, context: context, held: held, turn: turn, ownSavedChoice: ownSavedChoice)
            }
        }
    }

    private func requireProjectBinding(_ id: UUID) throws {
        guard !stopped, arrivalProjectRequirements?.id == id else { throw CancellationError() }
    }

    /// G52 must report the actual selected login/project and all project helpers.
    /// A missing inventory is an error, never a successful empty requirement set.
    static func requireResolved(_ resolved: BackendArrivalResolvedLaunch, requested: BackendCreateSessionInput? = nil,
        context: BackendLaunchContext = BackendLaunchContext()) throws {
        if let requested {
            guard requested.provider == nil || requested.provider == resolved.input.provider else {
                throw BackendSessionFailure.providerMismatch
            }
            var unchanged = resolved.input
            unchanged.provider = requested.provider
            unchanged.profileId = requested.profileId
            unchanged.homeProfileId = requested.homeProfileId
            unchanged.projectId = requested.projectId
            guard unchanged == requested else { throw BackendArrivalW4AI.Failure.incompleteSource }
        }
        let input = resolved.input, requirements = resolved.requirements
        guard let provider = input.provider, Self.validRequirementID(provider),
            input.agentSettings == nil || input.agentSettings?.provider == provider,
            input.shellAgent == nil, input.cwd.hasPrefix("/"), !input.cwd.contains("\0"),
            let project = input.projectId, PROJProjects.isValidID(project), project == requirements.projectId,
            !requirements.programs.contains(where: { $0.isEmpty || $0.contains(where: { $0.isNewline || $0 == "\0" }) }) else {
            throw BackendArrivalW4AI.Failure.incompleteSource
        }
        guard provider == "shell" || requirements.programs.contains(provider) else { throw BackendArrivalW4AI.Failure.incompleteSource }
        if BackendCreateSessionInput.chatProviders.contains(provider) {
            guard let profile = input.profileId, Self.validRequirementID(profile) else { throw BackendArrivalW4AI.Failure.incompleteSource }
            let login = BackendArrivalProgramSignIns.Requirement(provider: provider, profileId: profile)
            var settings = Set([login])
            if let home = input.homeProfileId, home != profile {
                guard Self.validRequirementID(home), provider == "claude", context.deviceBoundary == nil,
                    context.appFenceID == nil, !context.isAppComposed else { throw BackendArrivalW4AI.Failure.incompleteSource }
                settings.insert(.init(provider: provider, profileId: home))
            }
            guard requirements.providers == [login], requirements.settingsProviders.count == settings.count,
                Set(requirements.settingsProviders) == settings else {
                throw BackendArrivalW4AI.Failure.incompleteSource
            }
        } else {
            guard requirements.providers.isEmpty, requirements.settingsProviders.isEmpty else { throw BackendArrivalW4AI.Failure.incompleteSource }
        }
    }

    private static func validRequirementID(_ value: String) -> Bool {
        !value.isEmpty && !value.contains(where: { $0.isNewline || $0 == "\0" })
    }

    private func createPrepared(_ selected: BackendCreateSessionInput, context: BackendLaunchContext, held: BackendSessionHeldGates, turn: BackendSessionStarts.Turn,
        ownSavedChoice: Bool, resolveArrivalProfile: Bool = true) async throws -> Result {
        var input = selected
        let (path, provider) = try await BackendArrivalLaunchScope.selection(input, providers: providers)
        input.provider = provider.id
        if resolveArrivalProfile, BackendArrivalLaunchScope.pending == nil, arrivalReadiness != nil, let resolver = arrivalProfileResolver {
            input = try await resolver(input, provider, context)
            guard input.provider == provider.id else { throw BackendSessionFailure.providerMismatch }
        }
        if BackendArrivalLaunchScope.pending != nil {
            let executable = try BackendArrivalLaunchScope.Executable(input: input, path: path, provider: provider)
            let pinned = input
            return try await BackendArrivalLaunchScope.$executable.withValue(executable) {
                try await self.createWithExecutable(pinned, provider: provider, path: path, context: context, held: held, turn: turn, ownSavedChoice: ownSavedChoice)
            }
        }
        return try await createWithExecutable(input, provider: provider, path: path, context: context, held: held, turn: turn, ownSavedChoice: ownSavedChoice)
    }

    private func createWithExecutable(_ selected: BackendCreateSessionInput, provider: BackendProviderSpec, path: String,
        context: BackendLaunchContext, held: BackendSessionHeldGates, turn: BackendSessionStarts.Turn, ownSavedChoice: Bool) async throws -> Result {
        var input = selected
        var gated = false
        defer { if gated { gate.leave() } }
        guard !stopped else { throw BackendSessionFailure.closed }
        // Alignment can write guards/skills. It starts only after readiness,
        // before the same existing tool/session allocation path.
        BackendAISetupKeeper.alignSoon(cwd: input.cwd)
        // New starts ignore profile, seat and project permission defaults. Restores and live switches keep theirs.
        // R73 (Asad, reaffirmed 2 Nov): every new session from any surface starts in bypass; no start-mode choice.
        // LANDING-LIKE-CHAT fix: the one exception is the person's own explicit pick on this Mac's New session page
        // (`chosenStartPermission`, checked for this AI; a value it does not have refuses the start).
        if !BackendAGSLaunchScope.restoring, input.replaces == nil,
           let bypass = BackendTAGLaunchArguments.newSessionPermission(provider: provider.id) {
            let permission = try BackendTAGLaunchArguments.chosenStart(input.chosenStartPermission, provider: provider.id) ?? bypass
            input.permissionMode = permission
            if var settings = input.agentSettings {
                settings.permissionMode = permission
                input.agentSettings = settings
            }
        }
        let originalInput = input
        var resolvedInput = input
        resolvedInput.provider = provider.id
        let forDevice = context.deviceBoundary != nil
        let hostWindows = await reach.hostHoldsWindows()
        let deviceWindows: Bool
        if let device = context.deviceBoundary?.deviceKey { deviceWindows = await reach.reachesDeviceWindows(device) }
        else { deviceWindows = false }
        var browser: BackendPreparedToolLease?
        var agsPrepared: BackendAGSPreparedLaunch?
        var projectServerName: String?
        var project: BackendPreparedProjectTools?
        var created: BackendSessionMeta?
        let kept = KeptChoice()
        var notices: [String] = []
        do {
            if let settings = input.agentSettings {
                guard let agsBinding else { throw BackendSessionFailure.missingCapability("the selected-account agent settings launch binding") }
                if context.rememberTab { try await agsChoices?.prepareForLaunch() }
                projectServerName = try await projectTools.agentSettingsServerName(provider: provider.id, cwd: input.cwd, loginPath: path)
                let nativeNames = Set(["deck-control"] + (projectServerName.map { [$0] } ?? []))
                let preparing = input
                agsPrepared = try await BackendAGSLaunchScope.$ownSavedChoice.withValue(ownSavedChoice) {
                    try await agsBinding.prepare(preparing, settings: settings, context: context, nativeServerNames: nativeNames)
                }
                input = agsPrepared!.input; input.agentSettings = nil
                resolvedInput = input
            }
            let settings = agsPrepared?.settings
            // L8 (11 Oct): Codex and Gemini sessions get the same deck-control lease (same token, same grant), handed
            // over in their own config form below (BackendSessionAppTools). Before, they got none of the app's tools.
            if !context.isAppComposed && BackendSessionAppTools.handedTo(provider: provider.id) && settings?.mcpServers["deck-control"] != false && (!forDevice || hostWindows || deviceWindows) {
                do { browser = try await sessionTools.prepareOrdinary(restricting: settings?.allowedTools ?? input.allowedTools, deniedTools: settings?.deniedTools ?? input.deniedTools ?? [], taskID: input.taskID, taskProject: input.taskProject) }
                catch { if agsPrepared != nil { throw error }; notices.append("Browser/session tools are unavailable for this launch because their real endpoint or registered tools are not ready.") }
            } else if !context.isAppComposed {
                notices.append(forDevice && !hostWindows && !deviceWindows
                    ? "The device that started this session cannot serve browser windows."
                    : "This provider has no measured ordinary-session browser MCP override.")
            }
            if !forDevice && !context.isAppComposed && ["claude", "codex", "gemini"].contains(provider.id) && (projectServerName == nil || settings?.mcpServers[projectServerName!] != false) {
                do { project = try await projectTools.prepare(provider: provider.id, cwd: input.cwd, loginPath: path, allowedTools: settings?.allowedTools ?? input.allowedTools, deniedTools: settings?.deniedTools ?? input.deniedTools ?? [], taskID: input.taskID, taskProject: input.taskProject) }
                catch { if agsPrepared != nil { throw error }; notices.append("Project tools could not be supplied; the project's existing agent settings were kept. \(Self.safeError(error))") }
            }
            var environment = context.environmentOverrides
            for (name, value) in project?.environment ?? [:] { environment[name] = value }
            for (name, value) in browser?.environment ?? [:] { environment[name] = value }
            var files = (browser?.readableFiles ?? []) + (project?.readableFiles ?? [])
            // The same lease for every AI, translated by its CLI's adapter (BackendSessionAppTools).
            var browserArguments: [String] = []
            if let lease = browser {
                let handover = BackendSessionAppTools.handover(provider: provider.id, leaseArguments: lease.arguments, leaseFiles: lease.readableFiles,
                    taskSession: input.taskID != nil, environment: environment, inAgentSettings: agsPrepared != nil)
                browserArguments = handover.arguments
                for (name, value) in handover.environment { environment[name] = value }
                files += handover.readableFiles
                if let problem = handover.problem { notices.append(problem) }
            }
            // TRUTH-B: the MCP page's choices (server off, tool off, per AI, per agent), and its servers for Codex
            // and Gemini too (they were Claude Code's only). Never written into an AI's own config.
            if !context.isAppComposed, BackendSessionAppTools.handedTo(provider: provider.id) {
                let geminiDefaults = environment["GEMINI_CLI_SYSTEM_DEFAULTS_PATH"].map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                let page = BackendMcpPolicy.launch(provider: provider.id, cwd: input.cwd, agentID: input.agentProfileID ?? input.agentInstructions,
                    agentSettings: agsPrepared != nil, home: NSHomeDirectory(), inherited: ProcessInfo.processInfo.environment,
                    environment: environment, privateDirectory: geminiDefaults ?? BackendMcpPolicy.launchDirectory())
                browserArguments += page.arguments
                for (name, value) in page.environment { environment[name] = value }
                files += page.readableFiles
            }
            let boundary = context.deviceBoundary.map {
                BackendDeviceBoundary(deviceKey: $0.deviceKey, folder: $0.folder,
                    writableDirectories: $0.writableDirectories, readableFiles: $0.readableFiles + files,
                    readOnlyProjects: $0.readOnlyProjects)
            }
            #if TD_HOST_ACCOUNT_BRIDGE
            var currentHostLeases: [UUID] = []
            if BackendHOSTMixedLeaseRoute.hosted {
                if let browser { currentHostLeases.append(browser.id) }
                if let project { currentHostLeases.append(project.id) }
                if let agsPrepared { currentHostLeases.append(agsPrepared.hostLeaseID) }
            }
            guard context.hostMachineID.isEmpty || context.hostMachineID == hostMachineID else {
                throw BackendSessionFailure.invalidInput("This launch transaction belongs to a different actual machine.")
            }
            #else
            let currentHostLeases = context.hostLeaseIDs
            let hostMachineID = context.hostMachineID
            #endif
            let composed = BackendLaunchContext(deviceBoundary: boundary, appFenceID: context.appFenceID,
                extraArguments: context.extraArguments + browserArguments + (project?.arguments ?? []),
                rememberTab: context.rememberTab, environmentOverrides: environment,
                removeEnvironment: context.removeEnvironment, isAppComposed: context.isAppComposed,
                beforeExposure: context.beforeExposure, requiresInAppOwner: context.requiresInAppOwner || browser != nil || project != nil || agsPrepared != nil, hostLeaseIDs: currentHostLeases, hostMachineID: hostMachineID)
            var launchContext = composed
            if let agsPrepared, let agsBinding {
                var generated: NativeRPCValue = .object([])
                if let browser { generated = try await sessionTools.agentSettingsConfiguration(browser.id) }
                if let project {
                    let projectConfig = try await projectTools.agentSettingsConfiguration(project.id)
                    for field in projectConfig.fields ?? [] {
                        guard generated[field.key].isNullish else { throw BackendSessionFailure.invalidInput("Native MCP server names conflict.") }
                        generated = generated.setting(field.key, field.value)
                    }
                }
                launchContext = try await agsBinding.stage(agsPrepared, generatedServers: generated, context: composed, originalInput: originalInput)
            }
            let finalContext = launchContext
            let finalInput = resolvedInput
            await gate.enter(); gated = true
            guard !stopped else { throw BackendSessionFailure.closed }
            try Task.checkCancellation()
            // 31 Dec: written before the program starts. After it, an app that died in between left a session the helper
            // keeps without its settings: a restart lost its model and mode, and its tool limits read as "none".
            var keep: (@Sendable (String) async throws -> Void)?
            let preparedLaunch = agsPrepared
            if let settings { keep = { tab in try await self.keepChoice(settings, tab: tab, in: kept) } }
            let session = try await BackendAGSLaunchScope.$keepChoice.withValue(keep) {
                try await BackendAGSLaunchScope.$prepared.withValue(preparedLaunch) {
                    try await launcher.create(finalInput, context: finalContext, turn: turn, holding: held.adding(gate))
                }
            }
            created = session
            // Before the session's tools are bound to it: its first call finds the rule.
            toolRules[session.id] = agsPrepared.map { .settings(allowed: $0.settings.allowedTools, denied: $0.settings.deniedTools) } ?? .plain
            if let browser {
                #if TD_HOST_ACCOUNT_BRIDGE
                try await sessionTools.bind(browser.id, sessionID: session.id, machineID: hostMachineID)
                #else
                try await sessionTools.bind(browser.id, sessionID: session.id)
                #endif
            }
            if let project { try await projectTools.bind(project.id, sessionID: session.id) }
            if let agsPrepared, let agsBinding {
                try await agsBinding.bind(agsPrepared, session: session)
                if let tab = session.tabKey {
                    if kept.tab != tab { try await keepChoice(agsPrepared.settings, tab: tab, in: kept) }
                    agsTabs[session.id] = tab
                }
            }
            gated = false; gate.leave()
            var implementations: Set<BackendMCPImplementation> = []
            if let browser { implementations.insert(browser.implementation) }
            if let project { implementations.insert(project.implementation) }
            // host-core.ts noVerbs: an ordinary session that got no browser tools says why.
            if browser == nil, !context.isAppComposed, context.extraArguments.isEmpty, let verbs {
                let reason: BackendAppSessionNoVerbsReason = forDevice && !hostWindows && !deviceWindows ? .device
                    : provider.id != "claude" ? .provider : .endpoint
                await verbs.note(session.id, reason: reason)
            }
            let current = launcher.manager.list().first { $0.id == session.id } ?? session
            return Result(session: current, notices: notices, browserTools: browser != nil,
                projectTools: project != nil, implementations: implementations)
        } catch {
            if let agsPrepared, let agsBinding { await agsBinding.abandon(agsPrepared) }
            if let browser { await sessionTools.abandon(browser.id) }
            if let project { await projectTools.abandon(project.id) }
            if let created { toolRules[created.id] = nil; launcher.manager.kill(created.id); await launcher.removed(created.id, reason: .stopped) }
            await giveBack(kept)
            throw error
        }
    }
    /// What a launch wrote down for its tab, and what was there before it.
    private final class KeptChoice: @unchecked Sendable {   // one launch's own; only this actor touches it
        var tab: String?, before: AGSAgentSettings?
    }
    private func keepChoice(_ settings: AGSAgentSettings, tab: String, in kept: KeptChoice) async throws {
        guard let agsChoices else { return }
        let held = Set(launcher.manager.list().compactMap(\.tabKey)).union(agsTabs.values).union([tab])
            .union(await agsSavedTabs?() ?? [])
        let before = try await agsChoices.choice(tabKey: tab)
        try await agsChoices.save(tabKey: tab, settings: settings, keeping: held)
        kept.tab = tab; kept.before = before
    }
    /// The start failed: a tab that goes on (a restart of it did not come up) has its earlier settings again.
    private func giveBack(_ kept: KeptChoice) async {
        guard let tab = kept.tab, let agsChoices else { return }
        if let before = kept.before { try? await agsChoices.save(tabKey: tab, settings: before) }
        else { try? await agsChoices.remove(tabKey: tab) }
    }

    public func arrivalResourcesReleased(_ id: String) async { await launcher.arrivalResourcesReleased(id) }

    public func processExited(_ id: String) async {
        await gate.enter(); defer { gate.leave() }
        await sessionTools.release(sessionID: id); await projectTools.release(sessionID: id)
        await launcher.processExited(id)
    }
    public func removed(_ id: String, reason: BackendRemovalReason) async {
        await gate.enter(); defer { gate.leave() }
        // Revoke immediately even when it is a replacement. The replacement's
        // new token/key is independent, while its tab/conversation ids persist.
        await sessionTools.release(sessionID: id); await projectTools.release(sessionID: id)
        await verbs?.forget(id)
        toolRules[id] = nil
        if let tab = agsTabs.removeValue(forKey: id), reason != .replaced,
           !agsTabs.values.contains(tab) { try? await agsChoices?.remove(tabKey: tab) }
        await launcher.removed(id, reason: reason)
    }
    public func stop() async -> Bool {
        await gate.enter(); defer { gate.leave() }
        stopped = true
        // A chat whose AI is still starting has left the gate. It ends or is bound first, as when it kept the gate.
        while let start = launcher.starts.current {
            gate.leave(); await launcher.starts.finished(start); await gate.enter()
        }
        arrivalReadiness?.lifetime.invalidate()
        let ids = launcher.manager.list().map(\.id)
        launcher.manager.beginShutdown()
        await sessionTools.stop(); await projectTools.stop()
        let drained = await launcher.manager.drain()
        if drained { for id in ids { await launcher.processExited(id) } }
        return drained
    }


    private static func safeError(_ error: any Error) -> String {
        (error as? BackendSessionFailure)?.localizedDescription ?? "The registered project tool source could not complete launch composition."
    }
}
