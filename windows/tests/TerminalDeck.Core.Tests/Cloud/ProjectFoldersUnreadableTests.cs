using System.Security.AccessControl;
using System.Security.Principal;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class ProjectFoldersUnreadableTests
{
  private static string Key(string name) => CloudProjectFoldersRules.Key(name);
  private static string Project(CloudFolderFixture f, string device, string name) => Path.Combine(f.Base, device, "home", name);
  private static CloudFolderOwner Owner(CloudFolderFixture f, string device, string id, params string[] names)
  {
    foreach (var name in names) Directory.CreateDirectory(Project(f, device, name));
    var owner = new CloudFolderOwner(id, Path.Combine(f.Base, device, "data", "root"), Path.Combine(f.Base, device, "data", "projects"), f.Keeper(device),
      () => true, CloudFileKind.ProjectFolders, freeDisk: () => 500_000_000_000, now: () => f.Clock.Ms,
      roots: new CloudFolderRoots(names.ToDictionary(Key, name => Project(f, device, name))));
    owner.MarkCloudRead();
    owner.SetDeleteWitness(new CloudDeleteWitnessSlot());
    return owner;
  }
  private static void Write(CloudFolderFixture f, string project, string path, string text) =>
    CloudFolderFixture.WriteAt(Project(f, "a", project), path, text, f.Clock.Ms);

  // The actual disk refuses enumeration; no fake walk or production test switch.
  private static IDisposable CloseFolder(string path)
  {
    if (OperatingSystem.IsWindows())
    {
      var directory = new DirectoryInfo(path);
      var before = directory.GetAccessControl();
      var denied = directory.GetAccessControl();
      denied.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.WorldSid, null),
        FileSystemRights.ListDirectory, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Deny));
      directory.SetAccessControl(denied);
      return new Restore(() => { if (OperatingSystem.IsWindows()) directory.SetAccessControl(before); });
    }
    var mode = File.GetUnixFileMode(path);
    File.SetUnixFileMode(path, UnixFileMode.None);
    return new Restore(() => { if (!OperatingSystem.IsWindows()) File.SetUnixFileMode(path, mode); });
  }
  private sealed class Restore(Action restore) : IDisposable { public void Dispose() => restore(); }

  [Fact]
  public async Task One_unreadable_item_holds_back_no_other_missing_file_and_hand_removals_never_travel()
  {
    using var f = new CloudFolderFixture();
    Write(f, "First", "notes/closed/inside.md", "still here");
    Write(f, "First", "notes/gone.md", "first gone");
    Write(f, "First", "notes/stays.md", "first stays");
    Write(f, "Second", "notes/gone.md", "second gone");
    Write(f, "Second", "notes/stays.md", "second stays");
    var a = Owner(f, "a", f.DeviceA, "First", "Second");
    var b = Owner(f, "b", f.DeviceB, "First", "Second");
    await f.Settle(a);
    var toB = new CloudFolderCursor();
    await f.Send(a, f.DeviceA, b, toB);
    var before = CloudFolderFixture.Journal(a).Count;
    using (CloseFolder(Path.Combine(Project(f, "a", "First"), "notes", "closed")))
    {
      Assert.False(a.Roots.Walk(CloudFileKind.ProjectFolders).Reliable);
      foreach (var project in new[] { "First", "Second" }) File.Delete(Path.Combine(Project(f, "a", project), "notes", "gone.md"));
      f.Clock.Advance(60_000);
      await a.LookAsync();
      Assert.Empty(await a.NotHereAsync());
      f.Clock.Advance(60_000);
      await a.LookAsync();
      var marks = await a.NotHereAsync();
      Assert.Equal(2, marks.Count);
      Assert.All(marks, m => Assert.Equal(CloudLocalMark.NotOnThisPc, m.Mark));
      Assert.Equal(new[] { Key("First") + "/notes/gone.md", Key("Second") + "/notes/gone.md" }.Order(), marks.Select(m => m.Item.Id).Order());
      Assert.Equal(before, CloudFolderFixture.Journal(a).Count);
      Assert.Empty(a.Bin());
      Assert.Empty(await f.Send(a, f.DeviceA, b, toB));
      await f.Settle(a); // Sync must not put either hand-removed file back.
      foreach (var project in new[] { "First", "Second" })
      {
        Assert.False(File.Exists(Path.Combine(Project(f, "a", project), "notes", "gone.md")));
        Assert.True(File.Exists(Path.Combine(Project(f, "b", project), "notes", "gone.md")));
        Assert.True(CloudFolderDisk.Read(a.CopyRoot, Key(project) + "/notes/gone.md").IsFile);
      }
    }
    await f.Settle(a);
    Assert.Equal(2, (await a.NotHereAsync()).Count);
    Assert.True(File.Exists(Path.Combine(Project(f, "a", "First"), "notes", "closed", "inside.md")));
  }

  [Fact]
  public async Task An_unreadable_file_resets_its_own_pair_of_absent_looks()
  {
    using var f = new CloudFolderFixture();
    Write(f, "First", "notes/closed/inside.md", "keep");
    Write(f, "First", "notes/stays.md", "root stays");
    var a = Owner(f, "a", f.DeviceA, "First");
    await f.Settle(a);
    var closed = Path.Combine(Project(f, "a", "First"), "notes", "closed");
    var file = Path.Combine(closed, "inside.md");
    File.Delete(file);
    f.Clock.Advance(60_000); await a.LookAsync();
    File.WriteAllText(file, "keep");
    using (CloseFolder(closed)) { f.Clock.Advance(60_000); await a.LookAsync(); }
    File.Delete(file);
    f.Clock.Advance(60_000); await a.LookAsync();
    Assert.Empty(await a.NotHereAsync());
    f.Clock.Advance(60_000); await a.LookAsync();
    Assert.Single(await a.NotHereAsync());
  }

  [Fact]
  public async Task A_project_git_cannot_list_is_skipped_but_another_projects_removal_is_marked()
  {
    using var f = new CloudFolderFixture();
    foreach (var project in new[] { "First", "Second" })
    {
      Write(f, project, "notes/gone.md", "gone"); Write(f, project, "notes/stays.md", "stays");
    }
    var a = Owner(f, "a", f.DeviceA, "First", "Second");
    await f.Settle(a);
    File.WriteAllText(Path.Combine(Project(f, "a", "First"), ".git"), "gitdir: missing\n");
    foreach (var project in new[] { "First", "Second" }) File.Delete(Path.Combine(Project(f, "a", project), "notes", "gone.md"));
    await f.Settle(a);
    var mark = Assert.Single(await a.NotHereAsync());
    Assert.Equal(Key("Second") + "/notes/gone.md", mark.Item.Id);
  }
}
