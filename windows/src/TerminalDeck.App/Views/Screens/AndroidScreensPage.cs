using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using TerminalDeck.App.Shell;
using TerminalDeck.Core.Remote;
using Windows.Storage.Streams;
using Windows.ApplicationModel.DataTransfer;

namespace TerminalDeck.App.Views.Screens;

/// Android's Device Hub. Shared SDK commands and inventory; only visible devices are pictured.
public sealed class AndroidScreensPage : Grid
{
  private readonly AndroidScreensController controller;
  private readonly Func<bool> readInspector;
  private readonly Action<bool> saveInspector;
  private CancellationTokenSource? lifetime;
  private AppWindow? activityWindow;
  private XamlRoot? activityRoot;
  private readonly List<(UIElement Element, long Token)> visibilityWatches = [];
  private bool active;
  internal bool IsWorkingForProof => active;
  internal object ActivityForProof => new { attached, active, loaded = IsLoaded, hostVisible = XamlRoot?.IsHostVisible,
    windowVisible = activityWindow?.IsVisible, windowState = (activityWindow?.Presenter as OverlappedPresenter)?.State.ToString(),
    pictures = PictureReads, inventory = InventoryReads, notice = notice.Message };
  internal long PictureReads { get; private set; }
  internal long InventoryReads { get; private set; }
  internal long ErrorShows { get; private set; }
  internal bool ErrorIsOpen => notice.IsOpen;
  internal void DismissError() => notice.IsOpen = false;
  internal Func<CancellationToken, Task<byte[]>>? ScreenshotForProof { get; set; }

  private readonly Grid listPane = new(), canvas = new(), inspector = new();
  private readonly StackPanel listHead = new() { Spacing = 10, Margin = new(12) };
  private readonly ListView devices = new() { SelectionMode = ListViewSelectionMode.Single, IsItemClickEnabled = true, Padding = new(6, 0, 6, 0) };
  private readonly TextBox search = new() { PlaceholderText = "Search", Height = 32 };
  private readonly Grid header = new() { Padding = new(16, 10, 16, 10), ColumnSpacing = 10 };
  private readonly Grid stage = new() { Margin = new(20, 12, 20, 12) };
  private readonly StackPanel footer = new() { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, Spacing = 8, Margin = new(12) };
  private readonly InfoBar notice = new() { IsClosable = true, Severity = InfoBarSeverity.Error, Margin = new(12, 0, 12, 8) };
  private readonly StackPanel facts = new() { Width = 236, Spacing = 10, Margin = new(12) };
  private readonly AndroidScreenFailureNotice frameFailures = new();
  private string? frameNoticeDevice, recordingNotice;
  private readonly Dictionary<string, BitmapImage> pictures = [];
  private readonly Dictionary<string, Image> shown = [];
  private readonly Dictionary<string, (int Width, int Height)> sizes = [];
  private readonly ProgressRing loading = new() { IsActive = true, Width = 28, Height = 28 };
  private readonly TextBlock status = new() { Text = "Reading devices…", TextAlignment = TextAlignment.Center, Margin = new(0, 8, 0, 0) };
  private Microsoft.UI.Dispatching.DispatcherQueueTimer? frames, inventory;
  private string? selected;
  private AndroidScreenSettingsRead? settingsRead;
  private string? settingsDevice;
  private string tab = "Settings";
  private AndroidScreenFilter filter;
  private bool grid, inspectorWanted, syncing, reading, framing, busy, attached;
  private double zoom = 1;
  private string drawn = "";
  private bool actualSize;
  public bool Ready { get; private set; }
  public string[] DeviceNames => controller.Devices.Select(d => d.Name).ToArray();

