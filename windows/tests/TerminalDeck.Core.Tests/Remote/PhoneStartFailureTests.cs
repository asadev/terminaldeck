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
  [InlineData("C:\\private\\login.json")] [InlineData("/private/login.json")]
  public async Task NewSessionFailureHasASafeReasonAndNeverReturnsTheLocalPath(string path)
  {
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true); await owner.Hello();
    owner.Host.StartFailure = new DirectoryNotFoundException("Cannot open " + path);
    var error = Assert.Single((await owner.Send(new { t = "create", provider = "shell", cwd = owner.Host.ChatFolder })).Frames);
    Assert.Equal("error", error.GetProperty("t").GetString());
    Assert.DoesNotContain(path, error.GetProperty("message").GetString());
    Assert.Contains("folder", error.GetProperty("message").GetString());
    owner.Host.StartFailure = null;
    Assert.Equal("created", Assert.Single((await owner.Send(new { t = "create", provider = "shell", cwd = owner.Host.ChatFolder })).Frames).GetProperty("t").GetString());
  }
  [Fact]
  public async Task ASignInFailureGivesTheTypedActionWithoutTheAccountOrLocalErrorText()
  {
    using var owner = new Fixture(PhoneAccess.Full, ownAccount: true); await owner.Hello();
    owner.Host.StartFailure = new SignInRequiredException(new("fixture", "claude", "C:\\private\\login", null, AccountAuthentication.Subscription, false, "fixture-home"));
    var error = Assert.Single((await owner.Send(new { t = "create", provider = "shell", cwd = owner.Host.ChatFolder })).Frames);
    Assert.Equal("Sign in", error.GetProperty("action").GetString()); Assert.Equal("sign-in-required", error.GetProperty("code").GetString());
    Assert.DoesNotContain("private", error.GetProperty("message").GetString());
  }

}
