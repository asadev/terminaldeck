using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class McpConnectionIdentityTests
{
  [Fact]
  public async Task CancellationAndDuplicateIdsStayInsideTheirTransportConnection()
  {
    var door = new McpDoor(new FakePermission()); var caller = door.RegisterCaller(McpTests.Grant("sessions.list"), (_, _, _, _, _) => ValueTask.FromResult(true));
    var calls = 0; var entered = new[] { new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously) };
    var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    door.Register("sessions.list", async (_, _, ct) => { entered[Interlocked.Increment(ref calls) - 1].TrySetResult(); await finish.Task.WaitAsync(ct); return JsonSerializer.SerializeToElement(new { ok = true }); });
    var endpoint = new McpHttpEndpoint(door, new("http://127.0.0.1:4321/mcp"), "test");
    McpHttpRequest Request(string? connection, string method, object args, int? id = 7) => new() { Method = "POST", Path = "/mcp", Host = "127.0.0.1:4321", ConnectionId = connection, Authorization = "Bearer " + caller.Token, Body = JsonSerializer.SerializeToUtf8Bytes(new { jsonrpc = "2.0", id, method, @params = args }, new JsonSerializerOptions { DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull }) };
    foreach (var connection in new[] { "a", "b" }) await endpoint.HandleAsync(Request(connection, "initialize", new { protocolVersion = "2025-06-18" }, 0));
    var a = endpoint.HandleAsync(Request("a", "tools/call", new { name = "sessions_list", arguments = new { } })).AsTask(); await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(2));
    var b = endpoint.HandleAsync(Request("b", "tools/call", new { name = "sessions_list", arguments = new { } })).AsTask(); await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(2));
    Assert.Contains("already running", Encoding.UTF8.GetString((await endpoint.HandleAsync(Request("a", "tools/call", new { name = "sessions_list", arguments = new { } }))).Body));
    await endpoint.HandleAsync(Request(null, "notifications/cancelled", new { requestId = 7 }, null));
    Assert.False(a.IsCompleted); Assert.False(b.IsCompleted);
    await endpoint.HandleAsync(Request("a", "notifications/cancelled", new { requestId = 7 }, null));
    Assert.Contains("cancelled", Encoding.UTF8.GetString((await a.WaitAsync(TimeSpan.FromSeconds(2))).Body)); Assert.False(b.IsCompleted);
    finish.TrySetResult(); Assert.DoesNotContain("error", Encoding.UTF8.GetString((await b.WaitAsync(TimeSpan.FromSeconds(2))).Body));
  }
}
