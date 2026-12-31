using TerminalDeck.App.Shell;
using TerminalDeck.App.Views;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class W31LjChatIconTests
{
  [Fact]
  public void Sidebar_chat_glyph_always_uses_the_same_outline_as_the_named_chat_icon()
  {
    for (var pageChange = 0; pageChange < 10; pageChange++)
    {
      var icon = DeckIconCatalog.Find(SidebarRowLook.Glyph(chat: true));
      Assert.NotNull(icon); Assert.Equal("chat", icon.Name);
      Assert.Same(DeckIconCatalog.Find("chat"), icon); Assert.NotEmpty(icon.Path);
    }
  }
}
