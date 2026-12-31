using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Windowing;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;

namespace TerminalDeck.App.Shell;

internal sealed partial class WorkspaceSurface : Grid
{
  public Func<WorkspaceTab, TerminalDeck.App.Views.BrowserShellIdentity?>? BrowserIdentity { get; set; }
  public Func<WorkspaceTab, UIElement?>? ProjectIdentity { get; set; }
  public Func<WorkspaceTab, string?>? AccountBadge { get; set; }
  public Func<WorkspaceTab, FrameworkElement>? UsageReport { get; set; }
  // The header's usage meter (context strip + plan ring, hover cards), first in the controls as on the Mac.
  public Func<WorkspaceTab, FrameworkElement?>? UsageMeter { get; set; }
  public Func<WorkspaceTab, FrameworkElement?>? TerminalControls { get; set; }
  public Func<WorkspaceTab, FrameworkElement?>? DeploymentStrip { get; set; }
  public Action<WorkspaceTab>? OpenDevice { get; set; }
  public Func<bool>? IsModalOpen { get; set; }
  public Action<string>? DragOutside { get; set; }
  public Action<string, string>? MergeDrop { get; set; }
  public Action? BeginManualSplit { get; set; }
  public Func<WorkspaceTab, MenuFlyout>? SessionMenu { get; set; }
  public Func<WorkspaceTab, string, Task>? SaveTitle { get; set; }
  // Runs a tab switch as one change, so the host renders the window once at the end.
  public Action<Action>? Batch { get; set; }
  private readonly WorkspaceState state;
  private readonly Func<WorkspaceTab, FrameworkElement> view;
  private readonly Action<string, string> focus;
  private readonly Func<string, Task> close;
  private readonly Func<string, Task> rename;
  private readonly Action<string> pop;
  private readonly Action<string> dock;
  private readonly Action<string> dockOwner;
  private readonly Func<string, string, Task> create;
  private readonly Func<WorkspaceTab, string> accountLabel;
  private readonly Func<WorkspaceTab, string> folder;
  private readonly Func<WorkspaceTab, TerminalDeck.App.ViewModels.SessionDraft?> session;
  private readonly Func<WorkspaceTab, FrameworkElement, Task> account;
  private readonly Func<WorkspaceTab, Task> stop;
  private Dictionary<string, Button> accountButtons = [];
  private readonly Action<string> notice;
  private string owner = "";
  private string? headerActive;
  public string Host { get; }
  public Grid Header { get; } = new() { Height = 40, ColumnSpacing = 2, Margin = new(16, 0, 0, 0) };
  private readonly Grid stripHost = new() { MinWidth = 0 };
  private StackPanel actions = null!;
  private readonly Button previousTabs;
  private readonly Button nextTabs;
  private readonly Grid strip = new() { ColumnSpacing = 4, MinWidth = 0 };
  private readonly ScrollViewer stripViewport = new() { HorizontalAlignment = HorizontalAlignment.Left, HorizontalScrollMode = ScrollMode.Enabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, MinWidth = 0, ZoomMode = ZoomMode.Disabled };
  private readonly Grid body = new();
  private Dictionary<string, Border> paneFrames = [];
  // Like browser tabs, rendered panes stay in `body` (hidden) while another tab
  // shows. Switching back only changes visibility, so terminals and pages are
  // not pulled out of their panes and redrawn on every switch. One set is kept
  // per owner and set of tabs shown (an owner's single tabs, or a split); it is
  // rebuilt when that pane tree changes shape or ratio, and all are dropped when
  // the tabs themselves change (Render, ReleaseViews).
  private sealed record PaneSet(string Key, FrameworkElement Tree, Dictionary<string, Border> Frames, Dictionary<string, Button> Accounts,
    List<(ContentControl Holder, string Tab)> Holders, List<(ContentControl Holder, FrameworkElement View)> Meters);
  private readonly Dictionary<string, PaneSet> paneSets = [];
  private List<(ContentControl Holder, string Tab)> holders = [];
  private List<(ContentControl Holder, FrameworkElement View)> meters = [];
  private XamlRoot? activityRoot;
  private AppWindow? activityWindow;
  // Which holder shows each view; a view moves only when another set needs it.
  private readonly Dictionary<UIElement, ContentControl> viewHolders = [];
  private readonly Dictionary<string, Grid> tabFrames = [];
  private readonly Dictionary<string, Button> tabButtons = [];
  private readonly Dictionary<string, TextBlock> tabTitles = [];
  // Restyles a tab chip for the current selection without rebuilding it.
  private readonly Dictionary<string, Action> chipStyles = [];
  public WorkspaceSurface(WorkspaceState state, string host, Func<WorkspaceTab, FrameworkElement> view,
    Action<string, string> focus, Func<string, Task> close, Func<string, Task> rename,
    Action<string> pop, Action<string> dock, Action<string> dockOwner, Func<string, string, Task> create, Func<WorkspaceTab, string> accountLabel, Func<WorkspaceTab, string> folder, Func<WorkspaceTab, TerminalDeck.App.ViewModels.SessionDraft?> session, Func<WorkspaceTab, FrameworkElement, Task> account, Func<WorkspaceTab, Task> stop, Action<string> notice)
  {
    this.state = state; Host = host; this.view = view; this.focus = focus; this.close = close;
    this.rename = rename; this.pop = pop; this.dock = dock; this.dockOwner = dockOwner; this.create = create; this.accountLabel = accountLabel; this.folder = folder; this.session = session; this.account = account; this.stop = stop; this.notice = notice;
    body.Margin = new(0);
    Children.Add(body);
    Loaded += (_, _) =>
    {
      activityRoot = XamlRoot;
      if (activityRoot is not null)
      {
        activityRoot.Changed += ActivityRootChanged;
        activityWindow = AppWindow.GetFromWindowId(activityRoot.ContentIslandEnvironment.AppWindowId);
        if (activityWindow is not null) activityWindow.Changed += ActivityWindowChanged;
      }
      UpdatePaneActivity();
    };
    Unloaded += (_, _) =>
    {
      if (activityRoot is not null) activityRoot.Changed -= ActivityRootChanged;
      if (activityWindow is not null) activityWindow.Changed -= ActivityWindowChanged;
      activityRoot = null; activityWindow = null;
      UpdatePaneActivity();
    };
    // Like Chrome: the new-tab buttons sit right after the last tab and move with
    // the tabs; when the strip is full they stay visible at its end.
    Header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
    stripHost.HorizontalAlignment = HorizontalAlignment.Stretch;
    stripHost.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
    stripHost.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star), MinWidth = 0 });
    stripHost.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
    stripHost.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
    previousTabs = IconButton("Scroll tabs left", "\uE76B", () => ScrollTabs(-1));
    nextTabs = IconButton("Scroll tabs right", "\uE76C", () => ScrollTabs(1));
    previousTabs.Width = nextTabs.Width = WorkspaceTabSizing.ArrowWidth;
    previousTabs.MinWidth = nextTabs.MinWidth = 0;
    previousTabs.Visibility = nextTabs.Visibility = Visibility.Collapsed;
    SetColumn(stripViewport, 1); SetColumn(nextTabs, 2);
    stripHost.Children.Add(previousTabs); stripHost.Children.Add(stripViewport); stripHost.Children.Add(nextTabs);
    stripViewport.Content = strip; Header.Children.Add(stripHost);
    Header.SizeChanged += (_, _) => FitTabs();
    // Retained chips need their selection ink reapplied after inherited theme events settle.
    Header.ActualThemeChanged += (_, _) => DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, UpdateFocus);
    stripViewport.ViewChanged += (_, _) => UpdateScrollButtons();
    stripViewport.PointerWheelChanged += (_, args) =>
    {
      if (stripViewport.ScrollableWidth <= 0) return;
      var point = args.GetCurrentPoint(stripViewport);
      stripViewport.ChangeView(stripViewport.HorizontalOffset + (point.Properties.IsHorizontalMouseWheel ? 1 : -1) * point.Properties.MouseWheelDelta, null, null);
      args.Handled = true;
    };
    Header.SizeChanged += (_, _) => Header.Clip = new RectangleGeometry { Rect = new(0, 0, Header.ActualWidth, Header.ActualHeight) };
    actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center, Margin = new(4, 0, 0, 0) };
    var add = IconButton("New browser tab", "\uE710", () => Guard(() => create(state.CreationOwner(owner, Host), "browser")));
    add.Width = add.Height = add.MinWidth = add.MinHeight = 26; add.CornerRadius = new(13);
    var newMenu = TerminalDeck.App.Views.DeckMenu.CreateFor(Header);
    Add(newMenu, "New browser tab", () => Guard(() => create(state.CreationOwner(owner, Host), "browser")));
    Add(newMenu, "New terminal tab", () => Guard(() => create(state.CreationOwner(owner, Host), "terminal")));
    add.ContextFlyout = newMenu; actions.Children.Add(add);
    SetColumn(actions, 3); stripHost.Children.Add(actions); actions.SizeChanged += (_, _) => FitTabs();
    AddShortcut(VirtualKey.Tab, VirtualKeyModifiers.Control, () => Step(1));
    AddShortcut(VirtualKey.Tab, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => Step(-1));
    AddShortcut(VirtualKey.Left, VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu, () => Step(-1, true));
    AddShortcut(VirtualKey.Right, VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu, () => Step(1, true));
    AddShortcut(VirtualKey.W, VirtualKeyModifiers.Control, () => { if (headerActive is { } id) Guard(() => close(id)); });
    for (var i = 0; i < 9; i++)
    {
      var index = i;
      AddShortcut((VirtualKey)((int)VirtualKey.Number1 + i), VirtualKeyModifiers.Control, () =>
      {
        var peers = state.Tabs.Where(t => t.Host == Host).ToArray();
        if (peers.Length > index) Select(peers[index].Id);
      });
    }
  }
  public void ReleaseViews()
  {
    foreach (var set in paneSets.Values)
      foreach (var (holder, _) in set.Holders)
        if (holder.Content is Views.Hoot.HootPage hoot) hoot.SetSurfaceVisible(false);
    void Release(DependencyObject parent)
    {
      for (var i = VisualTreeHelper.GetChildrenCount(parent) - 1; i >= 0; i--)
      {
        var child = VisualTreeHelper.GetChild(parent, i);
        if (child is ContentControl { Tag: "workspace-view" } holder)
        {
          if (holder.Content is Grid { Tag: "deployment-host" } deploymentHost) deploymentHost.Children.Clear();
          holder.Content = null;
        }
        else Release(child);
      }
    }
    Release(body); body.Children.Clear(); paneSets.Clear(); viewHolders.Clear(); meters = [];
  }
  public void Render(string scope)
  {
    owner = scope;
    var layout = state.Layout(owner, Host);
    RenderHeader(layout.ActiveEmpty ?? layout.Active);
    RenderPanes(scope);
  }
  // Switching tabs changes the selection and often the owner (whose layout the
  // panes show) but not the tabs, so the host re-renders only the panes and the
  // existing tab chips are restyled in place.
  public void RenderPanes(string scope)
  {
    owner = scope;
    var layout = state.Layout(owner, Host);
    var key = System.Text.Json.JsonSerializer.Serialize(layout.Root);
    var slot = owner + "|" + string.Join(",", layout.Root?.Tabs ?? []) + "|" + string.Join(",", layout.Root?.EmptyIds ?? []);
    if (paneSets.TryGetValue(slot, out var cached) && cached.Key != key)
    {
      DropPanes(cached); paneSets.Remove(slot);
    }
    if (!paneSets.TryGetValue(slot, out var shown))
    {
      paneFrames = []; accountButtons = []; holders = []; meters = [];
      FrameworkElement tree;
      if (layout.Root is { } node) tree = RenderNode(node, layout);
      else
      {
        var empty = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        empty.Children.Add(new TextBlock { Text = scope == "swarm" ? "No sessions yet" : "Empty pane", FontSize = 20 });
        empty.Children.Add(new TextBlock { Text = "Nothing here yet. Choose a session or browser tab, or start a new session.", TextWrapping = TextWrapping.Wrap, MaxWidth = 360, Opacity = 0.65 });
        var start = new Button { Content = "New session…" }; start.Click += (_, _) => Guard(() => create(state.CreationOwner(owner, Host), "chat")); empty.Children.Add(start); tree = empty;
      }
      shown = new(key, tree, paneFrames, accountButtons, holders, meters); paneSets.Add(slot, shown); body.Children.Add(tree);
    }
    paneFrames = shown.Frames; accountButtons = shown.Accounts;
    foreach (var (holder, tab) in shown.Holders) Show(holder, view(state.Get(tab)));
    foreach (var set in paneSets.Values) set.Tree.Visibility = ReferenceEquals(set, shown) ? Visibility.Visible : Visibility.Collapsed;
    UpdatePaneActivity();
    UpdateFocus();
  }
  private void ActivityRootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => UpdatePaneActivity();
  private void ActivityWindowChanged(AppWindow sender, AppWindowChangedEventArgs args) => UpdatePaneActivity();
  private void UpdatePaneActivity()
  {
    var shown = IsLoaded && activityRoot is { IsHostVisible: true } && activityWindow is not { IsVisible: false } &&
      activityWindow?.Presenter is not OverlappedPresenter { State: OverlappedPresenterState.Minimized };
    for (DependencyObject? parent = this; shown && parent is not null; parent = VisualTreeHelper.GetParent(parent))
      if (parent is UIElement { Visibility: not Visibility.Visible }) shown = false;
    foreach (var set in paneSets.Values)
    {
      var visible = shown && set.Tree.Visibility == Visibility.Visible;
      // The terminal/page stays retained. Only the header samplers unload, so
      // hidden panes stop their watchers/timers and resume with a fresh read.
      foreach (var (holder, meter) in set.Meters)
        if (visible ? !ReferenceEquals(holder.Content, meter) : holder.Content is not null) holder.Content = visible ? meter : null;
      foreach (var (holder, _) in set.Holders)
        if (holder.Content is Views.Hoot.HootPage hoot) hoot.SetSurfaceVisible(visible);
    }
  }
  private void DropPanes(PaneSet set)
  {
    foreach (var (holder, _) in set.Holders)
      if (holder.Content is UIElement content)
      {
        if (content is Views.Hoot.HootPage hoot) hoot.SetSurfaceVisible(false);
        holder.Content = null;
        if (viewHolders.GetValueOrDefault(content) == holder) viewHolders.Remove(content);
      }
    body.Children.Remove(set.Tree);
  }
  private ContentControl Holder(string tab, UIElement content)
  {
    var holder = new ContentControl { Tag = "workspace-view", HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Stretch };
    Show(holder, content); holders.Add((holder, tab)); return holder;
  }
  private void Show(ContentControl holder, UIElement content)
  {
    if (ReferenceEquals(holder.Content, content)) return;
    if (viewHolders.TryGetValue(content, out var previous) && ReferenceEquals(previous.Content, content)) previous.Content = null;
    holder.Content = content; viewHolders[content] = holder;
  }
  public void RenderHeader(string? active)
  {
    headerActive = active;
    var activeTab = state.Tabs.FirstOrDefault(t => t.Id == active);
    body.SetResourceReference(BackgroundProperty, activeTab is null ? WorkspacePaper.Page : WorkspacePaper.For(activeTab, session(activeTab)));
    strip.Children.Clear(); strip.ColumnDefinitions.Clear(); tabFrames.Clear(); tabTitles.Clear(); tabButtons.Clear(); chipStyles.Clear();
    foreach (var tab in state.Tabs.Where(t => t.Host == Host))
    {
      strip.ColumnDefinitions.Add(new() { Width = new(WorkspaceTabSizing.Minimum), MinWidth = WorkspaceTabSizing.Minimum });
      var chip = new Grid { CornerRadius = new(13), Margin = new(0), Height = 26, VerticalAlignment = VerticalAlignment.Center, MinWidth = 0 };
      SetColumn(chip, strip.ColumnDefinitions.Count - 1);
      chip.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) }); chip.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
      chip.SetResourceReference(BackgroundProperty, "DeckTransparentBrush");
      bool Selected() => headerActive == tab.Id;
      var flare = (double)Application.Current.Resources["DeckTabFlare"];
      // A zero flare asks the shared shape owner for the closed capsule contour.
      flare = 0;
      var shape = new Microsoft.UI.Xaml.Shapes.Path { Tag = "selected-tab", Margin = new(-flare, 0, -flare, 0), IsHitTestVisible = false, Visibility = Selected() ? Visibility.Visible : Visibility.Collapsed };
      shape.SetResourceReference(Microsoft.UI.Xaml.Shapes.Shape.FillProperty, WorkspacePaper.For(tab, session(tab)));
      SetColumnSpan(shape, 2); chip.Children.Add(shape);
      // The fill alone barely differs from the tab strip (terminal paper on the
      // top bar is #E8E8E8 on #E9E9EE in the light theme), so the selected tab
      // also gets a rim.
      var rim = new Microsoft.UI.Xaml.Shapes.Path { Tag = "selected-tab-rim", Margin = shape.Margin, IsHitTestVisible = false, StrokeThickness = 1, Visibility = shape.Visibility };
      rim.SetResourceReference(Microsoft.UI.Xaml.Shapes.Shape.StrokeProperty, "DeckTabRimBrush");
      SetColumnSpan(rim, 2); chip.Children.Add(rim);
      void Shape()
      {
        var corner = (double)Application.Current.Resources["DeckTabCorner"];
        shape.Data = WorkspaceTabShape.Outline(chip.ActualWidth, chip.Height, corner, flare);
        rim.Data = WorkspaceTabShape.Edge(chip.ActualWidth, chip.Height, corner, flare);
      }
      chip.SizeChanged += (_, _) => Shape();
      chip.PointerEntered += (_, _) => { if (!Selected()) chip.Background = (Brush)ShellTheme.Resource(chip, "DeckHoverBrush"); };
      chip.PointerExited += (_, _) => chip.Background = (Brush)ShellTheme.Resource(chip, "DeckControlBrush");
      var label = new Grid { ColumnSpacing = 6, HorizontalAlignment = HorizontalAlignment.Stretch, MinWidth = 0 };
      if (tab.Subject == "Hoot" && tab.Kind == "page") label.Children.Add(new Image { Width = 14, Height = 14, Source = new Microsoft.UI.Xaml.Media.Imaging.SvgImageSource(new Uri("ms-appx:///Assets/icons/hoot.svg")) });
      else if (tab.Kind == "browser" && BrowserIdentity?.Invoke(tab) is { } browser)
      {
        if (browser.Favicon is { } favicon) label.Children.Add(new Image { Width = 14, Height = 14, Source = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage(new Uri(favicon)) });
        else label.Children.Add(new TerminalDeck.App.Views.DeckIcon { Glyph = WorkspaceIcons.For("browser"), FontSize = 13 });
        if (browser.Loading) label.Children.Add(new ProgressRing { Width = 12, Height = 12, MinWidth = 0, MinHeight = 0, IsActive = true });
      }
      else if (session(tab) is { } row)
      {
        if (ProjectIdentity?.Invoke(tab) is { } project) label.Children.Add(project);
        label.Children.Add(new TerminalDeck.App.Views.BrandIcon { Kind = row.Provider, Shell = row.Shell, Width = 14, Height = 14 });
      }
      else label.Children.Add(new TerminalDeck.App.Views.DeckIcon { Glyph = WorkspaceIcons.For(tab.Kind == "page" ? tab.Subject : tab.Kind), FontSize = 13 });
      var title = new TextBlock { Text = tab.Title, FontWeight = active == tab.Id ? Microsoft.UI.Text.FontWeights.Medium : Microsoft.UI.Text.FontWeights.Normal, FontSize = 12, LineHeight = 13, LineStackingStrategy = LineStackingStrategy.BlockLineHeight, TextTrimming = TextTrimming.None, VerticalAlignment = VerticalAlignment.Center }; label.Children.Add(title); tabTitles[tab.Id] = title;
      Border? accountBadge = null;
      if (AccountBadge?.Invoke(tab) is { Length: > 0 } accountName)
      {
        var initials = string.Concat(accountName.Split(' ', StringSplitOptions.RemoveEmptyEntries).Select(word => System.Globalization.StringInfo.GetNextTextElement(word)).Take(3));
        var badgeText = new TextBlock { Text = accountName.Length <= 4 ? accountName : initials, FontSize = 9, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 24 };
        badgeText.SetResourceReference(TextBlock.ForegroundProperty, "DeckBadgeInkBrush");
        accountBadge = new Border { Child = badgeText, Width = 30, CornerRadius = new(3), Padding = new(3, 1, 3, 1), VerticalAlignment = VerticalAlignment.Center };
        accountBadge.SetResourceReference(Border.BackgroundProperty, "DeckAccountBadgeBrush");
        ToolTipService.SetToolTip(accountBadge, accountName); AutomationProperties.SetName(accountBadge, "Account: " + accountName); label.Children.Add(accountBadge);
      }
      // A star column gives the title a finite measure, so ellipsis happens
      // inside the tab rather than letting a horizontal StackPanel spill out.
      foreach (var child in label.Children.OfType<FrameworkElement>())
      {
        SetColumn(child, label.ColumnDefinitions.Count);
        label.ColumnDefinitions.Add(new() { Width = ReferenceEquals(child, title) ? new(1, GridUnitType.Star) : GridLength.Auto });
      }
      var titleFade = new Border { Width = 14, HorizontalAlignment = HorizontalAlignment.Right, IsHitTestVisible = false };
      SetColumn(titleFade, GetColumn(title)); label.Children.Add(titleFade);
      title.SizeChanged += (_, _) => title.Clip = new RectangleGeometry { Rect = new(0, 0, title.ActualWidth, title.ActualHeight) };
      void FadeInk()
      {
        if (ShellTheme.Resource(chip, Selected() ? WorkspacePaper.For(tab, session(tab)) : "DeckControlBrush") is not SolidColorBrush fill) return;
        var transparent = fill.Color; transparent.A = 0;
        titleFade.Background = new LinearGradientBrush { StartPoint = new(0, .5), EndPoint = new(1, .5), GradientStops = { new GradientStop { Color = transparent, Offset = 0 }, new GradientStop { Color = fill.Color, Offset = 1 } } };
      }
      var select = new Button { ClickMode = ClickMode.Press, Style = (Style)Application.Current.Resources["DeckTabButtonStyle"], Content = label, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), BorderThickness = new(0), Padding = new(8, 0, 4, 0), HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch, MinWidth = 0, MinHeight = 0, Height = 26 };
      TerminalAppearanceBridge.EnsureInkResources();
      void TabInk() { select.Foreground = (Brush)ShellTheme.Resource(select, headerActive == tab.Id ? WorkspacePaper.For(tab, session(tab)) == WorkspacePaper.Terminal ? WorkspacePaper.Ink : "DeckInkBrush" : "DeckSecondaryInkBrush"); FadeInk(); }
      TabInk(); select.ActualThemeChanged += (_, _) => TabInk();
      ToolTipService.SetToolTip(select, tab.Title + " · " + tab.Kind + (BrowserIdentity?.Invoke(tab) is { } identity ? "\n" + identity.Address + "\n" + identity.Status : "")); AutomationProperties.SetName(select, TabAccessibility(tab)); tabButtons[tab.Id] = select; AutomationProperties.SetHelpText(select, tab.Kind + " window. Right-click for split, rename and move actions.");
      select.SizeChanged += (_, _) => select.Clip = new RectangleGeometry { Rect = new(0, 0, Math.Max(0, select.ActualWidth), select.ActualHeight) };
      // Selected as the button goes down (above), but the pane takes keyboard focus
      // only once the button is released or a drag ends: focus leaving the tab
      // while it is held releases its pointer capture and cancels the drag that
      // reorders tabs. Keyboard activation (Enter, Space) focuses at once.
      var focusPending = false;
      void Settle() { if (!focusPending) return; focusPending = false; FocusPane(tab.Id); }
      select.Click += (_, _) =>
      {
        var held = select.IsPressed || (Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.LeftButton) & Windows.UI.Core.CoreVirtualKeyStates.Down) != 0;
        focusPending = held; Select(tab.Id, moveFocus: !held);
      };
      // Like Chrome, pressing a tab and moving along the strip slides it; the
      // tabs it passes glide aside and it drops into place on release. Moving
      // off the strip hands it to a system drag instead (out to its own window,
      // or into another window's strip).
      Windows.Foundation.Point? pressedAt = null; var sliding = false;
      select.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
      {
        var point = e.GetCurrentPoint(strip);
        pressedAt = point.Properties.IsLeftButtonPressed ? point.Position : null; sliding = false;
      }), true);
      select.AddHandler(PointerMovedEvent, new PointerEventHandler(async (_, e) =>
      {
        if (pressedAt is not { } start || !e.Pointer.IsInContact) return;
        var point = e.GetCurrentPoint(strip);
        var dx = point.Position.X - start.X;
        if (point.Position.Y < -12 || point.Position.Y > strip.ActualHeight + 24)
        {
          pressedAt = null; sliding = false; EndSlide(tab.Id, commit: false);
          try { await select.StartDragAsync(e.GetCurrentPoint(select)); }
          catch (Exception ex) when (ex is not OutOfMemoryException) { notice("This tab could not be dragged out."); }
          return;
        }
        if (!sliding && Math.Abs(dx) < 4) return;
        sliding = true; Slide(tab.Id, dx);
      }), true);
      select.AddHandler(PointerReleasedEvent, new PointerEventHandler((_, _) =>
      {
        if (sliding) EndSlide(tab.Id, commit: true);
        pressedAt = null; sliding = false; Settle();
      }), true);
      // The button releases its capture before the release reaches the handler
      // above; only cancel a slide that no release followed.
      select.PointerCaptureLost += (_, _) => DispatcherQueue.TryEnqueue(() => { if (!sliding) return; sliding = false; pressedAt = null; EndSlide(tab.Id, commit: false); });
      select.KeyUp += (_, _) => Settle();
      chip.Children.Add(select);
      // Like Chrome: the selected tab always shows its ×, at every width; other tabs
      // show it on hover (or focus). Middle-click closes any tab.
      // Every tab closes, Hoot's too: Hoot stays closed until the person opens it (Asad, 3 Nov).
      var closable = true; var hovering = false; var narrow = false;
      var x = IconButton("Close " + tab.Title, "\uE711", () => Guard(() => close(tab.Id)));
      if (Selected() && WorkspacePaper.For(tab, session(tab)) == WorkspacePaper.Terminal) x.SetResourceReference(Control.ForegroundProperty, WorkspacePaper.Ink);
      x.Width = 24; x.MinWidth = 24; x.Height = 24; x.MinHeight = 0; x.Padding = new(4); x.Opacity = Selected() ? 1 : 0;
      void CloseButton()
      {
        x.Visibility = closable && (Selected() || hovering || !narrow) ? Visibility.Visible : Visibility.Collapsed;
        x.Opacity = Selected() || hovering ? 1 : 0;
      }
      chip.PointerEntered += (_, _) => { hovering = true; CloseButton(); }; chip.PointerExited += (_, _) => { hovering = false; CloseButton(); };
      chip.GotFocus += (_, _) => { hovering = true; CloseButton(); }; chip.LostFocus += (_, _) => { hovering = false; CloseButton(); }; SetColumn(x, 1); chip.Children.Add(x);
      chip.AddHandler(PointerPressedEvent, new PointerEventHandler((_, e) =>
      {
        if (closable && e.GetCurrentPoint(chip).Properties.IsMiddleButtonPressed) { e.Handled = true; Guard(() => close(tab.Id)); }
      }), true);
      chip.Loaded += (_, _) => { if (headerActive == tab.Id) RevealActiveTab(); };
      void Fit()
      {
        var detail = WorkspaceTabSizing.ForWidth(chip.ActualWidth);
        narrow = !detail.Close; CloseButton();
        title.Visibility = titleFade.Visibility = detail.Title ? Visibility.Visible : Visibility.Collapsed;
        var icons = label.Children.OfType<FrameworkElement>().Where(element => !ReferenceEquals(element, title) && !ReferenceEquals(element, titleFade) && !ReferenceEquals(element, accountBadge)).ToArray();
        // Keep one identity at the icon-only floor. Project/account decoration
        // yields first, and every tab stays the same width.
        for (var i = 0; i < icons.Length; i++) icons[i].Visibility = detail.ProjectPicture || i == icons.Length - 1 ? Visibility.Visible : Visibility.Collapsed;
        if (Selected() && closable && chip.ActualWidth < WorkspaceTabSizing.Minimum + 24) foreach (var icon in icons) icon.Visibility = Visibility.Collapsed; // too small for icon + ×
        if (accountBadge is not null) accountBadge.Visibility = chip.ActualWidth >= 176 ? Visibility.Visible : Visibility.Collapsed;
        label.ColumnSpacing = detail.Title ? 6 : 0;
        label.HorizontalAlignment = detail.Title ? HorizontalAlignment.Stretch : HorizontalAlignment.Center;
        title.MaxWidth = double.PositiveInfinity;
      }
      chip.SizeChanged += (_, _) => Fit();
      chipStyles[tab.Id] = () =>
      {
        var on = Selected();
        shape.Visibility = rim.Visibility = on ? Visibility.Visible : Visibility.Collapsed;
        chip.Background = (Brush)ShellTheme.Resource(chip, on ? "DeckTransparentBrush" : "DeckControlBrush");
        title.FontWeight = on ? Microsoft.UI.Text.FontWeights.Medium : Microsoft.UI.Text.FontWeights.Normal;
        x.Foreground = (Brush)ShellTheme.Resource(x, Selected() && WorkspacePaper.For(tab, session(tab)) == WorkspacePaper.Terminal ? WorkspacePaper.Ink : "DeckInkBrush");
        TabInk(); CloseButton();
        if (chip.ActualWidth > 0) Fit();
      };
      // A tab that is not selected gets its quiet rest fill from the start, not
      // only after the next selection change (its title fade already uses it).
      chipStyles[tab.Id]();
      var menu = new MenuFlyout();
      // Rebuilt as it opens: the split items depend on the current owner's
      // layout, which a tab switch changes without rebuilding this chip.
      void MenuItems()
      {
        menu.Items.Clear();
        if (tab.Kind != "page") Add(menu, "Rename…", () => Guard(() => rename(tab.Id)));
        var currentLayout = state.Layout(owner, Host);
        if (tab.Kind != "page" && currentLayout.ActiveEmpty is null && currentLayout.Active is { } current && state.Tabs.Any(candidate => candidate.Id == current && candidate.Kind != "page") && current != tab.Id && !(currentLayout.Root?.Tabs.Contains(tab.Id) ?? false))
        {
          Add(menu, "Open in Split View", () => Split(tab.Id, false));
          Add(menu, "Open below active pane", () => Split(tab.Id, true));
        }
        Add(menu, "Move left", () => state.Move(tab.Id, Index(tab) - 1));
        Add(menu, "Move right", () => state.Move(tab.Id, Index(tab) + 1));
        Add(menu, Host == "main" ? "Open in New Window" : "Move back to main window", () => { if (Host == "main") pop(tab.Id); else dock(tab.Id); });
        if (closable) Add(menu, "Close Tab", () => Guard(() => close(tab.Id)));
      }
      MenuItems(); menu.Opening += (_, _) => MenuItems();
      CloseButton();
      select.ContextFlyout = menu;
      select.AllowDrop = true;
      select.DragStarting += (_, args) => { args.Data.Properties["deck-workspace"] = tab.Id; args.Data.SetText("deck-window:" + tab.Id); args.Data.RequestedOperation = DataPackageOperation.Move; };
      select.DropCompleted += (_, args) => { if (args.DropResult == DataPackageOperation.None) DragOutside?.Invoke(tab.Id); Settle(); };
      select.DragOver += (_, args) => { if (args.DataView.Properties.ContainsKey("deck-workspace")) args.AcceptedOperation = DataPackageOperation.Move; };
      select.Drop += async (_, args) =>
      {
        var deferral = args.GetDeferral();
        try { var text = await args.DataView.GetTextAsync(); if (text.StartsWith("deck-window:", StringComparison.Ordinal)) { var source = text[12..]; if (state.Get(source).Host != Host) MergeDrop?.Invoke(source, tab.Id); else state.Move(source, Index(tab)); } }
        catch (Exception ex) when (ex is not OutOfMemoryException) { notice("This tab could not move."); }
        finally { deferral.Complete(); }
      };
      if (session(tab) is { } unreadSession)
      {
        var unread = new TerminalDeck.App.Views.SessionStatusMark { OnlyUnread = true, Width = 7, Height = 7, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new(0, 2, 3, 0), IsHitTestVisible = false };
        unread.SetBinding(TerminalDeck.App.Views.SessionStatusMark.UnreadProperty, new Microsoft.UI.Xaml.Data.Binding { Source = unreadSession, Path = new PropertyPath("Unread") });
        SetColumnSpan(unread, 2); chip.Children.Add(unread);
      }
      if (tab.Kind == "browser" && BrowserIdentity?.Invoke(tab)?.NeedsAttention == true)
      {
        var attention = new Border { Width = 5, Height = 5, CornerRadius = new(2.5), HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top, Margin = new(0, 2, 3, 0), IsHitTestVisible = false }; attention.SetResourceReference(Border.BackgroundProperty, "AccentFillColorDefaultBrush"); SetColumnSpan(attention, 2); chip.Children.Add(attention);
      }
      tabFrames[tab.Id] = chip; strip.Children.Add(chip);
    }
    FitTabs(); RevealActiveTab();
  }
  private void FitTabs()
  {
    var count = strip.ColumnDefinitions.Count;
    // Room for tabs = the header minus the new-tab buttons that follow them.
    var buttons = actions.ActualWidth > 0 ? actions.ActualWidth + actions.Margin.Left : 30;
    var available = Math.Max(0, Header.ActualWidth - buttons);
    var overflow = WorkspaceTabSizing.Overflows(count, available);
    previousTabs.Visibility = nextTabs.Visibility = overflow ? Visibility.Visible : Visibility.Collapsed;
    var viewport = WorkspaceTabSizing.Viewport(count, available);
    var peers = state.Tabs.Where(t => t.Host == Host).ToArray();
    var selectedIndex = Array.FindIndex(peers, t => t.Id == headerActive);
    var widths = WorkspaceTabSizing.Widths(count, viewport, selectedIndex);
    for (var i = 0; i < count; i++) strip.ColumnDefinitions[i].Width = new(widths[i]);
    stripViewport.Width = Math.Min(widths.Sum() + Math.Max(0, count - 1) * WorkspaceTabSizing.Gap, viewport);
    if (!overflow) stripViewport.ChangeView(0, null, null, true);
    else DispatcherQueue.TryEnqueue(RevealActiveTab); // after a resize the selected tab (and its ×) scrolls back into view
    UpdateScrollButtons();
  }
  private void ScrollTabs(int direction) => stripViewport.ChangeView(stripViewport.HorizontalOffset + direction * Math.Max(WorkspaceTabSizing.Minimum, stripViewport.ViewportWidth * 0.7), null, null, true);
  private void UpdateScrollButtons()
  {
    previousTabs.IsEnabled = stripViewport.HorizontalOffset > 0.5;
    nextTabs.IsEnabled = stripViewport.HorizontalOffset < stripViewport.ScrollableWidth - 0.5;
  }
  private void RevealActiveTab()
  {
    if (headerActive is not { } id || !tabFrames.TryGetValue(id, out var chip)) return;
    chip.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
  }
  private FrameworkElement RenderNode(PaneTree node, WorkspaceLayout layout)
  {
    if (node.EmptyId is { } emptyId)
    {
      var empty = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, MaxWidth = 320 };
      empty.Children.Add(new TextBlock { Text = "Empty pane", FontSize = 20 });
      empty.Children.Add(new TextBlock { Text = "Nothing here yet. Choose a session or browser for this pane.", TextWrapping = TextWrapping.Wrap, Opacity = 0.65 });
      var choose = new Button { Content = "Choose session or browser", HorizontalAlignment = HorizontalAlignment.Stretch };
      var choices = new MenuFlyout();
      foreach (var tab in state.Tabs.Where(t => t.Host == Host && t.Kind != "page")) Add(choices, tab.Title, () => { state.FillEmpty(owner, Host, emptyId, tab.Id); focus(owner, tab.Id); FocusPane(tab.Id); });
      choose.Flyout = choices; empty.Children.Add(choose);
      var closePane = new Button { Content = "Close this pane" }; closePane.Click += (_, _) => ClosePaneView(emptyId); empty.Children.Add(closePane);
      var frame = new Border { Child = empty, CornerRadius = new(0), Padding = new(12), BorderThickness = new(1) };
      frame.SetResourceReference(Border.BackgroundProperty, "DeckCanvasBrush"); frame.SetResourceReference(Border.BorderBrushProperty, layout.ActiveEmpty == emptyId ? "AccentFillColorDefaultBrush" : "DeckDividerBrush");
      // WinUI can deliver a queued focus event while the close button and its
      // old pane are being detached. Cached panes can also belong to another
      // owner now; neither event may focus a pane that is no longer visible.
      bool CurrentEmptyPane() => owner == layout.Owner && state.Layout(layout.Owner, Host).Root?.EmptyIds.Contains(emptyId) == true;
      frame.AddHandler(PointerPressedEvent, new PointerEventHandler((_, _) => { if (CurrentEmptyPane()) { state.FocusEmpty(layout.Owner, Host, emptyId); FocusPane(emptyId); } }), true);
      frame.GotFocus += (_, _) => { if (CurrentEmptyPane()) state.FocusEmpty(layout.Owner, Host, emptyId); };
      paneFrames[emptyId] = frame; // Only the outer workspace clips a corner; pane frames meet each other and the window.
      RoundedContentClip.Attach(frame, radius: 0); return frame;
    }
    if (node.Tab is { } id)
    {
      var tab = state.Get(id);
      if (tab.Host != Host)
      {
        var placeholder = new StackPanel { Spacing = 12, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, MaxWidth = 320 };
        placeholder.Children.Add(new TextBlock { Text = tab.Title, FontSize = 16, TextTrimming = TextTrimming.CharacterEllipsis });
        placeholder.Children.Add(new TextBlock { Text = "Open in its own window", Opacity = 0.65 });
        var show = new Button { Content = "Show window" }; show.Click += (_, _) => pop(tab.Id); placeholder.Children.Add(show);
        var bring = new Button { Content = "Move back here" }; bring.Click += (_, _) => dock(tab.Id); placeholder.Children.Add(bring);
        var remove = new Button { Content = "Close this pane" }; remove.Click += (_, _) => ClosePaneView(tab.Id); placeholder.Children.Add(remove);
        return placeholder;
      }
      if (tab.Kind == "page") return Holder(tab.Id, view(tab));
      var pane = new Grid { RowSpacing = 0 };
      pane.SetResourceReference(BackgroundProperty, WorkspacePaper.For(tab, session(tab)));
      pane.RowDefinitions.Add(new() { Height = GridLength.Auto }); pane.RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) });
      var splitPane = layout.Root?.Tab is null;
      if (splitPane || tab.Kind != "browser")
      {
        // The bar's parts are shared with the New session page (Views.Chat.ChatBar).
        var bar = Views.Chat.ChatBar.Frame(splitPane);
        bar.SetResourceReference(BackgroundProperty, WorkspacePaper.For(tab, session(tab)));
        var identity = Views.Chat.ChatBar.Identity();
        var title = Views.Chat.ChatBar.Title(tab.Title, splitPane);
        var titleHost = new ContentControl { Content = title, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        void EditTitle()
        {
          var saveTitle = SaveTitle;
          if (saveTitle is null) return;
          var input = new TextBox { Text = tab.Title, MaxLength = 40, MinHeight = 24, MinWidth = 120, MaxWidth = 280, HorizontalAlignment = HorizontalAlignment.Left, Padding = new(3, 0, 3, 0) };
          titleHost.Content = input;
          var finished = false;
          async Task Finish(bool save)
          {
            if (finished) return;
            finished = true;
            try
            {
              if (save) { await saveTitle(tab, input.Text); title.Text = input.Text.Trim(); }
              titleHost.Content = title;
            }
            catch (Exception ex) when (ex is not OutOfMemoryException)
            { finished = false; notice(ex is ArgumentException or InvalidOperationException ? ex.Message : "The title could not be saved."); }
          }
          input.KeyDown += async (_, key) =>
          {
            if (key.Key is VirtualKey.Escape or VirtualKey.Enter)
            { key.Handled = true; await Finish(key.Key == VirtualKey.Enter); }
          };
          input.LostFocus += async (_, _) => await Finish(true);
          input.Loaded += (_, _) => { input.Focus(FocusState.Keyboard); input.SelectAll(); };
        }
        title.DoubleTapped += (_, args) => { args.Handled = true; EditTitle(); };
        AutomationProperties.SetName(titleHost, "Session title: " + tab.Title);
        AutomationProperties.SetHelpText(titleHost, "Double-click or use Rename in Session actions. F2 also renames the selected session.");
        title.SetResourceReference(TextBlock.ForegroundProperty, "DeckInkBrush");
        if (tab.Kind == "chat" && session(tab) is { } chatSession && chatSession.HasAgent)
        {
          var agent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
          agent.Children.Add(new Views.SessionPicture { Session = chatSession, Width = 28, Height = 28 });
          agent.Children.Add(new TextBlock { Text = chatSession.AgentName, FontSize = 15, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center });
          identity.Children.Add(agent);
        }
        identity.Children.Add(titleHost);
        void ShowInfo(FrameworkElement anchor)
        {
          var info = new StackPanel { Spacing = 8, MaxWidth = 400 };
          info.Children.Add(new TextBlock { Text = "Project folder", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
          info.Children.Add(new TextBlock { Text = folder(tab), TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
          if (!string.IsNullOrEmpty(accountLabel(tab))) info.Children.Add(new TextBlock { Text = "Account: " + accountLabel(tab), TextWrapping = TextWrapping.Wrap });
          if (UsageReport is { } readUsage) info.Children.Add(readUsage(tab));
          new Flyout { Content = info }.ShowAt(anchor);
        }
        bar.CanDrag = true; bar.AllowDrop = true;
        bar.DragStarting += (_, args) => { args.Data.Properties["deck-workspace"] = tab.Id; args.Data.SetText("deck-pane:" + tab.Id); args.Data.RequestedOperation = DataPackageOperation.Move; };
        bar.DropCompleted += (_, args) => { if (args.DropResult == DataPackageOperation.None) DragOutside?.Invoke(tab.Id); };
        var preview = new Border { CornerRadius = new(12), Opacity = 0.85, IsHitTestVisible = false, Visibility = Visibility.Collapsed };
        preview.SetResourceReference(Border.BackgroundProperty, "DeckSelectionBrush");
        var previewText = new TextBlock { HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center, FontSize = 14 };
        preview.Child = previewText; SetRowSpan(preview, 2); Canvas.SetZIndex(preview, 100);
        string Edge(DragEventArgs args)
        {
          var point = args.GetPosition(pane);
          if (point.X < pane.ActualWidth / 3) return "left";
          if (point.X > pane.ActualWidth * 2 / 3) return "right";
          if (point.Y < pane.ActualHeight / 3) return "above";
          if (point.Y > pane.ActualHeight * 2 / 3) return "below";
          return "swap";
        }
        pane.AllowDrop = true;
        pane.DragOver += (_, args) =>
        {
          if (!args.DataView.Properties.ContainsKey("deck-workspace")) return;
          args.AcceptedOperation = DataPackageOperation.Move;
          var edge = Edge(args); previewText.Text = edge == "swap" ? "Swap panes" : "Move " + edge;
          preview.Width = edge is "left" or "right" ? pane.ActualWidth / 2 : double.NaN;
          preview.Height = edge is "above" or "below" ? pane.ActualHeight / 2 : double.NaN;
          preview.HorizontalAlignment = edge == "left" ? HorizontalAlignment.Left : edge == "right" ? HorizontalAlignment.Right : HorizontalAlignment.Stretch;
          preview.VerticalAlignment = edge == "above" ? VerticalAlignment.Top : edge == "below" ? VerticalAlignment.Bottom : VerticalAlignment.Stretch;
          preview.Visibility = Visibility.Visible; args.Handled = true;
        };
        pane.DragLeave += (_, _) => preview.Visibility = Visibility.Collapsed;
        pane.Drop += async (_, args) =>
        {
          if (!args.DataView.Properties.ContainsKey("deck-workspace")) return;
          var defer = args.GetDeferral(); var layoutOwner = owner; var edge = Edge(args); preview.Visibility = Visibility.Collapsed; args.Handled = true;
          try
          {
            var value = await args.DataView.GetTextAsync();
            var source = value.StartsWith("deck-pane:", StringComparison.Ordinal) ? value[10..] : value.StartsWith("deck-window:", StringComparison.Ordinal) ? value[12..] : null;
            if (source is null || source == tab.Id || state.Get(source).Kind == "page") return;
            if (state.Get(source).Host != Host) MergeDrop?.Invoke(source, tab.Id);
            if (state.Layout(layoutOwner, Host).Root?.Tabs.Contains(source) != true) state.Split(tab.Id, source, edge is "above" or "below", layoutOwner, Host);
            state.MovePane(layoutOwner, Host, source, tab.Id, edge); focus(layoutOwner, source);
          }
          catch (Exception ex) when (ex is not OutOfMemoryException) { notice("These panes could not move. Try again."); }
          finally { defer.Complete(); }
        };
        pane.Children.Add(preview);
        bar.Children.Add(identity);
        var controls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        var location = Views.Chat.ChatBar.Line();
        identity.SizeChanged += (_, _) => identity.Clip = new RectangleGeometry { Rect = new(0, 0, identity.ActualWidth, identity.ActualHeight) };
        Button? folderChip = null;
        var folderName = folder(tab);
        if (!string.IsNullOrWhiteSpace(folderName))
        {
          folderChip = Views.Chat.ChatBar.ProjectChip(folderName);
          if (ProjectIdentity?.Invoke(tab) is null)
          {
            var label = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
            label.Children.Add(new TerminalDeck.App.Views.DeckIcon { Glyph = "\uE8B7", FontSize = 12 });
            label.Children.Add(new TextBlock { Text = folderName, FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis });
            folderChip.Content = label;
          }
          ToolTipService.SetToolTip(folderChip, folderName); AutomationProperties.SetName(folderChip, "Project folder: " + folderName);
          folderChip.Click += (_, _) => ShowInfo(folderChip); location.Children.Add(folderChip);
          identity.SizeChanged += (_, _) => folderChip.MaxWidth = Math.Max(24, Math.Min(180, identity.ActualWidth));
        }
        identity.Children.Add(location);
        if (tab.Kind != "browser")
        {
          var accountName = accountLabel(tab);
          var chip = Views.Chat.ChatBar.AccountChip(accountName);
          ToolTipService.SetToolTip(chip, accountName); AutomationProperties.SetName(chip, "Account for " + tab.Title + ": " + accountName);
          chip.Click += (_, _) => Guard(() => account(tab, chip));
          accountButtons[tab.Id] = chip;
          if (!string.IsNullOrEmpty(accountName))
          {
            if (location.Children.Count > 0)
            {
              location.Children.Add(Views.Chat.ChatBar.Dot());
            }
            location.Children.Add(chip);
          }
          // WhatsApp agents (15 Nov): the chip and its switch, only while a WhatsApp agent is attached to this session.
          if (tab.Kind is "chat" or "terminal")
            location.Children.Add(new TerminalDeck.App.Views.WhatsApp.WhatsAppChip(TerminalDeck.Core.WhatsApp.WhatsAppReceiver.Session(tab.Subject, tab.Title), separated: location.Children.Count > 0));
          if (UsageMeter?.Invoke(tab) is { } meter)
          {
            var meterHost = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch, VerticalContentAlignment = VerticalAlignment.Center };
            meters.Add((meterHost, meter)); controls.Children.Add(meterHost);
          }
          if (TerminalControls?.Invoke(tab) is { } terminalControls) controls.Children.Add(terminalControls);
          identity.SizeChanged += (_, _) =>
          {
            chip.MaxWidth = Math.Max(24, Math.Min(150, identity.ActualWidth * 0.45));
            if (folderChip is not null && !string.IsNullOrEmpty(accountName)) folderChip.MaxWidth = Math.Max(24, Math.Min(180, identity.ActualWidth - chip.MaxWidth - 15));
          };

        }
        var actions = IconButton(tab.Kind == "browser" ? "Pane actions" : "Session actions", "\uE712", () => { });
        if (tab.Kind != "chat") controls.Children.Add(actions);
        if (OpenDevice is { } openDevice) controls.Children.Add(IconButton("Session devices", "\uE8EA", () => openDevice(tab)));
        var splitChoice = IconButton("Split view", "\uE89F", () => { });
        var splitMenu = new MenuFlyout();
        foreach (var other in state.Tabs.Where(t => t.Id != tab.Id && t.Kind != "page" && t.Host == Host))
        {
          var beside = new MenuFlyoutItem { Text = "Beside " + other.Title };
          beside.Click += (_, _) => { BeginManualSplit?.Invoke(); state.Split(tab.Id, other.Id, owner: owner, host: Host); focus(owner, other.Id); FocusPane(other.Id); }; splitMenu.Items.Add(beside);
        }
        Add(splitMenu, "Empty pane beside", () => ChangeManualLayout(() => state.EmptySplit(tab.Id, owner: owner, host: Host)));
        Add(splitMenu, "Empty pane below", () => ChangeManualLayout(() => state.EmptySplit(tab.Id, true, owner, Host)));
        if (splitMenu.Items.Count > 0) { Add(splitMenu, "One pane", () => ChangeManualLayout(() => state.One(tab.Id, owner, Host))); Add(splitMenu, "Restore split", () => ChangeManualLayout(() => state.RestoreSplit(owner, Host))); splitChoice.Flyout = splitMenu; controls.Children.Add(splitChoice); }
        var popControl = IconButton(Host == "main" ? "Open " + tab.Title + " in new app window" : "Bring " + tab.Title + " back to main window", Host == "main" ? "\uE8A7" : "\uE72B", () => { if (Host == "main") pop(tab.Id); else dock(tab.Id); });
        controls.Children.Add(popControl);
        bar.SizeChanged += (_, _) => { var compact = bar.ActualWidth < 420; splitChoice.Visibility = popControl.Visibility = compact ? Visibility.Collapsed : Visibility.Visible; };
        actions.Click += (_, _) =>
        {
          var menu = tab.Kind != "browser" && SessionMenu is not null ? SessionMenu(tab) : new MenuFlyout();
          // Layout and account controls have one home in the header. The sidebar's
          // context menu still offers them when no session is on screen.
          foreach (var duplicate in menu.Items.Where(item => item is MenuFlyoutSubItem { Text: "Split view" } || item is MenuFlyoutItem { Text: "Account…" or "Open in new window" or "Move back to main window" }).ToArray()) menu.Items.Remove(duplicate);
          var info = new MenuFlyoutItem { Text = "Session info" }; info.Click += (_, _) => ShowInfo(actions); menu.Items.Insert(0, info);
          if (splitChoice.Visibility == Visibility.Collapsed)
          {
            Add(menu, "Split view…", () => DispatcherQueue.TryEnqueue(() => splitMenu.ShowAt(actions)));
            Add(menu, Host == "main" ? "Open in new window" : "Move back to main window", () => { if (Host == "main") pop(tab.Id); else dock(tab.Id); });
          }
          menu.ShowAt(actions);
        };
        if (splitPane) controls.Children.Add(IconButton("Close this pane", "\uE711", () => ClosePaneView(id)));
        SetColumn(controls, 1); bar.Children.Add(controls);
        if (WorkspacePaper.For(tab, session(tab)) == WorkspacePaper.Terminal) WorkspacePaper.ApplyInk(bar);
        pane.Children.Add(bar);
      }
      var content = view(tab);
      FrameworkElement? deploymentStrip = tab.Kind is "browser" or "page" ? null : DeploymentStrip?.Invoke(tab);
      if (content is TerminalDeck.App.Views.SessionPane terminal)
      {
        terminal.HeaderElement.Visibility = Visibility.Collapsed;
        foreach (var area in terminal.Children.OfType<FrameworkElement>().Where(child => GetRow(child) == 1)) area.Margin = new(0);
      }
      // Deployment progress stays in each retained pane; only the session view moves between layouts.
      if (deploymentStrip is not null)
      {
        pane.RowDefinitions.Insert(1, new() { Height = GridLength.Auto });
        SetRow(deploymentStrip, 1); pane.Children.Add(deploymentStrip);
      }
      var holder = Holder(id, content);
      SetRow(holder, deploymentStrip is null ? 1 : 2); pane.Children.Add(holder);
      var frame = new Border { Child = pane, BorderThickness = new(layout.Root?.Tab is null ? 1 : 0), CornerRadius = new(0) };
      frame.SetResourceReference(Border.BorderBrushProperty, layout.ActiveEmpty is null && layout.Active == id ? "AccentFillColorDefaultBrush" : "DeckDividerBrush");
      frame.ActualThemeChanged += (_, _) => frame.BorderBrush = (Brush)ShellTheme.Resource(frame, (state.Layout(owner, Host).ActiveEmpty ?? state.Layout(owner, Host).Active) == id ? "AccentFillColorDefaultBrush" : "DeckDividerBrush");
      // A queued event from a just-closed or moved session must not restore it.
      bool CurrentSessionPane() => owner == layout.Owner && state.ContainsPane(layout.Owner, Host, id);
      pane.AddHandler(PointerPressedEvent, new Microsoft.UI.Xaml.Input.PointerEventHandler((_, _) => { if (CurrentSessionPane()) { state.Focus(id, layout.Owner, Host); focus(layout.Owner, id); } }), true);
      pane.GotFocus += (_, _) => { if (CurrentSessionPane()) { state.Focus(id, layout.Owner, Host); focus(layout.Owner, id); } };
      // Only the outer workspace clips a corner; pane frames meet each other and the window.
      RoundedContentClip.Attach(frame, radius: 0);
      paneFrames[id] = frame; return frame;
    }
    var split = new Grid();
    var first = node.First is null ? new Grid() : RenderNode(node.First, layout);
    var second = node.Second is null ? new Grid() : RenderNode(node.Second, layout);
    var divider = new Thumb { MinWidth = 0, MinHeight = 0, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
    var dividerName = node.Vertical ? "Resize panes above and below" : "Resize panes side by side";
    AutomationProperties.SetName(divider, dividerName + " · " + Math.Round(node.Ratio * 100) + "%");
    AutomationProperties.SetHelpText(divider, "Arrow keys resize. Home and End move to the limits. Enter or Space resets to half.");
    divider.IsTabStop = true;
    divider.SetResourceReference(Control.BorderBrushProperty, "DeckDividerBrush");
    var ratio = node.Ratio;
    void Resize(double next)
    {
      ratio = Math.Clamp(next, 0.15, 0.85);
      AutomationProperties.SetName(divider, dividerName + " · " + Math.Round(ratio * 100) + "%");
      if (node.Vertical) { split.RowDefinitions[0].Height = new(ratio, GridUnitType.Star); split.RowDefinitions[2].Height = new(1 - ratio, GridUnitType.Star); }
      else { split.ColumnDefinitions[0].Width = new(ratio, GridUnitType.Star); split.ColumnDefinitions[2].Width = new(1 - ratio, GridUnitType.Star); }
    }
    if (node.Vertical)
    {
      split.RowDefinitions.Add(new() { Height = new(ratio, GridUnitType.Star), MinHeight = 80 }); split.RowDefinitions.Add(new() { Height = new(8) }); split.RowDefinitions.Add(new() { Height = new(1 - ratio, GridUnitType.Star), MinHeight = 80 });
      SetRow(divider, 1); SetRow(second, 2);
    }
    else
    {
      split.ColumnDefinitions.Add(new() { Width = new(ratio, GridUnitType.Star), MinWidth = 120 }); split.ColumnDefinitions.Add(new() { Width = new(8) }); split.ColumnDefinitions.Add(new() { Width = new(1 - ratio, GridUnitType.Star), MinWidth = 120 });
      SetColumn(divider, 1); SetColumn(second, 2);
    }
    divider.DragDelta += (_, args) => Resize(ratio + (node.Vertical ? args.VerticalChange / Math.Max(1, split.ActualHeight) : args.HorizontalChange / Math.Max(1, split.ActualWidth)));
    divider.DoubleTapped += (_, _) => state.Resize(owner, Host, node, 0.5);
    divider.DragCompleted += (_, _) => state.Resize(owner, Host, node, ratio);
    divider.KeyDown += (_, args) =>
    {
      if (args.Key is VirtualKey.Enter or VirtualKey.Space or VirtualKey.Home or VirtualKey.End) { state.Resize(owner, Host, node, args.Key == VirtualKey.Home ? 0.15 : args.Key == VirtualKey.End ? 0.85 : 0.5); args.Handled = true; }
      if (args.Key is VirtualKey.Left or VirtualKey.Up or VirtualKey.Right or VirtualKey.Down)
      { state.Resize(owner, Host, node, ratio + (args.Key is VirtualKey.Left or VirtualKey.Up ? -0.05 : 0.05)); args.Handled = true; }
    };
    split.Children.Add(first); split.Children.Add(divider); split.Children.Add(second); return split;
  }
  internal void UpdateFocus()
  {
    var active = headerActive?.StartsWith("page:", StringComparison.Ordinal) == true ? headerActive : state.Layout(owner, Host).ActiveEmpty ?? state.Layout(owner, Host).Active;
    var changed = headerActive != active;
    headerActive = active;
    foreach (var (id, button) in tabButtons) AutomationProperties.SetName(button, TabAccessibility(state.Get(id)));
    foreach (var (id, button) in accountButtons)
    {
      var label = accountLabel(state.Get(id)); button.Content = label; ToolTipService.SetToolTip(button, label);
      AutomationProperties.SetName(button, "Account for " + state.Get(id).Title + ": " + label);
    }
    foreach (var (id, frame) in paneFrames) frame.BorderBrush = (Brush)ShellTheme.Resource(frame, active == id ? "AccentFillColorDefaultBrush" : "DeckDividerBrush");
    var selectedTab = state.Tabs.FirstOrDefault(tab => tab.Id == active);
    body.SetResourceReference(BackgroundProperty, selectedTab is null ? WorkspacePaper.Page : WorkspacePaper.For(selectedTab, session(selectedTab)));
    foreach (var style in chipStyles.Values) style();
    if (changed) { FitTabs(); RevealActiveTab(); }
  }
  private string TabAccessibility(WorkspaceTab tab)
  {
    if (session(tab) is { } row) return tab.Title + ", " + row.DisplaySubtitle + ", " + SessionStatus.From(row.State).Label + (row.Unread ? ", unread output" : "") + ", " + row.Folder;
    if (BrowserIdentity?.Invoke(tab) is { } browser) return tab.Title + ", " + browser.Binding + (browser.Loading ? ", loading" : "") + (browser.NeedsAttention ? ", needs your review" : "") + ", " + browser.Address;
    return tab.Title;
  }
  // Strip columns follow this host's tab order, so a column is also the index
  // WorkspaceState.Move takes.
  private int slideTo = -1;
  private void Slide(string id, double dx)
  {
    if (!tabFrames.TryGetValue(id, out var chip)) return;
    var chips = strip.Children.OfType<Grid>().ToArray();
    var from = GetColumn(chip); var width = strip.ColumnDefinitions[from].ActualWidth;
    if (width <= 0) return;
    var widths = strip.ColumnDefinitions.Select(column => column.ActualWidth).ToArray();
    var start = widths.Take(from).Sum() + from * WorkspaceTabSizing.Gap;
    var offset = Math.Clamp(dx, -start, widths.Sum() + (chips.Length - 1) * WorkspaceTabSizing.Gap - width - start);
    var to = WorkspaceTabSizing.Reorder(widths, from, offset);
    Canvas.SetZIndex(chip, 1); chip.TranslationTransition = null; chip.Translation = new((float)offset, 0, 0);
    foreach (var other in chips)
    {
      if (ReferenceEquals(other, chip)) continue;
      var column = GetColumn(other);
      var shift = from < to && column > from && column <= to ? -(width + WorkspaceTabSizing.Gap) : from > to && column < from && column >= to ? width + WorkspaceTabSizing.Gap : 0;
      other.TranslationTransition ??= new Vector3Transition { Duration = TimeSpan.FromMilliseconds(150) };
      other.Translation = new((float)shift, 0, 0);
    }
    slideTo = to;
  }
  private void EndSlide(string id, bool commit)
  {
    var to = slideTo; slideTo = -1;
    if (commit && to >= 0 && tabFrames.TryGetValue(id, out var moved) && GetColumn(moved) != to)
    {
      // The move re-renders the strip in its new order.
      try { state.Move(id, to); return; }
      catch (Exception ex) when (ex is ArgumentException or InvalidOperationException) { notice("This tab could not move."); }
    }
    foreach (var chip in strip.Children.OfType<Grid>())
    {
      chip.TranslationTransition ??= new Vector3Transition { Duration = TimeSpan.FromMilliseconds(150) };
      chip.Translation = default; Canvas.SetZIndex(chip, 0);
    }
  }
  private int Index(WorkspaceTab tab) => state.Tabs.Where(t => t.Host == tab.Host).ToList().IndexOf(tab);
  private void Select(string id, bool moveFocus = true)
  {
    // Selecting publishes a layout change and focusing the owner changes the
    // shell's scope; batched, the window renders once instead of twice.
    void Switch()
    {
      if (state.Layout(owner, Host).ActiveEmpty is { } empty && state.Get(id).Kind != "page") { state.FillEmpty(owner, Host, empty, id); focus(owner, id); return; }
      state.Select(id); owner = state.Get(id).Owner; focus(owner, id);
    }
    if (Batch is { } batch) batch(Switch); else Switch();
    if (moveFocus) FocusPane(id);
  }
  internal void FocusInput(string id) => FocusPane(id);
  private void FocusPane(string id) => Guard(async () =>
  {
    if (IsModalOpen?.Invoke() == true) return;
    await PaneLoaded(id);
    // A newer tab selection can overtake the asynchronous load.
    if (IsModalOpen?.Invoke() == true || (!paneFrames.ContainsKey(id) && !state.Tabs.Any(tab => tab.Id == id && tab.Host == Host)) || headerActive != id) return;
    if (!paneFrames.TryGetValue(id, out var frame))
    {
      if (state.Get(id).Kind == "page" && FocusManager.FindFirstFocusableElement(view(state.Get(id))) is Control pageInput) pageInput.Focus(FocusState.Programmatic);
      return;
    }
    var content = WorkspaceVisuals.Tree(frame).ToArray();
    if (content.OfType<WebView2>().FirstOrDefault() is { } web)
    {
      web.Focus(FocusState.Programmatic);
      if (state.Get(id).Kind == "terminal" && web.CoreWebView2 is { } core) await core.ExecuteScriptAsync("document.querySelector('.xterm-helper-textarea')?.focus()");
    }
    else if (content.OfType<TextBox>().FirstOrDefault(input => input.AcceptsReturn && !input.IsReadOnly) is { } composer) composer.Focus(FocusState.Programmatic);
    else if (FocusManager.FindFirstFocusableElement(frame) is Control input) input.Focus(FocusState.Programmatic);
  });
  // Selecting a tab can rebuild the panes, so the frame found for it may be
  // brand new: until it is loaded it has no template and no WebView2 in its
  // tree, and focus would land nowhere. Wait for it (a later rebuild may
  // replace it again, hence the short loop).
  private async Task PaneLoaded(string id)
  {
    for (var wait = 0; wait < 3 && paneFrames.TryGetValue(id, out var frame) && !frame.IsLoaded; wait++)
    {
      var loaded = new TaskCompletionSource();
      void Done(object sender, RoutedEventArgs e) => loaded.TrySetResult();
      frame.Loaded += Done;
      try { await Task.WhenAny(loaded.Task, Task.Delay(1000)); }
      finally { frame.Loaded -= Done; }
    }
  }
  private void ClosePaneView(string id)
  {
    state.ClosePane(owner, Host, id); var layout = state.Layout(owner, Host);
    if (layout.Active is { } active) { focus(owner, active); FocusPane(active); }
    else if (layout.Root?.EmptyIds.FirstOrDefault() is { } empty) { state.FocusEmpty(owner, Host, empty); FocusPane(empty); }
  }
  private void ChangeManualLayout(Action change) { BeginManualSplit?.Invoke(); change(); }
  private void Split(string id, bool vertical) { BeginManualSplit?.Invoke(); if (state.Layout(owner, Host).Active is { } active && active != id) { state.Split(active, id, vertical, owner, Host); focus(owner, id); FocusPane(id); } }
  private void Step(int delta, bool panes = false)
  {
    var ids = panes ? state.Layout(owner, Host).Root?.Tabs.ToArray() ?? [] : state.Tabs.Where(t => t.Host == Host).Select(t => t.Id).ToArray();
    if (ids.Length == 0) return;
    var active = panes ? state.Layout(owner, Host).Active : headerActive;
    var id = ids[(Math.Max(0, Array.IndexOf(ids, active)) + delta + ids.Length) % ids.Length];
    if (panes) { state.Focus(id, owner, Host); focus(owner, id); FocusPane(id); } else Select(id);
  }
  // An unexpected failure keeps its details in logs/errors.log; the notice alone gives nothing to go on.
  private async void Guard(Func<Task> work)
  {
    try { await work(); }
    catch (Exception ex) when (ex is not OutOfMemoryException)
    {
      if (ex is not (ArgumentException or InvalidOperationException)) UiRecovery.Log("Window action", ex);
      notice(ex is ArgumentException or InvalidOperationException ? ex.Message : "The window action could not finish. Try again.");
    }
  }
  private void AddShortcut(VirtualKey key, VirtualKeyModifiers modifiers, Action action)
  {
    foreach (var target in new UIElement[] { this, Header })
    {
      target.KeyboardAcceleratorPlacementMode = KeyboardAcceleratorPlacementMode.Hidden;
      var shortcut = new KeyboardAccelerator { Key = key, Modifiers = modifiers };
      shortcut.Invoked += (_, args) => { if (IsModalOpen?.Invoke() != true) action(); args.Handled = true; }; target.KeyboardAccelerators.Add(shortcut);
    }
  }
  private static void Add(MenuFlyout menu, string title, Action action) { var item = new MenuFlyoutItem { Text = title }; item.Click += (_, _) => action(); menu.Items.Add(item); }
  private static Button NewWindowButton(string name, string kind, Action action)
  {
    var button = IconButton(name, WorkspaceIcons.For(kind), action);
    button.Content = new TerminalDeck.App.Views.DeckIcon { Glyph = kind, FontSize = 16 };
    return button;
  }
  internal static Button IconButton(string name, string glyph, Action action)
  {
    var button = new Button { Style = (Style)Application.Current.Resources["DeckToolbarButtonStyle"], Content = new TerminalDeck.App.Views.DeckIcon { Glyph = glyph, FontSize = 16 }, Width = 28, Height = 32, MinHeight = 28, Padding = new(4), BorderThickness = new(0), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
    // A templated UserControl icon can retain its old inherited brush when a tab is reused.
    void UpdateIconInk() { if (button.Content is TerminalDeck.App.Views.DeckIcon icon) icon.Foreground = button.Foreground; }
    button.RegisterPropertyChangedCallback(Control.ForegroundProperty, (_, _) => UpdateIconInk());
    button.Loaded += (_, _) => UpdateIconInk();
    AutomationProperties.SetName(button, name); ToolTipService.SetToolTip(button, name); button.Click += (_, _) => action(); return button;
  }
}
