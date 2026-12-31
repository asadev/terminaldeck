import Foundation
import TerminalDeckNativeCore

/// Required source-domain adapters. No implementation is silently replaced
/// by an empty environment, unrestricted launch, or a shell-only fallback.
public enum BackendLaunchReadiness: Sendable, Equatable {
    case ready
    case unavailable(String)
}

public protocol BackendLaunchCapability: Sendable {
    var readiness: BackendLaunchReadiness { get }
}

/// Set only in-process by Cloud Continue. A decoded value is never honoured, so renderer or saved input cannot request it.
public struct BackendCloudContinueMarker: Codable, Equatable, Sendable {
    public let inProcess: Bool
    init(inProcess: Bool) { self.inProcess = inProcess }
    static let continuing = BackendCloudContinueMarker(inProcess: true)
    public init(from decoder: any Decoder) throws { inProcess = false }
    public func encode(to encoder: any Encoder) throws { var container = encoder.singleValueContainer(); try container.encodeNil() }
}

public struct BackendProviderSpec: Sendable {
    public let id: String
    public let command: String
    public let args: [String]
    public let resumeArgs: [String]

    public init(id: String, command: String, args: [String], resumeArgs: [String]) {
        self.id = id; self.command = command; self.args = args; self.resumeArgs = resumeArgs
    }
}

public protocol BackendProviderLaunchResolver: BackendLaunchCapability {
    /// Port providers/loginPath/agent-binaries/customProviderSpec here. An
    /// explicit unavailable provider throws; it never resolves to "shell".
    func loginPath() async throws -> String
    /// G52 selects metadata without probing or requiring an installed executable.
    func arrivalResolve(_ input: BackendCreateSessionInput, context: BackendLaunchContext) async throws -> BackendArrivalResolvedLaunch
    func loginSessionEnvironment() async -> [String: String]
    func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec
}

public extension BackendProviderLaunchResolver {
    func arrivalResolve(_ input: BackendCreateSessionInput, context: BackendLaunchContext) async throws -> BackendArrivalResolvedLaunch {
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    func loginSessionEnvironment() async -> [String: String] { [:] }
}

/// Revalidation uses the retained selection/authority owners. It never selects a
/// replacement login or creates another consent receipt after the requirements wait.
public struct BackendArrivalLaunchRevalidation: Sendable {
  public let check: @Sendable () async throws -> Void
  public let finalCheck: @Sendable () throws -> Void
  public let rpc: NativeRPCContext?
  public init(check: @escaping @Sendable () async throws -> Void,
    finalCheck: @escaping @Sendable () throws -> Void, rpc: NativeRPCContext? = nil) {
    self.check = check
    self.finalCheck = finalCheck
    self.rpc = rpc
  }
}

struct BackendArrivalPendingLaunch: Sendable {
  let resolved: BackendArrivalResolvedLaunch
  let validation: BackendArrivalLaunchRevalidation
  let attachment: CloudArrivalWriteLifetime

  func requireSelection(_ input: BackendCreateSessionInput) throws {
    let selected = resolved.input
    guard input.provider == selected.provider, input.profileId == selected.profileId,
      input.homeProfileId == selected.homeProfileId, input.projectId == selected.projectId,
      input.cwd == selected.cwd, input.shellAgent == selected.shellAgent,
      input.taskID == selected.taskID, input.taskProject == selected.taskProject,
      input.agentProfileID == selected.agentProfileID, input.agentInstructions == selected.agentInstructions,
      input.resume == selected.resume, input.resumeConversationId == selected.resumeConversationId,
      input.replaces == selected.replaces, input.tabKey == selected.tabKey else {
      throw BackendSessionFailure.providerMismatch
    }
  }
  func recheck(_ input: BackendCreateSessionInput) async throws {
    try requireSelection(input)
    try attachment.check()
    try await validation.check()
    try attachment.check()
  }
}

/// One verified executable, obtained only after readiness, shared by AGS and
/// the launcher. This scope is in-process only and is never decoded from RPC.
enum BackendArrivalLaunchScope {
  struct Executable: Sendable {
    let input: BackendCreateSessionInput
    let path: String
    let provider: BackendProviderSpec
    let fingerprint: String

    init(input: BackendCreateSessionInput, path: String, provider: BackendProviderSpec) throws {
      guard input.provider == provider.id else { throw BackendSessionFailure.providerMismatch }
      self.input = input
      self.path = path
      self.provider = provider
      fingerprint = try BackendAGSSelectedAccountFacts.binaryFingerprint(provider.command)
    }
    func check() throws {
      guard try BackendAGSSelectedAccountFacts.binaryFingerprint(provider.command) == fingerprint else {
        throw BackendSessionFailure.unsupported("The selected CLI changed during launch. Start again.")
      }
    }
  }
  @TaskLocal static var pending: BackendArrivalPendingLaunch?
  @TaskLocal static var executable: Executable?

