using System.Text.Json.Nodes;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class AndroidScreensTests
{
  private static JsonObject Row(string id, string name, string kind, string state) => AndroidDeviceList.Row(id, name, kind, state);
  [Fact] public void OnlyAndroidAndEachDeviceOnce()
  {
    var phone = Row("android:abc", "Pixel", "physical", "ready");
    var other = Row("ios:abc", "Other", "simulator", "ready"); other["platform"] = "ios";
    var rows = AndroidScreenRules.List([phone, (JsonObject)phone.DeepClone(), other, new() { ["platform"] = "mac", ["id"] = "mac:1" }]);
    Assert.Single(rows); Assert.Equal("Pixel", rows[0].Name);
  }
  [Fact] public void RunningFirstThenNames()
  {
    var rows = AndroidScreenRules.List([Row("avd:a", "Alpha", "emulator", "shutdown"), Row("android:z", "Zed", "physical", "ready"), Row("android:b", "Bravo", "physical", "ready")]);
    Assert.Equal(new[] { "Bravo", "Zed", "Alpha" }, rows.Select(r => r.Name));
  }
  [Theory] [InlineData(AndroidScreenFilter.All, 2)] [InlineData(AndroidScreenFilter.Phones, 1)] [InlineData(AndroidScreenFilter.Emulators, 1)]
  public void FilterKinds(AndroidScreenFilter filter, int count) => Assert.Equal(count, AndroidScreenRules.List([Row("avd:a", "Pixel AVD", "emulator", "shutdown"), Row("android:b", "Pixel", "physical", "ready")], filter).Count);
  [Fact] public void SearchUsesNameModelAndSystem()
  {
    var row = Row("android:p", "Desk", "physical", "ready"); row["runtime"] = "Android 16"; row["model"] = "Pixel";
    Assert.Single(AndroidScreenRules.List([row], search: "PIXEL")); Assert.Single(AndroidScreenRules.List([row], search: " 16 ")); Assert.Empty(AndroidScreenRules.List([row], search: "absent"));
  }
  [Fact] public void StartingAvdRetainsSelectionWhenSerialArrives()
  {
    var rows = new[] { new AndroidScreenDevice("android:emulator-5554", "Pixel", "emulator", "ready", AvdId: "avd:Pixel") };
    Assert.Equal(rows[0].Id, AndroidScreenRules.Selected(rows, "avd:Pixel"));
  }
  [Fact] public void SearchDoesNotRemoveCanvasSelection()
  {
    var all = AndroidScreenRules.List([Row("android:a", "Pixel", "physical", "ready"), Row("avd:b", "Tablet", "emulator", "shutdown")]);
    Assert.Equal("avd:b", AndroidScreenRules.Selected(all, "avd:b")); Assert.Null(AndroidScreenRules.Selected([], "avd:b"));
  }
  [Theory] [InlineData("ready", false, true)] [InlineData("shutdown", true, false)] [InlineData("unauthorized", false, false)] [InlineData("offline", false, false)] [InlineData("starting", false, false)]
  public void EmulatorStates(string state, bool start, bool stop) { var row = new AndroidScreenDevice("avd:a", "Pixel", "emulator", state); Assert.Equal(start, row.CanStart); Assert.Equal(stop, row.CanStop); }
  [Fact] public void PhoneCannotBeStartedOrStopped() { var row = new AndroidScreenDevice("android:p", "Pixel", "physical", "ready"); Assert.False(row.CanStart); Assert.False(row.CanStop); }
  [Fact] public void OnlySelectedIsWatchedUnlessGrid()
  {
    var rows = new[] { new AndroidScreenDevice("android:a", "A", "physical", "ready"), new AndroidScreenDevice("android:b", "B", "emulator", "ready"), new AndroidScreenDevice("avd:c", "C", "emulator", "shutdown") };
    Assert.Equal(new[] { "android:a" }, AndroidScreenRules.Watching(rows, "android:a", false)); Assert.Equal(new[] { "android:a", "android:b" }, AndroidScreenRules.Watching(rows, null, true));
  }
  [Theory] [InlineData(1600, true, true)] [InlineData(1000, true, false)] [InlineData(600, false, false)]
  public void InspectorFoldsBeforeList(double width, bool list, bool inspector) => Assert.Equal((list, inspector), AndroidScreenRules.Parts(width, true));
  [Fact] public void WhoUsesItExpiresReleasesAndDisconnects()
  {
    var uses = new AndroidScreenUses(); var now = DateTimeOffset.UtcNow;
    uses.Note("android:a", "one", "Codex", "opened Settings", now, .2, .3);
    Assert.Equal("Codex", uses.Current("android:a", now)?.Name); Assert.False(uses.UsedByOther("android:a", "one", now)); Assert.True(uses.UsedByOther("android:a", "two", now));
    Assert.Null(uses.Current("android:a", now.AddSeconds(61))); uses.Release("two"); Assert.NotNull(uses.Current("android:a", now));
    uses.Release("one"); Assert.Null(uses.Current("android:a", now));
    uses.Note("android:a", "one", "Codex", "tap", now); uses.Reconcile([]); Assert.Null(uses.Current("android:a", now));
  }
  [Theory] [InlineData("Night mode: yes", "1.15", "dark", 1.15)] [InlineData("Night mode: no", "1.0", "light", 1)] [InlineData("Night mode: auto", "1.3", "auto", 1.3)]
  public void SettingsComeFromActualOutput(string look, string size, string expected, double scale) { var value = AndroidSdkBridge.ParseSettings(look, size); Assert.Equal(expected, value.Appearance); Assert.Equal(scale, value.TextSize); }
  [Fact] public void MissingSettingsAreAbsent() { var value = AndroidSdkBridge.ParseSettings("unavailable", "null"); Assert.Null(value.Appearance); Assert.Null(value.TextSize); }
  [Fact] public void AppsUseRealVersionCodesAndRejectNoise()
  {
    var apps = AndroidSdkBridge.ParseApps("package:com.example.one versionCode:42\nnoise\npackage:com.example.two\npackage:;bad");
    Assert.Equal(2, apps.Count); Assert.Equal("42", apps[0].Version); Assert.Null(apps[1].Version);
  }
  [Fact] public void ToolsRegisterWithMacNamesAndAndroidArguments()
  {
    var door = new TerminalDeck.Core.Mcp.McpDoor(new TerminalDeck.Core.Tests.Mcp.FakePermission());
    AndroidScreensTools.Register(door, new AndroidScreensController("unused-pictures"), _ => "Codex");
    var ids = new[] { "devices.list", "devices.open", "devices.shutdown", "devices.screenshot", "devices.button", "devices.tap", "devices.swipe", "devices.type", "devices.tree", "devices.find", "devices.set", "devices.open_app", "devices.record", "devices.recording" };
    var grant = new TerminalDeck.Core.Mcp.McpGrant("test", null, null, true, TerminalDeck.Core.Mcp.AiPermissionMode.Bypass, ids, Enum.GetValues<TerminalDeck.Core.Mcp.McpTier>(), ["*"], DateTimeOffset.UtcNow.AddMinutes(5));
    var caller = door.RegisterCaller(grant, (_, _, _, _, _) => ValueTask.FromResult(true));
    var tools = door.List(caller.Id); Assert.Equal(ids.Length, tools.Count);
    Assert.All(tools, t => Assert.Equal(t.Id.Replace('.', '_'), t.Wire));
    var open = tools.Single(t => t.Id == "devices.open_app");
    Assert.Equal("android", open.InputSchema.GetProperty("properties").GetProperty("platform").GetProperty("enum")[0].GetString());
    var set = tools.Single(t => t.Id == "devices.set");
    Assert.Equal("string", set.InputSchema.GetProperty("properties").GetProperty("textSize").GetProperty("type").GetString());
  }
  [Fact] public void DeviceScreensUseTheExistingPaidCapabilityRules()
  {
    Assert.True(TerminalDeck.Core.Cloud.CloudPaidInventory.PaidTool("devices.list"));
    Assert.True(TerminalDeck.Core.Cloud.CloudPaidInventory.PaidTool("devices.open_app"));
    Assert.True(TerminalDeck.Core.Cloud.CloudPaidInventory.PaidTool("devices.record"));
  }
  [Fact] public void InputSizeUsesTheActualPictureIncludingLandscape()
  {
    byte[] png = [137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82,0,0,9,96,0,0,4,56];
    Assert.Equal((2400, 1080), AndroidSdkBridge.PngSize(png));
    Assert.Throws<PhoneRefusal>(() => AndroidSdkBridge.PngSize([]));
    Assert.Equal(new[] { "input", "keycombination", "113", "29" }, AndroidSdkBridge.InputCommand(new ScreenInput.Key("select-all", []), 1080, 2400));
  }
}
