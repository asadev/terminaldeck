using System.Text.Json.Nodes;
using TerminalDeck.Core.Hooks;

namespace TerminalDeck.Platform.Windows.Tests;

public sealed class ProviderHookRepairTests : IDisposable
{
  private readonly string folder = Path.Combine(Path.GetTempPath(), "td-hook-repair-" + Guid.NewGuid().ToString("N"));
  [Theory]
  [InlineData("claude")]
  [InlineData("codex")]
  [InlineData("gemini")]
  public void StartupRepairsOnlyAnAlreadyInstalledMarkedHook(string provider)
  {
    Directory.CreateDirectory(folder);
    var file = Path.Combine(folder, "settings.json");
    const string original = """{"custom":"keep","hooks":{"Stop":[{"hooks":[{"command":"foreign-command"}]}]}}""";
    File.WriteAllText(file, original);
    ProviderHooks Owner(string version) => new(new Dictionary<string, string> { [provider] = file }, Path.Combine(folder, "backups"),
      (_, eventName) => version + " " + eventName + " " + ProviderHooks.Marker);
    var current = Owner("current");
    Assert.Equal("none", ProviderHooksHost.RepairInstalled(current, provider).State);
    Assert.Equal(original, File.ReadAllText(file));
    Owner("old").Install(provider);
    Assert.Equal("complete", ProviderHooksHost.RepairInstalled(current, provider).State);
    var repaired = JsonNode.Parse(File.ReadAllText(file))!.AsObject();
    Assert.Equal("keep", repaired["custom"]!.GetValue<string>());
    Assert.Contains("foreign-command", File.ReadAllText(file));
    repaired["hooks"]!.AsObject().Remove(ProviderHooks.Events[provider][0]);
    File.WriteAllText(file, repaired.ToJsonString());
    Assert.Equal("complete", ProviderHooksHost.RepairInstalled(current, provider).State);
    current.Remove(provider);
    var removed = File.ReadAllText(file);
    Assert.Equal("none", ProviderHooksHost.RepairInstalled(current, provider).State);
    Assert.Equal(removed, File.ReadAllText(file));
  }
  public void Dispose() { if (Directory.Exists(folder)) Directory.Delete(folder, true); }
}
