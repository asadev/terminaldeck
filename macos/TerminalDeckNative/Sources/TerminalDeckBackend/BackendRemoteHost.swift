import Foundation
import TerminalDeckNativeCore

public struct BackendRemoteHostWire: Sendable {
    public let address: String
    public let peerPublicKey: Data?
    /// Set by the listener after exact localhost Host and Origin validation, never by hello.
    public let localWebBootstrap: Bool
    public let send: @Sendable (String) async throws -> Void
    var authorizedSend: (@Sendable (String, BackendMCPCancellation?) async throws -> Void)?
    public let close: @Sendable (Int, String) async -> Void
    /// The sealed channel's Noise channel binding (relay connections only; stream-anywhere binds the screen's direct
    /// connection to it). Nil on any connection without a sealed channel.
    public var channelBinding: Data? = nil
    /// Reach by account (R2 decision 2): set by the relay client after the reach door admitted this channel's
    /// sealed handshake, never by a message. Only such a wire takes a `reach:<deviceId>` hello, and it takes no other.
    public var reach: BackendReachAdmission? = nil
    /// 13 Nov (phone speed): the transcript hash a payload sealed into the handshake's first message was sealed under
    /// (`BackendSealedResponse.earlyBinding`); a resume hello's proof must be bound to it. Nil without one.
    public var earlyBinding: Data? = nil
    public init(address: String, peerPublicKey: Data? = nil, localWebBootstrap: Bool = false, send: @escaping @Sendable (String) async throws -> Void, close: @escaping @Sendable (Int, String) async -> Void) {
        self.address = address; self.peerPublicKey = peerPublicKey; self.localWebBootstrap = localWebBootstrap; self.send = send; self.close = close
    }
}
public struct BackendRemoteHostContext: Sendable {
    public let connectionID: UUID
    public let deviceID: String
    public let kind: BackendRemoteDeviceKind
    public let address: String
    public let peerPublicKey: Data?
    public let claimedCapabilities: Set<String>
    public let reach: BackendRemoteDeviceReach
    public var phoneAccess: BackendINT2PhoneAccessLevel? = nil
    var phoneListGrant: BackendMCPCancellation? = nil
    /// The sealed channel's binding (relay connections only; see `BackendRemoteHostWire.channelBinding`).
    public var channelBinding: Data? = nil
    public var rpcContext: NativeRPCContext { .init(caller: .pairedDevice, ownerID: deviceID, capabilities: ["filesystem.read", "git.read", "state.read"]) }
}
public struct BackendRemoteCreateRequest: Sendable {
    public let deviceID: String
    public let cwd: String
    public let provider: String?
    public let cols: Int
    public let rows: Int
    /// The phone's New session choices (iOS batch 1): what the Mac's own New session dialog offers. Shapes only;
    /// the launch path checks each against this Mac's AIs, accounts and agents.
    public var choices = BackendRemoteStartChoices()
}
/// What a phone may choose when it starts a session or a chat, as the Mac's New session dialog offers it: the
/// agent (seat) it runs as, the model, the effort, the permission mode (the chat box's four words), the account,
/// and Chat or Terminal. Every field is optional: an absent one is the Mac's own default.
public struct BackendRemoteStartChoices: Sendable, Equatable {
    public var agent: String?
    public var model: String?
    public var effort: String?
    public var permissionMode: String?
    public var account: String?
    /// `create` only: false asks for a terminal even where the person's remembered choice is Chat.
    public var chat: Bool?
    public init(agent: String? = nil, model: String? = nil, effort: String? = nil, permissionMode: String? = nil,
                account: String? = nil, chat: Bool? = nil) {
        self.agent = agent; self.model = model; self.effort = effort; self.permissionMode = permissionMode
        self.account = account; self.chat = chat
    }
    public init(message: BackendRemoteClientMessage) {
        self.init(agent: message["agent"].string, model: message["model"].string, effort: message["effort"].string,
                  permissionMode: message["permissionMode"].string, account: message["account"].string, chat: message["chat"].bool)
    }
    public var isEmpty: Bool { self == .init() }
    /// The permission words a phone may send: the chat box's own (ask, plan, changes, bypass).
    public static let permissionModes = BackendHOOTSIMPermissionMode.allCases.map(\.rawValue)
}
public struct BackendRemoteHostFeature: Sendable {
    public enum Policy: Equatable, Sendable { case grantedDevice, ownerOnly, windowGrant }
    public let capability: String
    public let messageTypes: Set<String>
    public let policy: Policy
    public let sessionField: String?
    public let additionalAdvertisedCapabilities: Set<String>
    public let handle: @Sendable (BackendRemoteClientMessage, BackendRemoteHostContext) async throws -> [BackendRemoteServerMessage]
    public init(capability: String, messageTypes: Set<String>, policy: Policy = .ownerOnly, sessionField: String? = nil,
                additionalAdvertisedCapabilities: Set<String> = [],
                handle: @escaping @Sendable (BackendRemoteClientMessage, BackendRemoteHostContext) async throws -> [BackendRemoteServerMessage]) {
        self.capability = capability; self.messageTypes = messageTypes; self.policy = policy; self.sessionField = sessionField; self.handle = handle
        self.additionalAdvertisedCapabilities = additionalAdvertisedCapabilities
    }
}
public struct BackendRemoteHostOperations: Sendable {
    public var create: (@Sendable (BackendRemoteCreateRequest, BackendRemoteHostContext) async throws -> BackendSessionMeta)?
    public var close: (@Sendable (String) async throws -> Bool)?
    public var rename: (@Sendable (String, String) async throws -> Bool)?
    public var proveSystemLogin: (@Sendable (String, String, String) async throws -> Bool)?
    public init(create: (@Sendable (BackendRemoteCreateRequest, BackendRemoteHostContext) async throws -> BackendSessionMeta)? = nil,
                close: (@Sendable (String) async throws -> Bool)? = nil, rename: (@Sendable (String, String) async throws -> Bool)? = nil,
                proveSystemLogin: (@Sendable (String, String, String) async throws -> Bool)? = nil) {
        self.create = create; self.close = close; self.rename = rename; self.proveSystemLogin = proveSystemLogin
    }
}
public struct BackendRemoteHostConnection: Sendable {
    public let id: UUID
    public let deviceID: String
    public let name: String
    public let platform: String
    public let address: String
    public let attached: [String]
}

