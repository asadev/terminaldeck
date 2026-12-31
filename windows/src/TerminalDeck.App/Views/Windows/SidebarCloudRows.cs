using TerminalDeck.Core.Cloud;

namespace TerminalDeck.App.Shell;

// The side panel's session rows (DESIGN-SESSION-ROWS.md SR-1 to SR-8, which replaces DESIGN-WINDOWS-CLOUD.md section 4's
// row): a row is a thin outline type icon and the session's name, one line; the small orange dot only when the session
// needs him. Sessions on his other machines join the same "Sessions" list, one row per session, never twice. Plain .NET
// (no window): the rules are tested in Core.Tests.

/// One session on another of his machines, as the side panel lists it. `Ref` routes (never shown); `MachineName` and
/// `MachineOn` are for the session's own page ("Runs on Mac mini"), never drawn on the row.
public sealed record SidebarCloudRow(string Ref, string? SessionId, string Name, bool Chat, string MachineName, bool MachineOn, bool NeedsYou, double LastUsedAt, string State = "", string Folder = "", string Platform = "");

public static class SidebarRowLook
{
  /// Segoe Fluent Icons, outline: Message (a plain speech bubble) and CommandPrompt.
  public const string ChatGlyph = "", TerminalGlyph = "";
  public const double GlyphSize = 14;
  public static string Glyph(bool chat) => chat ? ChatGlyph : TerminalGlyph;
  /// The one state the row still shows: the session waits for an approval or an answer.
  public static bool NeedsYou(string? state) => (state ?? "").ToLowerInvariant() is "waiting" or "needs-input" or "needs attention" or "held" or "needs_input" or "approval";
}

public static class SidebarCloudRows
{
  public const string Untitled = "Untitled session";
  public static bool IsHoot(string? kind, string? id) => string.Equals(kind, "hoot", StringComparison.OrdinalIgnoreCase) ||
    string.Equals(id, "hoot", StringComparison.OrdinalIgnoreCase) || id?.StartsWith("hoot-", StringComparison.OrdinalIgnoreCase) == true;
  public static bool Shows(bool deviceOn, bool readable, bool hoot) => !hoot && (deviceOn || readable);

  /// This PC's rows: every listed session ONCE, in the order given, whichever window or tab strip holds it.
  public static IEnumerable<T> LocalRows<T>(IEnumerable<T> sessions, Func<T, string> id, Func<T, bool> listed) =>
    sessions.Where(session => listed(session) && !IsHoot(null, id(session))).DistinctBy(id);

  /// The other machines' rows to list. A session shows ONCE: a row of this PC (its own, `Mine`), a row whose session is
  /// already in the side panel here (`localIds`: a live tab or a session moved here) and a second copy of the same session
  /// are left out. Newest use first.
  public static IReadOnlyList<SidebarCloudRow> From(IEnumerable<CloudSessionsRead.Row> others, IReadOnlyDictionary<string, CloudSessionsRead.Machine> machines, IEnumerable<string> localIds)
  {
    var local = new HashSet<string>(localIds, StringComparer.Ordinal);
    var seenRefs = new HashSet<string>(StringComparer.Ordinal);
    var seenSessions = new HashSet<string>(StringComparer.Ordinal);
    var rows = new List<SidebarCloudRow>();
    foreach (var row in others.OrderByDescending(r => r.LastUsedAt ?? 0))
    {
      if (row.Mine == true || string.IsNullOrEmpty(row.Ref) || row.ClosedAt is not null) continue;
      var machine = row.Machine is { } m && machines.TryGetValue(m, out var known) ? known : null;
      var on = machine?.On ?? row.MachineOn ?? false;
      if (!Shows(on, row.Readable == true && !string.Equals(row.Ai, "shell", StringComparison.OrdinalIgnoreCase), IsHoot(row.Kind, row.SessionId))) continue;
      if (row.SessionId is { Length: > 0 } sid && (local.Contains(sid) || !seenSessions.Add(sid))) continue;
      if (!seenRefs.Add(row.Ref)) continue;
      var machineName = FirstText(machine?.Name, row.MachineName) ?? "another computer";
      rows.Add(new(row.Ref, row.SessionId, TerminalDeck.Core.Sessions.SessionDisplayNames.For(FirstText(row.Name) ?? Untitled), IsChat(row.Kind), ReachMachineName(machineName), on, on && SidebarRowLook.NeedsYou(row.Status), row.LastUsedAt ?? 0, row.Status ?? "", row.Project?.Name ?? "", machine?.Platform ?? ""));
    }
    return rows;
  }

