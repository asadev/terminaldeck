using System.Collections.Concurrent;
using System.Text.Json;
using TerminalDeck.Core.Hooks;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class RecoveredProviderActivityTests : IDisposable
{
  private readonly string folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "td-recovered-status-" + Guid.NewGuid().ToString("N"))).FullName;
  private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeMilliseconds(10000);
  private static SessionRecord Session(string id = "one", string provider = "claude") =>
    new(new(id, provider, "synthetic-project", "Test"), "lease", SessionState.Running, CreatedAt: 5000);

  [Theory]
  [InlineData("claude", "UserPromptSubmit")]
  [InlineData("codex", "PreToolUse")]
  [InlineData("gemini", "BeforeTool")]
  public void ReopeningRestoresEveryProvidersWorkingHookWithoutNewOutput(string provider, string name)
  {
    var row = Session(Guid.NewGuid().ToString(), provider); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    Save(row, name, Now.AddMilliseconds(-1));
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now);
    Assert.Equal("working", ProviderHookProjection.Desktop(row, events[row.Definition.Id]));
    Assert.Equal("working", ProviderHookProjection.Phone(row, events[row.Definition.Id]));
  }

  [Theory]
  [InlineData("PermissionRequest", -1, "claude", "needs-input")]
  [InlineData("Stop", -1, "claude", "completed")]
  public void SavedAttentionAndCompletionAreKeptRatherThanInventingBusy(string name, int offset, string provider, string expected)
  {
    var row = Session(Guid.NewGuid().ToString(), provider); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    Save(row, name, Now.AddMilliseconds(offset));
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now);
    Assert.Equal(expected, ProviderHookProjection.Desktop(row, events[row.Definition.Id]));
  }

  [Theory]
  [InlineData("PreToolUse", -6000, "claude")]
  [InlineData("PreToolUse", 10000, "claude")]
  [InlineData("NotAProviderEvent", -1, "claude")]
  [InlineData("PreToolUse", -1, "codex")]
  public void SavedStatusMustMatchThisSessionProviderLifetimeAndKnownEvent(string name, int offset, string savedProvider)
  {
    var row = Session(Guid.NewGuid().ToString()); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    Save(row, name, Now.AddMilliseconds(offset), savedProvider);
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now);
    Assert.Empty(events);
  }

  [Fact]
  public void ASnapshotOfAnotherSessionCannotTransferStatus()
  {
    var row = Session(Guid.NewGuid().ToString()); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    File.WriteAllBytes(Path.Combine(folder, row.Definition.Id + ".json"), JsonSerializer.SerializeToUtf8Bytes(new
    { provider = "claude", @event = "PreToolUse", deckSession = Guid.NewGuid().ToString(), at = Now }));
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now); Assert.Empty(events);
    Save(row, "PreToolUse", Now.AddMilliseconds(-1));
    RecoveredProviderActivity.SeedSaved(events, [row with { State = SessionState.Exited }], folder, Now); Assert.Empty(events);
  }

  [Fact]
  public void ANewerLiveHookWinsOverSavedStatusAndOversizedFilesAreIgnored()
  {
    var row = Session(Guid.NewGuid().ToString()); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    var live = new ProviderHookEvent("claude", "PermissionRequest", row.Definition.Id, null, null, Now);
    Save(row, "PreToolUse", Now.AddMilliseconds(-1)); events[row.Definition.Id] = live;
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now); Assert.Same(live, events[row.Definition.Id]);
    events.Clear(); File.WriteAllText(Path.Combine(folder, row.Definition.Id + ".json"), new string('x', 33 * 1024));
    RecoveredProviderActivity.SeedSaved(events, [row], folder, Now); Assert.Empty(events);
  }

  private void Save(SessionRecord row, string name, DateTimeOffset at, string? provider = null) =>
    File.WriteAllBytes(Path.Combine(folder, row.Definition.Id + ".json"), JsonSerializer.SerializeToUtf8Bytes(new
    { provider = provider ?? row.Definition.Provider, @event = name, deckSession = row.Definition.Id, conversation = row.Definition.ConversationId, folder = row.Definition.Cwd, at }));

  [Theory]
  [InlineData(true, "working", "working")]
  [InlineData(false, "ready", "idle")]
  public void FirstClientViewUsesTheKeepersKnownLiveStatus(bool busy, string desktop, string phone)
  {
    var row = Session(); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    RecoveredProviderActivity.Seed(events, [row], [new("one", "claude", "Test", ProviderBusy: busy)], Now);
    Assert.Equal(desktop, ProviderHookProjection.Desktop(row, events["one"]));
    Assert.Equal(phone, ProviderHookProjection.Phone(row, events["one"]));
  }

  [Fact]
  public void UnknownAndUnrelatedProgramsDoNotInventStatus()
  {
    var row = Session(); var events = new ConcurrentDictionary<string, ProviderHookEvent>();
    RecoveredProviderActivity.Seed(events, [row], [new("one", "claude", "Test"), new("other", "claude", "Other", ProviderBusy: true), new("one", "codex", "Wrong provider", ProviderBusy: true)], Now);
    Assert.Empty(events);
    RecoveredProviderActivity.Seed(events, [row with { State = SessionState.Exited }], [new("one", "claude", "Test", ProviderBusy: true)], Now);
    RecoveredProviderActivity.Seed(events, [row with { Definition = row.Definition with { Purpose = "sign-in" } }], [new("one", "claude", "Test", ProviderBusy: true)], Now);
    RecoveredProviderActivity.Seed(events, [row], [new("one", "claude", "Test", ProviderBusy: true)], Now.AddSeconds(-6));
    Assert.Empty(events);
  }

  [Fact]
  public void ARealHookThatArrivesDuringRecoveryWins()
  {
    var row = Session(); var newer = new ProviderHookEvent("claude", "PermissionRequest", "one", null, null, Now.AddMilliseconds(1));
    var events = new ConcurrentDictionary<string, ProviderHookEvent>(); events["one"] = newer;
    RecoveredProviderActivity.Seed(events, [row], [new("one", "claude", "Test", ProviderBusy: true)], Now);
    Assert.Same(newer, events["one"]);
    Assert.Equal("needs-input", ProviderHookProjection.Desktop(row, events["one"]));
  }
  public void Dispose() => Directory.Delete(folder, true);
}