/// Actual session endpoint. Optional domain operations are not advertised until
/// supplied; an absent operation always gives unavailable, never an empty win.
public actor BackendRemoteHost {
    /// #58: the request being answered. An error frame sent back on its connection carries its
    /// `rid`, so the guest fails that request alone rather than everything it is waiting for.
    struct Answering: Sendable { let connection: UUID; let rid: String }
    @TaskLocal static var answering: Answering?
    /// 29 Oct: the frame being answered, by its place in its connection's arrival order (`take`).
    struct Ticket: Sendable { let connection: UUID; let number: Int }
    @TaskLocal static var ticket: Ticket?

    /// 29 Oct 2026 (the phones' opening screen: the session list, pictures, each project's Tasks and the browser tabs
    /// were answered one after another, ~0.6 s on every launch): the reads a phone sends together are answered at the
    /// same time. Only these, which change nothing; every other frame waits for everything before it and holds back
    /// everything after it, exactly as before (a write after a read in the same chat, an attach and then its output).
    /// Not file, folder or git reads (Reviewer, 29 Oct): every reply carries its path, but older phones apply a file
    /// listing, a file page and a git state as "the newest wins", so two of them must keep their order.
    public static let readsAlongside: Set<String> = ["list", "ping", "panel.read", "pictures", "picture", "browser.windows",
        "usage.read", "account.read", "logins.read", "settings.read", "host.status", "devices.list", "github.read",
        // 31 Oct: the phone's device list, a picture's ack and a still for Annotate (BackendPhoneDevices).
        "sims.list", "sims.ack", "sims.shot",
        // stream step 2: a keyframe ask (BackendPhoneDevices).
        "sims.key"]
    /// At most this many reads of one connection run at once; one more waits for them, as a write does.
    public static let mostReadsAlongside = 8
    /// Round 3 (1 Nov, Asad: "moving the finger moves the Mac cursor with a delay"): a phone's input to a screen runs in a
    /// lane of its own. Inputs keep their order among themselves, but never wait behind another frame (a watch, a still,
    /// a list) and never hold the connection's reading: the next frame is opened at once, so a run of pointer moves is
    /// never queued behind one slow answer.
    public static let inputLane: Set<String> = ["sims.input", "sims.touch"]
    /// m5-direct-only (Asad, 3 Nov: "it takes so long to appear … when I type something, it sometimes feels like it has
    /// some kind of load"): opening a session and typing into it run in their own lane. They keep their order among
    /// themselves (an attach, then its keys) but never wait behind another frame (measured on the phones: an attach
    /// waited 157 ms behind `sims.list` and 349 ms behind `account.read`; a key waits the same way).
    public static let terminalLane: Set<String> = ["attach", "take", "detach", "input", "resize"]
    /// connect-fix (17 Nov: the chat model list took 2.2-3.7 s and held every request behind it up to 6.7 s): frames
    /// answered on the side. Each waits for the frame running alone, then answers by request id. A cloud continuation
    /// can take minutes and publishes its shared state through the move journal and the ordinary session list.
    public static let sideLane: Set<String> = ["chats.choices", BackendPhoneCloudContinue.request]
    /// connect-fix (17 Nov: direct-link setup waited up to 6 s behind other requests): the link's own signalling runs
    /// in a lane of its own, in order among itself (an answer before its candidates), never behind another frame. It
    /// touches only the link's state, which no other frame reads, and it never answers the phone with a reply.
    /// (`link.moved` is handled before any queue already, in `take`.)
    public static let linkLane: Set<String> = ["link.peer"]
    /// A connection with more frames than this unanswered makes its reader wait (relay and link alike).
    static let mostUnanswered = 32
    /// One connection's frames in arrival order: the reads running alongside each other, the last frame that runs
    /// alone, and the refusals without a rid that wait until every earlier frame has finished (a phone matches such a
    /// refusal to its oldest waiting read, so it must not overtake an earlier answer).
    struct Pipeline: Sendable {
        var next = 0
        var reads: [Int: Task<Void, Never>] = [:]
        var alone: Task<Void, Never>?
        /// The newest frame of the input lane (round 3): each input waits only for the one before it.
        var input: Task<Void, Never>?
        /// The newest frame of the terminal lane (m5-direct-only).
        var terminal: Task<Void, Never>?
        /// The newest frame of the link lane (connect-fix).
        var link: Task<Void, Never>?
        /// Side-lane frames still running (connect-fix), bounded like the reads.
        var side: [Int: Task<Void, Never>] = [:]
        var finished: Set<Int> = []
        /// Every frame numbered below this has finished.
        var settled = 0
        var held: [Int: [String]] = [:]
    }
    static func stamped(_ message: BackendRemoteServerMessage, to connection: UUID) -> BackendRemoteServerMessage {
        guard message.kind == .error, let answering, answering.connection == connection, message.value["rid"] == .missing,
              let fields = message.value.fields?.filter({ $0.key != "t" }) else { return message }
        return (try? BackendRemoteServerMessage(.error, fields: fields + [.init("rid", .string(answering.rid))])) ?? message
    }
    public let trust: BackendRemoteTrustStore
    public let manager: BackendPTYManager
    /// Hellos per device or pairing address, limited before the credential check (BackendRemoteReconnectThrottle).
    private var reconnects = BackendRemoteReconnectThrottle()
    private let state: NativeStateStore
    private let home: String
    private let privateRoots: [String]
    private let name: String
    private let appVersion: String
    private let operations: BackendRemoteHostOperations
    private let ptySource: (any BackendRemoteServePTYSource)?
    private let sleep: @Sendable (Int) async throws -> Void
    let clock: @Sendable () -> Double
    /// stream step 2 (dc2): the app's WebRTC layer; nil in the session host and in tests without one (no link offered).
    var linkEngine: (any BackendLinkEngine)?
    /// Devices that may hold a TURN login: every paired device with screen or session access, read from the trust store
    /// at start and after every trust change (Security M2 re-check (a)): one that drops off is withdrawn, even after a
    /// restart (its id is still known from the set before the change).
    var linkEligible: Set<String> = []
    /// The first eligibility refresh has run (it also withdraws logins of devices without access, after a restart).
    var linkRefreshed = false
    /// A TURN login outlives its device's last connection this long (§11.6: a reconnect reuses it).
    var loginGraceMs = 120_000
    /// Phones use dc2 welcome terms so a TURN link can leave control traffic on the relay socket.
    var linkTurnOnRelay = true
    /// In-process test override only: loopback WebRTC otherwise always selects a host route.
    var linkRouteForTests: String?
    private var features: [String: BackendRemoteHostFeature] = [:]
    private struct FeatureLease: Sendable { let ownerID: String; let tags: Set<String>; let closeHook: UUID }
    private var featureLeases: [UUID: FeatureLease] = [:]
    var live: [UUID: Connection] = [:]
    /// 27 Oct: sessions some remote viewer has given a size to, so a viewer leaving is told to the session too.
    private var sizedSessions: Set<String> = []
    private var claims: UInt64 = 0
    private var sizeWatch: NativeRPCSubscription?
    /// What a phone says it can do: show a session it does not size as a picture of the owner's screen, and
    /// follow `size` frames (27 Oct; the Mac advertises the same word back).
    public static let pictureCapability = "terminal.picture"
    /// 28 Oct: what a phone says when it follows the session to the device where it was chosen last: it opens a
    /// session with its size (taking it), sends `take` for "Move back here", reports its size with `resize` without
    /// taking it, and shows "Open on <name>" while another device has it (`size` frames, with the owner's `name`).
    public static let handoffCapability = "terminal.handoff"
    /// 13 Nov (phone speed): what a phone says when it reads a session's history as raw DEFLATE pieces (`output` with
    /// `z`, base64, and an empty `data`). Only a phone that claims it is sent them; everything else gets plain text.
    public static let historyDeflateCapability = "history.z"
    /// 28 Oct: when each session last printed (host clock), for `settle`.
    private var lastOutput: [String: Double] = [:]
    private var status: [String: BackendSessionStatus] = [:]
    /// 2 Nov (lane/working-turn): the status the app accepted for each session (`session:status`: a hooked AI's turn,
    /// else its screen's reading). Once known it is what phones get; the terminal's own screen reading is not sent.
    private var accepted: [String: BackendSessionStatus] = [:]
    private var started = false
    public var onConnections: (@Sendable ([BackendRemoteHostConnection]) -> Void)?
    private var pairingSpent: (@Sendable () async -> Void)?
    private var deviceDisconnected: (@Sendable (String) async -> Void)?
    /// Reach by account: the coordinator's judgement of an account device, asked again at its hello and right before
    /// its welcome, so a door admission that raced a removal (or the switch going off, or a sign-out) never gets in.
    /// Nil until a coordinator starts (as before); refuses everyone after it stopped.
    private var reachJudge: (@Sendable (String) async -> Bool)?
    private var reachJudgeOwner: UUID?
    /// Host ids of account devices welcomed in this run: whose TURN logins a cut of every account device withdraws.
    private var reachWelcomed: Set<String> = []
    private struct ServeLease: Sendable {
        let id: UUID
        let ownerID: String
        let tags: Set<String>
        let suppliers: BackendRemoteServeRegistration.Suppliers
        let hooks: BackendRemoteServeRegistration.Hooks
        let pty: NativeRPCSubscription
        let events: Task<Void, Never>
    }
    private var serveLease: ServeLease?
    private var serveUninstalling = false
    private var processedPTYSequence: UInt64 = 0
    private var ptyWaiters: [UUID: (UInt64, CheckedContinuation<Void, Never>)] = [:]
    /// The accepted statuses on their way to the devices (`noteAcceptedStatus`).
    private var acceptedSends: Task<Void, Never>?
    private var outputCheckEpoch: UInt64 = 0
    private var connectionClosedHandlers: [UUID: @Sendable (UUID) async -> Void] = [:]
    /// A device's access changed: what a feature keeps open for its connection (this Mac's screen) looks at it again.
    private var accessChangedHandlers: [UUID: @Sendable (UUID, BackendINT2PhoneAccessLevel?) async -> Void] = [:]
    private var connectionRowsProviders: [UUID: @Sendable (UUID) async throws -> [NativeRPCValue.Field]] = [:]
    /// `redrawn`: how many clean redraws the screen it was sent has (`BackendRemoteServePTYEvent.redrawn`).
    struct Attachment: Sendable { let sequence: UInt64; var ready: Bool; var redrawn = 0 }
    struct Connection: Sendable {
        let wire: BackendRemoteHostWire
        /// stream step 2: this connection's link (dc2) and the path its writer writes through.
        var link: BackendRemoteLinkState
        let writer: BackendRemoteServeWireWriter
        let connectedAt: Double
        var device: BackendRemoteDevice?
        var platform = ""
        var capabilities: Set<String> = []
        var attached: Set<String> = []
        var attachmentBoundaries: [String: Attachment] = [:]
        var pendingAttachmentEvents: [String: [BackendRemoteServePTYEvent]] = [:]
        var ownSessions: [NativeRPCValue] = []
        /// 14 Nov (phones ask 4): the Tasks lists this connection read (its `panel.read`, without its rid), by path and
        /// view, so a task change sends each one again, unasked (`tasksChanged`). Newest 16.
        var taskReads: [String: BackendRemoteClientMessage] = [:]
        /// 14 Nov (phones fault 2): the Agents lists this connection read (`panel.read` agents, a list view, never an
        /// `agent:<id>` page), without its rid, by view, so a session's state change sends each one again, unasked
        /// (`agentsChanged`): a project page's Agents card keeps the same state as the session lists. Newest 4.
        var agentReads: [String: BackendRemoteClientMessage] = [:]
        /// 14 Nov phone link: the last unasked list sent to this connection, per panel and read (a hash of the frame),
        /// so a change that leaves a list as it was sends nothing (`pushRememberedReads`).
        var pushedLists: [String: Int] = [:]
        var timer: Task<Void, Never>?
        /// PHONE2: when this connection last typed into each session (host clock, ms).
        var lastInput: [String: Double] = [:]
        /// #192: when each attached session's output was last cleared for this connection (host clock, ms).
        var outputChecked: [String: (at: Double, grant: BackendMCPCancellation)] = [:]
        /// 27 Oct: the size this connection asked for each attached session (attach and resize), when it asked
        /// (`claimOrder`, for "the latest ask"), and the last `size` frame it was sent per session.
        var viewSizes: [String: BackendTerminalSize] = [:]
        var claimOrder: [String: UInt64] = [:]
        var sentSize: [String: NativeRPCValue] = [:]
        /// 29 Oct: this connection's frames, answered alongside each other where they may be (`take`).
        var pipeline = Pipeline()
        /// 13 Nov (phone speed): this connection already tried a resume hello (one try, right or wrong).
        var resumeTried = false
        /// Hellos it has sent (`BackendRemoteReconnectThrottle.mostPerConnection`).
        var hellos = 0
        /// 19 Nov free plan: this connection was served a paid kind (a browser, screen or tunnel stream may be open).
        var usedPaid = false
    }
    private let screenOnly: Bool
    /// 19 Nov free plan: this computer's own account is free with the paywall on, so another device gets sessions only
    /// (`BackendRemoteFreePlan`). Read per request from the app's one subscription answer; false while that answer is
    /// not known, and always false in the session host's sign-in screen helper, which never reads it.
    private var limitsToSessions: @Sendable () -> Bool = { CloudSubscriptionOffers.shared.limitsRemoteToSessions }
    /// Tests hand in their own answer.
    public func setFreePlanCheck(_ check: @escaping @Sendable () -> Bool) { limitsToSessions = check }

    public init(trust: BackendRemoteTrustStore, manager: BackendPTYManager, state: NativeStateStore, home: String,
                hostName: String, appVersion: String, privateRoots: [String], operations: BackendRemoteHostOperations = .init(),
                ptySource: (any BackendRemoteServePTYSource)? = nil, screenOnly: Bool = false,
                sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) },
                clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.screenOnly = screenOnly
        self.trust = trust; self.manager = manager; self.state = state; self.home = home; name = hostName
        self.appVersion = appVersion; self.privateRoots = privateRoots; self.operations = operations
        if let ptySource { self.ptySource = ptySource } else { self.ptySource = manager }
        self.sleep = sleep
        self.clock = clock
    }
    /// 2 Nov (item 65): a remembered session with no kept activity time (its last work came before the time was
    /// kept) reads it once from the session's own record (`BackendSessionActivity.transcriptActivity`).
    private var recordedActivity: (@Sendable (NativeRPCValue) -> Double?)?
    private var recordedTried: [String: Double?] = [:]
    private var recordedReading: Task<[RecordedRead], Never>?
    public func setRecordedActivity(_ reader: (@Sendable (NativeRPCValue) -> Double?)?) { recordedActivity = reader }
    /// 14 Nov phone asks (`BackendPhoneStartText`): the first-message delivery, the phones' start rids, the Mac's
    /// own New session default folder.
    var startTextDelivery: BackendPhoneStartText.Deliver?
    var startRids = BackendPhoneStartText.Rids()
    /// First messages held until their start's `created` went out on that connection (`startDeliveries`).
    var startDeliveriesWaiting: [UUID: [String]] = [:]
    var startDeliveryJobs: [String: (job: BackendPhoneStartText.Job, rid: String?, deviceID: String, deliver: BackendPhoneStartText.Deliver)] = [:]
    var defaultStartFolder: (@Sendable () -> String?)?
    /// stream step 2: the app's WebRTC layer (TerminalDeckPeer); only the app sets it.
    public func setLinkEngine(_ engine: (any BackendLinkEngine)?) async {
        linkEngine = engine
        if started { await linkRefreshLogins() }
    }
    /// The lock-screen path rechecks current grants without reading projects or sessions on every video frame.
    public func canControlMacScreen(_ connection: UUID) async -> Bool {
        guard let device = live[connection]?.device, await trust.isApproved(device.id) else { return false }
        let kind = await trust.kindOf(device.id), level = await trust.phoneAccess(device.id)
        return MacReach.mayControl(kind: kind.rawValue, access: level?.rawValue, approved: true)
    }
    public func setConnectionsHandler(_ handler: (@Sendable ([BackendRemoteHostConnection]) -> Void)?) { onConnections = handler }
    public func setPairingSpentHandler(_ handler: (@Sendable () async -> Void)?) { pairingSpent = handler }
    public func setDeviceDisconnectedHandler(_ handler: (@Sendable (String) async -> Void)?) { deviceDisconnected = handler }
    public func register(_ feature: BackendRemoteHostFeature) throws {
        guard BackendRemoteProtocol.capabilities.contains(feature.capability),
              feature.additionalAdvertisedCapabilities.isSubset(of: BackendRemoteProtocol.capabilities),
              !feature.messageTypes.isEmpty else { throw NativeRPCError.invalidArguments("The remote feature has no known capability or messages") }
        for type in feature.messageTypes {
            guard features[type] == nil, !Self.baseline.contains(type) else { throw NativeRPCError.invalidArguments("A remote handler already owns \(type)") }
        }
        for type in feature.messageTypes { features[type] = feature }
    }
    /// Additive atomic join for machines/panels/uploads/tunnels. Its cleanup
    /// never removes remote-serve or another area's handlers/callbacks.
    public func installFeatures(ownerID: String, features additions: [BackendRemoteHostFeature],
                                connectionClosed: @escaping @Sendable (UUID) async -> Void,
                                accessChanged: (@Sendable (UUID, BackendINT2PhoneAccessLevel?) async -> Void)? = nil) throws -> NativeRPCSubscription {
        guard !ownerID.isEmpty, live.isEmpty, !serveUninstalling,
              !featureLeases.values.contains(where: { $0.ownerID == ownerID }) else {
            throw NativeRPCError(code: "composition-conflict", message: "The remote feature area already has an owner or live peers.")
        }
        var tags = Set<String>()
        for feature in additions {
            guard BackendRemoteProtocol.capabilities.contains(feature.capability),
                  feature.additionalAdvertisedCapabilities.isSubset(of: BackendRemoteProtocol.capabilities),
                  !feature.messageTypes.isEmpty else { throw NativeRPCError.malformed("Unknown remote feature capability") }
            for tag in feature.messageTypes {
                guard tags.insert(tag).inserted, features[tag] == nil, !Self.baseline.contains(tag) else { throw NativeRPCError.malformed("A remote handler already owns \(tag)") }
            }
        }
        let id = UUID(), hook = UUID()
        for feature in additions { for tag in feature.messageTypes { features[tag] = feature } }
        connectionClosedHandlers[hook] = connectionClosed
        accessChangedHandlers[hook] = accessChanged
        featureLeases[id] = .init(ownerID: ownerID, tags: tags, closeHook: hook)
        return NativeRPCSubscription(id: id) { [weak self] in await self?.removeFeatureLease(id) }
    }
    private func removeFeatureLease(_ id: UUID) {
        guard let lease = featureLeases.removeValue(forKey: id) else { return }
        for tag in lease.tags { features[tag] = nil }; connectionClosedHandlers[lease.closeHook] = nil
        accessChangedHandlers[lease.closeHook] = nil
    }
    /// Never accepts kind/grants/capabilities copied from an old request. The
    /// connection UUID is resolved against the live authenticated owner again.
    public func refreshedContext(_ previous: BackendRemoteHostContext) async throws -> BackendRemoteHostContext {
        guard let current = try await context(previous.connectionID), current.deviceID == previous.deviceID else {
            throw NativeRPCError(code: "unauthorized", message: "This device is no longer approved.")
        }
        return current
    }
    public func phoneContinuationList(_ sessionID: String, for previous: BackendRemoteHostContext) async throws -> BackendRemoteServerMessage {
        let current = try await refreshedContext(previous)
        guard current.kind == .mine, current.phoneAccess == .full else {
            throw NativeRPCError(code: "unauthorized", message: "Continuing a saved conversation needs your own device with Full control.")
        }
        let rows = try await sessions(current)
        guard rows.contains(where: { $0["id"].string == sessionID && $0["status"].string != "exited" }) else {
            throw NativeRPCError(code: "unavailable", message: "The continued session couldn’t be opened from this phone.")
        }
        return try .init(.sessions, fields: Self.withMachine([.init("sessions", .array(rows))]))
    }

    public func panelSessionIDs(_ previous: BackendRemoteHostContext) async throws -> Set<String> {
        let current = try await refreshedContext(previous)
        try await trust.requirePhoneAccess(current.deviceID, message: "list")
        return Set(try await sessions(current).compactMap { $0["id"].string })
    }
    /// Validate everything before publishing any feature/supplier ownership.
    public func installRemoteServe(ownerID: String, features additions: [BackendRemoteHostFeature],
                                   suppliers: BackendRemoteServeRegistration.Suppliers,
                                   hooks: BackendRemoteServeRegistration.Hooks) async throws -> NativeRPCSubscription {
        guard serveLease == nil, !serveUninstalling, live.isEmpty, !ownerID.isEmpty else {
            throw NativeRPCError(code: "composition-conflict", message: "The remote-serve host area already has an owner or live peers.")
        }
        guard let ptySource else { throw NativeRPCError(code: "unavailable", message: "The atomic native PTY replay source is unavailable.") }
        var tags = Set<String>()
        for feature in additions {
            guard BackendRemoteProtocol.capabilities.contains(feature.capability),
                  feature.additionalAdvertisedCapabilities.isSubset(of: BackendRemoteProtocol.capabilities),
                  !feature.messageTypes.isEmpty else { throw NativeRPCError.malformed("Unknown remote feature capability") }
            for tag in feature.messageTypes {
                guard tags.insert(tag).inserted, features[tag] == nil, !Self.baseline.contains(tag) else { throw NativeRPCError.malformed("A remote handler already owns \(tag)") }
            }
        }
        let id = UUID()
        let stream = AsyncStream<BackendRemoteServePTYEvent>.makeStream(bufferingPolicy: .bufferingNewest(2048))
        let observation = ptySource.observe { [weak self] event in
            if case .dropped = stream.continuation.yield(event) {
                Task { await self?.remoteServeOverflow(id) }
            }
        }
        let task = Task { [weak self] in
            for await event in stream.stream {
                guard !Task.isCancelled else { break }; await self?.sequencedEvent(event, leaseID: id)
            }
        }
        for feature in additions { for tag in feature.messageTypes { features[tag] = feature } }
        processedPTYSequence = ptySource.currentSequence()
        serveLease = .init(id: id, ownerID: ownerID, tags: tags, suppliers: suppliers, hooks: hooks, pty: observation, events: task)
        return NativeRPCSubscription(id: id) { [weak self] in
            stream.continuation.finish(); await self?.uninstallRemoteServe(id)
        }
    }
    private func uninstallRemoteServe(_ id: UUID) async {
        guard let lease = serveLease, lease.id == id else { return }
        guard !serveUninstalling else { return }; serveUninstalling = true
        defer { serveUninstalling = false }
        // Keep hooks visible through actual peer teardown; remove the lease
        // only after last-device and each-connection callbacks have drained.
        let waiters = ptyWaiters.values; ptyWaiters = [:]; for waiter in waiters { waiter.1.resume() }
        for tag in lease.tags { features[tag] = nil }
        lease.events.cancel(); await lease.pty.cancelAndWait()
        for connection in Array(live.keys) { await disconnect(connection, code: 1001, reason: "The host stopped.") }
        if serveLease?.id == id { serveLease = nil }
    }
    private func remoteServeOverflow(_ id: UUID) async {
        guard serveLease?.id == id else { return }
        for connection in Array(live.keys) { await disconnect(connection, code: 1011, reason: "Session output could not be delivered.") }
    }
    public func addConnectionClosedHandler(_ handler: @escaping @Sendable (UUID) async -> Void) -> NativeRPCSubscription {
        let id = UUID(); connectionClosedHandlers[id] = handler
        return NativeRPCSubscription(id: id) { [weak self] in await self?.removeConnectionClosedHandler(id) }
    }
    private func removeConnectionClosedHandler(_ id: UUID) { connectionClosedHandlers[id] = nil }
    public func addConnectionRowsProvider(_ provider: @escaping @Sendable (UUID) async throws -> [NativeRPCValue.Field]) -> NativeRPCSubscription {
        let id = UUID(); connectionRowsProviders[id] = provider
        return NativeRPCSubscription(id: id) { [weak self] in await self?.removeConnectionRowsProvider(id) }
    }
    /// A provider's part of the rows changed (a port opened or closed): the Mac's own pages are told.
    public func connectionRowsChanged() async { await serveLease?.hooks.connectionsChanged() }
    private func removeConnectionRowsProvider(_ id: UUID) { connectionRowsProviders[id] = nil }
    public func remoteServeConnectedDeviceIDs() -> Set<String> { Set(live.values.compactMap { $0.device?.id }) }
    /// TS remote ipc `remote:connection:disconnect`: close one live connection from the desktop.
    public func dropConnection(_ id: UUID) async -> Bool {
        guard live[id] != nil else { return false }
        await disconnect(id, code: 1001, reason: "disconnected from the desktop"); return true
    }
    public func remoteServeConnectionRows() async -> [NativeRPCValue] {
        var result: [NativeRPCValue] = []
        let rows = live.filter { $0.value.device != nil }.sorted { $0.value.connectedAt < $1.value.connectedAt }
        for (id, row) in rows {
            guard let device = row.device, live[id]?.device?.id == device.id else { continue }
            var value = NativeRPCValue.object([.init("id", .string(id.uuidString.lowercased())), .init("deviceId", .string(device.id)),
                .init("deviceName", .string(device.name)), .init("platform", .string(row.platform)), .init("address", .string(row.wire.address)),
                .init("connectedAt", .number(row.connectedAt)), .init("sessionIds", .array(row.attached.sorted().map(NativeRPCValue.string))),
                .init("sessions", .array(row.ownSessions)), .init("tunnels", .array([]))])
            for provider in Array(connectionRowsProviders.values) {
                if let fields = try? await provider(id) { for field in fields where ["tunnels"].contains(field.key) { value = value.setting(field.key, field.value) } }
            }
            if live[id]?.device?.id == device.id { result.append(value) }
        }; return result
    }
    /// Reach by account: the device was removed (or reach went off, or this Mac signed out): its live connections
    /// end now. nil = every account device. Paired devices are never touched.
    public func dropReachDevices(_ deviceIds: Set<String>?) async {
        let hostIds = deviceIds.map { Set($0.map(BackendReachAdmission.hostDeviceId)) }
        // Each connection ends whole (finishConnection): its relay channel, its direct link (data channels and the
        // peer connection, even when the relay channel had already closed under it), its session streams and screen
        // or simulator watches (the features' connection-closed hooks), its window asks and credentials.
        var dropped: Set<String> = []
        for connection in Array(live.keys) {
            guard let reach = live[connection]?.wire.reach else { continue }
            if let hostIds, !hostIds.contains(reach.hostDeviceId) { continue }
            dropped.insert(reach.hostDeviceId)
            await disconnect(connection, code: 1008, reason: "This device can no longer reach this Mac.")
        }
        if let deviceIds { for id in deviceIds { await trust.forgetReachDevice(BackendReachAdmission.hostDeviceId(id)) } }
        else { await trust.forgetReachDevice(nil) }
        // Its TURN login (the direct link's way out) is withdrawn now, not after the 2-minute reconnect grace.
        let named = hostIds ?? reachWelcomed
        linkEligible.subtract(named.union(dropped))
        reachWelcomed.subtract(named.union(dropped))
        if let engine = linkEngine {
            for device in named.union(dropped).sorted() { await engine.release(device: device, force: dropped.contains(device)) }
        }
    }
    public func setReachJudge(owner: UUID, _ judge: @escaping @Sendable (String) async -> Bool) {
        reachJudgeOwner = owner; reachJudge = judge
    }
    /// The coordinator `owner` stopped or signed out: no account device is welcomed until another one starts.
    public func endReachJudge(owner: UUID) {
        guard reachJudgeOwner == owner else { return }
        reachJudge = { _ in false }
    }
    private func reachStillAdmitted(_ deviceId: String) async -> Bool {
        guard let reachJudge else { return true }
        return await reachJudge(deviceId)
    }
    /// Account devices connected now (device ids, not host ids).
    public func reachConnectedDeviceIds() -> Set<String> { Set(live.values.compactMap { $0.wire.reach?.deviceId }) }
    public func remoteServeDropDevice(_ id: String) async {
        await phoneAccessChanged(id)
        for connection in live.keys.filter({ live[$0]?.device?.id == id }) { await disconnect(connection, code: 1008, reason: "This device is no longer approved.") }
    }
    public func remoteServeFoldersChanged(_ id: String) async {
        for connection in live.keys.filter({ live[$0]?.device?.id == id }) {
            guard let context = try? await context(connection) else { continue }
            try? await sendFolders(connection, context: context)
        }
        await refreshGrants()
    }
    public func phoneAccessChanged(_ deviceID: String) async {
        forgetOutputChecks(device: deviceID)
        for id in Array(live.keys) where live[id]?.device?.id == deviceID {
            // §11.6: a phone that had no link (its access was off) and now has access: it comes back at once for the
            // full welcome and its link (nothing else can reach it).
            if live[id]?.link.path.currentMode == .noLink, await trust.phoneAccess(deviceID) != nil {
                try? await sendPhoneAccess(id, deviceID: deviceID)
                await disconnect(id, code: 1012, reason: "This phone's access changed.")
                continue
            }
            let access = await trust.phoneAccess(deviceID)
            if access?.permits("attach") != true { await detachTerminalSessions(id) }
            for changed in Array(accessChangedHandlers.values) { await changed(id, access) }
            try? await sendPhoneAccess(id, deviceID: deviceID)
        }
        announce()
    }
    private func detachTerminalSessions(_ id: UUID) async {
        guard let row = live[id], !row.attached.isEmpty else { return }
        live[id]?.attached.removeAll()
        live[id]?.attachmentBoundaries.removeAll()
        live[id]?.pendingAttachmentEvents.removeAll()
        live[id]?.outputChecked.removeAll()
        signalPTYWaiters()
        for session in row.attached {
            try? await send(id, .init(.detached, fields: [.init("id", .string(session))]))
        }
    }
    private func sendPhoneAccess(_ id: UUID, deviceID: String) async throws {
        guard live[id]?.capabilities.contains("device.access") == true else { return }
        let level = await trust.phoneAccess(deviceID)
        try await send(id, .init(.deviceAccess, fields: [.init("level", level.map { .string($0.wireLevel) } ?? .null),
            .init("effectiveLevel", level.map { .string($0.rawValue) } ?? .null)]))
    }
    public func remoteServeAskWindows(deviceID: String, message: BackendRemoteServerMessage) async throws -> Int {
        var delivered = 0
        for id in live.keys.filter({ live[$0]?.device?.id == deviceID }) {
            guard let context = try await context(id), context.claimedCapabilities.contains("windows") else { continue }
            try await sendToConnection(id, message: message); delivered += 1
        }; return delivered
    }
    public func remoteServeReachesWindows(_ deviceID: String) async -> Bool {
        for id in live.keys.filter({ live[$0]?.device?.id == deviceID }) {
            if let context = try? await context(id), context.claimedCapabilities.contains("windows") { return true }
        }; return false
    }
    public func remoteServePushToOwnDevices(message: BackendRemoteServerMessage, claiming capability: String) async throws {
        var failure: (any Error)?
        for id in Array(live.keys) {
            guard let context = try await context(id), context.kind == .mine, context.claimedCapabilities.contains(capability) else { continue }
            do { try await sendToConnection(id, message: message) }
            catch { failure = error; await disconnect(id, code: 1011, reason: "Remote output could not be delivered.") }
        }
        if let failure { throw failure }
    }
    public func sendToConnection(_ id: UUID, message: BackendRemoteServerMessage) async throws {
        guard let context = try await context(id) else { throw NativeRPCError(code: "unavailable", message: "The remote connection is closed or unauthenticated.") }
        if let lease = serveLease { try await lease.suppliers.requireReady() }
        guard live[id]?.device?.id == context.deviceID else { throw NativeRPCError(code: "unavailable", message: "The remote connection is closed.") }
        try await send(id, message)
    }
    public func start() async throws {
        guard !started else { return }
        try await trust.open()
        if serveLease != nil { try await trust.remoteServeReloadDomainGrants() }
        await trust.setChangeHandler { [weak self] in Task { await self?.refreshGrants() } }
        started = true
        if linkEngine != nil { await linkRefreshLogins() }
    }
    public func stop() async {
        started = false
        await linkWithdrawAll()
        for id in Array(live.keys) { await disconnect(id, code: 1001, reason: "The host stopped.") }
        await trust.setChangeHandler(nil)
        await trust.endRun()
    }
    private var sessionSource: [BackendSessionMeta] { ptySource?.list() ?? manager.list() }
    /// A device is being sent a session it opens: a session's end waits for that (`waitForPTYBoundary`).
    var sessionsOpening: Bool { live.values.contains { $0.attachmentBoundaries.values.contains { !$0.ready } } }
    private func waitForPTYBoundary() async {
        guard serveLease != nil, !serveUninstalling, let ptySource else { return }
        let target = ptySource.currentSequence()
        guard processedPTYSequence < target || sessionsOpening else { return }
        await withCheckedContinuation { ptyWaiters[UUID()] = (target, $0) }
    }
    private func signalPTYWaiters() {
        guard !sessionsOpening else { return }
        for id in ptyWaiters.filter({ $0.value.0 <= processedPTYSequence }).map(\.key) { ptyWaiters.removeValue(forKey: id)?.1.resume() }
    }
    private func sequencedEvent(_ item: BackendRemoteServePTYEvent, leaseID: UUID) async {
        guard serveLease?.id == leaseID else { return }
        defer {
            processedPTYSequence = max(processedPTYSequence, item.sequence)
            signalPTYWaiters()
        }
        // 2 Nov (web v1): a session starting or ending its wait for the person changes every device's list (Needs you),
        // not only the devices attached to it; other status moves stay with the attached devices.
        var attentionMoved = false
        if case .status(let id, let current) = item.event {
            if accepted[id] != nil { return } // the app's accepted status speaks for this session (`noteAcceptedStatus`)
            let before = status[id] ?? manager.knownStatus(id)
            attentionMoved = before.map { ($0 == .input) != (current == .input) } ?? (current == .input)
            if before != current { agentsChanged() } // the Agents lists a phone read show this state (fault 2)
            status[id] = current
        }
        if let redrawn = item.redrawn, case .data(let id, _) = item.event {
            // 24 Dec: every device that has it open starts again from the finished screen, unless it has it already.
            for connection in Array(live.keys) {
                guard let boundary = live[connection]?.attachmentBoundaries[id], redrawn > boundary.redrawn else { continue }
                guard boundary.ready else { live[connection]?.pendingAttachmentEvents[id, default: []].append(item); continue }
                // From here on its output waits for that screen.
                live[connection]?.attachmentBoundaries[id]?.ready = false
                live[connection]?.pendingAttachmentEvents[id] = []
                Task { [weak self] in await self?.redrawnSession(connection, id) }
            }
            return
        }
        if case .data(let id, _) = item.event { lastOutput[id] = clock() }
        if case .removed(let id, _) = item.event { lastOutput[id] = nil }
        let session: String
        switch item.event { case .data(let id, _), .exit(let id, _), .status(let id, _), .removed(let id, _): session = id }
        for id in Array(live.keys) {
            guard let boundary = live[id]?.attachmentBoundaries[session], item.sequence > boundary.sequence else { continue }
            if !boundary.ready {
                let pending = live[id]?.pendingAttachmentEvents[session] ?? []
                guard pending.count < 2048 else { await disconnect(id, code: 1013, reason: "output backed up"); continue }
                live[id]?.pendingAttachmentEvents[session] = pending + [item]; continue
            }
            await deliverSessionEvent(item.event, connectionID: id, sequence: item.sequence)
        }
        if case .exit = item.event { status[session] = nil; accepted[session] = nil; try? await broadcastSessions() }
        if case .removed = item.event { status[session] = nil; accepted[session] = nil; try? await broadcastSessions() }
        if attentionMoved { try? await broadcastSessions() }
    }
    /// The app accepted a new status for a session (in order, from the app's one lifecycle fanout).
    public func noteAcceptedStatus(_ id: String, _ value: BackendSessionStatus) async {
        let before = accepted[id] ?? status[id] ?? manager.knownStatus(id)
        accepted[id] = value
        guard before != value, manager.list().contains(where: { $0.id == id && $0.exitCode == nil }) else { return }
        agentsChanged() // the Agents lists a phone read show this state (fault 2)
        // The app's one event line brought this, and it feeds the Mac's own terminals too: it never waits for a device's
        // connection. The devices are told from a line of their own, one status after the other.
        let earlier = acceptedSends, asks = (before == .input) != (value == .input)
        acceptedSends = Task { [weak self] in
            await earlier?.value
            await self?.sendAccepted(id, value, list: asks)
        }
    }
    private func sendAccepted(_ id: String, _ value: BackendSessionStatus, list: Bool) async {
        if accepted[id] == value { // else a newer one follows, or the session ended
            // A device still receiving its attach gets the status at the end of it (`deliverSession`).
            for connection in Array(live.keys) where live[connection]?.attachmentBoundaries[id]?.ready != false {
                await deliverSessionEvent(.status(id: id, status: value), connectionID: connection)
            }
        }
        if list { try? await broadcastSessions() }
    }
    private func deliverSessionEvent(_ event: BackendSessionEvent, connectionID: UUID, inDelivery: Bool = false, sequence: UInt64? = nil) async {
        let session: String
        switch event { case .data(let id, _), .exit(let id, _), .status(let id, _), .removed(let id, _): session = id }
        guard live[connectionID]?.attached.contains(session) == true else { return }
        let ordered: Bool
        switch event { case .data, .status: ordered = true; case .exit, .removed: ordered = false }
        if !inDelivery, ordered {
            // The permission check below suspends this actor. A replay could otherwise begin during it:
            // status would end replay halfway, or a cursor update would land inside its history. Own the
            // replay's per-session turn across both the check and write. Other sessions keep their turns.
            let turn = Delivery(connection: connectionID, session: session)
            await beginDelivery(turn); defer { endDelivery(turn) }
            guard let boundary = live[connectionID]?.attachmentBoundaries[session] else { return }
            if !boundary.ready, sequence != nil || !event.isOutput { return }
            // A replay queued before this event may now include it. Never deliver that line a second time.
            if let sequence, sequence <= boundary.sequence { return }
            if case .status(_, let value) = event, accepted[session].map({ $0 != value }) == true { return }
            await deliverSessionEvent(event, connectionID: connectionID, inDelivery: true)
            return
        }
        if case .removed = event {
            live[connectionID]?.attached.remove(session); live[connectionID]?.attachmentBoundaries[session] = nil
            live[connectionID]?.pendingAttachmentEvents[session] = nil; signalPTYWaiters()
            if let device = live[connectionID]?.device?.id {
                let (access, grant) = await trust.phoneListAccess(device)
                if access?.permits("attach") == true, let grant {
                    try? await send(connectionID, .init(.detached, fields: [.init("id", .string(session))]), grant: grant)
                }
            }
            return
        }
        guard let grant = try? await outputGrant(session, connectionID: connectionID, recheck: !event.isOutput) else {
            let detached = live[connectionID]?.attached.remove(session) != nil
            live[connectionID]?.attachmentBoundaries[session] = nil
            live[connectionID]?.pendingAttachmentEvents[session] = nil
            signalPTYWaiters()
            if detached { try? await send(connectionID, .init(.detached, fields: [.init("id", .string(session))])) }
            return
        }
        do {
            switch event {
            case .data(_, let text):
                for chunk in BackendRemoteProtocol.chunkOutput(text) {
                    try await send(connectionID, .init(.output, fields: [.init("id", .string(session)), .init("data", .string(chunk))]), grant: grant)
                }
            case .status(_, let value):
                try await send(connectionID, .init(.status, fields: statusFields(session, value)), grant: grant)
            case .exit(_, let code):
                try await send(connectionID, .init(.exit, fields: [.init("id", .string(session)), .init("exitCode", .number(Double(code)))]), grant: grant)
                live[connectionID]?.attached.remove(session); live[connectionID]?.attachmentBoundaries[session] = nil
            case .removed: break
            }
        } catch where grant.isCancelled { return }
        catch { await disconnect(connectionID, code: 1011, reason: "Session output could not be delivered.") }
    }
    /// The session as it is now, then its live output: `attached`, who has its size (`size`), its screen as history
    /// (flagged `replay`), its `status`. For an attach, and again for a device that takes the session back (`take`):
    /// a device's terminal starts clean from `attached` each time.
    /// One at a time for a device and session: a redraw's own screen and the one a `take` asks for would cross on the wire.
    func deliverSession(_ id: UUID, _ sessionID: String, from ptySource: any BackendRemoteServePTYSource) async throws {
        let turn = Delivery(connection: id, session: sessionID)
        await beginDelivery(turn); defer { endDelivery(turn) }
        try await deliverInTurn(id, sessionID, from: ptySource)
    }
    private struct Delivery: Hashable { let connection: UUID, session: String }
    private var deliveries: [Delivery: [CheckedContinuation<Void, Never>]] = [:]
    private func beginDelivery(_ turn: Delivery) async {
        guard deliveries[turn] != nil else { deliveries[turn] = []; return }
        await withCheckedContinuation { deliveries[turn]?.append($0) }
    }
    private func endDelivery(_ turn: Delivery) {
        guard deliveries[turn]?.isEmpty == false, let next = deliveries[turn]?.removeFirst() else { deliveries[turn] = nil; return }
        next.resume()
    }
    private func deliverInTurn(_ id: UUID, _ sessionID: String, from ptySource: any BackendRemoteServePTYSource) async throws {
        guard let grant = try await outputGrant(sessionID, connectionID: id, recheck: true) else {
            throw NativeRPCError(code: "unauthorized", message: "This device’s current access does not permit terminal output.")
        }
        // Reading the screen can take its session host seconds: not on this actor, where every device would wait. What
        // the session prints from here on waits behind the screen; what turns out to be in it is taken out again.
        let snapAt = clock()
        let again = live[id]?.attached.contains(sessionID) == true, before = live[id]?.attachmentBoundaries[sessionID]
        live[id]?.attached.insert(sessionID)
        live[id]?.attachmentBoundaries[sessionID] = .init(sequence: 0, ready: false, redrawn: before?.redrawn ?? 0)
        live[id]?.pendingAttachmentEvents[sessionID] = []
        let snapshot: BackendRemoteServePTYSnapshot? = await withCheckedContinuation { reading in
            DispatchQueue.global(qos: .userInitiated).async { reading.resume(returning: ptySource.snapshot(sessionID)) }
        }
        guard live[id]?.attached.contains(sessionID) == true else { signalPTYWaiters(); return } // it left meanwhile
        guard let snapshot else {
            let waiting = live[id]?.pendingAttachmentEvents[sessionID] ?? []
            live[id]?.pendingAttachmentEvents[sessionID] = nil; live[id]?.attachmentBoundaries[sessionID] = before
            if !again { live[id]?.attached.remove(sessionID) }
            signalPTYWaiters()
            if let before, before.ready { for item in waiting where item.redrawn == nil && item.sequence > before.sequence { await deliverSessionEvent(item.event, connectionID: id, inDelivery: true) } }
            live[id]?.viewSizes[sessionID] = nil; _ = try? pushViewerSizes(sessionID)
            await unknown(id, sessionID); return
        }
        let readMs = Int(clock() - snapAt)
        let deflate = live[id]?.capabilities.contains(Self.historyDeflateCapability) == true
        live[id]?.outputChecked[sessionID] = nil
        live[id]?.attachmentBoundaries[sessionID] = .init(sequence: snapshot.sequence, ready: false, redrawn: snapshot.redrawn)
        live[id]?.pendingAttachmentEvents[sessionID]?.removeAll { item in
            item.redrawn.map { $0 <= snapshot.redrawn } ?? (item.sequence <= snapshot.sequence)
        }
        do {
            try await send(id, .init(.attached, fields: [.init("id", .string(sessionID))]), grant: grant)
            // Before the snapshot: who has the size (a phone that shows pictures sizes its picture first).
            try await sendSize(id, sessionID, grant: grant)
            // Flagged as history (27 Oct): the phone's first unflagged frame, or the `status` below, ends its hold.
            let packAt = clock()
            let frames = try Self.historyFrames(sessionID, BackendTerminalRedraw.history(snapshot.replay, again: again), deflate: deflate)
            let packMs = Int(clock() - packAt), sendAt = clock()
            for frame in frames { try await send(id, frame, grant: grant) }
            let current = accepted[sessionID] ?? snapshot.status
            try await send(id, .init(.status, fields: statusFields(sessionID, current)), grant: grant)
            // Timings only (13 Nov, phone speed): never the screen's text. `KB` raw, then what went on the wire.
            let wire = frames.reduce(0) { $0 + ($1.value["z"].string ?? $1.value["data"].string ?? "").utf8.count }
            BackendRemoteRelayClient.note("open: snapshot \(sessionID.prefix(8)) \(snapshot.replay.utf8.count / 1024) KB, \(wire / 1024) KB sent\(deflate ? " (z)" : "") in \(frames.count) frames; read \(readMs) ms, pack \(packMs) ms, send \(Int(clock() - sendAt)) ms (link \(live[id]?.link.path.hasMoved == true ? "moved" : "not moved"))")
        } catch {
            // A failed replay must not leave a not-ready attachment that
            // holds the lifecycle's exit/grant-pruning barrier forever.
            await disconnect(id, code: 1011, reason: "Session output could not be delivered.")
            throw error
        }
        // Keep the gate closed while draining: a new event cannot overtake
        // an older queued byte during an awaited transport write.
        while live[id]?.attached.contains(sessionID) == true {
            guard let next = live[id]?.pendingAttachmentEvents[sessionID]?.first else { break }
            live[id]?.pendingAttachmentEvents[sessionID]?.removeFirst()
            if let redrawn = next.redrawn {
                // It got another size while this screen was on its way: the finished one follows at once.
                if redrawn > snapshot.redrawn { try await deliverInTurn(id, sessionID, from: ptySource); return }
                continue
            }
            await deliverSessionEvent(next.event, connectionID: id, inDelivery: true)
        }
        live[id]?.pendingAttachmentEvents[sessionID] = nil
        if live[id]?.attached.contains(sessionID) == true { live[id]?.attachmentBoundaries[sessionID] = .init(sequence: snapshot.sequence, ready: true, redrawn: snapshot.redrawn) }
        signalPTYWaiters()
        announce()
    }
    /// 24 Dec: the session was redrawn for a new size: this device is sent it afresh, unasked (`sequencedEvent`).
    private func redrawnSession(_ id: UUID, _ session: String) async {
        let turn = Delivery(connection: id, session: session)
        await beginDelivery(turn); defer { endDelivery(turn) }
        // It was sent the session meanwhile (it took it): it has this screen.
        guard live[id]?.attachmentBoundaries[session]?.ready == false else { return }
        if live[id]?.attached.contains(session) == true, let ptySource, serveLease != nil {
            try? await deliverInTurn(id, session, from: ptySource)
        }
        // It could not be sent (its access changed, the session went): not attached any more, and nothing waits for it.
        if live[id]?.attachmentBoundaries[session]?.ready == false {
            live[id]?.attached.remove(session); live[id]?.attachmentBoundaries[session] = nil
            live[id]?.pendingAttachmentEvents[session] = nil
            signalPTYWaiters()
        }
    }
    /// 14 Nov phone link: this connection's waiting output for `session` fell behind a slow link and was dropped from its
    /// outbox (`BackendRemoteLinkOutbox`): it is sent the session afresh, as a re-open or `take` sends it (`attached`, its
    /// screen as history, its status), then live output again. His view jumps to now; nothing on the Mac is lost.
    /// Unasked lists were thrown away with a link before they went: none counts as delivered, so the next one goes.
    func forgetPushedLists(_ id: UUID) { live[id]?.pushedLists = [:] }
    /// 14 Nov phone link: a chat page's size for this connection while its link is slow (nil: the usual frame limit).
    /// The phone already pages back from whatever page it is given (`first`/`total`, `chats.older`).
    /// 25 Dec: a quarter of the usual page (it was the usual 64 KB, so nothing got smaller); the newest event always goes.
    public static let slowPageBytes = 16 * 1024
    public func pageBudget(_ id: UUID) -> Int? { live[id]?.link.path.isSlow == true ? Self.slowPageBytes : nil }
    func resyncSession(_ id: UUID, _ session: String) async {
        guard let row = live[id] else { return }
        guard row.attached.contains(session), let ptySource, serveLease != nil else { row.link.path.resyncAbandoned(session); return }
        BackendRemoteRelayClient.note("link: \(row.device?.name ?? "a device") fell behind on \(session.prefix(8)); its screen is sent afresh")
        do { try await deliverSession(id, session, from: ptySource) } catch { live[id]?.link.path.resyncAbandoned(session) }
    }
    /// 28 Oct: after a device took the session at a new size, wait for the program to finish redrawing before its
    /// screen is read for that device: until its output has been quiet for 120 ms, never longer than 600 ms.
    private func settle(_ session: String) async {
        let settle = TerminalSettle(start: clock())
        while let wake = settle.next(now: clock(), lastOutput: lastOutput[session]) {
            try? await self.sleep(max(1, Int((wake - clock()).rounded(.up))))
        }
    }
    public func accept(_ wire: BackendRemoteHostWire) async -> UUID? {
        guard started, live.count < 64 else { await wire.close(1013, "This host has too many connections."); return nil }
        let id = UUID()
        // Every message to this device goes through one ordered writer into its path: the relay until the link's
        // `link.moved`, the link after it (stream step 2).
        let path = BackendRemoteLinkPath(relay: wire.send, authorizedRelay: wire.authorizedSend)
        live[id] = Connection(wire: wire, link: BackendRemoteLinkState(path: path),
                              writer: BackendRemoteServeWireWriter(authorizedWrite: { text, grant in try await path.write(text, grant: grant) }), connectedAt: clock())
        path.onResync { [weak self] session in Task { await self?.resyncSession(id, session) } }
        path.onListsLost { [weak self] in Task { await self?.forgetPushedLists(id) } }
        live[id]?.timer = Task { [weak self] in
            try? await self?.sleep(10_000)
            guard !Task.isCancelled else { return }
            await self?.expireHello(id)
        }
        // m5-direct-only: the sealed handshake already named the device's key, a relay crossing before its hello: its
        // TURN login is asked now (or found cached), so the offer after the welcome does not wait ~450 ms for the Worker.
        if let key = wire.peerPublicKey, wire.channelBinding != nil, linkEngine != nil { linkPrewarm(id, key: key) }
        return id
    }
    public func connections() -> [BackendRemoteHostConnection] {
        live.compactMap { id, row in row.device.map { .init(id: id, deviceID: $0.id, name: $0.name, platform: row.platform,
            address: row.wire.address, attached: row.attached.sorted()) } }.sorted { $0.id.uuidString < $1.id.uuidString }
    }
    /// One frame, answered: `take` and then its answer.
    public func receive(_ id: UUID, text: String) async {
        await take(id, text: text)?.answered.value
    }
    /// The next frame of a connection, taken in arrival order. It returns once the frame is scheduled: a read in
    /// `readsAlongside` runs alongside the reads before it (`alongside`, and the caller may read the next frame at
    /// once); any other frame runs after everything before it, and the caller waits for `answered`, as it always did.
    @discardableResult
    public func take(_ id: UUID, text: String, viaLink: Bool = false) -> (answered: Task<Void, Never>, alongside: Bool)? {
        guard var row = live[id] else { return nil }
        let parsed = BackendRemoteProtocol.parseClientMessage(text)
        // stream step 2: the client's hand-over marker counts only over the relay, where it is the last message before
        // its link messages; signalling never travels on the link itself.
        if case .message(let message) = parsed, message.type.hasPrefix("link.") {
            if viaLink {
                // §11.4: a link-only client's late candidates (and its end) may come on the link itself.
                guard row.link.clientOnly, message.type == "link.peer" else { return (Task {}, true) }
            } else if message.type == "link.proven" {
                guard row.link.prove, let proofID = message["id"].string,
                      row.link.token != nil, row.link.proofID == proofID else { return (Task {}, true) }
                // Like the answer/marker below: record the fact in relay arrival order, before the next marker.
                row.link.peerProven = true; row.link.proof?.peer = true; live[id] = row
                return (Task { [weak self] in await self?.linkPeerProven(id, proofID: proofID) }, true)
            } else if message.type == "link.moved" { linkClientMoved(id); return (Task {}, true) }
            else if message.type == "link.peer", message["op"].string == "answer", row.link.token != nil {
                row.link.answered = true; live[id] = row   // then on to the link lane as before
            }
            else if message.type == "link.back" {
                // link.keep: ahead of every queue; a ping right behind it is answered after it (on the relay).
                guard row.link.keep else { return (Task {}, true) }
                let got = Int(message["got"].number ?? -1)
                let before = row.link.backTask
                let task = Task { [weak self] in await before?.value; await self?.linkClientBack(id, got: got) }
                live[id]?.link.backTask = task
                return (task, true)
            }
        }
        // §11.1: once a phone or the web is on link-only terms, the relay carries nothing but the hello and signalling.
        // (A phone without a link — its access is off — may still ping on the relay: it has nothing else.)
        if !viaLink, case .message(let message) = parsed, row.link.path.currentMode != .wire, !Self.relayCarries(message.type),
           row.link.clientOnly || row.link.path.currentMode == .noLink,
           !(message.type == "ping" && (row.link.path.currentMode == .noLink || row.link.keep)) {
            BackendRemoteRelayClient.note("link: dropped a \(message.type) that came over the relay (\(row.device?.name ?? "a device"))")
            return (Task {}, true)
        }
        // connect-fix (17 Nov): the heartbeat's answer never waits behind the request queue (it waited behind the frame
        // running alone, as every read does). The pong still goes through the connection's one ordered writer.
        if case .message(let message) = parsed, message.type == "ping", row.device != nil {
            let before = row.link.backTask
            return (Task { [weak self] in
                await before?.value
                try? await self?.send(id, .init(.pong, fields: []))
            }, true)
        }
        // A sign-in must never join an application queue. Refusals retain only the request ID, not the password.
        if case .message(let message) = parsed, message.type == "sims.unlock", row.pipeline.next != row.pipeline.settled {
            let rid = message["rid"]
            return (Task { [weak self] in
                guard let self else { return }
                try? await self.sendToConnection(id, message: .init(.error, fields: [.init("rid", rid),
                    .init("code", .string("unavailable")), .init("message", .string(BackendMacSignInAttempt.failureWords))]))
            }, true)
        }
        let signIn: BackendMacSignInAttempt? = {
            if case .message(let message) = parsed, message.type == "sims.unlock" { return BackendMacSignInAttempt() }
            return nil
        }()
        var alongside = false
        if case .message(let message) = parsed,
           Self.inputLane.contains(message.type) || Self.terminalLane.contains(message.type) || Self.linkLane.contains(message.type) {
            let number = row.pipeline.next
            row.pipeline.next += 1
            let terminal = Self.terminalLane.contains(message.type), link = Self.linkLane.contains(message.type)
            let before = link ? row.pipeline.link : terminal ? row.pipeline.terminal : row.pipeline.input
            let task = Task { [weak self] in
                await before?.value
                guard let self, !Task.isCancelled else { return }
                await Self.$ticket.withValue(Ticket(connection: id, number: number)) { await self.answer(id, parsed) }
                await self.finished(id, number)
            }
            if link { row.pipeline.link = task } else if terminal { row.pipeline.terminal = task } else { row.pipeline.input = task }
            live[id] = row
            return (task, true)
        }
        if case .message(let message) = parsed, Self.sideLane.contains(message.type), row.pipeline.side.count < Self.mostReadsAlongside {
            let number = row.pipeline.next
            row.pipeline.next += 1
            let before = row.pipeline.alone
            let task = Task { [weak self] in
                await before?.value
                guard let self, !Task.isCancelled else { return }
                await Self.$ticket.withValue(Ticket(connection: id, number: number)) { await self.answer(id, parsed) }
                await self.finished(id, number)
            }
            row.pipeline.side[number] = task
            live[id] = row
            return (task, true)
        }
        if case .message(let message) = parsed { alongside = Self.readsAlongside.contains(message.type) }
        if row.pipeline.reads.count >= Self.mostReadsAlongside { alongside = false }
        let number = row.pipeline.next
        row.pipeline.next += 1
        let earlier = signIn != nil ? [] : (alongside ? [] : Array(row.pipeline.reads.values)) + [row.pipeline.alone].compactMap { $0 }
        #if DEBUG
        let arrivedAt = clock()
        let kind: String = { if case .message(let message) = parsed { return message.type }; return "refused" }()
        #endif
        let task = Task { [weak self] in
            for frame in earlier { await frame.value }
            guard let self, !Task.isCancelled else { return }
            #if DEBUG
            let startedAt = self.clock()
            #endif
            await BackendMacSignInAttempt.$current.withValue(signIn) {
                await Self.$ticket.withValue(Ticket(connection: id, number: number)) { await self.answer(id, parsed) }
            }
            #if DEBUG
            let doneAt = self.clock()
            if doneAt - arrivedAt > 30 { BackendRemoteRelayClient.note("frame: \(kind) waited \(Int(startedAt - arrivedAt)) ms, took \(Int(doneAt - startedAt)) ms\(viaLink ? "" : " (relay)")") }
            #endif
            await self.finished(id, number)
        }
        if alongside { row.pipeline.reads[number] = task } else { row.pipeline.alone = task; row.pipeline.reads = [:] }
        live[id] = row
        return (task, alongside)
    }
    /// What a client may send on the relay to a connection on link-only terms (§11.1).
    static func relayCarries(_ type: String) -> Bool { ["hello", "enroll", "link.peer", "link.moved", "link.back"].contains(type) }

    /// The reader waits for an answer only while this connection has many frames unanswered (the pipeline keeps the
    /// order either way).
    public func backlogged(_ id: UUID) -> Bool {
        guard let row = live[id] else { return false }
        return row.pipeline.next - row.pipeline.settled > Self.mostUnanswered
    }

    /// A frame is answered: refusals without a rid that waited for it (and for every frame before theirs) go out now.
    private func finished(_ id: UUID, _ number: Int) async {
        guard var row = live[id] else { return }
        row.pipeline.reads[number] = nil
        row.pipeline.side[number] = nil
        row.pipeline.finished.insert(number)
        var release: [String] = []
        while row.pipeline.finished.remove(row.pipeline.settled) != nil {
            row.pipeline.settled += 1
            release += row.pipeline.held.removeValue(forKey: row.pipeline.settled) ?? []
        }
        live[id] = row
        for text in release { try? await row.writer.send(text) }
    }
    private func answer(_ id: UUID, _ parsed: BackendRemoteClientParse) async {
        guard live[id] != nil else { return }
        switch parsed {
        case .refused(let failure): await refuse(id, code: failure.code, message: failure.reason, close: failure.code == "too-large" ? 1009 : 1002)
        case .message(let message):
            await Self.$answering.withValue(message["rid"].string.map { Answering(connection: id, rid: $0) }) {
                do { try await dispatch(id, message) }
                catch let failure as BackendRemoteTrustFailure {
                    let reason: String
                    switch failure { case .denied(let text), .storage(let text): reason = text; case .closed: reason = "Remote access is not running." }
                    await refuse(id, code: "unauthorized", message: reason)
                } catch let error as NativeRPCError {
                    await refuse(id, code: BackendRemoteProtocol.errorCodes.contains(error.code) ? error.code : "unavailable", message: error.message)
                } catch { await refuse(id, code: "unavailable", message: error.localizedDescription) }
            }
        }
    }
    /// The connection's relay channel closed (the phone's socket, or this Mac's own relay socket was reset). A link-only
    /// connection whose link is up carries on over the link (§11.4: Cloudflare resets idle-looking sockets every 1-3 min;
    /// before 3 Nov every phone then dropped, showed "Reconnecting" and was sent every open session again).
    public func closed(_ id: UUID) async {
        if let row = live[id], row.link.clientOnly, row.link.open, row.link.path.hasMoved {
            row.link.path.relayClosed()
            BackendRemoteRelayClient.note("link: the relay closed under \(row.device?.name ?? "a device"); the link carries on")
            return
        }
        await finishConnection(id, closeWire: nil)
    }
    private func expireHello(_ id: UUID) async { if live[id]?.device == nil { await disconnect(id, code: 1008, reason: "Say hello before opening a session.") } }
    private func dispatch(_ id: UUID, _ message: BackendRemoteClientMessage) async throws {
        if screenOnly && !MacReach.bootMessages.contains(message.type) {
            await refuse(id, code: "unavailable", message: "Before sign-in, this Mac serves only its sign-in screen.")
            return
        }
        if message.type == "hello" { try await hello(id, message); return }
        if message.type == "enroll" { try await enroll(id, message); return }
        if message.type == "ping" { try await send(id, .init(.pong, fields: [])); return }
        guard let context = try await context(id) else { await refuse(id, code: "unauthenticated", message: "Say hello before opening a session.", close: 1008); return }
        if screenOnly && !MacReach.mayControl(kind: context.kind.rawValue, access: context.phoneAccess?.rawValue, approved: true) {
            await refuse(id, code: "unauthorized", message: "The sign-in screen needs your own device with Full control.")
            return
        }
        // The link's own signalling (stream step 2): part of the connection, like ping, at every access level.
        if message.type == "link.peer" { _ = context; await handleLinkPeer(id, message); return }
        // 19 Nov free plan (BackendRemoteFreePlan): a free account's devices get this computer's sessions only. Asked
        // before any other rule, so a paid kind is never half-answered (a Tasks read is not remembered for pushes).
        let paidKind = BackendRemoteFreePlan.isPaid(message.type, panel: message["panel"].string)
        if paidKind, limitsToSessions() {
            await refuseFreePlan(id)
            return
        }
        // Served while paid: should the plan become free, this connection's streams end (`freePlanBegan`).
        if paidKind { live[id]?.usedPaid = true }
        do { try await trust.requirePhoneAccess(context.deviceID, message: message.type, panel: message["panel"].string) }
        catch { await refuse(id, code: "unauthorized", message: "This device's current host access does not permit that action."); return }
        switch message.type {
        case "list": try await sendSessions(id, context: context)
        case "attach":
            let sessionID = message["id"].string!
            guard try await visible(sessionID, context: context) else { await unknown(id, sessionID); return }
            guard let ptySource, serveLease != nil else { await unavailable(id, "The atomic native PTY replay source is unavailable."); return }
            // Opening the session on this device chooses it (Asad, 28 Oct: "As soon as I click on the session in my
            // phone's side panel, it automatically comes to my phone"): with a size in the attach, the device owns the
            // session's size from now on, and the screen it is sent below is the program's redraw at that size.
            // `keep`: a phone coming back after its link dropped, to a session it had; it takes it back only if nobody
            // chose it since. A phone that shows pictures (27 Oct) attaches without a size and never takes it.
            watchSizes()
            let openedAt = clock()
            defer { BackendRemoteRelayClient.note("open: attach \(sessionID.prefix(8)) answered in \(Int(clock() - openedAt)) ms (\(live[id]?.device?.name ?? "a device"))") }
            if let cols = message["cols"].number, let rows = message["rows"].number {
                let size = BackendTerminalSize(cols: Int(cols), rows: Int(rows))
                claim(id, sessionID, size)
                if try pushViewerSizes(sessionID, joining: id, user: id, keep: message["keep"].bool == true) {
                    let settleAt = clock()
                    if await !ptySource.cleanScreen(sessionID) { await settle(sessionID) }
                    BackendRemoteRelayClient.note("open: attach \(sessionID.prefix(8)) settle \(Int(clock() - settleAt)) ms (\(live[id]?.device?.name ?? "a device"))")
                    // Another device leaving meanwhile forgets the sizes of sessions not yet attached: asked again.
                    claim(id, sessionID, size)
                }
            }
            // 24 Dec: what it is sent is clean text for the size the session has, also when that did not change.
            _ = await ptySource.cleanScreen(sessionID)
            try await deliverSession(id, sessionID, from: ptySource)
        case "detach":
            let session = message["id"].string!
            live[id]?.attached.remove(session)
            live[id]?.attachmentBoundaries[session] = nil; live[id]?.pendingAttachmentEvents[session] = nil
            signalPTYWaiters()
            try await send(id, .init(.detached, fields: [.init("id", .string(session))])); announce()
        case "take":
            // "Move back here" on a device that was showing the session when another one took it (28 Oct): it owns
            // the size again, and is sent the session afresh once the program has redrawn for it.
            let session = message["id"].string!
            guard live[id]?.attached.contains(session) == true else { await unknown(id, session); return }
            guard try await visible(session, context: context) else { await unknown(id, session); return }
            guard let ptySource, serveLease != nil else { await unavailable(id, "The atomic native PTY replay source is unavailable."); return }
            claim(id, session, .init(cols: Int(message["cols"].number!), rows: Int(message["rows"].number!)))
            if try pushViewerSizes(session, user: id) { if await !ptySource.cleanScreen(session) { await settle(session) } }
            try await deliverSession(id, session, from: ptySource)
        case "input", "resize":
            let session = message["id"].string!
            guard live[id]?.attached.contains(session) == true else { await unknown(id, session); return }
            guard try await visible(session, context: context) else { await refuse(id, code: "unauthorized", message: BackendRemoteServeSessionPolicy.unsharedMessage); return }
            try await trust.requirePhoneAccess(context.deviceID, message: message.type)
            if message.type == "input" { live[id]?.lastInput[session] = clock() } // PHONE2
            if message.type == "resize" {
                claim(id, session, .init(cols: Int(message["cols"].number!), rows: Int(message["rows"].number!)))
                // A phone that knows the 28 Oct rule only reports its size (turning, its keyboard): it sizes the
                // program while it owns it. An older viewer meant every resize as asking for the size, as before.
                try pushViewerSizes(session, user: live[id]?.capabilities.contains(Self.handoffCapability) == true ? nil : id)
            } else if let ptySource { try ptySource.write(session, data: message["data"].string!) }
            else { try manager.write(session, data: message["data"].string!) }
        case "create":
            // A login or a permission mode chosen for a new session is Full control, as answering an approval is.
            if !BackendPhoneChats.mayChooseLoginAndMode(BackendRemoteStartChoices(message: message), context) {
                await refuse(id, code: "unauthorized", message: BackendPhoneChats.fullControlNeeded); return
            }
            if let lease = serveLease {
                try await lease.suppliers.requireReady()
                guard let creator = lease.suppliers.create else { await unavailable(id, "This host cannot start a session."); return }
                let outcome = await creator.create(.init(message: message, deviceID: context.deviceID))
                if let session = outcome.session {
                    guard live[id]?.device?.id == context.deviceID, await trust.isApproved(context.deviceID), await trust.canReachFolder(context.deviceID, folder: session.cwd),
                          (try? await trust.requirePhoneAccess(context.deviceID, message: "create")) != nil else {
                        // #486: the device hears why, as on the path below, instead of waiting for its own timeout.
                        ptySource?.kill(session.id)
                        throw BackendRemoteTrustFailure.denied("This device is no longer approved for that folder.")
                    }
                    // 14 Nov phone asks: its rid on the session, its first message delivered (both only when claimed).
                    phoneStarted(connection: id, deviceID: context.deviceID, meta: session, rid: message["rid"].string, text: message["text"].string)
                    defer { startDeliveries(id) } // only after `created` went out
                    try await send(id, createdFrame(session, rid: message["rid"].string, connection: id)); try await broadcastSessions(); return
                }
                try await send(id, outcome.message()); try await broadcastSessions(); return
            }
            guard let create = operations.create else { await unavailable(id, "This host cannot start a session."); return }
            let request: BackendRemoteCreateRequest
            switch BackendRemoteServeSessionCreate.plan(.init(message: message, deviceID: context.deviceID), offered: context.reach.folders, unrestricted: context.reach.unrestricted) {
            case .failure(let error): await refuse(id, code: error.code, message: error.message); return
            case .success(let planned): request = planned
            }
            let session = try await create(request, context)
            guard live[id]?.device?.id == context.deviceID, await trust.isApproved(context.deviceID), await trust.canReachFolder(context.deviceID, folder: session.cwd),
                  (try? await trust.requirePhoneAccess(context.deviceID, message: "create")) != nil else {
                manager.kill(session.id)
                throw BackendRemoteTrustFailure.denied("This device is no longer approved for that folder.")
            }
            _ = try? await trust.remoteServeIncludeStartedSession(context.deviceID, sessionID: session.id)
            phoneStarted(connection: id, deviceID: context.deviceID, meta: session, rid: message["rid"].string, text: message["text"].string)
            defer { startDeliveries(id) } // only after `created` went out
            try await send(id, createdFrame(session, rid: message["rid"].string, connection: id))
            try await broadcastSessions()
        case "close", "rename":
            let session = message["id"].string!
            guard try await visible(session, context: context) else { await unknown(id, session); return }
            try await trust.requirePhoneAccess(context.deviceID, message: message.type)
            if message.type == "close" {
                guard let close = operations.close else { await unavailable(id, "This host cannot close a session."); return }
                guard try await close(session) else { await unknown(id, session); return }
                try await send(id, .init(.closed, fields: [.init("id", .string(session))]))
            } else {
                guard let rename = operations.rename else { await unavailable(id, "This host cannot rename a session."); return }
                let title = try message["title"].requireString("session title")
                guard try await rename(session, title) else { await unknown(id, session); return }
                let given = title.trimmingCharacters(in: .whitespacesAndNewlines)
                SessionNames.rememberGiven(session, title: given.isEmpty ? nil : given)
            }
            try await broadcastSessions()
        default:
            if let lease = serveLease {
                try await lease.suppliers.requireReady()
                if message.type.hasPrefix("credential.") { try await lease.suppliers.legacyCredential(message, context); return }
            }
            guard let feature = features[message.type] else {
                if let refusal = try BackendRemoteServeHostRefusals.missing(message.type) { try await send(id, refusal) }
                else { await unavailable(id, "This host does not serve \(message.type).") }; return
            }
            if feature.policy == .ownerOnly && context.kind != .mine || feature.policy == .windowGrant && !context.reach.drivesWindows {
                if let refusal = try BackendRemoteServeHostRefusals.guest(message.type) { try await send(id, refusal) }
                else { await refuse(id, code: "unauthorized", message: "This device was not granted that operation.") }; return
            }
            if let field = feature.sessionField, let session = message[field].string, !(try await visible(session, context: context)) { await unknown(id, session); return }
            if message.type == "window.holds" { await serveLease?.hooks.windowHolds(message, context.deviceID) }
            if message.type == "sessions.mine" { live[id]?.ownSessions = message["sessions"].elements ?? []; announce() }
            try await trust.requirePhoneAccess(context.deviceID, message: message.type, panel: message["panel"].string)
            if message.type == "panel.read", message["panel"].string == "tasks" { noteTaskRead(id, message) }
            if message.type == "panel.read", message["panel"].string == "agents" { noteAgentRead(id, message) }
            // `chats.new` (14 Nov): a first message it holds begins only after its answers went out.
            defer { if message.type == "chats.new" { startDeliveries(id) } }
            let grant: BackendMCPCancellation?
            if message.type == BackendPhoneCloudContinue.request {
                guard let current = await trust.phoneContinuationGrant(context.deviceID) else {
                    throw NativeRPCError(code: "unauthorized", message: "Continuing a saved conversation needs your own device with Full control.")
                }
                grant = current
            } else { grant = nil }
            for answer in try await feature.handle(message, context) { try await send(id, answer, grant: grant) }
        }
    }
    private func hello(_ id: UUID, _ message: BackendRemoteClientMessage) async throws {
        guard let row = live[id], row.device == nil else { throw BackendRemoteTrustFailure.denied("This connection already said hello.") }
        guard row.hellos < BackendRemoteReconnectThrottle.mostPerConnection else {
            await refuse(id, code: "unavailable", message: "This connection said hello too often. Connect again.", close: 1008)
            return
        }
        live[id]?.hellos += 1
        // Timings only (13 Nov, phone speed): since the sealed connection opened, and the hello's own answer time.
        let helloAt = clock()
        defer { BackendRemoteRelayClient.note("conn: hello answered in \(Int(clock() - helloAt)) ms, \(Int(helloAt - row.connectedAt)) ms after the channel opened") }
        guard message["protocol"].number == 1 else { await refuse(id, code: "version", message: "This client and host speak different protocol versions. Update whichever is older.", close: 1008); return }
        let token = message["token"].string!, name = message["device"]["name"].string!
        // §11.5: a phone or the web on the relay that cannot take a link has no way to carry anything now.
        let claimed = Set(message["capabilities"].elements?.compactMap(\.string) ?? [])
        if row.wire.channelBinding != nil, Self.linkClientPlatform(message["device"]["platform"].string), !claimed.contains(Self.linkCapability) {
            await refuse(id, code: "version", message: Self.cannotLink(message["device"]["platform"].string), close: 1008)
            return
        }
        // 13 Nov (phone speed): a resume hello (BackendRemoteResume) stands in for the credential check, only as the
        // payload of this connection's sealed first message, only once. Any refusal is `resume.no`: the phone then sends
        // its full hello on this same connection, so a refused resume costs nothing over the old way.
        var resumed: BackendRemoteDevice?
        if message["resume"] != .missing {
            let tried = row.resumeTried
            live[id]?.resumeTried = true
            guard !tried, let binding = row.wire.earlyBinding, let key = row.wire.peerPublicKey,
                  let ticket = message["resume"]["id"].string, let proof = message["resume"]["proof"].string,
                  let device = await trust.redeemResume(id: ticket, proof: proof, binding: binding, key: key) else {
                BackendRemoteRelayClient.note("conn: resume refused; the full hello follows")
                try await send(id, .init(.resumeNo, fields: []))
                return
            }
            // The same reconnect pace as a full hello from this device.
            if let wait = reconnects.admit(BackendRemoteReconnectThrottle.key(token: device.id + ".", address: row.wire.address, peerKey: row.wire.peerPublicKey), now: Date().timeIntervalSince1970) {
                await refuse(id, code: "unavailable", message: BackendRemoteReconnectThrottle.slowDown(wait), close: 1013)
                return
            }
            resumed = device
        }
        // Before any scrypt: a device (or pairing address) reconnecting too often is told to slow down and waits.
        if resumed == nil, let wait = reconnects.admit(BackendRemoteReconnectThrottle.key(token: token, address: row.wire.address, peerKey: row.wire.peerPublicKey), now: Date().timeIntervalSince1970) {
            await refuse(id, code: "unavailable", message: BackendRemoteReconnectThrottle.slowDown(wait), close: 1013)
            return
        }
        // Reach by account: no secret is sent. The reach door already proved the device holds its registered reach
        // key; the hello names that same device, and the wire's peer key must be the key the door admitted.
        if row.wire.reach != nil || token.hasPrefix("reach:") {
            guard let admission = row.wire.reach, token == admission.helloToken, let peer = row.wire.peerPublicKey,
                  BackendRemoteTrustStorage.equal(peer, admission.reachKey) else {
                throw BackendRemoteTrustFailure.denied("This device is not allowed in.")
            }
            // Removed, switched off or signed out since the door let its handshake through: refused here too.
            guard await reachStillAdmitted(admission.deviceId) else {
                await refuse(id, code: "unauthorized", message: "This device can no longer reach this Mac.", close: 1008)
                return
            }
            let device = await trust.admitReachDevice(admission)
            // A cut that ran during the awaits above found no device on this connection yet: judged once more.
            guard live[id] != nil, await reachStillAdmitted(admission.deviceId) else {
                if !live.values.contains(where: { $0.device?.id == device.id }) { await trust.forgetReachDevice(device.id) }
                await refuse(id, code: "unauthorized", message: "This device can no longer reach this Mac.", close: 1008)
                return
            }
            reachWelcomed.insert(device.id)
            try await welcome(id, row: row, message: message, device: device)
            return
        }
        if resumed == nil, !token.contains("."), token.utf8.count >= 32 {
            guard row.wire.localWebBootstrap, message["device"]["platform"].string == "web" else {
                throw BackendRemoteTrustFailure.denied("This browser link can only be used by the web version on this Mac.")
            }
            let paired = try await trust.redeemLocalWeb(token, name: name)
            try await send(id, .init(.welcome, fields: [.init("protocol", .number(1)), .init("deviceId", .string(paired.device.id)),
                .init("deviceName", .string(paired.device.name)), .init("token", .string(paired.credential)),
                .init("sessions", .array([])), .init("capabilities", .array([]))]))
            await disconnect(id, code: 1000, reason: "Paired. Reconnect with the browser's saved credential.")
            return
        }
        if resumed == nil, !token.contains(".") {
            let paired = try await trust.redeem(token, name: name, address: row.wire.address, publicKey: row.wire.peerPublicKey,
                                                platform: message["device"]["platform"].string)
            await pairingSpent?()
            try await send(id, .init(.welcome, fields: [.init("protocol", .number(1)), .init("deviceId", .string(paired.device.id)), .init("deviceName", .string(paired.device.name)),
                .init("token", .string(paired.credential)), .init("sessions", .array([])), .init("capabilities", .array([]))]))
            await refuse(id, code: "unauthorized", message: "Paired. Approve this device in the app on this Mac, then reconnect.", close: 1008)
            return
        }
        let device: BackendRemoteDevice
        if let resumed { device = resumed } else { device = try await trust.verify(token, address: row.wire.address, peerKey: row.wire.peerPublicKey) }
        try await welcome(id, row: row, message: message, device: device)
    }
    /// The verified hello's answer, the same for a paired device and an account device.
    private func welcome(_ id: UUID, row: Connection, message: BackendRemoteClientMessage, device: BackendRemoteDevice) async throws {
        guard live[id] != nil else { return }
        live[id]?.device = device; live[id]?.platform = message["device"]["platform"].string ?? "unknown"
        // §11.1: a phone or the web on the relay gets nothing but the hello's answers until its terms are set below (a
        // session list broadcast in between would otherwise cross the relay; the welcome carries the list anyway).
        let claimedLink = (message["capabilities"].elements ?? []).contains { $0.string == Self.linkCapability }
        if row.wire.channelBinding != nil, claimedLink || Self.linkClientPlatform(message["device"]["platform"].string) { row.link.path.set(.noLink) }
        await trust.notePlatform(device.id, message["device"]["platform"].string)
        live[id]?.capabilities = Set(message["capabilities"].elements?.compactMap(\.string) ?? [])
        live[id]?.timer?.cancel(); live[id]?.timer = nil
        guard let context = try await context(id) else { return }
        var fields: [NativeRPCValue.Field] = [.init("protocol", .number(1)), .init("deviceId", .string(device.id)), .init("deviceName", .string(device.name)),
            .init("token", .null), .init("sessions", .array(context.phoneListGrant == nil ? [] : try await sessions(context))), .init("capabilities", .array(capabilities(context).map(NativeRPCValue.string))),
            .init("hostPlatform", .string("darwin")), .init("hostName", .string(self.name)), .init("appVersion", .string(appVersion)), .init("hostKind", .string("desktop"))]
        fields = Self.withMachine(fields)
        if context.phoneListGrant != nil, serveLease?.suppliers.create != nil || serveLease == nil && operations.create != nil {
            fields.append(.init("folders", .array(context.reach.folders.map(NativeRPCValue.string))))
        }
        if let link = await Self.hootWelcomeLink(context, served: features["hoot.hello"] != nil, trust: trust) { fields.append(.init("hoot", link)) } // PHONE2
        // Phones claiming link-only get dc2 welcome terms so TURN can keep control on the relay socket. Web clients
        // keep link-only terms; without a link the welcome still lists link.only so the client knows this Mac is new.
        let link = linkWanted(id, access: context.phoneAccess)
        let only = row.wire.channelBinding != nil && live[id]?.capabilities.contains(Self.linkOnlyCapability) == true
        let platform = (live[id]?.platform ?? "").lowercased()
        let prove = link && live[id]?.capabilities.contains(Self.linkKeepCapability) == true && live[id]?.capabilities.contains(Self.linkProveCapability) == true
        let relayFirst = prove || link && only && linkTurnOnRelay && ["ios", "ipados", "android"].contains { platform.hasPrefix($0) }
        // link.keep: only with a link, and only when the client claimed it.
        let keep = link && live[id]?.capabilities.contains(Self.linkKeepCapability) == true
        if let at = fields.firstIndex(where: { $0.key == "capabilities" }), link || only {
            let extra = (link ? [Self.linkCapability] : []) + (only && !relayFirst ? [Self.linkOnlyCapability] : []) + (keep ? [Self.linkKeepCapability] : []) + (prove ? [Self.linkProveCapability] : [])
            fields[at] = .init("capabilities", .array(capabilities(context).map(NativeRPCValue.string) + extra.map(NativeRPCValue.string)))
        }
        // Set the writer's terms before the welcome: dc2 phones take relay data until the Mac's marker.
        let phoneOrWeb = row.wire.channelBinding != nil && (live[id]?.capabilities.contains(Self.linkCapability) == true || Self.linkClientPlatform(live[id]?.platform))
        if link {
            live[id]?.link.clientOnly = only && !prove
            live[id]?.link.prove = prove
            live[id]?.link.relayFirst = relayFirst
            live[id]?.link.keep = keep; row.link.path.keeps = keep
            row.link.path.set(relayFirst ? .wire : .link(clientOnly: only))
        } else if phoneOrWeb {
            row.link.path.set(.noLink)
        }
        do { try await send(id, .init(.welcome, fields: fields), grant: context.phoneListGrant) }
        catch where context.phoneListGrant?.isCancelled == true {}
        if context.phoneListGrant?.isCancelled == true {
            await disconnect(id, code: 1012, reason: "This phone’s access changed.")
            return
        }
        announce()
        // 13 Nov (phone speed): the next connection's resume ticket, to a phone that claimed it on a sealed connection.
        if row.wire.channelBinding != nil, let key = row.wire.peerPublicKey, live[id]?.capabilities.contains(BackendRemoteResume.capability) == true,
           let ticket = try? await trust.issueResume(deviceID: device.id, key: key) {
            try await send(id, .init(.resumeTicket, fields: [.init("id", .string(ticket.id)), .init("key", .string(ticket.secret.base64EncodedString())),
                                                             .init("ttl", .number((ticket.ttlMs / 1000).rounded()))]))
        }
        try await sendPhoneAccess(id, deviceID: device.id)
        if link { startLink(id) }
    }
    private func enroll(_ id: UUID, _ message: BackendRemoteClientMessage) async throws {
        guard let row = live[id], row.device == nil else { throw BackendRemoteTrustFailure.denied("This connection already authenticated.") }
        // An account channel never enrolls: its only way in is its `reach:` hello.
        guard row.wire.reach == nil else { throw BackendRemoteTrustFailure.denied("This device is not allowed in.") }
        if let lease = serveLease {
            try await lease.suppliers.requireReady()
            guard let enrollment = lease.suppliers.enrollment else { await unavailable(id, "Sign-in is not switched on for this machine. Pair it with a code instead."); return }
            guard message["protocol"].number == 1, let key = row.wire.peerPublicKey else { throw NativeRPCError(code: "unauthorized", message: BackendRemoteServeEnrollment.refused) }
            let issued = try await enrollment.signIn(username: message["username"].string!, secret: message["secret"].string!, method: message["method"].string!,
                deviceName: message["device"]["name"].string!, address: row.wire.address, peerPublicKey: key)
            guard live[id]?.device == nil, live[id] != nil else { return }
            try await send(id, .init(.enrolled, fields: [.init("deviceId", .string(issued.device.id)), .init("deviceName", .string(issued.device.name)), .init("credential", .string(issued.credential))]))
            return
        }
        guard let verifier = operations.proveSystemLogin else { await unavailable(id, "Sign-in is not switched on for this machine. Pair it with a code instead."); return }
        guard message["protocol"].number == 1, let key = row.wire.peerPublicKey, await trust.enrollmentAllowed(address: row.wire.address) else {
            throw BackendRemoteTrustFailure.denied("Sign-in could not be accepted.")
        }
        let allowed = try await verifier(message["username"].string!, message["secret"].string!, message["method"].string!)
        guard allowed, live[id] != nil else { await trust.noteEnrollmentFailure(address: row.wire.address); throw BackendRemoteTrustFailure.denied("Sign-in could not be accepted.") }
        let issued = try await trust.enrollVerifiedDevice(name: message["device"]["name"].string!, address: row.wire.address, publicKey: key)
        try await send(id, .init(.enrolled, fields: [.init("deviceId", .string(issued.device.id)), .init("deviceName", .string(issued.device.name)), .init("credential", .string(issued.credential))]))
        // Credential delivery does not authenticate the socket. Ordinary hello
        // must prove the new credential and its sealed public-key binding.
    }
    private func capabilities(_ context: BackendRemoteHostContext) -> [String] {
        if screenOnly {
            guard MacReach.mayControl(kind: context.kind.rawValue, access: context.phoneAccess?.rawValue, approved: true) else { return [] }
            return ["sims", "device.access"]
        }
        guard context.phoneAccess != nil else { return context.claimedCapabilities.contains("device.access") ? ["device.access"] : [] }
        // Hoot only: the phone is offered Hoot and its access frame, nothing else.
        if context.phoneAccess == .hoot {
            var hoot: Set<String> = context.claimedCapabilities.contains("device.access") ? ["device.access"] : []
            if context.kind == .mine, let feature = features["hoot.hello"] {
                hoot.insert(feature.capability)
                hoot.formUnion(feature.additionalAdvertisedCapabilities.intersection(context.claimedCapabilities))
            }
            return BackendRemoteProtocol.advertisedCapabilities(implemented: hoot)
        }
        var enabled: Set<String> = []
        if context.claimedCapabilities.contains("device.access") { enabled.insert("device.access") }
        if context.claimedCapabilities.contains(Self.pictureCapability) { enabled.insert(Self.pictureCapability) }
        if context.claimedCapabilities.contains(Self.handoffCapability) { enabled.insert(Self.handoffCapability) }
        if serveLease?.suppliers.create != nil || serveLease == nil && operations.create != nil {
            enabled.insert("create")
            // 14 Nov phone asks: said back only to a phone that claimed them (an older phone is sent nothing new).
            if context.claimedCapabilities.contains(BackendPhoneStartText.ridCapability) { enabled.insert(BackendPhoneStartText.ridCapability) }
            if startTextDelivery != nil, context.claimedCapabilities.contains(BackendPhoneStartText.textCapability) { enabled.insert(BackendPhoneStartText.textCapability) }
        }
        if operations.close != nil { enabled.insert("close") }
        if operations.rename != nil { enabled.insert("rename") }
        var supplied: [String: Set<String>] = [:]
        for feature in features.values where feature.policy != .ownerOnly || context.kind == .mine {
            if feature.capability == "credential" { continue }
            // Usage readings and login switching run with the owner's authority: the person's own devices only.
            if ["account", "usage"].contains(feature.capability), context.kind != .mine { continue }
            if feature.capability == "logins", context.kind != .mine { continue }
            // hostwindows describes this host's implemented verbs. The current
            // window permission is checked at dispatch, not advertisement.
            if feature.capability == "hostwindows" || feature.policy != .windowGrant || context.reach.drivesWindows {
                supplied[feature.capability, default: []].formUnion(feature.messageTypes)
                enabled.formUnion(feature.additionalAdvertisedCapabilities.intersection(context.claimedCapabilities))
            }
        }
        for (capability, types) in supplied {
            if let required = Self.requiredFeatureMessages[capability], required.isSubset(of: types) { enabled.insert(capability) }
        }
        return BackendRemoteProtocol.advertisedCapabilities(implemented: enabled)
    }
    private func context(_ id: UUID) async throws -> BackendRemoteHostContext? {
        guard let row = live[id], let device = row.device else { return nil }
        guard await trust.isApproved(device.id) else { await disconnect(id, code: 1008, reason: "This device is no longer approved."); return nil }
        let (access, listGrant) = await trust.phoneListAccess(device.id)
        let sessionRows = sessionSource
        let hidden: @Sendable (String) -> Bool
        if let supplied = serveLease?.suppliers.isHidden { hidden = supplied }
        else { hidden = { @Sendable (id: String) -> Bool in BackendRemoteServeSessionHidden.shared.contains(id) } }
        // host-core.ts hides by register + desk-Hoot identity, never by origin:
        // sessions Hoot or a routine started for the person stay ordinary work.
        // 14 Nov (phones ask 1): the Mac's own New session default folder, last, so the first shared project stays first
        // for an older phone. `reach` uses `offered` only for the person's own device; a guest's folders are its grants.
        // With nothing else offered, home stays first, as `reach` gave it before.
        let rawOffered = await state.getProjects().compactMap { $0["path"].string } + sessionRows.filter { !hidden($0.id) }.map(\.cwd)
        var offered = BackendRemoteServeSessionPolicy.offeredFolders(rawOffered, sessions: sessionRows, hidden: hidden)
        if let folder = defaultStartFolder?(), folder.hasPrefix("/") { offered = (offered.isEmpty ? [home] : offered) + [folder] }
        let reach = await trust.reach(device.id, offered: offered, home: home)
        let effective: BackendRemoteDeviceReach
        if let lease = serveLease {
            let drives = try await lease.suppliers.drivesWindows(device.id)
            effective = .init(kind: reach.kind, unrestricted: reach.unrestricted, folders: reach.folders, accounts: reach.accounts, drivesWindows: drives)
        } else { effective = reach }
        return .init(connectionID: id, deviceID: device.id, kind: reach.kind, address: row.wire.address,
            peerPublicKey: row.wire.peerPublicKey, claimedCapabilities: row.capabilities, reach: effective,
            phoneAccess: access, phoneListGrant: listGrant, channelBinding: row.wire.channelBinding)
    }
    /// #192: a session's output is checked once per connection, then again only after grants,
    /// folders, sessions or phone access change, or a few seconds on; never per output piece.
    private func outputGrant(_ session: String, connectionID: UUID, recheck: Bool) async throws -> BackendMCPCancellation? {
        let now = clock(), epoch = outputCheckEpoch
        if !recheck, let checked = live[connectionID]?.outputChecked[session], !checked.grant.isCancelled,
           now - checked.at < Self.outputRecheckMS,
           !(serveLease.map { $0.suppliers.isHidden(session) } ?? BackendRemoteServeSessionHidden.shared.contains(session)) {
            return checked.grant
        }
        guard let context = try await context(connectionID), context.phoneAccess?.permits("attach") == true,
              let grant = context.phoneListGrant, !grant.isCancelled,
              try await visible(session, context: context), !grant.isCancelled else {
            live[connectionID]?.outputChecked[session] = nil; return nil
        }
        // A change that landed during the check is not overwritten by its older answer.
        if epoch == outputCheckEpoch { live[connectionID]?.outputChecked[session] = (now, grant) }
        return grant
    }
    static let outputRecheckMS: Double = 5_000
    private func forgetOutputChecks(device: String? = nil) {
        outputCheckEpoch &+= 1
        for id in Array(live.keys) where device == nil || live[id]?.device?.id == device { live[id]?.outputChecked.removeAll() }
    }
    private func visible(_ sessionID: String, context: BackendRemoteHostContext) async throws -> Bool {
        if let lease = serveLease {
            guard let session = sessionSource.first(where: { $0.id == sessionID }), !lease.suppliers.isHidden(session.id) else { return false }
            return await lease.suppliers.sessionVisible(context.deviceID, sessionID)
        }
        guard let meta = sessionSource.first(where: { $0.id == sessionID }), !BackendRemoteServeSessionHidden.shared.contains(sessionID),
              !privateRoots.contains(where: { BackendRemoteTrustStore.within($0, meta.cwd) }),
              await trust.sessionShared(context.deviceID, session: sessionID) else { return false }
        return await trust.canReachFolder(context.deviceID, folder: meta.cwd)
    }
    private func sessions(_ context: BackendRemoteHostContext) async throws -> [NativeRPCValue] {
        var result: [NativeRPCValue] = []
        let seen = await ledgerSeen()
        let names = await explicitSessionNames()
        for session in sessionSource where try await visible(session.id, context: context) {
            let row = sessionValue(session, seen: seen[session.id], given: names[session.id])
            // 14 Nov (`start.rid`): the rid of this device's own start, as its row's `rid`, for a phone that claimed it.
            result.append(startRid(session.id, context: context).map { row.setting("rid", .string($0)) } ?? row)
        }
        return result
    }
    /// When each remembered session last really did something, as its ledger kept it across app restarts
    /// (`activityAt`, 1 Nov). Not `lastSeenAt`: every app start re-notes the helper's sessions with the start time.
    /// Review install-24 S6: the transcript reads (up to 512 KB each) run off this actor, so a phone's first ask with
    /// many remembered sessions never holds up every other device's messages. One read at a time: a reply that asks
    /// while one runs waits for it and uses what it found, so each session's record is still read once per run.
    func ledgerSeen() async -> [String: Double] {
        guard let entries = try? await state.ledgerEntries() else { return [:] }
        if let reading = recordedReading { keepRecorded(await reading.value) }
        if let reader = recordedActivity {
            let unread = entries.filter { $0.saved[NativeOpenSessionLedger.activityKey].number == nil && recordedTried[$0.id] == nil }
                .map { ($0.id, $0.saved) }
            if !unread.isEmpty {
                let reading = Task.detached(priority: .utility) { unread.map { RecordedRead(id: $0.0, at: reader($0.1)) } }
                recordedReading = reading
                keepRecorded(await reading.value)
                if recordedReading == reading { recordedReading = nil }
            }
        }
        var seen: [String: Double] = [:]
        for entry in entries {
            if let at = entry.saved[NativeOpenSessionLedger.activityKey].number { seen[entry.id] = at }
            else if let found = recordedTried[entry.id] ?? nil { seen[entry.id] = found }
        }
        return seen
    }
    private struct RecordedRead: Sendable { let id: String; let at: Double? }
    private func keepRecorded(_ reads: [RecordedRead]) {
        for read in reads where recordedTried[read.id] == nil {
            recordedTried[read.id] = .some(read.at)
            if let at = read.at { manager.noteActivity(read.id, at: at) } // kept in the ledger from now on
        }
    }
    /// The phone's Overview "Recent" (`WireCodec.lastActivity`): `BackendSessionActivity` says what counts. Never
    /// the moment the row is written, a refresh, a snapshot or a phone opening the session.
    static func lastActivityAt(_ meta: BackendSessionMeta, live: Double?, seen: Double?) -> Double {
        BackendSessionActivity.lastActivityAt(createdAt: meta.createdAt, live: live, kept: seen)
    }
    private func statusFields(_ session: String, _ value: BackendSessionStatus) -> [NativeRPCValue.Field] {
        var fields: [NativeRPCValue.Field] = [.init("id", .string(session)), .init("status", .string(value.rawValue))]
        if let at = manager.lastActivity(session) { fields.append(.init("lastActivityAt", .number(at))) }
        return fields
    }
    /// A snapshot's history as `output` frames flagged `replay`.
    /// `deflate` (13 Nov, a phone that claimed `history.z`): each piece that packs well goes as one `output` with `z`
    /// (raw DEFLATE, base64) and an empty `data`; a piece that does not stays plain text, as before.
    static func historyFrames(_ session: String, _ text: String, deflate: Bool = false) throws -> [BackendRemoteServerMessage] {
        let plain: (String) throws -> [BackendRemoteServerMessage] = { part in
            try BackendRemoteProtocol.chunkOutput(part).map {
                try .init(.output, fields: [.init("id", .string(session)), .init("data", .string($0)), .init("replay", .bool(true))])
            }
        }
        guard deflate else { return try plain(text) }
        var frames: [BackendRemoteServerMessage] = []
        for piece in BackendRemoteProtocol.historyPieces(text) {
            if let packed = piece.packed {
                frames.append(try .init(.output, fields: [.init("id", .string(session)), .init("data", .string("")),
                                                          .init("z", .string(packed.base64EncodedString())), .init("replay", .bool(true))]))
            } else {
                frames += try plain(piece.raw)
            }
        }
        return frames
    }
    /// `title` in the saved launch is written by rename, unlike the generated metadata title.
    /// Read the app's ledger, not a new field from the running (possibly older) session host.
    private func explicitSessionNames() async -> [String: String] {
        do {
            return Dictionary(try await state.ledgerEntries().compactMap { entry in
                entry.saved["title"].string.map { (entry.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
        } catch {
            BackendRemoteRelayClient.note("Session rename history could not be read; keeping the supplied names unchanged.")
            return Dictionary(sessionSource.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        }
    }
    static func shownSessionTitle(_ meta: BackendSessionMeta, given: String?) -> String {
        SessionNames.shown(given: SessionNames.given(meta.id) ?? given, own: meta.title, rail: "", folder: meta.cwd)
    }
    private func sessionValue(_ meta: BackendSessionMeta, seen: Double? = nil, given: String? = nil) -> NativeRPCValue {
        // The status the session's own events last gave, never a full snapshot of it (that carries its whole raw
        // history: megabytes per session, for every list sent to a phone).
        let state = meta.exitCode == nil ? accepted[meta.id] ?? status[meta.id] ?? manager.knownStatus(meta.id) ?? manager.screen(meta.id).map { BackendSessionClassifier.classify(viewport: $0) } ?? .idle : .exited
        let row = NativeRPCValue.object([.init("id", .string(meta.id)), .init("title", .string(Self.shownSessionTitle(meta, given: given))), .init("cwd", .string(meta.cwd)), .init("provider", .string(meta.provider)),
            .init("status", .string(state.rawValue)), .init("exitCode", meta.exitCode.map { .number(Double($0)) } ?? .null),
            .init("lastActivityAt", .number(Self.lastActivityAt(meta, live: manager.lastActivity(meta.id), seen: seen)))])
        // Additive: a phone that knows chats lists this one with them; an older phone ignores the field.
        return Self.withTab(meta.chat == true ? row.setting("chat", .bool(true)) : row, meta)
    }
    /// The id join (15 Nov, live use): a session with a saved tab says it as `tab`, the very id its Cloud row has
    /// (`BackendCloudChats.cloudID`), so phones and the web see ONE session, not a live row beside its Cloud row.
    /// Without a saved tab the field is left out (its Cloud id is its own `id`). Added last: the rest is unchanged.
    static func withTab(_ row: NativeRPCValue, _ meta: BackendSessionMeta) -> NativeRPCValue {
        BackendCloudChats.liveTab(meta).map { row.setting("tab", .string($0)) } ?? row
    }
    /// The live list's header (`sessions` and `welcome`): this Mac's `machine`, the id the Cloud's session rows name it
    /// by, while it is signed in; left out otherwise.
    static func withMachine(_ fields: [NativeRPCValue.Field]) -> [NativeRPCValue.Field] {
        guard let ref = BackendCloudChatsMachine.shared.current else { return fields }
        return fields + [.init("machine", .string(ref))]
    }
    /// Sessions in the Cloud (15 Nov, step 1): every session this Mac lists, with the SAME status and last-real-use time
    /// its phones get (`sessionValue`, `ledgerSeen`), for this Mac's own list in the Cloud (`BackendCloudChats`). The
    /// account's own list, so no device filter applies; sessions the app hides from every list stay out. Read only.
    public func cloudListed() async -> [BackendCloudChatsListedSession] {
        let seen = await ledgerSeen()
        let names = await explicitSessionNames()
        return sessionSource.filter { !BackendRemoteServeSessionHidden.shared.contains($0.id) }.map { meta in
            let row = sessionValue(meta, seen: seen[meta.id], given: names[meta.id])
            var shown = meta
            shown.title = Self.shownSessionTitle(meta, given: names[meta.id])
            return BackendCloudChatsListedSession(meta: shown, status: row["status"].string ?? "idle",
                                                  lastUsedAt: row["lastActivityAt"].number ?? meta.createdAt)
        }
    }
    /// Earlier chats (15 Nov): the names the app still keeps for its sessions, by every conversation each one had, so a
    /// past history is named as the side panel named it. Read only.
    public func cloudKnownNames() async -> [String: String] {
        let entries: [NativeOpenSessionLedger.Entry]
        do { entries = try await state.ledgerEntries() }
        catch {
            BackendRemoteRelayClient.note("Saved session names could not be read; keeping the archive's supplied names unchanged.")
            return [:]
        }
        var names: [String: String] = [:]
        let source = sessionSource
        let byID = Dictionary(source.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries {
            let given = entry.saved["title"].string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            guard let title = byID[entry.id].map({ Self.shownSessionTitle($0, given: given) }) ?? SessionNames.given(entry.id) ?? given else { continue }
            let ids = [entry.saved["agentSessionId"].string].compactMap { $0 }
                + (entry.saved[NativeOpenSessionLedger.knownConversationsKey].elements ?? []).compactMap(\.string)
            for id in ids where names[id] == nil { names[id] = title }
        }
        for meta in source {
            if let conversation = meta.agentSessionId, names[conversation] == nil {
                names[conversation] = Self.shownSessionTitle(meta, given: nil)
            }
        }
        return names
    }
    /// Test seam: the status a phone's session list shows for this session now.
    func listedStatusForTesting(_ id: String) -> String? {
        manager.list().first(where: { $0.id == id }).flatMap { sessionValue($0)["status"].string }
    }
    public func noteSessionEvent(_ event: BackendSessionEvent) async {
        if serveLease != nil {
            // The queue-owned sequenced path is the only terminal fanout.
            // Lifecycle waits for it before pruning exit/removal grants; output and
            // status never wait for a phone to catch up (#425).
            switch event {
            case .exit, .removed: await waitForPTYBoundary()
            case .data, .status: break
            }
            return
        }
        if case .status(let session, let current) = event {
            if accepted[session] != nil { return }
            status[session] = current
        }
        if case .exit(let session, _) = event { accepted[session] = nil }
        if case .removed(let session, _) = event { accepted[session] = nil }
        for id in Array(live.keys) { await deliverSessionEvent(event, connectionID: id) }
        if case .exit = event { try? await broadcastSessions() }
        if case .removed = event { try? await broadcastSessions() }
    }
    public func sessionsChanged() async { forgetOutputChecks(); try? await broadcastSessions() }
    public func refreshGrants() async {
        forgetOutputChecks()
        await linkRefreshLogins()
        for id in Array(live.keys) {
            guard let context = try? await context(id) else { continue }
            if context.phoneAccess?.permits("attach") != true { await detachTerminalSessions(id) }
            for session in live[id]?.attached ?? [] where (try? await visible(session, context: context)) != true {
                live[id]?.attached.remove(session)
                // It may be opening right now: its not-ready mark would hold every session's end on the Mac.
                live[id]?.attachmentBoundaries[session] = nil; live[id]?.pendingAttachmentEvents[session] = nil
                signalPTYWaiters()
                try? await send(id, .init(.detached, fields: [.init("id", .string(session))]))
            }
            if context.phoneListGrant != nil {
                try? await sendSessions(id, context: context)
                if serveLease?.suppliers.create != nil || serveLease == nil && operations.create != nil { try? await sendFolders(id, context: context) }
            }
        }
        announce()
    }
    // MARK: 14 Nov (phones ask 4): task lists sent again when tasks change

    private var tasksPush: Task<Void, Never>?
    private var tasksFirstChange: Double?
    private var tasksLastChange: Double = 0
    private func noteTaskRead(_ id: UUID, _ message: BackendRemoteClientMessage) {
        guard var row = live[id] else { return }
        let key = (message["path"].string ?? "") + "\u{0}" + (message["scope"].string ?? "")
        if row.taskReads[key] == nil, row.taskReads.count >= 16, let oldest = row.taskReads.keys.sorted().first { row.taskReads[oldest] = nil }
        row.taskReads[key] = BackendRemoteClientMessage(message.value.removing("rid"))
        live[id] = row
    }
    /// When the resend goes: a quarter second after the LAST change, and never later than two seconds after the first
    /// change it waits for (host clock, ms).
    static func tasksPushDue(firstChange: Double, lastChange: Double) -> Double { min(lastChange + 250, firstChange + 2000) }
    /// The app's `tasks:changed`. Once quiet (`tasksPushDue`), every connection that read a Tasks list is sent that list
    /// again as an unasked `panel.rows` (no rid: the frame the phones already store and redraw when it arrives, iOS
    /// `HostLink` `.panelRows` → `tasksAnswers[path]`, Android `HostLink` panel rows). Each is read again through the same
    /// checks as the phone's own read (session host ready, access level, policy, folder), as that device now; a read
    /// that is refused or fails is dropped silently. A connection that never read Tasks is sent nothing.
    public func tasksChanged() {
        let now = clock()
        tasksLastChange = now
        if tasksFirstChange == nil { tasksFirstChange = now }
        guard tasksPush == nil else { return }
        tasksPush = Task { [weak self] in await self?.waitForQuietTasks() }
    }
    private func waitForQuietTasks() async {
        while let first = tasksFirstChange {
            let wait = Self.tasksPushDue(firstChange: first, lastChange: tasksLastChange) - clock()
            if wait <= 0 { break }
            do { try await sleep(max(1, Int(wait.rounded(.up)))) } catch { break }
        }
        await pushTaskLists()
    }
    /// Returns how many lists were sent (tests).
    @discardableResult
    func pushTaskLists() async -> Int {
        tasksPush = nil; tasksFirstChange = nil
        return await pushRememberedReads(panel: "tasks") { $0.taskReads.values.map { $0 } }
    }
    // 14 Nov phone link (Asad: "it's doing too much of re-connecting ... takes half a minute"): every message to a phone
    // rides ONE ordered control channel with no limit of its own, and the phone ends the link when its heartbeat's pong
    // is more than 10 s late (iOS LiveTransport.beat, every 25 s). Over TURN a busy session's unasked lists queued up in
    // front of the pong and the keystrokes' echo. An unasked list now goes only to a phone whose link has settled and
    // whose control channel is nearly empty, never twice the same, and one held back goes later instead.
    /// A link that opened less than this long ago is still taking its opening answers (host clock, ms).
    static let pushSettleMs: Double = 5_000
    /// More than this many bytes waiting on a connection's control channel: the phone is still taking earlier frames.
    static let pushMostQueued: UInt64 = 32 * 1024
    /// A list held back is tried again this much later (ms).
    static let pushRetryMs = 2_000
    /// Whether an unasked list may go to this connection now: no link (a plain socket), or a link open for
    /// `pushSettleMs` whose control channel holds at most `pushMostQueued` bytes.
    static func pushMayGo(link: BackendRemoteLinkState, now: Double) -> Bool {
        guard link.token != nil else { return true }
        if link.prove, !link.path.hasMoved { return true }
        if link.open, link.keptOnRelay { return true }
        guard link.open, link.path.hasMoved, now - link.openedAt >= pushSettleMs else { return false }
        // What waits in the link's outbox counts as well as the channel's own queue (the outbox keeps that one low).
        return (link.connection?.queued(.control) ?? 0) + UInt64(link.path.outboxWaitingBytes) <= pushMostQueued
    }
    private var pushRetry: [String: Task<Void, Never>] = [:]
    /// Sends each remembered read of `panel` again through the panels feature, as that device now (see `tasksChanged`).
    private func pushRememberedReads(panel: String, _ reads: (Connection) -> [BackendRemoteClientMessage]) async -> Int {
        guard let feature = features["panel.read"] else { return 0 }
        // As the normal read: the session host's suppliers must be ready (`dispatch`'s requireReady).
        if let lease = serveLease, (try? await lease.suppliers.requireReady()) == nil { return 0 }
        var sent = 0, heldBack = false
        for (id, row) in live where !reads(row).isEmpty {
            guard Self.pushMayGo(link: row.link, now: clock()) else { heldBack = true; continue }
            guard let context = try? await context(id), feature.policy != .ownerOnly || context.kind == .mine,
                  feature.policy != .windowGrant || context.reach.drivesWindows,
                  (try? await trust.requirePhoneAccess(context.deviceID, message: "panel.read", panel: panel)) != nil else { continue }
            for message in reads(row) {
                guard let answers = try? await feature.handle(message, context) else { continue }
                for answer in answers where answer.kind == .panelRows && answer.value["rid"] == .missing {
                    let key = panel + "\u{0}" + (message["path"].string ?? "") + "\u{0}" + (message["scope"].string ?? "")
                    let print = (try? BackendRemoteProtocol.serialize(answer))?.hashValue
                    if let print, live[id]?.pushedLists[key] == print { continue } // the list the phone already has
                    if (try? await send(id, answer)) != nil {
                        sent += 1
                        if let print { live[id]?.pushedLists[key] = print }
                    }
                }
            }
        }
        if heldBack, pushRetry[panel] == nil {
            pushRetry[panel] = Task { [weak self] in
                try? await self?.sleep(Self.pushRetryMs)
                await self?.retryPush(panel)
            }
        }
        return sent
    }
    private func retryPush(_ panel: String) async {
        pushRetry[panel] = nil
        if panel == "agents" { agentsChanged() } else { tasksChanged() }
    }

    /// The Mac's own New session default folder as this host offers it (`defaultFolder`), for the phone panel door.
    public func offeredDefaultFolder() -> String? { defaultStartFolder?() }

    // MARK: 14 Nov (phones fault 2): Agents lists sent again when a session's state changes

    private var agentsPush: Task<Void, Never>?
    private var agentsFirstChange: Double?
    private var agentsLastChange: Double = 0
    private func noteAgentRead(_ id: UUID, _ message: BackendRemoteClientMessage) {
        guard var row = live[id] else { return }
        let view = message["scope"].string ?? ""
        guard !view.hasPrefix("agent:") else { return }
        if row.agentReads[view] == nil, row.agentReads.count >= 4, let oldest = row.agentReads.keys.sorted().first { row.agentReads[oldest] = nil }
        row.agentReads[view] = BackendRemoteClientMessage(message.value.removing("rid"))
        live[id] = row
    }
    /// A session's state changed (the app's `agents-watch:changed`, or the session list this host sends). Once quiet
    /// (the same `tasksPushDue`), every connection that read an Agents list is sent it again as an unasked `panel.rows`
    /// (no rid; iOS `HostLink` `.panelRows` → `panels[.agents]`, Android the panel's answer), read again through the
    /// same provider, checks and live-state rule as its own read (`seesThisMacsLiveAgents`). Nothing for any other.
    public func agentsChanged() {
        guard live.values.contains(where: { !$0.agentReads.isEmpty }) else { return }
        let now = clock()
        agentsLastChange = now
        if agentsFirstChange == nil { agentsFirstChange = now }
        guard agentsPush == nil else { return }
        agentsPush = Task { [weak self] in await self?.waitForQuietAgents() }
    }
    private func waitForQuietAgents() async {
        while let first = agentsFirstChange {
            let wait = Self.tasksPushDue(firstChange: first, lastChange: agentsLastChange) - clock()
            if wait <= 0 { break }
            do { try await sleep(max(1, Int(wait.rounded(.up)))) } catch { break }
        }
        await pushAgentLists()
    }
    /// Returns how many lists were sent (tests).
    @discardableResult
    func pushAgentLists() async -> Int {
        agentsPush = nil; agentsFirstChange = nil
        return await pushRememberedReads(panel: "agents") { $0.agentReads.values.map { $0 } }
    }

    private func broadcastSessions() async throws {
        agentsChanged()
        for id in Array(live.keys) {
            guard let context = try await context(id), let grant = context.phoneListGrant else { continue }
            if grant.isCancelled { continue }
            do { try await sendSessions(id, context: context) }
            catch where grant.isCancelled { continue }
        }
    }
    private func sendSessions(_ id: UUID, context: BackendRemoteHostContext) async throws {
        guard let grant = context.phoneListGrant, !grant.isCancelled else {
            throw NativeRPCError(code: "unauthorized", message: "This device’s access does not permit session lists.")
        }
        try await send(id, .init(.sessions, fields: Self.withMachine([.init("sessions", .array(try await sessions(context)))])), grant: grant)
    }
    private func sendFolders(_ id: UUID, context: BackendRemoteHostContext) async throws {
        guard let grant = context.phoneListGrant, !grant.isCancelled else { return }
        try await send(id, .init(.folders, fields: [.init("folders", .array(context.reach.folders.map(NativeRPCValue.string)))]), grant: grant)
    }
    private func send(_ id: UUID, _ message: BackendRemoteServerMessage, grant: BackendMCPCancellation? = nil) async throws {
        guard let row = live[id] else { throw NativeRPCError(code: "unavailable", message: "The remote connection is closed.") }
        if (message.kind == .sessions || message.kind == .folders), grant == nil {
            throw NativeRPCError(code: "unauthorized", message: "This device’s access does not permit session or folder lists.")
        }
        var message = message
        if message.kind == .created, let sessionID = message.value["session"]["id"].string,
           let meta = sessionSource.first(where: { $0.id == sessionID }) {
            let names = await explicitSessionNames()
            message = try .init(.created, fields: message.value.setting("session", message.value["session"].setting("title",
                .string(Self.shownSessionTitle(meta, given: names[sessionID])))).fields?.filter { $0.key != "t" } ?? [])
        }
        let stamped = Self.stamped(message, to: id), text = try BackendRemoteProtocol.serialize(stamped)
        // A refusal without a rid goes out only after every frame before its own has been answered (29 Oct): a phone
        // matches it to its oldest waiting read, so it never overtakes an earlier read's answer.
        if stamped.kind == .error, stamped.value["rid"] == .missing, let ticket = Self.ticket, ticket.connection == id,
           ticket.number > row.pipeline.settled {
            live[id]?.pipeline.held[ticket.number, default: []].append(text)
            return
        }
        try await row.writer.send(text, grant: grant)
    }
    /// 19 Nov free plan (Decker, 20 Nov: "when the plan becomes free (a lapse), close any open browser or screen stream
    /// at the next plan read"): every connection that was served a paid kind ends whole, which ends its browser, screen
    /// and tunnel streams the way any closed connection does (the features' connection-closed hooks). The device stays
    /// approved and reconnects at once; its sessions carry on and paid kinds are refused from then on. Returns how many.
    @discardableResult
    public func freePlanBegan() async -> Int {
        let ids = live.filter { $0.value.usedPaid }.map(\.key)
        if !ids.isEmpty { BackendRemoteRelayClient.note("free plan: \(ids.count) connection(s) with paid streams closed") }
        for id in ids { await disconnect(id, code: 1001, reason: BackendRemoteFreePlan.words) }
        return ids.count
    }
    /// The free plan's one refusal (`BackendRemoteFreePlan.refusal`), with the request's rid. Its frame is fixed and
    /// valid; should it ever fail to build, the device still gets a refusal it knows, never silence.
    private func refuseFreePlan(_ id: UUID) async {
        guard let frame = try? BackendRemoteFreePlan.refusal() else {
            BackendRemoteRelayClient.note("free plan: the refusal frame could not be built; sent the plain refusal")
            await refuse(id, code: BackendRemoteFreePlan.code, message: BackendRemoteFreePlan.words)
            return
        }
        // Like every refusal here: a connection that closed meanwhile has no one left to tell.
        try? await send(id, frame)
    }
    private func unknown(_ id: UUID, _ session: String) async { await refuse(id, code: "unknown-session", message: BackendRemoteServeSessionPolicy.noSuchSession(session)) }
    private func unavailable(_ id: UUID, _ message: String) async { await refuse(id, code: "unavailable", message: message) }
    private func refuse(_ id: UUID, code: String, message: String, close: Int? = nil) async {
        if let close {
            // The connection ends with it: said at once, never held for earlier frames (29 Oct).
            if let writer = live[id]?.writer, let error = try? BackendRemoteServerMessage.error(code: code, message: message),
               let text = try? BackendRemoteProtocol.serialize(Self.stamped(error, to: id)) { try? await writer.send(text) }
            await disconnect(id, code: close, reason: message)
            return
        }
        try? await send(id, .error(code: code, message: message))
    }
    func disconnect(_ id: UUID, code: Int, reason: String) async {
        await finishConnection(id, closeWire: (code, reason))
    }
    private func finishConnection(_ id: UUID, closeWire: (Int, String)?) async {
        guard let row = live.removeValue(forKey: id) else { return }
        // A first message whose start was never answered on it is dropped (the phone keeps its text, PHONES-NEXT-12c).
        for session in startDeliveriesWaiting.removeValue(forKey: id) ?? [] { startDeliveryJobs[session] = nil }
        signalPTYWaiters()
        // Reads still running for it stop (29 Oct, Reviewer): nobody is left to answer.
        for read in row.pipeline.reads.values { read.cancel() }
        row.pipeline.alone?.cancel()
        row.pipeline.input?.cancel()
        row.pipeline.terminal?.cancel()
        row.pipeline.link?.cancel()
        for side in row.pipeline.side.values { side.cancel() }
        row.timer?.cancel(); await row.writer.close()
        linkClosed(row)
        // Remove first: transport close may synchronously notify closed again.
        for callback in Array(connectionClosedHandlers.values) { await callback(id) }
        if let device = row.device, !live.values.contains(where: { $0.device?.id == device.id }) {
            await deviceDisconnected?(device.id); await serveLease?.hooks.lastDeviceDisconnected(device.id)
        }
        if let closeWire { await row.wire.close(closeWire.0, closeWire.1) }
        announce()
    }
    /// The size a connection asked for a session it is attached to (attach, take, resize), and when (27 Oct).
    private func claim(_ connection: UUID, _ session: String, _ size: BackendTerminalSize) {
        claims &+= 1
        live[connection]?.viewSizes[session] = size; live[connection]?.claimOrder[session] = claims
    }
    /// Every device still attached to the session, with its size, to the session's owner logic (27 Oct). `joining`:
    /// a connection whose attach is under way, not yet in `attached`. `user`: the connection whose device just chose
    /// the session (28 Oct); `keep`: only if nobody chose it since. True when the program was given a new size.
    @discardableResult
    private func pushViewerSizes(_ session: String, joining: UUID? = nil, user: UUID? = nil, keep: Bool = false) throws -> Bool {
        var asked: [(order: UInt64, claim: BackendTerminalViewers.Claim)] = []
        for (connection, row) in live where row.attached.contains(session) || connection == joining {
            if let size = row.viewSizes[session], let device = row.device {
                asked.append((row.claimOrder[session] ?? 0, .init(viewer: device.id, size: size, name: device.name, platform: row.platform)))
            }
        }
        let chooser = user.flatMap { live[$0]?.device?.id }
        guard !asked.isEmpty || sizedSessions.contains(session) else { return false }
        if asked.isEmpty { sizedSessions.remove(session) } else { sizedSessions.insert(session) }
        let ordered = asked.sorted { $0.order < $1.order }.map(\.claim)
        if let ptySource { return try ptySource.setViewerSizes(session, ordered, user: chooser, keep: keep) }
        return try manager.setViewerSizes(session, ordered, user: chooser, keep: keep)
    }
    /// The session's owner logic says when a size or owner changes (this Mac choosing it included); every attached
    /// device that follows `size` frames is told.
    private func watchSizes() {
        guard sizeWatch == nil else { return }
        let source: any BackendRemoteServePTYSource = ptySource ?? (manager as any BackendRemoteServePTYSource)
        sizeWatch = source.observeSizes { [weak self] session in
            Task { await self?.sizesChanged(session) }
        }
    }
    private func sizesChanged(_ session: String) async {
        for id in Array(live.keys) where live[id]?.attached.contains(session) == true { try? await sendSize(id, session) }
    }
    /// `size {id, cols, rows, owner, name}` to a device that follows them, when it changed for that device. Owner:
    /// "you" (this device has it: an ordinary terminal at its own size), "mac" (this Mac has it), "phone" (another
    /// device has it), "none" (this Mac has it and has not said a size: an older phone sends `resize` to take it).
    /// `name`: how the owner is called on the other devices' panels ("Open on Asad's Mac mini"); `viewer`: the
    /// device being told; `hostName`: this Mac's name.
    static func sizeFields(_ session: String, state: BackendTerminalViewers?, viewer: String, hostName: String) -> [NativeRPCValue.Field] {
        let owner: String, name: String
        switch state?.owner ?? .mac {
        case .mac: owner = state?.applied == nil && state?.mac == nil ? "none" : "mac"; name = hostName
        case .viewer(let device): owner = device == viewer ? "you" : "phone"; name = state?.ownerName ?? ""
        }
        let size = state?.applied ?? state?.wanted
        return [.init("id", .string(session)),
                .init("cols", size.map { .number(Double($0.cols)) } ?? .null), .init("rows", size.map { .number(Double($0.rows)) } ?? .null),
                .init("owner", .string(owner)), .init("name", .string(name))]
    }
    private func sendSize(_ id: UUID, _ session: String, grant existingGrant: BackendMCPCancellation? = nil) async throws {
        guard let row = live[id], !row.capabilities.isDisjoint(with: [Self.pictureCapability, Self.handoffCapability]) else { return }
        let grant: BackendMCPCancellation?
        if let existingGrant { grant = existingGrant }
        else { grant = try await outputGrant(session, connectionID: id, recheck: false) }
        guard let grant, !grant.isCancelled else { return }
        let fields = Self.sizeFields(session, state: (ptySource ?? (manager as any BackendRemoteServePTYSource)).viewerSizes(session),
                                     viewer: row.device?.id ?? id.uuidString, hostName: name)
        let frame = NativeRPCValue.object(fields)
        guard live[id]?.sentSize[session] != frame else { return }
        live[id]?.sentSize[session] = frame
        try await send(id, .init(.terminalSize, fields: fields), grant: grant)
    }
    private func announce() {
        // Attachments change only where this is said (attach, detach, a closed connection, access taken away):
        // a viewer that left stops holding its session to its size.
        for id in Array(live.keys) {
            for session in live[id]?.viewSizes.keys.filter({ live[id]?.attached.contains($0) != true }) ?? [] {
                live[id]?.viewSizes[session] = nil; live[id]?.claimOrder[session] = nil
            }
            for session in live[id]?.sentSize.keys.filter({ live[id]?.attached.contains($0) != true }) ?? [] { live[id]?.sentSize[session] = nil }
        }
        for session in sizedSessions { _ = try? pushViewerSizes(session) }
        onConnections?(connections())
        if let hooks = serveLease?.hooks { Task { await hooks.connectionsChanged() } }
    }
    /// PHONE2: the welcome's Hoot link (remote/server.ts welcome `copilot`). The phone draws its Hoot tab,
    /// and says `copilot.hello`, only when the welcome carries this object (CopilotWire.copilotConnection);
    /// without it a phone with full control never showed Hoot. Written only where Hoot is served here and
    /// only for an approved device of the owner's own, as the TS desktop did; the grant follows phone access.
    static func hootWelcomeLink(_ context: BackendRemoteHostContext, served: Bool, trust: BackendRemoteTrustStore) async -> NativeRPCValue? {
        guard served, context.kind == .mine, await BackendCopilotRemoteAccess(trust: trust).linked(context.deviceID) else { return nil }
        let level = context.phoneAccess
        return .object([.init("linked", .bool(true)), .init("open", .bool(false)),
            .init("grant", .object([.init("read", .bool(level != nil)), .init("act", .bool(level != nil && level != .look)),
                .init("alter", .bool(level == .full))]))])
    }
    /// PHONE2: how recently a phone must have typed into the session for its links to go to it.
    public static let linkActiveWindowMilliseconds: Double = 30 * 60 * 1000
    /**
     * PHONE2: a link a session asked to open goes to the phone he is driving that session from.
     *
     * The phone is "where he is" when it is attached to the session, claimed `link.open` in its
     * hello (older phones never did, so they are never sent the frame and the Mac browser opens
     * it as before), may still type into that session, and typed into it more recently than
     * anyone touched this Mac (`macLastInput`, ms on the host clock; nil when unknown) and within
     * the last half hour. Returns the phone's name when the frame went out, nil otherwise.
     */
    public func openLinkOnPhone(_ url: String, sessionID: String, macLastInput: Double?) async -> String? {
        let rows = live.compactMap { id, row -> LinkCandidate? in
            row.device == nil ? nil : LinkCandidate(id: id, claims: row.capabilities, attached: row.attached, typed: row.lastInput[sessionID])
        }
        for id in Self.linkTargets(rows, sessionID: sessionID, now: clock(), macLastInput: macLastInput) {
            guard let context = try? await context(id), (try? await visible(sessionID, context: context)) == true,
                  (try? await trust.requirePhoneAccess(context.deviceID, message: "input")) != nil,
                  let frame = try? BackendRemoteServerMessage(.linkOpen, fields: [.init("url", .string(url)), .init("session", .string(sessionID))]),
                  (try? await sendToConnection(id, message: frame)) != nil else { continue }
            return live[id]?.device?.name ?? "your phone"
        }
        return nil
    }
    /// PHONE2: one authenticated connection, as the link routing reads it.
    struct LinkCandidate: Sendable { let id: UUID; let claims: Set<String>; let attached: Set<String>; let typed: Double? }
    /// PHONE2: which connections may open a session's link, most recently typing first.
    static func linkTargets(_ rows: [LinkCandidate], sessionID: String, now: Double, macLastInput: Double?) -> [UUID] {
        rows.compactMap { row -> (UUID, Double)? in
            guard row.claims.contains("link.open"), row.attached.contains(sessionID), let typed = row.typed,
                  now - typed <= linkActiveWindowMilliseconds, macLastInput.map({ typed > $0 }) ?? true else { return nil }
            return (row.id, typed)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }
    private static let baseline: Set<String> = ["hello", "enroll", "ping", "list", "attach", "detach", "input", "resize", "take", "create", "close", "rename"]
    private static let requiredFeatureMessages: [String: Set<String>] = [
        // Round 3 (Reviewer M6): a phone shows Record only to a Mac that offers it (an older Mac would close the
        // connection on the unknown message).
        "sims.record": ["sims.record"],
        // 9 Nov: a finger on a simulator or emulator as it moves (an older Mac would refuse the unknown message).
        "sims.touch": ["sims.touch"],
        "localhost": ["ports", "tunnel.open", "tunnel.close", "net.open", "net.data", "net.ack", "net.close"],
        "upload": ["upload.begin", "upload.data", "upload.end", "upload.cancel"], "credential": ["credential.ack", "credential.answer", "credential.deny"],
        BackendPhoneCloudContinue.capability: [BackendPhoneCloudContinue.request],
        "github": ["github.read", "github.connect", "github.cancel", "github.disconnect"], "host.control": ["host.status", "host.restart", "host.stop"],
        "devserver": ["dev.status", "dev.start"], "routines": ["routines", "routine.text", "routine.run", "routine.resume", "routine.delete", "routine.pause"],
        "hoot": ["hoot.hello", "hoot.attach", "hoot.detach", "hoot.state", "hoot.sessions", "hoot.pending", "hoot.start", "hoot.cancel", "hoot.stop", "hoot.bye", "hoot.answer", "hoot.say", "hoot.log", "hoot.interactive"],
        "hoot.files": ["hoot.files", "hoot.file.read", "hoot.file.write", "hoot.file.reset", "hoot.memory.delete"], "web": ["web.open"],
        "controls": ["controls.read", "controls.apply"], "usage": ["usage.read"], "send": ["session.send"], "account": ["account.read", "account.switch"],
        "logins": ["logins.read", "logins.signin", "logins.signout"], "devices": ["devices.list", "devices.revoke"], "settings": ["settings.read", "settings.apply"],
        "windows": ["window.result"], "hostwindows": ["window.call", "window.holds", "sessions.mine"],
        "watch": ["browser.watch", "browser.unwatch", "browser.frame.ack", "browser.input", "browser.surfaces", "browser.handover.take", "browser.handover.done"],
        "folders.pick": ["folders.browse"], "files": ["files.list", "files.read"], "git": ["git.status", "git.diff"], "git.write": BackendPhoneChanges.writeMessages, "panels": ["panel.read", "panel.act"],
        "browser.profiles": ["browser.profiles", "browser.profile.use", "browser.profile.clear"],
        "chats": BackendPhoneChats.messages, "pictures": BackendPhonePictures.messages, "sims": BackendPhoneDevices.messages,
        // 31 Oct (Reviewer, phone round): without these a real Mac never said push/activity in its welcome.
        "push": BackendPhonePush.messages, "activity": BackendPhoneActivity.messages,
        "browser.control": ["browser.windows", "browser.window.open", "browser.window.go", "browser.window.act", "browser.window.size", "browser.window.bind", "browser.window.shot", "browser.window.steps", "browser.window.pick"],
    ]
}

private extension BackendSessionEvent {
    var isOutput: Bool { if case .data = self { return true }; return false }
}