  /// 19 Nov free plan: a free account has no Cloud copy of its sessions; the side panel lists the sessions running on
  /// its other computers that are online now, read live through the relay (each computer's own `sessions` list, as the
  /// phones read it). `Ref` is "live:" + the connection + "/" + the session. As the Mac's NativeRemoteSessionRows.liveOthers
  /// (lane/mac-free-tier bca95ea42): one row per running session not already here; computers in a fixed order, each
  /// computer's sessions as it lists them; the name is the title, else the folder's name, else "Session".
  public const string LivePrefix = "live:";
  public sealed record LiveComputer(string Connection, string Name, string Platform, IReadOnlyList<System.Text.Json.JsonElement> Sessions);
  public static IReadOnlyList<SidebarCloudRow> FromLive(IEnumerable<LiveComputer> computers, IEnumerable<string> localIds)
  {
    var local = new HashSet<string>(localIds, StringComparer.Ordinal);
    var seen = new HashSet<string>(StringComparer.Ordinal);
    var rows = new List<SidebarCloudRow>();
    foreach (var computer in computers.OrderBy(c => c.Connection, StringComparer.Ordinal))
      foreach (var session in computer.Sessions)
      {
        var id = Text(session, "id");
        if (id is not { Length: > 0 } || local.Contains(id) || Text(session, "status") is "exited" or "ended" ||
          !Shows(true, false, IsHoot(Text(session, "kind"), id))) continue;
        if (session.TryGetProperty("exitCode", out var exit) && exit.ValueKind == System.Text.Json.JsonValueKind.Number) continue;
        if (!seen.Add(id)) continue;
        var chat = session.TryGetProperty("chat", out var flag) && flag.ValueKind == System.Text.Json.JsonValueKind.True;
        var last = session.TryGetProperty("lastActivityAt", out var at) && at.ValueKind == System.Text.Json.JsonValueKind.Number && at.TryGetDouble(out var value) ? value : 0;
        var status = Text(session, "status") ?? "";
        var cwd = Text(session, "cwd") ?? "";
        var folder = cwd.TrimEnd('/', '\\').Split('/', '\\').LastOrDefault() ?? "";
        rows.Add(new(LivePrefix + computer.Connection + "/" + id, id, FirstText(Text(session, "title"), folder) ?? "Session", chat, ReachMachineName(computer.Name), true,
          SidebarRowLook.NeedsYou(status), last, status, cwd, computer.Platform));
      }
    return rows;
  }
  /// The connection a live row belongs to ("live:<connection>/<session>"), or null for a Cloud row.
  public static string? LiveConnection(SidebarCloudRow row) =>
    row.Ref.StartsWith(LivePrefix, StringComparison.Ordinal) && row.SessionId is { Length: > 0 } session && row.Ref.EndsWith("/" + session, StringComparison.Ordinal)
      ? row.Ref[LivePrefix.Length..^(session.Length + 1)] : null;
  private static string? Text(System.Text.Json.JsonElement value, string field) =>
    value.ValueKind == System.Text.Json.JsonValueKind.Object && value.TryGetProperty(field, out var found) && found.ValueKind == System.Text.Json.JsonValueKind.String ? found.GetString() : null;

  /// "chat" and Hoot's chat are chats; a terminal, a shell or an agent's terminal is a terminal.
  public static bool IsChat(string? kind) => (kind ?? "").ToLowerInvariant() is "chat" or "hoot" or "appchat";

  private static string ReachMachineName(string name)
  {
    var text = name.Trim();
    if (text.EndsWith(".local", StringComparison.OrdinalIgnoreCase) && text.Length > 6) text = text[..^6];
    return text;
  }

  private static string? FirstText(params string?[] values) => values.Select(v => v?.Trim()).FirstOrDefault(v => !string.IsNullOrEmpty(v));
}
