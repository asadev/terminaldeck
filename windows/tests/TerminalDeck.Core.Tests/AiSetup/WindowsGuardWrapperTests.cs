using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using TerminalDeck.Core.AiSetup;

namespace TerminalDeck.Core.Tests.AiSetup;

public sealed class WindowsGuardWrapperTests
{
  internal static string Decode(string command)
  {
    const string prefix = "powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ";
    Assert.StartsWith(prefix, command);
    return Encoding.Unicode.GetString(Convert.FromBase64String(command[prefix.Length..]));
  }
  internal static string Translate(string script, string input)
  {
    foreach (Match line in Regex.Matches(script, @"\$map = @\{([^\r\n]*)\}\r?\n\$json = \[regex\]::Replace\(\$json, '([^']*)',"))
    {
      var map = Regex.Matches(line.Groups[1].Value, "'([^']*)'='([^']*)'").ToDictionary(p => p.Groups[1].Value, p => p.Groups[2].Value);
      var pattern = line.Groups[2].Value;
      input = Regex.Replace(input, pattern, m =>
      {
        if (!map.TryGetValue(m.Groups[1].Value, out var name)) return m.Value;
        var start = m.Groups[1].Index - m.Index;
        return m.Value[..start] + name + m.Value[(start + m.Groups[1].Length)..];
      });
    }
    return input;
  }

  [Theory]
  [InlineData("Codex", "exec_command", "PreToolUse", "PreToolUse", "Bash")]
  [InlineData("Codex", "shell", "PostToolUse", "PostToolUse", "Bash")]
  [InlineData("Codex", "local_shell", "PermissionRequest", "PermissionRequest", "Bash")]
  [InlineData("Gemini", "run_shell_command", "PreToolUse", "BeforeTool", "Bash")]
  [InlineData("Gemini", "replace", "PostToolUse", "AfterTool", "Edit")]
  [InlineData("Gemini", "read_file", "PreToolUse", "BeforeTool", "Read")]
  public void Generated_guards_keep_JSON_and_translate_the_existing_names(string ai, string tool, string sourceEvent, string targetEvent, string expectedTool)
  {
    var hooks = Assert.IsType<SetupJson.Obj>(SetupJson.Parse(Encoding.UTF8.GetBytes(JsonSerializer.Serialize(new Dictionary<string, object>
    { [sourceEvent] = new[] { new { matcher = "*", hooks = new[] { new { type = "command", command = "python3 \"$CLAUDE_PROJECT_DIR/.claude/hooks/guard.py\"", timeout = 30 } } } } }))));
    var groups = AiSetupKeeper.Groups(hooks, ai, new());
    var handler = Assert.Single(SetupJson.ObjectList(Assert.Single(groups[targetEvent])["hooks"])!);
    var script = Decode(Assert.IsType<string>(handler["command"]));
    Assert.InRange(Assert.IsType<string>(handler["command"]).Length, 1, 7800);
    Assert.DoesNotContain("sed -E", script); Assert.DoesNotContain("dirname", script); Assert.DoesNotContain("export ", script);
    Assert.Contains("[Console]::In.ReadToEnd()", script);
    Assert.Contains("$child.StandardInput.BaseStream.Write($bytes,0,$bytes.Length)", script);
    Assert.Contains("$child.StartInfo.FileName = $env:ComSpec", script);
    Assert.DoesNotContain("RedirectStandardOutput = $true", script);
    Assert.Contains("$code = $child.ExitCode", script); Assert.Contains("exit $code", script);
    Assert.Contains("%CLAUDE_PROJECT_DIR%/.claude/hooks/guard.py", Encoding.UTF8.GetString(Convert.FromBase64String(
      Regex.Match(script, @"FromBase64String\('([^']+)'\)").Groups[1].Value)));
    Assert.Contains(ai == "Codex" ? ".codex/hooks.json" : ".gemini/settings.json", script);
    Assert.Contains("$directory = $directory.Parent", script);
    Assert.Contains("$env:CLAUDE_PROJECT_DIR = $directory.FullName", script);
    var input = JsonSerializer.Serialize(new { tool_name = tool, hook_event_name = targetEvent, tool_input = new { command = "echo café\nsecond line", count = 7 }, extra = new[] { "keep", "all" } });
    using var translated = JsonDocument.Parse(Translate(script, input));
    var value = translated.RootElement;
    Assert.Equal(expectedTool, value.GetProperty("tool_name").GetString());
    Assert.Equal(sourceEvent, value.GetProperty("hook_event_name").GetString());
    Assert.Equal("echo café\nsecond line", value.GetProperty("tool_input").GetProperty("command").GetString());
    Assert.Equal(7, value.GetProperty("tool_input").GetProperty("count").GetInt32());
    Assert.Equal(new[] { "keep", "all" }, value.GetProperty("extra").EnumerateArray().Select(x => x.GetString()));
  }

  [Theory]
  [InlineData("Stop", "AfterAgent")]
  [InlineData("UserPromptSubmit", "BeforeAgent")]
  [InlineData("PreCompact", "PreCompress")]
  public void Gemini_non_tool_events_are_translated_too(string source, string target)
  {
    var hooks = Assert.IsType<SetupJson.Obj>(SetupJson.Parse(Encoding.UTF8.GetBytes("{\"" + source + "\":[{\"hooks\":[{\"command\":\"echo done\"}]}]}")));
    var groups = AiSetupKeeper.Groups(hooks, "Gemini", new());
    var handler = Assert.Single(SetupJson.ObjectList(Assert.Single(groups[target])["hooks"])!);
    var script = Decode(Assert.IsType<string>(handler["command"]));
    using var translated = JsonDocument.Parse(Translate(script, "{\"hook_event_name\":\"" + target + "\",\"text\":\"unchanged\"}"));
    Assert.Equal(source, translated.RootElement.GetProperty("hook_event_name").GetString());
    Assert.Equal("unchanged", translated.RootElement.GetProperty("text").GetString());
  }
}
