using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudFolderSpeedTests
{
  private static readonly string Key = CloudProjectFoldersRules.Key("speed-project");
  private static string Project(CloudFolderFixture f) => Path.Combine(f.Base, "project");
  private static string P(string path) => Key + "/notes/" + path;
  private static CloudFolderOwner Owner(CloudFolderFixture f, Func<long?>? free = null)
  {
    Directory.CreateDirectory(Project(f));
    var owner = new CloudFolderOwner(f.DeviceA, Path.Combine(f.Base, "unused"), Path.Combine(f.Base, "state"), f.Keeper("speed"), () => true,
      CloudFileKind.ProjectFolders, free ?? (() => 500_000_000_000), () => f.Clock.Ms,
      roots: new CloudFolderRoots(new Dictionary<string, string> { [Key] = Project(f) }));
    owner.MarkCloudRead(); return owner;
  }
  private static void Write(CloudFolderFixture f, string path, string text) => CloudFolderFixture.WriteAt(Project(f), "notes/" + path, text, f.Clock.Ms);

  [Fact]
  public async Task A_small_edit_compares_only_its_private_copy_path_until_the_paced_sweep()
  {
    using var f = new CloudFolderFixture(); var owner = Owner(f);
    Write(f, "changed.md", "first"); Write(f, "untouched.md", "unchanged");
    await f.Settle(owner);
    f.Clock.Advance(120_000);
    CloudFolderFixture.WriteAt(owner.CopyRoot, P("untouched.md"), "missed private change", f.Clock.Ms);
    Write(f, "changed.md", "the edit");
    await f.Settle(owner);
    Assert.Equal(CloudFolderFixture.Hash("the edit"), owner.Core().CurrentVersion(P("changed.md"))?.RawHash);
    Assert.Equal(CloudFolderFixture.Hash("unchanged"), owner.Core().CurrentVersion(P("untouched.md"))?.RawHash);
    f.Clock.Advance(301_000);
    await owner.LookAsync();
    Assert.Equal(CloudFolderFixture.Hash("missed private change"), owner.Core().CurrentVersion(P("untouched.md"))?.RawHash);
  }

  [Fact]
  public async Task A_project_round_reads_free_space_once_and_reserves_every_recorded_copy()
  {
    using var f = new CloudFolderFixture(); var calls = 0;
    var owner = Owner(f, () => { calls++; return CloudFileKind.ProjectFolders.RecordFloorBytes + 70; });
    Write(f, "a.md", new string('a', 30)); Write(f, "b.md", new string('b', 30)); Write(f, "c.md", new string('c', 30));
    await owner.SendNowAsync();
    Assert.Equal(1, calls);
    Assert.Single(owner.Core().JournalAfter(0));
    Assert.Equal("1", owner.Control("recordDiskLow"));
  }

  [Fact]
  public async Task An_unchanged_look_preserves_presence_and_writes_neither_state_file()
  {
    using var f = new CloudFolderFixture(); var owner = Owner(f);
    Write(f, "plan.md", "unchanged"); await f.Settle(owner);
    var ownerFile = Path.Combine(owner.StateRoot, "folder.json");
    var engineFile = Path.Combine(owner.StateRoot, "engine", "state.json");
    var before = File.ReadAllBytes(ownerFile);
    var stamp = DateTime.UnixEpoch.AddDays(10);
    File.SetLastWriteTimeUtc(ownerFile, stamp); File.SetLastWriteTimeUtc(engineFile, stamp);
    f.Clock.Advance(8_000); await owner.LookAsync();
    Assert.Equal(before, File.ReadAllBytes(ownerFile));
    Assert.Equal(stamp, File.GetLastWriteTimeUtc(ownerFile));
    Assert.Equal(stamp, File.GetLastWriteTimeUtc(engineFile));
  }

  [Fact]
  public async Task Quiet_presence_writes_still_give_a_removal_its_last_observed_look()
  {
    using var f = new CloudFolderFixture(); var owner = Owner(f);
    Write(f, "plan.md", "plan"); Write(f, "stay.md", "stay"); await f.Settle(owner);
    var witness = new CloudFolderRuleWitness(CloudDeleteWitnessAnswer.NotAi); var slot = new CloudDeleteWitnessSlot(); slot.InstallOnce(witness); owner.SetDeleteWitness(slot);
    f.Clock.Advance(10_000); await owner.LookAsync(); var lastSeen = f.Clock.Ms;
    f.Clock.Advance(1_000); File.Delete(Path.Combine(Project(f), "notes", "plan.md"));
    await f.Settle(owner);
    Assert.Equal(DateTimeOffset.FromUnixTimeMilliseconds(lastSeen), Assert.Single(witness.Times).LastSeen);
  }

}
