using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Chats;

public sealed class W31LiRefusalTests
{
  public const string Plan = "Claude refused this account, usually because its plan has ended or a payment is due. Renew it with Claude under Settings › Billing, or choose another account.";
  public const string Credit = "This account has run out of credit. Add credit with its provider, or choose another account.";
  public const string SignIn = "This account’s sign-in is no longer accepted. Sign in again in Settings › Coding AIs, or choose another account.";

  [Theory]
  [InlineData("Claude Code can't use your Claude subscription, usually because your plan has ended or a payment is past due", Plan)]
  [InlineData("Claude Code can’t use your Claude subscription", Plan)]
  [InlineData("Credit balance is too low", Credit)]
  [InlineData("insufficient_quota: check your plan and billing details", Credit)]
  [InlineData("OAuth token has expired · Please run /login", SignIn)]
  [InlineData("invalid api key", SignIn)]
  [InlineData("401", SignIn)]
  [InlineData("429", "This account has reached its usage limit. Switch account?")]
  [InlineData("overloaded", "The AI is overloaded right now. Try again in a minute.")]
  [InlineData("maximum context length exceeded", "The conversation is too long for the AI.")]
  [InlineData("network connection timed out", "This PC could not reach the AI. Try again.")]
  public void Known_reasons_are_one_plain_line(string said, string expected)
  {
    var line = ChatErrors.FromProvider("claude", said);
    Assert.Equal(expected, line);
    Assert.DoesNotContain('\n', line); Assert.DoesNotContain("/login", line); Assert.DoesNotContain("http", line);
  }

  [Fact]
  public void An_unknown_reason_keeps_todays_line() => Assert.Equal("The coding AI could not answer. Retry when you’re ready.", ChatErrors.FromProvider("claude", "unrecognized provider detail"));

  [Fact]
  public async Task Provider_protocol_errors_show_only_the_plain_line_including_non_json_refusals()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var protocol = new ChatLineProtocol(f.Chat, f.History);
    var row = JsonSerializer.Serialize(new { type = "result", subtype = "error_during_execution", is_error = true,
      errors = new[] { "plan has ended or a payment is past due; synthetic diagnostic detail" } });
    Assert.Equal(Plan, Assert.Single(protocol.Receive(row).Signals).Text);
    Assert.Equal(SignIn, Assert.Single(protocol.Receive("OAuth token has expired · Please run /login").Signals).Text);
  }

  [Fact]
  public async Task A_refusal_is_kept_on_its_account_and_the_chat_stays_listed()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var client = Guid.NewGuid().ToString();
    f.History.Save(f.Chat with { Busy = true, ActiveClientId = client, Messages = [new(client, "hello", [], ChatMessageState.Sent)] });
    await using var chats = new ChatSessions(f.History, new Journal([new(1, "error", Text: ChatErrors.FromProvider("claude", "plan has ended or a payment is past due"), ClientId: client)]), f.Accounts);
    await chats.RecoverAsync();
    Assert.False(Assert.Single(chats.List()).Ended);
    var saved = JsonSerializer.SerializeToElement(f.Accounts.Get(f.Account.Id));
    Assert.True(saved.TryGetProperty("Refusal", out var refusal) && refusal.ValueKind == JsonValueKind.Object);
    Assert.Equal("plan", refusal.GetProperty("Reason").GetString());
  }

  internal sealed class Journal(ChatSignal[] signals) : IChatProcessKeeper, IChatRecoveryJournal
  {
    public ValueTask<IReadOnlyList<ChatSignal>> ReadSavedSignalsAsync(ChatRecord chat, long after, CancellationToken ct) => ValueTask.FromResult<IReadOnlyList<ChatSignal>>(signals.Where(s => s.Sequence > after).ToArray());
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord session, CancellationToken ct) => ValueTask.FromResult(new ProcessObservation(ProcessPresence.Dead));
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord session, bool resume, CancellationToken ct) => throw new NotSupportedException();
    public ValueTask<ChatDelivery> SendAsync(ChatRecord chat, ChatMessage message, CancellationToken ct) => throw new NotSupportedException();
    public ValueTask AnswerAsync(ChatRecord chat, string id, bool allow, JsonElement input, CancellationToken ct) => throw new NotSupportedException();
    public ValueTask InterruptAsync(ChatRecord chat, CancellationToken ct) => throw new NotSupportedException();
    public ValueTask QuitAsync(string lease, CancellationToken ct) => ValueTask.CompletedTask;
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct) => throw new NotSupportedException();
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) => throw new NotSupportedException();
    public IAsyncEnumerable<ChatSignal> WatchAsync(ChatRecord chat, long after, CancellationToken ct) => throw new NotSupportedException();
  }
}
