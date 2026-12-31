using System.Text.Json;
using System.Text.Json.Nodes;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneOwnerBoundaryTests
{
  [Theory]
  [InlineData("settings.read")]
  [InlineData("settings.apply")]
  [InlineData("logins.read")]
  [InlineData("logins.signin")]
  [InlineData("logins.signout")]
  [InlineData("github.read")]
  [InlineData("github.connect")]
  [InlineData("host.stop")]
  public async Task FullControlGuestCannotEnterOwnerRoutesAndOwnAccountCan(string type)
  {
    var calls = 0;
    var features = new PhoneOwnerFeatures((_, _, _, _, _) => { calls++; return ValueTask.FromResult(new JsonObject()); });
    await Assert.ThrowsAsync<PhoneRefusal>(async () => await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Full), type, JsonSerializer.SerializeToElement(new { }), null, default));
    Assert.Equal(0, calls);
    Assert.Single(await features.HandleAsync("owner", new("reach-owner", "Own phone", "ios", PhoneAccess.Full), type, JsonSerializer.SerializeToElement(new { }), null, default));
    Assert.Equal(1, calls);
  }
  [Theory]
  [InlineData("usage.read")]
  [InlineData("account.read")]
  [InlineData("account.switch")]
  [InlineData("devices.list")]
  [InlineData("devices.revoke")]
  public async Task FullControlGuestCannotReadUsageOrChangeTheOwnersAccount(string type)
  {
    var calls = 0;
    var features = new PhoneWorkspaceFeatures(_ => [], (_, _, _, _, _) => { calls++; return ValueTask.FromResult(new JsonObject()); });
    var message = JsonSerializer.SerializeToElement(new { });
    await Assert.ThrowsAsync<PhoneRefusal>(async () => await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Full), type, message, null, default));
    Assert.Single(await features.HandleAsync("owner", new("reach-owner", "Own phone", "ios", PhoneAccess.Full), type, message, null, default));
    Assert.Equal(1, calls);
  }
  [Fact]
  public async Task OwnerMutationRechecksCurrentIdentityAndAccessBeforeCallingItsOwner()
  {
    var owner = new ApprovedDevice("reach-fixture", "Own phone", "ios", PhoneAccess.Full);
    ApprovedDevice? current = owner; var calls = 0;
    var features = new PhoneOwnerFeatures((_, _, _, _, _) => { calls++; return ValueTask.FromResult(new JsonObject()); });
    features.Bind((_, _, _) => ValueTask.CompletedTask, _ => current);
    var message = JsonSerializer.SerializeToElement(new { });
    Assert.Single(await features.HandleAsync("channel", owner, "settings.apply", message, null, default));
    foreach (var changed in new ApprovedDevice?[] { owner with { IsOwner = false }, owner with { Access = PhoneAccess.Look }, null })
    {
      current = changed;
      await Assert.ThrowsAsync<PhoneRefusal>(async () => await features.HandleAsync("channel", owner, "settings.apply", message, null, default));
    }
    Assert.Equal(1, calls);
  }
  [Fact]
  public async Task GuestStillUsesExplicitlySharedSessionControls()
  {
    var calls = 0;
    var features = new PhoneOwnerFeatures((_, _, _, _, _) => { calls++; return ValueTask.FromResult(new JsonObject()); });
    Assert.Single(await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Work), "controls.read", JsonSerializer.SerializeToElement(new { id = "shared" }), null, default));
    Assert.Single(await features.HandleAsync("guest", new("guest", "Guest", "ios", PhoneAccess.Full), "controls.apply", JsonSerializer.SerializeToElement(new { id = "shared" }), null, default));
    Assert.Equal(2, calls);
  }
}
