using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using TerminalDeck.Core.Cloud;
using TerminalDeck.Platform.Windows;

namespace TerminalDeck.App.Views.Settings;

/// The Mac's place to say yes to a device that waits for the saved passwords (Settings > Cloud > Saved passwords), with
/// its words. There is one when "Ask me on each new device" is on, or when a device was signed out before. No tool
/// reaches this: only a person's press opens the question, and only their press answers it.
public sealed partial class CloudPage
{
  private IReadOnlyList<CloudApproval> waitingApprovals = [];
  private bool looking, lookAgain, questionOpen;

  private async void LookForWaitingDevices()
  {
    if (looking) { lookAgain = true; return; }
    looking = true;
    try
    {
      do
      {
        lookAgain = false;
        var handover = sync?.Secrets;
        var found = handover is null ? [] : await Task.Run(handover.ApprovalsForPersonAsync);
        if (found.SequenceEqual(waitingApprovals) && handover?.MatchingCode is null) continue;
        waitingApprovals = found;
        if (!questionOpen) Render();
      } while (lookAgain);
    }
    catch (Exception ex) when (ex is not OutOfMemoryException) { System.Diagnostics.Trace.WriteLine("Cloud page: waiting devices could not be read (" + ex.GetType().Name + ")."); }
    finally { looking = false; }
  }

  private List<FrameworkElement> PasswordRows()
  {
    var rows = new List<FrameworkElement>(); var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    if (sync?.Secrets is not { } handover) return rows;
    foreach (var approval in waitingApprovals.Where(a => a.ExpiresAt > now))
    {
      var review = new Button { Content = CloudSecretsApprovalDisplay.Review, IsEnabled = !working };
      AutomationProperties.SetAutomationId(review, "settings.cloud.reviewApproval");
      review.Click += async (_, _) => await AnswerDeviceAsync(handover, approval.ApprovalId);
      rows.Add(SettingsPanel.SettingRow(CloudSecretsApprovalDisplay.Waiting, "", review));
    }
    // This PC is the new device: the code to compare on the device that answers.
    if (handover.MatchingCode is { } code && handover.WaitingRequest is { } asked && asked.ExpiresAt > now)
    {
      var show = new Button { Content = CloudSecretsApprovalDisplay.Review, IsEnabled = !working };
      show.Click += async (_, _) => await NoteAsync(CloudSecretsApprovalDisplay.CheckOtherTitle, CloudSecretsApprovalDisplay.CheckOtherText(handover.Device.Label, handover.Device.Platform, code));
      rows.Add(SettingsPanel.SettingRow(CloudSecretsApprovalDisplay.CheckOtherTitle, "", show));
    }
    return rows;
  }

  private async Task AnswerDeviceAsync(CloudSecretsHandover handover, string id)
  {
    // The app's own remote control of this PC (a phone) can move the mouse: such a press is not the person's.
    if (questionOpen || WindowsRemoteInputGuard.JustNow) return;
    questionOpen = true;
    try { await PressAsync(() => handover.ApproveAsync(id, AskAsync, (name, code) => NoteAsync(CloudSecretsApprovalDisplay.FinishTitle, CloudSecretsApprovalDisplay.FinishText(name, code)))); }
    finally { questionOpen = false; waitingApprovals = []; Render(); LookForWaitingDevices(); }
  }

  /// "Don't allow" is what Return presses; Esc only closes the question. Allow takes a click only, as on the Mac: it is no tab
  /// stop, so Space and Return never reach it.
  private async Task<CloudSecretsDecision> AskAsync(CloudSecretsApprovalDisplay display)
  {
    var dialog = new ContentDialog { XamlRoot = XamlRoot, RequestedTheme = ActualTheme, Title = display.Title, Content = new TextBlock { Text = display.Text, TextWrapping = TextWrapping.Wrap, MaxWidth = 420 },
      PrimaryButtonText = display.AllowButton, SecondaryButtonText = CloudSecretsApprovalDisplay.RefuseButton, DefaultButton = ContentDialogButton.Secondary };
    AutomationProperties.SetAutomationId(dialog, "settings.cloud.allowDevice");
    var clickOnly = new Style(typeof(Button)) { BasedOn = (Style)Application.Current.Resources["DefaultButtonStyle"] };
    clickOnly.Setters.Add(new Setter(IsTabStopProperty, false)); dialog.PrimaryButtonStyle = clickOnly;
    var remote = false;
    dialog.PrimaryButtonClick += (_, _) => remote |= WindowsRemoteInputGuard.JustNow;
    dialog.SecondaryButtonClick += (_, _) => remote |= WindowsRemoteInputGuard.JustNow;
    var pressed = await dialog.ShowAsync();
    return remote ? CloudSecretsDecision.Dismissed : pressed switch { ContentDialogResult.Primary => CloudSecretsDecision.Allow, ContentDialogResult.Secondary => CloudSecretsDecision.Refuse, _ => CloudSecretsDecision.Dismissed };
  }
  private async Task NoteAsync(string title, string text) =>
    await new ContentDialog { XamlRoot = XamlRoot, RequestedTheme = ActualTheme, Title = title, Content = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, MaxWidth = 420, IsTextSelectionEnabled = true }, CloseButtonText = "Done" }.ShowAsync();
}
