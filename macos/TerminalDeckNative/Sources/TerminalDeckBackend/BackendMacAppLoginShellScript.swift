import Foundation

/// A login shell (`zsh -lc`, `bash -lc`; Codex starts its commands so) runs macOS's path_helper, which puts /usr/bin before
/// the shim folder: `pkill`, `killall` and `open` were then the system's own. These start-up files put the folder in front
/// again once the person's own start-up files have run. They reach only the app's sessions, through ZDOTDIR and BASH_ENV;
/// nothing in the home folder or in /etc is written. An interactive shell gets its own ZDOTDIR back and, for an AI typed there, `byHand`.
public enum BackendMacAppLoginShellScript {
    public static let directoryName = "shell"
    static let bashFile = "bash-env"
    static let userZdotdir = "TERMINALDECK_USER_ZDOTDIR", userBashEnv = "TERMINALDECK_USER_BASH_ENV"
    public static func directory(shim: String) -> String { shim + "/" + directoryName }

    /// path_helper reads `<PATH_HELPER_ROOT>/etc/paths` and `paths.d`. Ours name the shim folder first and then what macOS
    /// names, so a login shell of any kind finds it first by itself. path_helper follows no link there: these are copies,
    /// and an AI's command renews them once macOS's own are newer.
    static let helperRoot = "PATH_HELPER_ROOT", helper = "/usr/libexec/path_helper"
    static func paths(shim: String) -> String { shim + "/paths" }
    /// Name below `paths(shim:)` and text; empty where this Mac's path_helper does not know the variable.
    static func pathFiles(shim: String, etc: String = "/etc") -> [(name: String, text: String)] {
        guard let program = FileManager.default.contents(atPath: helper), program.range(of: Data(helperRoot.utf8)) != nil,
              let system = try? String(contentsOfFile: etc + "/paths", encoding: .utf8) else { return [] }
        let names = ["paths.d", "manpaths.d"].flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: etc + "/" + folder)) ?? []).sorted().map { folder + "/" + $0 }
        } + ["manpaths"]
        let copies = names.compactMap { name in (try? String(contentsOfFile: etc + "/" + name, encoding: .utf8)).map { (name: "etc/" + name, text: $0) } }
        return copies + [(name: "etc/paths", text: shim + "\n" + system)]
    }

    /// File name and text. Construction performs no I/O.
    public static func files(shim: String) -> [(name: String, text: String)] {
        [(".zshenv", zshenv), (".zprofile", zprofile), (".zlogin", zlogin), (bashFile, bash)].map { name, text in
            (name, (header + text + "\n").replacingOccurrences(of: "__TD_SHIM__", with: BackendMacAppHandoffOpenShimScript.quote(shim)))
        }
    }

    /// Points a session's shells at the files; the person's own ZDOTDIR and BASH_ENV travel along and are honoured there.
    /// Nothing is set while a file is missing: zsh would then skip the person's own start-up files.
    /// `tab` is the shell of a plain terminal tab, nil for an AI.
    public static func apply(to environment: inout [String: String], shim: String?, tab: String? = nil) {
        guard let shim, !shim.isEmpty else { return }
        let folder = directory(shim: shim), bashPath = folder + "/" + bashFile
        guard files(shim: shim).allSatisfy({ FileManager.default.isReadableFile(atPath: folder + "/" + $0.name) }) else { return }
        // A Terminal Deck started from a session of another one inherits that one's files: they are not the person's.
        func own(_ name: String, saved: String, deck: String) -> String? {
            let value = environment[name].flatMap { $0.hasSuffix(deck) ? environment[saved] : $0 }
            return value.flatMap { $0.isEmpty ? nil : $0 }
        }
        let suffix = "/" + BackendMacAppHandoffOpenShim.directoryName + "/" + directoryName
        let ownZdotdir = own("ZDOTDIR", saved: userZdotdir, deck: suffix)
        if let tab, !tab.hasSuffix("/zsh") {
            // Only zsh gives ZDOTDIR back: in another shell's tab it would stay, and an installer would write its lines to our folder.
            environment["ZDOTDIR"] = ownZdotdir; environment[userZdotdir] = nil
        } else {
            environment[userZdotdir] = ownZdotdir
            environment["ZDOTDIR"] = folder
        }
        // An AI hands its commands a socket as input. A bash that is the first shell and has one takes itself for a remote
        // login's and reads ~/.bashrc in place of BASH_ENV. In a person's terminal an AI is never the first shell either.
        if tab == nil, (environment["SHLVL"].flatMap { Int($0) } ?? 0) < 1 { environment["SHLVL"] = "1" }
        if environment[helperRoot]?.hasSuffix("/" + BackendMacAppHandoffOpenShim.directoryName + "/paths") == true { environment[helperRoot] = nil }
        if tab == nil, FileManager.default.isReadableFile(atPath: paths(shim: shim) + "/etc/paths") { environment[helperRoot] = paths(shim: shim) }
        // bash expands the value of BASH_ENV; a folder with one of these characters would become another path.
        guard !bashPath.contains(where: { "$`\\\"".contains($0) }) else { return }
        environment[userBashEnv] = own("BASH_ENV", saved: userBashEnv, deck: suffix + "/" + bashFile)
        environment["BASH_ENV"] = bashPath
    }

    private static let header = "# Written by Terminal Deck at every start for the shells of its own sessions; an edit here is lost then.\n"

    /// Inside an AI's command (the same marks as the stop guard) every further login shell finds the folder first too, and the
    /// full paths lead to the guard: a function may be named like a path, and `which` and `command -v` do not name it.
    private static let nested = #"""
