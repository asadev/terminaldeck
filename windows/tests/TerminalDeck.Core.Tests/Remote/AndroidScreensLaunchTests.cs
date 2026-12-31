using System.Text.Json;
using TerminalDeck.Core.Chats;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Platform.Windows;
using TerminalDeck.Platform.Windows.Chats;

namespace TerminalDeck.Core.Tests.Remote
{
  // Exercise the real Windows launch/config writers without Windows APIs,
  // credentials, a provider process, or a device. Only OS boundaries below are fake.
  public sealed class AndroidScreensLaunchTests : IDisposable
  {
    private readonly string folder = Path.Combine(Path.GetTempPath(), "screens-launch-" + Guid.NewGuid().ToString("N"));
    private readonly string bridge = Path.Combine(AppContext.BaseDirectory, "tools-bridge", "TerminalDeck.ToolBridge.exe");
    private readonly bool ownBridge;
    public AndroidScreensLaunchTests()
    {
      Directory.CreateDirectory(folder);
      foreach (var provider in new[] { "claude", "codex", "gemini" }) File.WriteAllText(Path.Combine(folder, provider + ".exe"), "fixture only; never executed");
      ownBridge = !File.Exists(bridge);
      if (ownBridge) { Directory.CreateDirectory(Path.GetDirectoryName(bridge)!); File.WriteAllText(bridge, "fixture only; never executed"); }
    }
    public void Dispose()
    {
      if (ownBridge) File.Delete(bridge);
      Directory.Delete(folder, true);
    }
    private void BridgeDefinition(ProcessLaunch launch, string provider, string id)
    {
      if (provider == "codex")
      {
        Assert.Single(launch.Arguments, a => a.StartsWith("mcp_servers.deck-tools.command=", StringComparison.Ordinal));
        Assert.Single(launch.Arguments, a => a.StartsWith("mcp_servers.deck-tools.args=", StringComparison.Ordinal) && a.Contains(id, StringComparison.Ordinal));
        return;
      }
      string path;
      if (provider == "claude")
      {
        Assert.DoesNotContain("--mcp-config", launch.Arguments); // Written apart it would swallow the first message.
        path = Assert.Single(launch.Arguments, a => a.StartsWith("--mcp-config=", StringComparison.Ordinal))["--mcp-config=".Length..];
      }
      else path = launch.Environment["GEMINI_CLI_SYSTEM_SETTINGS_PATH"];
      using var config = JsonDocument.Parse(File.ReadAllBytes(path));
      var servers = config.RootElement.GetProperty("mcpServers");
      Assert.Single(servers.EnumerateObject());
      var own = servers.GetProperty("deck-tools");
      Assert.Equal(bridge, own.GetProperty("command").GetString());
      Assert.Contains(own.GetProperty("args").EnumerateArray(), arg => arg.GetString() == id);
    }

    // Claude's options that take every following word (claude --help, 2.1.358: "<...>"). None may stand open before a first message.
    private static readonly string[] Greedy = ["--add-dir", "--allowedTools", "--allowed-tools", "--betas", "--disallowedTools", "--disallowed-tools", "--file", "--mcp-config", "--plugin-dir", "--tools"];
    [Theory]
    [InlineData("claude", "Read the plan.", false)] [InlineData("claude", "Read the plan.", true)] [InlineData("claude", "- first point", false)]
    [InlineData("codex", "Read the plan.", false)] [InlineData("codex", "- first point", false)]
    public void The_first_message_of_a_terminal_reaches_the_AI_as_a_message(string provider, string message, bool addonsOff)
    {
      var account = Guid.NewGuid().ToString("N");
      var definition = new SessionDefinition(Guid.NewGuid().ToString(), provider, folder, "First message", account, account, InitialPrompt: message, Permission: "auto") { AddonsOff = addonsOff && provider == "claude" };
      var arguments = new WindowsProviderLaunchPlanner(AppDataRoot.Explicit(folder), folder).Plan(new(definition, Guid.NewGuid().ToString("N"), SessionState.Starting), false).Arguments;
      Assert.Equal(message, arguments[^1]);
      if (message.StartsWith('-')) Assert.Equal("--", arguments[^2]);
      Assert.DoesNotContain(arguments, a => Greedy.Contains(a));
    }

