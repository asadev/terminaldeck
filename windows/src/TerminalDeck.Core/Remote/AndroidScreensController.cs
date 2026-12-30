using System.Collections.Concurrent;

namespace TerminalDeck.Core.Remote;

/// One owner shared by the page and app tools. Inventory remains AndroidDeviceList's cache.
public sealed class AndroidScreensController(string pictures)
{
  public AndroidSdkBridge Bridge { get; } = new();
  public AndroidScreenUses Uses { get; } = new();
  public event Action? Changed;
  private readonly ConcurrentDictionary<string, string> recordings = new();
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
      if (!start && Recording(device.Id)) await RecordAsync(device.Id, false, ct);
      await Bridge.PowerAsync(device.Id, start, ct);
      if (!start) { await RefreshAsync(ct); return device with { Id = device.AvdId ?? device.Id, State = "shutdown" }; }
      using var wait = CancellationTokenSource.CreateLinkedTokenSource(ct); wait.CancelAfter(TimeSpan.FromSeconds(120));
      try {
        while (true) {
          await RefreshAsync(wait.Token);
          var running = AndroidScreenRules.List(AndroidDeviceList.Snapshot()).FirstOrDefault(d => (d.Id == device.Id || d.AvdId == device.Id) && d.Running);
          if (running is not null && await Bridge.BootedAsync(running.Id, wait.Token)) return running;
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
  public bool Recording(string id) => recordings.ContainsKey(id);
  public async Task<string?> RecordAsync(string id, bool start, CancellationToken ct)
  {
    await recordGate.WaitAsync(ct);
    try
    {
      if (start) {
        if (recordings.ContainsKey(id)) throw new PhoneRefusal("unavailable", "This device is already recording.");
        var lease = Guid.NewGuid().ToString("N");
        await Bridge.StartRecordingAsync(id, lease, ct); recordings[id] = lease;
        Changed?.Invoke(); return null;
      }
      if (!recordings.TryGetValue(id, out var active)) throw new PhoneRefusal("unavailable", "This device is not recording.");
      // Keep the lease on failure: the person can retry saving the finished video.
      var bytes = await Bridge.StopRecordingAsync(id, active, ct);
      Directory.CreateDirectory(pictures);
      var path = Path.Combine(pictures, "Android-" + DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss") + "-" + active[..6] + ".mp4");
      await File.WriteAllBytesAsync(path, bytes, ct);
      await Bridge.CancelRecordingAsync(id, active); recordings.TryRemove(id, out _);
      Changed?.Invoke(); return path;
    }
    finally { recordGate.Release(); }
  }
  public async Task<string> PictureAsync(string id, CancellationToken ct)
  {
    var bytes = await Bridge.ScreenshotAsync(id, ct); Directory.CreateDirectory(pictures);
    var path = Path.Combine(pictures, "Android-" + DateTimeOffset.Now.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N")[..6] + ".png");
    await File.WriteAllBytesAsync(path, bytes, ct); return path;
  }
}