if [ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ]; then
case "$PATH" in '__TD_SHIM__':*) ;; *) export PATH='__TD_SHIM__'":$PATH" ;; esac
function /usr/bin/pkill {
  if [ -x '__TD_SHIM__/pkill' ]; then '__TD_SHIM__/pkill' "$@"; else command /usr/bin/pkill "$@"; fi
}
function /usr/bin/killall {
  if [ -x '__TD_SHIM__/killall' ]; then '__TD_SHIM__/killall' "$@"; else command /usr/bin/killall "$@"; fi
}
function /usr/bin/sudo {
  if [ -x '__TD_SHIM__/sudo' ]; then '__TD_SHIM__/sudo' "$@"; else command /usr/bin/sudo "$@"; fi
}
_terminaldeck_wrap=1
if [ -r '__TD_SHIM__/paths/etc/paths' ]; then
  export PATH_HELPER_ROOT='__TD_SHIM__/paths'
  if [ /etc/paths.d -nt '__TD_SHIM__/paths/etc/paths.d' ] || [ /etc/paths -nt '__TD_SHIM__/paths/etc/paths' ]; then
    /bin/cp -R /etc/paths.d /etc/manpaths.d /etc/manpaths '__TD_SHIM__/paths/etc/' || :
    /usr/bin/touch '__TD_SHIM__/paths/etc/paths.d' || :
    { printf '%s\n' '__TD_SHIM__'; /bin/cat /etc/paths; } > '__TD_SHIM__/paths/etc/paths'.$$ && /bin/mv -f '__TD_SHIM__/paths/etc/paths'.$$ '__TD_SHIM__/paths/etc/paths' || :
  fi
  __TD_CLEAR__
fi
if [ -n "$_terminaldeck_wrap" ]; then
  function zsh {
    if [ -r '__TD_SHIM__/shell/.zshenv' ]; then TERMINALDECK_USER_ZDOTDIR="${ZDOTDIR-}" ZDOTDIR='__TD_SHIM__/shell' command zsh "$@"; else command zsh "$@"; fi
  }
  function /bin/zsh {
    if [ -r '__TD_SHIM__/shell/.zshenv' ]; then TERMINALDECK_USER_ZDOTDIR="${ZDOTDIR-}" ZDOTDIR='__TD_SHIM__/shell' command /bin/zsh "$@"; else command /bin/zsh "$@"; fi
  }
fi
unset _terminaldeck_wrap
fi
"""#
    /// A function named zsh makes `which zsh` answer with its text, so there is none where it is not needed: not once a login
    /// shell has seen (`measure`) that the order holds after the person's own files, and these have not changed since.
    private static let clear = #"""
if [ -e '__TD_SHIM__/shell/order-holds' ]; then
  _terminaldeck_wrap=
  for _terminaldeck_file in "${HOME-}/.zshenv" "${ZDOTDIR:-${HOME-}}/.zshenv" "${ZDOTDIR:-${HOME-}}/.zprofile" "${ZDOTDIR:-${HOME-}}/.zlogin"; do
    if [ "$_terminaldeck_file" -nt '__TD_SHIM__/shell/order-holds' ]; then _terminaldeck_wrap=1; fi
  done
  unset _terminaldeck_file
