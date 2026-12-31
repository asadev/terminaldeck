using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;

namespace TerminalDeck.Core.Tests.Chats;

public sealed class W31LjRefusalTests
{
  [Fact]
  public void A_removed_accounts_late_error_keeps_its_original_reason()
  {
    Assert.Equal(AccountRefusals.SignIn, ChatErrors.ForAccount(AccountRefusals.SignIn, null));
  }

  [Theory]
  [InlineData("401")]
  [InlineData("invalid api key")]
  [InlineData("OAuth token expired")]
  public void A_provider_authentication_error_uses_the_selected_accounts_authentication(string reason)
  {
    var account = new AccountProfile("synthetic", "claude", "Synthetic", null, AccountAuthentication.ApiKey, true, "synthetic");
    var normalized = ChatErrors.FromProvider("claude", reason);
    Assert.Equal(ChatErrors.ApiKeyRefused, ChatErrors.ForAccount(normalized, account));
    Assert.Equal("sign-in", AccountRefusals.Reason(ChatErrors.ForAccount(normalized, account)));
    Assert.Equal(AccountRefusals.SignIn, ChatErrors.ForAccount(normalized, account with { Authentication = AccountAuthentication.Subscription }));
  }

  [Theory]
  [InlineData("credit balance is too low")]
  [InlineData("plan has ended or a payment is past due")]
  [InlineData("429")]
  public void A_key_account_keeps_specific_plan_credit_and_temporary_limit_reasons(string reason)
  {
    var account = new AccountProfile("synthetic", "claude", "Synthetic", null, AccountAuthentication.ApiKey, true, "synthetic");
    var normalized = ChatErrors.FromProvider("claude", reason);
    Assert.Equal(normalized, ChatErrors.ForAccount(normalized, account));
  }

  [Fact]
  public async Task A_saved_protocol_refusal_is_account_aware_in_the_message_event_and_the_problem()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var account = await f.Accounts.CreateAsync("claude", "Synthetic API", AccountAuthentication.ApiKey);
    await f.Accounts.SetApiStateAsync(account.Id, true, "synthetic-reference");
    var chat = f.Chat with { Definition = f.Chat.Definition with { AccountId = account.Id, AccountHome = account.HomeId } };
    f.History.Save(chat);
    await using var sessions = new ChatSessions(f.History, new W31LiRefusalTests.Journal([new(1, "error", Text: ChatErrors.FromProvider("claude", "401"))]), f.Accounts);
    await sessions.RecoverAsync();
    var saved = sessions.Get(chat.Definition.Id);
    Assert.Equal(ChatErrors.ApiKeyRefused, saved.Problem);
    Assert.Equal(ChatErrors.ApiKeyRefused, Assert.Single(saved.Events).Text);
    Assert.Equal("sign-in", f.Accounts.Get(account.Id).Refusal?.Reason);
  }
}