  static func selection(_ input: BackendCreateSessionInput,
    providers: any BackendProviderLaunchResolver) async throws -> (String, BackendProviderSpec) {
    if let pending { try await pending.recheck(input) }
    if let executable {
      guard input.provider == executable.provider.id, input.cwd == executable.input.cwd,
        input.profileId == executable.input.profileId, input.homeProfileId == executable.input.homeProfileId,
        input.projectId == executable.input.projectId else { throw BackendSessionFailure.providerMismatch }
      try executable.check()
      return (executable.path, executable.provider)
    }
    let path = try await providers.loginPath()
    let provider = try await providers.resolve(input, loginPath: path)
    if let pending {
      try await pending.recheck(input)
      guard input.provider == provider.id else { throw BackendSessionFailure.providerMismatch }
    }
    return (path, provider)
  }

  static func requireAccount(_ account: BackendAccountLaunch, input: BackendCreateSessionInput) throws {
    guard let pending else { return }
    try pending.requireSelection(input)
    guard BackendCreateSessionInput.chatProviders.contains(input.provider ?? "") else { return }
    // A nil identity cannot attest the selected login (notably an older account
    // adapter). Refuse before exec rather than accept another default account.
    guard account.profile?.id == input.profileId,
      (account.homeProfileID ?? account.profile?.id) == (input.homeProfileId ?? input.profileId) else {
      throw BackendSessionFailure.missingCapability("the exact pending launch account identity")
    }
  }

  static func checkBeforeDispatch(_ input: BackendCreateSessionInput) throws {
    guard let pending else { return }
    try pending.requireSelection(input)
    try pending.attachment.check()
    try pending.validation.finalCheck()
    try executable?.check()
  }

  static func withFinalMutation<T>(_ input: BackendCreateSessionInput, _ operation: () throws -> T) throws -> T {
    guard let pending else { return try operation() }
    return try pending.attachment.withMutation {
      try pending.requireSelection(input)
      try pending.validation.finalCheck()
      try executable?.check()
      return try operation()
    }
  }
}

/// AGS's existing facts reader calls this adapter. Legacy calls still use its
/// original resolver; a pending launch reads the already verified selection.
public struct BackendArrivalLaunchProviders: BackendProviderLaunchResolver {
  private let base: any BackendProviderLaunchResolver
  public static var originalRPC: NativeRPCContext? { BackendArrivalLaunchScope.pending?.validation.rpc }
  public var readiness: BackendLaunchReadiness { base.readiness }
  public init(_ base: any BackendProviderLaunchResolver) { self.base = base }
  public func loginPath() async throws -> String {
    if let executable = BackendArrivalLaunchScope.executable { return executable.path }
    return try await base.loginPath()
  }
  public func loginSessionEnvironment() async -> [String: String] { await base.loginSessionEnvironment() }
  public func arrivalResolve(_ input: BackendCreateSessionInput, context: BackendLaunchContext) async throws -> BackendArrivalResolvedLaunch {
    try await base.arrivalResolve(input, context: context)
  }
  public func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
    if BackendArrivalLaunchScope.executable != nil {
      let (path, provider) = try await BackendArrivalLaunchScope.selection(input, providers: base)
      guard path == loginPath else { throw BackendSessionFailure.providerMismatch }
      return provider
    }
    return try await base.resolve(input, loginPath: loginPath)
  }
}

public struct BackendAccountLaunch: Sendable {
    public let profile: BackendAccountIdentity?
    public let homeProfileID: String?
    public let environment: [String: String]
    public let removeEnvironment: Set<String>
    public let path: String
    /// Opaque launch allocation for a vault seat. Never expose it on the wire.
    public let reservationID: String?

    public init(profile: BackendAccountIdentity?, homeProfileID: String? = nil,
                environment: [String: String], removeEnvironment: Set<String> = [],
                path: String, reservationID: String? = nil) {
        self.profile = profile; self.homeProfileID = homeProfileID; self.environment = environment
        self.removeEnvironment = removeEnvironment; self.path = path; self.reservationID = reservationID
    }
}

public protocol BackendAccountLaunchResolver: BackendLaunchCapability {
    /// Port resolveProfile, accountEnv, keptUnavailable, splitHome, seatEnv and
    /// vaultPath here. The supplied environment must represent the established
    /// login/folder pair; unavailable managed keys are a launch error.
    func resolve(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
                 loginPath: String, context: BackendLaunchContext) async throws -> BackendAccountLaunch
    /// Resolve an unnamed Claude --continue from this account folder's own
    /// transcript metadata, excluding ids already claimed by a live tab.
    func continuingConversationID(_ input: BackendCreateSessionInput, account: BackendAccountLaunch,
                                  live: [BackendSessionMeta]) async throws -> String?
    func bind(_ account: BackendAccountLaunch, session: BackendSessionMeta) async throws
    func abandon(_ account: BackendAccountLaunch) async
    func exited(sessionID: String) async
}

