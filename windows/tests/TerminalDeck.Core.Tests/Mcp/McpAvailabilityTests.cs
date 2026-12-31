using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class McpAvailabilityTests
{
  [Fact]
  public async Task RegisteredToolsListAndCallDoNotWaitForAnotherToolOwnerAndCallerLeavingCancelsItsCall()
  {
    var door = new McpDoor(new FakePermission());
    var caller = door.RegisterCaller(McpTests.Grant("sessions.list", "devices.list"), (_, _, _, _, _) => ValueTask.FromResult(true));
    var began = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    door.Register("sessions.list", async (_, _, ct) => { began.TrySetResult(); await Task.Delay(Timeout.Infinite, ct); return JsonSerializer.SerializeToElement(new { }); });
    var endpoint = new McpHttpEndpoint(door, new("http://127.0.0.1:4321/mcp"), "test");
    McpHttpRequest Request(int id, string method, object args) => new() { Method = "POST", Path = "/mcp", Host = "127.0.0.1:4321", Authorization = "Bearer " + caller.Token, Body = JsonSerializer.SerializeToUtf8Bytes(new { jsonrpc = "2.0", id, method, @params = args }) };
    await endpoint.HandleAsync(Request(0, "initialize", new { protocolVersion = "2025-06-18" }));
    var list = await endpoint.HandleAsync(Request(1, "tools/list", new { })).AsTask().WaitAsync(TimeSpan.FromSeconds(1));
    Assert.Contains("sessions_list", Encoding.UTF8.GetString(list.Body)); Assert.DoesNotContain("devices_list", Encoding.UTF8.GetString(list.Body));
    using var left = new CancellationTokenSource();
    var call = endpoint.HandleAsync(Request(2, "tools/call", new { name = "sessions_list", arguments = new { } }), left.Token).AsTask();
    await began.Task.WaitAsync(TimeSpan.FromSeconds(1)); left.Cancel();
    Assert.Contains("cancelled", Encoding.UTF8.GetString((await call.WaitAsync(TimeSpan.FromSeconds(1))).Body));
    Assert.Equal(200, (await endpoint.HandleAsync(Request(3, "ping", new { }))).Status);
  }
}
