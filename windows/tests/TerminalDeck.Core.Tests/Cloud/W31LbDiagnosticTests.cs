using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbDiagnosticTests
{
  [Fact]
  public void An_unwatched_project_is_said_once_and_its_recovery_once()
  {
    using var f = new CloudFolderFixture(); var lines = new List<string>();
    var key = CloudProjectFoldersRules.Key("watch-project"); var root = Path.Combine(f.Base, "missing");
    var owner = new CloudFolderOwner(f.DeviceA, Path.Combine(f.Base, "unused"), Path.Combine(f.Base, "state"), f.Keeper("watch"), () => true,
      CloudFileKind.ProjectFolders, () => 500_000_000_000, () => f.Clock.Ms, lines.Add, new CloudFolderRoots(new Dictionary<string, string> { [key] = root }));
    try
    {
      owner.StartWatching(); owner.StopWatching(); owner.StartWatching();
      Assert.Single(lines, l => l.Contains("no file events", StringComparison.Ordinal));
      var next = Path.Combine(f.Base, "ready"); Directory.CreateDirectory(next);
      owner.SetRoots(new Dictionary<string, string> { [key] = next });
      Assert.Single(lines, l => l.Contains("watched again", StringComparison.Ordinal));
    }
    finally { owner.StopWatching(); }
  }

  [Fact]
  public async Task A_waiting_arrival_reports_once_then_reports_when_its_folder_returns()
  {
    using var f = new CloudFolderFixture(); var lines = new List<string>();
    var key = CloudProjectFoldersRules.Key("waiting-project"); var path = key + "/notes/plan.md";
    var copy = Path.Combine(f.Base, "source"); CloudFolderFixture.WriteAt(copy, path, "arrived", f.Clock.Ms);
    var engine = new CloudFolderEngine(Path.Combine(f.Base, "source-state"), copy, f.DeviceA, "I26", "projects", () => f.Clock.Ms);
    engine.ReconcileAll();
    var owner = new CloudFolderOwner(f.DeviceB, Path.Combine(f.Base, "unused"), Path.Combine(f.Base, "state"), f.Keeper("wait"), () => true,
      CloudFileKind.ProjectFolders, () => 500_000_000_000, () => f.Clock.Ms, lines.Add, new CloudFolderRoots(new Dictionary<string, string>()));
    owner.MarkCloudRead();
    await f.Apply(owner, engine.JournalAfter(0).SelectMany(engine.Operations).ToArray(), f.DeviceA);
    await owner.LookAsync();
    Assert.Single(lines, line => line.Contains("keeps waiting", StringComparison.Ordinal));
    var folder = Path.Combine(f.Base, "project"); Directory.CreateDirectory(folder);
    owner.SetRoots(new Dictionary<string, string> { [key] = folder }); await owner.LookAsync();
    Assert.Equal("arrived", File.ReadAllText(Path.Combine(folder, "notes", "plan.md")));
    Assert.Single(lines, line => line.Contains("in step again", StringComparison.Ordinal));
  }
}
