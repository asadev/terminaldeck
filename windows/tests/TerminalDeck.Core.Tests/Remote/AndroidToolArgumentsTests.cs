using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidToolArgumentsTests : IDisposable
{
  private static readonly FieldInfo Cache = typeof(AndroidDeviceList).GetField("cache", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new InvalidOperationException("Missing device cache.");
  private readonly object? saved = Cache.GetValue(null);
  private readonly McpDoor door = new(new FakePermission());
  private readonly McpRegistration caller;
  public AndroidToolArgumentsTests()
  {
    Cache.SetValue(null, (Environment.TickCount64, (IReadOnlyList<JsonObject>)new[] { AndroidDeviceList.Row("android:test-device", "Test device", "physical", "ready") }));
    AndroidScreensTools.Register(door, new AndroidScreensController("unused-pictures"), _ => "Codex test");
    caller = door.RegisterCaller(new("argument-test", "argument-session", null, true, AiPermissionMode.Bypass,
      ["devices.find", "devices.tree", "devices.tap", "devices.swipe", "devices.type", "devices.button", "devices.open_app", "devices.record", "devices.recording"], Enum.GetValues<McpTier>(), ["*"], DateTimeOffset.UtcNow.AddMinutes(5)), (_, _, _, _, _) => ValueTask.FromResult(true));
  }
  public void Dispose() => Cache.SetValue(null, saved);

  [Theory]
  [InlineData("devices.find", "\"scope\":\"full\"", "scope")]
  [InlineData("devices.find", "\"scope\":\"interactive\"", "scope")]
  [InlineData("devices.find", "\"scope\":\"visible\"", "scope")]
  [InlineData("devices.tree", "\"scope\":\"full\"", "scope")]
  [InlineData("devices.tree", "\"scope\":\"interactive\"", "scope")]
  [InlineData("devices.tree", "\"scope\":\"visible\"", "scope")]
  [InlineData("devices.find", "\"waitFor\":\"appears\"", "wait")]
  [InlineData("devices.find", "\"waitFor\":\"goes\"", "wait")]
  [InlineData("devices.find", "\"seconds\":2", "wait")]
  [InlineData("devices.tap", "\"x\":0.5,\"y\":0.5,\"name\":\"OK\"", "coordinates")]
  [InlineData("devices.tap", "\"name\":\"OK\",\"count\":3", "count")]
  [InlineData("devices.button", "\"button\":\"home\",\"rotate\":\"portrait\"", "button")]
  [InlineData("devices.swipe", "\"direction\":\"up\",\"from\":{\"x\":0,\"y\":0},\"to\":{\"x\":1,\"y\":1}", "direction")]
  [InlineData("devices.type", "\"text\":\"hello\",\"modifiers\":[\"shift\"]", "key")]
  [InlineData("devices.type", "\"key\":\"select-all\",\"modifiers\":[\"shift\"]", "select-all")]
  [InlineData("devices.open_app", "\"platform\":\"android\",\"apps\":true,\"app\":\"com.example.app\"", "listing")]
  [InlineData("devices.open_app", "\"platform\":\"android\",\"app\":\"settings\",\"reset\":true", "Settings")]
  [InlineData("devices.open_app", "\"platform\":\"android\",\"app\":\"settings\",\"url\":\"https://example.com\"", "Settings")]
  [InlineData("devices.open_app", "\"platform\":\"android\",\"app\":\"com.example.app\",\"uninstall\":true,\"url\":\"https://example.com\"", "uninstall")]
  public async Task Offered_arguments_never_disappear(string tool, string fragment, string reason)
  {
    var args = JsonSerializer.Deserialize<JsonElement>("{\"deviceId\":\"android:test-device\"," + fragment + "}");
    var error = await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, tool.Replace('.', '_'), args).AsTask());
    Assert.Contains(reason, error.Message, StringComparison.OrdinalIgnoreCase);
  }
  [Theory]
  [InlineData("devices.open_app")]
  [InlineData("devices.record")]
  [InlineData("devices.recording")]
  public async Task AnOfferedSessionAttachmentIsRefusedEvenForTheCallersOwnSession(string tool)
  {
    var args = new Dictionary<string, object> { ["deviceId"] = "android:test-device", ["sessionId"] = "argument-session" };
    if (tool == "devices.open_app") args["platform"] = "android";
    if (tool == "devices.record") args["action"] = "stop";
    var error = await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(caller.Id, tool, JsonSerializer.SerializeToElement(args)).AsTask());
    Assert.Contains("deviceId", error.Message, StringComparison.Ordinal);
  }
  [Fact]
  public void Named_double_tap_uses_the_matching_element_and_preserves_the_hold()
  {
    var element = new ScreenElement("button", "OK", "ok", .2, .3, .4, .2);
    var taps = AndroidScreensTools.NamedTaps(element, JsonSerializer.SerializeToElement(new { name = "OK", count = 2, holdMs = 600 }));
    Assert.Equal(2, taps.Length);
    Assert.All(taps, tap => { Assert.Equal(.4, tap.X); Assert.Equal(.4, tap.Y); Assert.Equal(600, tap.HoldMilliseconds); });
  }

}
