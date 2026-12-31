using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Json;
using TerminalDeck.Core.Hooks;
using TerminalDeck.Core.Notifications;

namespace TerminalDeck.Core.Sessions;

// The keeper has observed the exact live provider program before a reopened
// client receives its first hook. Seed only that first view; actual hooks win.
public static class RecoveredProviderActivity
{
  private sealed record SavedHook(string? Provider, string? Event, string? DeckSession, string? Conversation, string? Folder, DateTimeOffset? At);
  private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { MaxDepth = 8 };

  // Hooks keep only their bounded observation, even while no client listens.
  // Read the exact running session's file; never scan another session/folder.
  public static void SeedSaved(ConcurrentDictionary<string, ProviderHookEvent> events, IEnumerable<SessionRecord> sessions,
    string observationsFolder, DateTimeOffset observedAt)
  {
    try { if (!Directory.Exists(observationsFolder) || (File.GetAttributes(observationsFolder) & FileAttributes.ReparsePoint) != 0) return; }
    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
    { System.Diagnostics.Trace.TraceWarning("The saved provider observations could not be opened."); return; }
    foreach (var session in sessions.Where(s => s.State == SessionState.Running && s.Definition.Purpose is null))
    {
      if (!Guid.TryParse(session.Definition.Id, out var id)) continue;
      try
      {
        var file = new FileInfo(Path.Combine(observationsFolder, id.ToString("D") + ".json"));
        if (!file.Exists || file.Length > 32 * 1024 || (file.Attributes & FileAttributes.ReparsePoint) != 0) continue;
        using var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (stream.Length > 32 * 1024) continue;
        var bytes = new byte[checked((int)stream.Length)]; stream.ReadExactly(bytes);
        var saved = JsonSerializer.Deserialize<SavedHook>(bytes, Json);
        if (saved is not { At: { } at, Provider: { } provider, Event: { } name } ||
          !Guid.TryParse(saved.DeckSession, out var source) || source != id || provider != session.Definition.Provider ||
          !ProviderHooks.Events.TryGetValue(provider, out var known) || !known.Contains(name) ||
          !Bounded(saved.Conversation) || !Bounded(saved.Folder) ||
          at.ToUnixTimeMilliseconds() < session.CreatedAt || at > observedAt.AddSeconds(5)) continue;
        events.TryAdd(session.Definition.Id, new(provider, name, session.Definition.Id,
          saved.Conversation, saved.Folder, at));
      }
      catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException or InvalidOperationException)
      { System.Diagnostics.Trace.TraceWarning("A saved provider observation could not be read; live observations remain available."); }
    }
  }
  private static bool Bounded(string? value) => value is null || value.Length <= 4096 && !value.Any(char.IsControl);

  // Reopening must surface a still-waiting recovered session once, even though
  // ordinary notification transition tracking deliberately starts silently.
  // Keep the original observation identity: any real hook that supersedes it
  // wins, including a second waiting event received during startup.
  public static IReadOnlyList<SessionNotice> WaitingNotices(IEnumerable<SessionRecord> sessions,
    IEnumerable<KeyValuePair<string, ProviderHookEvent>> recovered, IReadOnlyDictionary<string, ProviderHookEvent> current)
  {
    var rows = sessions.ToDictionary(s => s.Definition.Id, StringComparer.Ordinal);
    var notices = new List<SessionNotice>();
    foreach (var (id, observation) in recovered)
    {
      if (observation.Event is not ("Notification" or "PermissionRequest") || observation.SessionId != id ||
        !rows.TryGetValue(id, out var row) || row.State != SessionState.Running || row.Definition.Purpose is not null ||
        row.Definition.Provider != observation.Provider || !ProviderHooks.Events.TryGetValue(observation.Provider, out var known) ||
        !known.Contains(observation.Event) || observation.At.ToUnixTimeMilliseconds() < row.CreatedAt ||
        !current.TryGetValue(id, out var latest) || !ReferenceEquals(latest, observation)) continue;
      var noticeId = "recovered-wait:" + id + ":" + observation.Event + ":" + observation.At.UtcTicks.ToString(CultureInfo.InvariantCulture);
      notices.Add(new(noticeId, id, "needs-you", row.Definition.Title, "Open the session to answer.", observation.At));
    }
    return notices;
  }

  public static void Seed(ConcurrentDictionary<string, ProviderHookEvent> events, IEnumerable<SessionRecord> sessions,
    IEnumerable<SessionActivity> activity, DateTimeOffset observedAt)
  {
    var rows = sessions.ToDictionary(s => s.Definition.Id, StringComparer.Ordinal);
    foreach (var live in activity)
    {
      if (live.ProviderBusy is not bool busy || !rows.TryGetValue(live.Id, out var session) ||
        session.State != SessionState.Running || session.Definition.Purpose is not null ||
        session.Definition.Provider is not ("claude" or "codex" or "gemini") || live.Provider != session.Definition.Provider ||
        observedAt.ToUnixTimeMilliseconds() < session.CreatedAt) continue;
      events.TryAdd(live.Id, new(live.Provider, busy ? "BeforeAgent" : "SessionStart", live.Id,
        session.Definition.ConversationId, session.Definition.Cwd, observedAt));
    }
  }
}
