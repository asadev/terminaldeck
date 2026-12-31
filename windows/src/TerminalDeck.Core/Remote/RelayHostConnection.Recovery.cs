using System.Diagnostics;
using System.Text.Json;

namespace TerminalDeck.Core.Remote;

// The existing ordered control channel, retained across a negotiated move back.
// Transport proof frames never enter this sequence.
public sealed class LinkReplay
{
  public const int MaximumBytes = 8 * 1024 * 1024;
  private readonly Queue<byte[]> sent = new();
  private long first, bytes;
  public long Count { get; private set; }
  public void Handed(byte[] message)
  {
    sent.Enqueue(message.ToArray()); Count++; bytes += message.Length;
    while (bytes > MaximumBytes && sent.TryDequeue(out var old)) { bytes -= old.Length; first++; }
  }
  public IReadOnlyList<byte[]> After(long got)
  {
    if (got < first || got > Count) throw new ProtocolException("The direct link cannot be replayed exactly.");
    return sent.Skip(checked((int)(got - first))).ToArray();
  }
}

public sealed class LinkPayloadProof(string id, long opened, TimeProvider clock, bool fast = false, bool probeOnly = false)
{
  public static readonly string FullPadding = new('x', 16384);
  private readonly long openedAt = opened;
  private readonly HashSet<int> echoes = [], received = [];
  private long lastEcho = opened, nextProbe = opened;
  private int sent;
  private bool peerSmall;
  public string Id { get; } = id;
  public bool Local { get; private set; }
  public bool Peer { get; set; }
  public bool MayMove => !probeOnly && (fast || Local && Peer);
  public bool Expired(long now) => clock.GetElapsedTime(lastEcho, now) >= TimeSpan.FromSeconds(4) ||
    !fast && !(Local && Peer) && clock.GetElapsedTime(openedAt, now) >= TimeSpan.FromSeconds(10) ||
    probeOnly && clock.GetElapsedTime(openedAt, now) >= TimeSpan.FromSeconds(60);
  public TimeSpan Due(long now)
  {
    var probe = nextProbe <= now ? TimeSpan.Zero : clock.GetElapsedTime(now, nextProbe);
    var stall = TimeSpan.FromSeconds(4) - clock.GetElapsedTime(lastEcho, now);
    return probe < stall ? probe : stall;
  }
  public bool Prove(long now)
  {
    if (Local || fast || echoes.Count < 7 || received.Count < 7 || clock.GetElapsedTime(openedAt, now) < TimeSpan.FromSeconds(3) || clock.GetElapsedTime(lastEcho, now) > TimeSpan.FromSeconds(1)) return false;
    return Local = true;
  }
  public byte[]? Probe(long now)
  {
    if (now < nextProbe || sent >= 1_000_000) return null;
    sent++; echoes.RemoveWhere(n => n <= sent - 32);
    nextProbe = now + (long)((Local || fast ? 2 : .5) * clock.TimestampFrequency);
    return Frame("link.probe", sent, peerSmall && !probeOnly && (Local || fast) && sent % 30 != 0);
  }
  private byte[] Frame(string type, int seq, bool small) => JsonSerializer.SerializeToUtf8Bytes(new { t = type, id = Id, seq, pad = small ? "" : FullPadding, small = true });
  public byte[]? Receive(JsonElement message, long now)
  {
    if (!message.TryGetProperty("id", out var attempt) || attempt.ValueKind != JsonValueKind.String || attempt.GetString() != Id) return null;
    if (!message.TryGetProperty("seq", out var sequence) || !sequence.TryGetInt32(out var n) || n is < 1 or > 1_000_000 ||
      !message.TryGetProperty("pad", out var padding) || padding.ValueKind != JsonValueKind.String || padding.GetString() is not { } pad || pad.Length != 0 && pad != FullPadding)
      throw new ProtocolException("The delivery proof was malformed.");
    if (message.GetProperty("t").GetString() == "link.probe") {
      received.Add(n);
      if (received.Count > 32) received.Remove(received.Min());
      peerSmall |= message.TryGetProperty("small", out var small) && small.ValueKind == JsonValueKind.True;
      return Frame("link.echo", n, pad.Length == 0);
    }
    if (n <= sent && n > sent - 32 && echoes.Add(n)) lastEcho = now;
    return null;
  }
}

public sealed partial class RelayHostConnection
{
  private bool SendControl(HostLink link, byte[] message)
  {
    lock (link.Gate) {
      if (link.Dead || Volatile.Read(ref link.Ended) != 0 || link.Connection?.Send(message, LinkLane.Control) != true) return false;
      if (link.Keep) link.Replay.Handed(message);
      return true;
    }
  }

  private async Task RunProofAsync(HostLink link)
  {
    try {
      while (!link.Stop.IsCancellationRequested) {
        byte[]? probe; bool proven, expired; TimeSpan due;
        lock (link.Gate) {
          if (link.Proof is not { } proof) return;
          var now = clock.GetTimestamp(); expired = proof.Expired(now); proven = !expired && proof.Prove(now);
          probe = expired ? null : proof.Probe(now); due = proof.Due(now);
          if (probe is not null && link.Connection?.Send(probe, LinkLane.Control) != true) expired = true;
        }
        if (expired) { await EndLinkAsync(link, "The direct link stopped delivering payloads."); return; }
        if (proven) await SignalAsync(link, JsonSerializer.SerializeToUtf8Bytes(new { t = "link.proven", id = link.ProofId }));
        await MoveAsync(link, link.Route);
        await Task.Delay(due > TimeSpan.Zero ? due : TimeSpan.FromMilliseconds(1), clock, link.Stop.Token);
      }
    }
    catch (OperationCanceledException) when (link.Stop.IsCancellationRequested) { }
    catch (Exception error) when (error is not OutOfMemoryException) { await EndLinkAsync(link, "The link proof failed (" + error.GetType().Name + ")."); }
  }