fi
"""#
    /// After the person's files and before the folder is put in front: would a plain `zsh -lc` find the guard by itself?
    private static let measure = #"""
if [[ "${PATH_HELPER_ROOT-}" == '__TD_SHIM__/paths' ]]; then
  if [[ "$(builtin whence -p pkill; builtin whence -p killall)" == '__TD_SHIM__/pkill'$'\n''__TD_SHIM__/killall' ]]; then
    if [[ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ]]; then builtin unset -f zsh /bin/zsh || :; fi
    _terminaldeck_wrap=1
    __TD_CLEAR__
    if [[ -n "$_terminaldeck_wrap" ]]; then : >| '__TD_SHIM__/shell/order-holds' || :; fi
    unset _terminaldeck_wrap
  elif [[ -e '__TD_SHIM__/shell/order-holds' ]]; then
    /bin/rm -f '__TD_SHIM__/shell/order-holds' || :
  fi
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
    /// After `emulate sh` in the person's file zsh reads its later files from the home folder, never from ZDOTDIR: ours would
    /// not run and ZDOTDIR would stay. It is left alone then; path_helper puts the folder first (PATH_HELPER_ROOT).
    private static let hold = #"""
case "$(builtin emulate)" in
  sh|ksh) unset _terminaldeck_zdotdir _terminaldeck_zdotdir_kind ;;
  *) _terminaldeck_zdotdir="${ZDOTDIR-}" _terminaldeck_zdotdir_kind="${ZDOTDIR+${(t)ZDOTDIR}}"
     ZDOTDIR='__TD_SHIM__/shell' ;;
esac
"""#
    /// An AI typed by hand in a zsh tab starts with what the app gives its own sessions; at the next prompt the tab is as before.
    private static let byHand = #"""
if [[ -o interactive && -z "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ]]; then
  function _terminaldeck_preexec {
    builtin emulate -L zsh
    case " ${(Q)${(z)3}} " in *[[:space:]/]claude[[:space:]]*|*[[:space:]/]codex[[:space:]]*|*[[:space:]/]gemini[[:space:]]*) ;; *) return 0 ;; esac
    [[ -r '__TD_SHIM__/shell/.zshenv' ]] || return 0
    typeset -g _terminaldeck_ai=1 _terminaldeck_zdotdir="${ZDOTDIR-}" _terminaldeck_zdotdir_kind="${ZDOTDIR+${(t)ZDOTDIR}}"
    export TERMINALDECK_USER_ZDOTDIR="${ZDOTDIR-}" ZDOTDIR='__TD_SHIM__/shell' PATH='__TD_SHIM__'":$PATH"
    [[ ! -r '__TD_SHIM__/paths/etc/paths' ]] || export PATH_HELPER_ROOT='__TD_SHIM__/paths'
  }
  function _terminaldeck_precmd {
    [[ -n "${_terminaldeck_ai-}" ]] || return 0
    builtin emulate -L zsh
    __TD_RESTORE__
    PATH="${PATH#'__TD_SHIM__':}"
    unset _terminaldeck_ai _terminaldeck_zdotdir _terminaldeck_zdotdir_kind TERMINALDECK_USER_ZDOTDIR PATH_HELPER_ROOT
  }
  typeset -ga preexec_functions precmd_functions
  preexec_functions+=(_terminaldeck_preexec); precmd_functions+=(_terminaldeck_precmd)
fi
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

"""# + person(".zshenv") + quiet(nested.replacingOccurrences(of: "__TD_CLEAR__", with: clear) + "\nif [[ -o login && ! -o interactive && -o rcs ]]; then\n" + hold + "\nfi")
        + "\n" + quiet(byHand.replacingOccurrences(of: "__TD_RESTORE__", with: restore))
    private static let zprofile = quiet(restore) + "\n" + person(".zprofile") + quiet(hold)
    private static let zlogin = quiet(restore + "\nunset _terminaldeck_zdotdir _terminaldeck_zdotdir_kind") + "\n" + person(".zlogin") + quiet(measure.replacingOccurrences(of: "__TD_CLEAR__", with: clear) + "\n" + front)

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

"""# + nested.replacingOccurrences(of: "__TD_CLEAR__", with: ":") + "\nif shopt -q login_shell; then\n" + front + "\nfi\n} 2>/dev/null"
}
