using System.Runtime.CompilerServices;
using System.Text.Json;
using TerminalDeck.Core.Platform;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class W31LlLaunchOwnershipTests
{
  private static string Source(string relative, [CallerFilePath] string file = "")
  {
    var directory = new DirectoryInfo(Path.GetDirectoryName(file)!);
    while (directory.Name != "windows") directory = directory.Parent ?? throw new InvalidOperationException();
    return File.ReadAllText(Path.Combine(directory.FullName, relative));
  }

  // Source-only boundary check: this does not execute an installed Keeper or a Windows worker.
  [Fact]
  public void The_keeper_supplies_one_complete_plan_and_the_worker_does_not_expand_accounts_again()
  {
    var keeper = Source("src/TerminalDeck.Platform.Windows/DurableSessionProcessKeeper.cs");
    Assert.Contains("serverLease?.Launch ?? planner.Plan(session, resume)", keeper);
    Assert.Contains("new CurrentUserDpapi(root).Protect(bytes)", keeper);
    var worker = Source("src/TerminalDeck.Platform.Windows/SessionWorkerServer.cs");
    Assert.Contains("StartAsync(launch.Process, launch.Size, ct)", worker);
    Assert.DoesNotContain("ApiAccountEnvironment", worker);
    Assert.DoesNotContain("AccountEnvironment.Apply", worker);
    var factory = Source("src/TerminalDeck.Platform.Windows/ConPtyTerminalFactory.cs");
    Assert.Contains("WindowsCommandLine.EnvironmentBlock(launch.Environment)", factory);
    var chat = Source("src/TerminalDeck.Platform.Windows/Chats/ChatPipeWorker.cs");
    Assert.Contains("WindowsChatLaunchPlanner planner = new(root, plan.ToolsDirectory, plan.CodexAppServer)", chat);
    Assert.Contains("planner.Plan(Current", chat);
  }

  [Fact]
  public void A_complete_plan_round_trip_keeps_its_private_environment_without_putting_it_in_arguments()
  {
    var launch = new ProcessLaunch("program.exe", ["--permission-mode", "plan"],
      new Dictionary<string, string> { ["INPUT_ANTHROPIC_API_KEY"] = "fixture" }, "folder");
    var restored = JsonSerializer.Deserialize<ProcessLaunch>(JsonSerializer.SerializeToUtf8Bytes(launch));
    Assert.NotNull(restored);
    Assert.True(restored.Environment.ContainsKey("INPUT_ANTHROPIC_API_KEY"));
    Assert.Equal(launch.Arguments, restored.Arguments);
    Assert.DoesNotContain(restored.Arguments, argument => argument.Contains("fixture", StringComparison.Ordinal));
  }
}
