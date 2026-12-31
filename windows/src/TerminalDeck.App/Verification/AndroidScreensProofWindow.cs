using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TerminalDeck.App.Shell;
using TerminalDeck.App.Views.Screens;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.App.Verification;

/// Real Android inventory, real page, isolated before AppRuntime/accounts/hooks/keeper start.
internal sealed partial class AndroidScreensProofWindow : Window
{
  private readonly Grid host = new();
  internal AndroidScreensProofWindow(AppDataRoot data, string output)
  {
    var root = Path.GetFullPath(data.DirectoryPath);
    if (!root.StartsWith(@"C:\TD-test\", StringComparison.OrdinalIgnoreCase) || !Path.GetFullPath(output).StartsWith(root + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException("Screens proof requires C:\\TD-test scratch data and output within it.");
    Title = "Terminal Deck · Screens test"; Content = host; AppWindow.Resize(new(1640, 1000)); AppWindow.Move(new(16, 16));
    host.Loaded += async (_, _) => {
      Directory.CreateDirectory(output);
      var passed = new List<string>(); var frames = new List<string>(); var failures = new List<string>();
      var values = new Dictionary<string, object?>();
      try {
        var screens = new AndroidScreensController(Path.Combine(root, "Pictures"));
        var page = new AndroidScreensPage(screens) { AppWindowForPicker = this };
        host.Width = 1600; host.Height = 860; host.Children.Add(page);
        if (Environment.GetEnvironmentVariable("TD_ANDROID_SCREENS_W31_PROOF") == "1") {
          if (Environment.GetEnvironmentVariable("TD_ANDROID_SCREENS_W31_BASELINE") == "1")
            await RunW31BaselineAsync(screens, page, root, output, passed, values);
          else await RunW31Async(screens, page, root, output, passed, values, Shot);
          return;
        }
        if (Environment.GetEnvironmentVariable("TD_ANDROID_SETTINGS_STARTUP_PROOF") == "1") {
          const string testRoot = @"C:\TD-test\w30-fix4-20261231\";
          const string testAvd = "TD_W31_APPEARANCE_20261231";
          if (!root.StartsWith(testRoot, StringComparison.OrdinalIgnoreCase) ||
            Environment.GetEnvironmentVariable("TD_W30_TEST_AVD") != testAvd ||
            Environment.GetEnvironmentVariable("ANDROID_AVD_HOME") is not { } home ||
            !Path.GetFullPath(home).StartsWith(testRoot, StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("Startup proof requires its own isolated W31 AVD.");
          var started = DateTimeOffset.UtcNow;
          await Until(() => page.Ready && screens.Devices.Any(d => d.AvdId == "avd:" + testAvd && d.Running), "Own startup device did not arrive", 120);
          var device = screens.Devices.Single(d => d.AvdId == "avd:" + testAvd && d.Running);
          await Until(() => Tree(page).OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "ScreensAppearance") &&
            Tree(page).OfType<Slider>().Any(s => AutomationProperties.GetAutomationId(s) == "ScreensTextSize"), "Startup settings did not become readable", 120);
          var choice = Button(page, "ScreensAppearance");
          var slider = Tree(page).OfType<Slider>().Single(s => AutomationProperties.GetAutomationId(s) == "ScreensTextSize");
          var sdk = AndroidSdkBridge.Sdk() ?? throw new InvalidOperationException("SDK unavailable");
          var adb = Path.Combine(sdk, "platform-tools", "adb.exe");
          var appearance = Encoding.UTF8.GetString(await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(device.Id), "shell", "cmd", "uimode", "night"], 64_000, 12, CancellationToken.None)).Trim();
          var size = Encoding.UTF8.GetString(await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(device.Id), "shell", "settings", "get", "system", "font_scale"], 64_000, 12, CancellationToken.None)).Trim();
          var actual = AndroidSdkBridge.ParseSettings(appearance, size);
          var label = actual.Appearance switch { "light" => "Light", "dark" => "Dark", "auto" => "Automatic", _ => throw new InvalidOperationException("Android has no real appearance value") };
          if (!Equals(choice.Content, label) || actual.TextSize is not { } scale || Math.Abs(slider.Value - scale) > .001)
            throw new InvalidOperationException("Page values differ from independent Android reads");
          values["appearanceOutput"] = appearance; values["textSizeOutput"] = size;
          values["settings"] = actual; values["appearanceLabel"] = choice.Content;
          values["secondsToValues"] = (DateTimeOffset.UtcNow - started).TotalSeconds;
          passed.Add("Startup Appearance and Text size present with independently verified real values; no manual refresh");
          await Shot(page, "startup-settings", ElementTheme.Light);
          return;
        }
        await Until(() => page.Ready, "The Android inventory did not finish", 90);
        passed.Add("Real Android inventory read");
        var expected = Environment.GetEnvironmentVariable("TD_W30_TEST_AVD");
        var own = expected is null ? null : screens.Devices.SingleOrDefault(d => d.AvdId == "avd:" + expected && d.Running);
        if (expected is not null && (expected != "TD_W30_FIX1_20261230" || own is null ||
          Environment.GetEnvironmentVariable("ANDROID_AVD_HOME") is not { } avdHome || !Path.GetFullPath(avdHome).StartsWith(@"C:\TD-test\w30-screens-20261230\", StringComparison.OrdinalIgnoreCase)))
          throw new InvalidOperationException("The running proof can use only our isolated W30 AVD.");
        await Press(Button(page, "ScreensRefresh"));
        await Until(() => Tree(page).OfType<StackPanel>().Any(l => AutomationProperties.GetAutomationId(l) == "ScreensFacts" && l.Children.Count > 0), "Inspector rows did not load");
        passed.Add("Refresh invoked by stable AutomationId");
        if (own is not null) {
          await Until(() => Tree(page).OfType<Image>().Any(i => AutomationProperties.GetAutomationId(i) == "ScreensPicture-" + own.Id && i.Source is BitmapImage { PixelWidth: > 0 }), "The live device picture did not arrive", 90);
          passed.Add("Our running AVD selected; real screenshot displayed on the canvas");
          var sdk = AndroidSdkBridge.Sdk() ?? throw new InvalidOperationException("SDK unavailable");
          var adb = Path.Combine(sdk, "platform-tools", "adb.exe");
          async Task<string> Focused() {
            var bytes = await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(own.Id), "shell", "dumpsys", "window"], 2_000_000, 12, CancellationToken.None);
            var current = string.Join("\n", Encoding.UTF8.GetString(bytes).Split('\n').Where(l => l.TrimStart().StartsWith("mCurrentFocus=", StringComparison.Ordinal)));
            if (current.Length == 0) {
              var activity = await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(own.Id), "shell", "dumpsys", "activity", "activities"], 2_000_000, 12, CancellationToken.None);
              current = string.Join("\n", Encoding.UTF8.GetString(activity).Split('\n').Where(l => Regex.IsMatch(l, @"^\s*(?:topResumedActivity|mTopResumedActivity|mResumedActivity)\s*[:=]")));
            }
            values["lastForeground"] = current;
            return current;
          }
          async Task WaitFocus(bool settings) {
            var until = DateTimeOffset.UtcNow.AddSeconds(20);
            while (DateTimeOffset.UtcNow < until) {
              var current = await Focused();
              if ((current.Contains("Window{", StringComparison.Ordinal) || current.Contains("ActivityRecord{", StringComparison.Ordinal)) && (current.Contains("com.android.settings", StringComparison.Ordinal) == settings)) return;
              await Task.Delay(150);
            }
            throw new TimeoutException("Android foreground did not confirm the navigation action");
          }
          values["navigationPhase"] = "Open Settings before Home";
          await screens.Bridge.AppAsync(own.Id, "settings", null, false, false, false, null, CancellationToken.None);
          await WaitFocus(true); values["navigationPhase"] = "Home"; await Press(Button(page, "ScreensHome")); await WaitFocus(false);
          passed.Add("Home invoked on the page; Android foreground read back outside Settings");
          await Shot(page, "home", ElementTheme.Light);
          await screens.Bridge.AppAsync(own.Id, "settings", null, false, false, false, null, CancellationToken.None);
          await WaitFocus(true); values["navigationPhase"] = "Back"; await Press(Button(page, "ScreensBack")); await WaitFocus(false);
          passed.Add("Back invoked on the page; Android foreground read back outside Settings");
          var before = Directory.Exists(Path.Combine(root, "Pictures")) ? Directory.GetFiles(Path.Combine(root, "Pictures"), "*.png").Length : 0;
          await Press(Button(page, "ScreensPicture"));
          await Until(() => Directory.Exists(Path.Combine(root, "Pictures")) && Directory.GetFiles(Path.Combine(root, "Pictures"), "*.png").Length > before, "The page did not save its screenshot", 30);
          var picture = Directory.GetFiles(Path.Combine(root, "Pictures"), "*.png").Single();
          values["savedPictureSize"] = AndroidSdkBridge.PngSize(await File.ReadAllBytesAsync(picture));
          passed.Add("Save picture invoked on the page; actual PNG read back");
          foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark }) {
            var appearance = theme == ElementTheme.Dark ? "dark" : "light";
            await Press(Button(page, "ScreensSettings"));
            await Until(() => Tree(page).OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "ScreensAppearance"), "Appearance control did not load");
            var choice = Button(page, "ScreensAppearance");
            await Press(choice);
            if (choice.Flyout is not MenuFlyout menu) throw new InvalidOperationException("Appearance menu unavailable");
            var item = menu.Items.OfType<ToggleMenuFlyoutItem>().Single(i => i.Text == (theme == ElementTheme.Dark ? "Dark" : "Light"));
            var itemPeer = new ToggleMenuFlyoutItemAutomationPeer(item);
            if (itemPeer?.GetPattern(PatternInterface.Toggle) is not IToggleProvider pick) throw new InvalidOperationException("Appearance choice has no toggle pattern");
            pick.Toggle(); await Settle();
            await Until(() => Tree(page).OfType<Button>().Any(b => AutomationProperties.GetAutomationId(b) == "ScreensAppearance" && b.Content as string == item.Text && b.IsEnabled), "Appearance did not read back on the page", 30);
            var actual = await screens.Bridge.SettingsAsync(own.Id, CancellationToken.None);
            if (actual.Appearance != appearance) throw new InvalidOperationException("Device appearance read-back mismatch");
            values[appearance + "Settings"] = actual;
            passed.Add(appearance + " appearance selected on the page and independently read back from Android");
            await Shot(page, "settings", theme);
            await Press(Button(page, "ScreensApps"));
            await FactsReady(page, "Apps");
            var apps = await screens.Bridge.AppsAsync(own.Id, CancellationToken.None);
            values[appearance + "Apps"] = apps;
            passed.Add(appearance + " Apps tab loaded; real added-app list read back (" + apps.Count + ")");
            await Shot(page, "apps", theme);
            await Press(Button(page, "ScreensInfo"));
            await FactsReady(page, "Info");
            var info = await screens.Bridge.InfoAsync(own.Id, CancellationToken.None);
            if (string.IsNullOrWhiteSpace(info.Model) || !Tree(page).OfType<TextBlock>().Any(t => t.Text == info.Model)) throw new InvalidOperationException("Info has no real model value");
            values[appearance + "Info"] = info;
            await Shot(page, "info", theme);
          }
        } else {
          foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark }) {
            foreach (var tab in new[] { "Settings", "Apps", "Info" }) {
              await Press(Button(page, "Screens" + tab)); await FactsReady(page, tab);
              await Shot(page, "off-" + tab.ToLowerInvariant(), theme);
            }
          }
          passed.Add("Off-device inspector values rendered in Settings, Apps and Info; no device started or stopped");
        }
        await File.WriteAllTextAsync(Path.Combine(output, "devices.json"), JsonSerializer.Serialize(new { sdkAvailable = AndroidSdkBridge.Available, devices = screens.Devices.Select(d => new { d.Name, d.Kind, d.State, d.Runtime }) }, new JsonSerializerOptions { WriteIndented = true }));
      }
      catch (Exception error) when (error is not OutOfMemoryException) {
        failures.Add(error.ToString());
        if (Tree(host).OfType<AndroidScreensPage>().FirstOrDefault() is { } diagnosticPage) values["pageActivityAtFailure"] = diagnosticPage.ActivityForProof;
        await File.WriteAllLinesAsync(Path.Combine(output, "failure-tree.txt"), Tree(host).OfType<FrameworkElement>()
          .Select(element => element.GetType().Name + " | " + AutomationProperties.GetAutomationId(element) + " | " + AutomationProperties.GetName(element)));
        if (Tree(host).OfType<AndroidScreensPage>().SingleOrDefault() is { } failedPage) {
          try { await Shot(failedPage, "failure", host.ActualTheme); }
          catch (Exception captureError) when (captureError is not OutOfMemoryException) { failures.Add("Failure capture: " + captureError.Message); }
        }
      }
      finally {
        await File.WriteAllTextAsync(Path.Combine(output, "screens-proof.json"), JsonSerializer.Serialize(new { at = DateTimeOffset.UtcNow, passed, failures, frames, values, realInstallSeen = 0, testCopyOnly = passed.Count }, new JsonSerializerOptions { WriteIndented = true, IncludeFields = true }));
        Close(); Application.Current.Exit();
      }
      async Task Shot(AndroidScreensPage page, string name, ElementTheme theme) {
        host.RequestedTheme = theme; host.UpdateLayout();
        await Settle();
        var text = Tree(page).OfType<TextBlock>().Select(t => t.Text).ToArray();
        if (text.Any(t => Regex.IsMatch(t, "iPhone|iOS|simulator|coming later", RegexOptions.IgnoreCase))) throw new InvalidOperationException("An Apple or unavailable label was found on Screens");
        var word = theme == ElementTheme.Dark ? "dark" : "light";
        var shot = "screens-1600-" + name;
        await W10Proof.CaptureAsync(host, output, shot, word, "Real Android device values; isolated test copy", _ => { });
        frames.Add(shot + "-" + word + ".png");
      }
    };
  }
  private async Task Press(Button button) { Invoke(button); await Settle(); }
  private async Task Settle()
  {
    var drained = new TaskCompletionSource();
    if (!DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () => drained.TrySetResult())) throw new InvalidOperationException("UI queue unavailable");
    await drained.Task.WaitAsync(TimeSpan.FromSeconds(10));
    for (var i = 0; i < 4; i++) {
      var complete = new TaskCompletionSource();
      void Rendered(object? sender, object args) { CompositionTarget.Rendering -= Rendered; complete.TrySetResult(); }
      CompositionTarget.Rendering += Rendered;
      try { await complete.Task.WaitAsync(TimeSpan.FromSeconds(10)); }
      finally { CompositionTarget.Rendering -= Rendered; }
    }
    host.UpdateLayout();
  }
  private static async Task Until(Func<bool> condition, string failure, int seconds = 30)
  {
    var until = DateTimeOffset.UtcNow.AddSeconds(seconds);
    while (!condition()) { if (DateTimeOffset.UtcNow >= until) throw new TimeoutException(failure); await Task.Delay(100); }
  }
  private static Task FactsReady(AndroidScreensPage page, string tab) => Until(() =>
    Tree(page).OfType<StackPanel>().Any(l => AutomationProperties.GetAutomationId(l) == "ScreensFacts" && l.Children.Count > 0 && !l.Children.OfType<ProgressRing>().Any()), tab + " values did not load");
  private static Button Button(DependencyObject page, string id) => Tree(page).OfType<Button>().Single(b => AutomationProperties.GetAutomationId(b) == id);
  private static void Invoke(Button button) {
    var peer = FrameworkElementAutomationPeer.CreatePeerForElement(button);
    if (peer?.GetPattern(PatternInterface.Invoke) is not IInvokeProvider invoke) throw new InvalidOperationException("Control has no invoke pattern: " + AutomationProperties.GetAutomationId(button));
    invoke.Invoke();
  }
  private static IEnumerable<DependencyObject> Tree(DependencyObject node) { yield return node; for (var i = 0; i < VisualTreeHelper.GetChildrenCount(node); i++) foreach (var child in Tree(VisualTreeHelper.GetChild(node, i))) yield return child; }
}