public struct BackendDeviceBoundary: Codable, Equatable, Sendable {
    public let deviceKey: String
    public let folder: String
    public let writableDirectories: [String]
    public let readableFiles: [String]
    public let readOnlyProjects: [String]
    public init(deviceKey: String, folder: String, writableDirectories: [String] = [],
                readableFiles: [String] = [], readOnlyProjects: [String] = []) {
        self.deviceKey = deviceKey; self.folder = folder; self.writableDirectories = writableDirectories
        self.readableFiles = readableFiles; self.readOnlyProjects = readOnlyProjects
    }
    private enum CodingKeys: String, CodingKey { case deviceKey, folder, writableDirectories, readableFiles, readOnlyProjects }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deviceKey = try values.decode(String.self, forKey: .deviceKey)
        folder = try values.decode(String.self, forKey: .folder)
        writableDirectories = try values.decodeIfPresent([String].self, forKey: .writableDirectories) ?? []
        readableFiles = try values.decodeIfPresent([String].self, forKey: .readableFiles) ?? []
        readOnlyProjects = try values.decodeIfPresent([String].self, forKey: .readOnlyProjects) ?? []
    }
}

public struct BackendLaunchContext: Sendable {
    public let deviceBoundary: BackendDeviceBoundary?
    /// An app-owned fence name, not sandbox source or filesystem paths supplied
    /// by the renderer. The confinement adapter resolves the actual fence.
    public let appFenceID: String?
    public let extraArguments: [String]
    public let rememberTab: Bool
    /// Backend-owned guest Git/project additions, not renderer supplied env.
    public let environmentOverrides: [String: String]
    public let removeEnvironment: Set<String>
    /// Browser/project arguments composed by this backend do not turn an
    /// ordinary local session into an app-owned launch or disable its account seat.
    public let isAppComposed: Bool
    /// Backend-only: carried into `BackendSpawnSpec.beforeExposure`.
    public let beforeExposure: (@Sendable (String) -> Void)?
    public let requiresInAppOwner: Bool
    /// Backend transaction carriers only. Never decoded from renderer input.
    public let hostLeaseIDs: [UUID]
    public let hostMachineID: String
    /// The person's own window started it (the New session dialog, a + or ⌘T, the account chip, Shortcuts): the
    /// remembered Chat / Terminal choice applies when the request names none. Never set for an AI, a phone or a task.
    public let fromWindow: Bool
    /// An AI started it through the app's tools (Hoot, a lead, an AI app's sessions_start): a chat unless it asks
    /// for a terminal (Asad, 13 Oct: "every session and every agent runs in Chat mode by default").
    public let fromAI: Bool

    public init(deviceBoundary: BackendDeviceBoundary? = nil, appFenceID: String? = nil,
                extraArguments: [String] = [], rememberTab: Bool = true,
                environmentOverrides: [String: String] = [:], removeEnvironment: Set<String> = [],
                isAppComposed: Bool? = nil, beforeExposure: (@Sendable (String) -> Void)? = nil, requiresInAppOwner: Bool = false, hostLeaseIDs: [UUID] = [], hostMachineID: String = "",
                fromWindow: Bool = false, fromAI: Bool = false) {
        self.fromWindow = fromWindow; self.fromAI = fromAI
        self.deviceBoundary = deviceBoundary; self.appFenceID = appFenceID; self.beforeExposure = beforeExposure
        self.requiresInAppOwner = requiresInAppOwner
        self.hostLeaseIDs = hostLeaseIDs; self.hostMachineID = hostMachineID
        self.extraArguments = extraArguments; self.rememberTab = rememberTab
        self.environmentOverrides = environmentOverrides; self.removeEnvironment = removeEnvironment
        self.isAppComposed = isAppComposed ?? (!extraArguments.isEmpty || appFenceID != nil)
    }
}

public struct BackendConfinedLaunch: Sendable {
    public let command: String
    public let args: [String]
    public let environment: [String: String]
    public let removeEnvironment: Set<String>
    public let hostCwd: String?
    public let deviceKey: String?
    public let enforcedBoundary: Bool

    public init(command: String, args: [String], environment: [String: String] = [:],
                removeEnvironment: Set<String> = [], hostCwd: String? = nil,
                deviceKey: String? = nil, enforcedBoundary: Bool = false) {
        self.command = command; self.args = args; self.environment = environment
        self.removeEnvironment = removeEnvironment; self.hostCwd = hostCwd
        self.deviceKey = deviceKey; self.enforcedBoundary = enforcedBoundary
    }
}

public protocol BackendConfinementLaunchResolver: BackendLaunchCapability {
    /// Port planFor/proveConfinement/confineSpawn, granted-home environment,
    /// guest Git removals and the app fence. A requested boundary must be
    /// enforced before exec; an empty/unavailable boundary is never accepted.
    func resolve(command: String, args: [String], input: BackendCreateSessionInput,
                 account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch
}

public protocol BackendInstructionLaunchResolver: BackendLaunchCapability {
    /// Resolve model, deniedTools, noSkills and agentInstructions from the
    /// source catalog/owned instruction store, including unsupported-provider
    /// refusals. Returns argv tokens, never a shell command string.
    func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
                   context: BackendLaunchContext) async throws -> [String]
}

