using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class ExternalSessionExitTests
{
  [Theory]
  [InlineData("claude")]
  [InlineData("codex")]
  [InlineData("gemini")]
  public async Task ExternalExitResumesTheSameTabAndConversationOnce(string provider)
  {
    var store = new MemoryState<SessionLedger>(); var process = new FakeProcessKeeper(); var keeper = new SessionKeeper(store, process);
    var definition = new SessionDefinition(Guid.NewGuid().ToString(), provider, "C:/sample", "Sample", ConversationId: Guid.NewGuid().ToString(), InitialPrompt: "Only once");
    var first = await keeper.CreateAsync(definition);
    process.Observations[definition.Id] = new(ProcessPresence.Dead); process.Calls.Clear();
    await keeper.RestoreWorkerReplayAsync(definition.Id, first.LeaseIdentity!, "last readable words", true, 1);
    var next = keeper.Get(definition.Id);
    Assert.Equal(SessionState.Running, next.State); Assert.Equal(definition.Id, next.Definition.Id); Assert.Equal(definition.ConversationId, next.Definition.ConversationId);
    Assert.Null(next.Definition.InitialPrompt); Assert.NotEqual(first.CreationKey, next.CreationKey); Assert.Equal("last readable words", next.ReplayPrefix); Assert.Null(next.ExitCode);
    Assert.Equal(new[] { "observe:" + definition.Id, "resume:" + definition.Id }, process.Calls);
    await keeper.RestoreWorkerReplayAsync(definition.Id, first.LeaseIdentity!, "stale exit", true, 1);
    Assert.Equal(next, keeper.Get(definition.Id)); Assert.Equal(2, process.Leases.Count);
    await keeper.RestoreWorkerReplayAsync(definition.Id, next.LeaseIdentity!, "continued", false, null);
    Assert.Equal("last readable wordscontinued", keeper.Get(definition.Id).Replay);
  }

  [Fact]
  public async Task ExplicitCloseIsSavedBeforeQuitAndNeverRestartsFromALateExit()
  {
    var store = new MemoryState<SessionLedger>(); var process = new FakeProcessKeeper(); var keeper = new SessionKeeper(store, process);
    var definition = new SessionDefinition(Guid.NewGuid().ToString(), "codex", "C:/sample", "Sample", ConversationId: Guid.NewGuid().ToString());
    var first = await keeper.CreateAsync(definition);
    await keeper.StopAsync(definition.Id, keeper.Instance); process.Calls.Clear();
    Assert.True(keeper.Get(definition.Id).CloseRequested);
    await keeper.RestoreWorkerReplayAsync(definition.Id, first.LeaseIdentity!, "last", true, 0);
    await new SessionKeeper(store, process).RecoverAsync();
    Assert.Equal(SessionState.Exited, keeper.Get(definition.Id).State); Assert.Empty(process.Calls); Assert.Single(process.Leases);
  }

  [Fact]
  public async Task AnUnknownLeaseIsAdoptedInsteadOfStartingAnotherProgram()
  {
    var process = new FakeProcessKeeper(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var definition = new SessionDefinition(Guid.NewGuid().ToString(), "codex", "C:/sample", "Sample", ConversationId: Guid.NewGuid().ToString());
    var first = await keeper.CreateAsync(definition); process.Calls.Clear();
    process.Observations[definition.Id] = new(ProcessPresence.Unknown, first.LeaseIdentity);
    await keeper.RestoreWorkerReplayAsync(definition.Id, first.LeaseIdentity!, "saved", true, 1);
    Assert.Equal(SessionState.Held, keeper.Get(definition.Id).State); Assert.Single(process.Leases); Assert.Single(process.Calls);
  }
}
