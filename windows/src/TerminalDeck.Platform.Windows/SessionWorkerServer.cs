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
  private readonly TerminalDrawingStart liveDrawing = new();
  // A new size being drawn (TerminalRedraw): what is printed meanwhile.
  private StringBuilder? held;
  private TerminalRedraw.Watch watch = new();
  private sealed class RepairCycle { public int Scheduled; }
  private sealed record LateRedraw(TerminalRedraw.Before Before, TerminalSize Size, int Tall, string High, bool DrewHigh,
    IReadOnlyList<TerminalRedraw.Piece> Overtaken, int RealFrom, RepairCycle Cycle, int MinimumLetters = 0, bool Live = false, bool CapturedTall = false);
  private LateRedraw? late;
  private int lateRepairScheduled;
  private long lastHeldOutput;
  // The size the console has; null while a call that gives it another one has not succeeded.
  private TerminalSize? inConsole = launch.Size;
  private TerminalSizeDelivery? sizes;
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
    sizes = new(GiveAsync, TerminalSizeDelivery.LogIn(root.DirectoryPath));
    using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct, stopping.Token);
    var output = PumpAsync(lifetime.Token);
    var exit = ObserveExitAsync(output, lifetime.Token);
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
      sizes.End(); lifetime.Cancel(); await terminal.DisposeAsync();
      try { await Task.WhenAll(output, exit); } catch (OperationCanceledException) { }
      await Task.WhenAll(clients.Values);
    }
  }
  private WorkerSnapshot Snapshot()
  {
    // Native process exit precedes draining its queued output. Until the final
    // exit code is published, this worker still owns work: an attach/reset
    // snapshot must not let the keeper retire it and lose those last bytes.
    var finished = exitCode.HasValue;
    return new(Key, Id, sequence, replay.Snapshot(), finished ? terminal!.ActiveProcessCount : Math.Max(1, terminal!.ActiveProcessCount),
      finished && terminal.RootExited, exitCode, replaySize, terminal.ProcessId, rootStartedAt, whole);
  }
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
        if (held is not null)
        {
          held.Append(text); lastHeldOutput = Environment.TickCount64; watch.Feed(text, lastHeldOutput);
          if (late is not null) ScheduleLateRepair(ct);
          continue;
        }
        var provider = launch.Session.Definition.Provider;
        if (TerminalRedraw.Applies(provider) || provider == "shell" && modes.FocusReporting && TerminalRedraw.Applies(provider, replay.Snapshot(), replaySize, modes))
        {
          var next = liveDrawing.Read(text);
          if (next.Plain.Length > 0) { replay.Append(next.Plain); Publish("data", next.Plain); }
          if (next.Drawing is { } drawing)
          {
            var pieces = new List<TerminalRedraw.Piece>();
            if (!whole && launch.Session.ReplayPrefix.Length > 0) pieces.Add(new(launch.Session.ReplayPrefix, launch.Session.ReplaySize ?? launch.Size));
            pieces.Add(new(replay.Snapshot(), replaySize));
            if (TerminalRedraw.Before.Read(pieces) is { } before)
            {
              held = new(drawing); lastHeldOutput = Environment.TickCount64; watch = new(TerminalRedraw.MinimumDrawingLetters(before));
              watch.Feed(drawing, lastHeldOutput);
              late = new(before, replaySize, TerminalRedraw.TallRows(replaySize) ?? replaySize.Rows, "", false, [], 0, new(), Live: true);
              ScheduleLateRepair(ct);
            }
            else { replay.Append(drawing); Publish("data", drawing); }
          }
        }
        else { FlushDrawingPrefix(); replay.Append(text); Publish("data", text); }
      }
    }
    lock (gate) FlushDrawingPrefix();
  }
  private void FlushDrawingPrefix()
  {
    var text = liveDrawing.Flush();
    if (text.Length > 0) { replay.Append(text); Publish("data", text); }
  }
  // Gives the program its new size (TerminalSizeDelivery). A size counts as given only when the console has taken it.
  private async ValueTask GiveAsync(TerminalSize size, CancellationToken ct)
  {
    bool redraw, pending, capturedTall;
    lock (gate) { FlushDrawingPrefix(); pending = late is not null; capturedTall = late is { CapturedTall: true } high && high.Size == size; redraw = pending || TerminalRedraw.Applies(launch.Session.Definition.Provider, replay.Snapshot(), replaySize, modes); }
    if (size == inConsole && !pending) return;
    // A late tall layout needs only the real size. An already-correct live frame never requests another resize.
    if (capturedTall) { await ConsoleAsync(size, ct); lock (gate) Sized(size); return; }
    if (!redraw) { await ConsoleAsync(size, ct); lock (gate) Sized(size); return; }
    // A Claude Code session is left with one clean screen (TerminalRedraw says why and how), which reaches everybody as a reset.
    try { await RedrawAsync(size, ct); }
    // Whatever else goes wrong with the clean screen, the program gets its size, as before. A size the console did not take is given again.
    catch (Exception ex) when (ex is not (OutOfMemoryException or IOException or OperationCanceledException or InvalidOperationException))
    {
      size = sizes!.Newest();
      TerminalSizeDelivery.LogIn(root.DirectoryPath)($"{size.Columns}x{size.Rows} {ex.GetType().Name} {ex.StackTrace?.Split('\n')[0].Trim()}");
      bool keeping; lock (gate) keeping = late is not null;
      if (keeping) { await ConsoleAsync(size, ct); lock (gate) Sized(size); }
      else await PlainSizeAsync(size, ct);
    }
  }
  private async Task ConsoleAsync(TerminalSize size, CancellationToken ct)
  {
    inConsole = null; await terminal!.StretchAsync(size, ct); inConsole = size;
  }
  private void Sized(TerminalSize size) { if (replaySize != size) { replaySize = size; Publish("geometry"); } }
  // What the console host paints for the new size waits for the call, so viewers hear of the size before it.
  private async Task PlainSizeAsync(TerminalSize size, CancellationToken ct)
  {
    lock (gate) { if (held is not null) Release(); held = new(); }
    try { await ConsoleAsync(size, ct); }
    finally { lock (gate) { if (inConsole == size) Sized(size); if (held is not null) Release(); } }
  }
  private async Task RedrawAsync(TerminalSize size, CancellationToken ct)
  {
    var pieces = new List<TerminalRedraw.Piece>(); var taken = 0; bool alone;
    TerminalRedraw.Before? before = null; var overtaken = new List<TerminalRedraw.Piece>(); var cycle = new RepairCycle();
    var tall = TerminalRedraw.TallRows(size) ?? size.Rows; var started = Environment.TickCount64;
    lock (gate)
    {
      if (late is { } previous && held is not null)
      {
        before = previous.Before; cycle = previous.Cycle; overtaken.AddRange(previous.Overtaken);
        overtaken.Add(new(previous.High, new(previous.Size.Columns, previous.Tall), Superseded: true));
        overtaken.Add(new(held.ToString(previous.RealFrom, held.Length - previous.RealFrom), previous.Size, Superseded: true));
      }
      else
      {
        if (!whole && launch.Session.ReplayPrefix.Length > 0) pieces.Add(new(launch.Session.ReplayPrefix, launch.Session.ReplaySize ?? launch.Size));
        pieces.Add(new(replay.Snapshot(), replaySize));
      }
      late = null; held = new(); alone = modes.WholeScreen;
    }
    // One drawing: a size, and all that is printed until the program has drawn for it or its time is up.
    async Task<(string Text, bool Drew, string State)> DrawAsync(TerminalSize given, int cap)
    {
      lock (gate) watch = new(before is null ? 1 : TerminalRedraw.MinimumDrawingLetters(before));
      var until = Environment.TickCount64 + cap;
      await ConsoleAsync(given, ct);
      while (true)
      {
        await Task.Delay(10, ct); var now = Environment.TickCount64;
        lock (gate)
        {
          if (held is null) throw new InvalidOperationException("The program ended.");
          if (!watch.Settled(now) && now < until) continue;
          var text = held.ToString(taken, held.Length - taken);
          var drawn = watch.Settled(now) && TerminalRedraw.PaintComplete(before!, given, text);
          if (!drawn && now < until) continue;
          taken = held.Length; return (text, drawn, modes.Bytes);
        }
      }
    }
    try
    {
      // A program that has the whole screen to itself draws all of it at any size, and has no history to clean.
      before ??= alone ? null : TerminalRedraw.Before.Read(pieces);
      if (before is null || TerminalRedraw.TallRows(size) is not { } requestedTall)
      {
        await PlainSizeAsync(size, ct); return;
      }
      tall = requestedTall;
      var high = await DrawAsync(new(size.Columns, tall), TerminalRedraw.TallCap);
      while (true)
      {
        var width = size.Columns;
        var newer = sizes!.Newest(); if (newer == size) break;
        size = newer;
        // Only the height is another one: the tall screen is right, and would not be drawn again.
        if (size.Columns == width && size.Rows < tall) continue;
        overtaken.Add(new(high.Text, new(width, tall), Superseded: true));
        if (size.Columns == width || TerminalRedraw.TallRows(size) is not { } again) { high = ("", false, ""); break; }
        high = await DrawAsync(new(size.Columns, tall = again), TerminalRedraw.TallCap);
      }
      var realFrom = taken; var real = await DrawAsync(size, TerminalRedraw.RealCap);
      var screen = TerminalRedraw.Compose(before, size, tall, high.Text, high.Drew, real.Text, real.State, out var rest, out var measure, overtaken);
      if (screen is not null && measure is { Complete: true, Again: { } onceMore } && sizes!.Newest() == size)
      {
        // Its two drawings do not tell how they belong together: it is asked for both once more, before anything is shown. It
        // answers in some milliseconds; nobody waits much longer than for a program that does not draw at all.
        TerminalSizeDelivery.LogIn(root.DirectoryPath)($"terminal redraw: {size.Columns}x{size.Rows} asked once more, its text changed between the two drawings");
        var pair = screen + rest; var behind = taken; string begun;
        int Left(int cap) => (int)Math.Clamp(started + TerminalRedraw.TallCap + TerminalRedraw.RealCap - Environment.TickCount64, 200, cap);
        // What came behind the first two was written for those and is in the next ones; only its end can be the beginning of something.
        lock (gate) { if (held is null) return; begun = TerminalRedraw.RetainUnfinished(new(rest + held.ToString(taken, held.Length - taken), size)).Text; taken = held.Length; }
        before = onceMore; overtaken.Clear();
        high = await DrawAsync(new(size.Columns, tall), Left(TerminalRedraw.TallCap)); high = high with { Text = begun + high.Text };
        realFrom = taken; real = await DrawAsync(size, Left(TerminalRedraw.RealCap));
        if (!high.Drew && !real.Drew)
        {
          // It did not draw: what it drew before is what there is, with all it printed since.
          lock (gate)
          {
            if (held is null) return;
            var since = held.ToString(behind, held.Length - behind);
            if (!since.Contains("\u001b[H", StringComparison.Ordinal))
            { replay.Replace(pair + since); held = null; late = null; whole = true; replaySize = size; Publish("reset", redrawn: true); return; }
          }
          before = TerminalRedraw.Before.Read([new(pair, size)]) ?? before;
        }
        screen = TerminalRedraw.Compose(before, size, tall, high.Text, high.Drew, real.Text, real.State, out rest, out measure);
      }
      if (screen is not null && (high.Drew || real.Drew)) TerminalSizeDelivery.LogIn(root.DirectoryPath)($"terminal redraw: {size.Columns}x{size.Rows} {measure.Line}");
      lock (gate)
      {
        if (held is null) return;
        var complete = screen is not null && measure.Complete && held.Length == taken && TerminalRedraw.PaintComplete(before, size, real.Text);
        if (complete) { replay.Replace(screen + rest); held = null; late = null; }
        else
        {
          late = new(before, size, tall, high.Text, high.Drew, overtaken.ToArray(), realFrom, cycle, measure.MinimumLetters);
          replay.Replace(screen ?? TerminalRedraw.Readable(before, size, real.State, [.. overtaken, new(high.Text, new(size.Columns, tall)), new(real.Text, size)]));
          ScheduleLateRepair(ct); ScheduleRepairSizes(cycle, ct);
        }
        whole = true;
        replaySize = size; Publish("reset", redrawn: true);
      }
    }
    finally
    {
      lock (gate) if (held is not null && late is null)
      {
        if (before is null) Release();
        else
        {
          // A failed console/compose step keeps the readable page too. The size delivery owns its retry.
          late = new(before, size, tall, "", false, overtaken.ToArray(), 0, cycle);
          replay.Replace(TerminalRedraw.Readable(before, size, modes.Bytes, [.. overtaken, new(held.ToString(), size)]));
          replaySize = size; whole = true; Publish("reset", redrawn: true); ScheduleLateRepair(ct); ScheduleRepairSizes(cycle, ct);
        }
        if (inConsole == size) Sized(size);
      }
    }
  }
  // A cap ends the immediate resize wait, never the readable screen's ownership. Late marked or bare drawings
  // are retried after their quiet boundary; a newer resize carries all of this transaction's printing forward.
  private void ScheduleLateRepair(CancellationToken ct)
  {
    if (Interlocked.CompareExchange(ref lateRepairScheduled, 1, 0) != 0) return;
    _ = RepairLateAsync(ct);
  }
  private async Task RepairLateAsync(CancellationToken ct)
  {
    var count = -1;
    try
    {
      LateRedraw pending; string real, state;
      while (true)
      {
        await Task.Delay(35, ct);
        lock (gate)
        {
          if (late is null || held is null) return;
          var now = Environment.TickCount64;
          if (!(late.Live && watch.Settled(now)) && now - lastHeldOutput < 30 && held.Length < SessionKeeper.MaximumReplayBytes * 2) continue;
          pending = late; count = held.Length; real = held.ToString(pending.RealFrom, count - pending.RealFrom); state = modes.Bytes; break;
        }
      }
      var openFrame = real.LastIndexOf("\u001b[?2026h", StringComparison.Ordinal) > real.LastIndexOf("\u001b[?2026l", StringComparison.Ordinal);
      if (pending.Live && !openFrame && !pending.DrewHigh && TerminalDrawingStart.ErasedRows(real) == pending.Tall && pending.Tall > pending.Size.Rows)
      {
        lock (gate)
        {
          if (late != pending || held is null || held.Length != count) return;
          late = pending with { High = real, DrewHigh = true, RealFrom = count, CapturedTall = true };
          sizes?.Ask(pending.Size);
        }
        return;
      }
      var screen = TerminalRedraw.Compose(pending.Before, pending.Size, pending.Tall, pending.High, pending.DrewHigh,
        real, state, out var rest, out var measure, pending.Overtaken, minimumLetters: pending.MinimumLetters > 0 ? pending.MinimumLetters : null);
      var complete = screen is not null && measure.Complete && TerminalRedraw.PaintComplete(pending.Before, pending.Size, real);
      screen ??= TerminalRedraw.Readable(pending.Before, pending.Size, state,
        [.. pending.Overtaken, new(pending.High, new(pending.Size.Columns, pending.Tall)), new(real, pending.Size)]);
      var unfinished = complete ? null : TerminalRedraw.RetainUnfinished(new(real, pending.Size));
      var pressed = complete ? null : TerminalRedraw.Before.Read([new(screen, pending.Size)]);
      lock (gate)
      {
        if (late != pending || held is null || held.Length != count) return;
        if (complete) { held = null; late = null; }
        else if (pressed is not null && unfinished is not null)
        {
          // The safe page now owns processed printing. Retain only an unfinished frame/control tail, so a stalled
          // redraw cannot keep hours of output or every superseded width in a growing StringBuilder.
          held = new(unfinished.Text); late = new(pressed, pending.Size, pending.Tall, "", false, [], 0, pending.Cycle, pending.MinimumLetters, pending.Live, pending.CapturedTall);
        }
        var shown = complete ? screen + rest : screen;
        var changed = replay.Snapshot() != shown;
        if (changed) { replay.Replace(shown); whole = true; replaySize = pending.Size; Publish("reset", redrawn: true); }
      }
    }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    catch (Exception ex) when (ex is not OutOfMemoryException)
    { TerminalSizeDelivery.LogIn(root.DirectoryPath)("late terminal drawing: " + ex.GetType().Name); }
    finally
    {
      Interlocked.Exchange(ref lateRepairScheduled, 0);
      lock (gate) if (!ct.IsCancellationRequested && late is not null && held is not null && count >= 0 && held.Length != count) ScheduleLateRepair(ct);
    }
  }
  private void ScheduleRepairSizes(RepairCycle cycle, CancellationToken ct)
  {
    if (Interlocked.Exchange(ref cycle.Scheduled, 1) != 0) return;
    _ = RepairSizesAsync(cycle, ct);
  }
  private async Task RepairSizesAsync(RepairCycle cycle, CancellationToken ct)
  {
    try
    {
      foreach (var seconds in new[] { 1, 2, 5, 10, 30 })
      {
        await Task.Delay(TimeSpan.FromSeconds(seconds), ct);
        lock (gate)
        {
          if (late is not { } pending || pending.Cycle != cycle) return;
          sizes?.Ask(pending.Size);
        }
      }
    }
    catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
    finally { Interlocked.Exchange(ref cycle.Scheduled, 0); }
  }
  // What was held goes out as it was printed.
  private void Release()
  {
    var text = held!.ToString(); held = null; late = null;
    if (text.Length > 0) { replay.Append(text); Publish("data", text); }
  }
  private async Task ObserveExitAsync(Task output, CancellationToken ct)
  {
    var code = await terminal!.WaitForExitAsync(ct);
    await terminal.WaitForTreeExitAsync(ct);
    sizes!.End();
    await terminal.FinishAsync(ct);
    // Finish closes the native producer. Drain its already-queued UTF-8 chunks before the keeper can retire us.
    try { await output.WaitAsync(ct); }
    catch (IOException)
    {
      // The native producer has finished; a broken output pipe cannot yield more bytes now.
      // Keep the last readable replay and finish the receipt rather than holding an empty job forever.
      Trace.TraceWarning("The ended session output pipe closed before its final read completed.");
    }
    // The last words of a program that ended while its new size was being drawn come before the news of its end.
    lock (gate)
    {
      if (held is not null && late is { } pending)
      {
        replay.Replace(TerminalRedraw.Readable(pending.Before, pending.Size, modes.Bytes,
          [.. pending.Overtaken, new(pending.High, new(pending.Size.Columns, pending.Tall)), new(held.ToString(pending.RealFrom, held.Length - pending.RealFrom), pending.Size)]));
        held = null; late = null; whole = true; replaySize = pending.Size; Publish("reset", redrawn: true);
      }
      else if (held is not null) Release();
      exitCode = code; Publish("status");
    }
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
            // Typing goes on meanwhile. The size is given from here on, however often the console refuses it.
            sizes!.Ask(size, request.Order);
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
