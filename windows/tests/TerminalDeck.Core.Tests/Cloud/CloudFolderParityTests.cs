using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudFolderParityTests
{
  private static readonly string Key = CloudProjectFoldersRules.Key("project-parity");
  private static string PathKey(string path) => Key + "/" + path;
  private static string Project(CloudFolderFixture f, string peer) => Path.Combine(f.Base, peer, "project");
  private static string State(CloudFolderFixture f, string peer) => Path.Combine(f.Base, peer, "data", "project-files");
  private static CloudFolderOwner Owner(CloudFolderFixture f, string peer, string device)
  {
    Directory.CreateDirectory(Project(f, peer));
    var owner = new CloudFolderOwner(device, Path.Combine(f.Base, peer, "unused"), State(f, peer), f.Keeper(peer), () => true,
      CloudFileKind.ProjectFolders, freeDisk: () => 500_000_000_000, now: () => f.Clock.Ms,
      roots: new CloudFolderRoots(new Dictionary<string, string> { [Key] = Project(f, peer) }));
    owner.MarkCloudRead();
    return owner;
  }
  private static void Write(CloudFolderFixture f, string peer, string path, string text, long? at = null) =>
    CloudFolderFixture.WriteAt(Project(f, peer), path, text, at ?? f.Clock.Ms);
  private static string? Text(CloudFolderFixture f, string peer, string path) =>
    File.Exists(CloudFolderDisk.Full(Project(f, peer), path)) ? File.ReadAllText(CloudFolderDisk.Full(Project(f, peer), path)) : null;

  private static IReadOnlyList<CloudOperation> Version(CloudFolderFixture f, string name, string text, string device, long at, params string[] parents)
  {
    var copy = Path.Combine(f.Base, "versions", name, "copy");
    CloudFolderFixture.WriteAt(copy, PathKey("notes/plan.md"), text, at);
    var engine = new CloudFolderEngine(Path.Combine(f.Base, "versions", name, "engine"), copy, device, "I26", "projects", () => f.Clock.Ms);
    engine.SetNextParents(PathKey("notes/plan.md"), parents);
    engine.ReconcileAll();
    return engine.JournalAfter(0).SelectMany(engine.Operations).ToArray();
  }

  private static void Git(string root, params string[] arguments)
  {
    var start = new System.Diagnostics.ProcessStartInfo("git") { UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true };
    start.ArgumentList.Add("-C"); start.ArgumentList.Add(root);
    foreach (var argument in arguments) start.ArgumentList.Add(argument);
    using var process = System.Diagnostics.Process.Start(start)!;
    var output = process.StandardOutput.ReadToEndAsync();
    var error = process.StandardError.ReadToEndAsync();
    Assert.True(process.WaitForExit(120_000)); // For a hang, not for a busy PC: one test adds 2,010 files.
    Assert.Equal(0, process.ExitCode);
    _ = output.GetAwaiter().GetResult(); _ = error.GetAwaiter().GetResult();
  }

  [Fact]
  public async Task Arrival_never_replaces_a_git_tracked_project_file()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/plan.md", "tracked code", f.Clock.Ms - 10_000);
    Git(Project(f, "b"), "init", "--quiet");
    Git(Project(f, "b"), "add", "notes/plan.md");
    var ops = Version(f, "incoming", "cloud text", f.DeviceA, f.Clock.Ms);
    await f.Apply(b, ops, f.DeviceA);
    Assert.Equal("tracked code", Text(f, "b", "notes/plan.md"));
    Assert.NotNull(b.Core().RetainedBytes(b.Describe(ops[0]).ResourceHash));
    Assert.Empty(CloudFolderFixture.Journal(b));
  }

  [Fact]
  public async Task A_root_changed_after_read_is_not_used_by_the_pending_capture()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/plan.md", "original");
    var replacement = Path.Combine(f.Base, "replacement");
    CloudFolderFixture.WriteAt(replacement, "notes/plan.md", "switched", f.Clock.Ms);
    b.AfterReadForTests = _ => b.SetRoots(new Dictionary<string, string> { [Key] = replacement });
    await b.SendNowAsync();
    Assert.Null(b.Core().CurrentVersion(PathKey("notes/plan.md")));
    Assert.Equal("switched", File.ReadAllText(Path.Combine(replacement, "notes", "plan.md")));
  }

  [Fact]
  public async Task An_arrival_keeps_its_original_root_permission_until_the_pass_finishes()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/plan.md", "original", f.Clock.Ms - 10_000);
    var replacement = Path.Combine(f.Base, "replacement");
    CloudFolderFixture.WriteAt(replacement, "notes/plan.md", "switched", f.Clock.Ms - 10_000);
    b.AfterReadForTests = _ => b.SetRoots(new Dictionary<string, string> { [Key] = replacement });
    await f.Apply(b, Version(f, "moving-root", "arrived", f.DeviceA, f.Clock.Ms), f.DeviceA);
    Assert.Equal("switched", File.ReadAllText(Path.Combine(replacement, "notes", "plan.md")));
    b.AfterReadForTests = null;
    await b.LookAsync();
    Assert.Equal("arrived", File.ReadAllText(Path.Combine(replacement, "notes", "plan.md")));
  }

  [Fact]
  public async Task A_file_added_to_git_at_the_final_arrival_write_keeps_its_working_bytes()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/plan.md", "local", f.Clock.Ms - 100_000);
    Git(Project(f, "b"), "init", "--quiet");
    var called = false;
    b.BeforeMutationForTests = _ => { if (!called) { called = true; Git(Project(f, "b"), "add", "notes/plan.md"); } };
    await f.Apply(b, Version(f, "cloud", "arrived", f.DeviceA, f.Clock.Ms), f.DeviceA);
    Assert.True(called);
    Assert.Equal("local", Text(f, "b", "notes/plan.md"));
  }

  [Fact]
  public async Task Every_case_clashing_version_waits_for_a_real_beside_file_across_restart()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/Plan.md", "mine");
    await f.Settle(b);
    b.SetRoots(new Dictionary<string, string>());
    await f.Apply(b, Version(f, "case-one", "first arrival", f.DeviceA, f.Clock.Ms), f.DeviceA);
    await f.Apply(b, Version(f, "case-two", "second arrival", f.DeviceA, f.Clock.Ms + 1), f.DeviceA);
    b = Owner(f, "b", f.DeviceB);
    await b.LookAsync();
    var texts = Directory.EnumerateFiles(Path.Combine(Project(f, "b"), "notes")).Select(File.ReadAllText).Order().ToArray();
    Assert.Equal(new[] { "first arrival", "mine", "second arrival" }, texts);
    await b.LookAsync();
    Assert.Equal(3, Directory.EnumerateFiles(Path.Combine(Project(f, "b"), "notes")).Count());
  }

  [Fact]
  public async Task A_deferred_new_version_reunites_a_Cloud_only_mark_after_its_root_returns()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/plan.md", "only local");
    await f.Settle(b);
    b.SetDeleteRuleGate(() => true);
    var path = PathKey("notes/plan.md");
    await b.DeleteItemsAsync([new(path, "projectFolders", "plan.md")], CloudDeleteScope.Cloud, b.PersonActor());
    var removed = b.Core().JournalAfter(0).Last().Version;
    b.SetRoots(new Dictionary<string, string>());
    await f.Apply(b, Version(f, "reunite", "new cloud text", f.DeviceA, f.Clock.Ms + 1, removed), f.DeviceA);
    Assert.Equal(CloudLocalMark.OnlyOnThisPc, b.LocalMark(path));
    b = Owner(f, "b", f.DeviceB);
    await b.LookAsync();
    Assert.Equal("new cloud text", Text(f, "b", "notes/plan.md"));
    Assert.Null(b.LocalMark(path));
    var kept = b.Versions(path).First(v => v.Sha256 == CloudFolderFixture.Hash("only local"));
    Assert.Equal("only local", File.ReadAllText(b.Openable(path, kept.Sha256)!));
  }

  [Fact]
  public async Task A_case_only_local_rename_and_edit_are_captured_in_the_same_look()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    Write(f, "b", "notes/Plan.md", "before rename");
    await f.Settle(b);
    var folder = Path.Combine(Project(f, "b"), "notes");
    File.Move(Path.Combine(folder, "Plan.md"), Path.Combine(folder, "rename.tmp"));
    File.Move(Path.Combine(folder, "rename.tmp"), Path.Combine(folder, "plan.md"));
    Write(f, "b", "notes/plan.md", "edited after rename");
    await b.SendNowAsync();
    Assert.Equal(CloudFolderFixture.Hash("edited after rename"), b.Core().CurrentVersion(PathKey("notes/plan.md"))?.RawHash);
    Assert.Equal("edited after rename", File.ReadAllText(CloudFolderDisk.Full(b.CopyRoot, PathKey("notes/plan.md"))));
  }

  [Fact]
  public async Task More_than_a_batch_of_blocked_arrivals_yield_to_the_next_usable_file()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    for (var i = 0; i < 2_010; i++) Write(f, "b", $"notes/a{i:D4}.md", "tracked");
    Git(Project(f, "b"), "init", "--quiet");
    Git(Project(f, "b"), "add", "notes");
    b.SetRoots(new Dictionary<string, string>());
    await f.Apply(b, Version(f, "usable", "usable", f.DeviceA, f.Clock.Ms), f.DeviceA);
    // A durable queue made before these old arrivals' paths became tracked by Git.
    var stateFile = Path.Combine(State(f, "b"), "folder.json");
    var json = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(stateFile))!.AsObject();
    var waiting = json["Arrived"]!.AsArray();
    for (var i = 0; i < 2_010; i++) waiting.Add(PathKey($"notes/a{i:D4}.md"));
    File.WriteAllText(stateFile, json.ToJsonString());
    b = Owner(f, "b", f.DeviceB);
    await b.LookAsync(); await b.LookAsync();
    Assert.Equal("usable", Text(f, "b", "notes/plan.md"));
    Assert.Equal("tracked", Text(f, "b", "notes/a0000.md"));
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task A_transitive_equal_time_descendant_wins_through_a_retained_or_late_middle_version(bool late)
  {
    using var f = new CloudFolderFixture();
    const string high = "ffffffff-ffff-4fff-8fff-ffffffffffff", low = "00000000-0000-4000-8000-000000000001";
    var b = Owner(f, "b", f.DeviceB);
    var first = Version(f, "one", "one", high, f.Clock.Ms, Guid.NewGuid().ToString("D"));
    var v1 = b.Describe(first[0]).Version;
    var middle = Version(f, "two", "two", low, f.Clock.Ms, v1);
    var v2 = b.Describe(middle[0]).Version;
    var third = Version(f, "three", "three", low, f.Clock.Ms, v2);
    await f.Apply(b, first, high);
    // The middle bytes can be retained without ever having been placed in the working project.
    if (!late) foreach (var op in middle) b.Core().Apply(b.Describe(op), (_, _) => new(false, "history"));
    await f.Apply(b, third, low);
    if (late) await f.Apply(b, middle, low);
    Assert.Equal("three", Text(f, "b", "notes/plan.md"));
    Assert.Contains(b.Versions(PathKey("notes/plan.md")), v => v.Sha256 == CloudFolderFixture.Hash("one"));
  }

  [Fact]
  public async Task A_late_ancestor_never_replaces_its_descendant_even_with_a_later_clock()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    var first = Version(f, "ancestor", "ancestor", f.DeviceA, f.Clock.Ms);
    var parent = b.Describe(first[0]).Version;
    var child = Version(f, "child", "child", f.DeviceA, f.Clock.Ms - 1, parent);
    await f.Apply(b, child, f.DeviceA);
    await f.Apply(b, first, f.DeviceA);
    Assert.Equal("child", Text(f, "b", "notes/plan.md"));
    Assert.Contains(b.Versions(PathKey("notes/plan.md")), v => v.Sha256 == CloudFolderFixture.Hash("ancestor"));
  }

  [Fact]
  public async Task Every_losing_arrival_remains_openable_after_further_conflicts()
  {
    using var f = new CloudFolderFixture();
    var b = Owner(f, "b", f.DeviceB);
    await f.Apply(b, Version(f, "winner", "newest", f.DeviceA, f.Clock.Ms), f.DeviceA);
    for (var i = 1; i <= 3; i++)
      await f.Apply(b, Version(f, "loser-" + i, "older " + i, f.DeviceA, f.Clock.Ms - 4_000 + i, Guid.NewGuid().ToString("D")), f.DeviceA);
    Assert.Equal("newest", Text(f, "b", "notes/plan.md"));
    for (var i = 1; i <= 3; i++)
    {
      var hash = CloudFolderFixture.Hash("older " + i);
      Assert.Contains(b.Versions(PathKey("notes/plan.md")), v => v.Sha256 == hash);
      Assert.Equal("older " + i, File.ReadAllText(b.Openable(PathKey("notes/plan.md"), hash)!));
    }
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task Reset_project_state_compares_both_sides_by_time_and_keeps_the_loser(bool wholeState)
  {
    using var f = new CloudFolderFixture();
    var a = Owner(f, "a", f.DeviceA);
    Write(f, "a", "notes/plan.md", "cloud first");
    await f.Settle(a);
    f.Clock.Advance(10_000);
    Write(f, "a", "notes/plan.md", "cloud second");
    await a.SendNowAsync();
    var b = Owner(f, "b", f.DeviceB);
    f.Clock.Advance(10_000);
    Write(f, "b", "notes/plan.md", "newer local");
    if (wholeState) Directory.Delete(State(f, "b"), true);
    else File.Delete(Path.Combine(State(f, "b"), "folder.json"));
    b = Owner(f, "b", f.DeviceB);
    var ops = CloudFolderFixture.Journal(a).Where(o => a.Describe(o).Version == a.Core().CurrentVersion(PathKey("notes/plan.md"))!.Version).ToArray();
    await f.Apply(b, ops, f.DeviceA);
    Assert.Equal("newer local", Text(f, "b", "notes/plan.md"));
    Assert.Contains(b.Versions(PathKey("notes/plan.md")), v => v.Sha256 == CloudFolderFixture.Hash("cloud second"));
    await f.Send(b, f.DeviceB, a, new CloudFolderCursor());
    Assert.Equal("newer local", Text(f, "a", "notes/plan.md"));
  }
}
