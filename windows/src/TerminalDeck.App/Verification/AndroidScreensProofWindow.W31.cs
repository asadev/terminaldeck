using System.Text;
using System.Text.Json;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;
using TerminalDeck.App.Shell;
using TerminalDeck.App.Views.Screens;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Verification;

internal sealed partial class AndroidScreensProofWindow
{
  private async Task RunW31Async(AndroidScreensController screens, AndroidScreensPage page, string root, string output,
    List<string> passed, Dictionary<string, object?> values, Func<AndroidScreensPage, string, ElementTheme, Task> shot)
  {
    Activate();
    const string testRoot = @"C:\TD-test\w31-screens-20261231\";
    const string testAvd = "TD_W31_SCREENS_20261231";
    if (!root.StartsWith(testRoot, StringComparison.OrdinalIgnoreCase) ||
      Environment.GetEnvironmentVariable("TD_W31_TEST_AVD") != testAvd ||
      Environment.GetEnvironmentVariable("ANDROID_AVD_HOME") is not { } home ||
      !Path.GetFullPath(home).StartsWith(testRoot, StringComparison.OrdinalIgnoreCase) ||
      Environment.GetEnvironmentVariable("ADB_SERVER_SOCKET") != "tcp:127.0.0.1:5048")
      throw new InvalidOperationException("W31 proof requires its own test folder, AVD and adb server.");
    await Until(() => page.Ready && screens.Devices.Any(d => d.AvdId == "avd:" + testAvd && d.Running), "Own W31 device did not arrive", 120);
    var device = screens.Devices.Single(d => d.AvdId == "avd:" + testAvd && d.Running);
    if (screens.Devices.Any(d => d.Running && d.Id != device.Id)) throw new InvalidOperationException("The isolated adb server exposed another device.");
    await Until(() => Tree(page).OfType<Image>().Any(i => AutomationProperties.GetAutomationId(i) == "ScreensPicture-" + device.Id && i.Source is BitmapImage { PixelWidth: > 0 }), "Own W31 picture did not arrive", 90);
    var sdk = AndroidSdkBridge.Sdk() ?? throw new InvalidOperationException("SDK unavailable");
    var adb = Path.Combine(sdk, "platform-tools", "adb.exe");
    async Task<int> RemoteRecordings() {
      var bytes = await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(device.Id), "shell", "find /data/local/tmp/ -maxdepth 1 -name 'td-record-*'"], 64_000, 12, CancellationToken.None);
      return Encoding.UTF8.GetString(bytes).Split('\n', StringSplitOptions.RemoveEmptyEntries).Length;
    }
    async Task CheckSaved(string phase) {
      var path = screens.LastRecordingPath(device.Id);
      if (path is null || !Path.GetFullPath(path).StartsWith(root, StringComparison.OrdinalIgnoreCase)) throw new InvalidOperationException(phase + " did not save in the isolated data folder.");
      var bytes = await File.ReadAllBytesAsync(path);
      if (bytes.Length < 12 || Encoding.ASCII.GetString(bytes, 4, 4) != "ftyp") throw new InvalidOperationException(phase + " did not produce an MP4.");
      var remote = await RemoteRecordings();
      values[phase] = new { path = Path.GetFileName(path), bytes = bytes.Length, remoteFiles = remote, recording = screens.Recording(device.Id), pendingSave = screens.PendingRecording(device.Id) };
      if (remote != 0 || screens.PendingRecording(device.Id)) throw new InvalidOperationException(phase + " retained a recording or device file.");
    }
    // This is the ordinary session authority and live SessionScope: no Hoot,
    // owner-application token, account, AI CLI or sign-in startup is involved.
    var authority = new McpCallerAuthority(); var door = new McpDoor(authority);
    AndroidScreensTools.Register(door, screens, _ => "W31 non-Hoot session");
    var toolIds = McpCatalogue.Load().Where(t => t.Id.StartsWith("devices.", StringComparison.Ordinal)).Select(t => t.Id).ToArray();
    var policy = new McpCallerPolicy("terminal:w31-screens-proof", "w31-screens-proof", "w31-proof-seat", AiPermissionMode.Auto,
      toolIds, Enum.GetValues<McpTier>(), ["sessions:w31-screens-proof", "projects:w31-proof"],
      Scope: McpCallerScopes.Session(new ProofSessionFacts(root), "w31-screens-proof", "w31-proof", root, "w31-proof-seat"));
    var caller = authority.Provision(door, policy, _ => true);
    try {
      var list = await door.CallAsync(caller.Id, "devices.list", JsonSerializer.SerializeToElement(new { }));
      if (!list.GetProperty("devices").EnumerateArray().Any(d => d.GetProperty("id").GetString() == device.Id)) throw new InvalidOperationException("Non-Hoot session could not list its device.");
      var picture = await door.CallAsync(caller.Id, "devices.screenshot", JsonSerializer.SerializeToElement(new { deviceId = device.Id }));
      var picturePath = picture.GetProperty("path").GetString() ?? throw new InvalidOperationException("Non-Hoot screenshot has no path.");
      var pictureBytes = await File.ReadAllBytesAsync(picturePath);
      if (AndroidSdkBridge.PngSize(pictureBytes).Width <= 0) throw new InvalidOperationException("Non-Hoot screenshot is not a PNG.");
      if (picture.GetProperty("mimeType").GetString() != "image/png" || picture.GetProperty("data").GetString() is not { } image ||
        !Convert.FromBase64String(image).SequenceEqual(pictureBytes)) throw new InvalidOperationException("Non-Hoot tool did not return the same viewable PNG to its AI caller.");
      var offered = door.List(caller.Id).Count(t => t.Id.StartsWith("devices.", StringComparison.Ordinal));
      if (offered != 14) throw new InvalidOperationException("Non-Hoot caller was not offered all 14 existing Android tools.");
      await door.CallAsync(caller.Id, "devices.button", JsonSerializer.SerializeToElement(new { deviceId = device.Id, button = "home" }));
      values["nonHootDoor"] = new { caller = policy.CallerId, ownerApplication = false, listed = true, screenshotBytes = new FileInfo(picturePath).Length, input = "home", offeredDeviceTools = offered, inlineImageBytes = pictureBytes.Length };
      passed.Add("Row 1: non-Hoot session authority and SessionScope listed, pictured and drove its own Android device through McpDoor");
    } finally { authority.Revoke(door, policy.CallerId); }
    await shot(page, "w31-tool-door", ElementTheme.Light);

    // Real WorkspaceSurface lifecycle, mirroring ShellWindows.RenderWindows's
    // ReleaseViews + Render path when moving from Screens to another page.
    var loaded = 0; var unloaded = 0;
    page.Loaded += (_, _) => loaded++; page.Unloaded += (_, _) => unloaded++;
    var (state, surface) = await W31SurfaceAsync(page, root);
    await Press(Button(page, "ScreensRecord"));
    await Until(() => screens.Recording(device.Id), "Page recording did not start");
    var recordingStarted = DateTimeOffset.UtcNow;
    var loadedBefore = loaded; var unloadedBefore = unloaded;
    state.Select("page:Other"); surface.ReleaseViews(); surface.Render("w31-proof"); await Settle();
    await Task.Delay(1200);
    if (!screens.Recording(device.Id)) throw new InvalidOperationException("Tab switch ended the page recording.");
    state.Select("page:Screens"); surface.ReleaseViews(); surface.Render("w31-proof"); await Settle();
    await Until(() => page.Ready && loaded > loadedBefore, "Screens did not reload after returning");
    if (!screens.Recording(device.Id) || unloaded <= unloadedBefore) throw new InvalidOperationException("Real unload/reload recording proof was not observed.");
    values["tabSwitch"] = new { loaded = loaded - loadedBefore, unloaded = unloaded - unloadedBefore, recordingPreserved = true };
    passed.Add("Row 5: real WorkspaceSurface released and reloaded Screens on tab switches; the same recording continued");

    if (AppWindow.Presenter is not OverlappedPresenter presenter) throw new InvalidOperationException("Own test window cannot be minimized.");
    presenter.Minimize();
    await Until(() => presenter.State == OverlappedPresenterState.Minimized, "Own test window did not minimize");
    await Task.Delay(1200); // Allow any already-started work to observe cancellation.
    var pictureBefore = page.PictureReads; var inventoryBefore = page.InventoryReads;
    var minimizedAt = DateTimeOffset.UtcNow;
    await File.AppendAllTextAsync(Path.Combine(output, "activity.jsonl"), JsonSerializer.Serialize(new { phase = "minimized-start", at = minimizedAt, pictures = pictureBefore, inventory = inventoryBefore }) + "\n");
    await Task.Delay(TimeSpan.FromSeconds(60));
    var elapsed = (DateTimeOffset.UtcNow - minimizedAt).TotalSeconds;
    var pictureDelta = page.PictureReads - pictureBefore; var inventoryDelta = page.InventoryReads - inventoryBefore;
    await File.AppendAllTextAsync(Path.Combine(output, "activity.jsonl"), JsonSerializer.Serialize(new { phase = "minimized-end", at = DateTimeOffset.UtcNow, seconds = elapsed, pictureReads = pictureDelta, inventoryReads = inventoryDelta }) + "\n");
    values["minimized"] = new { seconds = elapsed, pictureReads = pictureDelta, inventoryReads = inventoryDelta };
    if (pictureDelta != 0 || inventoryDelta != 0) throw new InvalidOperationException("Screens kept reading while minimized.");
    presenter.Restore();
    var restoredAt = DateTimeOffset.UtcNow;
    await Until(() => page.PictureReads > pictureBefore && page.InventoryReads > inventoryBefore, "Screens did not wake immediately after restore", 12);
    values["restored"] = new { secondsToWake = (DateTimeOffset.UtcNow - restoredAt).TotalSeconds, pictureReads = page.PictureReads - pictureBefore, inventoryReads = page.InventoryReads - inventoryBefore };
    passed.Add("Row 4: 60 seconds minimized logged zero picture reads and zero inventory reads; restored window woke both");
    await shot(page, "w31-restored", ElementTheme.Light);

    await Until(() => !screens.PendingRecording(device.Id) && screens.LastRecordingPath(device.Id) is not null, "Android's 120-second recording did not save itself", 150);
    values["autoStopSeconds"] = (DateTimeOffset.UtcNow - recordingStarted).TotalSeconds;
    await CheckSaved("autoStop");
    passed.Add("Row 6: real 120-second Android recording stopped, saved a usable MP4 and removed its device file without an AI stop");
    var firstPath = screens.LastRecordingPath(device.Id);
    await screens.RecordAsync(device.Id, true, CancellationToken.None);
    await WaitW31RecordingBytesAsync(device.Id);
    await screens.FinishRecordingsAsync(CancellationToken.None);
    if (screens.LastRecordingPath(device.Id) == firstPath) throw new InvalidOperationException("Shutdown did not save the second recording.");
    await CheckSaved("shutdown");
    passed.Add("Row 6: application shutdown drain saved an active recording and removed its device file");

    var errorsBefore = page.ErrorShows;
    page.ScreenshotForProof = _ => Task.FromException<byte[]>(new PhoneRefusal("unavailable", "W31 repeated picture failure proof"));
    await Until(() => page.ErrorShows > errorsBefore && page.ErrorIsOpen, "Injected picture failure did not show its error", 15);
    page.DismissError(); var dismissedCount = page.ErrorShows; var attemptsBefore = page.PictureReads;
    await Until(() => page.PictureReads >= attemptsBefore + 4, "Repeated picture failures were not attempted", 15);
    values["repeatedFailure"] = new { pictureRetries = page.PictureReads - attemptsBefore, firstErrors = dismissedCount - errorsBefore, reopenedErrors = page.ErrorShows - dismissedCount, errorOpen = page.ErrorIsOpen };
    if (page.ErrorIsOpen || page.ErrorShows != dismissedCount) throw new InvalidOperationException("Dismissed picture error reopened on a repeated failure.");
    page.ScreenshotForProof = null;
    passed.Add("Row 8: picture failure shown once; dismissed bar stayed closed through four further failing reads");
    await shot(page, "w31-recording-saved", ElementTheme.Light);
    await File.WriteAllTextAsync(Path.Combine(output, "w31-counts.json"), JsonSerializer.Serialize(values, new JsonSerializerOptions { WriteIndented = true }));
  }

  private async Task<(WorkspaceState State, WorkspaceSurface Surface)> W31SurfaceAsync(AndroidScreensPage page, string root)
  {
    host.Children.Remove(page);
    await Settle(); // Complete the old root's Unloaded before moving it into a real workspace holder.
    var pictureBefore = page.PictureReads;
    var state = new WorkspaceState();
    state.Ensure("page:Screens", "w31-proof", "Screens", "page", "Screens", true);
    state.Ensure("page:Other", "w31-proof", "Other", "page", "Other", true);
    var other = new TextBlock { Text = "Isolated test tab", Margin = new(24) };
    var surface = new WorkspaceSurface(state, "main", tab => tab.Id == "page:Screens" ? page : other,
      (_, _) => { }, _ => Task.CompletedTask, _ => Task.CompletedTask, _ => { }, _ => { }, _ => { },
      (_, _) => Task.CompletedTask, _ => "", _ => root, _ => null, (_, _) => Task.CompletedTask,
      _ => Task.CompletedTask, _ => { });
    host.Children.Add(surface);
    state.Select("page:Screens"); surface.Render("w31-proof"); await Settle();
    await Until(() => page.IsWorkingForProof && page.PictureReads > pictureBefore, "Workspace Screens did not resume visible work", 20);
    return (state, surface);
  }

  private async Task RunW31BaselineAsync(AndroidScreensController screens, AndroidScreensPage page, string root, string output,
    List<string> passed, Dictionary<string, object?> values)
  {
    Activate();
    if (!root.StartsWith(@"C:\TD-test\w31-screens-20261231\", StringComparison.OrdinalIgnoreCase) ||
      Environment.GetEnvironmentVariable("TD_W31_TEST_AVD") != "TD_W31_SCREENS_20261231" ||
      Environment.GetEnvironmentVariable("ADB_SERVER_SOCKET") != "tcp:127.0.0.1:5048")
      throw new InvalidOperationException("W31 baseline requires its isolated device and data.");
    await Until(() => page.Ready && screens.Devices.Any(d => d.AvdId == "avd:TD_W31_SCREENS_20261231" && d.Running), "Own baseline device did not arrive", 120);
    var device = screens.Devices.Single(d => d.AvdId == "avd:TD_W31_SCREENS_20261231" && d.Running);
    if (screens.Devices.Any(d => d.Running && d.Id != device.Id)) throw new InvalidOperationException("Baseline inventory exposed another device.");
    var (state, surface) = await W31SurfaceAsync(page, root);
    var unloaded = 0; page.Unloaded += (_, _) => unloaded++;
    await Press(Button(page, "ScreensRecord"));
    try { await Until(() => screens.Recording(device.Id), "Baseline page recording did not start"); }
    finally { values["baselineActivity"] = page.ActivityForProof; }
    await WaitW31RecordingBytesAsync(device.Id);
    var at = DateTimeOffset.UtcNow;
    state.Select("page:Other"); surface.ReleaseViews(); surface.Render("w31-proof"); await Settle();
    await Until(() => unloaded > 0 && !screens.PendingRecording(device.Id) && screens.LastRecordingPath(device.Id) is not null,
      "Baseline did not observe the suspected unload stop", 40);
    var path = screens.LastRecordingPath(device.Id) ?? throw new InvalidOperationException("Baseline stopped without a saved file.");
    var bytes = await File.ReadAllBytesAsync(path);
    if (bytes.Length < 12 || Encoding.ASCII.GetString(bytes, 4, 4) != "ftyp") throw new InvalidOperationException("Baseline saved no usable MP4.");
    values["row5Baseline"] = new { unloaded, stopped = !screens.Recording(device.Id), savedBytes = bytes.Length,
      secondsAfterTabSwitch = (DateTimeOffset.UtcNow - at).TotalSeconds, observedBeforeFix = true };
    passed.Add("Row 5 baseline before fix: real WorkspaceSurface tab change unloaded Screens and ended/saved its running recording early");
    await File.WriteAllTextAsync(Path.Combine(output, "row5-baseline.json"), JsonSerializer.Serialize(values, new JsonSerializerOptions { WriteIndented = true }));
  }

  private static async Task WaitW31RecordingBytesAsync(string deviceId)
  {
    var sdk = AndroidSdkBridge.Sdk() ?? throw new InvalidOperationException("SDK unavailable");
    var adb = Path.Combine(sdk, "platform-tools", "adb.exe");
    var until = DateTimeOffset.UtcNow.AddSeconds(20);
    while (DateTimeOffset.UtcNow < until) {
      var bytes = await AndroidSdkBridge.RunAsync(adb, ["-s", AndroidSdkBridge.Serial(deviceId), "shell",
        "for f in /data/local/tmp/td-record-*.mp4; do if [ -f \"$f\" ]; then stat -c %s \"$f\"; fi; done"], 64_000, 12, CancellationToken.None);
      if (Encoding.UTF8.GetString(bytes).Split('\n').Any(line => long.TryParse(line.Trim(), out var size) && size > 32)) return;
      await Task.Delay(200);
    }
    throw new TimeoutException("Own Android recorder did not begin writing a video.");
  }

  private sealed class ProofSessionFacts(string root) : ISessionCallerFacts
  {
    public IReadOnlyList<string> ProjectFolders(string projectId) => projectId == "w31-proof" ? new[] { root } : [];
    public string? SessionFolder(string sessionId) => sessionId == "w31-screens-proof" ? root : null;
    public string? SessionProject(string sessionId) => sessionId == "w31-screens-proof" ? "w31-proof" : null;
    public string? TaskProject(string taskId) => null;
    public string? AgentProject(string agentId) => null;
  }
}
