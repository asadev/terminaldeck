using System.IO.Pipes;
using System.Text;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Sessions;
using TerminalDeck.Platform.Windows;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class KeeperProgramBoundaryTests
{
  [Theory]
  [InlineData("TerminalDeck.App.exe")]
  [InlineData("keeper/20261231012345678/TerminalDeck.Keeper.exe")]
  [InlineData("keeper/20261231012345678/tools-bridge/TerminalDeck.ToolBridge.exe")]
  [InlineData("keeper/20261231012345678/askpass/TerminalDeck.Servers.Askpass.exe")]
  public void InstalledAppAndOwnHelpersRemainTrustedAcrossPackageUpdates(string component)
  {
    var oldHost = new KeeperProgramTrust.Program("TerminalDeck_publisher", "C:/WindowsApps/TerminalDeck_1", "C:/WindowsApps/TerminalDeck_1/keeper/20261230012345678/TerminalDeck.Keeper.exe");
    var current = new KeeperProgramTrust.Program("TerminalDeck_publisher", "C:/WindowsApps/TerminalDeck_2", "C:/WindowsApps/TerminalDeck_2/" + component);
    Assert.True(KeeperProgramTrust.Allows(oldHost, current));
    Assert.False(KeeperProgramTrust.Allows(oldHost, current with { Family = "Unrelated_publisher" }));
    Assert.False(KeeperProgramTrust.Allows(oldHost, current with { Image = "C:/copied/" + component }));
    Assert.False(KeeperProgramTrust.Allows(oldHost, current with { Development = true }));
    Assert.False(KeeperProgramTrust.Allows(oldHost, current with { Image = current.Root + "/arbitrary.exe" }));
  }
  [Fact]
  public async Task AnUnrelatedSameUserProgramWithThePipeCredentialIsStillRefused()
  {
    var folder = Path.Combine(Path.GetTempPath(), "td-keeper-boundary-" + Guid.NewGuid().ToString("N"));
    var root = AppDataRoot.Explicit(folder); var secret = new string('x', 32);
    var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), new FakeProcessKeeper());
    var server = new KeeperPipeServer(root, new KeeperEndpoint(keeper, Encoding.UTF8.GetBytes(secret), "obsolete"));
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    var run = server.RunAsync(stop.Token);
    try
    {
      await using var client = new NamedPipeClientStream(".", "terminaldeck-" + root.NamespaceId, PipeDirection.InOut, PipeOptions.Asynchronous);
      await client.ConnectAsync(stop.Token);
      await Assert.ThrowsAnyAsync<IOException>(async () =>
      {
        await KeeperWire.WriteAsync(client, new KeeperRequest { Secret = secret, Operation = "hello" }, cancellationToken: stop.Token);
        await KeeperWire.ReadAsync<KeeperResponse>(client, response: true, stop.Token);
      });
    }
    finally { stop.Cancel(); await run; if (Directory.Exists(folder)) Directory.Delete(folder, true); }
  }
}
