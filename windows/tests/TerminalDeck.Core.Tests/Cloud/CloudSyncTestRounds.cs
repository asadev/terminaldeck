using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

/// Legacy convergence fixtures need the same event-driven continuation the bridge supplies in production.
/// Scheduling tests deliberately keep calling one bounded SyncAsync slice themselves.
internal static class CloudSyncTestRounds
{
  internal static async Task<CloudSyncState> SettledRoundAsync(this CloudSyncEngine engine, CancellationToken ct = default)
  {
    using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
    // Only the point where a hang is given up: 200 files beside fifty other tests took 32 s on a busy PC.
    deadline.CancelAfter(TimeSpan.FromMinutes(3));
    var token = deadline.Token;
    try
    {
      for (var round = 0; round < 10_000; round++)
      {
        var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        void Ready() => ready.TrySetResult();
        engine.WorkReady += Ready;
        try
        {
          var state = await engine.SyncAsync(token);
          if (!engine.HasScheduledWork) return state;
          var pending = engine.PendingOwnerWork;
          if (!pending.IsCompleted)
          {
            await Task.WhenAny(pending, ready.Task).WaitAsync(token);
            // Await completion only. The next engine slice consumes and reports any owner failure.
            if (!pending.IsCompleted) await Task.WhenAny(pending).WaitAsync(token);
          }
        }
        finally { engine.WorkReady -= Ready; }
      }
      throw new TimeoutException("Cloud convergence did not settle within 10,000 bounded slices.");
    }
    catch (OperationCanceledException) when (!ct.IsCancellationRequested)
    {
      throw new TimeoutException("Cloud convergence did not settle within three minutes.");
    }
  }
}
