using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class InteractiveShellProfileTests : IDisposable
{
  private readonly string folder = Directory.CreateDirectory(Path.Combine(Path.GetTempPath(), "td-shell-profile-" + Guid.NewGuid().ToString("N"))).FullName;
  [Fact]
  public void APersonsPowerShellTabLoadsItsProfile()
  {
    var root = AppDataRoot.Explicit(folder);
    var planner = new WindowsProviderLaunchPlanner(root, Path.Combine(folder, "tools"));
    var session = new SessionRecord(new(Guid.NewGuid().ToString(), "shell", folder, "Terminal", Shell: TerminalShells.WindowsPowerShell), "test", SessionState.Starting);
    var launch = planner.Plan(session, false);
    Assert.EndsWith("powershell.exe", launch.Executable, StringComparison.OrdinalIgnoreCase);
    Assert.DoesNotContain("-NoProfile", launch.Arguments);
    Assert.Equal(["-NoLogo"], launch.Arguments);
    Assert.Empty(planner.Plan(session with { Definition = session.Definition with { Shell = TerminalShells.CommandPrompt } }, false).Arguments);
  }
  public void Dispose() => Directory.Delete(folder, true);
}