  private void ProofInbound(HostLink link, byte[] data)
  {
    try {
      using var document = JsonDocument.Parse(data);
      lock (link.Gate) {
        if (Volatile.Read(ref link.Ended) != 0 || link.Proof is not { } proof) return;
        if (proof.Expired(clock.GetTimestamp())) { _ = EndLinkAsync(link, "The direct link stopped delivering payloads."); return; }
        var echo = proof.Receive(document.RootElement, clock.GetTimestamp());
        if (echo is not null && link.Connection?.Send(echo, LinkLane.Control) != true) _ = EndLinkAsync(link, "The delivery echo could not be sent.");
      }
    }
    catch (Exception error) when (error is JsonException or ProtocolException or InvalidOperationException or FormatException) { _ = EndLinkAsync(link, "The delivery proof was malformed."); }
  }

  // Acquires the same writer as replies and pushes. Thus got freezes only after
  // every already-handled control message, and replay precedes all new output.
  private async Task<bool> RecoverLinkAsync(HostLink link, bool tell)
  {
    await writes.WaitAsync(life.Token);
    try {
      byte[]? back = null; bool retry = false;
      await serial.WaitAsync(life.Token);
      try {
        if (disposed || !Current(link, out var channel)) return true;
        if (!link.Keep || link.RelayGone || wire is null) return false;
        if (link.Returning || link.RelayMode && Volatile.Read(ref link.Ended) != 0) return true;
        var moved = link.HostMoved || link.ClientMoved;
        if (!moved && !link.Prove && !link.Relinked) return false;
        if (!Stop(link, preserveHeld: true)) return true;
        link.HostMoved = false; link.ClientMoved = false;
        if (moved) {
          link.Returning = true;
          back = Sealed(channel, JsonSerializer.SerializeToUtf8Bytes(new { t = "link.back", got = link.Got }));
        } else {
          link.RelayMode = true; retry = true;
          if (tell) back = Sealed(channel, EndText);
        }
      } finally { serial.Release(); }
      if (back is not null && wire is { } send) await send(back, wireLifetime);
      if (link.Returning) {
        await FinishBackLockedAsync(link);
        _ = BackDeadlineAsync(link);
      } else if (retry) ScheduleRelink(link);
      return true;
    } finally { writes.Release(); }
  }

  private async Task FinishBackAsync(HostLink link)
  {
    try {
      await writes.WaitAsync(life.Token);
      try { await FinishBackLockedAsync(link); }
      finally { writes.Release(); }
    }
    catch (Exception error) when (error is not OutOfMemoryException) { Trace.WriteLine("Link replay failed (" + error.GetType().Name + ")."); await FailStopOrTellAsync(link, false); }
  }

  private async Task FinishBackLockedAsync(HostLink link)
  {
    var packets = new List<byte[]>(); bool finished = false;
    await serial.WaitAsync(life.Token);
    try {
      if (disposed || !Current(link, out var channel) || !link.Returning || link.PeerBack is not { } got) return;
      try {
        lock (link.Gate) {
          foreach (var message in link.Replay.After(got).Concat(link.Held)) packets.Add(Sealed(channel, message));
          link.Held.Clear(); link.HeldBytes = 0;
          link.Returning = false; link.RelayMode = true; finished = true;
        }
      }
      catch (ProtocolException) { packets.Clear(); packets.Add(Close(channel.Id)); await RemoveAsync(link.Id); }
    } finally { serial.Release(); }
    if (wire is { } send) foreach (var packet in packets) await send(packet, wireLifetime);
    if (finished) ScheduleRelink(link);
  }

  private async Task BackDeadlineAsync(HostLink link)
  {
    try {
      await Task.Delay(TimeSpan.FromSeconds(10), clock, life.Token);
      if (link.Returning) await FailStopOrTellAsync(link, false);
    } catch (OperationCanceledException) when (life.IsCancellationRequested) { }
  }

  private void ScheduleRelink(HostLink old) => _ = Task.Run(async () => {
    try {
      await Task.Delay(TimeSpan.FromSeconds(Math.Min(30, 1 << Math.Min(old.Retries, 5))), clock, life.Token);
      await serial.WaitAsync(life.Token);
      try {
        if (disposed || old.Returning || old.RelayGone || !Current(old, out var channel) || !old.Retry || linkSetup?.Eligible(channel.Peer!) != old.Device) return;
        var next = new HostLink(old.Id, old.Binding, old.Device) {
          LinkOnly = old.LinkOnly, Keep = old.Keep, Prove = old.Prove, RelayMode = true, Relinked = true, Retries = old.Retries + 1
        };
        links[old.Id] = next; StartLink(next);
      } finally { serial.Release(); }
    } catch (OperationCanceledException) when (life.IsCancellationRequested) { }
    catch (Exception error) when (error is not OutOfMemoryException) { Trace.WriteLine("Link retry failed (" + error.GetType().Name + ")."); }
  });
}