    [Theory]
    [InlineData("claude", false)] [InlineData("claude", true)]
    [InlineData("codex", false)] [InlineData("codex", true)]
    [InlineData("gemini", false)] [InlineData("gemini", true)]
    public void OrdinaryAndAgentChatsReceiveOneAppBridge(string provider, bool required)
    {
      var root = AppDataRoot.Explicit(folder); var id = Guid.NewGuid().ToString();
      var definition = new ChatDefinition(id, provider, folder, "Screens fixture", Guid.NewGuid().ToString("N"), Guid.NewGuid().ToString("N"), new())
      { RequiresDeckTools = required, AddonsOff = provider == "gemini" && required };
      var chat = new ChatRecord(1, definition, Guid.NewGuid().ToString("N"), [], []);
      var launch = new WindowsChatLaunchPlanner(root, folder).Plan(chat);
      BridgeDefinition(launch, provider, id);
      if (provider == "gemini" && required)
      {
        using var config = JsonDocument.Parse(File.ReadAllBytes(launch.Environment["GEMINI_CLI_SYSTEM_SETTINGS_PATH"]));
        Assert.Equal("deck-tools", Assert.Single(config.RootElement.GetProperty("mcp").GetProperty("allowed").EnumerateArray()).GetString());
      }
    }

    [Theory]
    [InlineData("claude", false)] [InlineData("claude", true)]
    [InlineData("codex", false)] [InlineData("codex", true)]
    [InlineData("gemini", false)] [InlineData("gemini", true)]
    public void OrdinaryAndAgentTerminalsReceiveOneAppBridge(string provider, bool required)
    {
      var root = AppDataRoot.Explicit(folder); var id = Guid.NewGuid().ToString();
      var definition = new SessionDefinition(id, provider, folder, "Screens fixture", Guid.NewGuid().ToString("N")) { RequiresDeckTools = required };
      var launch = new WindowsProviderLaunchPlanner(root, folder).Plan(new(definition, Guid.NewGuid().ToString("N"), SessionState.Starting), false);
      BridgeDefinition(launch, provider, id);
    }
  }
}

// The linked planners keep their production control flow and write their real
// per-process MCP configs. These fakes avoid registry, ACL and credential stores.
namespace TerminalDeck.Platform.Windows
{
  internal static class WindowsPrivateDirectory { public static void Ensure(string path) => Directory.CreateDirectory(path); }
  internal static class WindowsCustomTerminalProviders
  {
    public static CustomTerminalProviders Open(AppDataRoot root) => throw new InvalidOperationException("This fixture must not open custom provider settings.");
  }
  internal static class ProjectMcpEnvironment
  {
    public static IReadOnlyDictionary<string, string> Read(AppDataRoot root, string folder) => new Dictionary<string, string>();
  }
  internal static class AgentAddonInventory
  {
    public static IReadOnlyList<string> Restrict(ProcessLaunch inventory, IReadOnlySet<string> configured) => throw new InvalidOperationException("This fixture must not start an inventory process.");
  }
}
namespace TerminalDeck.Platform.Windows.Accounts
{
  internal static class WindowsAiEnvironment
  {
    public static Dictionary<string, string> Read() => new() { ["PATH"] = "", ["GEMINI_CLI_SYSTEM_SETTINGS_PATH"] = Path.Combine(AppContext.BaseDirectory, "fixture-no-system-settings.json") };
    public static AiInstallSearch Search(string tools, IReadOnlyDictionary<string, string> environment) => new([tools], [], []);
  }
  internal static class WindowsApiAccountLaunch
  {
    public static (IReadOnlyDictionary<string, string> Environment, string[] Arguments) Apply(AppDataRoot root, string provider, string homeId,
      IReadOnlyDictionary<string, string> environment, string? chosenPermission = null, bool terminalHelper = true) => (environment, []);
    public static string[] Arguments(AppDataRoot root, string provider, string homeId) => [];
  }
}
