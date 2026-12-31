using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Projects;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.NewSession;

public sealed class W31LkNewSessionTests
{
  [Fact]
  public void Each_logical_login_is_listed_once_and_a_folded_saved_choice_stays_on_that_login()
  {
    var a = new AccountProfile("a", "claude", "First", "same-login", AccountAuthentication.Subscription, true, "first");
    var b = a with { Id = "b", Name = "Second folder", HomeId = "second", Email = " SAME-LOGIN " };
    var other = a with { Id = "other", Email = "other-login" };
    var api = a with { Id = "api", Authentication = AccountAuthentication.ApiKey };
    var choices = NewSessionAccounts.Fold([a, b, other, api], preferred: "a");
    Assert.Equal(new[] { "a", "other", "api" }, choices.Rows.Select(r => r.Id));
    Assert.Equal("a", choices.Canonical("b"));
    var world = new NewSessionWorld([], [], ["claude", "shell"], _ => choices.Rows.Select(r => r.Id).ToArray(), _ => "other", "claude")
      { CanonicalAccount = (_, id) => choices.Canonical(id) };
    var remembered = new NewSessionStart(ProjectIdentity.IndependentId, null, "claude", "b", null, null, "chat");
    Assert.Equal("a", NewSessionPresets.Resolve(remembered, world).AccountId);
    var shell = NewSessionPresets.WithProvider(remembered, "shell", world);
    Assert.Equal("shell", shell.Provider); Assert.Null(shell.AccountId); Assert.Equal("terminal", shell.Mode);
  }

  [Fact]
  public void Unknown_logins_and_different_providers_are_not_folded_together()
  {
    var a = new AccountProfile("a", "claude", "First", null, AccountAuthentication.Subscription, false, "first");
    var rows = NewSessionAccounts.Fold([a, a with { Id = "b" }, a with { Id = "c", Email = "login" }, a with { Id = "d", Provider = "codex", Email = "login" }]);
    Assert.Equal(4, rows.Rows.Count);
  }
}
