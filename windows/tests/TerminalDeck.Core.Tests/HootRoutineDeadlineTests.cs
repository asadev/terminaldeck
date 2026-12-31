using TerminalDeck.Core.Hoot;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Chats;

namespace TerminalDeck.Core.Tests;

public sealed class HootRoutineDeadlineTests
{
  private sealed class Store : IStateStore<HootRoutineState>
  {
    private HootRoutineState? state;
    public HootRoutineState? Load() => state;
    public void Save(HootRoutineState next) => state = next;
  }
  private static HootRoutine Routine(string name) => new(Guid.NewGuid().ToString(), name, "", Path.GetTempPath(), 60, "Synthetic work", true)
    { Triggers = ["manual"], QuietSeconds = 0 };

  [Fact] public async Task ThreeMinuteDeadlineSurvivesAnotherRoutineBeingEditedAndStarted()
  {
    var clock = new ManualChatClock(); var tokens = new Dictionary<string, CancellationToken>();
    using var owner = new HootRoutines(new Store(), async (routine, ct) =>
    { tokens[routine.Id] = ct; await Task.Delay(Timeout.Infinite, ct); }, clock);
    var first = Routine("First"); var other = Routine("Other"); owner.Save(first); owner.Save(other);
    await owner.RunAsync(first.Id); clock.Advance(TimeSpan.FromMinutes(2));
    owner.Save(other with { Name = "Other edited" }); await owner.RunAsync(other.Id);
    clock.Advance(TimeSpan.FromSeconds(59)); Assert.False(tokens[first.Id].IsCancellationRequested);
    clock.Advance(TimeSpan.FromSeconds(1));
    await ChatFixture.UntilAsync(() => owner.List().Single(r => r.Id == first.Id).Runs.Single().State == "stopped");
    Assert.True(tokens[first.Id].IsCancellationRequested); Assert.False(tokens[other.Id].IsCancellationRequested);
    Assert.Equal("Routine stopped after three minutes.", owner.List().Single(r => r.Id == first.Id).Runs.Single().Problem);
    clock.Advance(TimeSpan.FromMinutes(2));
    await ChatFixture.UntilAsync(() => owner.List().Single(r => r.Id == other.Id).Runs.Single().State == "stopped");
  }

  [Fact] public async Task UnresponsiveDispatcherCannotKeepTheRunMarkedRunningBeyondItsDeadline()
  {
    var clock = new ManualChatClock(); var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var owner = new HootRoutines(new Store(), (_, _) => new(finish.Task), clock);
    var routine = Routine("Unresponsive"); owner.Save(routine); await owner.RunAsync(routine.Id);
    try
    {
      clock.Advance(TimeSpan.FromMinutes(3));
      await ChatFixture.UntilAsync(() => owner.List().Single().Runs.Single().State == "stopped");
      finish.TrySetResult();
      Assert.Equal("stopped", owner.List().Single().Runs.Single().State);
    }
    finally { finish.TrySetResult(); }
  }
}
