using System.Text.Json;
using System.Runtime.CompilerServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics.Imaging;
using Windows.Storage.Streams;
using TerminalDeck.Core.Browser;

namespace TerminalDeck.App.Views;

public sealed partial class BrowserPane
{
  private static IEnumerable<FrameworkElement> BrowserProofElements(DependencyObject node)
  {
    if (node is FrameworkElement element) yield return element;
    for (var index = 0; index < VisualTreeHelper.GetChildrenCount(node); index++)
      foreach (var child in BrowserProofElements(VisualTreeHelper.GetChild(node, index))) yield return child;
  }
  // Explicit one-run fixture for the release runner. It only changes a marked
  // scratch data root and writes the exact captures used to judge the pixels.
  internal Func<Task>? OpenAgentsAtWorkForProof { get; set; }
  internal async Task RunBrowserParityProofIfRequestedAsync()
  {
    if (Environment.GetEnvironmentVariable("TD_BROWSER_PARITY_PROOF") != "1") return;
    if (!File.Exists(Path.Combine(root.DirectoryPath, ".browser-parity-proof"))) throw new IOException("Browser parity proof requires a marked scratch data folder.");
    var output = Path.Combine(root.DirectoryPath, "proof", "browser-parity"); Directory.CreateDirectory(output);
    var checks = new List<object>(); var errors = new List<string>();
    void Check(string name, bool passed) => checks.Add(new { name, passed });
    void Stage(string name) => File.WriteAllText(Path.Combine(output, "stage.txt"), name);
    async Task Wait(Func<bool> condition, [CallerArgumentExpression(nameof(condition))] string waitingFor = "")
    {
      var end = DateTimeOffset.UtcNow.AddSeconds(15);
      while (!condition()) { if (DateTimeOffset.UtcNow >= end) throw new TimeoutException("Browser parity fixture did not settle: " + waitingFor); await Task.Delay(50); }
    }
    async Task DesktopFrame(string name)
    {
      if (Environment.GetEnvironmentVariable("TD_W31_NATIVE_DESKTOP_PROOF") != "1") return;
      await File.WriteAllTextAsync(Path.Combine(output, "desktop-frame.txt"), name);
      await Wait(() => File.Exists(Path.Combine(output, name + ".desktop-ready")));
      File.Delete(Path.Combine(output, "desktop-frame.txt"));
    }
    try
    {
      await Task.Delay(500);
      var app = AppWindow.GetFromWindowId(XamlRoot.ContentIslandEnvironment.AppWindowId);
      await using var fixture = new BrowserProofServer();
      Stage("open"); var page = await Core.OpenAsync(fixture.Url); var tab = tabs.Single(t => t.Id == page.Id);
      ObserveShellPages(); ShellSelected?.Invoke(tab.Id); Stage("open-shell-slot"); await Wait(() => pageSlots.ContainsKey(tab.Id));
      Stage("open-drawn"); await Wait(() => IsDrawn(pageSlots[tab.Id]));
      var web = tab.View.CoreWebView2; var pageRoot = tab.View.XamlRoot; var pageParent = tab.View.Parent;
      await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "window.__tdProofIdentity='kept'; document.getElementById('target').onclick=()=>document.body.dataset.clicked='yes'" });
      await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "(()=>{['password','otp','card','private'].forEach((id,i)=>document.getElementById(id).style.cssText='position:fixed;right:10px;top:'+(20+i*50)+'px;width:180px;height:30px;background:rgb(241,19,207);border:0');document.getElementById('ordinary').style.cssText='position:fixed;right:10px;top:240px;width:180px;height:30px;background:rgb(22,199,111);border:0';document.body.style.background='rgb(76,180,234)';document.documentElement.style.background='rgb(76,180,234)'})()" });
      Stage("visible-current"); await Capture("visible-current", (76, 180, 234));
      await DesktopFrame("visible-native");
      Stage("bookmarks"); var bookmark = await Core.AddBookmarkAsync(tab.Profile.Id, fixture.Url, "Fixture bookmark");
      Check("bookmark round trip", Core.Bookmarks(tab.Profile.Id).Any(b => b.Id == bookmark.Id)); await Core.ShowBookmarkBarAsync(tab.Profile.Id, true);
      Stage("background"); var other = await Core.OpenAsync(fixture.Url + "next"); ObserveShellPages(); ShellSelected?.Invoke(other.Id);
      Stage("background-other-drawn"); await Wait(() => pageSlots.TryGetValue(other.Id, out var otherSlot) && IsDrawn(otherSlot));
      Stage("background-original-parked"); await Wait(() => parkedPages.ContainsKey(tab.Id));
      Check("hidden page retains its original parent, XamlRoot and controller", ReferenceEquals(pageParent, tab.View.Parent) && ReferenceEquals(pageRoot, tab.View.XamlRoot) && ReferenceEquals(web, tab.View.CoreWebView2));
      var state = await Core.PerformAsync(tab.Id, BrowserPageAction.Read, JsonSerializer.SerializeToElement(new { selector = "h1" }));
      Check("hidden tab read", state.GetRawText().Contains("Browser parity fixture", StringComparison.Ordinal));
      await Core.PerformAsync(tab.Id, BrowserPageAction.Step, JsonSerializer.SerializeToElement(new { verb = "type", selector = "#ordinary", value = "Background typed text" }));
      await Core.PerformAsync(tab.Id, BrowserPageAction.Step, JsonSerializer.SerializeToElement(new { verb = "click", selector = "#target" }));
      var kept = await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "window.__tdProofIdentity==='kept' && document.body.dataset.clicked==='yes' && document.getElementById('ordinary').value==='Background typed text'", returnByValue = true });
      Check("hidden tab click and type retain document", kept.GetProperty("result").GetProperty("value").GetBoolean());
      // A page that rebuilds drops keyboard focus; Windows then picks the next
      // focusable element. A parked page must never be that element (it
      // refuses focus and WebView2 fails fast), and must refuse direct focus.
      Stage("parked-focus");
      if (XamlRoot.Content is Panel rootPanel)
      {
        // Put the rebuilding control just before the parked page's layer, so the
        // parked page is the next element in focus order when it disappears.
        var layerIndex = rootPanel.Children.IndexOf(VisualTreeHelper.GetParent(retainedPages[tab.Id].Host) as UIElement);
        foreach (var focusState in new[] { FocusState.Pointer, FocusState.Keyboard })
        {
          var rebuilt = new Button { Content = "Rebuilding page", Width = 40, Height = 20 }; rootPanel.Children.Insert(Math.Max(0, layerIndex), rebuilt); await Task.Delay(150);
          rebuilt.Focus(focusState); await Task.Delay(150); rootPanel.Children.Remove(rebuilt); await Task.Delay(600);
        }
      }
      if (OpenAgentsAtWorkForProof is { } atWork) { await atWork(); Check("Agents 'At work' rebuild with a parked page keeps the app up", true); ShellSelected?.Invoke(other.Id); await Wait(() => pageSlots.TryGetValue(other.Id, out var back) && IsDrawn(back)); }
      var parkedFocus = await Microsoft.UI.Xaml.Input.FocusManager.TryFocusAsync(tab.View, FocusState.Programmatic); await Task.Delay(400);
      Check("parked page refuses keyboard focus and the app stays up", !parkedFocus.Succeeded && !ReferenceEquals(Microsoft.UI.Xaml.Input.FocusManager.GetFocusedElement(XamlRoot), tab.View));
      var afterFocus = await Core.PerformAsync(tab.Id, BrowserPageAction.Read, JsonSerializer.SerializeToElement(new { selector = "h1" }));
      Check("parked page still answers a read after the focus attempt", afterFocus.GetRawText().Contains("Browser parity fixture", StringComparison.Ordinal));
      async Task Capture(string name, (int Red, int Green, int Blue)? current = null)
      {
        var foreground = BrowserPaintHost.CurrentForegroundWindow;
        var bytes = await CaptureAsync(tab, async () =>
        {
          var masked = await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "['password','otp','card','private'].every(id=>getComputedStyle(document.getElementById(id)).visibility==='hidden') && getComputedStyle(document.getElementById('ordinary')).visibility==='visible'", returnByValue = true });
          Check(name + " masks private fields and retains ordinary content", masked.GetProperty("result").GetProperty("value").GetBoolean());
        });
        await File.WriteAllBytesAsync(Path.Combine(output, name + ".png"), bytes);
        using var stream = new InMemoryRandomAccessStream(); using (var writer = new DataWriter(stream.GetOutputStreamAt(0))) { writer.WriteBytes(bytes); await writer.StoreAsync(); } stream.Seek(0);
        var decoder = await BitmapDecoder.CreateAsync(stream); var pixels = (await decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight, new BitmapTransform(), ExifOrientationMode.IgnoreExifOrientation, ColorManagementMode.DoNotColorManage)).DetachPixelData();
        Check(name + " is a nonblank finite image", decoder.PixelWidth > 100 && decoder.PixelHeight > 100 && pixels.Where((_, index) => index % 4 != 3).Distinct().Take(16).Count() >= 16);
        // Monitor profiles transform exact mid-range RGB values; these fixture
        // paint/marker families stay disjoint after that color conversion.
        int Color(int red, int green, int blue) => Enumerable.Range(0, pixels.Length / 4).Count(index =>
        {
          int b = pixels[index * 4], g = pixels[index * 4 + 1], r = pixels[index * 4 + 2];
          if (red == 76) return b > g + 15 && g > r + 35;
          if (red == 180) return g > r + 25 && r > b + 60;
          if (red == 234) return r > g + 80 && r > b + 80;
          if (red == 241) return r > 180 && b > 150 && g < 64;
          return g > r + 60 && g > b + 40;
        });
        if (current is { } color) Check(name + " contains the current page paint", Color(color.Red, color.Green, color.Blue) >= 100);
        Check(name + " pixels hide private color and keep ordinary color", Color(241, 19, 207) == 0 && Color(22, 199, 111) >= 100);
        Check(name + " takes no focus", foreground == BrowserPaintHost.CurrentForegroundWindow);
      }
      await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "document.body.style.background='rgb(180,234,76)'; document.documentElement.style.background='rgb(180,234,76)'" });
      await Capture("hidden-tab", (180, 234, 76));
      Stage("background-question");
      await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "(()=>{const b=document.createElement('button');b.id='question';b.textContent='Question';b.onclick=()=>window.__tdAnswer=confirm('Fixture question');document.body.append(b)})()" });
      try { await Core.PerformAsync(tab.Id, BrowserPageAction.Step, JsonSerializer.SerializeToElement(new { verb = "click", selector = "#question" })); Check("hidden question returns waiting instead of answering", false); }
      catch (InvalidOperationException waiting) { Check("hidden question returns waiting instead of answering", waiting.Message.Contains("Waiting for you:", StringComparison.Ordinal)); }
      Check("hidden question leaves selected tab unchanged", Core.Read().SelectedTabId == other.Id);
      Check("original hidden question is retained", pageQuestions.TryGetValue(tab.Id, out var pendingQuestions) && pendingQuestions.Count == 1);
      await Core.PerformAsync(tab.Id, BrowserPageAction.WorkspaceChange, JsonSerializer.SerializeToElement(new { command = "questionCancel" })); await Wait(() => !pageQuestions.ContainsKey(tab.Id));
      var answer = await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "window.__tdAnswer===false", returnByValue = true }); Check("explicit cancel answers the original question", answer.GetProperty("result").GetProperty("value").GetBoolean());
      Stage("minimised"); if (app.Presenter is not OverlappedPresenter presenter) throw new InvalidOperationException("The fixture needs an ordinary desktop window.");
      presenter.Minimize(); await Wait(() => presenter.State == OverlappedPresenterState.Minimized);
      await Core.PerformAsync(tab.Id, BrowserPageAction.Step, JsonSerializer.SerializeToElement(new { verb = "type", selector = "#ordinary", value = "Minimised typed text" }));
      await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "document.body.style.background='rgb(234,76,76)'; document.documentElement.style.background='rgb(234,76,76)'; document.querySelector('h1').textContent='Updated while minimised'" });
      var minimisedState = await Core.PerformAsync(tab.Id, BrowserPageAction.Read, JsonSerializer.SerializeToElement(new { selector = "h1" }));
      Check("minimised page reads its new content", minimisedState.GetRawText().Contains("Updated while minimised", StringComparison.Ordinal));
      if (Environment.GetEnvironmentVariable("TD_W31_CAPTURE_PREVIEW_PROBE") == "1")
      {
        // Diagnostic only: use the original minimised document, without
        // restoring, focusing, cloning or navigating its controller.
        using var preview = new InMemoryRandomAccessStream();
        await tab.View.CoreWebView2.CapturePreviewAsync(Microsoft.Web.WebView2.Core.CoreWebView2CapturePreviewImageFormat.Png, preview).AsTask().WaitAsync(TimeSpan.FromSeconds(15));
        preview.Seek(0); using var input = preview.AsStreamForRead(); using var saved = File.Create(Path.Combine(output, "minimised-native-preview.png")); await input.CopyToAsync(saved);
      }
      await Capture("minimised-current", (234, 76, 76));
      Check("minimised picture is saved", File.Exists(Path.Combine(output, "minimised-current.png")));
      Check("capture leaves the person’s window minimised", presenter.State == OverlappedPresenterState.Minimized);
      Check("parked rendering host stays outside the desktop", BrowserPaintHost.LastHostStayedOffscreen);
      Stage("fingerprint-refusal");
      try
      {
        await CaptureAsync(tab, async () => { await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "document.getElementById('password').style.top='21px'" }); });
        Check("a protected field moving during capture refuses the picture", false);
      }
      catch (InvalidOperationException changed) { Check("a protected field moving during capture refuses the picture", changed.Message.Contains("protected field or page changed", StringComparison.Ordinal)); }
      finally { await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "document.getElementById('password').style.top='20px'" }); }
      var restoredMasks = await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "['password','otp','card','private'].every(id=>getComputedStyle(document.getElementById(id)).visibility==='visible')", returnByValue = true });
      Check("capture refusal restores the original privacy field styles", restoredMasks.GetProperty("result").GetProperty("value").GetBoolean());
      Check("minimised host retains the original live document and controller", ReferenceEquals(web, tab.View.CoreWebView2) && ReferenceEquals(pageRoot, tab.View.XamlRoot) && ReferenceEquals(pageParent, tab.View.Parent));
      Stage("restore-during-capture");
      await CaptureAsync(tab, async () =>
      {
        presenter.Restore(false); ShellSelected?.Invoke(tab.Id);
        await Wait(() => presenter.State != OverlappedPresenterState.Minimized && IsDrawn(pageSlots[tab.Id]));
      });
      Check("restoring during capture returns the original page to its visible parent", ReferenceEquals(web, tab.View.CoreWebView2) && ReferenceEquals(pageParent, tab.View.Parent) && ReferenceEquals(pageRoot, tab.View.XamlRoot));
      presenter.Restore(false); await Core.TakeHumanControlAsync(tab.Id);
      await DesktopFrame("restored-native");
      Stage("popup-protocol");
      var popupOperation = tab.Model.CommandAsync("Runtime.evaluate", new { expression = "window.open('/next','td-fixture-popup'); true", returnByValue = true });
      await popupOperation.WaitAsync(TimeSpan.FromSeconds(15)); await Wait(() => Core.Read().Tabs.Length >= 3);
      var popupTab = tabs.Last(t => t.Id != tab.Id && t.Id != other.Id); await Wait(() => popupTab.View.CoreWebView2.Source.EndsWith("/next", StringComparison.Ordinal));
      var opener = await popupTab.Model.CommandAsync("Runtime.evaluate", new { expression = "!!window.opener && window.opener.__tdProofIdentity==='kept'", returnByValue = true });
      Check("popup preserves opener protocol", opener.GetProperty("result").GetProperty("value").GetBoolean());
      Stage("unsupported-popup"); await tab.Model.CommandAsync("Runtime.evaluate", new { expression = "window.open('file:///C:/unsupported','td-refused-popup'); true" }); await Wait(() => tab.PageRequestNote is not null);
      Check("unsupported popup reports plain reason", tab.PageRequestNote!.Contains("unsupported", StringComparison.OrdinalIgnoreCase)); tab.PageRequestNote = null;
      Stage("restore"); ShellSelected?.Invoke(tab.Id); await Wait(() => !parkedPages.ContainsKey(tab.Id));
      Check("selection restores the same WebView", ReferenceEquals(web, tab.View.CoreWebView2));
      var priorChoices = SessionChoices; SessionChoices = () => (BrowserSessionChoice[])[new("browser", "Fixture session")]; await Core.AttachAsync(tab.Id, "browser");
      await Core.CreateProfileAsync("Fixture Work"); RefreshShellViews();
      foreach (var theme in new[] { ElementTheme.Light, ElementTheme.Dark })
      {
        var frame = (FrameworkElement)RootFor(tab).Content; frame.RequestedTheme = theme; await Task.Delay(150);
        var suffix = theme.ToString().ToLowerInvariant();
        await ProofFrameAsync(frame, tab, Path.Combine(output, "browser-" + suffix + ".png"));
        var panel = ShellView(tab.Id);
        foreach (var (name, label) in new[] { ("profile", "Browser profile and actions"), ("more", "More browser actions"), ("connect", "Connect") })
        {
          var anchor = BrowserProofElements(panel).OfType<Button>().First(button => AutomationProperties.GetName(button) == label);
          var menuPopup = anchor.Flyout ?? throw new InvalidOperationException("The browser menu is missing."); menuPopup.ShowAt(anchor); await Task.Delay(150);
          FrameworkElement? drawn = null; var menuDeadline = DateTimeOffset.UtcNow.AddSeconds(3);
          while ((drawn = VisualTreeHelper.GetOpenPopupsForXamlRoot(panel.XamlRoot).Select(open => open.Child).OfType<FrameworkElement>().LastOrDefault(child => child.ActualWidth > 0 && child.ActualHeight > 0 && child is not ToolTip)) is null && DateTimeOffset.UtcNow < menuDeadline) await Task.Delay(100);
          Check(name + " " + suffix + " menu opens", drawn is not null);
          if (drawn is not null) await DesktopFrame(name + "-" + suffix + "-native");
          // Some flyout surfaces cannot be read back by RenderTargetBitmap; the
          // real-window screenshots cover their look.
          if (drawn is not null) try { await File.WriteAllBytesAsync(Path.Combine(output, name + "-" + suffix + ".png"), await RenderPngAsync(drawn, (int)drawn.ActualWidth, (int)drawn.ActualHeight)); }
          catch (ArgumentException) { }
          menuPopup.Hide(); await Task.Delay(150);
        }
        var previousWidth = panel.Width; var previousAlignment = panel.HorizontalAlignment;
        panel.Width = 380; panel.HorizontalAlignment = HorizontalAlignment.Left; frame.UpdateLayout(); await Task.Delay(150);
        await ProofFrameAsync(panel, tab, Path.Combine(output, "browser-narrow-" + suffix + ".png"));
        await DesktopFrame("narrow-" + suffix + "-native");
        Check("380px " + suffix + " toolbar stays inside the pane", BrowserProofElements(panel).OfType<Button>().Where(button => AutomationProperties.GetName(button) is "More browser actions" or "Browser profile and actions").All(button => button.TransformToVisual(panel).TransformPoint(new(0, 0)).X + button.ActualWidth <= 380));
        panel.Width = previousWidth; panel.HorizontalAlignment = previousAlignment;
      }
      SessionChoices = priorChoices;
      Stage("complete");
    }
    catch (Exception ex) when (ex is not OutOfMemoryException)
    {
      errors.Add(ex.ToString());
      try
      {
        var state = new { selected = Core.Read().SelectedTabId, parked = parkedPages.Keys.ToArray(), slots = pageSlots.Select(pair => new { id = pair.Key, drawn = IsDrawn(pair.Value), loaded = pair.Value.IsLoaded, width = pair.Value.ActualWidth, height = pair.Value.ActualHeight, root = pair.Value.XamlRoot is not null, parent = VisualTreeHelper.GetParent(pair.Value)?.GetType().Name }).ToArray() };
        await File.WriteAllTextAsync(Path.Combine(output, "failure-state.json"), JsonSerializer.Serialize(state, new JsonSerializerOptions { WriteIndented = true }));
        if (XamlRoot?.Content is FrameworkElement frame)
        {
          var visible = tabs.FirstOrDefault(candidate => pageSlots.TryGetValue(candidate.Id, out var slot) && IsDrawn(slot));
          if (visible is not null) await ProofFrameAsync(frame, visible, Path.Combine(output, "failure-frame.png")).WaitAsync(TimeSpan.FromSeconds(10));
          else await File.WriteAllBytesAsync(Path.Combine(output, "failure-frame.png"), await RenderPngAsync(frame, (int)frame.ActualWidth, (int)frame.ActualHeight).WaitAsync(TimeSpan.FromSeconds(10)));
        }
      }
      catch (Exception captureError) when (captureError is not OutOfMemoryException) { errors.Add("Failure frame: " + captureError); }
    }
    finally
    {
      await File.WriteAllTextAsync(Path.Combine(output, "result.json"), JsonSerializer.Serialize(new { at = DateTimeOffset.UtcNow, checks, errors }, new JsonSerializerOptions { WriteIndented = true }));
      Application.Current.Exit();
    }
  }
}
