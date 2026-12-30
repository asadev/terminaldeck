import Foundation
import Darwin
import TerminalDeckNativeCore

/// Native Mac half of remote/git-guest.ts. This is launch configuration, not a
/// filesystem boundary; BackendMacConfinement still owns that boundary.
public enum BackendRemoteServeGitGuest {
    public static let credentialURLVariable = "TERMINALDECK_CREDENTIAL_URL"
    public static let credentialKeyVariable = "TERMINALDECK_CREDENTIAL_KEY"
    public static let helperFile = "askpass.sh"
    public static let configFile = "gitconfig"

    /// This Mac's own git, SSH and GitHub logins as an environment carries them. No session inside a device's fence
    /// keeps one, however it was started (BackendMacConfinement.resolve takes them out as well).
    public static let ownerLoginVariables = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN",
        "GIT_ASKPASS", "SSH_ASKPASS", "SSH_AUTH_SOCK", "GIT_CONFIG", "GIT_SSH", "GIT_SSH_COMMAND"]

    public struct Link: Sendable {
        public let url: String, key: String, helper: String
        public init(url: String, key: String, helper: String) { self.url = url; self.key = key; self.helper = helper }
    }
    public struct Request: Sendable {
        public let directory: URL
        public let link: Link?
        public init(directory: URL, link: Link? = nil) { self.directory = directory; self.link = link }
    }
    public struct Environment: Sendable {
        public let set: [String: String]
        public let remove: [String]
        public let paths: [String]
        public func applying(to inherited: [String: String]) -> [String: String] {
            var next = inherited
            for name in remove { next[name] = nil }
            for (name, value) in set { next[name] = value }
            return next
        }
    }

    /// `root` is the device's own home inside its fence (`<data>/remote/device-home/<device>`), so git there may read
    /// its settings and helper, and the person may change the settings.
    public static func directory(root: URL, deviceKey: String) -> URL { root.appendingPathComponent(deviceKey, isDirectory: true) }
    /// #27: what a phone-started terminal is given. The stand-in git setup (no owner git login, SSH agent or GitHub
    /// token) is for a start inside a device sandbox; the person's own device at Full runs with this Mac's own git,
    /// SSH and GitHub logins, as a session started here and as its chats already do.
    public static func forStart(_ guest: Environment, sandboxed: Bool) -> Environment {
        sandboxed ? guest : Environment(set: [:], remove: [], paths: [])
    }
    public static func shellPath(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "\\", with: "/").replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    public static func entries(_ request: Request) -> [(String, String)] {
        var result = [("credential.helper", "")]
        if let link = request.link { result.append(("credential.helper", "!" + shellPath(link.helper))) }
        result += [("credential.useHttpPath", "true"),
            ("url.https://github.com/.insteadOf", "git@github.com:"),
            ("url.https://github.com/.insteadOf", "ssh://git@github.com/"),
            ("core.sshCommand", "ssh -o IdentityAgent=none -o IdentitiesOnly=yes -o IdentityFile=/dev/null"),
            ("user.useConfigOnly", "true")]
        return result
    }
    public static func environment(_ request: Request, configPath: String? = nil) -> Environment {
        let config = entries(request)
        var set = ["GIT_CONFIG_GLOBAL": configPath ?? request.directory.appendingPathComponent(configFile).path,
            "GIT_CONFIG_COUNT": String(config.count), "GIT_TERMINAL_PROMPT": "0",
            "GH_CONFIG_DIR": request.directory.appendingPathComponent("gh").path]
        for (index, entry) in config.enumerated() {
            set["GIT_CONFIG_KEY_\(index)"] = entry.0; set["GIT_CONFIG_VALUE_\(index)"] = entry.1
        }
        var paths = ["GIT_CONFIG_GLOBAL", "GH_CONFIG_DIR"]
        if let link = request.link {
            set[credentialURLVariable] = link.url; set[credentialKeyVariable] = link.key
            set["GIT_ASKPASS"] = link.helper; set["SSH_ASKPASS"] = link.helper
            paths += ["GIT_ASKPASS", "SSH_ASKPASS"]
        }
        return Environment(set: set, remove: ownerLoginVariables.filter { set[$0] == nil }, paths: paths)
    }
    public static func configText() -> String {
        ["# Written by Terminal Deck for a session started from another device.",
            "# It stands in for the global git config so that this session cannot read",
            "# the login of the account that owns this machine. Yours to edit.", "", "[user]", "\tuseConfigOnly = true", ""].joined(separator: "\n")
    }
    /// Contains no endpoint/key. Those are per-session environment values only.
    public static func askpassScript() -> String {
        #"""
        #!/bin/sh
        # terminaldeck-askpass — forwards a git credential request to the device that owns it.
        # Generated; edits are overwritten. Holds no secret: the address and the key for
        # this session both arrive in the environment.
        case "$1" in
          get) ;;
          store|erase)
            # Nothing about somebody else's login is written to this machine.
            exit 0 ;;
          *)
            # The askpass hat. A prompt names a host and never a repository, so there is
            # nothing here that could be asked of anybody. Silent on purpose: git only
            # gets here after the branch above has already printed the real reason.
            exit 1 ;;
        esac

        if [ -z "${TERMINALDECK_CREDENTIAL_URL}" ] || [ -z "${TERMINALDECK_CREDENTIAL_KEY}" ]; then
          echo "This session has no way to reach your device for a GitHub login." >&2
          exit 1
        fi

        CURL=/usr/bin/curl
        [ -x "$CURL" ] || CURL=curl

        # --max-time has to outlast the desk's own deadlines, or curl gives up first and
        # the person reads a timeout from the wrong layer. The desk answers every request
        # it is holding; this is only here so a lost reply cannot wedge a git forever.
        # The key goes to curl through its standard input: an argument can be read by every user of this machine.
        request=$(cat)
        answer=$(printf 'header = "x-terminaldeck-credential: %s"\n' "${TERMINALDECK_CREDENTIAL_KEY}" |
          "$CURL" -s --max-time 180 -K - \
          -H "x-terminaldeck-pid: $$" \
          --data-raw "$request" "${TERMINALDECK_CREDENTIAL_URL}") || {
          echo "This session could not reach the app on this machine for a GitHub login." >&2
          exit 1
        }

        # A leading '!' marks a sentence for the person, not an answer for git. Git reads
        # stdout as credential fields, so the two cannot share it.
        case "$answer" in
          '!'*)
            printf '%s\n' "${answer#!}" >&2
            exit 1 ;;
        esac

        printf '%s\n' "$answer"
        """# + "\n"
    }
    /// Explicit launch-time operation only. The config remains the guest's once
    /// created; the generated helper is refreshed for each proxied launch.
    public static func prepare(_ request: Request) throws -> Environment {
        guard request.directory.isFileURL, request.directory.path.hasPrefix("/") else {
            throw NativeRPCError.invalidArguments("Guest Git needs an absolute device directory")
        }
        // The folder lies in the device's own home, which its sessions may change: like the account folders there
        // (BackendMacConfinement.prepareDeviceAccountFolder), every step works on open handles and follows no link.
        let parent = request.directory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let parentFD = try openFolder(parent); defer { Darwin.close(parentFD) }
        let folder = try BackendMacConfinement.ownDirectory(in: parentFD, request.directory.lastPathComponent)
        defer { Darwin.close(folder) }
        var info = stat()
        if fstatat(folder, configFile, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            try BackendMacConfinement.replaceFile(in: folder, configFile, Data(configText().utf8))
        }
        if let link = request.link {
            // #487: the helper is written beside itself and renamed over, so another guest session running the old one
            // at that moment keeps reading a whole file instead of one cut short underneath it.
            let helper = URL(fileURLWithPath: link.helper), beside = helper.deletingLastPathComponent()
            let own = beside.path == request.directory.path, target = try own ? folder : openFolder(beside)
            defer { if !own { Darwin.close(target) } }
            try BackendMacConfinement.replaceFile(in: target, helper.lastPathComponent, Data(askpassScript().utf8), mode: 0o700)
        }
        return environment(request, configPath: request.directory.appendingPathComponent(configFile).path)
    }
    private static func openFolder(_ directory: URL) throws -> Int32 {
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackendRemoteTrustStorage.filesystem("open the guest Git folder") }
        return fd
    }
}
