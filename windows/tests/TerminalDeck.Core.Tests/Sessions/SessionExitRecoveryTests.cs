using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

// A Windows durable worker outlives its provider and keeps the final frame.
// Unlike the generic process fake, it stays Live until its exact lease quits.
public sealed class SessionExitRecoveryTests
{
  private static SessionDefinition Definition(string provider = "codex") => new(Guid.NewGuid().ToString(), provider,
    "C:/synthetic-project", "Synthetic session", ConversationId: Guid.NewGuid().ToString(), InitialPrompt: "Send this once only");

  [Theory]
  [InlineData("claude")]
  [InlineData("codex")]
  [InlineData("gemini")]
  public async Task AnEmptyButLiveFrameWorkerIsRetiredBeforeItsReplacementStarts(string provider)
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var definition = Definition(provider); var original = await keeper.CreateAsync(definition);
    process.FinishProvider(original.CreationKey); process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(definition.Id, original.CreationKey, "final synthetic frame", true, 7);

    var resumed = keeper.Get(definition.Id);
    Assert.Equal(SessionState.Running, resumed.State); Assert.NotEqual(original.CreationKey, resumed.CreationKey);
    Assert.Equal(definition.ConversationId, resumed.Definition.ConversationId); Assert.Null(resumed.Definition.InitialPrompt);
    Assert.False(process.Workers[original.CreationKey].Alive); Assert.Equal(2, process.Workers.Count);
    Assert.Equal(1, process.Calls.Count(call => call == "quit:" + original.CreationKey));
    Assert.True(process.Calls.IndexOf("quit:" + original.CreationKey) < process.Calls.IndexOf("ensure:" + resumed.CreationKey));
    Assert.Equal("final synthetic frame", resumed.ReplayPrefix); Assert.Null(resumed.ExitCode);
    Assert.False(resumed.RestartAfterExit);

    await keeper.RestoreWorkerReplayAsync(definition.Id, original.CreationKey, "late obsolete exit", true, 7);
    Assert.Equal(resumed, keeper.Get(definition.Id)); Assert.Equal(2, process.Workers.Count);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task ALostQuitReplyFollowedByADeadLeaseDoesNotBlockUnrelatedRecovery(bool timeout)
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses(); var keeper = new SessionKeeper(store, process);
    var closing = await keeper.CreateAsync(Definition()); var unrelated = await keeper.CreateAsync(Definition());
    process.BeforeQuit = key => Assert.True(store.Value!.Sessions.Single(row => row.CreationKey == key).CloseRequested);
    process.LoseNextQuitReply = true; process.QuitReplyTimesOut = timeout;
    var failure = await Record.ExceptionAsync(() => keeper.StopAsync(closing.Definition.Id, keeper.Instance).AsTask());
    Assert.True(failure is null or IOException or TimeoutException); Assert.False(process.Workers[closing.CreationKey].Alive);
    Assert.True(keeper.Get(closing.Definition.Id).CloseRequested); process.Calls.Clear();

    var recovered = new SessionKeeper(store, process); await recovered.RecoverAsync();

