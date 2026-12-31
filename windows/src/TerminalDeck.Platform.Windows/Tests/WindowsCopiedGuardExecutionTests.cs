using System.Diagnostics;
using System.Text;
using System.Text.Json;
using TerminalDeck.Core.AiSetup;

namespace TerminalDeck.Platform.Windows.Tests;

// The generated-text/translation tests run on the Mac. These execute the same
// wrappers with Windows PowerShell and cmd in the later PC build/test job.
public sealed class WindowsCopiedGuardExecutionTests
{
  [Theory]
  [InlineData("Codex", "exec_command", "PreToolUse")]
  [InlineData("Gemini", "run_shell_command", "BeforeTool")]
  public async Task CopiedGuardGetsItsProjectJSONAndNamesAndKeepsStdoutAndExitStatus(string ai, string tool, string eventName)
  {
    var project = Path.Combine(Path.GetTempPath(), "td guard & quote' " + Guid.NewGuid().ToString("N"));
    var working = Path.Combine(project, "src", "deep"); Directory.CreateDirectory(working);
    try
    {
      Directory.CreateDirectory(Path.Combine(project, ".codex"));
      File.WriteAllText(Path.Combine(project, ".codex", "hooks.json"), "{}");
      Directory.CreateDirectory(Path.Combine(project, ".gemini"));
      File.WriteAllText(Path.Combine(project, ".gemini", "settings.json"), "{}");
      var guards = Directory.CreateDirectory(Path.Combine(project, ".claude", "hooks")).FullName;
      File.WriteAllText(Path.Combine(guards, "guard.ps1"), """
        [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
        [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
        $inputJson = [Console]::In.ReadToEnd() | ConvertFrom-Json
        [Console]::Out.WriteLine(($inputJson | ConvertTo-Json -Depth 20 -Compress))
        [Console]::Out.WriteLine($env:CLAUDE_PROJECT_DIR)
        [Console]::Error.WriteLine('synthetic guard stderr')
        exit 7
        """);
      var hooks = Assert.IsType<SetupJson.Obj>(SetupJson.Parse(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new Dictionary<string, object>
      {
        ["PreToolUse"] = new[] { new { matcher = "Bash", hooks = new[] { new { type = "command", command = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"$CLAUDE_PROJECT_DIR/.claude/hooks/guard.ps1\"" } } } }
      }))));
      var generated = AiSetupKeeper.Groups(hooks, ai, new());
      var handler = Assert.Single(SetupJson.ObjectList(Assert.Single(generated[eventName])["hooks"])!);
      var command = Assert.IsType<string>(handler["command"]);
      var encoded = command.Split(" -EncodedCommand ", StringSplitOptions.None)[1];
      var start = new ProcessStartInfo("powershell.exe")
      {
        WorkingDirectory = working, UseShellExecute = false, CreateNoWindow = true,
        RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
        StandardInputEncoding = new UTF8Encoding(false), StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
      };
      start.Environment.Remove("CLAUDE_PROJECT_DIR");
      foreach (var argument in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encoded }) start.ArgumentList.Add(argument);
      using var process = Process.Start(start) ?? throw new IOException("The synthetic guard wrapper did not start.");
      var stdout = process.StandardOutput.ReadToEndAsync(); var stderr = process.StandardError.ReadToEndAsync();
      var payload = new string('x', 250_000) + " café";
      await process.StandardInput.WriteAsync(JsonSerializer.Serialize(new { tool_name = tool, hook_event_name = eventName, tool_input = new { command = payload }, untouched = true }));
      process.StandardInput.Close();
      await process.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(20));
      Assert.Equal(7, process.ExitCode);
      var lines = (await stdout).Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
      Assert.Equal(2, lines.Length);
      using var document = JsonDocument.Parse(lines[0]);
      Assert.Equal("Bash", document.RootElement.GetProperty("tool_name").GetString());
      Assert.Equal("PreToolUse", document.RootElement.GetProperty("hook_event_name").GetString());
      Assert.Equal(payload, document.RootElement.GetProperty("tool_input").GetProperty("command").GetString());
      Assert.True(document.RootElement.GetProperty("untouched").GetBoolean());
      Assert.Equal(project, lines[1]);
      Assert.Contains("synthetic guard stderr", await stderr);
    }
    finally { Directory.Delete(project, true); }
  }
}
