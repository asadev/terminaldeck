using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using TerminalDeck.App.Integration;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Mcp
{
  public sealed partial class AppToolServerTests
  {
    private sealed class Fixture : IAsyncDisposable
    {
      private readonly string folder = Path.Combine(Path.GetTempPath(), "td-http-adapter-" + Guid.NewGuid().ToString("N"));
      public McpDoor Door { get; } = new(new FakePermission());
      public McpRegistration Caller { get; }
      public AppToolServer Server { get; }
      public HttpClient Http { get; } = new() { Timeout = TimeSpan.FromSeconds(8) };
      public Fixture()
      {
        Caller = Door.RegisterCaller(McpTests.Grant("sessions.list"), (_, _, _, _, _) => ValueTask.FromResult(true));
        Server = new(Door, AppDataRoot.Explicit(folder));
      }
      public async Task<HttpResponseMessage> Post(string? session, string method, object args, int? id = 7, string? token = null)
      {
        using var request = new HttpRequestMessage(HttpMethod.Post, Server.Address);
        request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token ?? Caller.Token);
        if (session is not null) request.Headers.Add("Mcp-Session-Id", session);
        request.Content = new StringContent(Body(method, args, id), Encoding.UTF8, "application/json");
        return await Http.SendAsync(request);
      }
      public async Task Initialize(string? session)
      {
        using var reply = await Post(session, "initialize", new { protocolVersion = "2025-06-18" }, 0);
        Assert.Equal(HttpStatusCode.OK, reply.StatusCode);
      }
      public Task<HttpResponseMessage> Bridge(McpHttpBridgeClient bridge, string method, object args, int? id = 7, string? token = null) =>
        bridge.PostAsync(Http, Server.Address, token ?? Caller.Token, Body(method, args, id), default);
      public async ValueTask DisposeAsync()
      { Http.Dispose(); await Server.DisposeAsync(); if (Directory.Exists(folder)) Directory.Delete(folder, true); }
    }
    private static string Body(string method, object args, int? id) => JsonSerializer.Serialize(new { jsonrpc = "2.0", id, method, @params = args },
      new JsonSerializerOptions { DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull });
    [Fact]
    public async Task StatelessClientsSharingCredentialAndRequestNumberRunIndependentlyThroughRealAdapter()
    {
      await using var f = new Fixture();
      var entered = new[] { new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously) };
      var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var calls = 0;
      f.Door.Register("sessions.list", async (_, _, ct) => { entered[Interlocked.Increment(ref calls) - 1].TrySetResult(); await finish.Task.WaitAsync(ct); return JsonSerializer.SerializeToElement(new { ok = true }); });
      var first = new McpHttpBridgeClient(); var second = new McpHttpBridgeClient();
      using var firstHello = await f.Bridge(first, "initialize", new { protocolVersion = "2025-06-18" }, 0);
      using var secondHello = await f.Bridge(second, "initialize", new { protocolVersion = "2025-06-18" }, 0);
      var firstId = firstHello.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single();
      var secondId = secondHello.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single(); Assert.NotEqual(firstId, secondId);
      var a = f.Bridge(first, "tools/call", new { name = "sessions_list", arguments = new { } }); await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(2));
      var b = f.Bridge(second, "tools/call", new { name = "sessions_list", arguments = new { } });
      try
      {
        await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(2));
        using var cancelled = await f.Bridge(first, "notifications/cancelled", new { requestId = 7 }, null);
        using var ar = await a.WaitAsync(TimeSpan.FromSeconds(2)); Assert.Contains("cancelled", await ar.Content.ReadAsStringAsync()); Assert.False(b.IsCompleted);
        finish.TrySetResult(); using var br = await b; Assert.DoesNotContain("error", await br.Content.ReadAsStringAsync());
        Assert.Equal(secondId, br.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single());
      }
      finally { finish.TrySetResult(); await Task.WhenAll(a, b); }
    }
    [Fact]
    public async Task IdentityIsBoundToItsAuthenticatedCallerAndLegacyClientStillWorks()
    {
      await using var f = new Fixture(); var identity = Guid.NewGuid().ToString("N"); await f.Initialize(identity);
      f.Door.Register("sessions.list", (_, _, _) => ValueTask.FromResult(JsonSerializer.SerializeToElement(new { ok = true })));
      var other = f.Door.RegisterCaller(McpTests.Grant("sessions.list"), (_, _, _, _, _) => ValueTask.FromResult(true));
      using var stolen = await f.Post(identity, "initialize", new { protocolVersion = "2025-06-18" }, 0, other.Token);
      Assert.Equal(HttpStatusCode.Forbidden, stolen.StatusCode);
      await f.Initialize(null); using var legacy = await f.Post(null, "tools/list", new { });
      Assert.Equal(HttpStatusCode.OK, legacy.StatusCode); Assert.Contains("sessions_list", await legacy.Content.ReadAsStringAsync());
    }
    [Fact]
    public async Task BridgeRenewsItsIdentityAndHandshakeWhenTheCallersKeyChanges()
    {
      await using var f = new Fixture(); var bridge = new McpHttpBridgeClient();
      using var first = await f.Bridge(bridge, "initialize", new { protocolVersion = "2025-06-18" }, 0);
      var original = first.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single(); Assert.NotEqual(f.Caller.Token, original);
      var renewed = f.Door.RegisterCaller(McpTests.Grant("sessions.list"), (_, _, _, _, _) => ValueTask.FromResult(true));
      using var second = await f.Bridge(bridge, "initialize", new { protocolVersion = "2025-06-18" }, 0, renewed.Token);
      var replacement = second.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single(); Assert.NotEqual(original, replacement);
      using var ready = await f.Bridge(bridge, "tools/list", new { }, token: renewed.Token);
      Assert.Equal(HttpStatusCode.OK, ready.StatusCode); Assert.Equal(replacement, ready.Headers.GetValues(McpHttpBridgeClient.SessionHeader).Single());
      f.Door.Revoke(f.Caller.Id);
      using var stale = await f.Bridge(bridge, "tools/list", new { }); Assert.Equal(HttpStatusCode.Unauthorized, stale.StatusCode);
      using var stillReady = await f.Bridge(bridge, "tools/list", new { }, token: renewed.Token); Assert.Equal(HttpStatusCode.OK, stillReady.StatusCode);
    }
    [Fact]
    public async Task AnotherConnectionMustInitializeAndCannotCancelTheRunningCall()
    {
      await using var f = new Fixture(); var owner = new McpHttpBridgeClient(); var other = new McpHttpBridgeClient();
      using var hello = await f.Bridge(owner, "initialize", new { protocolVersion = "2025-06-18" }, 0);
      using var notReady = await f.Bridge(other, "tools/list", new { }); Assert.Equal(HttpStatusCode.BadRequest, notReady.StatusCode);
      var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously); var finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
      f.Door.Register("sessions.list", async (_, _, ct) => { entered.TrySetResult(); await finish.Task.WaitAsync(ct); return JsonSerializer.SerializeToElement(new { ok = true }); });
      var call = f.Bridge(owner, "tools/call", new { name = "sessions_list", arguments = new { } }); await entered.Task.WaitAsync(TimeSpan.FromSeconds(2));
      try
      {
        using var legacyCancel = await f.Post(null, "notifications/cancelled", new { requestId = 7 }, null);
        using var otherHello = await f.Bridge(other, "initialize", new { protocolVersion = "2025-06-18" }, 0);
        using var wrongCancel = await f.Bridge(other, "notifications/cancelled", new { requestId = 7 }, null); Assert.False(call.IsCompleted);
        finish.TrySetResult(); using var reply = await call; Assert.DoesNotContain("error", await reply.Content.ReadAsStringAsync());
      }
      finally { finish.TrySetResult(); await call; }
    }
  }
}
namespace TerminalDeck.App.Services
{
  internal static class WindowsUpdateStatus { public static string Version() => "fixture"; }
}