    Assert.Equal(SessionState.Exited, recovered.Get(closing.Definition.Id).State);
    Assert.True(recovered.Get(closing.Definition.Id).CloseRequested);
    Assert.Equal(SessionState.Running, recovered.Get(unrelated.Definition.Id).State);
    Assert.Equal(unrelated.CreationKey, recovered.Get(unrelated.Definition.Id).CreationKey);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("quit:", StringComparison.Ordinal));
    Assert.Equal(2, process.Workers.Count);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task ALostEndedWorkerRetirementReplyStillResumesAfterTheOldLeaseIsProvenDead(bool timeout)
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var started = await keeper.CreateAsync(Definition()); process.FinishProvider(started.CreationKey);
    process.LoseNextQuitReply = true; process.QuitReplyTimesOut = timeout;

    await keeper.RestoreWorkerReplayAsync(started.Definition.Id, started.CreationKey, "final frame", true, 1);

    Assert.Equal(SessionState.Running, keeper.Get(started.Definition.Id).State);
    Assert.NotEqual(started.CreationKey, keeper.Get(started.Definition.Id).CreationKey);
    Assert.False(process.Workers[started.CreationKey].Alive); Assert.Equal(2, process.Workers.Count);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task ARecoveredPendingCloseWithALostQuitReplyDoesNotBlockAnotherSession(bool timeout)
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses(); var original = new SessionKeeper(store, process);
    var closing = await original.CreateAsync(Definition()); var unrelated = await original.CreateAsync(Definition());
    store.Value = store.Value! with { Sessions = store.Value.Sessions.Select(row => row.Definition.Id == closing.Definition.Id
      ? row with { State = SessionState.Held, CloseRequested = true } : row).ToArray() };
    process.LoseNextQuitReply = true; process.QuitReplyTimesOut = timeout;

    var recovered = new SessionKeeper(store, process); await recovered.RecoverAsync();

    Assert.Equal(SessionState.Exited, recovered.Get(closing.Definition.Id).State);
    Assert.Equal(SessionState.Running, recovered.Get(unrelated.Definition.Id).State);
    Assert.Equal(unrelated.CreationKey, recovered.Get(unrelated.Definition.Id).CreationKey);
    Assert.Equal(2, process.Workers.Count);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task ClosingAHeldPendingAccountChangeCannotLaunchItsDestinationOnRecovery(bool rollback)
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses(); var original = new SessionKeeper(store, process);
    var started = await original.CreateAsync(Definition());
    var destination = started.Definition with { AccountId = Guid.NewGuid().ToString("N"), AccountHome = Guid.NewGuid().ToString("N") };
    store.Value = store.Value! with { Sessions = [started with { State = SessionState.Held, PendingAccount = destination,
      PendingAccountSwitch = Guid.NewGuid().ToString("N"), AccountRollback = rollback }] };
    var keeper = new SessionKeeper(store, process);

    await keeper.StopAsync(started.Definition.Id, keeper.Instance);
    var closed = keeper.Get(started.Definition.Id);
    Assert.True(closed.CloseRequested); Assert.Equal(SessionState.Exited, closed.State);
    Assert.Null(closed.PendingAccount); Assert.Null(closed.PendingAccountSwitch); Assert.False(closed.AccountRollback);
    process.Calls.Clear(); await new SessionKeeper(store, process).RecoverAsync();

    Assert.Single(process.Workers); Assert.False(process.Workers[started.CreationKey].Alive);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("ensure:", StringComparison.Ordinal));
    Assert.Equal(SessionState.Exited, store.Value!.Sessions.Single().State);
  }

  [Fact]
  public async Task ClosingAHeldLostLaunchReplyFindsAndStopsTheExactWorkerEvenWithoutASavedLease()
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses { LoseNextLaunchReply = true };
    var keeper = new SessionKeeper(store, process); var definition = Definition();
    await Assert.ThrowsAsync<IOException>(() => keeper.CreateAsync(definition).AsTask());
    var held = keeper.Get(definition.Id); Assert.Equal(SessionState.Held, held.State); Assert.Null(held.LeaseIdentity);
    Assert.True(process.Workers[held.CreationKey].Alive);
    process.BeforeQuit = _ => Assert.True(store.Value!.Sessions.Single().CloseRequested);

    await keeper.StopAsync(definition.Id, keeper.Instance);
    await new SessionKeeper(store, process).RecoverAsync();

    Assert.True(store.Value!.Sessions.Single().CloseRequested); Assert.Equal(SessionState.Exited, store.Value.Sessions.Single().State);
    Assert.False(process.Workers[held.CreationKey].Alive); Assert.Single(process.Workers);
    Assert.Contains("quit:" + held.CreationKey, process.Calls);
  }

  [Fact]
  public async Task AnExplicitCloseOfTheHeldRestartIntentCannotResumeLater()
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses(); var original = new SessionKeeper(store, process);
    var started = await original.CreateAsync(Definition()); process.FinishProvider(started.CreationKey);
    store.Value = store.Value! with { Sessions = [started with { State = SessionState.Held, RestartAfterExit = true, Replay = "held frame", ExitCode = 1 }] };
    var keeper = new SessionKeeper(store, process);

    await keeper.StopAsync(started.Definition.Id, keeper.Instance);
    var closed = keeper.Get(started.Definition.Id);
    Assert.True(closed.CloseRequested); Assert.Equal(SessionState.Exited, closed.State);
    await keeper.ReopenAsync(started.Definition.Id);
    await new SessionKeeper(store, process).RecoverAsync();
    Assert.Single(process.Workers); Assert.False(process.Workers[started.CreationKey].Alive);
    Assert.True(store.Value!.Sessions.Single().CloseRequested);
  }

  [Fact]
  public async Task ASupervisorCrashAfterTheHeldExitKeepsTheNewestFrameAndSuppressesTheFirstPrompt()
  {
    var store = new MemoryState<SessionLedger>(); var process = new DurableProcesses(); var original = new SessionKeeper(store, process);
    var started = await original.CreateAsync(Definition()); process.FinishProvider(started.CreationKey);
    store.Value = store.Value! with { Sessions = [started with { State = SessionState.Held, RestartAfterExit = true,
      Replay = "newest recorded frame", ReplayPrefix = "older prefix", ExitCode = 9 }] };
    var recovered = new SessionKeeper(store, process);

    await recovered.RecoverAsync();

    var resumed = recovered.Get(started.Definition.Id);
    Assert.Equal(SessionState.Running, resumed.State); Assert.NotEqual(started.CreationKey, resumed.CreationKey);
    Assert.Equal("newest recorded frame", resumed.ReplayPrefix); Assert.Null(resumed.ExitCode); Assert.Null(resumed.Definition.InitialPrompt);
    Assert.False(resumed.RestartAfterExit); Assert.False(process.Workers[started.CreationKey].Alive);
    await recovered.RestoreWorkerReplayAsync(resumed.Definition.Id, resumed.CreationKey, " plus resumed output", false, null);
    Assert.Equal("newest recorded frame plus resumed output", recovered.Get(resumed.Definition.Id).Replay);
  }

  [Fact]
  public async Task AnUncertainEndedWorkerIsHeldWithoutQuittingOrDuplicatingIt()
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var started = await keeper.CreateAsync(Definition()); process.FinishProvider(started.CreationKey);
    process.UncertainLease = started.CreationKey; process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(started.Definition.Id, started.CreationKey, "kept frame", true, 1);

    Assert.Equal(SessionState.Held, keeper.Get(started.Definition.Id).State);
    Assert.True(keeper.Get(started.Definition.Id).RestartAfterExit); Assert.Single(process.Workers);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("quit:", StringComparison.Ordinal));
  }

  [Theory]
  [InlineData("foreground-busy")]
  [InlineData("live-child")]
  [InlineData("unknown-activity")]
  public async Task ACurrentLiveObservationMustStillProveTheWorkerEmptyBeforeItCanRetire(string activity)
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var started = await keeper.CreateAsync(Definition()); process.FinishProvider(started.CreationKey);
    var worker = process.Workers[started.CreationKey];
    worker.ForegroundBusy = activity == "foreground-busy"; worker.BackgroundChildren = activity == "live-child" ? 1 : 0;
    worker.UnknownActivity = activity == "unknown-activity"; process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(started.Definition.Id, started.CreationKey, "older empty snapshot", true, 1);

    Assert.Equal(SessionState.Held, keeper.Get(started.Definition.Id).State);
    Assert.True(keeper.Get(started.Definition.Id).RestartAfterExit); Assert.True(worker.Alive); Assert.Single(process.Workers);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("quit:", StringComparison.Ordinal));
  }

  [Fact]
  public async Task AnAuthenticatedReconnectCompletesItsSavedCloseAndKeepsTheLastFrame()
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var started = await keeper.CreateAsync(Definition()); process.UncertainLease = started.CreationKey;
    await Assert.ThrowsAsync<IOException>(() => keeper.StopAsync(started.Definition.Id, keeper.Instance).AsTask());
    Assert.True(keeper.Get(started.Definition.Id).CloseRequested); Assert.True(process.Workers[started.CreationKey].Alive);
    process.UncertainLease = null; process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(started.Definition.Id, started.CreationKey, "last authenticated frame", false, null);

    var closed = keeper.Get(started.Definition.Id);
    Assert.Equal(SessionState.Exited, closed.State); Assert.True(closed.CloseRequested); Assert.Null(closed.LeaseIdentity);
    Assert.Equal("last authenticated frame", closed.Replay); Assert.False(process.Workers[started.CreationKey].Alive);
    Assert.Contains("quit:" + started.CreationKey, process.Calls); Assert.Single(process.Workers);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("ensure:", StringComparison.Ordinal));
  }

  [Theory]
  [InlineData("unknown")]
  [InlineData("different-observed-lease")]
  [InlineData("unrelated-snapshot")]
  public async Task AReconnectCannotQuitAnUnknownOrUnrelatedLeaseToFinishASavedClose(string uncertainty)
  {
    var process = new DurableProcesses(); var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process);
    var started = await keeper.CreateAsync(Definition()); process.UncertainLease = started.CreationKey;
    await Assert.ThrowsAsync<IOException>(() => keeper.StopAsync(started.Definition.Id, keeper.Instance).AsTask());
    if (uncertainty != "unknown") process.UncertainLease = null;
    if (uncertainty == "different-observed-lease") process.ReportedLease = "unrelated-owned-worker";
    process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(started.Definition.Id,
      uncertainty == "unrelated-snapshot" ? "another-snapshot-lease" : started.CreationKey, "unconfirmed frame", false, null);

    Assert.Equal(SessionState.Held, keeper.Get(started.Definition.Id).State);
    Assert.True(keeper.Get(started.Definition.Id).CloseRequested); Assert.True(process.Workers[started.CreationKey].Alive);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("quit:", StringComparison.Ordinal)); Assert.Single(process.Workers);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task AClosingLostLaunchCanAdoptOnlyItsExactAuthenticatedCreationKey(bool exact)
  {
    var process = new DurableProcesses { LoseNextLaunchReply = true };
    var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process); var definition = Definition();
    await Assert.ThrowsAsync<IOException>(() => keeper.CreateAsync(definition).AsTask());
    var held = keeper.Get(definition.Id); Assert.Null(held.LeaseIdentity);
    process.UncertainLease = held.CreationKey;
    await Assert.ThrowsAsync<IOException>(() => keeper.StopAsync(definition.Id, keeper.Instance).AsTask());
    Assert.Null(keeper.Get(definition.Id).LeaseIdentity); process.UncertainLease = null; process.Calls.Clear();

    await keeper.RestoreWorkerReplayAsync(definition.Id, exact ? held.CreationKey : "unrelated-creation-key", "authenticated last frame", false, null);

    var result = keeper.Get(definition.Id); Assert.True(result.CloseRequested); Assert.Single(process.Workers);
    Assert.Equal(exact ? SessionState.Exited : SessionState.Held, result.State);
    Assert.Equal(!exact, process.Workers[held.CreationKey].Alive);
    Assert.DoesNotContain(process.Calls, call => call.StartsWith("ensure:", StringComparison.Ordinal));
    if (exact) { Assert.Equal("authenticated last frame", result.Replay); Assert.Contains("quit:" + held.CreationKey, process.Calls); }
    else { Assert.Null(result.LeaseIdentity); Assert.DoesNotContain(process.Calls, call => call.StartsWith("quit:", StringComparison.Ordinal)); }
  }

  private sealed class DurableProcesses : ISessionProcessKeeper
  {
    public sealed class Worker(string id)
    {
      public string SessionId { get; } = id;
      public bool Alive { get; set; } = true;
      public bool ProviderEnded { get; set; }
      public bool ForegroundBusy { get; set; }
      public int BackgroundChildren { get; set; }
      public bool UnknownActivity { get; set; }
    }
    public Dictionary<string, Worker> Workers { get; } = [];
    public List<string> Calls { get; } = [];
    public string? UncertainLease { get; set; }
    public string? ReportedLease { get; set; }
    public bool LoseNextQuitReply { get; set; }
    public bool LoseNextLaunchReply { get; set; }
    public bool QuitReplyTimesOut { get; set; }
    public Action<string>? BeforeQuit { get; set; }
    public void FinishProvider(string key) => Workers[key].ProviderEnded = true;
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord session, CancellationToken ct)
    {
      Calls.Add("observe:" + session.CreationKey);
      if (UncertainLease == session.CreationKey) return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Unknown, session.CreationKey));
      if (!Workers.TryGetValue(session.CreationKey, out var worker) || !worker.Alive) return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Dead));
      return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Live, ReportedLease ?? session.CreationKey, ForegroundBusy: worker.ForegroundBusy,
        BackgroundChildren: worker.BackgroundChildren, ActivityKnown: worker.ProviderEnded && !worker.UnknownActivity));
    }
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord session, bool resume, CancellationToken ct)
    {
      Calls.Add("ensure:" + session.CreationKey);
      if (Workers.TryGetValue(session.CreationKey, out var existing))
      {
        if (!existing.Alive) throw new IOException("A retired durable lease cannot be reused.");
        return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Live, session.CreationKey));
      }
      if (Workers.Values.Any(worker => worker.Alive && worker.SessionId == session.Definition.Id))
        throw new IOException("The old durable worker must retire before a new one starts.");
      Workers.Add(session.CreationKey, new(session.Definition.Id));
      if (LoseNextLaunchReply) { LoseNextLaunchReply = false; throw new IOException("Synthetic lost launch acknowledgement."); }
      return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Live, session.CreationKey));
    }
    public ValueTask QuitAsync(string leaseIdentity, CancellationToken ct)
    {
      Calls.Add("quit:" + leaseIdentity); BeforeQuit?.Invoke(leaseIdentity);
      if (!Workers.TryGetValue(leaseIdentity, out var worker) || !worker.Alive) throw new IOException("This durable lease is already gone.");
      worker.Alive = false;
      if (LoseNextQuitReply)
      {
        LoseNextQuitReply = false;
        if (QuitReplyTimesOut) throw new TimeoutException("Synthetic timed-out quit acknowledgement.");
        throw new IOException("Synthetic lost quit acknowledgement.");
      }
      return ValueTask.CompletedTask;
    }
    public ValueTask WriteAsync(string leaseIdentity, ReadOnlyMemory<byte> bytes, CancellationToken ct) => ValueTask.CompletedTask;
    public ValueTask ResizeAsync(string leaseIdentity, TerminalSize size, CancellationToken ct) => ValueTask.CompletedTask;
  }
}
