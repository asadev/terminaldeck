import Foundation
import Darwin
import TerminalDeckNativeCore

public enum BackendAPIAccountCLI {
    /// `revision`: the key revision this executable logged in with (18 Oct, #521); nil until a login has worked.
    struct Receipt: Codable, Equatable { let executable: String; var revision: Int? = nil }
    static let receiptName = "api-cli-owner.json"
    static func receipt(_ record: BackendAPIAccountRecord) -> Receipt? {
        guard let data = try? BackendAccountFiles.boundedRead(record.home.appendingPathComponent(receiptName), maximum: 4096) else { return nil }
        return try? JSONDecoder().decode(Receipt.self, from: data)
    }
    private static func quoted(_ value: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }
    /// The account folder is the AI's own settings folder: only this app's entries change, everything else he or the
    /// AI keeps there stays. `previous`: the account before this change, so a model he chose in Codex itself stays too.
    public static func configure(_ record: BackendAPIAccountRecord, previous: BackendAPIAccountRecord? = nil) throws {
        switch record.provider {
        case "codex":
            var config = "cli_auth_credentials_store = \"keyring\"\n"
            if record.requiresKey { config += "forced_login_method = \"api\"\n" }
            if let model = record.model { config += "model = " + (try quoted(model)) + "\n" }
            if [.compatible, .compatibleLocal].contains(record.kind) {
                config += "model_provider = \"terminal_deck_api\"\n[model_providers.terminal_deck_api]\nname = \"API account\"\nbase_url = " + (try quoted(record.baseURL))
                config += "\nwire_api = \"responses\"\n"
                if record.requiresKey { config += "env_key = \"" + BackendAPIAccountRecord.customKeyVariable + "\"\n" }
            }
            config += "\n[shell_environment_policy]\nexclude = [\"*KEY*\", \"*TOKEN*\", \"*SECRET*\"]\n"
            let fresh = Data(config.utf8)
            try store(fresh, in: record.home.appendingPathComponent("config.toml")) { held in
                let now = try BackendArrivalAISettingsFields.parse(held, format: .toml)
                var values = try BackendArrivalAISettingsFields.parse(fresh, format: .toml).values, omitted = Set<String>()
                if !record.requiresKey { omitted.formUnion(["/forced_login_method", "/model_providers/terminal_deck_api/env_key"]) }
                if ![.compatible, .compatibleLocal].contains(record.kind) { omitted.insert("/model_provider") }
                if let previous {
                    if previous.model == record.model { if now.values["/model"] != nil { values["/model"] = nil } }
                    else if record.model == nil { omitted.insert("/model") }
                }
                // A one-line table where this app needs an entry of its own cannot be extended: it gives way.
                for key in now.values.keys where values.keys.contains(where: { $0.hasPrefix(key + "/") }) { omitted.insert(key) }
                return try BackendArrivalAISettingsFields.render(now, values: values, omitted: omitted)
            }
        case "gemini":
            let settings = ["security": ["auth": ["selectedType": "gemini-api-key"]]]
            try store(JSONSerialization.data(withJSONObject: settings), in: record.home.appendingPathComponent(".gemini/settings.json")) { held in
                let now = try NativeRPCValue.parseJSON(held)
                guard now.fields != nil else { throw BackendAccountFailure("The settings file is not a settings object.") }
                return try BackendArrivalAISettingsFields.setting(now, pointer: "/security/auth/selectedType", value: .string("gemini-api-key"), create: true).encodedJSON(pretty: true)
            }
        default: break
        }
    }
    /// Writes `merged(what is there now)`; with no file, `fresh`. A file that cannot be read is moved aside, never lost.
    private static func store(_ fresh: Data, in file: URL, merged: (Data) throws -> Data) throws {
        if let held = try? BackendAccountFiles.boundedRead(file, maximum: 1_048_576), let next = try? merged(held) {
            return try BackendAccountFiles.writeAtomic(next, to: file)
        }
        if Darwin.rename(file.path, file.path + ".bak-\(Int64(Date().timeIntervalSince1970 * 1000))") != 0, errno != ENOENT {
            throw BackendAccountFailure("This account's own settings file could not be read or set aside, so it was not changed.")
        }
        try BackendAccountFiles.writeAtomic(fresh, to: file)
    }
    /// `executable`: the Codex the launcher found to work for this session; only without one is the PATH searched.
    public static func prepare(_ record: BackendAPIAccountRecord, executable: String? = nil, path: String, inherited: [String: String]) async throws {
        guard record.provider == "codex", record.requiresKey else { return }
        guard !FileManager.default.fileExists(atPath: record.home.appendingPathComponent("auth.json").path) else {
            throw BackendAccountFailure("This API account contains a file-backed Codex login. Keychain-only authentication is required.")
        }
        let resolved = executable.flatMap { ($0 as NSString).lastPathComponent == "codex" && $0.hasPrefix("/") ? BackendNativeProviders.lookup($0, path: "") : nil }
        guard let binary = (resolved ?? BackendNativeProviders.lookup("codex", path: path)).map({ URL(fileURLWithPath: $0) }) else { throw BackendAccountFailure("Install Codex before launching this API account.") }
        // 18 Oct (#521): this Codex already logged in with this key: no second login, no Keychain rewrite at every start.
        if let done = receipt(record), done.executable == binary.path, done.revision == record.credentialRevision { return }
        let key = try BackendAPIAccountKeychain.read(record)
        // Record only the executable, before creating its own Keychain login, so removal can log it out.
        try BackendAccountFiles.writeAtomic(JSONEncoder().encode(Receipt(executable: binary.path)),
            to: record.home.appendingPathComponent(receiptName))
        var environment = BackendAPIAccountEnvironment.clean(BackendSessionEnvironment.stripInherited(inherited))
        environment["PATH"] = path; environment["CODEX_HOME"] = record.configDirectory
        let ok = try await command(binary.path, arguments: ["login", "--with-api-key", "-c", "cli_auth_credentials_store=\"keyring\""],
            environment: environment, input: Data((key + "\n").utf8), keychainOnly: true)
        guard ok else { throw BackendAccountFailure("Codex could not save this account's API login in Keychain. No file fallback was used.") }
        try BackendAccountFiles.writeAtomic(JSONEncoder().encode(Receipt(executable: binary.path, revision: record.credentialRevision)),
            to: record.home.appendingPathComponent(receiptName))
    }
    static let loginKept = "Codex is no longer on this Mac, so its own saved login for this account could not be cleared."
    static let loginNotCleared = "Codex's own saved login for this account could not be cleared."
    /// Logs this account out of Codex. The Codex it logged in with may be gone or broken since (removed, or another Node
    /// version): any other Codex here does it then. When none can, the answer is the note to show; it never stops a removal.
    /// `path`: where another Codex is looked for; nil = the usual folders.
    @discardableResult
    public static func removeLogin(_ record: BackendAPIAccountRecord, inherited: [String: String], path: String? = nil) async throws -> String? {
        let file = record.home.appendingPathComponent(receiptName)
        guard record.provider == "codex", FileManager.default.fileExists(atPath: file.path) else { return nil }
        let noted = receipt(record).flatMap { receipt in
            URL(fileURLWithPath: receipt.executable).lastPathComponent == "codex" ? BackendNativeProviders.lookup(receipt.executable, path: "") : nil
        }
        let search = path ?? BackendNativeProviders.withOfficialInstallFolder((inherited["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin", home: NSHomeDirectory())
        var tried: [String] = [], cleared = false
        for executable in [noted, BackendNativeProviders.lookup("codex", path: search)].compactMap({ $0 }) where !cleared && !tried.contains(executable) {
            tried.append(executable)
            var environment = BackendAPIAccountEnvironment.clean(BackendSessionEnvironment.stripInherited(inherited))
            environment["CODEX_HOME"] = record.configDirectory
            // An npm Codex starts through the `node` that lies beside it.
            environment["PATH"] = URL(fileURLWithPath: executable).deletingLastPathComponent().path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
            cleared = (try? await command(executable, arguments: ["logout", "-c", "cli_auth_credentials_store=\"keyring\""], environment: environment, input: nil)) ?? false
            try Task.checkCancellation()
        }
        try FileManager.default.removeItem(at: file)
        return cleared ? nil : tried.isEmpty ? loginKept : loginNotCleared
    }
    /// Through the standard child runner: ten seconds, then its whole group (a helper Codex started too) is killed.
    private static func command(_ executable: String, arguments: [String], environment: [String: String], input: Data?, keychainOnly: Bool = false) async throws -> Bool {
        // Even a managed CLI policy cannot make this auth command write a plaintext fallback.
        let spec: NativeChild.Spec = keychainOnly
            ? .init("/usr/bin/sandbox-exec", ["-p", "(version 1)(allow default)(deny file-write*)(allow file-write-data (literal \"/dev/null\"))", executable] + arguments,
                    environment: environment, output: .discard, errors: .discard)
            : .init(URL(fileURLWithPath: executable).path, arguments, environment: environment, output: .discard, errors: .discard)
        // Auth commands can echo credential fragments. Their output is never retained or returned; without
        // input its standard input is /dev/null.
        return try await NativeChild.run(spec, input: input, timeoutMilliseconds: 10_000).succeeded
    }
}
