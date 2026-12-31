using System.Threading.Channels;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class RelayMcpCancellationTests
{
  private sealed class Socket : IRelaySocket
  {
    public readonly Channel<byte[]> Incoming = Channel.CreateUnbounded<byte[]>();
    public Task ConnectAsync(Uri address, ReadOnlyMemory<byte> secret, CancellationToken ct) => Task.CompletedTask;
    public ValueTask SendAsync(ReadOnlyMemory<byte> packet, CancellationToken ct) => ValueTask.CompletedTask;
    public async ValueTask<byte[]?> ReceiveAsync(CancellationToken ct) => await Incoming.Reader.ReadAsync(ct);
    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
  }
  private sealed class Calls : IRelayMcpApplication
  {
    public readonly Channel<byte> Began = Channel.CreateUnbounded<byte>();
    public readonly Channel<byte> Ended = Channel.CreateUnbounded<byte>();
    public async ValueTask<IReadOnlyList<byte[]>> ReceiveAsync(ReadOnlyMemory<byte> payload, CancellationToken ct)
    {
      var id = payload.Span[0]; await Began.Writer.WriteAsync(id, ct);
      try { await Task.Delay(Timeout.Infinite, ct); return []; }
      finally { Ended.Writer.TryWrite(id); }
    }
  }
  [Fact(Timeout = 10000)]
  public async Task CallerGonePacketCancelsOnlyItsCallAndTheNextCallerStillRuns()
  {
    using var identity = NoiseIdentity.Generate(); var calls = new Calls();
    await using var connection = new RelayHostConnection(identity, new TestApplication(), calls);
    await using var socket = new Socket(); using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var run = connection.RunAsync(socket, stop.Token);
    async Task Send(RelayKind kind, byte id) => await socket.Incoming.Writer.WriteAsync(new RelayPacket(kind, [id, ..new byte[15]], [id]).Encode(), stop.Token);
    try
    {
      await Send(RelayKind.McpRequest, 1); Assert.Equal(1, await calls.Began.Reader.ReadAsync(stop.Token));
      await Send(RelayKind.McpCancel, 1); Assert.Equal(1, await calls.Ended.Reader.ReadAsync(stop.Token));
      await Send(RelayKind.McpRequest, 2); Assert.Equal(2, await calls.Began.Reader.ReadAsync(stop.Token));
      await Send(RelayKind.McpCancel, 1); await Task.Delay(30); Assert.False(calls.Ended.Reader.TryRead(out _));
      await Send(RelayKind.McpCancel, 2); Assert.Equal(2, await calls.Ended.Reader.ReadAsync(stop.Token));
    }
    finally { stop.Cancel(); await Assert.ThrowsAnyAsync<OperationCanceledException>(() => run); }
  }
}
