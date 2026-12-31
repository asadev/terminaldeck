using TerminalDeck.App.ViewModels;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Sessions;
using Xunit;

namespace TerminalDeck.App.Shell;

public sealed class W31LkSessionNameTests
{
  [Theory]
  [InlineData("Lead → Reviewer · Check the menus", "Check the menus · Lead → Reviewer")]
  [InlineData("Hoot → Builder · Fix scroll · narrow", "Fix scroll · narrow · Hoot → Builder")]
  [InlineData("Check the menus · Lead → Reviewer", "Check the menus · Lead → Reviewer")]
  [InlineData("Lead → Reviewer · ", "Lead → Reviewer · ")]
  [InlineData("His own title", "His own title")]
  public void Legacy_names_put_the_distinguishing_title_first(string old, string shown)
  {
    Assert.Equal(shown, SessionDisplayNames.For(old));
    Assert.Equal(old, SessionDisplayNames.For(old, explicitlyNamed: true));
  }

  [Fact]
  public void The_row_and_tab_share_the_projected_name_while_a_persons_rename_stays_exact()
  {
    const string old = "Lead → Worker · Different task";
    var row = new SessionDraft(old, "claude", "/fixture", SessionPresentation.Chat);
    var record = new ChatRecord(1, new(row.Id, "claude", "/fixture", old, "account", "home", new()), "fixture", [], []);
    row.Update(record);
    Assert.Equal("Different task · Lead → Worker", row.Title);
    var windows = new WorkspaceState(); windows.Ensure(row.Id, row.Id, row.Id, "chat", row.Title);
    Assert.Equal(row.Title, windows.Get(row.Id).Title);
    row.Update(record with { HasCustomTitle = true }); Assert.Equal(old, row.Title);
    row.Rename(old); Assert.Equal(old, row.Title); Assert.Equal(old, record.Definition.Title);
  }
}