public protocol BackendSessionLedger: BackendLaunchCapability {
    /// This domain decides if a tab is really persisted (including the device
    /// id needed to restore confinement) and keeps a replacement's stable key.
    func tabKey(_ input: BackendCreateSessionInput, context: BackendLaunchContext,
                live: [BackendSessionMeta]) async throws -> String?
    func started(_ session: BackendSessionMeta, input: BackendCreateSessionInput,
                 context: BackendLaunchContext) async throws
    func removed(sessionID: String, reason: BackendRemovalReason) async
}

public struct BackendSessionLaunchDependencies: Sendable {
    public let providers: any BackendProviderLaunchResolver
    public let accounts: any BackendAccountLaunchResolver
    public let confinement: any BackendConfinementLaunchResolver
    public let instructions: any BackendInstructionLaunchResolver
    public let ledger: any BackendSessionLedger

    public init(providers: any BackendProviderLaunchResolver, accounts: any BackendAccountLaunchResolver,
                confinement: any BackendConfinementLaunchResolver, instructions: any BackendInstructionLaunchResolver,
                ledger: any BackendSessionLedger) throws {
        for (name, readiness) in [("provider/login environment", providers.readiness),
                                   ("account/vault environment", accounts.readiness),
                                   ("confinement", confinement.readiness),
                                   ("agent launch instructions", instructions.readiness),
                                   ("session persistence", ledger.readiness)] {
            guard readiness == .ready else {
                if case .unavailable(let why) = readiness { throw BackendSessionFailure.missingCapability("\(name): \(why)") }
                throw BackendSessionFailure.missingCapability(name)
            }
        }
        self.providers = providers; self.accounts = accounts; self.confinement = confinement
        self.instructions = instructions; self.ledger = ledger
    }
}

