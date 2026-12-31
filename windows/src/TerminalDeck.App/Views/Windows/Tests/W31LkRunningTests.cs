using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Projects;
using TerminalDeck.Core.Sessions;
using Xunit;

namespace TerminalDeck.App.Shell;

public sealed class W31LkRunningTests
{
  private static ChatRecord Chat(string id) => new(1, new(id, "claude", "/fixture", id, "account", "home", new()), "fixture", [], []);

  [Fact]
  public void Pins_count_once_idle_turns_stay_open_and_retained_ended_or_refused_chats_count_zero()
  {
    var first = Chat("pinned"); var second = Chat("other"); var ended = Chat("ended") with { Ended = true };
    var refused = Chat("refused") with { Problem = AccountRefusals.Plan };
    var open = SessionRunning.Ids([], [first, second, ended, refused]);
    ProjectSession Row(string id) => new(id, id, "claude", "/fixture", "idle");
    var candidates = new[] { Row("pinned"), Row("other"), Row("pinned"), Row("ended"), Row("refused") };
    var list = SidebarHistory.Running(candidates, open, _ => true);
    Assert.Equal(new[] { "pinned", "other" }, list.Select(s => s.Id)); Assert.Equal(2, list.Length);
    Assert.True(SidebarHistory.KeepsProject(false, list.Length));
    Assert.False(SidebarHistory.KeepsProject(false, 0)); Assert.True(SidebarHistory.KeepsProject(true, 0));
    Assert.Single(SidebarHistory.Running(candidates, open, id => id != "other"));
  }

  [Fact]
  public void Exit_code_and_the_authoritative_chat_row_win_over_stale_status_or_helper_rows()
  {
    var terminal = new SessionRecord(new("terminal", "shell", "/fixture", "Shell"), "fixture", SessionState.Running);
    var stale = terminal with { Definition = terminal.Definition with { Id = "ended-chat" } };
    var open = SessionRunning.Ids([terminal, terminal with { Definition = terminal.Definition with { Id = "done" }, ExitCode = 0 }, stale],
      [Chat("ended-chat") with { Ended = true }]);
    Assert.Equal("terminal", Assert.Single(open));
  }
}
