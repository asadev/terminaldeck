using TerminalDeck.Core.Accounts;

namespace TerminalDeck.Core.Tests.Accounts;

public sealed class W31LjPermissionsTests
{
  [Theory]
  [InlineData(ApiKinds.Anthropic, "ANTHROPIC_API_KEY")]
  [InlineData(ApiKinds.AnthropicToken, "ANTHROPIC_AUTH_TOKEN")]
  public void A_top_level_claude_key_launch_does_not_force_the_explicit_permission_mode_back_to_default(string kind, string variable)
  {
    var plan = ApiAccountEnvironment.Build("claude", new(kind), "synthetic-key-for-test");
    Assert.Equal("synthetic-key-for-test", plan.Variables[variable]);
    Assert.False(plan.Variables.ContainsKey("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"));
    var cleaned = AccountEnvironment.Apply("claude", "synthetic-account-home", new Dictionary<string, string> { ["CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"] = "1" });
    Assert.False(cleaned.ContainsKey("CLAUDE_CODE_SUBPROCESS_ENV_SCRUB"));
  }
}
