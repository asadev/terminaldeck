import Darwin
import Foundation

/// The files whose content no access key gets from the file tools, at any level, also not a key that stands in for Hoot
/// (26 Dec: "No key or password is ever shown in a tool's answer"). Hoot and the sessions on this Mac are not asked: for
/// them only `BackendFilesystemIgnore.credentialPath` counts, as before. A command may still use such a file.
///
/// By name: `closes` for one spelling, `closesFile` for a full path as written and as it really is. By content only where the
/// file is nothing but a secret (`holdsOnlyASecret`): a copy under a plain name. A file that merely mentions one stays
/// readable, and is never masked: a key that saves what it read would write the mask over the person's text.
public struct BackendKeyClosedFiles: Sendable {
    /// This app copy's data folder, as `plain` writes it.
    private let dataRoot: String?
    public init(dataRoot: URL? = nil) {
        self.dataRoot = dataRoot.map { Self.plain((try? BackendFilesystemAuthority.canonical($0, mustExist: false).path) ?? $0.path) }
    }
    public static func sentence(_ path: String) -> String {
        "\(path) holds a key, a password or a sign-in, so it is not handed out to an access key; a key with Full control can use it in a command (commands_run), where secrets in the output are masked; otherwise the person can open it themselves."
    }

    /// Code is no secret file by its name or by the folder it lies in ("Secrets/Store.swift").
    private static let source: Set<String> = ["swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs", "vue", "svelte",
        "py", "rb", "php", "go", "rs", "java", "kt", "kts", "scala", "dart", "cs", "fs", "xaml", "css", "scss",
        "less", "html", "graphql", "proto", "prisma", "svg", "storyboard", "xib", "gradle", "erb", "astro"]
    private static let examples = #"\.env\.(example|sample|template|defaults|dist)$"#
    /// Lists a program makes: a model's own tokens, the keys of a database or of translations. The whole name counts, and only
    /// in the plural: "translation_key.txt" is one real key, and a "primary key" is what Azure calls its storage key.
    private static let lists = #"^((special|added)[-_. ]tokens|(foreign|translations?|i18n|locale)[-_. ]keys)\.(txt|csv|tsv|json|xlsx?)$"#
    /// Endings under which people keep a secret as a plain note, a table or a backup copy, also one after the other.
    private static let kept = #"(\.(txt|csv|tsv|xlsx?|numbers|ods|rtf|old|orig|before|backup|save|swp|bak([-_.~][^/]*)?))+"#
    /// Of the last part of the path, in small letters. Not "tokens.txt" (a model's word list) and not "password.json" (translations).
    private static let names = [
        #"\.env(\.[^/]*)?$"#,
        #"\.(tokens?|kdbx?|ovpn)$"#,
        #"(?<!design)[-_. ](pw|pwd|pass|passwd|passwords?|tokens?|secrets?|keys?|credentials?)("# + kept + ")?$",
        #"(^|[-_. ])(api|access|root|private)[-_. ]?keys?("# + kept + ")?$",
        #"passw(or)?d[^/]*"# + kept + "$", #"passw(or)?d[^/.]*$"#,
        #"(recovery|backup)[-_. ]?codes?[^/.]*("# + kept + ")?$",
        #"(^|[-_. ])cookies?"# + kept + "$",
        #"client[-_]?secrets?[^/]*\.json$"#,
        #"service[-_]?account[^/]*\.json$"#,
        #"^keystore\.properties$"#,
        #"\.(pem|key|p8|p12|pfx|jks|keystore|asc|ppk|kdbx?|ovpn)"# + kept + "$",
        #"^id_(rsa|dsa|ecdsa|ed25519)(_sk)?"# + kept + "$",
        #"^\.?(credentials?|secrets?)(\.(json|ya?ml|toml|db))?("# + kept + ")?$",
        // A hidden file that says what it is: ".openai-key", ".site_session_cookie", ".mail-creds.md".
        #"^\.([^/]*[-_.])?(tokens?|secrets?|credentials?|keys?|[a-z]*pw|[a-z]*pass|passw(or)?d|cookies?|env|logins?|webhooks?|sa)([-_.][^/]*)?$"#,
        #"(^|[-_.])creds?([-_.][^/]*)?$"#
    ]
    /// Sign-ins of the AI programs and command line tools, by their place.
    private static let signIns = [
        #"(^|/)\.claude\.json[^/]*$"#,
        #"(^|/)\.codex[^/]*/auth\.json[^/]*$"#,
        #"(^|/)oauth_creds[^/]*\.json[^/]*$"#,
        #"(^|/)opencode/auth\.json[^/]*$"#,
        #"(^|/)gh/hosts\.ya?ml[^/]*$"#,
        #"(^|/)\.config/(gcloud|rclone|stripe|configstore)/.+$"#,
        #"(^|/)application_default_credentials\.json$"#,
        #"(^|/)\.wrangler/config/.+$"#,
        #"(^|/)\.expo/state\.json$"#,
        #"(^|/)\.android/adbkey$"#,
        #"(^|/)\.config/[^/]+/env$"#
    ]
    private static let folder = #"(^|/)\.?(credentials?|secrets?)/.+$"#
    /// This app's own stores, inside its data folder and inside the copies an update keeps there ("before-…").
    private static let stores = [
        #"^(account-vault[^/]*|account-backups|cloud-local-store-keys|cloud-secret-[^/]*|project-secret-files|signing|servers/keys|browser-cloud|session-tools|mcp-launch|cloud/[^/]+/sealed)/.+$"#,
        #"^(.*/)?(access-keys|relay-identity|remote-auth|reach-guest-key|reach-account|phone-alerts|server-credentials|signing-secrets|account-vault|browser-logins|voice-key|keys-travel[^/]*|auth)\.(json|bin)[^/]*$"#,
        #"^cloud/[^/]+/sync\.sqlite[^/]*$"#,
        #"^receiver/receiver\.json[^/]*$"#,
        #"^hook/[^/]*\.(conf|token)$"#,
        #"^(hoot-lasting/[^/]+/)?hoot/deck-control[^/]*\.json$"#,
        #"^host/(.+/)?secret$"#,
        #"^\.host-account-authority\.json$"#
    ]
    private static let appFolder = #"/library/application support/terminal ?deck[^/]*/"#

