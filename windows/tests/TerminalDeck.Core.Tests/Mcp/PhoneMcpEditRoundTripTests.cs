using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Mcp;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Sessions;

namespace TerminalDeck.Core.Tests.Mcp;

public sealed class PhoneMcpEditRoundTripTests
{
  private sealed class Command : IMcpCommandResolver
  {
    public McpCommand Resolve(string value)
    {
      Assert.Equal("tool.exe --project \"two words\" ${PROJECT}", value);
      return new("tool.exe", ["--project", "two words", "${PROJECT}"]);
    }
  }
  [Fact]
  public async Task PhoneEnableEditKeepsEveryCommandArgumentVariableAndProtectedValueWithoutStartingServer()
  {
    var state = new MemoryState<McpManagerState>(); var secrets = new TestSecretStore(); var factory = new FakeMcpFactory();
    await using var manager = new McpManager(state, secrets, AppDataRoot.Explicit(Path.Combine(Path.GetTempPath(), "td-phone-mcp-edit")), new Command(), factory);
    var row = await manager.AddAsync(new() { Name = "fixture", Scope = "user", Transport = "stdio", Command = "tool.exe --project \"two words\" ${PROJECT}", Environment = new() { ["PROJECT"] = "two words", ["CHOICE"] = "${HOME}/fixture" } });
    var before = Assert.Single(state.Value!.Servers); var entry = McpProjectFiles.Entry(before).ToJsonString();
    var values = secrets.Values.ToDictionary(p => p.Key, p => p.Value.ToArray());
    await manager.EditPatchAsync(row.Id, JsonSerializer.SerializeToElement(new { enabled = false }));
    await manager.EditPatchAsync(row.Id, JsonSerializer.SerializeToElement(new { enabled = true }));
    var after = Assert.Single(state.Value!.Servers);
    Assert.Equal(entry, McpProjectFiles.Entry(after).ToJsonString()); Assert.Equal(before.Arguments, after.Arguments);
    Assert.Equal(before.EnvironmentReferences, after.EnvironmentReferences);
    foreach (var (reference, bytes) in values) Assert.Equal(bytes, secrets.Values[reference]);
    var settings = await manager.SettingsAsync(row.Id); Assert.Equal(["--project", "two words", "${PROJECT}"], settings.Arguments);
    Assert.Equal(new[] { "CHOICE", "PROJECT" }, settings.EnvironmentNames.Order().ToArray()); Assert.Empty(factory.Created);
  }
}
