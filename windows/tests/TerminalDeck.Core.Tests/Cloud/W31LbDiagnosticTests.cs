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

  // Only the part below the project's own folder says whether a change is a build's: a project that itself lies in C:\code\build is
  // told of its changes like any other (on the Mac the whole path was looked at).
  [Fact]
  public async Task A_project_inside_a_folder_named_code_or_build_gets_its_file_events()
  {
    using var f = new CloudFolderFixture(); var key = CloudProjectFoldersRules.Key("inside-code"); var root = Path.Combine(f.Base, "code", "build", "dist", "Project");
    Directory.CreateDirectory(Path.Combine(root, "node_modules")); Directory.CreateDirectory(Path.Combine(root, "notes"));
    var owner = new CloudFolderOwner(f.DeviceA, Path.Combine(f.Base, "unused"), Path.Combine(f.Base, "state"), f.Keeper("watch"), () => true,
      CloudFileKind.ProjectFolders, () => 500_000_000_000, () => f.Clock.Ms, _ => { }, new CloudFolderRoots(new Dictionary<string, string> { [key] = root }));
    var dirty = typeof(CloudFolderOwner).GetField("dirty", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)!;
    try
    {
      owner.StartWatching(); await Task.Delay(300); dirty.SetValue(owner, false);
      File.WriteAllText(Path.Combine(root, "node_modules", "made.js"), "x"); await Task.Delay(700); Assert.False((bool)dirty.GetValue(owner)!);
      File.WriteAllText(Path.Combine(root, "notes", "plan.md"), "x");
      for (var wait = 0; wait < 50 && !(bool)dirty.GetValue(owner)!; wait++) await Task.Delay(100);
      Assert.True((bool)dirty.GetValue(owner)!);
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
