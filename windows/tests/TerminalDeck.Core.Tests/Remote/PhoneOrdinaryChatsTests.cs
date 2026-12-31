using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneOrdinaryChatsTests
{
  private static ChatRecord Chat(string id) => new(1, new(id, "codex", "work", "Chat", "account", "home", new()), "key", [], []);
  [Fact]
  public void CurrentAndHistoricalHootWorkersAreNeverOrdinaryPhoneRows()
  {
    var chats = new[] { Chat("ordinary"), Chat("old-hoot"), Chat("current-hoot"), Chat("another") };
    Assert.Equal(["ordinary", "another"], PhoneSessionRows.OrdinaryChats(chats, ["old-hoot", null, "old-hoot"], "current-hoot").Select(c => c.Definition.Id));
  }
  [Fact]
  public void AnAccountWithoutHootKeepsEveryOrdinaryChat() =>
    Assert.Single(PhoneSessionRows.OrdinaryChats([Chat("ordinary")], [], null));
}
