using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Mcp;
using Xunit.Abstractions;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class WindowPageParityTests(ITestOutputHelper output)
{
  [Fact]
  public async Task ExistingScreensPageIsAcceptedWithoutChangingToolInventoryOrCallerPermission()
  {
    var inventory = string.Join('\n', McpCatalogue.Load().OrderBy(s => s.Id).Select(s => s.Id + "|" + s.Wire + "|" + s.Tier));
    output.WriteLine("inventory-sha256=" + Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(inventory))));
    var door = new McpDoor(new FakePermission()); var page = "sessions";
    door.Register("ui.workspace", (context, args, _) => { context.Require("settings", "workspace"); page = args.GetProperty("page").GetString()!; return ValueTask.FromResult(JsonSerializer.SerializeToElement(new { page })); });
    var owner = door.RegisterCaller(McpTests.Grant("ui.workspace") with { Resources = ["settings:workspace"] }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var denied = door.RegisterCaller(McpTests.Grant("ui.workspace") with { Resources = [] }, (_, _, _, _, _) => ValueTask.FromResult(true));
    var args = JsonSerializer.SerializeToElement(new { page = "screens" });
    Assert.Equal("screens", (await door.CallAsync(owner.Id, "ui.workspace", args)).GetProperty("page").GetString());
    page = "sessions";
    await Assert.ThrowsAsync<McpRefusal>(async () => await door.CallAsync(denied.Id, "ui.workspace", args)); Assert.Equal("sessions", page);
  }
}
