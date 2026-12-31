using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Chats;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class W31LiAccountStateTests
{
  [Theory]
  [InlineData("plan has ended or a payment is past due", "plan")]
  [InlineData("credit balance is too low", "credit")]
  [InlineData("OAuth token has been revoked", "sign-in")]
  public void The_pure_decision_turns_orange_and_a_good_answer_clears_it(string said, string reason)
  {
    var at = DateTimeOffset.UtcNow;
    var refused = AccountRefusals.After(null, said, false, at);
    Assert.NotNull(refused); Assert.Equal(reason, refused.Reason);
    Assert.False(AccountRefusals.Ready(true, refused));
    Assert.Equal(refused, AccountRefusals.After(refused, "usage limit", false, at.AddSeconds(1)));
    Assert.Equal(refused, AccountRefusals.After(refused, null, false, at.AddSeconds(1)));
    Assert.Equal(refused, AccountRefusals.After(refused, null, true, at.AddSeconds(-1)));
    Assert.True(AccountRefusals.Ready(true, AccountRefusals.After(refused, null, true, at.AddSeconds(1))));
    Assert.False(AccountRefusals.Ready(false, null));
  }

  [Fact]
  public async Task State_survives_restart_is_per_account_and_saves_only_a_reason_word_and_time()
  {
    await using var f = new ChatFixture();
    var store = new JsonStateStore<AccountState>(f.Root, "synthetic-accounts");
    var provider = new FakeAccountProvider("claude"); var service = new AccountService(store, [provider]);
    var a = await service.CreateAsync("claude", "First", AccountAuthentication.ApiKey);
    var b = await service.CreateAsync("claude", "Second", AccountAuthentication.ApiKey);
    var at = DateTimeOffset.UtcNow;
    await service.NoteChatOutcomeAsync(a.Id, "plan has ended or a payment is past due: synthetic diagnostic detail", false, at);
    var reopened = new AccountService(new JsonStateStore<AccountState>(f.Root, "synthetic-accounts"), [provider]);
    Assert.Equal(new AccountRefusal("plan", at), reopened.Get(a.Id).Refusal); Assert.Null(reopened.Get(b.Id).Refusal);
    var saved = JsonSerializer.SerializeToElement(reopened.Get(a.Id).Refusal);
    Assert.Equal(new[] { "Reason", "At" }, saved.EnumerateObject().Select(p => p.Name));
    Assert.DoesNotContain("diagnostic", saved.GetRawText());
    await reopened.NoteChatOutcomeAsync(b.Id, null, true, at.AddSeconds(1)); Assert.NotNull(reopened.Get(a.Id).Refusal);
    await reopened.NoteChatOutcomeAsync(a.Id, null, true, at.AddSeconds(2)); Assert.Null(service.Get(a.Id).Refusal);
  }

  [Fact]
  public async Task Only_a_completed_good_chat_answer_clears_the_accounts_refusal()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    await f.Accounts.NoteChatOutcomeAsync(f.Account.Id, AccountRefusals.Plan, false, DateTimeOffset.UtcNow.AddSeconds(-1));
    var client = Guid.NewGuid().ToString();
    f.History.Save(f.Chat with { Busy = true, ActiveClientId = client, Messages = [new(client, "hello", [], ChatMessageState.Sent)] });
    await using var chats = new ChatSessions(f.History, new W31LiRefusalTests.Journal([new(1, "message", Text: "A good answer", ClientId: client), new(2, "complete", ClientId: client)]), f.Accounts);
    await chats.RecoverAsync(); Assert.Null(f.Accounts.Get(f.Account.Id).Refusal);
  }

  [Theory] [InlineData(true)] [InlineData(false)]
  public async Task A_new_sign_in_or_a_sign_out_clears_the_refusal(bool signIn)
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    await f.Accounts.NoteChatOutcomeAsync(f.Account.Id, AccountRefusals.SignIn, false, DateTimeOffset.UtcNow);
    if (signIn) await f.Accounts.SignInAsync(f.Account.Id, f.Root.DirectoryPath);
    else await f.Accounts.SignOutAsync(f.Account.Id);
    Assert.Null(f.Accounts.Get(f.Account.Id).Refusal);
  }

  [Theory] [InlineData(true)] [InlineData(false)]
  public async Task A_stopped_or_empty_turn_does_not_clear_the_refusal(bool stopped)
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    await f.Accounts.NoteChatOutcomeAsync(f.Account.Id, AccountRefusals.Plan, false, DateTimeOffset.UtcNow.AddSeconds(-1));
    var client = Guid.NewGuid().ToString();
    f.History.Save(f.Chat with { Busy = true, Stopping = stopped, ActiveClientId = client, Messages = [new(client, "hello", [], ChatMessageState.Sent)],
      Events = stopped ? [new(1, "message", "m", "partial answer", client)] : [] });
    await using var chats = new ChatSessions(f.History, new W31LiRefusalTests.Journal([new(1, "complete", ClientId: client)]), f.Accounts);
    await chats.RecoverAsync(); Assert.NotNull(f.Accounts.Get(f.Account.Id).Refusal);
  }

  [Theory]
  [InlineData("Stop", "Here is the plan.", true)] [InlineData("AfterAgent", "Done.", true)]
  [InlineData("StopFailure", "Done.", false)] [InlineData("PostToolUse", "Done.", false)]
  [InlineData("Stop", null, false)] [InlineData("Stop", "  ", false)] [InlineData("Stop", "[no response text]", false)]
  [InlineData("Stop", "API Error: Overloaded", false)] [InlineData("Stop", "Credit balance is too low", false)]
  public async Task A_terminals_finished_answer_clears_the_line_of_its_own_account_only(string eventName, string? answer, bool clears)
  {
    await using var f = new ChatFixture();
    var service = new AccountService(new JsonStateStore<AccountState>(f.Root, "synthetic-accounts"), [new FakeAccountProvider("claude")]);
    var paid = await service.CreateAsync("claude", "Paid", AccountAuthentication.ApiKey); var other = await service.CreateAsync("claude", "Other", AccountAuthentication.ApiKey); var at = DateTimeOffset.UtcNow;
    foreach (var row in new[] { paid, other }) await service.NoteChatOutcomeAsync(row.Id, AccountRefusals.Credit, false, at);
    await service.NoteChatOutcomeAsync(paid.Id, null, AccountRefusals.Answered(eventName, answer), at.AddSeconds(5));
    Assert.Equal(clears, service.Get(paid.Id).Refusal is null); Assert.NotNull(service.Get(other.Id).Refusal);
  }

  [Fact]
  public async Task Checking_the_same_saved_api_key_cannot_clear_a_chat_refusal()
  {
    await using var f = new ChatFixture();
    var service = new AccountService(new JsonStateStore<AccountState>(f.Root, "synthetic-accounts"), [new FakeAccountProvider("claude")]);
    var account = await service.CreateAsync("claude", "Synthetic", AccountAuthentication.ApiKey);
    await service.SetApiStateAsync(account.Id, true, "first-reference");
    await service.NoteChatOutcomeAsync(account.Id, AccountRefusals.Credit, false, DateTimeOffset.UtcNow);
    await service.SetApiStateAsync(account.Id, true, "first-reference"); Assert.NotNull(service.Get(account.Id).Refusal);
    await service.SetApiStateAsync(account.Id, true, "next-reference"); Assert.Null(service.Get(account.Id).Refusal);
  }
}
