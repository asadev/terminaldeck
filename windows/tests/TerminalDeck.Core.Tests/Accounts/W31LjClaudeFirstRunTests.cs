using System.Text.Json;
using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;
using TerminalDeck.Core.Tests.Sessions;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class W31LjClaudeFirstRunTests : IDisposable
{
  private readonly string root = Path.Combine(OperatingSystem.IsMacOS() && Path.GetTempPath().StartsWith("/var/", StringComparison.Ordinal) ? "/private" + Path.GetTempPath() : Path.GetTempPath(), "td-first-run-test-" + Guid.NewGuid().ToString("N"));
  private string Home => Path.Combine(root, "accounts", "1234567890abcdef1234567890abcdef", "claude");
  private string Config => Path.Combine(Home, ".claude.json");

  [Fact]
  public void An_app_managed_new_account_skips_onboarding_and_is_unchanged_the_second_time()
  {
    _ = AccountEnvironment.Apply("claude", Home, new Dictionary<string, string>());
    var bytes = File.ReadAllBytes(Config);
    using var json = JsonDocument.Parse(bytes); Assert.True(json.RootElement.GetProperty("hasCompletedOnboarding").GetBoolean());
    Assert.Equal("dark", json.RootElement.GetProperty("theme").GetString()); Assert.Equal(2, json.RootElement.EnumerateObject().Count()); Assert.Null(ClaudeFirstRun.Prepare(Home));
    Assert.Equal(bytes, File.ReadAllBytes(Config));
  }

  [Theory]
  [InlineData("{ \"hasCompletedOnboarding\" : false, \"theme\":\"light\", \"large\":12345678901234567890, \"nested\": {\"hasCompletedOnboarding\":false} }")]
  [InlineData("{ \"hasCompletedOnboarding\" : null, \"theme\":\"light\", \"other\":[1,2,3] }")]
  [InlineData("{ \"other\": \"keep spacing\", \"theme\":\"light\" }\n")]
  public void The_small_edit_keeps_every_unrelated_byte(string before)
  {
    Directory.CreateDirectory(Home); File.WriteAllText(Config, before);
    Assert.Equal("updated", ClaudeFirstRun.Prepare(Home));
    var after = File.ReadAllText(Config);
    if (before.Contains("\"hasCompletedOnboarding\" : false", StringComparison.Ordinal))
      Assert.Equal(before.Replace("\"hasCompletedOnboarding\" : false", "\"hasCompletedOnboarding\" : true", StringComparison.Ordinal), after);
    else if (before.Contains("\"hasCompletedOnboarding\" : null", StringComparison.Ordinal))
      Assert.Equal(before.Replace("\"hasCompletedOnboarding\" : null", "\"hasCompletedOnboarding\" : true", StringComparison.Ordinal), after);
    else Assert.Equal(before.Replace("}", ",\n  \"hasCompletedOnboarding\": true\n}", StringComparison.Ordinal), after);
    using var json = JsonDocument.Parse(after); Assert.True(json.RootElement.GetProperty("hasCompletedOnboarding").GetBoolean());
    Assert.Empty(Directory.EnumerateFiles(Home, "*.td-*"));
  }

  [Theory]
  [InlineData("{broken", "unreadable")]
  [InlineData("{\"hasCompletedOnboarding\":false,\"hasCompletedOnboarding\":false}", "unreadable")]
  public void Corrupt_or_ambiguous_config_is_left_whole(string before, string reason)
  {
    Directory.CreateDirectory(Home); File.WriteAllText(Config, before);
    Assert.Equal(reason, ClaudeFirstRun.Prepare(Home)); Assert.Equal(before, File.ReadAllText(Config));
  }

  [Fact]
  public void A_claude_lock_or_a_personal_login_home_is_never_touched()
  {
    Directory.CreateDirectory(Home); File.WriteAllText(Config, "{}"); Directory.CreateDirectory(Config + ".lock");
    Assert.Equal("locked", ClaudeFirstRun.Prepare(Home)); Assert.Equal("{}", File.ReadAllText(Config));
    var personal = Path.Combine(root, "personal", ".claude"); Assert.Null(ClaudeFirstRun.Prepare(personal)); Assert.False(Directory.Exists(personal));
    var remembered = Path.Combine(root, "accounts", AccountHomes.ExistingLogin, "claude");
    Assert.Null(ClaudeFirstRun.Prepare(remembered)); Assert.False(Directory.Exists(remembered));
  }

  [Fact]
  public void A_terminal_key_is_explicitly_selected_without_writing_any_key_or_suffix_in_the_settings_argument()
  {
    const string synthetic = "synthetic-test-key-with-a-distinct-ending";
    var plan = ApiAccountEnvironment.Build("claude", new(ApiKinds.Anthropic), synthetic, "auto", terminalHelper: true);
    Assert.False(plan.Variables.ContainsKey("ANTHROPIC_API_KEY"));
    Assert.True(plan.Variables[ApiAccountEnvironment.ClaudeHelperVariable] == synthetic);
    Assert.Equal("--settings", plan.Arguments[0]);
    using var json = JsonDocument.Parse(plan.Arguments[1]);
    Assert.Equal("", json.RootElement.GetProperty("env").GetProperty("ANTHROPIC_API_KEY").GetString());
    Assert.True(json.RootElement.GetProperty("skipAutoPermissionPrompt").GetBoolean());
    Assert.Contains("$env:INPUT_ANTHROPIC_API_KEY", json.RootElement.GetProperty("apiKeyHelper").GetString());
    Assert.DoesNotContain(synthetic, plan.Arguments[1]); Assert.DoesNotContain(synthetic[^20..], plan.Arguments[1]);
    var cleaned = AccountEnvironment.Apply("codex", "synthetic-home", plan.Variables);
    Assert.False(cleaned.ContainsKey(ApiAccountEnvironment.ClaudeHelperVariable));
    Assert.Empty(ApiAccountEnvironment.Build("claude", new(ApiKinds.AnthropicToken), synthetic).Arguments);
  }

  [Fact]
  public void A_private_config_keeps_its_file_permissions_after_the_atomic_edit()
  {
    if (OperatingSystem.IsWindows()) return; // Windows ReplaceFile retains the destination ACL.
    Directory.CreateDirectory(Home); File.WriteAllText(Config, "{}");
    var mode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
    File.SetUnixFileMode(Config, mode);
    Assert.Equal("updated", ClaudeFirstRun.Prepare(Home)); Assert.Equal(mode, File.GetUnixFileMode(Config));
  }

  [Fact]
  public void An_explicit_launch_approves_only_its_exact_folder_and_keeps_the_other_projects_bytes()
  {
    Directory.CreateDirectory(Home);
    const string other = "\"other-project\": { \"hasTrustDialogAccepted\": false, \"large\":12345678901234567890 }";
    File.WriteAllText(Config, "{\"theme\":\"light\",\"projects\":{" + other + "}}");
    var chosen = Path.Combine(root, "work", "chosen");
    Assert.Equal("updated", ClaudeFirstRun.Prepare(Home, chosen, "dark"));
    var text = File.ReadAllText(Config); Assert.Contains(other, text);
    using var document = JsonDocument.Parse(text);
    Assert.Equal("light", document.RootElement.GetProperty("theme").GetString());
    var projects = document.RootElement.GetProperty("projects");
    Assert.Equal(2, projects.EnumerateObject().Count()); Assert.True(projects.GetProperty(ClaudeFirstRun.ProjectKey(chosen)).GetProperty("hasTrustDialogAccepted").GetBoolean());
    Assert.False(projects.TryGetProperty(ClaudeFirstRun.ProjectKey(Path.Combine(root, "work")), out _));
    using var settings = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(Home, "settings.json"))); // Ask/Plan make no auto opt-in.
    Assert.Equal("default", Assert.Single(settings.RootElement.EnumerateObject()).Value.GetString());
  }

  [Theory]
  [InlineData("ask")]
  [InlineData("plan")]
  [InlineData("auto")]
  public void Only_explicit_automatic_adds_its_consent_flag_and_no_mode_is_changed(string mode)
  {
    Directory.CreateDirectory(Home); var settings = Path.Combine(Home, "settings.json");
    const string unchanged = "\"permissions\": { \"defaultMode\": \"plan\", \"deny\": [\"Read(private)\"] }";
    File.WriteAllText(settings, "{" + unchanged + "}");
    var before = File.ReadAllText(settings);
    ClaudeFirstRun.Prepare(Home, Path.Combine(root, "chosen"), "light", automatic: mode == "auto");
    var after = File.ReadAllText(settings); Assert.Contains(unchanged, after);
    using var document = JsonDocument.Parse(after);
    Assert.Equal("plan", document.RootElement.GetProperty("permissions").GetProperty("defaultMode").GetString());
    if (mode == "auto") Assert.True(document.RootElement.GetProperty("skipAutoPermissionPrompt").GetBoolean());
    else { Assert.Equal(before.Replace("}}", "},\n  \"tui\": \"default\"\n}", StringComparison.Ordinal), after); Assert.False(document.RootElement.TryGetProperty("skipAutoPermissionPrompt", out _)); }
  }

  [Theory]
  [InlineData("{\"tui\":\"fullscreen\"}")]
  [InlineData("{\"tui\": null, \"hooks\":{}}")]
  [InlineData("{broken")]
  public void The_renderer_offer_is_answered_only_when_nothing_is_saved_and_never_stops_a_start(string saved)
  {
    Directory.CreateDirectory(Home); var settings = Path.Combine(Home, "settings.json"); File.WriteAllText(settings, saved);
    Assert.Equal("created", ClaudeFirstRun.Prepare(Home)); Assert.Equal(saved, File.ReadAllText(settings)); Assert.Null(ClaudeFirstRun.Prepare(Home));
    if (saved == "{broken") Assert.Equal("unreadable", ClaudeFirstRun.Prepare(Home, automatic: true));
  }

  [Fact]
  public void The_persons_own_login_gets_no_folder_name_so_claude_finds_who_is_signed_in()
  {
    var profile = Path.Combine(root, "person"); var own = Path.Combine(profile, ".claude"); Directory.CreateDirectory(own);
    var inherited = new Dictionary<string, string> { ["USERPROFILE"] = profile, ["CLAUDE_CONFIG_DIR"] = "another", ["CLAUDE_CODE_GIT_BASH_PATH"] = "D:/Git/bin/bash.exe", ["ANTHROPIC_API_KEY"] = "synthetic" };
    const string login = "{\"oauthAccount\":{\"emailAddress\":\"made.up@example.test\"}}";
    void Check(bool named)
    {
      var environment = AccountEnvironment.Apply("claude", own, inherited);
      Assert.Equal(named ? own : null, environment.GetValueOrDefault("CLAUDE_CONFIG_DIR"));
      Assert.Equal("D:/Git/bin/bash.exe", environment["CLAUDE_CODE_GIT_BASH_PATH"]); Assert.False(environment.ContainsKey("ANTHROPIC_API_KEY"));
    }
    Check(false); // Nobody signed in yet.
    File.WriteAllText(Path.Combine(own, ".claude.json"), "{\"oauthAccount\":null}"); Check(false);
    File.WriteAllText(Path.Combine(own, ".claude.json"), login); Check(true); // Signed in by an earlier version of the app.
    File.WriteAllText(Path.Combine(profile, ".claude.json"), login); Check(false);
    Assert.False(File.Exists(Path.Combine(own, "settings.json"))); // Personal files are read, never written.
    Assert.Equal(Home, AccountEnvironment.Apply("claude", Home, inherited)["CLAUDE_CONFIG_DIR"]);
  }

  [Fact]
  public async Task Keeper_owned_task_and_recovery_launches_prepare_the_same_selected_account_before_starting()
  {
    var chosen = Path.Combine(root, "work", "chosen");
    var process = new FakeProcessKeeper
    {
      BeforeStart = definition =>
      {
        using var config = JsonDocument.Parse(File.ReadAllBytes(Config));
        Assert.True(config.RootElement.GetProperty("projects").GetProperty(ClaudeFirstRun.ProjectKey(chosen)).GetProperty("hasTrustDialogAccepted").GetBoolean());
        using var settings = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(Home, "settings.json")));
        Assert.True(settings.RootElement.GetProperty("skipAutoPermissionPrompt").GetBoolean());
        Assert.Equal("auto", definition.Definition.Permission);
      }
    };
    var keeper = new SessionKeeper(new MemoryState<SessionLedger>(), process, new ConversationFiles(AppDataRoot.Explicit(root)));
    var started = await keeper.CreateAsync(new(Guid.NewGuid().ToString(), "claude", chosen, "Synthetic", "1234567890abcdef1234567890abcdef", "1234567890abcdef1234567890abcdef", Permission: "auto"));
    Assert.Equal(SessionState.Running, started.State);
  }

  [Theory]
  [InlineData("C:\\work\\selected\\child\\..\\", "C:/work/selected")]
  [InlineData("C:/work/selected/./", "C:/work/selected")]
  public void Windows_project_keys_follow_claudes_normalized_forward_slash_schema(string selected, string expected) =>
    Assert.Equal(expected, ClaudeFirstRun.ProjectKey(selected));

  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }
}
