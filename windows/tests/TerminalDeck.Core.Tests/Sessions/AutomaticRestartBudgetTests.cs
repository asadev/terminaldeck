using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class AutomaticRestartBudgetTests
{
  [Fact]
  public async Task ASecondExitIsHeldAndAFreshKeeperCannotSpendTheBudgetAgain()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var initial = await keeper.CreateAsync(f.Definition);
    var first = await f.Exit(keeper, initial); Assert.Equal(SessionState.Running, first.State);
    Assert.Equal(f.Now, first.AutoRestartedAt); Assert.Equal(2, f.Process.EnsureCalls);
    var second = await f.Exit(keeper, first);
    Assert.Equal(SessionState.Held, second.State); Assert.True(second.RestartAfterExit);
    Assert.Equal(2, f.Process.EnsureCalls); Assert.Equal(f.Now, second.AutoRestartedAt);

    // An uptime reset/large jump must not renew a persisted wall-clock quota.
    f.Uptime = long.MaxValue / 4; f.Now++;
    var reopened = f.Keeper(roundTrip: true); await reopened.RecoverAsync();
    Assert.Equal(SessionState.Held, reopened.Get(f.Definition.Id).State);
    Assert.Equal(2, f.Process.EnsureCalls); Assert.True(f.Process.Workers[first.CreationKey].Alive);
  }

  [Fact]
  public async Task RecoveryAfterTenMinutesGetsOneNewAttemptAndPersistsItsTimeBeforeLaunch()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var first = await f.Exit(keeper, await keeper.CreateAsync(f.Definition));
    await f.Exit(keeper, first); f.Now += SessionKeeper.AutoRestartWindowMs;
    f.Process.BeforeEnsure = row =>
    {
      var saved = f.Store.Value!.Sessions.Single(s => s.Definition.Id == row.Definition.Id);
      Assert.Equal(f.Now, saved.AutoRestartedAt); Assert.True(saved.AutoRestartHold);
    };
    var reopened = f.Keeper(roundTrip: true); await reopened.RecoverAsync();
    var resumed = reopened.Get(f.Definition.Id);
    Assert.Equal(SessionState.Running, resumed.State); Assert.Equal(f.Now, resumed.AutoRestartedAt);
    Assert.False(resumed.AutoRestartHold); Assert.Equal(3, f.Process.EnsureCalls);
    await reopened.RecoverAsync(); Assert.Equal(3, f.Process.EnsureCalls);
  }

  [Fact]
  public async Task AFailedAutomaticStartStaysHeldWithoutAnotherRecoveryLaunch()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var initial = await keeper.CreateAsync(f.Definition);
    f.Process.FailNextEnsure = true;
    var failed = await f.Exit(keeper, initial);
    Assert.Equal(SessionState.Held, failed.State); Assert.True(failed.AutoRestartHold); Assert.False(failed.HasStarted);
    Assert.Equal(f.Now, failed.AutoRestartedAt); Assert.Equal(2, f.Process.EnsureCalls);
    var reopened = f.Keeper(roundTrip: true); await reopened.RecoverAsync(); await reopened.RecoverAsync();
    Assert.Equal(SessionState.Held, reopened.Get(f.Definition.Id).State); Assert.Equal(2, f.Process.EnsureCalls);
    f.Now += SessionKeeper.AutoRestartWindowMs; await reopened.RecoverAsync();
    Assert.Equal(SessionState.Running, reopened.Get(f.Definition.Id).State); Assert.Equal(3, f.Process.EnsureCalls);
  }

  [Fact]
  public async Task ALostAutomaticLaunchReplyAdoptsItsLiveWorkerWithoutAnotherLaunch()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var initial = await keeper.CreateAsync(f.Definition);
    f.Process.LoseNextReply = true;
    var uncertain = await f.Exit(keeper, initial);
    Assert.Equal(SessionState.Held, uncertain.State); Assert.True(uncertain.AutoRestartHold);
    Assert.True(f.Process.Workers[uncertain.CreationKey].Alive); Assert.Equal(2, f.Process.EnsureCalls);
    var reopened = f.Keeper(roundTrip: true); await reopened.RecoverAsync();
    var adopted = reopened.Get(f.Definition.Id);
    Assert.Equal(SessionState.Running, adopted.State); Assert.Equal(uncertain.CreationKey, adopted.CreationKey);
    Assert.False(adopted.AutoRestartHold); Assert.Equal(f.Now, adopted.AutoRestartedAt);
    Assert.Equal(2, f.Process.EnsureCalls); Assert.Equal(2, f.Process.Workers.Count);
  }

  [Fact]
  public async Task RecoveryAdoptsEveryLiveLeaseBeforeAnyNewAutomaticLaunch()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var first = await keeper.CreateAsync(f.Definition);
    var second = await keeper.CreateAsync(f.Definition with { Id = Guid.NewGuid().ToString(), Title = "Another synthetic session" });
    var ordinary = await keeper.CreateAsync(f.Definition with { Id = Guid.NewGuid().ToString(), Title = "Live ordinary session" });
    f.Process.LoseNextReply = true; var lost = await f.Exit(keeper, first);
    f.Process.Workers[second.CreationKey].Ended = true;
    f.Store.Value = f.Store.Value! with { Sessions = f.Store.Value.Sessions.Select(row => row.Definition.Id == second.Definition.Id
      ? row with { State = SessionState.Held, RestartAfterExit = true } : row).ToArray() };
    f.Process.ObservedKeys.Clear();
    f.Process.BeforeEnsure = _ =>
    {
      var adopted = f.Store.Value!.Sessions.Single(row => row.Definition.Id == first.Definition.Id);
      Assert.Equal(SessionState.Running, adopted.State); Assert.False(adopted.AutoRestartHold);
      Assert.Equal(lost.CreationKey, adopted.LeaseIdentity);
      Assert.Contains(lost.CreationKey, f.Process.ObservedKeys); Assert.Contains(ordinary.CreationKey, f.Process.ObservedKeys);
    };
    await f.Keeper(roundTrip: true).RecoverAsync();
    Assert.Equal(5, f.Process.EnsureCalls); Assert.Equal(5, f.Process.Workers.Count);
  }

  [Fact]
  public async Task ManualContinueWorksInsideTheWindowWithoutRenewingTheAutomaticBudget()
  {
    var f = new Fixture(); var keeper = f.Keeper(); var first = await f.Exit(keeper, await keeper.CreateAsync(f.Definition));
    var automaticAt = first.AutoRestartedAt; await f.Exit(keeper, first); f.Now += 1000;
    var manual = await keeper.ReopenAsync(f.Definition.Id);
    Assert.Equal(SessionState.Running, manual.State); Assert.Equal(automaticAt, manual.AutoRestartedAt);
    Assert.Equal(3, f.Process.EnsureCalls);
    var heldAgain = await f.Exit(keeper, manual);
    Assert.Equal(SessionState.Held, heldAgain.State); Assert.Equal(automaticAt, heldAgain.AutoRestartedAt);
    Assert.Equal(3, f.Process.EnsureCalls);
  }

  [Fact]
  public async Task ADeclaredClaudeWithoutItsFirstTranscriptKeepsItsExactNameWithoutRepeatingThePrompt()
  {
    var f = new Fixture();
    var keeper = new SessionKeeper(f.Store, f.Process, new EmptyConversation()) { WallClock = () => f.Now };
    var initial = await keeper.CreateAsync(f.Definition with { Provider = "claude", ConversationId = null });
    Assert.True(initial.DeclaredConversation);
    var restarted = await f.Exit(keeper, initial);
    Assert.Equal(SessionState.Running, restarted.State); Assert.Equal(initial.Definition.ConversationId, restarted.Definition.ConversationId);
    Assert.False(restarted.Resume); Assert.Null(restarted.Definition.InitialPrompt);
    Assert.Equal(2, f.Process.EnsureCalls); Assert.Equal(f.Now, restarted.AutoRestartedAt);
  }

  private sealed class EmptyConversation : IConversationFiles
  {
    public bool CanResume(SessionDefinition definition) => false;
    public string FindConversation(SessionRecord session) => throw new InvalidOperationException("The declared name is already known.");
    public void Validate(SessionDefinition source, SessionDefinition destination) => throw new InvalidOperationException("No account move is allowed.");
    public void Copy(SessionDefinition source, SessionDefinition destination) => throw new InvalidOperationException("No account move is allowed.");
  }

  private sealed class Fixture
  {
    public long Now { get; set; } = 10000;
    public long Uptime { get; set; } = 1234;
    public MemoryState<SessionLedger> Store { get; } = new();
    public Processes Process { get; } = new();
    public SessionDefinition Definition { get; } = new(Guid.NewGuid().ToString(), "codex", "C:/synthetic-project", "Synthetic session",
      ConversationId: Guid.NewGuid().ToString(), InitialPrompt: "Send once");
    public SessionKeeper Keeper(bool roundTrip = false)
    {
      if (roundTrip) Store.Value = JsonSerializer.Deserialize<SessionLedger>(JsonSerializer.Serialize(Store.Value));
      return new(Store, Process) { WallClock = () => Now, Clock = () => Uptime };
    }
    public async Task<SessionRecord> Exit(SessionKeeper keeper, SessionRecord row)
    {
      Process.Workers[row.CreationKey].Ended = true;
      await keeper.RestoreWorkerReplayAsync(row.Definition.Id, row.CreationKey, "last recorded synthetic frame", true, 1);
      return keeper.Get(row.Definition.Id);
    }
  }

  private sealed class Processes : ISessionProcessKeeper
  {
    public sealed class Worker { public bool Alive { get; set; } = true; public bool Ended { get; set; } }
    public Dictionary<string, Worker> Workers { get; } = [];
    public HashSet<string> ObservedKeys { get; } = [];
    public int EnsureCalls { get; private set; }
    public bool FailNextEnsure { get; set; }
    public bool LoseNextReply { get; set; }
    public Action<SessionRecord>? BeforeEnsure { get; set; }
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord row, CancellationToken ct)
    {
      ObservedKeys.Add(row.CreationKey);
      return ValueTask.FromResult(Workers.TryGetValue(row.CreationKey, out var worker) && worker.Alive
        ? new ProcessObservation(ProcessPresence.Live, row.CreationKey, ActivityKnown: worker.Ended)
        : new ProcessObservation(ProcessPresence.Dead));
    }
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord row, bool resume, CancellationToken ct)
    {
      EnsureCalls++; BeforeEnsure?.Invoke(row);
      if (FailNextEnsure) { FailNextEnsure = false; throw new IOException("Synthetic launch failure."); }
      if (!Workers.TryGetValue(row.CreationKey, out var worker)) Workers.Add(row.CreationKey, worker = new());
      if (!worker.Alive) throw new IOException("An ended durable worker cannot be reused.");
      if (LoseNextReply) { LoseNextReply = false; throw new IOException("Synthetic lost launch reply."); }
      return ValueTask.FromResult(new ProcessObservation(ProcessPresence.Live, row.CreationKey));
    }
    public ValueTask QuitAsync(string lease, CancellationToken ct) { Workers[lease].Alive = false; return ValueTask.CompletedTask; }
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct) => ValueTask.CompletedTask;
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) => ValueTask.CompletedTask;
  }
}
