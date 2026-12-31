using TerminalDeck.Core.Agents;
using TerminalDeck.Core.Projects;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Agents;

public sealed class TeamImportTests : IDisposable
{
  private readonly string temp = Path.Combine(Path.GetTempPath(), "td-team-import-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { try { Directory.Delete(temp, true); } catch (IOException) { } }

  private (ProjectService, AgentService) Open(AppDataRoot root)
  {
    var projects = new ProjectService(new JsonStateStore<ProjectState>(root, "projects"), new LocalProjectFolders(root));
    return (projects, new AgentService(new JsonStateStore<AgentState>(root, "agents"), projects, new AgentInstructions(root)));
  }

  [Fact]
  public void ImportsEachTeamUnderItsOwnProjectAndIsSafeToRepeat()
  {
    var root = AppDataRoot.Explicit(Path.Combine(temp, "data"));
    var ileaf = Directory.CreateDirectory(Path.Combine(temp, "Claude-ileaf")).FullName;
    var imaple = Directory.CreateDirectory(Path.Combine(temp, "imaplecrm")).FullName;
    var json = $$"""
    { "projects": [
      { "id": "ileaf", "name": "iLeaf", "folders": [{{System.Text.Json.JsonSerializer.Serialize(ileaf)}}], "colour": "teal",
        "lead": { "role": "lead", "name": "Captain", "icon": "emoji:⚓@teal", "instructions": "Run the iLeaf team.", "card": "Lead card" },
        "agents": [
          { "role": "access", "name": "Access & Roles", "model": "opus", "icon": "shield@teal", "instructions": "Own access.", "card": "Access card", "notes": "Access notes" },
          { "role": "tester", "name": "Tester", "model": "sonnet", "notes": "{{new string('x', 130_000)}}" } ] },
      { "id": "imaple-crm", "name": "iMaple CRM", "folders": [{{System.Text.Json.JsonSerializer.Serialize(imaple)}}],
        "lead": { "role": "lead", "name": "Orbit" },
        "agents": [ { "role": "access", "name": "Access & Roles", "model": "opus", "card": "iMaple access card" } ] } ] }
    """;
    var (projects, agents) = Open(root);
    TeamImport.Apply(projects, agents, TeamImport.Read(json));

    (projects, agents) = Open(root);   // read back from disk, as the app would
    Assert.Equal("agent:ileaf-lead", projects.Get("ileaf").Lead);
    Assert.Equal("agent:imaple-crm-lead", projects.Get("imaple-crm").Lead);
    var access = agents.Get("ileaf-access");
    Assert.Equal(("ileaf", "ileaf-lead", "opus", "shield@teal"), (access.ProjectId, access.ReportsTo, access.Model, access.Icon));
    Assert.Equal("Own access.", agents.ReadInstructions("ileaf-access"));
    Assert.Equal("imaple-crm", agents.Get("imaple-crm-access").ProjectId);
    Assert.Equal("Access card", agents.Seats().Single(s => s.SeatKey == "role:ileaf/access").Card);
    Assert.Equal("Lead card", agents.Seats().Single(s => s.SeatKey == "lead:ileaf").Card);
    Assert.Equal("iMaple access card", agents.Seats().Single(s => s.SeatKey == "role:imaple-crm/access").Card);
    Assert.True(agents.Seats().Single(s => s.SeatKey == "role:ileaf/tester").Notes.Length <= 128_000);
    Assert.Single(agents.OrgChart().Single(n => n.Agent.Id == "ileaf-lead").Reports, r => r.Agent.Id == "ileaf-access");

    agents.SaveSeatMemory("role:ileaf/access", "Edited by Umer", "");
    var again = TeamImport.Apply(projects, agents, TeamImport.Read(json));
    Assert.Equal(5, agents.List().Count);
    Assert.Equal(3, projects.List().Count);   // two projects plus Independent
    Assert.Equal("Edited by Umer", agents.Seats().Single(s => s.SeatKey == "role:ileaf/access").Card);
    Assert.Contains(again, l => l.Contains("agent kept: Access & Roles"));
  }
}
