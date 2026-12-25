using Microsoft.UI.Xaml.Controls;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Views;

public sealed partial class ShellWindow
{
  // Devices join by signing in: the page shows no pairing code, and a device approved earlier stays listed.
  private async Task VerifyW12PairingAsync(string output, Action<string, bool> check)
  {
    using var phone = NoiseIdentity.Generate();
    var receipt = Runtime.Remote.Trust.Redeem(Runtime.Remote.Trust.Pairing.Create().Code, "Earlier audit phone", "android", phone.PublicKey);
    Runtime.Remote.Trust.Approve(receipt.DeviceId, PhoneAccess.Full);
    await settingsPanel!.SelectAsync("devices"); await Task.Delay(250);
    check("Devices shows no pairing code", !SettingsTree(settingsPanel).OfType<Button>().Any(b => b.Content as string == "Show code"));
    check("A device paired earlier stays listed", SettingsTree(settingsPanel).OfType<TextBlock>().Any(t => t.Text.Contains("Earlier audit phone", StringComparison.Ordinal)));
    await CaptureSettingsAsync(settingsPanel, Path.Combine(output, "devices-dark.png"));
  }
}