/// Serializes launch transactions (including awaits), so two concurrent
/// starts cannot both decide that a conversation is free. Only a chat's own
/// start-up exchange with its AI (up to a minute) runs outside the gate; what
/// that start holds meanwhile is in `starts`. The manager remains
/// independently usable for a privileged fully-resolved SpawnSpec.
public actor BackendSessionLauncher {
    public let manager: BackendPTYManager
    private let dependencies: BackendSessionLaunchDependencies
    #if TD_HOST_INTEGRATED
    public typealias HostedDispatch = @Sendable (BackendCreateSessionInput, BackendSpawnSpec, BackendAccountLaunch, BackendLaunchContext) async throws -> BackendSessionMeta?
    private var hostedDispatch: HostedDispatch?
    public func setHostedDispatch(_ dispatch: @escaping HostedDispatch) throws {
        guard !gate.isBusy, starts.current == nil, hostedDispatch == nil else { throw BackendSessionFailure.invalidInput("The host launch dispatcher already has an owner or active launch.") }
        hostedDispatch = dispatch
    }
    public init(manager: BackendPTYManager, dependencies: BackendSessionLaunchDependencies, hostedDispatch: @escaping HostedDispatch) {
        self.manager = manager; self.dependencies = dependencies; self.hostedDispatch = hostedDispatch
    }
    #endif
    private var arrivalReservations: [String: BackendArrivalB1FileAuthority.Reservation] = [:]
    private let gate = BackendSessionAsyncGate()
    /// Every start between its first check and its binding.
    nonisolated let starts = BackendSessionStarts()
    /// A chat session (Asad, 13 Oct): its AI is started by the chat sessions' owner (BackendSessionChats) from the very
    /// launch a terminal would get (account, folder, instructions, tools, permissions), in its structured app mode.
    public typealias ChatDispatch = @Sendable (BackendCreateSessionInput, BackendSpawnSpec) async throws -> BackendSessionMeta
    private var hostedChatAttachment: (@Sendable (BackendSessionMeta) async throws -> Void)?
    public func setHostedChatAttachment(_ attach: @escaping @Sendable (BackendSessionMeta) async throws -> Void) { hostedChatAttachment = attach }
    private var chatDispatch: ChatDispatch?
    private var localChatPreference: (@Sendable (String?) async -> Bool)?
    public func setLocalChatPreference(_ preference: @escaping @Sendable (String?) async -> Bool) { localChatPreference = preference }
    public func setChatDispatch(_ dispatch: @escaping ChatDispatch) { chatDispatch = dispatch }

    public init(manager: BackendPTYManager, dependencies: BackendSessionLaunchDependencies) {
        self.manager = manager; self.dependencies = dependencies
    }

    /// Direct-pipe Hoot uses the same launch instruction owner as PTY sessions.
    /// Its driver appends the backend context extras once after these flags.
    public func headlessPolicy(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
                               context: BackendLaunchContext) async throws -> [String] {
        try Task.checkCancellation()
        guard input.provider == nil || input.provider == provider.id else { throw BackendSessionFailure.providerMismatch }
        let instructions = try await dependencies.instructions.arguments(input, provider: provider, context: context)
        let explicitPermission = input.permissionMode != nil && AGSCapabilities.providers.contains(provider.id)
        return (explicitPermission ? BackendTAGLaunchArguments.removingPermissionOverride(provider.args, provider: provider.id) : provider.args) + instructions
    }

    /// R73: a fresh start always runs in bypass, whatever a profile, seat or start form asked; a restore or a
    /// replacement keeps the mode it carries.
    /// `chosen`: the New session page's explicit, checked start mode (`chosenStartPermission`); it replaces the bypass.
    static func initialPermission(requested: String?, provider: String, fresh: Bool, chosen: String? = nil) -> String? {
        fresh ? (chosen ?? BackendTAGLaunchArguments.newSessionPermission(provider: provider) ?? requested) : requested
    }

    public func create(_ requested: BackendCreateSessionInput, context: BackendLaunchContext = BackendLaunchContext(), chatMigration: ChatDispatch? = nil) async throws -> BackendSessionMeta {
        try await starts.inTurn { turn in
            try await self.create(requested, context: context, chatMigration: chatMigration, turn: turn, holding: BackendSessionHeldGates())
        }
    }
    /// One try. `outer`: the gates the callers hold around this start. They are left together with this one while a
    /// chat's AI starts up, and all are held again when this returns. Throws `BackendSessionStarts.Wait` when the start
    /// has to wait first: the caller gives back what it prepared, waits (`inTurn`) and tries again.
    func create(_ requested: BackendCreateSessionInput, context: BackendLaunchContext, chatMigration: ChatDispatch? = nil,
                turn: BackendSessionStarts.Turn, holding outer: BackendSessionHeldGates) async throws -> BackendSessionMeta {
        await gate.enter()
        defer { gate.leave() }
        let held = outer.adding(gate)
        try Task.checkCancellation()
        var input = requested
        guard input.agentSettings == nil else {
            throw BackendSessionFailure.missingCapability("the selected account's verified CLI help and owned agent-settings/MCP launch lease; this session was not started with ignored settings")
        }
        guard input.cwd.hasPrefix("/"), !input.cwd.contains("\0") else { throw BackendSessionFailure.invalidInput("The session folder must be an absolute path.") }
        if context.deviceBoundary != nil && context.appFenceID != nil {
            throw BackendSessionFailure.unsupported("A device boundary and an app fence cannot be nested for one session.")
        }
        let (path, provider) = try await BackendArrivalLaunchScope.selection(input, providers: dependencies.providers)
        if let requested = input.provider, requested != provider.id { throw BackendSessionFailure.providerMismatch }
        let fresh = !BackendAGSLaunchScope.restoring && input.replaces == nil
        // Only the New session page's explicit pick replaces the R73 bypass, and only on a fresh start.
        let chosenStart = try fresh ? BackendTAGLaunchArguments.chosenStart(input.chosenStartPermission, provider: provider.id) : nil
        input.permissionMode = Self.initialPermission(requested: input.permissionMode, provider: provider.id, fresh: fresh, chosen: chosenStart)
        // Only Claude, Codex and Gemini have a chat mode; anything else (a shell, a custom CLI) is a terminal.
        if input.chat == true, !BackendCreateSessionInput.chatProviders.contains(provider.id) { input.chat = nil }
        guard !provider.id.isEmpty, !provider.command.isEmpty else { throw BackendSessionFailure.providerMismatch }
        // A start of the same tab or the same conversation goes first; any other start is not waited for. Only a few
        // chats start their AI at once, so many starts together do not freeze the Mac.
        try starts.begin(turn, .init(input, provider: provider.id, live: manager.list()), chat: input.chat == true)
        let live = manager.list()
        let instructions = try await dependencies.instructions.arguments(input, provider: provider, context: context)
        // Source withLaunchArgs composes global flags before a named resume
        // subcommand (notably Codex's -c developer_instructions).
        let explicitPermission = input.permissionMode != nil && AGSCapabilities.providers.contains(provider.id)
        var additions = instructions + (explicitPermission ? BackendTAGLaunchArguments.removingPermissionOverride(context.extraArguments, provider: provider.id) : context.extraArguments)
        // Private agent settings already carry their effort. Plain sessions and
        // saved agents with no override use Asad's Extra default too.
        let selectedEffort = input.effort.flatMap { ["", "auto", "default"].contains($0) ? nil : $0 }
        if let prepared = BackendAGSLaunchScope.prepared {
            input.effort = prepared.appliedEffort
        } else if let effort = selectedEffort ?? AGSCapabilities.defaultEffort(provider: provider.id) {
            input.effort = effort  // The ledger must remember the value actually passed to this session.
            if provider.id == "claude" { additions += ["--effort", effort] }
            else if provider.id == "codex" { additions += ["-c", "model_reasoning_effort=" + effort] }
        }
        // L8 HOST · Deck Memory: the session's memory wiring (one merged private --settings for Claude, a card pointer for Codex).
        if let memory = DeckMemorySessionCenter.shared { additions = await memory.launchArguments(additions, input: input, provider: provider.id) }
        let composedProvider = BackendProviderSpec(id: provider.id, command: provider.command,
            args: (explicitPermission ? BackendTAGLaunchArguments.removingPermissionOverride(provider.args, provider: provider.id) : provider.args) + additions,
            resumeArgs: provider.resumeArgs.isEmpty ? [] : (explicitPermission ? BackendTAGLaunchArguments.removingPermissionOverride(provider.resumeArgs, provider: provider.id) : provider.resumeArgs) + additions)
        let selection = try BackendConversationLaunch.arguments(input, provider: composedProvider, live: live)
        // TS host-core.ts: `if (named && chosen !== resumeArgs) throw …` — before any account work.
        if selection.heldNamed { throw BackendSessionFailure.conversationHeld }
        let account = try await dependencies.accounts.resolve(input, provider: provider, loginPath: path, context: context)
        var session: BackendSessionMeta?
        do {
            try BackendArrivalLaunchScope.requireAccount(account, input: input)
            if let prepared = BackendAGSLaunchScope.prepared { try BackendAGSLaunchBinding.requireAccount(prepared, actual: account, provider: provider) }
            let tabKey = try await dependencies.ledger.tabKey(input, context: context, live: live)
            var conversationID = selection.conversationID
            var launchArguments = selection.launchArguments
            // Never for a fork: its conversation ID is new and unknown until it starts. Recovering "the newest unclaimed
            // conversation" here replaced --resume <parent> --fork-session with another conversation (FIXFORK).
            if provider.id == "claude", selection.resumed, conversationID == nil, input.pickConversation != true, input.forkSession != true {
                conversationID = try await dependencies.accounts.continuingConversationID(input, account: account, live: live)
                if let conversationID, conversationID.range(of: "^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,127}$", options: .regularExpression) != nil {
                    // The recovered unclaimed account-owned id must also be
                    // what the CLI joins; --continue might otherwise pick a
                    // different newest transcript under an aliased folder.
                    // Only an id that cannot read as a flag goes on the command line.
                    launchArguments = composedProvider.args + ["--resume", conversationID]
                }
            }
            if fresh, let chosenStart { launchArguments = BackendTAGLaunchArguments.explicitStart(launchArguments, provider: provider.id, mode: chosenStart) }
            else if fresh { launchArguments = BackendTAGLaunchArguments.bypassing(launchArguments, provider: provider.id) }
            var claudeTerminalHelper = false
            if provider.id == "claude", input.chat != true {
                let terminal = try BackendClaudeFirstRun.terminalArguments(launchArguments, environment: account.environment,
                    automatic: chosenStart == "auto", execSupportsHelper: manager.supportsClaudeTerminalHelper)
                launchArguments = terminal.arguments; claudeTerminalHelper = terminal.usesHelper
            }
            let launch = try await dependencies.confinement.resolve(command: provider.command,
                args: launchArguments,
                input: input, account: account, context: context)
            if let boundary = context.deviceBoundary {
                guard launch.enforcedBoundary, launch.deviceKey == boundary.deviceKey else {
                    throw BackendSessionFailure.missingCapability("the requested device's enforced folder boundary")
                }
            }
            if context.appFenceID != nil && !launch.enforcedBoundary {
                throw BackendSessionFailure.missingCapability("the requested app fence")
            }
            var environment = account.environment
            for (name, value) in launch.environment { environment[name] = value }
            if let memory = DeckMemorySessionCenter.shared { for (name, value) in memory.launchEnvironment(environment, provider: provider.id) { environment[name] = value } }
            environment[BackendAPIAccountRecord.referenceVariable] = account.environment[BackendAPIAccountRecord.referenceVariable]
            environment[BackendAPIAccountEnvironment.claudeTerminalHelper] = claudeTerminalHelper ? "1" : "0"
            // Also here, not only at exec: a session helper from an older install starts this spec as it is.
            environment.merge(BackendAPIAccountEnvironment.pinnedCLI) { _, pinned in pinned }
            // Only this session's exact folder, and consent only for an explicit Auto pick. No saved mode changes.
            if provider.id == "claude", let line = BackendClaudeFirstRun.ensureOnboarded(configDirectory: environment["CLAUDE_CONFIG_DIR"],
                home: NSHomeDirectory(), selectedFolder: input.cwd, automatic: chosenStart == "auto") {
                NSLog("[claude first run] %@", line); DeckMemorySessionCenter.shared?.say(line)
            }
            if provider.id == "codex", selection.resumed, let conversationID, account.profile != nil, context.deviceBoundary == nil,
               account.environment[BackendAPIAccountRecord.referenceVariable] == nil, let folder = environment["CODEX_HOME"], !folder.isEmpty {
                let cwd = input.cwd, macHome = NSHomeDirectory() + "/.codex"
                await Task.detached(priority: .userInitiated) {
                    BackendSessionSwitchCodexCarry.bringFromMacLogin(id: conversationID, cwd: cwd, macHome: macHome, accountHome: folder)
                }.value
            }
            try Task.checkCancellation()
            var spec = BackendSpawnSpec(provider: provider.id, command: launch.command, args: launch.args,
                path: account.path, env: environment, removeEnv: account.removeEnvironment.union(launch.removeEnvironment),
                profile: account.profile, homeProfileId: account.homeProfileID,
                agentSessionId: conversationID, resumed: selection.resumed,
                hostCwd: launch.hostCwd, tabKey: tabKey)
            spec.loginShellEnvironment = await dependencies.providers.loginSessionEnvironment()
            spec.beforeExposure = context.beforeExposure
            // Its tab and conversation are known now. A Codex login that is about to be renewed is renewed by one start
            // at a time.
            try starts.settle(turn, tab: tabKey, conversation: conversationID,
                              login: BackendSessionStarts.renewingLogin(provider: provider.id, environment: environment), chat: input.chat == true)
            try await BackendPCDecisionDelivery.verify()
            try Task.checkCancellation()
            if let chatMigration {
                guard input.chat == true, input.replaces != nil else { throw BackendSessionFailure.invalidInput("A chat move needs its original identity.") }
                guard let original = manager.list().first(where: { $0.id == input.replaces }) else { throw BackendSessionFailure.missingSession }
                // Validate/bind the replacement lease before releasing the earlier AI's writer.
                if let pending = BackendArrivalLaunchScope.pending { try await pending.recheck(input) }
                try BackendArrivalLaunchScope.checkBeforeDispatch(input)
                try await dependencies.accounts.bind(account, session: original)
                try BackendArrivalLaunchScope.checkBeforeDispatch(input)
                held.leave()
                let moved: Result<BackendSessionMeta, any Error>
                do { moved = .success(try await chatMigration(input, spec)) } catch { moved = .failure(error) }
                await held.enter()
                return try moved.get()
            }
            if let tabKey, let keep = BackendAGSLaunchScope.keepChoice { try await keep(tabKey) }
            if let pending = BackendArrivalLaunchScope.pending { try await pending.recheck(input) }
            let arrivalReservation = try BackendArrivalB1FileAuthority.Locks().reserve(
                [URL(fileURLWithPath: input.cwd, isDirectory: true)], arrival: false)
            let created: BackendSessionMeta
            // Awaited chat/host owners must enforce their own final writer fence;
            // this check refuses a stale dispatch, it cannot guard a later RPC.
            try BackendArrivalLaunchScope.checkBeforeDispatch(input)
            if input.chat == true {
                // The AI's start-up exchange can take a minute: no gate is held, so other starts and ends go on.
                held.leave()
                let started: Result<BackendSessionMeta, any Error>
                do { started = .success(try await startChat(input, spec, account: account, context: context)) } catch { started = .failure(error) }
                await held.enter()
                created = try started.get()
                // Its end was cleaned up meanwhile, when nothing was bound to it yet: nothing may be bound to it now.
                if starts.ended(turn, created.id) {
                    session = created
                    throw BackendSessionFailure.unsupported("This chat ended while it was starting. Start it again.")
                }
            } else {
                #if TD_HOST_INTEGRATED
                if let hostedDispatch, let hosted = try await hostedDispatch(input, spec, account, context) { created = hosted }
                else { created = try BackendArrivalLaunchScope.withFinalMutation(input) { try manager.create(input, spawn: spec) } }
                #else
                created = try BackendArrivalLaunchScope.withFinalMutation(input) { try manager.create(input, spawn: spec) }
                #endif
            }
            arrivalReservations[created.id] = arrivalReservation
            session = created
            await DeckMemorySessionCenter.shared?.started(created, input: input)   // lays down start.md / prompt.md at once
            try await dependencies.accounts.bind(account, session: created)
            try await dependencies.ledger.started(created, input: input, context: context)
            return created
        } catch {
            if let session { manager.kill(session.id) }
            await dependencies.accounts.abandon(account)
            throw error
        }
    }

    /// The chat's owner (the session host's, or the app's own) starts its AI. Runs outside every gate.
    private func startChat(_ input: BackendCreateSessionInput, _ spec: BackendSpawnSpec, account: BackendAccountLaunch,
                           context: BackendLaunchContext) async throws -> BackendSessionMeta {
        guard let chatDispatch else { throw BackendSessionFailure.missingCapability("the chat sessions' owner") }
        #if TD_HOST_INTEGRATED
        if await localChatPreference?(spec.tabKey) == true { return try await chatDispatch(input, spec) }
        if let hostedDispatch, let hosted = try await hostedDispatch(input, spec, account, context) {
            try await hostedChatAttachment?(hosted)
            return hosted
        }
        #endif
        return try await chatDispatch(input, spec)
    }

    /// The root event dispatcher calls this on the manager's process-exit event,
    /// including exits from already removed/replaced sessions.
    public func processExited(_ id: String) async {
        await gate.enter()
        defer { gate.leave() }
        starts.noteEnded(id)
        await dependencies.accounts.exited(sessionID: id)
    }

    public func arrivalResourcesReleased(_ id: String) { arrivalReservations[id] = nil }

    public func removed(_ id: String, reason: BackendRemovalReason) async {
        await gate.enter()
        defer { gate.leave() }
        starts.noteEnded(id)
        await dependencies.ledger.removed(sessionID: id, reason: reason)
    }

}

