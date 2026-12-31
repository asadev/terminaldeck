using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Integration;

public sealed class W31LjLinuxServerTests
{
  [Fact]
  public void Devices_card_has_no_code_entry_and_keeps_existing_connection_actions()
  {
    var source = View("Computers", "OtherComputersCard.cs");
    Assert.DoesNotContain("new TextBox", source);
    Assert.DoesNotContain("Six digits", source);
    Assert.DoesNotContain("Pair another computer", source);
    Assert.DoesNotContain("PairAsync", source);
    Assert.Contains("service.ConnectAsync(computer.Id)", source);
    Assert.Contains("service.DisconnectAsync(computer.Id)", source);
    Assert.Contains("ComputerServicesWindow.Open", source);
  }

  [Fact]
  public void Existing_Server_add_area_has_both_working_paths_and_a_null_host_fallback()
  {
    var page = View("Servers", "ServersPage.cs");
    Assert.Contains("AddServerButton()", page);
    Assert.Contains("new Computers.OtherComputersCard(linkedServers, linuxServersOnly: true)", page);
    var add = View("Servers", "ServersPage.Linux.cs");
    Assert.Contains("if (host.LinuxServerConnections?.PaidAllowed != true) return Button(\"Add a server\", AddAsync, true)", add);
    Assert.Contains("AddMenu(menu, \"Server address and sign-in\", AddAsync)", add);
    Assert.Contains("AddMenu(menu, \"Linux server code\", AddLinuxServerAsync)", add);
    Assert.Contains("await service.PairAsync(code.Text, CancellationToken.None)", add);
    Assert.Contains("args.GetDeferral()", add); Assert.Contains("deferral.Complete()", add);
  }

  [Fact]
  public void Server_host_uses_the_existing_connection_service_and_filters_only_the_Server_copy()
  {
    Assert.Contains("LinuxServerConnections => Runtime.OtherComputers", View("Servers", "ShellWindow.LinuxServers.cs"));
    Assert.Contains("LinuxServerConnections => null", View("Servers", "ServerUi.cs"));
    var card = View("Computers", "OtherComputersCard.cs");
    Assert.Contains("bool linuxServersOnly = false", card);
    Assert.Contains("linuxServersOnly ? computer => computer.Platform == \"linux\" : null", card);
  }

  private static string View(params string[] parts) => File.ReadAllText(Path.Combine([Windows(), "src", "TerminalDeck.App", "Views", .. parts]));
  private static string Windows([CallerFilePath] string file = "") => new DirectoryInfo(Path.GetDirectoryName(file)!).Parent!.Parent!.Parent!.FullName;
}
