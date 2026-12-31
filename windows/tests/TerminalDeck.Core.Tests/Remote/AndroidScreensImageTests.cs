using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidScreensImageTests : IDisposable
{
  private const string Picture = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/l1sAAAAASUVORK5CYII=";
  private static readonly FieldInfo Cache = typeof(AndroidDeviceList).GetField("cache", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new InvalidOperationException("Missing device cache.");
  private readonly object? savedInventory = Cache.GetValue(null);
  private readonly string? savedHome = Environment.GetEnvironmentVariable("ANDROID_HOME");
  private readonly string root = Path.Combine(Path.GetTempPath(), "screens-image-" + Guid.NewGuid().ToString("N"));
  public void Dispose()
  {
    Cache.SetValue(null, savedInventory);
    Environment.SetEnvironmentVariable("ANDROID_HOME", savedHome);
    if (Directory.Exists(root)) Directory.Delete(root, true);
  }

  [UnixAndroidTransportFact]
  public async Task ConnectedAssistantReceivesScreenPixelsThroughTheMcpDoorAndKeepsTheSavedPath()
  {
    var png = Path.Combine(root, "fixture.png");
    Directory.CreateDirectory(Path.Combine(root, "platform-tools"));
    await File.WriteAllBytesAsync(png, Convert.FromBase64String(Picture));
    var adb = Path.Combine(root, "platform-tools", "adb");
    await File.WriteAllTextAsync(adb, "#!/bin/sh\nif [ \"$1\" != '-s' ] || [ \"$2\" != 'test-device' ] || [ \"$3\" != 'exec-out' ] || [ \"$4\" != 'screencap' ] || [ \"$5\" != '-p' ]; then exit 91; fi\ncat '" + png.Replace("'", "'\\''", StringComparison.Ordinal) + "'\n");
    if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(adb, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
    Environment.SetEnvironmentVariable("ANDROID_HOME", root);
    Cache.SetValue(null, (Environment.TickCount64, (IReadOnlyList<JsonObject>)new[] { AndroidDeviceList.Row("android:test-device", "Own image fixture", "physical", "ready") }));
    var door = new McpDoor(new FakePermission());
    AndroidScreensTools.Register(door, new AndroidScreensController(Path.Combine(root, "pictures")), _ => "Connected assistant");
    var key = door.RegisterCaller(new("ai:connected-image", "own-session", null, true, AiPermissionMode.Ask,
      ["devices.screenshot"], [McpTier.Read], ["sessions:own-session"], DateTimeOffset.UtcNow.AddMinutes(5), Scope: McpCallerScopes.AndroidScreens()), (_, _, _, _, _) => ValueTask.FromResult(true));
    var endpoint = new McpHttpEndpoint(door, new Uri("http://127.0.0.1:18732/mcp"), "fixture");
    async Task<JsonElement> Request(string method, object arguments, int id)
    {
      var reply = await endpoint.HandleAsync(new McpHttpRequest { Method = "POST", Path = "/mcp", Host = "127.0.0.1:18732", Authorization = "Bearer " + key.Token,
        Body = JsonSerializer.SerializeToUtf8Bytes(new { jsonrpc = "2.0", id, method, @params = arguments }) });
      Assert.Equal(200, reply.Status);
      using var parsed = JsonDocument.Parse(reply.Body); return parsed.RootElement.Clone();
    }
    await Request("initialize", new { protocolVersion = "2025-06-18" }, 1);
    var answer = await Request("tools/call", new { name = "devices_screenshot", arguments = new { deviceId = "android:test-device" } }, 2);
    var result = answer.GetProperty("result");
    Assert.False(result.GetProperty("isError").GetBoolean());
    var blocks = result.GetProperty("content").EnumerateArray().ToArray();
    var image = Assert.Single(blocks, block => block.GetProperty("type").GetString() == "image");
    Assert.Equal("image/png", image.GetProperty("mimeType").GetString());
    Assert.Equal(Convert.FromBase64String(Picture), Convert.FromBase64String(image.GetProperty("data").GetString() ?? ""));
    using var metadata = JsonDocument.Parse(Assert.Single(blocks, block => block.GetProperty("type").GetString() == "text").GetProperty("text").GetString() ?? "{}");
    var path = metadata.RootElement.GetProperty("path").GetString() ?? throw new InvalidOperationException("The screenshot must keep its saved path.");
    Assert.StartsWith(Path.Combine(root, "pictures"), path);
    Assert.Equal(Convert.FromBase64String(Picture), await File.ReadAllBytesAsync(path));
  }
}
