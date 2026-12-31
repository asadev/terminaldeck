using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Theory]
  [InlineData(PhoneAccess.Look)] [InlineData(PhoneAccess.Work)] [InlineData(PhoneAccess.Full)]
  public async Task GuestActivityNeverNamesPrivateAppsOrSessionsAndOwnerStillSeesThem(PhoneAccess access)
  {
    using var guest = new Fixture(access); await guest.Hello();
    var sample = Assert.Single((await guest.Send(new { t = "activity.watch", top = true })).Frames);
    Assert.DoesNotContain("Private owner", sample.GetRawText());
    Assert.Equal(12.5, sample.GetProperty("cpu").GetProperty("total").GetDouble());
    await guest.Send(new { t = "activity.unwatch" });
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true); await owner.Hello();
    Assert.Contains("Private owner", Assert.Single((await owner.Send(new { t = "activity.watch", top = true })).Frames).GetRawText());
  }

}
