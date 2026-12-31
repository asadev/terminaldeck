using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class W31LjAccessibilityTests
{
  [Fact]
  public void Appearance_tiles_use_a_Button_Invoke_action_for_mouse_keyboard_and_automation()
  {
    var source = View("Settings", "SettingsPanel.cs");
    var appearance = source[source.IndexOf("private FrameworkElement AppearancePage()", StringComparison.Ordinal)..];
    appearance = appearance[..appearance.IndexOf("private static FrameworkElement ThemePicture", StringComparison.Ordinal)];
    Assert.Contains("var tile = new Button", appearance);
    Assert.Contains("tile.Click += (_, _) => Choose();", appearance);
    Assert.Contains("AutomationProperties.SetName(tile, label + \" appearance\")", appearance);
    Assert.DoesNotContain("tile.Tapped", appearance); Assert.DoesNotContain("tile.KeyDown", appearance);
  }

  [Theory]
  [InlineData("startAgain", "Start again here", "restart")]
  [InlineData("close", "Close session", "close")]
  public void Ended_actions_are_named_in_the_content_automation_view(string control, string label, string action)
  {
    var source = View("SessionPane.Notices.cs");
    Assert.Contains("AutomationProperties.SetName(" + control + ", \"" + label + "\")", source);
    Assert.Contains("AutomationProperties.SetAutomationId(" + control + ", \"session.ended." + action + "\")", source);
    Assert.Contains("AutomationProperties.SetAccessibilityView(" + control + ", Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Content)", source);
    Assert.Contains(control + ".Click +=", source);
  }

  private static string View(params string[] parts) => File.ReadAllText(Path.Combine([Windows(), "src", "TerminalDeck.App", "Views", .. parts]));
  private static string Windows([CallerFilePath] string file = "") => new DirectoryInfo(Path.GetDirectoryName(file)!).Parent!.Parent!.Parent!.FullName;
}
