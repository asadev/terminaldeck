using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Views;

public sealed partial class SettingsPane
{
  private string? pairingNotice;
  private void AddDeviceRows(StackPanel stack)
  {
    var approved = runtime.Remote.Trust.List();
    if (pairingNotice is not null) stack.Children.Add(Description(pairingNotice));
    // Reach by account (the Mac's Devices page): devices join by signing in; this PC shows no pairing code. Devices
    // paired earlier stay listed below and keep working.
    var reach = AddReachRows(stack);
    if (reach.JoinLine is { } join) stack.Children.Add(Description(join));
    if (reach.Mode != ReachPage.PageMode.On && runtime.CloudServicesAllowed)
    {
      if (approved.Count > 0) stack.Children.Add(Description(approved.Count + (approved.Count == 1 ? " paired device · Relay: " : " paired devices · Relay: ") + runtime.Remote.State));
    }
    else if (approved.Count > 0) { stack.Children.Add(Description(ReachPage.OldTitle)); stack.Children.Add(Description(ReachPage.OldLine)); }
    stack.Children.Add(Card("Web version", "Open this PC in your browser. The browser becomes a paired Web device with the usual access controls.", "Open web version", async () =>
    {
      pairingNotice = null;
      try { await runtime.Remote.OpenWebAsync(); }
      catch (Exception ex) when (ex is IOException or InvalidOperationException or UnauthorizedAccessException) { pairingNotice = "Could not open the web version. Try again."; await RenderAsync(); }
    }));
    AddPhoneScreenRows(stack);
    stack.Children.Add(new Computers.OtherComputersCard(runtime.OtherComputers));
    foreach (var device in runtime.Remote.Trust.Pending())
      stack.Children.Add(Card(device.Name, device.Platform + " · Waiting for approval. Only let in the device you’re holding.", "Review access", () => ShowPhoneWorkspaceAsync(device)));
    foreach (var device in approved)
    {
      var actions = new MenuFlyout();
      var access = new MenuFlyoutItem { Text = "Device access…" }; access.Click += async (_, _) => await ShowPhoneWorkspaceAsync(device); actions.Items.Add(access);
      var rename = new MenuFlyoutItem { Text = "Rename…" }; rename.Click += async (_, _) => await RenameDeviceAsync(device); actions.Items.Add(rename);
      var revoke = new MenuFlyoutItem { Text = "Revoke…" }; revoke.Click += async (_, _) => await RevokeDeviceAsync(device); actions.Items.Add(revoke);
      var card = Card(device.Name, (device.Platform == "web" ? "Web" : device.Platform) + " · Approved · " + device.Access + "\n" + DevicePresence(device), "Device access…", () => ShowPhoneWorkspaceAsync(device));
      card.ContextFlyout = actions;
      AddCardMenu(card, actions, "Device actions"); stack.Children.Add(card);
    }
    if (reach.Mode != ReachPage.PageMode.On && approved.Count + runtime.Remote.Trust.Pending().Count == 0) stack.Children.Add(Description("No devices yet"));
  }

  private ReachStatus? reachStatus;
  private DateTimeOffset reachRead = DateTimeOffset.MinValue;
  private bool reachReading;
  private string? reachProblem;

  // The switch, one line under it, then the account's devices by name and date with Remove. Hidden while signed out or
  // while the account does not have the feature (the page then says how a device joins).
  private ReachPage AddReachRows(StackPanel stack)
  {
    if (runtime.Reach is null) { reachStatus = null; return new ReachPage(new ReachStatus(false, null, false, ReachPresenceStatus.SignedOut, false, [], [])); }
    if (!reachReading && DateTimeOffset.UtcNow - reachRead > TimeSpan.FromSeconds(10)) _ = ReadReachAsync();
    var status = reachStatus ?? new ReachStatus(true, null, runtime.Reach.Gate.Settings().Enabled, ReachPresenceStatus.Off, false, [], []);
    var page = new ReachPage(status);
    if (status.Entitled is null && !status.Enabled) return page;
    var toggle = new ToggleSwitch { IsOn = status.Enabled, OnContent = "", OffContent = "", MinWidth = 40 };
    toggle.Toggled += async (_, _) =>
    {
      if (toggle.IsOn == (reachStatus?.Enabled ?? status.Enabled)) return;
      reachProblem = await runtime.SetReachEnabledAsync(toggle.IsOn);
      reachRead = DateTimeOffset.MinValue; await RenderAsync();
    };
    var line = status.Entitled == false ? ReachPage.NotEntitledDetail : status.Enabled ? ReachPage.OnDetail : ReachPage.OffDetail;
    stack.Children.Add(TerminalDeck.App.Views.Settings.SettingsPanel.SettingRow(ReachPage.SwitchTitle, line, toggle));
    if (reachProblem is not null) stack.Children.Add(Description(reachProblem));
    if (runtime.ReachNotice is { } notice) stack.Children.Add(Description(notice));
    if (page.Mode != ReachPage.PageMode.On) return page;
    foreach (var row in page.Rows)
      stack.Children.Add(Card(row.Title, row.Detail, ReachPage.RemoveTitle, async () =>
      {
        reachProblem = await runtime.RemoveReachDeviceAsync(row.DeviceId);
        reachRead = DateTimeOffset.MinValue; await RenderAsync();
      }));
    if (page.Rows.Count > 0) stack.Children.Add(Description(ReachPage.RemoveMeans));
    return page;
  }

