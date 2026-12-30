using System.Text.Json;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using TerminalDeck.App.Shell;
using TerminalDeck.App.Views.Screens;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.App.Verification;

/// Real Android inventory, real page, isolated before AppRuntime/accounts/hooks/keeper start.
internal sealed class AndroidScreensProofWindow : Window
{
  private readonly Grid host = new();
  internal AndroidScreensProofWindow(AppDataRoot data, string output)
  {
    var root = Path.GetFullPath(data.DirectoryPath);
    if (!root.StartsWith(@"C:\TD-test\", StringComparison.OrdinalIgnoreCase) || !Path.GetFullPath(output).StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Screens proof requires C:\\TD-test scratch data and output within it.");
    Title = "Terminal Deck · Screens test"; Content = host; AppWindow.Resize(new(1640, 1000)); AppWindow.Move(new(-20000, -20000));
    host.Loaded += async (_, _) => {
      Directory.CreateDirectory(output);
      var passed = new List<string>(); var frames = new List<string>(); var failures = new List<string>();
      try {
        var screens = new AndroidScreensController(Path.Combine(root, "Pictures"));
        var page = new AndroidScreensPage(screens) { AppWindowForPicker = this };
        host.Children.Add(page);
        var until = DateTimeOffset.UtcNow.AddSeconds(90);
        while (!page.Ready && DateTimeOffset.UtcNow < until) await Task.Delay(100);
        if (!page.Ready) throw new TimeoutException("The Android inventory did not finish within 90 seconds.");
        passed.Add("Real Android inventory read; no device started or stopped");
        var refresh = Tree(page).OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == "ScreensRefresh");
        var peer = FrameworkElementAutomationPeer.CreatePeerForElement(refresh);
        if (peer?.GetPattern(PatternInterface.Invoke) is not IInvokeProvider invoke) throw new InvalidOperationException("Refresh has no UI Automation invoke pattern.");
        invoke.Invoke(); passed.Add("Refresh reached and invoked by stable AutomationId");
        foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark }) {
          host.RequestedTheme = theme;
          foreach (var width in new[] { 1000, 1280, 1600 }) {
            host.Width = width; host.Height = 860; host.UpdateLayout();
            var complete = new TaskCompletionSource();
            void Rendered(object? sender, object args) { CompositionTarget.Rendering -= Rendered; complete.TrySetResult(); }
            CompositionTarget.Rendering += Rendered; await complete.Task.WaitAsync(TimeSpan.FromSeconds(10)); host.UpdateLayout();
            var names = Tree(page).OfType<FrameworkElement>().Select(e => AutomationProperties.GetName(e)).Where(n => n.Length > 0).ToArray();
            var text = Tree(page).OfType<TextBlock>().Select(t => t.Text).Concat(names).ToArray();
            if (text.Any(t => t.Contains("iPhone", StringComparison.OrdinalIgnoreCase) || t.Contains("iOS", StringComparison.OrdinalIgnoreCase) || t.Contains("simulator", StringComparison.OrdinalIgnoreCase) || t.Contains("coming later", StringComparison.OrdinalIgnoreCase))) throw new InvalidOperationException("An Apple or unavailable label was found on Screens.");
            var word = theme == ElementTheme.Dark ? "dark" : "light";
            var name = "screens-android-" + width;
            await W10Proof.CaptureAsync(host, output, name, word, "Real Android discovery; isolated test copy; no sample devices", _ => { });
            frames.Add(name + "-" + word + ".png");
            passed.Add(width + " " + word + ": no Apple labels; page rendered");
          }
        }
        await File.WriteAllTextAsync(Path.Combine(output, "devices.json"), JsonSerializer.Serialize(new { sdkAvailable = AndroidSdkBridge.Available, devices = screens.Devices.Select(d => new { d.Name, d.Kind, d.State, d.Runtime }) }, new JsonSerializerOptions { WriteIndented = true }));
        await File.WriteAllTextAsync(Path.Combine(output, "controls.json"), JsonSerializer.Serialize(Tree(page).OfType<FrameworkElement>().Select(e => new { id = AutomationProperties.GetAutomationId(e), name = AutomationProperties.GetName(e), type = e.GetType().Name }).Where(e => e.id.Length > 0 || e.name.Length > 0), new JsonSerializerOptions { WriteIndented = true }));
      }
      catch (Exception error) when (error is not OutOfMemoryException) { failures.Add(error.ToString()); }
      finally {
        await File.WriteAllTextAsync(Path.Combine(output, "screens-proof.json"), JsonSerializer.Serialize(new { at = DateTimeOffset.UtcNow, passed, failures, frames, realInstallSeen = 0, testCopyOnly = passed.Count }, new JsonSerializerOptions { WriteIndented = true }));
        Close(); Application.Current.Exit();
      }
    };
  }
  private static IEnumerable<DependencyObject> Tree(DependencyObject node) { yield return node; for (var i = 0; i < VisualTreeHelper.GetChildrenCount(node); i++) foreach (var child in Tree(VisualTreeHelper.GetChild(node, i))) yield return child; }
}
