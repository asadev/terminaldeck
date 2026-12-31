using System.Text.Json.Nodes;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Theory]
  [InlineData("mcp")] [InlineData("store")] [InlineData("plugins")] [InlineData("settings")] [InlineData("ai-apps")]
  public async Task FullGuestCannotReadOrActOnOwnerPanelsAndOwnPhoneStillCan(string name)
  {
    var reads = 0; var actions = 0;
    var workspace = new PhonePanelRegistry((_, _) => true, new PhonePanelOwner(name, true, (_, _, _) =>
    {
      reads++; return ValueTask.FromResult(new JsonObject { ["rows"] = new JsonArray(new JsonObject { ["id"] = "item", ["title"] = "Private owner item", ["actions"] = new JsonArray(new JsonObject { ["id"] = "edit" }) }) });
    }, (_, _, _) => { actions++; return ValueTask.CompletedTask; }));
    using var guest = new Fixture(PhoneAccess.Full, workspace: workspace); await guest.Hello();
    foreach (var type in new[] { "panel.read", "panel.act" })
    {
      var error = Assert.Single((await guest.Send(new { t = type, panel = name, id = "item", action = "edit", rid = "r" })).Frames);
      Assert.Equal("unauthorized", error.GetProperty("code").GetString()); Assert.DoesNotContain("Private owner item", error.GetRawText());
    }
    Assert.Equal(0, reads); Assert.Equal(0, actions);
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true, workspace: workspace); await owner.Hello();
    Assert.Equal("panel.rows", Assert.Single((await owner.Send(new { t = "panel.read", panel = name })).Frames).GetProperty("t").GetString());
    Assert.Equal("panel.rows", Assert.Single((await owner.Send(new { t = "panel.act", panel = name, id = "item", action = "edit" })).Frames).GetProperty("t").GetString());
    Assert.Equal(1, actions);
  }
}
