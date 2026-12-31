using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Tests.Accounts;
using TerminalDeck.Core.Tests.Sessions;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class SessionListDisclosureTests
{
  [Fact]
  public async Task RestrictedListExplainsItsOmittedCountWithoutNamesAndOwnerKeepsTheFullList()
  {
    var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), new FakeProcessKeeper());
    var first = await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "shell", "C:\\work", "Shared session"));
    await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "shell", "C:\\private", "Private owner session"));
    var accounts = new AccountService(new MemoryState<AccountState>(), [new FakeAccountProvider("codex")]);
    var door = new McpDoor(new FakePermission()); DeckCoreTools.RegisterSessions(door, keeper, accounts);
    var hiddenChat = new ChatRecord(1, new("private-chat", "claude", "C:\\private", "Private chat title", "private-login", "home", new()), "key", [], []);
    door.AdditionalSessionOmissions = (grant, args) => DeckCoreTools.OmittedChats(grant, args, [hiddenChat, hiddenChat with { Ended = true }]);
    var endpoint = new McpHttpEndpoint(door, new("http://127.0.0.1:4321/mcp"), "test");
    async Task<string> Read(string[] resources)
    {
      var caller = door.RegisterCaller(McpTests.Grant("sessions.list") with { Resources = resources }, (_, _, _, _, _) => ValueTask.FromResult(true));
      McpHttpRequest Request(int id, string method, object args) => new() { Method = "POST", Path = "/mcp", Host = "127.0.0.1:4321", Authorization = "Bearer " + caller.Token, Body = JsonSerializer.SerializeToUtf8Bytes(new { jsonrpc = "2.0", id, method, @params = args }) };
      await endpoint.HandleAsync(Request(1, "initialize", new { protocolVersion = "2025-06-18" }));
      return Encoding.UTF8.GetString((await endpoint.HandleAsync(Request(2, "tools/call", new { name = "sessions_list", arguments = new { } }))).Body);
    }
    var guest = await Read(["sessions:" + first.Definition.Id]);
    Assert.Contains("2 open sessions", guest); Assert.Contains("permission", guest);
    Assert.DoesNotContain("Private owner session", guest); Assert.DoesNotContain("private", guest);
    var owner = await Read(["*"]); Assert.Contains("Private owner session", owner);
    Assert.DoesNotContain("open session omitted", owner);
  }
}
