using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Remote;

[CollectionDefinition("Android tool inventory", DisableParallelization = true)]
public sealed class AndroidToolInventoryCollection { }

// Replace only this test process's inventory. No SDK process or device is used.
[Collection("Android tool inventory")]
public sealed class AndroidOpenAppTests : IDisposable
{
  private static readonly FieldInfo Cache = typeof(AndroidDeviceList).GetField("cache", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new InvalidOperationException("Missing device cache.");
  private readonly object? saved = Cache.GetValue(null);
  private readonly AndroidScreensController screens = new("unused-pictures");
  private readonly McpDoor door = new(new FakePermission());
  private readonly McpRegistration caller;
  public AndroidOpenAppTests()
  {
    AndroidScreensTools.Register(door, screens, _ => "Test caller");
    caller = door.RegisterCaller(new("review", null, null, true, AiPermissionMode.Bypass, ["devices.open_app"], Enum.GetValues<McpTier>(), ["*"], DateTimeOffset.UtcNow.AddMinutes(5)), (_, _, _, _, _) => ValueTask.FromResult(true));
  }
  private static void Inventory(params JsonObject[] rows) => Cache.SetValue(null, (Environment.TickCount64, (IReadOnlyList<JsonObject>)rows));
  private Task<JsonElement> Open(object arguments) => door.CallAsync(caller.Id, "devices_open_app", JsonSerializer.SerializeToElement(arguments)).AsTask();
  public void Dispose() => Cache.SetValue(null, saved);

  [Fact] public async Task Review_unnamed_open_uses_only_emulators_even_after_a_named_phone()
  {
    var phone = AndroidDeviceList.Row("android:test-phone", "Test phone", "physical", "ready");
    var emulator = AndroidDeviceList.Row("android:emulator-5554", "Test emulator", "emulator", "ready");
    Inventory(phone);
    await Assert.ThrowsAsync<McpRefusal>(() => Open(new { platform = "android" }));
    // A named physical device remains usable. With no app action this is a no-op.
    Assert.Equal("android:test-phone", (await Open(new { platform = "android", deviceId = "android:test-phone" })).GetProperty("deviceId").GetString());
    Inventory(phone, emulator);
    Assert.Equal("android:emulator-5554", (await Open(new { platform = "android" })).GetProperty("deviceId").GetString());
  }

  [Theory]
  [InlineData("reset", false)] [InlineData("restart", false)] [InlineData("uninstall", false)] [InlineData("reset", true)]
  public async Task Review_app_actions_require_an_app_even_with_an_install(string action, bool install)
  {
    Inventory(AndroidDeviceList.Row("android:emulator-5554", "Test emulator", "emulator", "ready"));
    var args = new Dictionary<string, object> { ["platform"] = "android", ["deviceId"] = "android:emulator-5554", [action] = true };
    if (install) args["installPath"] = "review.apk";
    var error = await Assert.ThrowsAsync<McpRefusal>(() => Open(args));
    Assert.Contains("app", error.Message, StringComparison.OrdinalIgnoreCase);
  }
}