  private async Task ReadReachAsync()
  {
    if (runtime.Reach is not { } reach) return;
    reachReading = true;
    try { reachStatus = await reach.StatusAsync(); reachRead = DateTimeOffset.UtcNow; }
    catch (Exception ex) when (ex is not OutOfMemoryException) { reachRead = DateTimeOffset.UtcNow; }
    finally { reachReading = false; }
    DispatcherQueue.TryEnqueue(async () => { if (IsLoaded) await RenderAsync(); });
  }

  // The one switch for This PC on the phone (the Mac's "Phones may view and control this Mac's screen"), and who is
  // watching or controlling it right now, with Stop.
  private void AddPhoneScreenRows(StackPanel stack)
  {
    var toggle = new ToggleSwitch { IsOn = runtime.PhoneScreenAllowed, OnContent = "", OffContent = "", MinWidth = 40 };
    var note = new Notices.CompactNotice();
    toggle.Toggled += async (_, _) =>
    {
      try { await runtime.SetPhoneScreenAllowedAsync(toggle.IsOn); }
      catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { note.Text = "The choice could not be saved. Try again."; }
    };
    stack.Children.Add(TerminalDeck.App.Views.Settings.SettingsPanel.SettingRow(TerminalDeck.App.Integration.AppRuntime.PhoneScreenTitle,
      "Off: a phone that tries is told why. Watching needs Work or Full control; clicking and typing need Full control.", toggle));
    stack.Children.Add(note);
    var viewers = runtime.PhoneScreens?.Viewers() ?? [];
    if (viewers.Count == 0) return;
    var who = string.Join(" · ", viewers.Select(v => (v.Controlling ? "Controlled from " : "Watched from ") + v.Phone + " (" + v.Display + ")"));
    stack.Children.Add(Card("This PC's screen is on a phone", who, "Stop", async () =>
    {
      if (runtime.PhoneScreens is { } screens) await screens.StopAllAsync("Stopped on the PC.");
      await RenderAsync();
    }));
  }

  private static string DevicePresence(ApprovedDevice device)
  {
    var paired = "Pair date not reported";
    if (device.PairedAt is { } date)
    {
      var age = DateTimeOffset.UtcNow - date;
      paired = age < TimeSpan.Zero ? "Paired " + date.ToLocalTime().ToString("g") : age.TotalMinutes < 1 ? "Paired just now" : age.TotalHours < 1 ? "Paired " + (int)age.TotalMinutes + " minutes ago" : age.TotalDays < 1 ? "Paired " + (int)age.TotalHours + " hours ago" : "Paired " + (int)age.TotalDays + " days ago";
    }
    return paired + " · " + (device.Connected ? "Connected" : device.LastSeen is { } seen ? "Last seen " + seen.ToLocalTime().ToString("g") : "Not connected · Last seen not reported");
  }

  private async Task RenameDeviceAsync(ApprovedDevice device)
  {
    var input = new TextBox { Header = "Device name", Text = device.Name, MaxLength = 128 };
    var note = Description("");
    var form = new StackPanel { Spacing = 12 }; form.Children.Add(input); form.Children.Add(note);
    var dialog = new ContentDialog { XamlRoot = XamlRoot, RequestedTheme = ActualTheme, Title = "Rename device", Content = form, PrimaryButtonText = "Save", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Primary };
    input.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(input.Text);
    dialog.PrimaryButtonClick += (_, args) =>
    {
      try { runtime.Remote.Trust.Rename(device.Id, input.Text.Trim()); }
      catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException or ProtocolException) { args.Cancel = true; note.Text = "The name could not be saved. Use 1–128 characters and try again."; }
    };
    if (await dialog.ShowAsync() == ContentDialogResult.Primary) await RenderAsync();
  }

  private async Task RevokeDeviceAsync(ApprovedDevice device)
  {
    var note = Description("Revoke " + device.Name + "? Its access stops immediately. It will need to join again before it can reconnect.");
    var dialog = new ContentDialog { XamlRoot = XamlRoot, RequestedTheme = ActualTheme, Title = "Revoke device", Content = note, PrimaryButtonText = "Revoke", CloseButtonText = "Keep it", DefaultButton = ContentDialogButton.Close };
    dialog.PrimaryButtonClick += (_, args) =>
    {
      try { runtime.Remote.Trust.Revoke(device.Id); }
      catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ProtocolException) { args.Cancel = true; note.Text = "Access could not be revoked. Try again."; }
    };
    if (await dialog.ShowAsync() == ContentDialogResult.Primary) await RenderAsync();
  }
}
