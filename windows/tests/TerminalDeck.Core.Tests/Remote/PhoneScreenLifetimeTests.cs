using System.Text.Json;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneScreenLifetimeTests
{
  private sealed class Clock : TimeProvider
  {
    public DateTimeOffset Now = DateTimeOffset.UnixEpoch;
    public override DateTimeOffset GetUtcNow() => Now;
    public readonly List<Tick> Timers = [];
    public sealed class Tick(TimerCallback callback, object? state) : ITimer
    {
      public bool Disposed; public TimeSpan Due;
      public void Fire() { if (!Disposed && Due != Timeout.InfiniteTimeSpan) callback(state); }
      public bool Change(TimeSpan dueTime, TimeSpan period) { Due = dueTime; return !Disposed; }
      public void Dispose() => Disposed = true;
      public ValueTask DisposeAsync() { Dispose(); return ValueTask.CompletedTask; }
    }
    public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
    { var tick = new Tick(callback, state); tick.Change(dueTime, period); Timers.Add(tick); return tick; }
  }

  [Fact]
  public async Task KeptPixelsExpireWithoutAnotherShotOrChannelClose()
  {
    var clock = new Clock();
    using var screens = new PhoneScreens(new Host(), () => true, "off", () => [], (_, _, _, _, _) => ValueTask.FromResult("sent"), clock);
    await screens.HandleAsync("one", Full, "sims.shot", Watch, "shot", default);
    object Kept() => typeof(PhoneScreens).GetField("stills", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.GetValue(screens)!;
    int Count() => (int)Kept().GetType().GetProperty("Count")!.GetValue(Kept())!;
    Assert.Equal(1, Count());
    clock.Now += TimeSpan.FromMinutes(10);
    foreach (var timer in clock.Timers) timer.Fire();
    Assert.Equal(0, Count());
  }

  private static readonly ApprovedDevice Full = new("phone", "Test phone", "ios", PhoneAccess.Full);
  private static JsonElement Watch => JsonSerializer.SerializeToElement(new { id = "mac:1", video = new[] { "h264" } });
  private sealed class Host : IScreenHost
  {
    public bool Present = true;
    public int DisplayCount = 1;
    public readonly ManualResetEventSlim TakingStill = new(), ResumeStill = new(true);
    public IReadOnlyList<ScreenDisplay> Displays() => !Present ? [] : Enumerable.Range(1, DisplayCount).Select(i => new ScreenDisplay("mac:" + i, "Display", 16, 16, i == 1)).ToArray();
    public ScreenPicture? Capture(string id, int maxSide, int quality, bool cursor, ulong? last, out string? problem) { problem = null; return null; }
    public ScreenStill? Still(string id, out string? problem) { TakingStill.Set(); Assert.True(ResumeStill.Wait(TimeSpan.FromSeconds(4))); problem = null; return new(new byte[1024], 16, 16); }
    public byte[] EncodePng(ScreenStill still) => still.Bgra;
    public byte[] EncodeJpeg(ScreenStill still, int maxSide, int quality, out int width, out int height) { width = height = 16; return [1]; }
    public string? Post(string id, ScreenInput input) => null;
    public ScreenPointer? Pointer(string id, int knownShape) => null;
    public bool? TextFocus() => null;
  }
  private sealed class Source : IScreenVideoSource
  {
    public readonly ManualResetEventSlim Entered = new(), Resume = new(true);
    public bool Fail; public int Disposals, Reads;
    public string Encoder => "test";
    public IReadOnlyList<ScreenVideoFrame>? Next(bool key, bool still, out string? problem)
    {
      Interlocked.Increment(ref Reads); Entered.Set(); if (!Resume.Wait(TimeSpan.FromSeconds(4))) throw new TimeoutException();
      problem = null;
      if (Fail) throw new InvalidOperationException("old source ended");
      return null;
    }
    public void Dispose() => Interlocked.Increment(ref Disposals);
  }
  private sealed class Video : IScreenVideoHost
  {
    public readonly Source First = new(), Second = new(); public int Opens;
    public readonly ManualResetEventSlim Opening = new(), ResumeOpen = new(true);
    public IScreenVideoSource? Open(string displayId, int maxSide, int fps, bool drawCursor, out string? problem)
    { Opening.Set(); Assert.True(ResumeOpen.Wait(TimeSpan.FromSeconds(4))); problem = null; return Interlocked.Increment(ref Opens) == 1 ? First : Second; }
  }
  private static PhoneScreens Screens(Host host, Video video) => new(host, () => true, "off", () => [], (_, _, _, _, _) => ValueTask.FromResult("sent"))
    { Video = video, HasLink = _ => true, OnLink = _ => true };
  private static async Task Until(Func<bool> done)
  { using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(3)); while (!done()) await Task.Delay(10, timeout.Token); }

  [Fact]
  public async Task AStillCaptureDoesNotSerializeTheLiveVideoWorker()
  {
    var host = new Host(); host.ResumeStill.Reset(); var video = new Video();
    using var screens = Screens(host, video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
    var shot = Task.Run(async () => await screens.HandleAsync("one", Full, "sims.shot", Watch, "shot", default));
    Assert.True(host.TakingStill.Wait(TimeSpan.FromSeconds(2)));
    try { var before = video.First.Reads; await Until(() => video.First.Reads >= before + 2); }
    finally { host.ResumeStill.Set(); await shot; }
  }

  [Fact]
  public async Task LowerAccessEndsEvenABlockedWatchWithoutSendingMoreFrames()
  {
    var video = new Video(); video.First.Resume.Reset(); var host = new Host(); ApprovedDevice? current = Full;
    using var screens = Screens(host, video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => current);
    try
    {
      await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
      Assert.True(video.First.Entered.Wait(TimeSpan.FromSeconds(2)));
      current = Full with { Access = PhoneAccess.Look };
      await Until(() => screens.Viewers().Count == 0);
    }
    finally { video.First.Resume.Set(); }
  }

  [Fact]
  public async Task OldPumpFailureCannotEndReplacementWatch()
  {
    var video = new Video(); video.First.Resume.Reset(); video.First.Fail = true;
    using var screens = Screens(new Host(), video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    try
    {
      await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
      Assert.True(video.First.Entered.Wait(TimeSpan.FromSeconds(2)));
      await screens.HandleAsync("one", Full, "sims.unwatch", Watch, null, default);
      await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
      video.First.Resume.Set(); await Until(() => video.First.Disposals == 1);
      Assert.Single(screens.Viewers()); Assert.Equal(0, video.Second.Disposals);
    }
    finally { video.First.Resume.Set(); }
  }

  [Fact]
  public async Task CloseDuringOpeningDisposesTheLateSourceAndStartsNoWatch()
  {
    var video = new Video(); video.ResumeOpen.Reset();
    using var screens = Screens(new Host(), video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    var opening = Task.Run(async () => await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default));
    Assert.True(video.Opening.Wait(TimeSpan.FromSeconds(2)));
    await screens.ClosedAsync("one"); video.ResumeOpen.Set(); await opening;
    Assert.Empty(screens.Viewers()); Assert.Equal(1, video.First.Disposals);
  }

  [Fact]
  public async Task ReplacementWaitsUntilTheOldEndedNoticeHasFinished()
  {
    var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var video = new Video(); using var screens = Screens(new Host(), video);
    screens.Bind(async (_, bytes) => { using var json = JsonDocument.Parse(bytes); if (json.RootElement.GetProperty("t").GetString() == "sims.state" && json.RootElement.GetProperty("state").GetString() == "ended") { entered.TrySetResult(); await release.Task; } }, _ => Full);
    await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
    var stopping = screens.StopAllAsync("old watch ended"); await entered.Task.WaitAsync(TimeSpan.FromSeconds(3));
    var replacement = screens.HandleAsync("one", Full, "sims.watch", Watch, null, default).AsTask();
    try { Assert.False(replacement.IsCompleted); }
    finally { release.TrySetResult(); await stopping; await replacement; }
    Assert.Single(screens.Viewers());
  }

  [Fact]
  public async Task CloseDuringStillCaptureCannotKeepLatePixels()
  {
    var host = new Host(); host.ResumeStill.Reset();
    using var screens = Screens(host, new Video()); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    var shot = Task.Run(async () => await screens.HandleAsync("one", Full, "sims.shot", Watch, "shot", default));
    Assert.True(host.TakingStill.Wait(TimeSpan.FromSeconds(2)));
    await screens.ClosedAsync("one"); host.ResumeStill.Set();
    await Assert.ThrowsAsync<PhoneRefusal>(() => shot);
    var kept = typeof(PhoneScreens).GetField("stills", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!.GetValue(screens)!;
    Assert.Equal(0, (int)kept.GetType().GetProperty("Count")!.GetValue(kept)!);
  }

  [Fact]
  public async Task RemovedDisplayEndsWithoutWaitingForCaptureToReportAnError()
  {
    var video = new Video(); var host = new Host();
    using var screens = Screens(host, video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
    host.Present = false;
    await Until(() => screens.Viewers().Count == 0);
    await Until(() => video.First.Disposals == 1);
  }

  [Fact]
  public async Task RemovedDisplayEndsEvenWhenWindowsReusesItsOrdinal()
  {
    var video = new Video(); var host = new Host { DisplayCount = 2 };
    using var screens = Screens(host, video); screens.Bind((_, _) => ValueTask.CompletedTask, _ => Full);
    await screens.HandleAsync("one", Full, "sims.watch", Watch, null, default);
    // Windows numbers the remaining monitors from one again, so mac:1 still
    // exists with the same dimensions even when its physical monitor left.
    host.DisplayCount = 1;
    await Until(() => screens.Viewers().Count == 0);
    await Until(() => video.First.Disposals == 1);
  }
}
