import Foundation

/// `pkill` and `killall` for the AIs in the sessions (27 Dec: one agent's `pkill -f "cat$" -u 501 -n` ended three other
/// sessions, because on a Mac everything after the pattern is one more pattern). The file stands in the shim folder, first
/// on every session's PATH; it lists what would be hit and stops nothing when Terminal Deck is among it.
/// It asks nothing of the app, so it works for sessions that live on after the app quit. Construction performs no I/O.
public enum BackendMacAppStopGuardScript {
    public enum Tool: String, CaseIterable, Sendable { case pkill, killall }

    /// The data folders whose session host is protected: this copy's own and the installed app's.
    public static func dataRoots(_ dataRoot: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> [String] {
        let own = URL(fileURLWithPath: dataRoot).standardizedFileURL
        var roots: [String] = []
        for path in [own.path, own.resolvingSymlinksInPath().path, home + "/Library/Application Support/terminaldeck"]
        where !roots.contains(path) { roots.append(path) }
        return roots
    }

    /// `real` stops, `lister` only lists. Tests hand in a harmless `real`.
    public static func make(_ tool: Tool, dataRoots: [String], real: String? = nil, lister: String? = nil) -> String {
        let q = BackendMacAppHandoffOpenShimScript.quote
        return (source + "\n").replacingOccurrences(of: "__TD_TOOL__", with: tool.rawValue)
            .replacingOccurrences(of: "__TD_REAL__", with: q(real ?? "/usr/bin/" + tool.rawValue))
            .replacingOccurrences(of: "__TD_LISTER__", with: q(lister ?? (tool == .pkill ? "/usr/bin/pgrep" : "/usr/bin/killall")))
            .replacingOccurrences(of: "__TD_ROOTS__", with: q(dataRoots.joined(separator: "\n")))
    }

    /// `sudo` gives its command an environment without the AIs' marks, so `sudo pkill` passed for the person's own. This file,
    /// beside the two, lets them look first and then hands everything over unchanged; it asks for nothing itself.
    public static func sudo(shim: String, real: String = "/usr/bin/sudo") -> String {
        (sudoSource + "\n").replacingOccurrences(of: "__TD_REAL__", with: BackendMacAppHandoffOpenShimScript.quote(real))
            .replacingOccurrences(of: "__TD_SHIM__", with: BackendMacAppHandoffOpenShimScript.quote(shim))
    }

    private static let sudoSource = #"""
#!/bin/sh
# Written by Terminal Deck at every start; an edit here is lost then.
#
# When an AI in a session runs sudo pkill or sudo killall, the guard beside this
# file looks first what that would stop. Everything else goes to the real sudo.
REAL='__TD_REAL__'
SHIM='__TD_SHIM__'
[ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ] || exec "$REAL" "$@"
[ -z "${TD_ORDERED:-}" ] || exec "$REAL" "$@"

# Past sudo's own options to the command. Only a refusal of the guard is a failure.
look() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --) shift; break ;;
      --user|--group|--host|--prompt|--chdir|--chroot|--close-from|--command-timeout|--other-user|--role|--type|--login-class|--auth-type)
        shift; [ "$#" -eq 0 ] || shift ;;
      --*) shift ;;
      -?*)
        # Letters that take a value: the rest of the word, or the next word.
        case "${1#-}" in *[aCcDghpRrTtUu]) NEXT=1 ;; *) NEXT= ;; esac
        case "${1#-}" in *[aCcDghpRrTtUu]?*) NEXT= ;; esac
        shift; [ -z "$NEXT" ] || [ "$#" -eq 0 ] || shift ;;
      TD_ORDERED=?*) return 0 ;;
      *=*) shift ;;
      *) break ;;
    esac
  done
  case "${1:-}" in
    pkill|/usr/bin/pkill|"$SHIM/pkill") TOOL=pkill ;;
    killall|/usr/bin/killall|"$SHIM/killall") TOOL=killall ;;
    *) return 0 ;;
  esac
  shift
  [ ! -x "$SHIM/$TOOL" ] || TERMINALDECK_ONLY_LOOK=1 "$SHIM/$TOOL" "$@"
}
look "$@" || exit 1
exec "$REAL" "$@"
"""#

    private static let source = #"""
#!/bin/sh
# Written by Terminal Deck at every start; an edit here is lost then.
#
# When an AI in a session runs __TD_TOOL__, this first lists what it would stop.
# If Terminal Deck itself or another session is among it, nothing is stopped.
# Everything else, and every doubt, goes to the real tool with the same
# arguments. A person's own command is never held back.

# Absolute, never a PATH lookup: this folder is first on PATH.
TOOL='__TD_TOOL__'
REAL='__TD_REAL__'
LISTER='__TD_LISTER__'
ROOTS='__TD_ROOTS__'

# sudo, beside this file, only asks: it hands over itself.
ONLY_LOOK=${TERMINALDECK_ONLY_LOOK:-}
unset TERMINALDECK_ONLY_LOOK
hand_over() {
  [ -z "$ONLY_LOOK" ] || exit 0
  exec "$REAL" "$@"
}

