using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LbBootIdleTests
{
  [Fact]
  public void Fixed_instruction_name_patterns_are_prepared_once()
  {
    foreach (var kind in Enum.GetValues<CloudBootFilesPlaceKind>())
    {
      Assert.Same(CloudBootFilesFormat.Files(kind), CloudBootFilesFormat.Files(kind));
      Assert.Same(CloudBootFilesFormat.Folders(kind), CloudBootFilesFormat.Folders(kind));
      Assert.Same(CloudBootFilesFormat.SetupFiles(kind), CloudBootFilesFormat.SetupFiles(kind));
    }
  }

  [Fact]
  public void Cached_name_verdicts_expire_when_the_source_or_rules_change_and_links_still_stay_out()
  {
    using var f = new CloudFolderFixture(); var root = Path.Combine(f.Base, "project"); Directory.CreateDirectory(root);
    var file = Path.Combine(root, "CLAUDE.md"); File.WriteAllText(file, "rules");
    var cache = new CloudBootFilesNameCache(); var places = new Dictionary<string, string> { ["p"] = root };
    cache.Prepare(places, "rules-1"); var verdict = cache.ForSource("p", CloudBootFilesPlaceKind.Project);
    Assert.Single(CloudBootFilesDisk.Scan(root, CloudBootFilesPlaceKind.Project, verdict).Files);
    var checks = cache.Checks;
    Assert.Single(CloudBootFilesDisk.Scan(root, CloudBootFilesPlaceKind.Project, verdict).Files); Assert.Equal(checks, cache.Checks);
    File.Delete(file); var target = Path.Combine(f.Base, "target.md"); File.WriteAllText(target, "outside"); File.CreateSymbolicLink(file, target);
    Assert.Empty(CloudBootFilesDisk.Scan(root, CloudBootFilesPlaceKind.Project, verdict).Files); Assert.Equal(checks, cache.Checks);
    cache.Prepare(places, "rules-2"); _ = cache.ForSource("p", CloudBootFilesPlaceKind.Project)("CLAUDE.md"); Assert.Equal(checks + 1, cache.Checks);
    places["p"] = root + "-other"; cache.Prepare(places, "rules-2"); _ = cache.ForSource("p", CloudBootFilesPlaceKind.Project)("CLAUDE.md"); Assert.Equal(checks + 2, cache.Checks);
    cache.Prepare(new Dictionary<string, string>(), "rules-2"); cache.Prepare(places, "rules-2");
    _ = cache.ForSource("p", CloudBootFilesPlaceKind.Project)("CLAUDE.md"); Assert.Equal(checks + 3, cache.Checks);
  }

  [Fact]
  public async Task Repeated_capture_reuses_name_rules_until_its_project_source_changes()
  {
    using var f = new CloudFolderFixture(); var root = Path.Combine(f.Base, "project"); Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "CLAUDE.md"), "rules");
    var places = new Dictionary<string, string> { ["p"] = root };
    var adapter = new CloudBootFilesAdapter(new CloudMemorySlot(), Path.Combine(f.Base, "retained"), f.DeviceA, () => places, () => f.Clock.Ms);
    adapter.FeedRead(); (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit(); var checks = adapter.NameRuleChecks;
    Assert.True(checks > 0);
    (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit(); Assert.Equal(checks, adapter.NameRuleChecks);
    places.Clear(); (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit(); places["p"] = root;
    (await adapter.CaptureAsync(() => f.Clock.Ms, default)).Commit(); Assert.True(adapter.NameRuleChecks > checks);
  }
}
