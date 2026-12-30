import Foundation

/// A login shell (`zsh -lc`, `bash -lc`; Codex starts its commands so) runs macOS's path_helper, which puts /usr/bin before
/// the shim folder: `pkill`, `killall` and `open` were then the system's own. These start-up files put the folder in front
/// again once the person's own start-up files have run. They reach only the app's sessions, through ZDOTDIR and BASH_ENV;
/// nothing in the home folder or in /etc is written. An interactive shell gets its own ZDOTDIR back and nothing else.
public enum BackendMacAppLoginShellScript {
    public static let directoryName = "shell"
    static let bashFile = "bash-env"
    static let userZdotdir = "TERMINALDECK_USER_ZDOTDIR", userBashEnv = "TERMINALDECK_USER_BASH_ENV"
    public static func directory(shim: String) -> String { shim + "/" + directoryName }

    /// File name and text. Construction performs no I/O.
    public static func files(shim: String) -> [(name: String, text: String)] {
        [(".zshenv", zshenv), (".zprofile", zprofile), (".zlogin", zlogin), (bashFile, bash)].map { name, text in
            (name, (header + text + "\n").replacingOccurrences(of: "__TD_SHIM__", with: BackendMacAppHandoffOpenShimScript.quote(shim)))
        }
    }

    /// Points a session's shells at the files; the person's own ZDOTDIR and BASH_ENV travel along and are honoured there.
    /// Nothing is set while a file is missing: zsh would then skip the person's own start-up files.
    public static func apply(to environment: inout [String: String], shim: String?) {
        guard let shim, !shim.isEmpty else { return }
        let folder = directory(shim: shim), bashPath = folder + "/" + bashFile
        guard files(shim: shim).allSatisfy({ FileManager.default.isReadableFile(atPath: folder + "/" + $0.name) }) else { return }
        // A Terminal Deck started from a session of another one inherits that one's files: they are not the person's.
        func own(_ name: String, saved: String, deck: String) -> String? {
            let value = environment[name].flatMap { $0.hasSuffix(deck) ? environment[saved] : $0 }
            return value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let suffix = "/" + BackendMacAppHandoffOpenShim.directoryName + "/" + directoryName
        environment[userZdotdir] = own("ZDOTDIR", saved: userZdotdir, deck: suffix)
        environment["ZDOTDIR"] = folder
        // bash expands the value of BASH_ENV; a folder with one of these characters would become another path.
        guard !bashPath.contains(where: { "$`\\\"".contains($0) }) else { return }
        environment[userBashEnv] = own("BASH_ENV", saved: userBashEnv, deck: suffix + "/" + bashFile)
        environment["BASH_ENV"] = bashPath
    }

    private static let header = "# Written by Terminal Deck at every start for the shells of its own sessions; an edit here is lost then.\n"

    /// Inside an AI's command (the same marks as the stop guard) a further `zsh -lc` is led through these files too.
    private static let nested = #"""
if [ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ]; then
  function zsh {
    if [ -r '__TD_SHIM__/shell/.zshenv' ]; then TERMINALDECK_USER_ZDOTDIR="${ZDOTDIR-}" ZDOTDIR='__TD_SHIM__/shell' command zsh "$@"; else command zsh "$@"; fi
  }
  function /bin/zsh {
    if [ -r '__TD_SHIM__/shell/.zshenv' ]; then TERMINALDECK_USER_ZDOTDIR="${ZDOTDIR-}" ZDOTDIR='__TD_SHIM__/shell' command /bin/zsh "$@"; else command /bin/zsh "$@"; fi
  }
fi
"""#
    private static let front = #"""
case "$PATH" in '__TD_SHIM__':*) ;; *) export PATH='__TD_SHIM__'":$PATH" ;; esac
"""#
    /// The person's ZDOTDIR again, exported or not as they had it.
    private static let restore = #"""
unset ZDOTDIR
case "$_terminaldeck_zdotdir_kind" in
  '') ;;
  *export*) export ZDOTDIR="$_terminaldeck_zdotdir" ;;
  *) typeset -g ZDOTDIR="$_terminaldeck_zdotdir" ;;
esac
"""#
    private static let hold = #"""
_terminaldeck_zdotdir="${ZDOTDIR-}" _terminaldeck_zdotdir_kind="${ZDOTDIR+${(t)ZDOTDIR}}"
ZDOTDIR='__TD_SHIM__/shell'
"""#
    /// `zsh -x` and `bash -x` show the person's lines, not these.
    private static func quiet(_ lines: String) -> String { "{\n" + lines + "\n} 2>/dev/null" }
    private static func person(_ file: String) -> String {
        "[[ ! -r \"${ZDOTDIR:-${HOME-}}/\(file)\" ]] || builtin source \"${ZDOTDIR:-${HOME-}}/\(file)\"\n"
    }

    /// Every zsh reads this. Only a login shell that runs a command goes on through the two files below.
    private static let zshenv = #"""
{
if [[ -n "${TERMINALDECK_USER_ZDOTDIR-}" ]]; then export ZDOTDIR="$TERMINALDECK_USER_ZDOTDIR"; else unset ZDOTDIR; fi
unset TERMINALDECK_USER_ZDOTDIR
} 2>/dev/null

"""# + person(".zshenv") + quiet(nested + "\nif [[ -o login && ! -o interactive && -o rcs ]]; then\n" + hold + "\nfi")
    private static let zprofile = quiet(restore) + "\n" + person(".zprofile") + quiet(hold)
    private static let zlogin = quiet(restore + "\nunset _terminaldeck_zdotdir _terminaldeck_zdotdir_kind") + "\n" + person(".zlogin") + quiet(front)

    /// Every bash that runs a command or a script reads this, a login shell after its profile.
    private static let bash = #"""
if [ -n "${TERMINALDECK_USER_BASH_ENV-}" ]; then
  eval "_terminaldeck_file=\"$TERMINALDECK_USER_BASH_ENV\""
  if [ -r "$_terminaldeck_file" ]; then . "$_terminaldeck_file"; fi
  unset _terminaldeck_file
fi
{
# In an AI's command ZDOTDIR is the person's own again: an installer writes its lines to ${ZDOTDIR:-$HOME}/.zshrc.
if [ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ] && [ "${ZDOTDIR-}" = '__TD_SHIM__/shell' ]; then
  if [ -n "${TERMINALDECK_USER_ZDOTDIR-}" ]; then export ZDOTDIR="$TERMINALDECK_USER_ZDOTDIR"; else unset ZDOTDIR; fi
  unset TERMINALDECK_USER_ZDOTDIR
fi

"""# + nested + "\nif shopt -q login_shell; then\n" + front + "\nfi\n} 2>/dev/null"
}
