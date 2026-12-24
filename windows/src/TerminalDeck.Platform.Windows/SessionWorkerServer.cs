using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Platform;

namespace TerminalDeck.Platform.Windows;

// This process, rather than the supervisor, owns HPCON and the complete job.
public sealed class SessionWorkerServer(AppDataRoot root, WorkerLaunch launch, ReadOnlyMemory<byte> credential)
{
  private readonly object gate = new();
  private readonly Dictionary<Guid, SessionEventBuffer> watchers = [];
  private readonly CancellationTokenSource stopping = new();
  private ConPtyProcess? terminal;
  // As much as the supervisor keeps: a finished screen from here replaces its text.
  private readonly SessionReplayBuffer replay = new();
  private ulong sequence;
  private int? exitCode;
  private TerminalSize replaySize = launch.Size;
  private long rootStartedAt;
  private readonly TerminalModes modes = new();
  // A new size being drawn (TerminalRedraw): what is printed meanwhile, and the size asked for since.
  private StringBuilder? held;
  private TerminalRedraw.Watch watch = new();
  private TerminalSize? wanted;
  private bool redrawing;
  // The replay holds everything, also what was saved before this worker started.
  private bool whole;
  private string Key => launch.Session.CreationKey;
  private string Id => launch.Session.Definition.Id;

