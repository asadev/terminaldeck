using TerminalDeck.Core.Agents;
using TerminalDeck.Core.Mcp;

namespace TerminalDeck.ProjectsAgents.Tests;

public sealed class SessionSettingsStartupTests
{
  [Fact]
  public async Task TheSeatAndSettingsAreDurableBeforeTheSessionGatewayCanStart()
  {
    using var fixture = await Fixture.ReadyAsync();
    var agent = fixture.Agent();
    fixture.Agents.Save(agent with { Options = new(PermissionMode: "plan", ToolsPreferred: ["Read"], ToolsAvoided: ["Write"]) });
    var callbacks = 0;
    var run = await fixture.Agents.StartAsync(new(agent.Id), beforeStart: (plan, _) =>
    {
      callbacks++;
      Assert.Empty(fixture.Gateway.Plans);
      var restored = fixture.ReloadAgents();
      var savedRun = Assert.Single(restored.Runs());
      Assert.Equal(AgentRunState.Starting, savedRun.State);
      Assert.Equal(plan.SessionId, savedRun.SessionId);
      Assert.Equal(plan.SeatKey, savedRun.SeatKey);
      Assert.Equal(plan.AccountId, savedRun.AccountId);
      Assert.Equal("plan", restored.Get(agent.Id).Settings.PermissionMode);
      Assert.Equal(plan.SeatKey, restored.SeatOf(agent.Id).Key);
      var definition = KeeperAgentSessionGateway.Definition(plan);
      Assert.Equal("plan", definition.Permission);
      Assert.Equal(agent.Model, definition.Model);
      Assert.Equal(agent.Effort, definition.Effort);
      Assert.Contains("Read", definition.InitialPrompt);
      Assert.Contains("Write", definition.InitialPrompt);
      Assert.Equal(AiPermissionMode.Plan, plan.Permission);
      return ValueTask.CompletedTask;
    });
    Assert.True(callbacks > 0);
    Assert.Equal(run.SessionId, Assert.Single(fixture.Gateway.Plans).SessionId);
    Assert.Equal(AgentRunState.Running, Assert.Single(fixture.ReloadAgents().Runs()).State);
  }

  [Fact]
  public async Task ALostStartReplyKeepsTheSeatForTheNextApp()
  {
    using var fixture = await Fixture.ReadyAsync();
    var agent = fixture.Agent(); fixture.Gateway.LoseReply = true;
    await Assert.ThrowsAsync<InvalidOperationException>(async () => await fixture.Agents.StartAsync(new(agent.Id)));
    var plan = Assert.Single(fixture.Gateway.Plans);
    var restored = fixture.ReloadAgents(); var run = Assert.Single(restored.Runs());
    Assert.Equal(AgentRunState.Uncertain, run.State);
    Assert.Equal(plan.SessionId, run.SessionId);
    Assert.Equal(plan.SeatKey, run.SeatKey);
    Assert.Equal(agent.Id, restored.SessionFace(run.SessionId)!.Id);
  }
}
