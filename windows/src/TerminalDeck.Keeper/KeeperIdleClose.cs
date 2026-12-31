using System.Diagnostics;
using System.Text.Json;
using System.Threading.Channels;

namespace TerminalDeck.Keeper;

// Window-close can happen before the supervisor opens its pipe. Keep that
// request in the private keeper folder so startup cannot outrun app shutdown.
public static class KeeperIdleClose
{
  private sealed record RequestingApp(int Pid, long StartedUtcTicks);
  private const string Pattern = "idle-close.*.json";

  public static void Request(string keeperFolder)
  {
    using var app = Process.GetCurrentProcess();
    Save(keeperFolder, app.Id, app.StartTime.ToUniversalTime().Ticks);
  }

  // Reopening the client supersedes a previous last-window close. In
  // particular, an older supervisor can have accepted its pipe request before
  // it knew how to consume this durable copy.
  public static void CancelPending(string keeperFolder)
  {
    if (!Directory.Exists(keeperFolder)) return;
    foreach (var path in Directory.EnumerateFiles(keeperFolder, Pattern)) File.Delete(path);
  }

  internal static string Save(string keeperFolder, int pid, long startedUtcTicks)
  {
    Directory.CreateDirectory(keeperFolder);
    var path = Path.Combine(keeperFolder, "idle-close." + Guid.NewGuid().ToString("N") + ".json");
    var pending = path + ".pending";
    try
    {
      File.WriteAllBytes(pending, JsonSerializer.SerializeToUtf8Bytes(new RequestingApp(pid, startedUtcTicks)));
      File.Move(pending, path);
    }
    finally { if (File.Exists(pending)) File.Delete(pending); }
    return path;
  }

  public static Task WatchAsync(string keeperFolder, Func<CancellationToken, ValueTask<bool>> shutdownIdle, CancellationToken ct) =>
    WatchAsync(keeperFolder, shutdownIdle, WaitForAppExitAsync, ct);

  internal static async Task WatchAsync(string keeperFolder, Func<CancellationToken, ValueTask<bool>> shutdownIdle,
    Func<int, long, CancellationToken, Task<bool>> appExited, CancellationToken ct)
  {
    var pending = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true, SingleWriter = false });
    using var files = new FileSystemWatcher(keeperFolder, Pattern) { NotifyFilter = NotifyFilters.FileName };
    files.Created += (_, e) => pending.Writer.TryWrite(e.FullPath);
    files.Renamed += (_, e) => pending.Writer.TryWrite(e.FullPath);
    files.EnableRaisingEvents = true;
    // Enable the watcher first: a close racing this scan is still observed.
    foreach (var path in Directory.EnumerateFiles(keeperFolder, Pattern)) pending.Writer.TryWrite(path);
    await foreach (var path in pending.Reader.ReadAllAsync(ct))
    {
      try
      {
        if (!File.Exists(path)) continue; // The same atomic move can raise both events.
        var file = new FileInfo(path);
        if ((file.Attributes & FileAttributes.ReparsePoint) != 0 || file.Length > 1024) continue;
        var request = JsonSerializer.Deserialize<RequestingApp>(await File.ReadAllBytesAsync(path, ct));
        if (request is null || request.Pid <= 0 || request.StartedUtcTicks <= 0) continue;
        if (!await appExited(request.Pid, request.StartedUtcTicks, ct)) continue;
        if (!File.Exists(path)) continue; // A reopened client cancelled this close while its owner exited.
        // A close is a single request, not a promise to stop a later session.
        var released = await shutdownIdle(ct);
        File.Delete(path);
        if (released) return;
      }
      catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException or InvalidOperationException)
      { Trace.TraceWarning("An idle keeper close request could not be completed; existing sessions were left alone."); }
    }
  }

  private static async Task<bool> WaitForAppExitAsync(int pid, long ticks, CancellationToken ct)
  {
    try
    {
      using var app = Process.GetProcessById(pid);
      if (app.HasExited || app.StartTime.ToUniversalTime().Ticks != ticks) return true;
      await app.WaitForExitAsync(ct);
      return true;
    }
    catch (ArgumentException) { return true; } // The requesting process is already gone.
    catch (InvalidOperationException) { return true; }
    catch (System.ComponentModel.Win32Exception)
    { Trace.TraceWarning("The requesting app could not be identified; the keeper was left running."); return false; }
  }
}
