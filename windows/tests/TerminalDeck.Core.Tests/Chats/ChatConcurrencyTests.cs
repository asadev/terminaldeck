using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Chats;

[Collection("Windows chat")]
public sealed class ChatConcurrencyTests
{
  private sealed class HeldKeeper(IChatProcessKeeper inner, string target, string operation) : IChatProcessKeeper
  {
    public TaskCompletionSource Entered { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    public TaskCompletionSource Release { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int held;
    private async ValueTask Hold(string id, string at, CancellationToken ct)
    {
      if (id == target && operation == at && Interlocked.Exchange(ref held, 1) == 0)
      { Entered.TrySetResult(); await Release.Task.WaitAsync(ct); }
    }
    public async ValueTask<ProcessObservation> ObserveAsync(SessionRecord session, CancellationToken ct)
    { await Hold(session.Definition.Id, "observe", ct); return await inner.ObserveAsync(session, ct); }
    public async ValueTask<ProcessObservation> EnsureAsync(SessionRecord session, bool resume, CancellationToken ct)
    { await Hold(session.Definition.Id, "ensure", ct); return await inner.EnsureAsync(session, resume, ct); }
    public async ValueTask<ChatDelivery> SendAsync(ChatRecord chat, ChatMessage message, CancellationToken ct)
    { await Hold(chat.Definition.Id, "send", ct); return await inner.SendAsync(chat, message, ct); }
    public ValueTask AnswerAsync(ChatRecord chat, string id, bool allow, JsonElement input, CancellationToken ct) => inner.AnswerAsync(chat, id, allow, input, ct);
    public ValueTask InterruptAsync(ChatRecord chat, CancellationToken ct) => inner.InterruptAsync(chat, ct);
    public ValueTask QuitAsync(string lease, CancellationToken ct) => inner.QuitAsync(lease, ct);
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct) => inner.WriteAsync(lease, bytes, ct);
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) => inner.ResizeAsync(lease, size, ct);
    public IAsyncEnumerable<ChatSignal> WatchAsync(ChatRecord chat, long after, CancellationToken ct) => inner.WatchAsync(chat, after, ct);
  }

  [Theory] [InlineData("ensure")] [InlineData("send")]
  public async Task SlowChatStartAndSendLeaveOtherChatStartsAndSendsFree(string operation)
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var id = f.Chat.Definition.Id; var keeper = new HeldKeeper(f.Keeper, id, operation);
    await using var chats = new ChatSessions(f.History, keeper, f.Accounts);
    var first = Guid.NewGuid().ToString(); var pending = chats.SendAsync(id, first, "hello").AsTask();
    await keeper.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
    try
    {
      var other = await chats.CreateAsync("claude", f.Root.DirectoryPath, f.Account.Id).AsTask().WaitAsync(TimeSpan.FromSeconds(5));
      var second = Guid.NewGuid().ToString();
      await chats.SendAsync(other.Definition.Id, second, "unrelated").AsTask().WaitAsync(TimeSpan.FromSeconds(5));
      Assert.Equal(1, f.Keeper.Writes[second]); Assert.False(pending.IsCompleted);
      // The same chat still owns its turn: a duplicate id cannot enter stdin.
      var duplicate = chats.SendAsync(id, first, "hello").AsTask(); Assert.False(duplicate.IsCompleted);
      keeper.Release.TrySetResult(); await Task.WhenAll(pending, duplicate).WaitAsync(TimeSpan.FromSeconds(5));
      await ChatFixture.UntilAsync(() => !chats.Get(id).Busy && !chats.Get(other.Definition.Id).Busy);
      Assert.Equal(1, f.Keeper.Writes[first]); Assert.Equal(2, f.Keeper.Starts);
    }
    finally { keeper.Release.TrySetResult(); await pending; }
  }

  [Fact] public async Task SlowRecoveryDoesNotHoldAnUnrelatedChatTurn()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var other = await f.Chats.CreateAsync("claude", f.Root.DirectoryPath, f.Account.Id);
    var keeper = new HeldKeeper(f.Keeper, f.Chat.Definition.Id, "observe");
    await using var chats = new ChatSessions(f.History, keeper, f.Accounts);
    var pending = chats.ReconnectAsync(f.Chat.Definition.Id).AsTask(); await keeper.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
    try
    {
      var message = Guid.NewGuid().ToString();
      await chats.SendAsync(other.Definition.Id, message, "unrelated").AsTask().WaitAsync(TimeSpan.FromSeconds(5));
      Assert.Equal(1, f.Keeper.Writes[message]); Assert.False(pending.IsCompleted);
    }
    finally { keeper.Release.TrySetResult(); await pending; }
  }

  [Fact] public async Task PerChatSwitchCoordinatorsKeepBothReceiptsInTheSharedDurableJournal()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync();
    var other = await f.Chats.CreateAsync("claude", f.Root.DirectoryPath, f.Account.Id);
    // Match InitializeAsync's automatic model: the synthetic provider offers
    // only "ordinary", rather than the app-wide real-provider launch default.
    await f.Chats.SetOptionsAsync(other.Definition.Id, new());
    var ids = new[] { f.Chat.Definition.Id, other.Definition.Id };
    foreach (var id in ids) await f.Chats.SendAsync(id, Guid.NewGuid().ToString(), "hello");
    await ChatFixture.UntilAsync(() => ids.All(id => !f.Chats.Get(id).Busy));
    var destination = await f.Accounts.CreateAsync("claude", "Destination");
    f.Provider.Statuses[destination.Id] = new(true, "destination@example.test"); await f.Accounts.RefreshAsync(destination.Id);
    foreach (var id in ids)
    {
      var chat = f.Chats.Get(id);
      var transcript = Path.Combine(f.Root.DirectoryPath, "accounts", f.Account.HomeId, "claude", "projects", "fixture", chat.ConversationId + ".jsonl");
      Directory.CreateDirectory(Path.GetDirectoryName(transcript)!);
      File.WriteAllText(transcript, JsonSerializer.Serialize(new { sessionId = chat.ConversationId, cwd = f.Root.DirectoryPath }) + "\n");
    }
    // Both coordinators were opened before either saves a switch. Their
    // independent snapshots must merge rather than overwrite another chat.
    foreach (var id in ids) await f.Chats.SetAccountAsync(id, destination.Id);
    var journal = new JsonStateStore<AccountSwitchJournal>(f.Root, "chat-account-switches").Load()!;
    Assert.Equal(2, journal.Entries.Length); Assert.All(journal.Entries, e => Assert.Equal(SwitchState.Committed, e.State));
    Assert.Equal(ids.Order(), journal.Entries.Select(e => e.Plan.Before.SessionId).Order());
    Assert.All(ids, id => Assert.Equal(destination.HomeId, f.Chats.Get(id).Definition.AccountHome));
  }
}
