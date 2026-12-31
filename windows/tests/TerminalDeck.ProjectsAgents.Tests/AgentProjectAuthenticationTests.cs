using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Agents;
using TerminalDeck.Core.Projects;

namespace TerminalDeck.ProjectsAgents.Tests;

public sealed class AgentProjectAuthenticationTests
{
  [Theory]
  [InlineData("terminal")]
  [InlineData("chat")]
  public async Task AProjectWithItsOwnAuthenticationStartsWithTheSelectedAccountAndHome(string mode)
  {
    using var f = await Fixture.ReadyAsync();
    var account = f.Accounts.Default("claude")!;
    f.Providers.Single(p => p.Provider == "claude").SignedIn = false;
    await f.Accounts.RefreshAsync(account.Id);
    var agent = f.Agent(); f.Agents.Save(agent with { Provider = "claude", AccountId = account.Id });
    Directory.CreateDirectory(Path.Combine(f.Home, ".claude"));
    await File.WriteAllTextAsync(Path.Combine(f.Home, ".claude", "settings.json"), """{"apiKeyHelper":"synthetic-key-helper"}""");

    var run = await f.Agents.StartAsync(new(agent.Id, Mode: mode));

    var plan = Assert.Single(f.Gateway.Plans);
    Assert.Equal(AgentRunState.Running, run.State);
    Assert.Equal(account.Id, plan.AccountId);
    Assert.Equal(account.HomeId, plan.AccountHome);
    Assert.Equal(ProjectPaths.Normalize(f.Home), plan.Folder);
    Assert.False(f.Accounts.Get(account.Id).SignedIn);
  }

  [Fact]
  public async Task AProjectWithoutAuthenticationStillOffersSignInBeforeStarting()
  {
    using var f = await Fixture.ReadyAsync();
    var account = f.Accounts.Default("claude")!;
    f.Providers.Single(p => p.Provider == "claude").SignedIn = false;
    await f.Accounts.RefreshAsync(account.Id);
    var agent = f.Agent(); f.Agents.Save(agent with { Provider = "claude", AccountId = account.Id });

    var error = await Assert.ThrowsAsync<SignInRequiredException>(async () => await f.Agents.StartAsync(new(agent.Id)));

    Assert.Contains("sign in", error.Message, StringComparison.OrdinalIgnoreCase);
    Assert.Empty(f.Gateway.Plans);
    Assert.Empty(f.Agents.Runs());
  }
}
