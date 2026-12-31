using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TerminalDeck.App.Views;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.App.Verification;

// Run the existing native browser acceptance against its actual components,
// before AppRuntime can discover providers, hooks, accounts or a keeper.
internal sealed class W31BrowserComponentProofWindow : Window
{
  internal W31BrowserComponentProofWindow(AppDataRoot data)
  {
    if (!data.DirectoryPath.StartsWith(@"C:\TD-test\", StringComparison.OrdinalIgnoreCase) ||
        !File.Exists(Path.Combine(data.DirectoryPath, ".browser-parity-proof")) ||
        Environment.GetEnvironmentVariable("TD_BROWSER_PARITY_PROOF") != "1")
      throw new InvalidOperationException("The browser component proof needs its marked test root.");
    Title = "Terminal Deck · W31 browser test";
    var frame = new Grid(); var visible = new Grid();
    var browser = new BrowserPane(data, _ => throw new InvalidOperationException("This component proof cannot send a message."))
      { Width = 1, Height = 1, Opacity = 0, IsHitTestVisible = false };
    frame.Children.Add(browser); frame.Children.Add(visible); Content = frame;
    AppWindow.Resize(new(1280, 840)); AppWindow.Move(new(24, 24));
    browser.ShellSelected += id =>
    {
      visible.Children.Clear(); visible.Children.Add(browser.ShellView(id));
      _ = browser.SelectShellWindowAsync(id);
    };
    frame.Loaded += async (_, _) =>
    {
      var output = Path.Combine(data.DirectoryPath, "proof", "browser-parity");
      try
      {
        Activate(); await browser.PrepareShellAsync().WaitAsync(TimeSpan.FromSeconds(30));
        await browser.RunBrowserParityProofIfRequestedAsync();
      }
      catch (Exception error) when (error is not OutOfMemoryException)
      {
        Directory.CreateDirectory(output);
        await File.WriteAllTextAsync(Path.Combine(output, "entry-failure.json"), JsonSerializer.Serialize(new { error = error.ToString() }));
        Close();
      }
    };
    Closed += (_, _) => browser.DisposeViews();
  }
}
