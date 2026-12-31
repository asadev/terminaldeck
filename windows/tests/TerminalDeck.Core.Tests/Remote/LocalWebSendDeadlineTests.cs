using System.Net.WebSockets;
using System.Reflection;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class LocalWebSendDeadlineTests
{
  private sealed class Socket(bool slow) : WebSocket
  {
    private WebSocketState state = WebSocketState.Open;
    public int Sends;
    public override WebSocketState State => state;
    public override WebSocketCloseStatus? CloseStatus => null;
    public override string? CloseStatusDescription => null;
    public override string? SubProtocol => null;
    public override void Abort() => state = WebSocketState.Aborted;
    public override void Dispose() { }
    public override Task CloseAsync(WebSocketCloseStatus status, string? description, CancellationToken ct) => Task.CompletedTask;
    public override Task CloseOutputAsync(WebSocketCloseStatus status, string? description, CancellationToken ct) => Task.CompletedTask;
    public override Task<WebSocketReceiveResult> ReceiveAsync(ArraySegment<byte> bytes, CancellationToken ct) => throw new NotSupportedException();
    public override async Task SendAsync(ArraySegment<byte> bytes, WebSocketMessageType type, bool end, CancellationToken ct)
    { Sends++; if (slow) await Task.Delay(Timeout.Infinite, ct); }
  }
  private static void AddPeer(LocalWebHost host, string id, WebSocket socket, CancellationTokenSource life)
  {
    var type = typeof(LocalWebHost).GetNestedType("Peer", BindingFlags.NonPublic)!;
    var constructor = type.GetConstructors(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).Single();
    var peer = constructor.Invoke([socket, constructor.GetParameters()[1].ParameterType == typeof(CancellationToken) ? life.Token : life]);
    var peers = typeof(LocalWebHost).GetField("peers", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(host)!;
    Assert.True((bool)peers.GetType().GetMethod("TryAdd")!.Invoke(peers, [id, peer])!);
  }
  private static ValueTask Send(LocalWebHost host, string id) => (ValueTask)typeof(LocalWebHost).GetMethod("PublishAsync", BindingFlags.Instance | BindingFlags.NonPublic)!.Invoke(host, [id, new byte[64], CancellationToken.None])!;
  [Fact(Timeout = 25000)]
  public async Task SlowReaderIsRetiredAfterOneDeadlineAndAnotherReaderStillWorks()
  {
    var trust = new DeviceTrust(new TestTrustStore()); var hub = new PhoneTransportHub(new TestApplication());
    await using var host = new LocalWebHost(Path.GetTempPath(), trust, hub);
    using var slowLife = new CancellationTokenSource(); using var ownLife = new CancellationTokenSource();
    var slow = new Socket(true); var own = new Socket(false);
    AddPeer(host, "slow", slow, slowLife); AddPeer(host, "owner", own, ownLife);
    await Assert.ThrowsAnyAsync<OperationCanceledException>(async () => await Send(host, "slow"));
    Assert.True(slowLife.IsCancellationRequested); Assert.Equal(WebSocketState.Aborted, slow.State);
    await Send(host, "slow"); Assert.Equal(1, slow.Sends);
    await Send(host, "owner"); Assert.Equal(1, own.Sends); Assert.False(ownLife.IsCancellationRequested); Assert.Equal(WebSocketState.Open, own.State);
  }
}