/// Mac argv selection, ported from one-conversation.ts and the conversation-id
/// part of host-core's startSession. A named collision is refused; an unnamed
/// continue in an already held folder starts a fresh conversation.
public enum BackendConversationLaunch {
    public struct Selection: Sendable {
        /// TS argsForSpawn's answer (host-core `chosen`): the continue/resume
        /// arguments, or the agent's plain ones.
        public let arguments: [String]
        public let resumed: Bool
        public let conversationID: String?
        /// TS host-core `declaredId`: a fresh Claude conversation this app names,
        /// so the launch appends `--session-id` (never on the resume path).
        public let declared: Bool
        /// TS host-core `named && chosen !== resumeArgs`: another live tab is on
        /// that exact conversation; the launch refuses before anything spawns.
        public let heldNamed: Bool
        public var launchArguments: [String] {
            guard declared, let conversationID else { return arguments }
            return arguments + ["--session-id", conversationID]
        }
    }

    public static func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
                                 live: [BackendSessionMeta], makeID: () -> String = { UUID().uuidString.lowercased() }) throws -> Selection {
        let picking = input.pickConversation == true && provider.id == "claude"
        // Gemini's named resume is used only by an explicit Cloud Continue; ordinary restarts and task resumes keep their arguments.
        let namedProviders: Set<String> = input.cloudContinue?.inProcess == true ? ["claude", "codex", "gemini"] : ["claude", "codex"]
        let named = !picking && input.resume == true && namedProviders.contains(provider.id) && !(input.resumeConversationId ?? "").isEmpty
        let namedID = named ? input.resumeConversationId : nil
        // F38: Claude forks the parent while launching. The parent is live on purpose, so it never holds the fork back,
        // and the fork must not claim the parent's conversation ID as its own.
        if input.forkSession == true {
            // FIXFORK (16 Oct): a fork without a confirmed parent is refused. It must never fall through to a bare
            // --resume/--continue, which opens the folder's newest conversation (another tab's, or a person's chat).
            guard named, provider.id == "claude", let parent = namedID,
                  parent.range(of: "^[a-zA-Z0-9_][a-zA-Z0-9_-]{0,127}$", options: .regularExpression) != nil else {
                throw BackendSessionFailure.invalidInput("A fork needs the exact parent conversation. Nothing was started.")
            }
            var args = provider.args + ["--resume", parent, "--fork-session"]
            if let at = input.resumeSessionAt {
                guard UUID(uuidString: at) != nil else { throw BackendSessionFailure.invalidInput("Choose a recorded Claude message.") }
                args.append("--resume-session-at=" + at)
            }
            return Selection(arguments: args, resumed: true, conversationID: nil, declared: false, heldNamed: false)
        }
        var resumeArguments = provider.resumeArgs
        if picking { resumeArguments = provider.args + ["--resume"] }
        else if let namedID { resumeArguments = provider.args + (provider.id == "codex" ? ["resume", namedID] : ["--resume", namedID]) }
        let held: Bool
        if let namedID {
            held = live.contains { $0.exitCode == nil && $0.id != input.replaces && $0.provider == provider.id && $0.agentSessionId == namedID }
        } else {
            func folder(_ path: String) -> String {
                var value = path
                while value.hasSuffix("/") || value.hasSuffix("\\") { value.removeLast() }
                return value
            }
            held = live.contains { $0.exitCode == nil && $0.id != input.replaces && $0.provider == provider.id && folder($0.cwd) == folder(input.cwd) }
        }
        // TS one-conversation.ts argsForSpawn: a named resume another tab is on
        // answers the plain arguments; host-core then refuses (heldNamed).
        if named && held { return Selection(arguments: provider.args, resumed: false, conversationID: nil, declared: false, heldNamed: true) }
        let resumed = picking || (input.resume == true && !resumeArguments.isEmpty && !held)
        if resumed {
            return Selection(arguments: resumeArguments, resumed: true, conversationID: namedID, declared: false, heldNamed: false)
        }
        if provider.id == "claude" {
            let id = makeID()
            guard UUID(uuidString: id) != nil else { throw BackendSessionFailure.invalidInput("A fresh Claude conversation needs a valid generated id.") }
            return Selection(arguments: provider.args, resumed: false, conversationID: id, declared: true, heldNamed: false)
        }
        return Selection(arguments: provider.args, resumed: false, conversationID: nil, declared: false, heldNamed: false)
    }
}
