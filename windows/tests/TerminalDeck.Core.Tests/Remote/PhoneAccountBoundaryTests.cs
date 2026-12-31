using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Remote;

public sealed partial class PhoneHostFeaturesTests
{
  [Fact]
  public void RealSessionGrantPolicyKeepsLimitedAccountsLimitedAndTheOwnerUnrestricted()
  {
    var device = new ApprovedDevice("guest", "Guest", "ios", PhoneAccess.Full);
    var grant = new SessionGrant("guest", true, [], ["C:/work"], ["shared"]);
    Assert.False(PhoneHostFeatures.AccountGrantAllows(device, grant, "private"));
    Assert.True(PhoneHostFeatures.AccountGrantAllows(device, grant, "shared"));
    Assert.False(PhoneHostFeatures.AccountGrantAllows(device, grant with { DeviceId = "another" }, "shared"));
    Assert.True(PhoneHostFeatures.AccountGrantAllows(new("reach-owner", "Own phone", "ios", PhoneAccess.Full), null, "private"));
    Assert.True(PhoneHostFeatures.AccountGrantAllows(device, grant with { AnyAccount = true }, "private"));
  }
  [Fact]
  public async Task ChoicesAndStartsUseTheSameCurrentAccountGrantAndOwnerKeepsAllChoices()
  {
    await using var chat = new TerminalDeck.Core.Tests.Chats.ChatFixture(); await chat.InitializeAsync();
    using var guest = new Fixture(PhoneAccess.Work); guest.Host.Engine = chat.Chats;
    guest.Host.LoginChoices.Add(new("private", "claude", "Private owner login", null, AccountAuthentication.Subscription, true, "private-home"));
    guest.Host.LoginChoices.Add(new("shared", "claude", "Shared login", null, AccountAuthentication.Subscription, true, "shared-home"));
    guest.Host.SharedAccounts.Add("shared"); await guest.Hello();
    guest.App.AccountAllowed = (device, account) => PhoneHostFeatures.AccountGrantAllows(device, new(device.Id, true, [], [guest.Host.ChatFolder], guest.Host.SharedAccounts.ToArray()), account);
    var choices = Assert.Single((await guest.Send(new { t = "chats.choices", rid = "choice", cwd = guest.Host.ChatFolder })).Frames);
    Assert.DoesNotContain("Private owner", choices.GetRawText());
    Assert.Equal("shared", Assert.Single(choices.GetProperty("accounts").EnumerateArray()).GetProperty("id").GetString());
    Assert.False(choices.GetProperty("providers")[0].TryGetProperty("defaultAccount", out _));
    var denied = Assert.Single((await guest.Send(new { t = "create", provider = "claude", cwd = guest.Host.ChatFolder, account = "private" })).Frames);
    Assert.Equal("unauthorized", denied.GetProperty("code").GetString()); Assert.Equal(0, guest.Host.Starts);
    var allowed = Assert.Single((await guest.Send(new { t = "create", provider = "claude", cwd = guest.Host.ChatFolder, account = "shared" })).Frames);
    Assert.Equal("created", allowed.GetProperty("t").GetString()); Assert.Equal(1, guest.Host.Starts);
    Assert.Equal("unauthorized", Assert.Single((await guest.Send(new { t = "chats.new", provider = "claude", cwd = guest.Host.ChatFolder, account = "private" })).Frames).GetProperty("code").GetString());
    Assert.Equal("created", Assert.Single((await guest.Send(new { t = "chats.new", provider = "claude", cwd = guest.Host.ChatFolder, account = "shared" })).Frames).GetProperty("t").GetString());
    guest.Host.SharedAccounts.Clear();
    Assert.Equal("unauthorized", Assert.Single((await guest.Send(new { t = "create", provider = "claude", cwd = guest.Host.ChatFolder, account = "shared" })).Frames).GetProperty("code").GetString());
    Assert.Equal("unauthorized", Assert.Single((await guest.Send(new { t = "create", provider = "claude", cwd = guest.Host.ChatFolder })).Frames).GetProperty("code").GetString());
    Assert.Equal(2, guest.Host.Starts);
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true); owner.Host.Engine = chat.Chats; owner.Host.LoginChoices.AddRange(guest.Host.LoginChoices); await owner.Hello();
    Assert.Equal(2, Assert.Single((await owner.Send(new { t = "chats.choices", rid = "owner", cwd = owner.Host.ChatFolder })).Frames).GetProperty("accounts").GetArrayLength());
    Assert.Equal("created", Assert.Single((await owner.Send(new { t = "create", provider = "claude", cwd = owner.Host.ChatFolder, account = "private" })).Frames).GetProperty("t").GetString());
    Assert.Equal("created", Assert.Single((await owner.Send(new { t = "chats.new", provider = "claude", cwd = owner.Host.ChatFolder, account = "private" })).Frames).GetProperty("t").GetString());
  }
}
