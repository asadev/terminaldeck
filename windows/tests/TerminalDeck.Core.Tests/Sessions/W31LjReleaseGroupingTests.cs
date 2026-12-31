using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31LjReleaseGroupingTests
{
  [Fact]
  public void Keeper_integration_cases_have_a_packaged_caller_and_are_not_silently_skipped()
  {
    var root = FindRoot();
    var cases = new[]
    {
      ("KeeperMcpTests", "PermissionCheckedMcpUsesRealKeeperAndWorker"),
      ("WorkerTests", "KeeperCrashAdoptsSameWorkerAndKeepsOutputBoundary"),
      ("WorkerTests", "PrivatePipeRejectsBadSecretAndOldInstance"),
      ("WorkerRecoveryTests", "ExitedWorkerRetainsFinalFrameAcrossSupervisorRestartAndExplicitClose"),
      ("V3aKeeperTaskTests", "WindowReopenAndAbruptKeeperRestartKeepOneRunAndOneWorker"),
      ("ReviewFixWindowsTests", "M8KeeperKillKeepsTheSameWorkerAliveAndExplicitQuitEndsItsTree")
    };
    var runner = File.ReadAllText(Path.Combine(root, "tests/TerminalDeck.Keeper.PackageTests/Program.cs"));
    foreach (var (type, method) in cases)
    {
      var source = File.ReadAllText(Path.Combine(root, "src/TerminalDeck.Platform.Windows/Tests", type + ".cs"));
      Assert.Contains("[Trait(\"Group\", \"InstalledPackage\")]\n  public async Task " + method, source.Replace("\r\n", "\n"));
      Assert.Contains("new " + type + "()." + method, runner);
    }
    var script = File.ReadAllText(Path.Combine(root, "scripts/windows/build-and-test.ps1"));
    Assert.Contains("Group!=RealPc&Group!=Unix&Group!=InstalledPackage", script);
    Assert.Contains("$env:GITHUB_ACTIONS -eq 'true'", script);
    Assert.Contains("$registered.IsDevelopmentMode", script);
    Assert.Contains("$named.InstalledPackage.Count -ne 6", script);
    Assert.Contains("$failedTests += 'InstalledPackage (not run)'", script);
    Assert.Contains("Remove-AppxPackage", script);
    Assert.Contains("Cert:\\LocalMachine\\TrustedPeople\\", script);
  }

  private static string FindRoot([CallerFilePath] string file = "")
  {
    for (var at = new DirectoryInfo(Path.GetDirectoryName(file)!); at is not null; at = at.Parent)
    {
      if (File.Exists(Path.Combine(at.FullName, "scripts/windows/build-and-test.ps1"))) return at.FullName;
      if (File.Exists(Path.Combine(at.FullName, "windows/scripts/windows/build-and-test.ps1"))) return Path.Combine(at.FullName, "windows");
    }
    throw new InvalidOperationException("Run this source-wiring test from the Windows source tree.");
  }
}
