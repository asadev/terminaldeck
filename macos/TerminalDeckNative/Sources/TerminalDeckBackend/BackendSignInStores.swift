import Foundation

/// Files that hold live sign-ins: macOS keychains, browser cookies and saved logins, and this app's own saved browser
/// passwords. files.read hands over any file in parts, so these are refused by name like a private key is. The names are
/// those of BrowserUploadPolicy, without its whole-folder bans: this app's screenshots and recordings stay readable.
enum BackendSignInStores {
    static let name = "sign-in-store"
    static let why = "a keychain, or a browser's cookies and saved logins, opens the person's accounts"

    static func holds(_ raw: String) -> Bool {
        let path = raw.lowercased()
        func fits(_ pattern: String) -> Bool { path.range(of: pattern, options: .regularExpression) != nil }
        if fits(#"(^|/)library/keychains(/.*)?$"#) { return true }
        if fits(#"(^|/)([^/]*\.(keychain|keychain-db|binarycookies)|cookies\.sqlite|key[34]\.db|cert[89]\.db|logins\.json|browser-logins\.bin)(-(journal|wal|shm))?$"#) { return true }
        if fits(#"(^|/)(cookies|login data( for account)?|web data|local state)-(journal|wal|shm)$"#) { return true }
        // Plain words without an extension: a source folder may be called "cookies". So only a full path counts, which
        // every reader checks before it opens a file, and never a folder.
        guard path.hasPrefix("/"), fits(#"/(cookies|login data( for account)?|web data|local state)$"#) else { return false }
        var folder: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: raw, isDirectory: &folder) && folder.boolValue)
    }
}
