using System.Security.Cryptography;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudFolderLargeFilesTests
{
  private static readonly string Key = CloudProjectFoldersRules.Key("stream-project");
  private static string Project(CloudFolderFixture f, string name) => Path.Combine(f.Base, name, "project");
  private static string FilePath(CloudFolderFixture f, string name) => Path.Combine(Project(f, name), "notes", "large.bin");
  private static string HashFile(string path) { using var stream = File.OpenRead(path); return Convert.ToHexStringLower(SHA256.HashData(stream)); }
  private static CloudFolderOwner Owner(CloudFolderFixture f, string name, string device)
  {
    Directory.CreateDirectory(Project(f, name));
    var owner = new CloudFolderOwner(device, Path.Combine(f.Base, name, "unused"), Path.Combine(f.Base, name, "state"), f.Keeper(name), () => true,
      CloudFileKind.ProjectFolders, () => 500_000_000_000, () => f.Clock.Ms,
      roots: new CloudFolderRoots(new Dictionary<string, string> { [Key] = Project(f, name) }));
    owner.MarkCloudRead(); owner.SetDeleteRuleGate(() => true); owner.SetDeleteRuleAnnounced(_ => true);
    return owner;
  }
  private static void Sparse(string path, long length, byte tail)
  {
    CloudFolderFixture.Sparse(path, length);
    using var stream = new FileStream(path, FileMode.Open, FileAccess.Write);
    stream.WriteByte(17); stream.Position = length - 1; stream.WriteByte(tail);
  }

  [Fact]
  public void A_save_between_the_final_comparison_and_swap_is_put_back_without_losing_bytes()
  {
    using var f = new CloudFolderFixture();
    var root = Path.Combine(f.Base, "race"); Directory.CreateDirectory(root);
    var path = Path.Combine(root, "plan.md"); File.WriteAllText(path, "expected");
    var changed = false;
    Assert.Throws<CloudFailure>(() => CloudFolderDisk.Write(root, "plan.md", "incoming"u8.ToArray(), CloudFolderFixture.Hash("expected"), () =>
    {
      if (!changed) { changed = true; File.WriteAllText(path, "a newer save"); }
      return true;
    }));
    Assert.Equal("a newer save", File.ReadAllText(path));
  }

  [Fact]
  public async Task A_withdrawn_large_Cloud_only_removal_rejoins_sync_without_touching_the_working_file()
  {
    using var f = new CloudFolderFixture(); var owner = Owner(f, "a", f.DeviceA);
    var path = Key + "/notes/large.bin"; var gate = true;
    owner.SetDeleteRuleGate(() => gate);
    Sparse(FilePath(f, "a"), 33L * 1_048_576, 31);
    File.SetLastWriteTimeUtc(FilePath(f, "a"), DateTime.UnixEpoch.AddMilliseconds(f.Clock.Ms));
    await owner.SendNowAsync(); var hash = HashFile(FilePath(f, "a"));
    await owner.DeleteItemsAsync([new(path, "projectFolders", "large.bin")], CloudDeleteScope.Cloud, owner.PersonActor());
    gate = false;
    var removal = owner.Core().JournalAfter(0).Last();
    Assert.Equal("archive", removal.Kind);
    Assert.Empty(owner.TravelOperations(owner.Core().Operations(removal)));
    await owner.LookAsync();
    Assert.Equal(hash, HashFile(FilePath(f, "a")));
    Assert.Equal(hash, owner.Core().CurrentVersion(path)?.RawHash);
    Assert.Null(owner.LocalMark(path));
    Assert.Empty(owner.Bin());
  }

  [Fact]
  public void A_batch_beyond_two_GB_preserves_long_lengths_and_offsets()
  {
    using var f = new CloudFolderFixture();
    var engineRoot = Path.Combine(f.Base, "engine");
    var file = Path.Combine(engineRoot, "retained", "sparse-source");
    var length = (long)int.MaxValue + 3L * CloudMemoryFormat.PartBytes + 123;
    Sparse(file, length, 29);
    var hash = HashFile(file);
    File.Move(file, Path.Combine(engineRoot, "retained", hash));
    var engine = new CloudFolderEngine(engineRoot, Path.Combine(f.Base, "copy"), f.DeviceA, "I26", "projects", () => f.Clock.Ms);
    var row = new CloudFolderEngine.JournalRow { Path = Key + "/notes/large.bin", StoreId = Guid.NewGuid().ToString("D"),
      Key = "file/projects/" + Key + "/notes/large.bin", Version = Guid.NewGuid().ToString("D"), RawHash = hash, RawBytes = length, CreatedAt = f.Clock.Ms };
    var last = CloudMemoryFormat.PartCount(length) - 1;
    var operation = Assert.Single(engine.Operations(row, last, 1));
    Assert.Equal((long)last * CloudMemoryFormat.PartBytes, operation.Source.Offset);
    Assert.True(operation.Source.Offset > int.MaxValue);
    var part = engine.Check(operation);
    Assert.Equal(length, part.Bytes); Assert.Equal(29, part.Body[^1]);
  }

  [Fact]
  public async Task Streamed_project_files_travel_keep_losing_bytes_and_use_the_existing_Bin()
  {
    using var f = new CloudFolderFixture();
    var a = Owner(f, "a", f.DeviceA); var b = Owner(f, "b", f.DeviceB);
    var path = Key + "/notes/large.bin";
    Sparse(FilePath(f, "a"), 33L * 1_048_576, 21);
    File.SetLastWriteTimeUtc(FilePath(f, "a"), DateTime.UnixEpoch.AddMilliseconds(f.Clock.Ms));
    await a.SendNowAsync();
    var hash = HashFile(FilePath(f, "a"));
    Assert.Null(a.Core().RetainedBytes(hash)); // This content never needs one giant byte array.
    var fromA = new CloudFolderCursor();
    await f.Send(a, f.DeviceA, b, fromA);
    Assert.Equal(hash, HashFile(FilePath(f, "b")));

    f.Clock.Advance(60_000);
    using (var edit = new FileStream(FilePath(f, "b"), FileMode.Open, FileAccess.Write)) { edit.Position = 16; edit.WriteByte(41); }
    File.SetLastWriteTimeUtc(FilePath(f, "b"), DateTime.UnixEpoch.AddMilliseconds(f.Clock.Ms - 20_000));
    var losing = HashFile(FilePath(f, "b"));
    using (var edit = new FileStream(FilePath(f, "a"), FileMode.Open, FileAccess.Write)) { edit.Position = 32; edit.WriteByte(42); }
    File.SetLastWriteTimeUtc(FilePath(f, "a"), DateTime.UnixEpoch.AddMilliseconds(f.Clock.Ms));
    await a.SendNowAsync();
    await f.Send(a, f.DeviceA, b, fromA);
    Assert.Equal(HashFile(FilePath(f, "a")), HashFile(FilePath(f, "b")));
    Assert.Contains(b.Versions(path), v => v.Sha256 == losing);
    Assert.Equal(losing, HashFile(b.Openable(path, losing)!));

    await b.DeleteItemsAsync([new(path, "projectFolders", "large.bin")], CloudDeleteScope.Everywhere, b.PersonActor());
    Assert.False(File.Exists(FilePath(f, "b")));
    Assert.Contains(b.Bin(), entry => entry.Path == path);
    var fromB = new CloudFolderCursor();
    await f.Send(b, f.DeviceB, a, fromB);
    Assert.False(File.Exists(FilePath(f, "a")));
    Assert.True(await b.PutBackAsync(path));
    var restored = HashFile(FilePath(f, "b"));
    await b.SendNowAsync(); await f.Send(b, f.DeviceB, a, fromB);
    Assert.Equal(restored, HashFile(FilePath(f, "a")));
    Assert.Empty(b.Bin());
  }
}
