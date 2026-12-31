using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed partial class AppToolServerTests
{
  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task EndingOneCallersSocketCancelsItsToolWhileTheOtherCallerKeepsRunning(bool reset)
  {
    await using var f = new Fixture(); var entered = new[] { new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously) };
    var gone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var calls = 0;
    f.Door.Register("sessions.list", async (_, _, ct) =>
    {
      var index = Interlocked.Increment(ref calls) - 1; entered[index].TrySetResult();
      try { await finish.Task.WaitAsync(ct); return JsonSerializer.SerializeToElement(new { ok = true }); }
      catch (OperationCanceledException) { if (index == 0) gone.TrySetResult(); throw; }
    });
    var a = Guid.NewGuid().ToString("N"); var b = Guid.NewGuid().ToString("N"); await f.Initialize(a); await f.Initialize(b);
    using var socket = new TcpClient(); await socket.ConnectAsync(IPAddress.Loopback, f.Server.Address.Port);
    var body = Body("tools/call", new { name = "sessions_list", arguments = new { } }, 7);
    var raw = $"POST /mcp HTTP/1.1\r\nHost: {f.Server.Address.Authority}\r\nAuthorization: Bearer {f.Caller.Token}\r\nMcp-Session-Id: {a}\r\nContent-Length: {Encoding.UTF8.GetByteCount(body)}\r\n\r\n{body}";
    await socket.GetStream().WriteAsync(Encoding.UTF8.GetBytes(raw)); await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(2));
    var other = f.Post(b, "tools/call", new { name = "sessions_list", arguments = new { } }, 8); await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(2));
    try
    {
      if (reset) socket.LingerState = new LingerOption(true, 0);
      socket.Dispose(); await gone.Task.WaitAsync(TimeSpan.FromSeconds(2)); Assert.False(other.IsCompleted);
      finish.TrySetResult(); using var reply = await other; Assert.DoesNotContain("error", await reply.Content.ReadAsStringAsync());
    }
    finally { finish.TrySetResult(); await other; }
  }
  [Fact]
  public async Task EndingTheBridgeLifetimeClosesItsCallSocketAndTheServerReleasesTheTool()
  {
    await using var f = new Fixture(); var bridge = new TerminalDeck.Core.Mcp.McpHttpBridgeClient();
    using var initialized = await f.Bridge(bridge, "initialize", new { protocolVersion = "2025-06-18" }, 0);
    var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var gone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    f.Door.Register("sessions.list", async (_, _, ct) =>
    { entered.TrySetResult(); try { await Task.Delay(Timeout.InfiniteTimeSpan, ct); } catch (OperationCanceledException) { gone.TrySetResult(); throw; } return JsonSerializer.SerializeToElement(new { }); });
    using var lifetime = new CancellationTokenSource();
    var call = bridge.PostAsync(f.Http, f.Server.Address, f.Caller.Token, Body("tools/call", new { name = "sessions_list", arguments = new { } }, 7), lifetime.Token);
    await entered.Task.WaitAsync(TimeSpan.FromSeconds(2)); lifetime.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => call); await gone.Task.WaitAsync(TimeSpan.FromSeconds(2));
    using var next = await f.Bridge(bridge, "tools/list", new { }); Assert.Equal(HttpStatusCode.OK, next.StatusCode);
  }
}
