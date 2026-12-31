using System.Collections.Concurrent;
using TerminalDeck.Core.Hooks;
using TerminalDeck.Core.Notifications;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class RecoveredProviderNoticeTests
{
  private static readonly DateTimeOffset At = DateTimeOffset.FromUnixTimeMilliseconds(10000);
  private static SessionRecord Session(string provider = "claude") => new(new("synthetic-session", provider, "synthetic-project", "Review session"),
    "synthetic-lease", SessionState.Running, CreatedAt: 5000);
  private static ProviderHookEvent Hook(string name = "PermissionRequest", string provider = "claude") => new(provider, name,
    "synthetic-session", null, null, At);
  private static KeyValuePair<string, ProviderHookEvent> Recovered(ProviderHookEvent observed) => new("synthetic-session", observed);

  [Theory]
  [InlineData("claude", "PermissionRequest")]
  [InlineData("claude", "Notification")]
  [InlineData("gemini", "Notification")]
  public async Task ARecoveredWaitingSessionCanNotifyOnceAfterTheSilentStartupBaseline(string provider, string name)
  {
    var row = Session(provider); var observed = Hook(name, provider); var cache = new ConcurrentDictionary<string, ProviderHookEvent>();
    cache[row.Definition.Id] = observed; var sink = new Sink(); var owner = new SessionNotifications(new MemoryState<NotificationPreferences>(), sink, () => false);
    await owner.ObserveAsync(new(row.Definition.Id, row.Definition.Title, false, true)); Assert.Empty(sink.Notices);
    var notices = RecoveredProviderActivity.WaitingNotices([row], [Recovered(observed)], cache);
    var notice = Assert.Single(notices); Assert.Equal("needs-you", notice.Kind); Assert.Equal(row.Definition.Title, notice.Title); Assert.Equal(At, notice.At);
    await owner.NotifyAsync(notice); await owner.NotifyAsync(Assert.Single(RecoveredProviderActivity.WaitingNotices([row], [Recovered(observed)], cache)));
    Assert.Single(sink.Notices); Assert.StartsWith("recovered-wait:" + row.Definition.Id + ":", notice.Id);
  }

  [Theory]
  [InlineData("Stop")]
  [InlineData("BeforeAgent")]
  [InlineData("SessionStart")]
  [InlineData("SessionEnd")]
  public void BusyFinishedAndOrdinaryRecoveredStatusDoesNotBecomeANewNotice(string name)
  {
    var observed = Hook(name); var cache = new Dictionary<string, ProviderHookEvent> { ["synthetic-session"] = observed };
    Assert.Empty(RecoveredProviderActivity.WaitingNotices([Session()], [Recovered(observed)], cache));
  }

  [Theory]
  [InlineData("Stop")]
  [InlineData("PreToolUse")]
  [InlineData("PermissionRequest")]
  public void ARealHookThatChangesTheCacheDuringStartupSupersedesTheRecoveredNotice(string name)
  {
    var recovered = Hook(); var cache = new Dictionary<string, ProviderHookEvent> { ["synthetic-session"] = recovered with { Event = name, At = At.AddTicks(1) } };
    Assert.Empty(RecoveredProviderActivity.WaitingNotices([Session()], [Recovered(recovered)], cache));
    cache["synthetic-session"] = recovered with { };
    Assert.Empty(RecoveredProviderActivity.WaitingNotices([Session()], [Recovered(recovered)], cache));
  }

  [Fact]
  public void SessionIdentityProviderLifetimeAndRunningOrdinaryStateMustAllMatch()
  {
    var row = Session(); var waiting = Hook();
    var cases = new[] {
      (Row: row with { State = SessionState.Exited }, Hook: waiting),
      (Row: row with { Definition = row.Definition with { Purpose = "sign-in" } }, Hook: waiting),
      (Row: row with { Definition = row.Definition with { Provider = "codex" } }, Hook: waiting),
      (Row: row, Hook: waiting with { SessionId = "other-session" }),
      (Row: row, Hook: waiting with { At = At.AddSeconds(-6) })
    };
    foreach (var value in cases)
    {
      var cache = new Dictionary<string, ProviderHookEvent> { ["synthetic-session"] = value.Hook };
      Assert.Empty(RecoveredProviderActivity.WaitingNotices([value.Row], [Recovered(value.Hook)], cache));
    }
  }

  [Theory]
  [InlineData(false, false, true, 0)]
  [InlineData(true, true, true, 0)]
  [InlineData(true, false, true, 1)]
  [InlineData(true, true, false, 1)]
  public async Task RecoveredWaitingNoticesUseExistingPreferencesAndAwayRules(bool needsYou, bool focused, bool onlyAway, int expected)
  {
    var observed = Hook(); var cache = new Dictionary<string, ProviderHookEvent> { ["synthetic-session"] = observed };
    var sink = new Sink(); var preferences = new MemoryState<NotificationPreferences> { Value = new(NeedsYou: needsYou, OnlyWhenAway: onlyAway, PlaySound: false) };
    var owner = new SessionNotifications(preferences, sink, () => focused);
    foreach (var notice in RecoveredProviderActivity.WaitingNotices([Session()], [Recovered(observed)], cache)) await owner.NotifyAsync(notice);
    Assert.Equal(expected, sink.Notices.Count); Assert.All(sink.Sounds, sound => Assert.Equal("none", sound));
  }

  private sealed class Sink : ISessionNotificationSink
  {
    public List<SessionNotice> Notices { get; } = [];
    public List<string> Sounds { get; } = [];
    public ValueTask ShowAsync(SessionNotice notice, string sound, CancellationToken ct)
    { Notices.Add(notice); Sounds.Add(sound); return ValueTask.CompletedTask; }
  }
}
