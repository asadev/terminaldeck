using TerminalDeck.App.Integration;
using TerminalDeck.App.Views.Servers;

namespace TerminalDeck.App.Views;

public sealed partial class ShellWindow
{
  OtherComputersService? IServerPageHost.LinuxServerConnections => Runtime.OtherComputers;
}
