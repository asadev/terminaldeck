using System.Collections.Concurrent;

namespace TerminalDeck.Core.Remote;

/// One owner shared by the page and app tools. Inventory remains AndroidDeviceList's cache.
public sealed class AndroidScreensController(string pictures, IAndroidScreenRecorder? recorder = null)
{
  public AndroidSdkBridge Bridge { get; } = new();
  private IAndroidScreenRecorder Recorder => recorder ?? Bridge;
  public AndroidScreenUses Uses { get; } = new();
  public event Action? Changed;
  private sealed class RecordingLease(string token)
  {
    public string Token { get; } = token;
    public volatile bool Capturing = true;
    public string? SavedPath;
    public CancellationTokenSource Finished { get; } = new();
  }
  private readonly ConcurrentDictionary<string, RecordingLease> recordings = new();
  private readonly ConcurrentDictionary<string, string> savedRecordings = new(), recordingErrors = new();
  public event Action<string, string>? RecordingSaved;
  private int startingRecordings;
  private volatile bool finishingRecordings;
  public bool HasRecordings => !recordings.IsEmpty || !finishingRecordings && Volatile.Read(ref startingRecordings) > 0;
  public bool PendingRecording(string id) => recordings.ContainsKey(id);
  public string? LastRecordingPath(string id) => savedRecordings.GetValueOrDefault(id);
  public string? LastRecordingError(string id) => recordingErrors.GetValueOrDefault(id);
  private readonly ConcurrentDictionary<string, string> transitions = new();
  private readonly SemaphoreSlim recordGate = new(1, 1);
  public IReadOnlyList<AndroidScreenDevice> Devices => AndroidScreenRules.List(AndroidDeviceList.Snapshot()).Select(d => transitions.TryGetValue(d.AvdId ?? d.Id, out var state) ? d with { State = state } : d).ToArray();
  public async Task<AndroidScreenDevice> PowerAsync(AndroidScreenDevice device, CancellationToken ct)
  {
    var start = device.CanStart;
    if (!start && !device.CanStop) throw new PhoneRefusal("unavailable", "Choose a stopped emulator to start, or a running emulator to shut down.");
    var key = device.AvdId ?? device.Id;
    if (!transitions.TryAdd(key, start ? "starting" : "stopping")) throw new PhoneRefusal("unavailable", "This emulator is already changing state.");
    Changed?.Invoke();
    try {
      if (!start && PendingRecording(device.Id)) await RecordAsync(device.Id, false, ct);
      await Bridge.PowerAsync(device.Id, start, ct);
      if (!start) { await RefreshAsync(ct); return device with { Id = device.AvdId ?? device.Id, State = "shutdown" }; }
      using var wait = CancellationTokenSource.CreateLinkedTokenSource(ct); wait.CancelAfter(TimeSpan.FromSeconds(120));
      var homeRequested = false;
      try {
        while (true) {
          await RefreshAsync(wait.Token);
          var running = AndroidScreenRules.List(AndroidDeviceList.Snapshot()).FirstOrDefault(d => (d.Id == device.Id || d.AvdId == device.Id) && d.Running);
          if (running is not null) {
            try {
              if (!homeRequested && await Bridge.BootedAsync(running.Id, wait.Token)) { await Bridge.ShowHomeAsync(running.Id, wait.Token); homeRequested = true; }
              if (homeRequested && await Bridge.HomeReadyAsync(running.Id, wait.Token)) return running;
            }
            catch (PhoneRefusal) when (!wait.IsCancellationRequested) { /* Android's services can still be opening after boot_completed. */ }
          }
          await Task.Delay(1000, wait.Token);
        }
      } catch (OperationCanceledException) when (!ct.IsCancellationRequested) { throw new PhoneRefusal("unavailable", "The emulator did not finish starting within two minutes."); }
    }
    finally { transitions.TryRemove(key, out _); Changed?.Invoke(); }
  }
  public async Task RefreshAsync(CancellationToken ct)
  {
    await AndroidDeviceList.RefreshAsync(ct);
    Uses.Reconcile(Devices.Where(d => d.Running).Select(d => d.Id));
    Changed?.Invoke();
  }
  public bool Recording(string id) => recordings.TryGetValue(id, out var lease) && lease.Capturing;
  public async Task<string?> RecordAsync(string id, bool start, CancellationToken ct)
  {
    if (start) Interlocked.Increment(ref startingRecordings);
    var entered = false;
    try {
      await recordGate.WaitAsync(ct); entered = true;
      if (start) {
        if (finishingRecordings) throw new PhoneRefusal("unavailable", "Screens is closing. Start the recording after reopening the app.");
        if (recordings.ContainsKey(id)) throw new PhoneRefusal("unavailable", "This device already has a recording. Stop it or retry saving it first.");
        var active = new RecordingLease(Guid.NewGuid().ToString("N"));
        await Recorder.StartRecordingAsync(id, active.Token, ct);
        recordings[id] = active; savedRecordings.TryRemove(id, out _); recordingErrors.TryRemove(id, out _);
        _ = SaveWhenFinishedAsync(id, active);
        Changed?.Invoke(); return null;
      }
      if (!recordings.TryGetValue(id, out var lease)) {
        if (LastRecordingPath(id) is { } saved) return saved;
        throw new PhoneRefusal("unavailable", "This device is not recording.");
      }
      return await SaveRecordingAsync(id, lease, ct);
    }
    finally { if (entered) recordGate.Release(); if (start) Interlocked.Decrement(ref startingRecordings); }
  }
  private async Task<string> SaveRecordingAsync(string id, RecordingLease lease, CancellationToken ct)
  {
    // A failed local save or device-file removal retains the lease for an explicit retry.
    // Once the local file exists a retry only removes the remote copy, never rewrites the video.
    if (lease.SavedPath is null) {
      var bytes = await Recorder.StopRecordingAsync(id, lease.Token, ct);
      lease.Capturing = false; Changed?.Invoke();
      Directory.CreateDirectory(pictures);
      var path = Path.Combine(pictures, "Android-" + DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss") + "-" + lease.Token[..6] + ".mp4");
      var partial = path + ".partial";
      try { await File.WriteAllBytesAsync(partial, bytes, ct); File.Move(partial, path, true); }
      finally { if (File.Exists(partial)) File.Delete(partial); }
      lease.SavedPath = path; savedRecordings[id] = path;
    }
    await Recorder.CancelRecordingAsync(id, lease.Token);
    recordings.TryRemove(id, out _); recordingErrors.TryRemove(id, out _);
    lease.Finished.Cancel();
    var result = lease.SavedPath ?? throw new InvalidOperationException("Recording save has no file.");
    RecordingSaved?.Invoke(id, result); Changed?.Invoke(); return result;
  }
  private async Task SaveWhenFinishedAsync(string id, RecordingLease lease)
  {
    try {
      try { await Recorder.WaitRecordingAsync(id, lease.Token, lease.Finished.Token).AsTask().WaitAsync(TimeSpan.FromSeconds(125), lease.Finished.Token); }
      catch (TimeoutException) { /* Stop and save even if the SDK pipe failed to end at Android's limit. */ }
      lease.Capturing = false; Changed?.Invoke();
      using var end = new CancellationTokenSource(TimeSpan.FromSeconds(35));
      await recordGate.WaitAsync(end.Token);
      try {
        if (recordings.TryGetValue(id, out var current) && ReferenceEquals(current, lease)) await SaveRecordingAsync(id, lease, end.Token);
      }
      finally { recordGate.Release(); }
    }
    catch (OperationCanceledException) when (lease.Finished.IsCancellationRequested) { }
    catch (Exception error) when (error is not OutOfMemoryException) {
      lease.Capturing = false;
      recordingErrors[id] = error is PhoneRefusal ? error.Message : "The recording could not be saved completely. Stop recording again to retry saving it.";
      Changed?.Invoke();
    }
  }
  public async Task FinishRecordingsAsync(CancellationToken ct)
  {
    // Wait for an SDK start already holding the gate before taking this snapshot.
    // A successful drain retires new starts until the closing app is reopened.
    await recordGate.WaitAsync(ct);
    finishingRecordings = true;
    try {
      foreach (var (id, lease) in recordings.ToArray()) await SaveRecordingAsync(id, lease, ct);
    }
    catch { finishingRecordings = false; throw; }
    finally { recordGate.Release(); }
  }
  public async Task<string> PictureAsync(string id, CancellationToken ct)
  {
    var bytes = await Bridge.ScreenshotAsync(id, ct); Directory.CreateDirectory(pictures);
    var path = Path.Combine(pictures, "Android-" + DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..6] + ".png");
    await File.WriteAllBytesAsync(path, bytes, ct); return path;
  }
}
