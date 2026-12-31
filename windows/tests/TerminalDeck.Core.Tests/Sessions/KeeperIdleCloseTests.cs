using TerminalDeck.Keeper;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class KeeperIdleCloseTests : IDisposable
{
  private readonly string folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "td-idle-close-test-" + Guid.NewGuid().ToString("N"))).FullName;

  [Fact]
  public async Task ACloseSavedBeforeStartupWaitsForTheExactAppToExit()
  {
    var path = KeeperIdleClose.Save(folder, 123, 456);
    var waiting = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var exited = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    var releases = 0;
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    // Calling Watch is the keeper's end-of-startup boundary. No ready pipe or
    // running UI is needed to retain an earlier request.
    Assert.True(File.Exists(path)); Assert.Equal(0, releases);
    var watch = KeeperIdleClose.WatchAsync(folder, _ => { releases++; return ValueTask.FromResult(true); },
      (pid, ticks, _) => { Assert.Equal(123, pid); Assert.Equal(456, ticks); waiting.SetResult(); return exited.Task; }, stop.Token);
    await waiting.Task.WaitAsync(stop.Token);
    Assert.Equal(0, releases);
    exited.SetResult(true); await watch;
    Assert.Equal(1, releases); Assert.False(File.Exists(path));
  }

  [Fact]
  public async Task ACloseRefusedForLiveSessionsIsConsumedAndDoesNotStopLaterWork()
  {
    var path = KeeperIdleClose.Save(folder, 123, 456);
    var checkedOnce = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var checks = 0;
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var watch = KeeperIdleClose.WatchAsync(folder, _ => { checks++; checkedOnce.TrySetResult(); return ValueTask.FromResult(false); }, (_, _, _) => Task.FromResult(true), stop.Token);
    await checkedOnce.Task.WaitAsync(stop.Token);
    // Wait for consumption through the same file event stream, not a delay.
    using var deleted = new FileSystemWatcher(folder) { NotifyFilter = NotifyFilters.FileName };
    var consumed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    deleted.Deleted += (_, e) => { if (e.FullPath == path) consumed.TrySetResult(); }; deleted.EnableRaisingEvents = true;
    if (!File.Exists(path)) consumed.TrySetResult();
    await consumed.Task.WaitAsync(stop.Token);
    Assert.Equal(1, checks); Assert.False(watch.IsCompleted);
    stop.Cancel(); await Assert.ThrowsAnyAsync<OperationCanceledException>(() => watch);
  }

  [Fact]
  public async Task ACloseCreatedAfterStartupIsObservedWithoutPolling()
  {
    var released = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var watch = KeeperIdleClose.WatchAsync(folder, _ => { released.TrySetResult(); return ValueTask.FromResult(true); }, (_, _, _) => Task.FromResult(true), stop.Token);
    KeeperIdleClose.Save(folder, 123, 456);
    await released.Task.WaitAsync(stop.Token); await watch;
  }

  [Fact]
  public async Task ReopeningCancelsACloseThatIsWaitingForItsOldAppToExit()
  {
    KeeperIdleClose.Save(folder, 123, 456);
    var waiting = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var exited = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var checks = 0;
    var watch = KeeperIdleClose.WatchAsync(folder, _ => { checks++; return ValueTask.FromResult(true); }, (_, _, _) => { waiting.TrySetResult(); return exited.Task; }, stop.Token);
    await waiting.Task.WaitAsync(stop.Token);
    KeeperIdleClose.CancelPending(folder); exited.SetResult(true);
    stop.Cancel(); await Assert.ThrowsAnyAsync<OperationCanceledException>(() => watch);
    Assert.Equal(0, checks);
  }

  [Fact]
  public async Task AnUnidentifiedAppCannotReleaseTheKeeper()
  {
    KeeperIdleClose.Save(folder, 123, 456);
    var checkedOwner = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var checks = 0;
    var watch = KeeperIdleClose.WatchAsync(folder, _ => { checks++; return ValueTask.FromResult(true); }, (_, _, _) => { checkedOwner.TrySetResult(); return Task.FromResult(false); }, stop.Token);
    await checkedOwner.Task.WaitAsync(stop.Token); Assert.Equal(0, checks);
    stop.Cancel(); await Assert.ThrowsAnyAsync<OperationCanceledException>(() => watch);
  }

  public void Dispose() => Directory.Delete(folder, true);
}
