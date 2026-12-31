using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Chats;

public sealed class W31LjRichMessageWiringTests
{
  [Fact]
  public void Both_native_surfaces_allow_the_measured_height_and_keep_the_bubble_background_visible()
  {
    var app = Path.Combine(Windows(), "src", "TerminalDeck.App");
    var source = File.ReadAllText(Path.Combine(app, "Views", "Chat", "RichChatWebView.cs"));
    Assert.DoesNotContain("MinHeight = 40", source);
    Assert.Contains("view.Height = RichChatDocument.ContentHeight(height)", source);
    Assert.Contains("DefaultBackgroundColor = Microsoft.UI.Colors.Transparent", source);
    var css = File.ReadAllText(Path.Combine(app, "Assets", "chat", "chat.css"));
    Assert.Contains("background:transparent", css[..css.IndexOf('}')]);
    Assert.Contains("body{margin:0;overflow-x:hidden}", css);
  }

  private static string Windows([CallerFilePath] string file = "") => new DirectoryInfo(Path.GetDirectoryName(file)!).Parent!.Parent!.Parent!.FullName;
}
