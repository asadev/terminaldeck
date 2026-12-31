using System.Text.Json;
using TerminalDeck.Core.Chats;

namespace TerminalDeck.Core.Tests.Chats;

[Collection("Windows chat")]
public sealed class ChatQueuedStartTests
{
  [Fact] public async Task QueuedTurnResolvesTheAccountsFreshLoginHomeWhenItActuallyStarts()
  {
    await using var f = new ChatFixture(); await f.InitializeAsync(); var id = f.Chat.Definition.Id;
    await f.Chats.SendAsync(id, Guid.NewGuid().ToString(), "hold");
    await ChatFixture.UntilAsync(() => f.Chats.Get(id).ConversationId is not null);
    var next = Guid.NewGuid().ToString(); await f.Chats.SendAsync(id, next, "fresh login");
    var before = f.Chats.Get(id);
    var transcript = Path.Combine(f.Root.DirectoryPath, "accounts", f.Account.HomeId, "claude", "projects", "fixture", before.ConversationId + ".jsonl");
    Directory.CreateDirectory(Path.GetDirectoryName(transcript)!);
    File.WriteAllText(transcript, JsonSerializer.Serialize(new { sessionId = before.ConversationId, cwd = f.Root.DirectoryPath }) + "\n");
    var login = await f.Accounts.CreateAsync("claude", "Fresh login");
    f.Provider.Statuses[login.Id] = new(true, "synthetic@example.test");
    var merged = await f.Accounts.RefreshAsync(login.Id);
    Assert.Equal(f.Account.Id, merged.Id); Assert.Equal(login.HomeId, merged.HomeId);
    await f.Chats.SendNowAsync(id, next);
    await ChatFixture.UntilAsync(() => f.Chats.Get(id).Events.Count(e => e.Kind == "complete") == 2);
    var after = f.Chats.Get(id);
    Assert.Equal(login.HomeId, after.Definition.AccountHome); Assert.Equal(before.ConversationId, after.ConversationId);
    Assert.Equal(1, f.Keeper.Writes[next]); Assert.Equal(2, f.Keeper.Starts);
    Assert.Equal(ChatMessageState.Sent, after.Messages.Single(m => m.ClientId == next).State);
  }
}
