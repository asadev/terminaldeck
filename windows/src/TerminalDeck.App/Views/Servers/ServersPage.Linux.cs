using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using TerminalDeck.Core.Remote;
using static TerminalDeck.App.Views.Servers.ServerUi;

namespace TerminalDeck.App.Views.Servers;

public sealed partial class ServersPage
{
  private string? linuxServerNotice;
  private Button AddServerButton()
  {
    if (host.LinuxServerConnections?.PaidAllowed != true) return Button("Add a server", AddAsync, true);
    var add = new Button { Content = "Add a server", Style = (Style)Application.Current.Resources["AccentButtonStyle"], MinHeight = 28, Padding = new(10, 4, 10, 4) };
    AutomationProperties.SetName(add, "Add a server");
    var menu = new MenuFlyout();
    AddMenu(menu, "Server address and sign-in", AddAsync);
    AddMenu(menu, "Linux server code", AddLinuxServerAsync);
    add.Flyout = menu; return add;
  }

  private async Task AddLinuxServerAsync()
  {
    if (host.LinuxServerConnections is not { } service) return;
    var fields = Stack(12);
    fields.Children.Add(Words("Enter the code shown by Terminal Deck on the Linux server. Your own computers join by signing in."));
    var code = new TextBox { Header = "Linux server code", PlaceholderText = "Six digits", MaxLength = 16, InputScope = new() { Names = { new(Microsoft.UI.Xaml.Input.InputScopeNameValue.Number) } } };
    AutomationProperties.SetName(code, "Linux server code"); fields.Children.Add(code);
    var notice = new Notices.CompactNotice(); fields.Children.Add(notice);
    var dialog = Dialog(XamlRoot, "Add a Linux server", fields, "Add server");
    var added = false; var adding = false;
    dialog.IsPrimaryButtonEnabled = false;
    code.TextChanged += (_, _) => dialog.IsPrimaryButtonEnabled = PairingCode.Normalize(code.Text) is not null;
    dialog.CloseButtonClick += (_, args) => args.Cancel = adding;
    dialog.PrimaryButtonClick += async (_, args) =>
    {
      var deferral = args.GetDeferral(); args.Cancel = true;
      adding = true;
      dialog.IsPrimaryButtonEnabled = false; code.IsEnabled = false; notice.Text = "Adding Linux server…";
      try
      {
        await service.PairAsync(code.Text, CancellationToken.None);
        code.Text = ""; added = true; args.Cancel = false;
        linuxServerNotice = "On the Linux server, choose Let it in. Then choose Connect under Linux servers here.";
      }
      catch (Exception ex) when (ex is not OutOfMemoryException)
      {
        notice.Text = ex is ArgumentException or InvalidOperationException or ProtocolException ? ex.Message : "The Linux server could not be added. Make a fresh code there and try again.";
      }
      finally
      {
        adding = false; code.IsEnabled = true; dialog.IsPrimaryButtonEnabled = PairingCode.Normalize(code.Text) is not null; deferral.Complete();
      }
    };
    try { await dialog.ShowAsync(); if (added) Render(); }
    finally { code.Text = ""; }
  }
}
