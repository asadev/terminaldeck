using System.Text.Json;
using TerminalDeck.Core.Accounts;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class W31LlCredentialPolicyTests
{
  [Theory]
  [InlineData(ApiKinds.Anthropic)]
  [InlineData(ApiKinds.AnthropicToken)]
  public void Both_account_kinds_select_the_separate_child_filter_without_forcing_a_mode(string kind)
  {
    var plan = ApiAccountEnvironment.Build("claude", new(kind), "fixture");
    Assert.True(plan.Variables.TryGetValue("CLAUDE_CODE_ENTRYPOINT", out var entry) && entry == "local-agent");
    Assert.True(plan.Variables.TryGetValue("CLAUDE_CODE_MCP_ALLOWLIST_ENV", out var policy) && policy == "0");
    Assert.False(plan.Variables.ContainsKey("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"));
    Assert.False(plan.Variables.ContainsKey(ApiAccountEnvironment.CompatibleKeyVariable));
  }

  [Fact]
  public void An_inherited_private_copy_is_removed_before_the_next_account_is_applied()
  {
    var inherited = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
    {
      ["INPUT_ANTHROPIC_API_KEY"] = "fixture", ["input_anthropic_auth_token"] = "fixture",
      ["ANTHROPIC_API_KEY"] = "fixture", ["ANTHROPIC_AUTH_TOKEN"] = "fixture",
      [ApiAccountEnvironment.CompatibleKeyVariable] = "fixture", ["CLAUDE_CODE_ENTRYPOINT"] = "inherited",
      ["CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"] = "1", ["PATH"] = "keep"
    };
    var clean = AccountEnvironment.Apply("claude", "synthetic-home", inherited);
    Assert.Equal("keep", clean["PATH"]);
    Assert.Equal(2, clean.Count);
    Assert.Equal(8, inherited.Count);
  }

  [Fact]
  public void An_unspecified_mode_does_not_add_Auto_consent_to_helper_settings()
  {
    var plan = ApiAccountEnvironment.Build("claude", new(ApiKinds.Anthropic), "fixture", terminalHelper: true);
    using var settings = JsonDocument.Parse(plan.Arguments[1]);
    Assert.False(settings.RootElement.TryGetProperty("skipAutoPermissionPrompt", out _));
  }

  [Theory]
  [InlineData(null)]
  [InlineData("ask")]
  [InlineData("plan")]
  [InlineData("auto")]
  public void A_terminal_helper_uses_only_the_private_variable_and_only_explicit_Auto_consent(string? mode)
  {
    var sentinel = Guid.NewGuid().ToString("N");
    var plan = ApiAccountEnvironment.Build("claude", new(ApiKinds.Anthropic), sentinel, mode, terminalHelper: true);
    Assert.True(plan.Variables.ContainsKey(ApiAccountEnvironment.ClaudeHelperVariable));
    Assert.False(plan.Variables.ContainsKey("ANTHROPIC_API_KEY"));
    Assert.False(plan.Variables.ContainsKey("ANTHROPIC_AUTH_TOKEN"));
    Assert.False(plan.Variables.ContainsKey(ApiAccountEnvironment.CompatibleKeyVariable));
    Assert.Equal("--settings", plan.Arguments[0]);
    Assert.DoesNotContain(plan.Arguments, argument => argument.Contains(sentinel, StringComparison.Ordinal));
    using var settings = JsonDocument.Parse(plan.Arguments[1]);
    Assert.Equal(mode == "auto", settings.RootElement.TryGetProperty("skipAutoPermissionPrompt", out _));
    var env = settings.RootElement.GetProperty("env");
    Assert.Equal("", env.GetProperty("ANTHROPIC_API_KEY").GetString());
    Assert.Equal("", env.GetProperty("ANTHROPIC_AUTH_TOKEN").GetString());
    Assert.Equal("", env.GetProperty("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB").GetString());
    Assert.Equal("local-agent", env.GetProperty("CLAUDE_CODE_ENTRYPOINT").GetString());
    Assert.Equal("0", env.GetProperty("CLAUDE_CODE_MCP_ALLOWLIST_ENV").GetString());
    Assert.False(env.TryGetProperty(ApiAccountEnvironment.ClaudeHelperVariable, out _));
    Assert.Contains("$env:" + ApiAccountEnvironment.ClaudeHelperVariable, settings.RootElement.GetProperty("apiKeyHelper").GetString());
  }

  [Theory]
  [InlineData(ApiKinds.Anthropic)]
  [InlineData(ApiKinds.AnthropicToken)]
  public void Direct_and_chat_launches_keep_their_matching_authentication_route(string kind)
  {
    var plan = ApiAccountEnvironment.Build("claude", new(kind), "fixture");
    Assert.Empty(plan.Arguments);
    Assert.True(plan.Variables.ContainsKey(kind == ApiKinds.Anthropic ? "ANTHROPIC_API_KEY" : "ANTHROPIC_AUTH_TOKEN"));
    Assert.False(plan.Variables.ContainsKey(ApiAccountEnvironment.ClaudeHelperVariable));
    Assert.False(plan.Variables.ContainsKey(ApiAccountEnvironment.CompatibleKeyVariable));
    Assert.Empty(ApiAccountEnvironment.Build("claude", new(ApiKinds.AnthropicToken), "fixture", "auto", terminalHelper: true).Arguments);
  }
}
