using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Tests.Mcp;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class ReplayControlStringTests
{
  private const string Hidden = "\u001bP=terminaldeck-redraw;41,42,43\u001b\\";

  [Theory]
  [InlineData(1)] [InlineData(2)] [InlineData(5)] [InlineData(20)] [InlineData(31)]
  public void Review_history_limit_never_starts_inside_a_control_string(int into)
  {
    var replay = "old" + Hidden + "visible";
    var buffer = new SessionReplayBuffer(Encoding.UTF8.GetByteCount(replay) - 3 - into);
    buffer.Append(replay);
    Assert.Equal("visible", buffer.Snapshot());
    Assert.True(buffer.Bytes <= Encoding.UTF8.GetByteCount(replay) - 3 - into);
  }

  [Fact] public void Review_control_string_trim_across_chunks_discards_the_continuation()
  {
    var buffer = new SessionReplayBuffer(12);
    buffer.Append("old" + Hidden[..15]);
    buffer.Append(Hidden[15..^1]);
    buffer.Append(Hidden[^1..] + "visible");
    Assert.Equal("visible", buffer.Snapshot());
    buffer.Replace("fresh"); Assert.Equal("fresh", buffer.Snapshot());
  }

  [Fact] public async Task Review_keeper_tail_never_starts_inside_a_control_string()
  {
    var processes = new FakeProcessKeeper();
    var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), processes);
    var row = await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "shell", "C:/work", "Review"));
    var visible = new string('v', SessionKeeper.MaximumReplayBytes - Hidden.Length / 2);
    await keeper.RestoreWorkerReplayAsync(row.Definition.Id, row.LeaseIdentity!, Hidden + visible, false, null, whole: true);
    Assert.Equal(visible, keeper.Get(row.Definition.Id).Replay);
  }

  [Theory]
  [InlineData("\u001bP=terminaldeck-redraw;41,42,43\u001b\\after", "beforeafter")]
  [InlineData("\u001bP=terminaldeck-redraw;41,42,43", "before")]
  public async Task Review_screen_text_never_exposes_the_hidden_list(string tail, string expected)
  {
    var row = new SessionRecord(new(Guid.NewGuid().ToString(), "claude", "C:/work", "Review"), "test", SessionState.Running, Replay: "before" + tail);
    var keeper = new SessionKeeper(new MemoryState<SessionLedger> { Value = new(1, 0, [row]) }, new FakeProcessKeeper());
    var door = new McpDoor(new FakePermission());
    DeckCoreTools.RegisterSessions(door, keeper, new AccountService(new MemoryState<AccountState>(), []));
    var grant = new McpGrant("review", null, null, true, AiPermissionMode.Bypass, ["sessions.screen"], Enum.GetValues<McpTier>(), ["*"], DateTimeOffset.UtcNow.AddMinutes(5));
    var caller = door.RegisterCaller(grant, (_, _, _, _, _) => ValueTask.FromResult(true));
    var result = await door.CallAsync(caller.Id, "sessions_screen", JsonSerializer.SerializeToElement(new { sessionId = row.Definition.Id }));
    Assert.Equal(expected, result.GetProperty("screen").GetString());
  }
}
