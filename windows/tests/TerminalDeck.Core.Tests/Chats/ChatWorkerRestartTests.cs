using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Chats;

[Collection("Windows chat")]
public sealed class ChatWorkerRestartTests
{
  // Match the Windows keeper: a stopped worker's identity/journal remains on
  // disk and Ensure must never recreate a worker under that old receipt key.
  private sealed class RetiredKeyKeeper(IChatProcessKeeper inner) : IChatProcessKeeper
  {
    private readonly HashSet<string> retired = [];
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord session, CancellationToken ct) => inner.ObserveAsync(session, ct);
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord session, bool resume, CancellationToken ct) => retired.Contains(session.CreationKey)
      ? ValueTask.FromResult(new ProcessObservation(ProcessPresence.Dead)) : inner.EnsureAsync(session, resume, ct);
    public ValueTask<ChatDelivery> SendAsync(ChatRecord chat, ChatMessage message, CancellationToken ct) => inner.SendAsync(chat, message, ct);
    public ValueTask AnswerAsync(ChatRecord chat, string id, bool allow, JsonElement input, CancellationToken ct) => inner.AnswerAsync(chat, id, allow, input, ct);
    public ValueTask InterruptAsync(ChatRecord chat, CancellationToken ct) => inner.InterruptAsync(chat, ct);
    public async ValueTask QuitAsync(string lease, CancellationToken ct) { retired.Add(lease); await inner.QuitAsync(lease, ct); }
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct) => inner.WriteAsync(lease, bytes, ct);
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) => inner.ResizeAsync(lease, size, ct);
    public IAsyncEnumerable<ChatSignal> WatchAsync(ChatRecord chat, long after, CancellationToken ct) => inner.WatchAsync(chat, after, ct);
  }

  [Fact] public async Task AKeptChatContinuesExactlyOnceAfterItsWorkerEndsWithoutManualReconnect()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync(); var id = f.Chat.Definition.Id;
    var keeper = new RetiredKeyKeeper(f.Keeper); await using var chats = new ChatSessions(f.History, keeper, f.Accounts);
    var first = Guid.NewGuid().ToString(); await chats.SendAsync(id, first, "first");
    await ChatFixture.UntilAsync(() => chats.Get(id).Events.Any(e => e.Kind == "complete"));
    var before = chats.Get(id); await keeper.QuitAsync(before.CreationKey, default);
    var next = Guid.NewGuid().ToString(); await chats.SendAsync(id, next, "continued");
    await ChatFixture.UntilAsync(() => chats.Get(id).Events.Count(e => e.Kind == "complete") == 2);
    var after = chats.Get(id); Assert.NotEqual(before.CreationKey, after.CreationKey);
    Assert.Equal(before.ConversationId, after.ConversationId); Assert.False(after.Ended);
    Assert.Equal(2, f.Keeper.Starts); Assert.Equal(1, f.Keeper.Writes[first]); Assert.Equal(1, f.Keeper.Writes[next]);
    Assert.Equal(2, ChatProjection.Rows(after).Count(r => r.Kind == "assistant"));
  }

  [Fact] public async Task AWorkerThatDiedBeforeItsFirstSignalCanStartOnAFreshIdentity()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync(); var id = f.Chat.Definition.Id;
    var keeper = new RetiredKeyKeeper(f.Keeper); await using var chats = new ChatSessions(f.History, keeper, f.Accounts);
    var before = chats.Get(id); Assert.Equal(0, before.WorkerSequence);
    // Simulate Windows retaining a stopped worker identity before any provider
    // signal was saved; Ensure refuses that old key rather than recreating it.
    await keeper.QuitAsync(before.CreationKey, default);
    var first = Guid.NewGuid().ToString(); await chats.SendAsync(id, first, "first after startup stopped");
    await ChatFixture.UntilAsync(() => chats.Get(id).Events.Any(e => e.Kind == "complete"));
    Assert.NotEqual(before.CreationKey, chats.Get(id).CreationKey);
    Assert.Equal(1, f.Keeper.Starts); Assert.Equal(1, f.Keeper.Writes[first]);
  }
}