# A person's shell has none of the marks the AI programs set for their commands
# (Claude Code; Codex, two; Gemini). TD_ORDERED: the person ordered this.
[ -n "${CLAUDECODE:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}${GEMINI_CLI:-}" ] || hand_over "$@"
[ -z "${TD_ORDERED:-}" ] || hand_over "$@"

# The list, with the same arguments. pgrep spares itself and everything above it
# as pkill does, and this script becomes pkill later, so both see the same set.
would_stop() {
  if [ "$TOOL" = killall ]; then
    "$LISTER" -s "$@" </dev/null 2>/dev/null
    return
  fi
  # pkill takes a signal as its first argument only; pgrep knows none.
  case "${1:-}" in
    -[0-9]*) case "${1#-}" in *[!0-9]*) ;; *) shift ;; esac ;;
    -[A-Za-z][A-Za-z]*)
      NAME=$(printf '%s' "${1#-}" | /usr/bin/tr '[:lower:]' '[:upper:]')
      case "${NAME#SIG}" in
        HUP|INT|QUIT|ILL|TRAP|ABRT|EMT|FPE|KILL|BUS|SEGV|SYS|PIPE|ALRM|TERM|URG|STOP|TSTP|CONT|CHLD|TTIN|TTOU|IO|XCPU|XFSZ|VTALRM|PROF|WINCH|INFO|USR1|USR2) shift ;;
      esac ;;
  esac
  "$LISTER" "$@" </dev/null 2>/dev/null
}

# Signal 0 only asks whether a program runs.
[ "${1:-}" != "-0" ] || hand_over "$@"

FOUND=$(would_stop "$@") || hand_over "$@"
[ -n "$FOUND" ] || hand_over "$@"

# First line: how many programs. Then one line per part of Terminal Deck.
HITS=$({ printf '%s\n' "$FOUND" "==table=="; /bin/ps -axwwo pid=,ppid=,comm= 2>/dev/null; } |
  LC_ALL=C TD_ROOTS="$ROOTS" TD_SELF="$$" /usr/bin/awk '
    $0 == "==table==" { table = 1; next }
    !table && $1 ~ /^[0-9]+$/ { want[$1] = 1; next }
    !table { if (NF == 3 && $1 == "kill" && $3 ~ /^[0-9]+$/) want[$3] = 1; next }
    { pid = $1; parent[pid] = $2; line = $0; sub(/^ *[0-9]+ +[0-9]+ +/, "", line); name[pid] = line }
    function base(path) { sub(/^.*\//, "", path); sub(/^-/, "", path); return path }
    END {
      self = ENVIRON["TD_SELF"]
      if (!(self in parent)) exit
      count = split(ENVIRON["TD_ROOTS"], roots, "\n")
      for (pid in name) {
        if (name[pid] ~ /\/Terminal Deck\.app\/Contents\/MacOS\/TerminalDeckNative$/) app[pid] = 1
        for (i = 1; i <= count; i++)
          if (index(name[pid], roots[i] "/host/") == 1 && name[pid] ~ /\/(Terminal Deck|TerminalDeckNativeHelper)$/) host[pid] = 1
      }
      for (pid = self; pid > 1 && !(pid in above); pid = parent[pid]) above[pid] = 1
      for (pid in want) {
        if (!(pid in parent) || pid == self) continue
        total++
        if (pid in host) hits = hits "host " pid "\n"
        else if (pid in app) hits = hits "app " pid "\n"
        else if (pid in above) continue
        else if (parent[pid] in host) hits = hits "session " pid " " base(name[pid]) "\n"
        else if (parent[pid] in app && base(name[pid]) ~ /^(claude|codex|gemini)$/) hits = hits "session " pid " " base(name[pid]) "\n"
      }
      if (hits != "") printf "%d\n%s", total, hits
    }' 2>/dev/null)
[ -n "$HITS" ] || hand_over "$@"

TOTAL=
PARTS=
while read -r KIND PID NAME; do
  case "$KIND" in
    host) PART="Terminal Deck's session host, which carries every session (process $PID)" ;;
    app) PART="the Terminal Deck app (process $PID)" ;;
    session)
      FOLDER=$(/usr/sbin/lsof -n -P -a -p "$PID" -d cwd -Fn </dev/null 2>/dev/null | /usr/bin/sed -n 's/^n.*\/\([^/]\{1,\}\)$/\1/p')
      PART="the $NAME session${FOLDER:+ in \"$FOLDER\"} (process $PID)" ;;
    *) TOTAL=$KIND; continue ;;
  esac
  PARTS="${PARTS:+$PARTS, }$PART"
done <<TD_END
$HITS
TD_END

if [ "$TOTAL" = 1 ]; then TOTAL='1 program'; else TOTAL="$TOTAL programs"; fi
printf '%s\n' "Nothing was stopped: this $TOOL matched $TOTAL, among them $PARTS; on a Mac the options must stand before the pattern ($TOOL [options] pattern), and your own process is ended by its pid (kill <pid>)." >&2
exit 1
"""#
}