  public AndroidScreensPage(AndroidScreensController controller, Func<bool>? readInspector = null, Action<bool>? saveInspector = null)
  {
    this.controller = controller; this.readInspector = readInspector ?? (() => true); this.saveInspector = saveInspector ?? (_ => { });
    inspectorWanted = this.readInspector();
    AutomationProperties.SetAutomationId(this, "AndroidScreens");
    this.SetResourceReference(BackgroundProperty, "DeckCanvasBrush");
    ColumnDefinitions.Add(new() { Width = new(240) }); ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); ColumnDefinitions.Add(new() { Width = new(260) });
    listPane.SetResourceReference(BackgroundProperty, "DeckRailBrush"); inspector.SetResourceReference(BackgroundProperty, "DeckRailBrush");
    Children.Add(listPane); Grid.SetColumn(canvas, 1); Children.Add(canvas); Grid.SetColumn(inspector, 2); Children.Add(inspector);
    listPane.RowDefinitions.Add(new() { Height = GridLength.Auto }); listPane.RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) });
    var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
    actions.Children.Add(Icon("Refresh devices", "\uE72C", "ScreensRefresh", () => Run(RefreshAsync)));
    var filters = Icon("Filter devices", "\uE71C", "ScreensFilter", ShowFilters); actions.Children.Add(filters);
    var all = Icon("All running", "\uE80A", "ScreensAllRunning", () => { grid = true; DrawCanvas(); }); actions.Children.Add(all);
    listHead.Children.Add(actions); listHead.Children.Add(search); listPane.Children.Add(listHead); Grid.SetRow(devices, 1); listPane.Children.Add(devices);
    AutomationProperties.SetAutomationId(search, "ScreensSearch"); AutomationProperties.SetName(search, "Search Android devices");
    AutomationProperties.SetAutomationId(devices, "ScreensDevices");
    foreach (var key in new[] { "ListViewItemBackgroundSelected", "ListViewItemBackgroundSelectedPointerOver", "ListViewItemBackgroundSelectedPressed" }) devices.Resources[key] = ShellTheme.Resource(this, "DeckSidebarSelectionInactiveBrush");
    devices.Resources["ListViewItemForegroundSelected"] = ShellTheme.Resource(this, "DeckInkBrush");
    search.TextChanged += (_, _) => DrawList();
    devices.SelectionChanged += (_, _) => { if (!syncing && devices.SelectedItem is ListViewItem { Tag: string id }) Choose(id); };
    canvas.RowDefinitions.Add(new() { Height = GridLength.Auto }); canvas.RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) }); canvas.RowDefinitions.Add(new() { Height = GridLength.Auto }); canvas.RowDefinitions.Add(new() { Height = GridLength.Auto });
    canvas.Children.Add(header); Grid.SetRow(stage, 1); canvas.Children.Add(stage); Grid.SetRow(footer, 2); canvas.Children.Add(footer); Grid.SetRow(notice, 3); canvas.Children.Add(notice);
    inspector.RowDefinitions.Add(new() { Height = GridLength.Auto }); inspector.RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) });
    var tabs = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, Margin = new(12, 10, 12, 10), Spacing = 6 };
    foreach (var (name, glyph) in new[] { ("Settings", "\uE713"), ("Apps", "\uE71D"), ("Info", "\uE946") })
      tabs.Children.Add(Icon(name, glyph, "Screens" + name, () => { tab = name; Run(ReadFactsAsync); }));
    inspector.Children.Add(tabs);
    // A finite content width is essential here: an unbounded star-column row was arranged at
    // 2^31 pixels, putting its real values beyond the inspector even though automation found them.
    AutomationProperties.SetAutomationId(facts, "ScreensFacts");
    var scroll = new ScrollViewer { Content = facts, HorizontalContentAlignment = HorizontalAlignment.Stretch, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled, HorizontalScrollMode = ScrollMode.Disabled };
    Grid.SetRow(scroll, 1); inspector.Children.Add(scroll);
    EffectiveViewportChanged += (_, _) => UpdateActivity();
    Loaded += OnLoaded; Unloaded += OnUnloaded; SizeChanged += (_, _) => { LayoutParts(); FitPictures(); };
    stage.SizeChanged += (_, _) => FitPictures();
    ActualThemeChanged += (_, _) => DrawList();
    DrawCanvas();
  }
  private void OnLoaded(object sender, RoutedEventArgs args)
  {
    if (attached) return; attached = true;
    if (XamlRoot is { } root) {
      activityRoot = root;
      activityWindow = AppWindow.GetFromWindowId(root.ContentIslandEnvironment.AppWindowId);
      activityWindow.Changed += WindowChanged;
      root.Changed += RootChanged;
    }
    for (DependencyObject? node = this; node is not null; node = VisualTreeHelper.GetParent(node))
      if (node is UIElement element) visibilityWatches.Add((element, element.RegisterPropertyChangedCallback(VisibilityProperty, (_, _) => UpdateActivity())));
    controller.RecordingSaved += OnRecordingSaved; controller.Changed += OnChanged; controller.Uses.Changed += OnUses; AndroidDeviceList.Changed += OnChanged;
    frames = DispatcherQueue.CreateTimer(); frames.Interval = TimeSpan.FromMilliseconds(800); frames.Tick += FrameTick;
    // Inventory also includes stopped AVDs, which adb track-devices does not report.
    // Keep the shared inventory refresh, with the same visibility lifetime as frames.
    inventory = DispatcherQueue.CreateTimer(); inventory.Interval = TimeSpan.FromSeconds(30); inventory.Tick += InventoryTick;
    UpdateActivity();
  }
  private void OnUnloaded(object sender, RoutedEventArgs args)
  {
    if (!attached) return; attached = false; active = false;
    if (activityWindow is not null) activityWindow.Changed -= WindowChanged;
    activityWindow = null;
    if (activityRoot is { } root) root.Changed -= RootChanged;
    activityRoot = null;
    foreach (var (element, token) in visibilityWatches) element.UnregisterPropertyChangedCallback(VisibilityProperty, token);
    visibilityWatches.Clear();
    controller.RecordingSaved -= OnRecordingSaved; controller.Changed -= OnChanged; controller.Uses.Changed -= OnUses; AndroidDeviceList.Changed -= OnChanged;
    if (frames is not null) { frames.Stop(); frames.Tick -= FrameTick; frames = null; }
    if (inventory is not null) { inventory.Stop(); inventory.Tick -= InventoryTick; inventory = null; }
    settingsRead = null; settingsDevice = null;
    lifetime?.Cancel(); lifetime?.Dispose(); lifetime = null;
  }
  private void WindowChanged(AppWindow sender, AppWindowChangedEventArgs args) => UpdateActivity();
  private void RootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => UpdateActivity();
  private void UpdateActivity()
  {
    var pageVisible = true;
    for (DependencyObject? node = this; node is not null; node = VisualTreeHelper.GetParent(node))
      if (node is UIElement { Visibility: Visibility.Collapsed }) { pageVisible = false; break; }
    var work = AndroidScreenActivity.CanWork(attached, XamlRoot?.IsHostVisible == true && activityWindow?.IsVisible == true,
      activityWindow?.Presenter is OverlappedPresenter { State: OverlappedPresenterState.Minimized }, pageVisible);
    if (active == work) return;
    active = work;
    lifetime?.Cancel(); lifetime?.Dispose(); lifetime = null;
    if (!work) { frames?.Stop(); inventory?.Stop(); return; }
    lifetime = new(); frames?.Start(); inventory?.Start();
    Run(RefreshAsync); Run(FrameAsync); Run(ReadFactsAsync);
  }
  private void FrameTick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args)
  {
    Run(FrameAsync);
    if (!grid && tab == "Settings" && inspector.Visibility == Visibility.Visible && Selected is { Running: true } device &&
      settingsDevice == device.Id && settingsRead is { Pending: true } read)
      Run(ct => RefreshSettingsAsync(device.Id, read, ct));
  }
  private void InventoryTick(Microsoft.UI.Dispatching.DispatcherQueueTimer sender, object args) => Run(RefreshAsync);
  private void OnRecordingSaved(string id, string path) => DispatcherQueue.TryEnqueue(() => { if (attached) Saved(path); });
  private void OnChanged() => DispatcherQueue.TryEnqueue(() => { if (active) SyncDevices(); });
  private void OnUses() => DispatcherQueue.TryEnqueue(() => { if (active) { DrawList(); DrawUse(); } });
  private void Run(Func<CancellationToken, Task> action) => _ = GuardAsync(action);
  private async Task GuardAsync(Func<CancellationToken, Task> action)
  {
    if (!active || lifetime is not { } life || life.IsCancellationRequested) return;
    try { await action(life.Token); }
    catch (OperationCanceledException) when (life.IsCancellationRequested) { }
    catch (Exception error) when (error is not OutOfMemoryException) { if (attached) { frameNoticeDevice = null; notice.Severity = InfoBarSeverity.Error; notice.ActionButton = null; notice.Message = error is PhoneRefusal ? error.Message : "This Android action could not finish. Try again."; notice.IsOpen = true; UiRecovery.Log("Android Screens", error); } }
  }
  private async Task RefreshAsync(CancellationToken ct)
  {
    if (!active || reading) return; reading = true;
    InventoryReads++;
    try { await controller.RefreshAsync(ct); ct.ThrowIfCancellationRequested(); Ready = true; SyncDevices(); }
    finally { reading = false; if (ct.IsCancellationRequested && active) Run(RefreshAsync); }
  }
  private void SyncDevices()
  {
    var previous = selected; selected = AndroidScreenRules.Selected(controller.Devices, selected);
    if (controller.Devices.Count(d => d.Running) < 2) grid = false;
    DrawList();
    var state = string.Join("|", controller.Devices.Select(d => d.Id + d.State + controller.Recording(d.Id) + controller.PendingRecording(d.Id)));
    if (previous != selected || drawn != state || shown.Count == 0) { drawn = state; DrawCanvas(); Run(ReadFactsAsync); }
    if (selected is { } id && controller.LastRecordingError(id) is { } error && recordingNotice != id + error) {
      recordingNotice = id + error; frameNoticeDevice = null;
      notice.Severity = InfoBarSeverity.Error; notice.ActionButton = null; notice.Message = error; notice.IsOpen = true;
    }
    if (selected is { } clean && controller.LastRecordingError(clean) is null) recordingNotice = null;
    LayoutParts();
  }
  private AndroidScreenDevice? Selected => controller.Devices.FirstOrDefault(d => d.Id == selected);
  private void Choose(string id) { selected = id; grid = false; zoom = 1; actualSize = false; DrawList(); DrawCanvas(); Run(ReadFactsAsync); }
  private void DrawList()
  {
    if (syncing) return; syncing = true;
    try {
      devices.Items.Clear();
      foreach (var device in AndroidScreenRules.List(AndroidDeviceList.Snapshot(), filter, search.Text)) {
        var row = new Grid { ColumnSpacing = 9, MinHeight = 46, Padding = new(3, 4, 3, 4) };
        row.ColumnDefinitions.Add(new() { Width = new(30) }); row.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); row.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        row.Children.Add(new FontIcon { Glyph = "\uE8EA", FontSize = 22, Foreground = new SolidColorBrush(device.Running ? Colors.CornflowerBlue : Colors.Gray) });
        var words = new StackPanel { Spacing = 1, VerticalAlignment = VerticalAlignment.Center };
        words.Children.Add(DeviceName(device.Name, 13, true));
        var use = controller.Uses.Current(device.Id, DateTimeOffset.UtcNow);
        var detail = Label(use is null ? device.Subtitle : use.Name + " · " + use.Action, 11); detail.Opacity = .65;
        if (use is not null) { detail.Inlines.Clear(); detail.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = "● ", Foreground = new SolidColorBrush(Colors.CornflowerBlue) }); detail.Inlines.Add(new Microsoft.UI.Xaml.Documents.Run { Text = use.Name + " · " + use.Action }); }
        words.Children.Add(detail); Grid.SetColumn(words, 1); row.Children.Add(words);
        var version = Label(device.Runtime.Replace("Android ", "", StringComparison.Ordinal), 11); version.Opacity = .6; version.VerticalAlignment = VerticalAlignment.Center; Grid.SetColumn(version, 2); row.Children.Add(version);
        var item = new ListViewItem { Content = row, Tag = device.Id, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new(6, 0, 6, 0), IsSelected = device.Id == selected && !grid };
        AutomationProperties.SetName(item, device.Name + ", " + device.Subtitle); AutomationProperties.SetAutomationId(item, "ScreenDevice-" + device.Id);
        item.ContextFlyout = DeviceMenu(device); devices.Items.Add(item);
      }
      var buttons = ((StackPanel)listHead.Children[0]).Children;
      buttons[1].Visibility = controller.Devices.Select(d => d.Kind).Distinct().Count() > 1 ? Visibility.Visible : Visibility.Collapsed;
      buttons[2].Visibility = controller.Devices.Count(d => d.Running) >= 2 ? Visibility.Visible : Visibility.Collapsed;
    } finally { syncing = false; }
  }
  private void ShowFilters()
  {
    var menu = DeckMenu.CreateFor(this);
    foreach (var value in Enum.GetValues<AndroidScreenFilter>()) { var item = new ToggleMenuFlyoutItem { Text = value.ToString(), IsChecked = filter == value }; item.Click += (_, _) => { filter = value; DrawList(); }; menu.Items.Add(item); }
    menu.ShowAt((FrameworkElement)((StackPanel)listHead.Children[0]).Children[1]);
  }
  private MenuFlyout DeviceMenu(AndroidScreenDevice device)
  {
    var menu = DeckMenu.CreateFor(this);
    if (device.CanStart || device.CanStop) { var item = new MenuFlyoutItem { Text = device.CanStart ? "Start" : "Shut down" }; item.Click += (_, _) => Run(ct => PowerAsync(device, ct)); menu.Items.Add(item); }
    var copy = new MenuFlyoutItem { Text = "Copy device ID" }; copy.Click += (_, _) => Copy(device.Id); menu.Items.Add(copy); return menu;
  }
  private async Task PowerAsync(AndroidScreenDevice device, CancellationToken ct)
  {
    if (busy) return; busy = true; DrawCanvas(); status.Text = device.CanStart ? "Starting…" : "Shutting down…";
    try { var ready = await controller.PowerAsync(device, ct); selected = ready.Id; await RefreshAsync(ct); }
    finally { busy = false; DrawCanvas(); }
  }
  private void LayoutParts()
  {
    var parts = AndroidScreenRules.Parts(ActualWidth, inspectorWanted && Selected is not null && !grid);
    if (header.Children.FirstOrDefault() is StackPanel heading && heading.Children.FirstOrDefault() is Button choose) choose.Visibility = parts.List ? Visibility.Collapsed : Visibility.Visible;
    ColumnDefinitions[0].Width = new(parts.List ? 240 : 0); listPane.Visibility = parts.List ? Visibility.Visible : Visibility.Collapsed;
    ColumnDefinitions[2].Width = new(parts.Inspector ? 260 : 0); inspector.Visibility = parts.Inspector ? Visibility.Visible : Visibility.Collapsed;
  }
  private void DrawCanvas()
  {
    if (status.Parent is Panel statusParent) statusParent.Children.Remove(status);
    if (loading.Parent is Panel loadingParent) loadingParent.Children.Remove(loading);
    header.Children.Clear(); header.ColumnDefinitions.Clear(); header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
    footer.Children.Clear(); stage.Children.Clear(); stage.RowDefinitions.Clear(); stage.ColumnDefinitions.Clear(); shown.Clear();
    var name = new Grid { ColumnSpacing = 8, VerticalAlignment = VerticalAlignment.Center };
    name.ColumnDefinitions.Add(new() { Width = GridLength.Auto }); name.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
    name.Children.Add(Icon("Devices", "\uE8A0", "ScreensChooseDevice", () => {
      var menu = DeckMenu.CreateFor(this); foreach (var d in controller.Devices) { var item = new MenuFlyoutItem { Text = d.Name + " · " + d.Subtitle }; item.Click += (_, _) => Choose(d.Id); menu.Items.Add(item); }
      menu.ShowAt((FrameworkElement)name.Children[0]);
    }));
    var title = new StackPanel { VerticalAlignment = VerticalAlignment.Center, MaxWidth = 180 }; title.Children.Add(DeviceName(grid ? "All running" : Selected?.Name ?? "", 14, true));
    if (Selected is { Runtime.Length: > 0 } deviceTitle && !grid) { var system = Label(deviceTitle.Runtime, 12); system.Opacity = .6; title.Children.Add(system); }
    Grid.SetColumn(title, 1); name.Children.Add(title); header.Children.Add(name);
    var tools = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center }; Grid.SetColumn(tools, 1); header.Children.Add(tools);
    if (Selected is { } device && !grid) {
      if (device.Running) {
        tools.Children.Add(Capsule(Icon("Zoom out", "\uE71F", "ScreensZoomOut", () => { zoom = Math.Max(.25, zoom / 1.2); actualSize = false; FitPictures(); }), Icon("Fit", "\uE9A6", "ScreensFit", () => { zoom = 1; actualSize = false; FitPictures(); }), Icon("Actual size", "\uE9A9", "ScreensActualSize", () => { actualSize = true; FitPictures(); }), Icon("Zoom in", "\uE8A3", "ScreensZoomIn", () => { zoom = Math.Min(3, zoom * 1.2); actualSize = false; FitPictures(); })));
      }
      var more = Icon("Device actions", "\uE712", "ScreensDeviceMenu", () => { }); more.Flyout = DeviceMenu(device); tools.Children.Add(more);
      tools.Children.Add(Icon("Show or hide inspector", "\uE70F", "ScreensInspector", () => { inspectorWanted = !inspectorWanted; saveInspector(inspectorWanted); LayoutParts(); }));
      if (device.Running) {
        var scroller = new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, HorizontalScrollMode = ScrollMode.Enabled, VerticalScrollMode = ScrollMode.Enabled };
        scroller.Content = Phone(device); stage.Children.Add(scroller);
        var record = Icon(controller.PendingRecording(device.Id) ? controller.Recording(device.Id) ? "Stop recording" : "Save recording" : "Record", "\uE7C8", "ScreensRecord", () => Run(async ct => { var start = !controller.PendingRecording(device.Id); var path = await controller.RecordAsync(device.Id, start, ct); if (path is not null) Saved(path); DrawCanvas(); }));
        if (controller.Recording(device.Id)) record.Foreground = new SolidColorBrush(Colors.IndianRed);
        footer.Children.Add(Capsule(Icon("Home", "\uE80F", "ScreensHome", () => Input(new ScreenInput.HardwareButton("home"))), Icon("Back", "\uE72B", "ScreensBack", () => Input(new ScreenInput.HardwareButton("back"))), Icon("Save picture", "\uE722", "ScreensPicture", () => Run(async ct => Saved(await controller.PictureAsync(device.Id, ct)))), record));
        footer.Children.Add(Capsule(Icon("Rotate", "\uE7AD", "ScreensRotate", () => Input(new ScreenInput.Rotate()))));
        Run(FrameAsync);
      } else {
        var off = EmptyPhone(device);
        if (device.CanStart) { var start = new Button { Content = busy ? "Starting…" : "Start", HorizontalAlignment = HorizontalAlignment.Center, IsEnabled = !busy, CornerRadius = new(18), Margin = new(0, 18, 0, 0) }; AutomationProperties.SetAutomationId(start, "ScreensStart"); start.Click += (_, _) => Run(ct => PowerAsync(device, ct)); off.Children.Add(start); }
        stage.Children.Add(off);
      }
    } else if (grid && controller.Devices.Count(d => d.Running) >= 2) {
      var tiles = new Grid { ColumnSpacing = 20, RowSpacing = 16 };
      tiles.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); tiles.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
      var running = controller.Devices.Where(d => d.Running).ToArray();
      for (var index = 0; index < running.Length; index++) {
        if (index % 2 == 0) tiles.RowDefinitions.Add(new() { Height = new(400) });
        var d = running[index]; var tile = new Grid(); tile.RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) }); tile.RowDefinitions.Add(new() { Height = GridLength.Auto }); tile.Children.Add(Phone(d));
        var open = new Button { Content = d.Name, HorizontalAlignment = HorizontalAlignment.Center, Margin = new(0, 8, 0, 0) }; open.Click += (_, _) => Choose(d.Id); Grid.SetRow(open, 1); tile.Children.Add(open); Grid.SetRow(tile, index / 2); Grid.SetColumn(tile, index % 2); tiles.Children.Add(tile);
      }
      stage.Children.Add(new ScrollViewer { Content = tiles, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled }); Run(FrameAsync);
    } else {
      var empty = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Spacing = 10, MaxWidth = 300 };
      empty.Children.Add(new FontIcon { Glyph = "\uE8EA", FontSize = 50, Opacity = .35 });
      empty.Children.Add(Ready ? Label("No Android devices", 18, true) : loading);
      status.Text = Ready ? "Connect an Android phone with USB debugging, or add an emulator in Android Studio." : "Reading devices…";
      status.TextWrapping = TextWrapping.Wrap; status.MaxWidth = 280; empty.Children.Add(status); stage.Children.Add(empty);
    }
    LayoutParts(); DrawUse();
  }
  private StackPanel EmptyPhone(AndroidScreenDevice device)
  {
    var box = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, MaxWidth = 260 };
    box.Children.Add(new Border { Width = 168, Height = 330, CornerRadius = new(22), BorderThickness = new(2), BorderBrush = new SolidColorBrush(Colors.Gray), Opacity = .3, Child = new FontIcon { Glyph = "\uE8EA", FontSize = 38 } });
    var title = DeviceName(device.Name, 16, true); title.TextAlignment = TextAlignment.Center; title.Margin = new(0, 18, 0, 0); box.Children.Add(title);
    status.Text = device.Subtitle; box.Children.Add(status); return box;
  }
  private Border Phone(AndroidScreenDevice device)
  {
    var picture = new Image { Stretch = Stretch.Uniform, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, Width = 206, Height = 458, Tag = device.Id };
    AutomationProperties.SetName(picture, device.Name + " screen"); AutomationProperties.SetAutomationId(picture, "ScreensPicture-" + device.Id);
    if (pictures.TryGetValue(device.Id, out var old)) picture.Source = old;
    shown[device.Id] = picture;
    var surface = new Grid(); surface.Children.Add(picture);
    if (picture.Source is null) surface.Children.Add(new TextBlock { Text = "Connecting…", Foreground = new SolidColorBrush(Colors.LightGray), VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center });
    Windows.Foundation.Point? down = null; DateTimeOffset pressed = default;
    picture.PointerPressed += (_, args) => { if (grid) { Choose(device.Id); return; } down = args.GetCurrentPoint(picture).Position; pressed = DateTimeOffset.UtcNow; picture.CapturePointer(args.Pointer); args.Handled = true; };
    picture.PointerReleased += (_, args) => {
      if (down is not { } start || picture.ActualWidth <= 0 || picture.ActualHeight <= 0) return;
      var end = args.GetCurrentPoint(picture).Position; down = null; picture.ReleasePointerCapture(args.Pointer);
      double X(double value) => Math.Clamp(value / picture.ActualWidth, 0, 1); double Y(double value) => Math.Clamp(value / picture.ActualHeight, 0, 1);
      var elapsed = Math.Clamp((DateTimeOffset.UtcNow - pressed).TotalMilliseconds, 50, 5000);
      if (Math.Abs(start.X - end.X) + Math.Abs(start.Y - end.Y) > 10) Input(new ScreenInput.Swipe(X(start.X), Y(start.Y), X(end.X), Y(end.Y), elapsed));
      else Input(new ScreenInput.Tap(X(end.X), Y(end.Y), elapsed >= 450 ? elapsed : null)); args.Handled = true;
    };
    picture.PointerCaptureLost += (_, _) => down = null;
    return new Border { Child = surface, Background = new SolidColorBrush(Colors.Black), CornerRadius = new(20), BorderBrush = new SolidColorBrush(Colors.DimGray), BorderThickness = new(3), Padding = new(2), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
  }
  private void Input(ScreenInput input) => Run(async ct => { if (Selected is not { Running: true } d) return; if (input is ScreenInput.Tap or ScreenInput.Swipe && !sizes.ContainsKey(d.Id)) throw new PhoneRefusal("unavailable", "Wait for the device picture."); var size = sizes.GetValueOrDefault(d.Id, (1, 1)); await controller.Bridge.InputAsync(d.Id, input, size.Item1, size.Item2, ct); await FrameAsync(ct); });
  private async Task FrameAsync(CancellationToken ct)
  {
    if (!active || framing || shown.Count == 0) return; framing = true;
    try {
      foreach (var (id, picture) in shown.ToArray()) {
        if (!controller.Devices.Any(d => d.Id == id && d.Running)) continue;
        if (grid) { var top = picture.TransformToVisual(stage).TransformPoint(new()).Y; if (top > stage.ActualHeight || top + picture.ActualHeight < 0) continue; }
        try {
          ct.ThrowIfCancellationRequested(); PictureReads++;
        var png = Environment.GetEnvironmentVariable("TD_ANDROID_SCREENS_W31_PROOF") == "1" && ScreenshotForProof is { } proof
          ? await proof(ct) : await controller.Bridge.ScreenshotAsync(id, ct); ct.ThrowIfCancellationRequested();
        using var stream = new InMemoryRandomAccessStream(); using (var writer = new DataWriter(stream.GetOutputStreamAt(0))) { writer.WriteBytes(png); await writer.StoreAsync(); }
        var bitmap = new BitmapImage(); await bitmap.SetSourceAsync(stream); ct.ThrowIfCancellationRequested();
        pictures[id] = bitmap; sizes[id] = (bitmap.PixelWidth, bitmap.PixelHeight);
        if (shown.TryGetValue(id, out var current) && ReferenceEquals(current, picture)) { picture.Source = bitmap; if (picture.Parent is Grid surface) foreach (var text in surface.Children.OfType<TextBlock>().ToArray()) surface.Children.Remove(text); }
          if (frameFailures.Recovered(id) && frameNoticeDevice == id) { notice.IsOpen = false; frameNoticeDevice = null; }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception error) when (error is not OutOfMemoryException) {
          if (frameFailures.Failed(id)) {
            frameNoticeDevice = id; ErrorShows++;
            notice.Severity = InfoBarSeverity.Error; notice.ActionButton = null;
            notice.Message = error is PhoneRefusal ? error.Message : "This Android picture could not be read. The page will retry.";
            notice.IsOpen = true; UiRecovery.Log("Android Screens picture", error);
          }
        }
      }
      FitPictures(); DrawUse();
    } finally { framing = false; if (ct.IsCancellationRequested && active) Run(FrameAsync); }
  }
  private void FitPictures()
  {
    foreach (var (id, picture) in shown) {
      var size = sizes.GetValueOrDefault(id, (412, 915)); var h = Math.Max(80, grid ? 340 : stage.ActualHeight - 16); var w = Math.Max(80, grid ? stage.ActualWidth / 2 - 36 : stage.ActualWidth - 24);
      var scale = Math.Min(w / size.Item1, h / size.Item2); if (!grid) scale = actualSize ? 1 / (XamlRoot?.RasterizationScale ?? 1) : scale * zoom;
      picture.Width = Math.Max(1, size.Item1 * scale); picture.Height = Math.Max(1, size.Item2 * scale);
    }
  }
  private void DrawUse()
  {
    foreach (var (id, picture) in shown) {
      if (picture.Parent is not Grid surface) continue;
      foreach (var mark in surface.Children.OfType<Microsoft.UI.Xaml.Shapes.Ellipse>().ToArray()) surface.Children.Remove(mark);
      if (controller.Uses.Current(id, DateTimeOffset.UtcNow) is not { X: { } x, Y: { } y } use || DateTimeOffset.UtcNow - use.At > TimeSpan.FromSeconds(2)) continue;
      var ring = new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 24, Height = 24, StrokeThickness = 2, Stroke = new SolidColorBrush(Colors.CornflowerBlue), Fill = new SolidColorBrush(Windows.UI.Color.FromArgb(50, 100, 149, 237)), HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Top, IsHitTestVisible = false, Margin = new(Math.Max(0, picture.ActualWidth * x - 12), Math.Max(0, picture.ActualHeight * y - 12), 0, 0) };
      surface.Children.Add(ring);
    }
  }
  private void Saved(string path) { frameNoticeDevice = null; notice.Severity = InfoBarSeverity.Success; notice.Message = "Saved " + Path.GetFileName(path); notice.IsOpen = true; notice.ActionButton = new Button { Content = "Open folder" }; ((Button)notice.ActionButton).Click += async (_, _) => await Windows.System.Launcher.LaunchFolderPathAsync(Path.GetDirectoryName(path) ?? ""); }
  private static void Copy(string value) { var content = new DataPackage(); content.SetText(value); Clipboard.SetContent(content); }
  private static TextBlock Label(string value, double size = 13, bool bold = false) => new() { Text = value, FontSize = size, FontWeight = bold ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal, TextTrimming = TextTrimming.CharacterEllipsis, MaxLines = 1 };
  private TextBlock DeviceName(string value, double size, bool bold)
  {
    var label = Label(value, size, bold); label.TextTrimming = TextTrimming.None;
    ToolTipService.SetToolTip(label, value); AutomationProperties.SetName(label, value);
    void Fit()
    {
      var available = label.Parent is FrameworkElement parent ? parent.ActualWidth : label.ActualWidth;
      if (available <= 0) return;
      var probe = new TextBlock { FontSize = label.FontSize, FontFamily = label.FontFamily, FontWeight = label.FontWeight, FontStyle = label.FontStyle, FontStretch = label.FontStretch, CharacterSpacing = label.CharacterSpacing, FlowDirection = label.FlowDirection };
      double Measure(string text) { probe.Text = text; probe.Measure(new(double.PositiveInfinity, double.PositiveInfinity)); return probe.DesiredSize.Width; }
      var shown = ScreenDeviceName.Fit(value, available, Measure, controller.Devices.Select(d => d.Name).ToArray());
      if (label.Text != shown) label.Text = shown;
    }
    label.SizeChanged += (_, _) => Fit(); label.Loaded += (_, _) => Fit();
    return label;
  }
  private static Button Icon(string name, string glyph, string id, Action action)
  {
    var button = new Button { Content = new FontIcon { Glyph = glyph, FontSize = 14 }, Width = 34, Height = 32, MinWidth = 32, Padding = new(0), CornerRadius = new(16), Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new(0) };
    AutomationProperties.SetName(button, name); AutomationProperties.SetAutomationId(button, id); ToolTipService.SetToolTip(button, name); button.Click += (_, _) => action(); return button;
  }
  private static Border Capsule(params UIElement[] controls) { var row = new StackPanel { Orientation = Orientation.Horizontal, Padding = new(3, 1, 3, 1) }; foreach (var c in controls) row.Children.Add(c); var box = new Border { Child = row, CornerRadius = new(18), BorderThickness = new(1) }; box.SetResourceReference(Border.BorderBrushProperty, "DeckDividerBrush"); box.SetResourceReference(Border.BackgroundProperty, "DeckCardBrush"); return box; }
  private async Task ReadFactsAsync(CancellationToken ct)
  {
    settingsRead = null; settingsDevice = null;
    var device = Selected; facts.Children.Clear();
    if (device is null || grid) return;
    facts.Children.Add(new ProgressRing { IsActive = true, Width = 24, Height = 24, Margin = new(0, 16, 0, 0) });
    if (!device.Running) { facts.Children.Clear(); AddInfo("Name", device.Name); AddInfo("Device ID", device.Id, true); return; }
    var requested = tab;
    bool Current() => selected == device.Id && tab == requested && !ct.IsCancellationRequested;
    try {
    if (requested == "Settings") {
      var read = new AndroidScreenSettingsRead(); settingsRead = read; settingsDevice = device.Id;
      DrawSettings(device.Id, null);
      await RefreshSettingsAsync(device.Id, read, ct);
    } else if (requested == "Apps") {
      var apps = await controller.Bridge.AppsAsync(device.Id, ct); if (!Current()) return; facts.Children.Clear();
      var install = Icon("Install APK", "\uE710", "ScreensInstallApp", () => Run(async token => {
        var picker = new Windows.Storage.Pickers.FileOpenPicker(); picker.FileTypeFilter.Add(".apk");
        var window = AppWindowForPicker;
        if (window is null) throw new InvalidOperationException("The page has no window for the file picker.");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(window));
        var file = await picker.PickSingleFileAsync(); if (file is null) return;
        await controller.Bridge.AppAsync(device.Id, null, file.Path, false, false, false, null, token); await ReadFactsAsync(token);
      })); facts.Children.Add(install);
      foreach (var app in apps) {
        var words = new StackPanel { Spacing = 2 }; var id = Label(app.Id, 12); ToolTipService.SetToolTip(id, app.Id); words.Children.Add(id);
        if (app.Version is { } version) { var code = Label("Version code " + version, 11); code.Opacity = .6; words.Children.Add(code); }
        var row = new Button { Content = words, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, Padding = new(10), CornerRadius = new(10) };
        AutomationProperties.SetName(row, app.Id);
        var menu = DeckMenu.CreateFor(this); var open = new MenuFlyoutItem { Text = "Open" }; open.Click += (_, _) => Run(token => controller.Bridge.AppAsync(device.Id, app.Id, null, false, false, false, null, token).AsTask()); menu.Items.Add(open);
        var remove = new MenuFlyoutItem { Text = "Remove" }; remove.Click += (_, _) => Run(async token => { var confirm = new ContentDialog { Title = "Remove app?", Content = app.Id, PrimaryButtonText = "Remove", CloseButtonText = "Cancel", XamlRoot = XamlRoot }; if (await confirm.ShowAsync() != ContentDialogResult.Primary) return; await controller.Bridge.AppAsync(device.Id, app.Id, null, true, false, false, null, token); await ReadFactsAsync(token); }); menu.Items.Add(remove);
        row.Flyout = menu; facts.Children.Add(row);
      }
      if (apps.Count == 0) facts.Children.Add(Label("No added apps", 13));
    } else {
      var info = await controller.Bridge.InfoAsync(device.Id, ct); if (!Current()) return; facts.Children.Clear();
      AddInfo("Name", device.Name); AddInfo("Model", info.Model); AddInfo("System", string.IsNullOrWhiteSpace(info.System) ? null : "Android " + info.System); AddInfo("Screen", info.Screen); AddInfo("Language", info.Language); AddInfo("Device ID", device.Id, true);
    }
    } catch { if (Current()) facts.Children.Clear(); throw; }
  }
  private async Task RefreshSettingsAsync(string id, AndroidScreenSettingsRead read, CancellationToken ct)
  {
    var changed = await read.RefreshAsync(token => controller.Bridge.SettingsAsync(id, token), ct);
    if (changed && ReferenceEquals(settingsRead, read) && selected == id && tab == "Settings" && !grid && !ct.IsCancellationRequested)
      DrawSettings(id, read.Value);
  }
  private void DrawSettings(string id, AndroidScreenSettings? settings)
  {
    facts.Children.Clear();
    if (settings?.Appearance is { } appearance) {
      var choice = new Button { HorizontalAlignment = HorizontalAlignment.Right, MinWidth = 112, Content = appearance == "light" ? "Light" : appearance == "dark" ? "Dark" : "Automatic" };
      AutomationProperties.SetName(choice, "Device appearance"); AutomationProperties.SetAutomationId(choice, "ScreensAppearance");
      var menu = DeckMenu.CreateFor(this);
      foreach (var (label, value) in new[] { ("Light", "light"), ("Dark", "dark"), ("Automatic", "auto") }) {
        var item = new ToggleMenuFlyoutItem { Text = label, IsChecked = value == appearance };
        item.Click += (_, _) => Run(async token => { choice.IsEnabled = false; try { await controller.Bridge.SetAsync(id, value, null, token); } finally { choice.IsEnabled = true; await ReadFactsAsync(token); } });
        menu.Items.Add(item);
      }
      choice.Flyout = menu; AddRow("Appearance", choice);
    }
    else AddInfo("Appearance", "Reading…");
    if (settings?.TextSize is { } size) {
      var slider = new Slider { Minimum = .5, Maximum = 3, StepFrequency = .05, Value = size, Width = 130, HorizontalAlignment = HorizontalAlignment.Right };
      AutomationProperties.SetName(slider, "Device text size"); AutomationProperties.SetAutomationId(slider, "ScreensTextSize");
      var set = Icon("Apply text size", "\uE73E", "ScreensApplyTextSize", () => Run(async token => { await controller.Bridge.SetAsync(id, null, slider.Value, token); await ReadFactsAsync(token); }));
      var value = new StackPanel { Spacing = 2 }; value.Children.Add(slider); value.Children.Add(set); AddRow("Text size", value);
    }
    else AddInfo("Text size", "Reading…");
  }
  internal Window? AppWindowForPicker { get; set; }
  private void AddInfo(string title, string? text, bool copy = false)
  {
    if (string.IsNullOrWhiteSpace(text)) return;
    var value = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, TextAlignment = TextAlignment.Right, IsTextSelectionEnabled = true, Opacity = .65 };
    if (copy) { var button = new Button { Content = value, Padding = new(3) }; AutomationProperties.SetName(button, "Copy device ID"); button.Click += (_, _) => Copy(text); AddRow(title, button); }
    else AddRow(title, value);
  }
  private void AddRow(string title, FrameworkElement value)
  {
    var row = new Grid { ColumnSpacing = 12, Padding = new(10), MinHeight = 44 }; row.ColumnDefinitions.Add(new() { Width = GridLength.Auto }); row.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); row.Children.Add(new TextBlock { Text = title, VerticalAlignment = VerticalAlignment.Center }); Grid.SetColumn(value, 1); row.Children.Add(value);
    var group = new Border { Width = 236, Child = row, CornerRadius = new(10) }; group.SetResourceReference(Border.BackgroundProperty, "DeckCardBrush"); facts.Children.Add(group);
  }
}
