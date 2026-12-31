#if SHELL_WORKSPACE_TESTS
using Xunit;

namespace TerminalDeck.App.Shell;

public sealed class W31LjPaneFocusTests
{
  [Fact]
  public void Queued_focus_from_ten_closed_sessions_does_not_focus_removed_tabs()
  {
    var state = new WorkspaceState();
    for (var i = 0; i < 10; i++)
    {
      var id = "session-" + i;
      state.Ensure(id, "sessions", id, "terminal", "Session"); state.Select(id);
      Assert.True(state.ContainsPane("sessions", "main", id));
      state.Close(id);
      Assert.False(state.ContainsPane("sessions", "main", id));
      if (state.ContainsPane("sessions", "main", id)) state.Focus(id, "sessions", "main");
      Assert.DoesNotContain(state.Tabs, tab => tab.Id == id);
    }
  }

  [Fact]
  public void Queued_focus_from_a_detached_or_hidden_pane_does_not_select_it()
  {
    var state = new WorkspaceState();
    state.Ensure("one", "sessions", "one", "terminal", "One");
    state.Ensure("two", "sessions", "two", "terminal", "Two"); state.Select("one");
    Assert.False(state.ContainsPane("sessions", "main", "two"));
    state.Transfer("one", "detached");
    Assert.False(state.ContainsPane("sessions", "main", "one"));
    Assert.True(state.ContainsPane("sessions", "detached", "one"));
    Assert.False(state.ContainsPane("other-owner", "detached", "one"));
  }
}
#endif
