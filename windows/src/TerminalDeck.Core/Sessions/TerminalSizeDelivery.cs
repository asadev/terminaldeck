using TerminalDeck.Core.Platform;

namespace TerminalDeck.Core.Sessions;

// The way of a new size to the program (24 Dec): from a pane to the keeper, from the keeper to the session's worker,
// and from the worker to the console. On each of them a size that did not arrive is not counted as given: it is given
// again after 1, 2, 5 and 10 s, then every 30 s, and at once when it is asked for again. One at a time, so an old, slow
// size never lands after a newer one, and a newer one takes the place of the one that waits.
public sealed class TerminalSizeDelivery(Func<TerminalSize, CancellationToken, ValueTask> give, Action<string>? log = null,
  Func<TimeSpan, CancellationToken, Task>? wait = null)
{
  private static readonly int[] Waits = [1, 2, 5, 10, 30];
  private readonly object gate = new();
  private readonly CancellationTokenSource ended = new();
  private TerminalSize? wanted;
  private TerminalSize giving;
  private TaskCompletionSource again = new();
  private long latest = long.MinValue;
  private bool running, over;

  // Returns at once. `order`: a request that was overtaken on its way here is an old size.
  public void Ask(TerminalSize size, long? order = null)
  {
    size.Validate();
    lock (gate)
    {
      if (over || order < latest) return;
      latest = order ?? latest; wanted = size; again.TrySetResult();
      if (running) return;
      running = true;
    }
    _ = Task.Run(RunAsync);
  }
  // The session is looked at: a size that waits is given at once.
  public void Again() { lock (gate) again.TrySetResult(); }
  // For the one that gives: the size asked for since, which it gives instead.
  public TerminalSize Newest() { lock (gate) return giving = wanted ?? giving; }
  // The session is over: nothing is given any more.
  public void End()
  {
    lock (gate) { if (over) return; over = true; wanted = null; again.TrySetResult(); }
    ended.Cancel();
  }
  private async Task RunAsync()
  {
    TerminalSize? missed = null; var tries = 0;
    while (true)
    {
      Task asked;
      lock (gate)
      {
        if (wanted is not { } next) { running = false; return; }
        if (next != missed) tries = 0;
        giving = next; again = new(TaskCreationOptions.RunContinuationsAsynchronously); asked = again.Task;
      }
      string reason;
      try
      {
        await give(giving, ended.Token);
        lock (gate) if (wanted == giving) wanted = null;
        missed = null; continue;
      }
      catch (Exception ex) when (ex is not OutOfMemoryException) { reason = ex.GetType().Name; }
      lock (gate) { if (wanted != giving) continue; missed = giving; }
      var seconds = Waits[Math.Min(tries, Waits.Length - 1)];
      if (tries++ == 0) log?.Invoke($"{giving.Columns}x{giving.Rows} not given ({reason}), given again in {seconds} s");
      using var pause = CancellationTokenSource.CreateLinkedTokenSource(ended.Token);
      await Task.WhenAny(asked, (wait ?? Task.Delay)(TimeSpan.FromSeconds(seconds), pause.Token));
      pause.Cancel();
    }
  }
  // One line in the terminals' log. A log that cannot be written stops nothing.
  public static Action<string> LogIn(string dataFolder) => line =>
  {
    try
    {
      var logs = Path.Combine(dataFolder, "logs"); Directory.CreateDirectory(logs);
      File.AppendAllText(Path.Combine(logs, "terminal-redraw.log"), $"{DateTimeOffset.UtcNow:O} {line}\n");
    }
    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { }
  };
}
