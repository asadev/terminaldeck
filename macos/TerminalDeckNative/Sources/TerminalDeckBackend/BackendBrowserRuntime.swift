import Foundation
import TerminalDeckNativeCore

/// Minted by the serving trust/session layer, never decoded from tool arguments.
public struct BackendBrowserPrincipal: Sendable {
    public let ownerID: String
    public let sessionID: String?
    public let machineID: String
    public let managesWindows: Bool
    public let evaluatesScripts: Bool
    /// A session launched by a paired device must always serve browser verbs
    /// on that originating device, even if this Mac happens to hold a window.
    public let routesToOriginatingDevice: Bool
    /// 26 Dec: the access key of a connected agent and the key's name. Each key has browser windows of its own.
    public let keyID: String?
    public let agentName: String?
    public init(ownerID: String, sessionID: String? = nil, machineID: String = "",
                managesWindows: Bool = false, evaluatesScripts: Bool = false, routesToOriginatingDevice: Bool = false,
                keyID: String? = nil, agentName: String? = nil) {
        self.keyID = sessionID == nil ? keyID : nil; self.agentName = agentName
        self.ownerID = ownerID; self.sessionID = sessionID; self.machineID = machineID
        self.managesWindows = managesWindows; self.evaluatesScripts = evaluatesScripts
        self.routesToOriginatingDevice = routesToOriginatingDevice
    }
    public var session: BrowserDriverSession? {
        sessionID.map { BrowserDriverSession(sessionId: $0, machineId: machineID) }
    }
}

public struct BackendBrowserAccess: Sendable {
    public let tool: String
    public let principal: BackendBrowserPrincipal
    public let tabID: String?
    public let profileID: String?
    public let origin: String?
    public let tier: BackendMCPTier
    public let targetSession: BrowserDriverSession?
    public let resourcePath: String?
    public let arguments: NativeRPCValue
    public init(tool: String, principal: BackendBrowserPrincipal, tabID: String? = nil,
                profileID: String? = nil, origin: String? = nil, tier: BackendMCPTier, targetSession: BrowserDriverSession? = nil, resourcePath: String? = nil, arguments: NativeRPCValue = .missing) {
        self.tool = tool; self.principal = principal; self.tabID = tabID
        self.profileID = profileID; self.origin = origin; self.tier = tier
        self.targetSession = targetSession
        self.resourcePath = resourcePath
        self.arguments = arguments
    }
}

/// Only the app process can supply the live WKWebViews. No helper creates a
/// second profile jar or launches a browser behind the person's back.
@MainActor
public protocol BackendBrowserRuntime: BrowserDriverHost {
    /// A local document identity, captured before consent and checked again at delivery.
    func uploadDocument(_ tabID: String) -> String?
    func upload(_ id: String, selector: String, files: [String], probe: [String: Any],
                authority: @escaping @MainActor () -> Bool) async throws -> [String: Any]
    func pageState(_ tabID: String) throws -> NativeRPCValue
    func pageCommand(_ tabID: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue
    func frameCommand(_ tabID: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue
    func dataCommand(_ operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue
    func revealScreenshot(_ path: String) throws
    func createProfileTab(url: URL, isolated: Bool, profileID: String) -> String
    /// The tabs that wait for the person now (browser_handover).
    func handoverTabs() -> [String]
    /// Select and show a tab: ONLY for the person's own menu choice (the Session menu's new window). No tool path
    /// calls it (NativeBackgroundToolsPolicy); tools use `readyForInput`, which never moves the person.
    func showForPerson(_ id: String) async -> Bool // person-ok: the declaration; its one caller is marked
}

public extension BackendBrowserRuntime {
    func showForPerson(_ id: String) async -> Bool { await readyForInput(id) } // person-ok: a window-less runtime has nothing to show
}

public extension BackendBrowserRuntime {
    func handoverTabs() -> [String] { [] }
    func uploadDocument(_ tabID: String) -> String? { nil }
    func upload(_ id: String, selector: String, files: [String], probe: [String: Any],
                authority: @escaping @MainActor () -> Bool) async throws -> [String: Any] {
        // A runtime must explicitly implement the delivery-time authority fence.
        throw BrowserDriverRefusal("This browser cannot bind an upload to its authorized document.")
    }
}

public enum BackendBrowserOrigin {
    public static func exact(_ text: String) -> String? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host?.lowercased(),
              url.user == nil, url.password == nil else { return nil }
        let safeHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(scheme)://\(safeHost):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }
    /// A page this Mac itself serves (localhost, 127.x, ::1), not one of the local network.
    public static func isThisMac(_ text: String) -> Bool {
        guard let host = URL(string: text)?.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || ["::1", "[::1]"].contains(host) { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { Int($0).map { (0...255).contains($0) } == true }
    }
    public static func isPrivate(_ text: String) -> Bool {
        guard let host = URL(string: text)?.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || ["::1", "[::1]"].contains(host) { return true }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 127 || parts[0] == 10 || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 169 && parts[1] == 254)
    }
}
