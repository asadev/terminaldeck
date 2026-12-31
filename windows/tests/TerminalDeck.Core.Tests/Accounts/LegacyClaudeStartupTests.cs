using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Tests.Sessions;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class LegacyClaudeStartupTests
{
  [Fact]
  public async Task SignedOutDefaultUsesAReverifiedSavedCopyOfItsRememberedIdentity()
  {
    var systemId = Guid.NewGuid().ToString("N"); var savedId = Guid.NewGuid().ToString("N"); var otherId = Guid.NewGuid().ToString("N");
    var aliasId = Guid.NewGuid().ToString("N");
    var system = new AccountProfile(systemId, "claude", "Default", " SAME@EXAMPLE.INVALID ", AccountAuthentication.Subscription, true, AccountHomes.ExistingLogin);
    var saved = new AccountProfile(savedId, "claude", "Saved copy", "same@example.invalid", AccountAuthentication.Subscription, true, savedId);
    var other = new AccountProfile(otherId, "claude", "Other", "different@example.invalid", AccountAuthentication.Subscription, true, otherId);
    var store = new MemoryState<AccountState>();
    store.Save(new(1, [system, saved, other], [new(aliasId, savedId)], [new("claude", null, systemId)]));
    var provider = new FakeAccountProvider("claude");
    provider.Statuses[systemId] = new(false, null); provider.Statuses[savedId] = new(true, "same@example.invalid"); provider.Statuses[otherId] = new(true, "different@example.invalid");
    var reopened = new AccountService(store, [provider]);
    var selected = await reopened.RequireSignedInAsync(systemId);
    Assert.Equal(savedId, selected.Id); Assert.Equal(savedId, selected.HomeId);
    Assert.Equal(systemId, reopened.Default("claude")!.Id);
    Assert.Equal(savedId, reopened.Get(aliasId).Id);
    Assert.Equal(AccountHomes.ExistingLogin, reopened.Get(systemId).HomeId);
    Assert.Equal(3, reopened.List().Count);
    Assert.Equal(savedId, (await new AccountService(store, [provider]).RequireSignedInAsync(systemId)).Id);
  }

  [Theory]
  [InlineData(null, "same@example.invalid")]
  [InlineData("same@example.invalid", "changed@example.invalid")]
  [InlineData("same@example.invalid", null)]
  public async Task StartupNeverUsesAnUnrememberedChangedOrSignedOutIdentity(string? remembered, string? verified)
  {
    var systemId = Guid.NewGuid().ToString("N"); var savedId = Guid.NewGuid().ToString("N");
    var store = new MemoryState<AccountState>();
    store.Save(new(1,
      [new(systemId, "claude", "Default", remembered, AccountAuthentication.Subscription, false, AccountHomes.ExistingLogin),
       new(savedId, "claude", "Saved", "same@example.invalid", AccountAuthentication.Subscription, true, savedId)],
      [], [new("claude", null, systemId)]));
    var provider = new FakeAccountProvider("claude");
    provider.Statuses[savedId] = new(verified is not null, verified);
    var reopened = new AccountService(store, [provider]);
    await Assert.ThrowsAsync<SignInRequiredException>(async () => await reopened.RequireSignedInAsync(systemId));
    Assert.Equal(2, reopened.List().Count);
  }
}