    /// One spelling of a path: relative, or full.
    public func closes(_ raw: String) -> Bool { closes(raw, folder: false) }
    /// A folder is not judged by its own name: "credentials" and "reset-password" are ordinary folders of a web project.
    private func closes(_ raw: String, folder: Bool) -> Bool {
        let path = Self.plain(raw), name = path.split(separator: "/").last.map(String.init) ?? ""
        func fits(_ patterns: [String], _ text: String) -> Bool { patterns.contains { text.range(of: $0, options: .regularExpression) != nil } }
        if BackendFilesystemIgnore.credentialPath(path) { return true }
        if let inside = inside(path), fits(Self.stores, inside.replacingOccurrences(of: #"^before-[^/]*/"#, with: "", options: .regularExpression)) { return true }
        if fits(Self.signIns, path) { return true }
        // The public half of a key pair is made to be shown.
        if Self.source.contains((name as NSString).pathExtension) || name.hasSuffix(".pub") { return false }
        if fits([Self.folder], path) { return true }
        return !folder && !fits([Self.examples, Self.lists], name) && fits(Self.names, name)
    }
    /// A full path, as it is written and with its links resolved.
    public func closesFile(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        let folder = path.hasPrefix("/") && FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
        if closes(path, folder: folder) { return true }
        guard path.hasPrefix("/"), let real = try? BackendFilesystemAuthority.canonical(URL(fileURLWithPath: path), mustExist: false).path else { return false }
        return closes(real, folder: folder)
    }

    /// A copy of a key file, an env file or a token under a plain name ("cp .env notes.txt"). For a caller that may read it.
    static func holdsOnlyASecret(_ path: String) -> Bool {
        guard path.hasPrefix("/"), judgedByContent(path) else { return false }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK); guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var info = stat(), bytes = [UInt8](repeating: 0, count: 256 * 1024)
        // Such a file is small; the first read of a regular file gives all of it.
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0, info.st_size <= bytes.count else { return false }
        let count = Darwin.read(fd, &bytes, bytes.count)
        return count > 0 && isOnlyASecret(String(decoding: bytes[..<count], as: UTF8.self))
    }
    /// Project code stays readable, whatever example values it holds; a signature and a public key are made to be shown.
    private static func judgedByContent(_ name: String) -> Bool {
        let ending = (name as NSString).pathExtension.lowercased()
        return !source.contains(ending) && !["sig", "pub"].contains(ending)
    }
    /// The same rule for a text that is at hand already (a file's copy in the Cloud).
    static func isOnlyASecret(_ text: String, named name: String) -> Bool {
        judgedByContent(name) && text.utf8.count <= 256 * 1024 && isOnlyASecret(text)
    }
    static func isOnlyASecret(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func has(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        guard !text.isEmpty, !text.contains("\0") else { return false }
        if text.hasPrefix("-----BEGIN ") { return has(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----"#, text) }
        if text.hasPrefix("{") { return has(#""private_key"\s*:\s*"-----BEGIN"#, text) }
        if !text.contains(where: \.isWhitespace), !text.contains("=") || text.hasSuffix("=") {
            // One word: a token. A checksum or a commit's name is hexadecimal only.
            guard text.count <= 4096, has("^[a-z0-9+/=_.~-]+$", text), !has("^[0-9a-f]+$", text) else { return false }
            return !text.contains("/") && !text.contains(".") && BackendSharedRedact.looksSecret(text) || BackendSharedRedact.containsKnownSecret(text)
        }
        // NAME=value on every line, as in .env and ~/.aws/credentials, and one of them a filled-in secret.
        var found = false
        for line in text.components(separatedBy: .newlines).map({ $0.trimmingCharacters(in: .whitespaces) })
        where !line.isEmpty && !line.hasPrefix("#") && !line.hasPrefix(";") && !has(#"^\[[^\]]+\]$"#, line) {
            guard has(#"^(export\s+)?[a-z_][a-z0-9_.-]*\s*=(?!=)"#, line), let sign = line.firstIndex(of: "=") else { return false }
            let name = line[..<sign].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: sign)...].replacingOccurrences(of: #"\s#.*$"#, with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            if has(secretName, name) && has(#"^(?=.*[a-z])(?=.*[0-9])[^\s$<{][^\s]{7,}$"#, value) || has("^[a-z][a-z0-9+.-]*://[^/\\s:@]*:[^/\\s@$<{]+@", value) { found = true }
        }
        return found
    }
    private static let secretName = #"(token|secret|passw(or)?d|passwd|pwd|(api|access|private|secret|auth|service|role)[_.-]?key([_.-]?base)?|credentials?)([_.-]?([0-9]+|prod|production|live|test|staging|dev))?$"#

    /// The rest of the path inside this app's data folder, or inside another copy's in its usual place.
    private func inside(_ path: String) -> String? {
        if let dataRoot, path.hasPrefix(dataRoot + "/") { return String(path.dropFirst(dataRoot.count + 1)) }
        return path.range(of: Self.appFolder, options: .regularExpression).map { String(path[$0.upperBound...]) }
    }
    /// The disk does not tell capitals apart, and macOS writes some places in two ways.
    private static func plain(_ raw: String) -> String {
        var path = raw.replacingOccurrences(of: "\\", with: "/").lowercased()
        let disk = "/system/volumes/data"
        if path.hasPrefix(disk + "/") { path.removeFirst(disk.count) }
        if ["/private/tmp/", "/private/var/", "/private/etc/"].contains(where: path.hasPrefix) { path.removeFirst("/private".count) }
        return path
    }
}