  public async Task RunAsync(CancellationToken ct)
  {
    WindowsPrivateDirectory.Ensure(WorkerPaths.DirectoryFor(root));
    using var ownership = new FileStream(WorkerPaths.PathFor(root, Key, ".lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read);
    using var process = Process.GetCurrentProcess();
    var identity = new WorkerIdentity(process.Id, process.StartTime.ToUniversalTime().Ticks, Key, Id);
    File.WriteAllBytes(WorkerPaths.PathFor(root, Key, ".identity.json"), JsonSerializer.SerializeToUtf8Bytes(identity));
    rootStartedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    terminal = (ConPtyProcess)await new ConPtyTerminalFactory().StartAsync(launch.Process, launch.Size, ct);
    using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct, stopping.Token);
    var output = PumpAsync(lifetime.Token);
    var exit = ObserveExitAsync(lifetime.Token);
    var clients = new ConcurrentDictionary<Guid, Task>();
    using var slots = new SemaphoreSlim(16);
    try
    {
      while (!lifetime.IsCancellationRequested)
      {
        await slots.WaitAsync(lifetime.Token);
        NamedPipeServerStream? pipe = null;
        try
        {
          pipe = new(WorkerPaths.Pipe(root, Key), PipeDirection.InOut, 16, PipeTransmissionMode.Byte,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly, 65536, 65536);
          await pipe.WaitForConnectionAsync(lifetime.Token);
          var accepted = pipe; var client = Guid.NewGuid();
          var start = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
          async Task Serve()
          {
            await start.Task;
            try { await ServeAsync(accepted, lifetime.Token); }
            finally { clients.TryRemove(client, out _); slots.Release(); }
          }
          clients[client] = Serve(); start.SetResult(); pipe = null;
        }
        catch { pipe?.Dispose(); slots.Release(); throw; }
      }
    }
    catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
    finally
    {
      lifetime.Cancel(); await terminal.DisposeAsync();
      try { await Task.WhenAll(output, exit); } catch (OperationCanceledException) { }
      await Task.WhenAll(clients.Values);
    }
  }
  private WorkerSnapshot Snapshot() => new(Key, Id, sequence, replay.Snapshot(), terminal!.ActiveProcessCount, terminal.RootExited, exitCode, replaySize, terminal.ProcessId, rootStartedAt, whole);
  private void Publish(string kind, string? text = null, bool redrawn = false)
  {
    var change = new SessionEvent(++sequence, Id, kind, text, exitCode, replaySize, redrawn);
    foreach (var channel in watchers.Values) channel.TryPublish(change);
  }
  private async Task PumpAsync(CancellationToken ct)
  {
    var decoder = Encoding.UTF8.GetDecoder();
    await foreach (var bytes in terminal!.ReadOutputAsync(ct))
    {
      var chars = new char[Encoding.UTF8.GetMaxCharCount(bytes.Length)];
      var count = decoder.GetChars(bytes.Span, chars, flush: false); var text = new string(chars, 0, count);
      lock (gate)
      {
        modes.Scan(text);
        if (held is not null) { held.Append(text); watch.Feed(text, Environment.TickCount64); continue; }
        replay.Append(text);
        Publish("data", text);
      }
    }
  }
  // Gives a Claude Code session its new size and leaves one clean screen (TerminalRedraw says why and how). Returns at
  // once: typing goes on, and the finished screen reaches everybody as a reset. The last size asked for wins.
  private void Redraw(TerminalSize size, CancellationToken ct)
  {
    lock (gate) { wanted = size; if (redrawing) return; redrawing = true; }
    _ = Task.Run(async () =>
    {
      while (true)
      {
        TerminalSize next;
        lock (gate) { if (wanted is not { } asked || asked == replaySize) { wanted = null; redrawing = false; return; } next = asked; wanted = null; }
        try { await RedrawAsync(next, ct); }
        // The program ended meanwhile, or its console did: what it printed is kept, and there is nothing to size.
        catch (Exception ex) when (ex is IOException or OperationCanceledException or InvalidOperationException or ObjectDisposedException) { }
        // Whatever else went wrong with the clean screen, the program gets its size, as before.
        catch (Exception ex) when (ex is not OutOfMemoryException) { await PlainSizeAsync(next, ex, ct); }
      }
    }, CancellationToken.None);
  }
  private async Task PlainSizeAsync(TerminalSize size, Exception reason, CancellationToken ct)
  {
    try
    {
      lock (gate) { replaySize = size; Publish("geometry"); }
      await terminal!.ResizeAsync(size, ct);
      Directory.CreateDirectory(Path.Combine(root.DirectoryPath, "logs"));
      File.AppendAllText(Path.Combine(root.DirectoryPath, "logs", "terminal-redraw.log"), $"{DateTimeOffset.UtcNow:O} {size.Columns}x{size.Rows} {reason.GetType().Name} {reason.StackTrace?.Split('\n')[0].Trim()}\n");
    }
    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or OperationCanceledException or InvalidOperationException or ObjectDisposedException) { }
  }
  private async Task RedrawAsync(TerminalSize size, CancellationToken ct)
  {
    var pieces = new List<TerminalRedraw.Piece>(); var taken = 0; var resized = false; bool alone;
    lock (gate)
    {
      if (!whole && launch.Session.ReplayPrefix.Length > 0) pieces.Add(new(launch.Session.ReplayPrefix, launch.Session.ReplaySize ?? launch.Size));
      pieces.Add(new(replay.Snapshot(), replaySize)); held = new(); alone = modes.WholeScreen;
    }
    // One drawing: a size, and all that is printed until the program has drawn for it or its time is up.
    async Task<(string Text, bool Drew, string State)> DrawAsync(TerminalSize given, int cap)
    {
      lock (gate) watch = new();
      var until = Environment.TickCount64 + cap;
      await terminal!.StretchAsync(given, ct);
      while (true)
      {
        await Task.Delay(10, ct); var now = Environment.TickCount64;
        lock (gate)
        {
          if (held is null) throw new InvalidOperationException("The program ended.");
          if (!watch.Done(now) && now < until) continue;
          var text = held.ToString(taken, held.Length - taken); taken = held.Length; return (text, watch.Drew, modes.Bytes);
        }
      }
    }
    try
    {
      // A program that has the whole screen to itself draws all of it at any size, and has no history to clean.
      var before = alone ? null : TerminalRedraw.Before.Read(pieces);
      if (before is null || TerminalRedraw.TallRows(size) is not { } tall)
      {
        // Viewers hear of the size first, so they have it when the console host paints.
        lock (gate) { if (held is not null) Release(); replaySize = size; Publish("geometry"); }
        await terminal!.ResizeAsync(size, ct); return;
      }
      var high = await DrawAsync(new(size.Columns, tall), TerminalRedraw.TallCap);
      while (true)
      {
        var width = size.Columns;
        lock (gate) { if (wanted is not { } newer) break; size = newer; wanted = null; }
        if (TerminalRedraw.TallRows(size) is not { } again) { high = ("", false, ""); break; }
        // Only the height is another one: the tall screen is right, and would not be drawn again.
        if (size.Columns == width) { if (size.Rows < tall) continue; high = ("", false, ""); break; }
        high = await DrawAsync(new(size.Columns, tall = again), TerminalRedraw.TallCap);
      }
      resized = true;
      var real = await DrawAsync(size, TerminalRedraw.RealCap);
      var screen = TerminalRedraw.Compose(before, size, tall, high.Text, high.Drew, real.Text, real.State, out var rest);
      lock (gate)
      {
        if (screen is null || held is null) return;
        replay.Replace(screen + rest + held.ToString(taken, held.Length - taken)); held = null; whole = true;
        replaySize = size; Publish("reset", redrawn: true);
      }
    }
    finally { lock (gate) if (held is not null) { Release(); if (resized) { replaySize = size; Publish("geometry"); } } }
  }
  // What was held goes out as it was printed.
  private void Release()
  {
    var text = held!.ToString(); held = null;
    if (text.Length > 0) { replay.Append(text); Publish("data", text); }
  }
  private async Task ObserveExitAsync(CancellationToken ct)
  {
    var code = await terminal!.WaitForExitAsync(ct);
    await terminal.WaitForTreeExitAsync(ct);
    await terminal.FinishAsync(ct);
    // The last words of a program that ended while its new size was being drawn come before the news of its end.
    lock (gate) { if (held is not null) Release(); exitCode = code; Publish("status"); }
  }
  private async Task ServeAsync(NamedPipeServerStream pipe, CancellationToken ct)
  {
    await using (pipe)
    {
      Guid? watching = null;
      try
      {
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct); deadline.CancelAfter(TimeSpan.FromSeconds(15));
        var request = await KeeperWire.ReadAsync<WorkerRequest>(pipe, cancellationToken: deadline.Token);
        if (request.CreationKey != Key || !CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(request.Secret), credential.Span)) return;
        switch (request.Operation)
        {
          case "snapshot":
            WorkerSnapshot current; lock (gate) current = Snapshot();
            await KeeperWire.WriteAsync(pipe, new WorkerMessage(Snapshot: current), true, ct); break;
          case "watch":
            var channel = new SessionEventBuffer(); WorkerSnapshot snapshot;
            lock (gate) { watching = Guid.NewGuid(); watchers[watching.Value] = channel; snapshot = Snapshot(); }
            await KeeperWire.WriteAsync(pipe, new WorkerMessage(Snapshot: snapshot), true, ct);
            await foreach (var change in channel.ReadAllAsync(ct)) await KeeperWire.WriteAsync(pipe, new WorkerMessage(Event: change), true, ct);
            break;
          case "write":
            if (request.Bytes is null || request.Bytes.Length > KeeperWire.MaximumInputBytes) return;
            await terminal!.WriteAsync(request.Bytes, ct); await KeeperWire.WriteAsync(pipe, new WorkerMessage(Success: true), true, ct); break;
          case "resize":
            var size = request.Size ?? throw new ArgumentException();
            if (TerminalRedraw.Applies(launch.Session.Definition.Provider))
            {
              size.Validate(); Redraw(size, ct);
              await KeeperWire.WriteAsync(pipe, new WorkerMessage(Success: true), true, ct); break;
            }
            await terminal!.ResizeAsync(size, ct);
            lock (gate) { if (replaySize != size) { replaySize = size; Publish("geometry"); } }
            await KeeperWire.WriteAsync(pipe, new WorkerMessage(Success: true), true, ct); break;
          case "quit":
            await terminal!.QuitAsync(ct); await KeeperWire.WriteAsync(pipe, new WorkerMessage(Success: true), true, ct); stopping.Cancel(); break;
        }
      }
      catch (Exception ex) when (ex is IOException or OperationCanceledException or ArgumentException or InvalidOperationException) { }
      finally { if (watching is { } id) lock (gate) watchers.Remove(id); }
    }
  }
}
