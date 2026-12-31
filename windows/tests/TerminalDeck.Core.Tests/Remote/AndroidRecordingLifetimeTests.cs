using TerminalDeck.Core.Remote;
namespace TerminalDeck.Core.Tests.Remote;
public sealed class AndroidRecordingLifetimeTests : IDisposable
{
  private readonly string folder = Path.Combine(Path.GetTempPath(), "td-record-test-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  private sealed class Recorder : IAndroidScreenRecorder
  {
    public readonly Dictionary<string, TaskCompletionSource> Exits = [];
    public int Saves, Removed;
    public TaskCompletionSource? StartEntered, StartRelease;
    public bool FailSave { get; set; }
    public bool FailRemove { get; set; }
    public async ValueTask StartRecordingAsync(string id, string lease, CancellationToken ct) {
      StartEntered?.TrySetResult();
      if (StartRelease is not null) await StartRelease.Task.WaitAsync(ct);
      Exits[id] = new(TaskCreationOptions.RunContinuationsAsynchronously);
    }
    public async ValueTask WaitRecordingAsync(string id, string lease, CancellationToken ct) => await Exits[id].Task.WaitAsync(ct);
    public ValueTask<byte[]> StopRecordingAsync(string id, string lease, CancellationToken ct) { Saves++; if (FailSave) throw new IOException("Test output temporarily unavailable"); Exits[id].TrySetResult(); return ValueTask.FromResult(new byte[] { 0,0,0,12,102,116,121,112,0,0,0,0 }); }
    public ValueTask CancelRecordingAsync(string id, string lease) { if (FailRemove) throw new IOException("Test removal temporarily unavailable"); Removed++; return ValueTask.CompletedTask; }
  }
  [Fact] public async Task DeviceExitAutomaticallySavesWithoutAnAiStop()
  {
    var recorder = new Recorder(); var controller = new AndroidScreensController(folder, recorder);
    var saved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    controller.RecordingSaved += (_, _) => saved.TrySetResult();
    await controller.RecordAsync("android:test", true, default);
    recorder.Exits["android:test"].SetResult();
    await saved.Task.WaitAsync(TimeSpan.FromSeconds(3));
    Assert.False(controller.Recording("android:test"));
    Assert.Single(Directory.GetFiles(folder, "*.mp4"));
    Assert.Equal(1, recorder.Removed);
  }
  [Fact] public async Task ExplicitStopAndDeviceExitSaveOnlyOnce()
  {
    var recorder = new Recorder(); var controller = new AndroidScreensController(folder, recorder);
    await controller.RecordAsync("android:test", true, default);
    var path = await controller.RecordAsync("android:test", false, default);
    Assert.True(File.Exists(path)); Assert.Equal(1, recorder.Saves); Assert.Equal(1, recorder.Removed);
  }
  [Fact] public async Task ShutdownSavesEveryRecordingIncludingThoseStartedWithoutAPage()
  {
    var recorder = new Recorder(); var controller = new AndroidScreensController(folder, recorder);
    await controller.RecordAsync("android:first", true, default);
    await controller.RecordAsync("android:second", true, default);
    await controller.FinishRecordingsAsync(default);
    Assert.False(controller.HasRecordings); Assert.Equal(2, recorder.Saves); Assert.Equal(2, recorder.Removed);
    Assert.Equal(2, Directory.GetFiles(folder, "*.mp4").Length);
  }
  [Fact] public async Task FailedAutomaticSaveRetainsItsLeaseAndCanBeRetried()
  {
    var recorder = new Recorder { FailSave = true }; var controller = new AndroidScreensController(folder, recorder);
    var failed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    controller.Changed += () => { if (controller.LastRecordingError("android:test") is not null) failed.TrySetResult(); };
    await controller.RecordAsync("android:test", true, default);
    recorder.Exits["android:test"].SetResult(); await failed.Task.WaitAsync(TimeSpan.FromSeconds(3));
    Assert.False(controller.Recording("android:test")); Assert.True(controller.PendingRecording("android:test")); Assert.Equal(0, recorder.Removed);
    recorder.FailSave = false;
    var path = await controller.RecordAsync("android:test", false, default);
    Assert.True(File.Exists(path)); Assert.False(controller.HasRecordings); Assert.Null(controller.LastRecordingError("android:test"));
    Assert.Equal(path, await controller.RecordAsync("android:test", false, default));
  }
  [Fact] public async Task RemoteRemovalFailureKeepsTheLocalFileAndRetryDoesNotRewriteIt()
  {
    var recorder = new Recorder { FailRemove = true }; var controller = new AndroidScreensController(folder, recorder);
    await controller.RecordAsync("android:test", true, default);
    await Assert.ThrowsAsync<IOException>(() => controller.RecordAsync("android:test", false, default));
    var path = controller.LastRecordingPath("android:test"); Assert.True(File.Exists(path)); Assert.True(controller.PendingRecording("android:test"));
    recorder.FailRemove = false; await controller.FinishRecordingsAsync(default);
    Assert.Equal(1, recorder.Saves); Assert.Equal(1, recorder.Removed); Assert.Equal(path, controller.LastRecordingPath("android:test"));
    Assert.False(controller.HasRecordings);
  }

  [Fact] public async Task ShutdownWaitsForAnInFlightStartAndSavesItsLease()
  {
    var recorder = new Recorder { StartEntered = new(TaskCreationOptions.RunContinuationsAsynchronously), StartRelease = new(TaskCreationOptions.RunContinuationsAsynchronously) };
    var controller = new AndroidScreensController(folder, recorder);
    var starting = controller.RecordAsync("android:test", true, default);
    await recorder.StartEntered.Task.WaitAsync(TimeSpan.FromSeconds(3));
    var visibleToShutdown = controller.HasRecordings;
    var finishing = controller.FinishRecordingsAsync(default);
    var prematurelyFinished = finishing.IsCompleted;
    recorder.StartRelease.SetResult(); await starting; await finishing;
    Assert.True(visibleToShutdown); Assert.False(prematurelyFinished);
    Assert.False(controller.HasRecordings); Assert.Equal(1, recorder.Saves); Assert.Equal(1, recorder.Removed);
  }

}
