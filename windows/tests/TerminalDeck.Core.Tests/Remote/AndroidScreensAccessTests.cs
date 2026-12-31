using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Remote;

[Collection("Android tool inventory")]
public sealed class AndroidScreensAccessTests : IDisposable
{
  private static readonly FieldInfo Cache = typeof(AndroidDeviceList).GetField("cache", BindingFlags.NonPublic | BindingFlags.Static) ?? throw new InvalidOperationException("Missing device cache.");
  private readonly object? saved = Cache.GetValue(null);
  private sealed class Facts : ISessionCallerFacts
  {
    public IReadOnlyList<string> ProjectFolders(string projectId) => ["C:/ScreensTest"];
    public string? SessionFolder(string sessionId) => "C:/ScreensTest";
    public string? SessionProject(string sessionId) => "screens-test";
    public string? TaskProject(string taskId) => null;
    public string? AgentProject(string agentId) => null;
  }
  private static McpGrant Grant(string caller) => new(caller, "screens-session", null, true, AiPermissionMode.Bypass,
    McpCatalogue.Load().Where(s => s.Id.StartsWith("devices.", StringComparison.Ordinal)).Select(s => s.Id).ToArray(),
    Enum.GetValues<McpTier>(), ["sessions:screens-session", "folders:C:/ScreensTest"], DateTimeOffset.UtcNow.AddMinutes(5),
    SeatId: "role:screens/tester", Scope: McpCallerScopes.Session(new Facts(), "screens-session", "screens-test", "C:/ScreensTest", "role:screens/tester"));
  public void Dispose() => Cache.SetValue(null, saved);

  [Theory]
  [InlineData("chat:claude")]
  [InlineData("chat:codex")]
  [InlineData("chat:gemini")]
  [InlineData("terminal:ordinary-ai")]
  [InlineData("terminal:agent")]
  [InlineData("ai:connected")]
  public async Task EverySignedInAiCanUseScreensThroughTheToolDoor(string name)
  {
    var screens = new AndroidScreensController("unused-pictures");
    var authority = new McpCallerAuthority(); var door = new McpDoor(authority);
    AndroidScreensTools.Register(door, screens, _ => name);
    var grant = name.StartsWith("ai:", StringComparison.Ordinal) ? Grant(name) with { Scope = McpCallerScopes.AndroidScreens() } : Grant(name);
    var key = authority.Provision(door, new(grant.CallerId, grant.SessionId, grant.SeatId, grant.PermissionMode, grant.Tools, grant.Tiers, grant.Resources, Scope: grant.Scope), _ => true);
    Cache.SetValue(null, (Environment.TickCount64, (IReadOnlyList<JsonObject>)new[] { AndroidDeviceList.Row("android:emulator-5554", "Own test emulator", "emulator", "ready") }));
    Assert.Equal(14, door.List(key.Id).Count);
    var result = await door.CallAsync(key.Id, "devices_open", JsonSerializer.SerializeToElement(new { deviceId = "android:emulator-5554" }));
    Assert.True(result.GetProperty("opened").GetBoolean());
    Assert.Equal(name, screens.Uses.Current("android:emulator-5554", DateTimeOffset.UtcNow)?.Name);
  }

  [Fact] public async Task DeniedInventoryExplainsItsRefusalInsteadOfReturningAnEmptyList()
  {
    Cache.SetValue(null, (Environment.TickCount64, (IReadOnlyList<JsonObject>)Array.Empty<JsonObject>()));
    var door = new McpDoor(new FakePermission());
    AndroidScreensTools.Register(door, new AndroidScreensController("unused-pictures"), _ => "Denied caller");
    var denied = door.RegisterCaller(Grant("denied") with { Scope = null }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var refusal = await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(denied.Id, "devices_list", JsonSerializer.SerializeToElement(new { })).AsTask());
    Assert.Contains("device", refusal.Message, StringComparison.OrdinalIgnoreCase);
  }

  [Fact] public void ConnectedAssistantsKeepTheirIssuingCallersDeviceBoundary()
  {
    var parent = Grant("parent") with { Scope = null, Resources = ["devices:android:own-device"] };
    var delegated = McpCallerScopes.AndroidScreens(parent);
    Assert.True(delegated.Has("devices", "android:own-device"));
    Assert.False(delegated.Has("devices", "android:other-device"));
    Assert.False(delegated.Has("devices", "*"));
    Assert.False(delegated.Has("settings", "remote"));
    Assert.False(McpCallerScopes.AndroidScreens().Has("devices", "remote-computer"));
    // An exact device may be disconnected. Its permitted inventory can still be
    // refreshed; an empty list then really means no matching device is present.
    Assert.True(McpCallerScopes.CanListAndroidScreens(parent, []));
    Assert.True(McpCallerScopes.CanListAndroidScreens(Grant("child") with { Scope = delegated }, []));
    Assert.False(McpCallerScopes.CanListAndroidScreens(Grant("denied") with { Scope = null }, []));
  }

  [Fact] public async Task SeatRevocationAndPlanningModeStillFenceScreens()
  {
    var door = new McpDoor(new McpCallerAuthority());
    AndroidScreensTools.Register(door, new AndroidScreensController("unused-pictures"), _ => "Scoped caller");
    var allowed = true;
    var revoked = door.RegisterCaller(Grant("revoked"), (_, _, _, _, _) => ValueTask.FromResult(allowed));
    allowed = false;
    await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(revoked.Id, "devices_list", JsonSerializer.SerializeToElement(new { })).AsTask());
    var plan = door.RegisterCaller(Grant("plan") with { PermissionMode = AiPermissionMode.Plan }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var refusal = await Assert.ThrowsAsync<McpRefusal>(() => door.CallAsync(plan.Id, "devices_open", JsonSerializer.SerializeToElement(new { deviceId = "android:emulator-5554" })).AsTask());
    Assert.Contains("planning", refusal.Message, StringComparison.OrdinalIgnoreCase);
  }
}
