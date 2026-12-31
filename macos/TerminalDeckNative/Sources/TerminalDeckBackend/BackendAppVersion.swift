import Foundation

/// The app's own version, as its About window shows it: what every AI app is told by the tools door and by the session
/// host's own door. The session host runs from a helper program inside the app, so the app around it is asked then.
enum BackendAppVersion {
    static let current = read(bundle: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                              executable: Bundle.main.executableURL)
    /// "unknown" when this program is in no app (a test run): never an invented number.
    static func read(bundle: String?, executable: URL?) -> String {
        if let bundle, !bundle.isEmpty { return bundle }
        var folder = executable?.resolvingSymlinksInPath().deletingLastPathComponent()
        while let at = folder, at.path != "/", !at.path.isEmpty {
            if at.pathExtension == "app",
               let facts = NSDictionary(contentsOf: at.appendingPathComponent("Contents/Info.plist")),
               let version = facts["CFBundleShortVersionString"] as? String, !version.isEmpty { return version }
            folder = at.deletingLastPathComponent()
        }
        return "unknown"
    }
}
