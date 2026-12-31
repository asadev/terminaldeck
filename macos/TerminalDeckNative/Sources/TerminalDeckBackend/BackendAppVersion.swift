import Foundation

/// The app's own version, as its About window shows it: what every AI app is told by the tools door and by the session
/// host's own door. A helper program inside the app asks the app around it. The session host runs from its own copy in the
/// data folder, `host/agents/<version>-host3-<hash>/`, with no app around it: that folder's name says the version.
enum BackendAppVersion {
    static let current = read(bundle: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                              executable: Bundle.main.executableURL)
    /// "unknown" when this program is in no app and no host folder (a test run): never an invented number.
    static func read(bundle: String?, executable: URL?) -> String {
        if let bundle, !bundle.isEmpty { return bundle }
        var folder = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
        while let at = folder, at.path != "/", !at.path.isEmpty {
            if at.pathExtension == "app",
               let facts = NSDictionary(contentsOf: at.appendingPathComponent("Contents/Info.plist")),
               let version = facts["CFBundleShortVersionString"] as? String, !version.isEmpty { return version }
            folder = at.deletingLastPathComponent()
        }
        let payload = executable?.deletingLastPathComponent().lastPathComponent ?? ""
        if let mark = payload.range(of: BackendHOSTLaunchAgent.hostGeneration + "-") {
            let version = String(payload[..<mark.lowerBound])
            if version.range(of: #"^[0-9]+(\.[0-9]+)+$"#, options: .regularExpression) != nil { return version }
        }
        return "unknown"
    }
}
