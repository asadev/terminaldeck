using System.Security.Cryptography;
using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaSealedHoldingTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-item-holding-" + Guid.NewGuid().ToString("N"));
  private readonly CloudSecretsStoreKeys keys = new(1, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32));
  public void Dispose() { if (Directory.Exists(root)) Directory.Delete(root, true); }
  private string FileName => Path.Combine(root, keys.Shared(Encoding.UTF8.GetBytes("delete-rule\nproject-files")) + ".sealed");
  private static CloudSecretRecord Record(string id = "file/project/example") => new("project-files", id, CloudSecretsDomains.Project,
    CloudJson.Obj(("data", CloudJson.From(Convert.ToBase64String(Encoding.UTF8.GetBytes(string.Concat(Enumerable.Repeat("fixture-value\n", 2000)))))), ("mark", CloudJson.From("fixture-mark"))));
  private CloudSecretRecord MakeOldForm()
  {
    Directory.CreateDirectory(root); File.WriteAllText(Path.Combine(root, "whole-form"), "");
    var old = new CloudSecretsKeeper(root, "project-files"); old.Use(keys);
    var record = Record(); old.Remember(record); old.PutMark(record.RecordId, CloudLocalMark.NotOnThisPc, 1234);
    File.Delete(Path.Combine(root, "whole-form")); return record;
  }

  [Fact]
  public void MigrationReadsBackEveryItemAndKeepsTheOriginalUntilTheCompactFileIsProven()
  {
    var record = MakeOldForm(); var original = File.ReadAllBytes(FileName);
    var keeper = new CloudSecretsKeeper(root, "project-files"); keeper.Use(keys);
    Assert.True(new FileInfo(FileName).Length < original.Length / 3);
    Assert.True(File.ReadAllBytes(FileName + ".before-light").AsSpan().SequenceEqual(original));
    Assert.True(record.Same(keeper.Newest(record.RecordId)!));
    Assert.Equal(1234, keeper.Mark(record.RecordId)!.At);
    var item = Assert.Single(Directory.GetFiles(Path.ChangeExtension(FileName, ".parts"), "*.sealed"));
    Assert.False(Encoding.UTF8.GetString(File.ReadAllBytes(item)).Contains("fixture-value", StringComparison.Ordinal));
    var stamp = File.GetLastWriteTimeUtc(item);
    keeper.PutMark(record.RecordId, CloudLocalMark.NotOnThisPc, 2345); keeper.Save();
    Assert.Equal(stamp, File.GetLastWriteTimeUtc(item));
    var reopened = new CloudSecretsKeeper(root, "project-files"); reopened.Use(keys);
    Assert.True(record.Same(reopened.Newest(record.RecordId)!));
  }

  [Fact]
  public void AFailedMigrationKeepsTheWholeFileAndTheNextStartRetries()
  {
    MakeOldForm(); var original = File.ReadAllBytes(FileName);
    var failing = new CloudSecretsKeeper(root, "project-files") { FailSaves = true }; failing.Use(keys);
    Assert.True(File.ReadAllBytes(FileName).AsSpan().SequenceEqual(original));
    Assert.NotNull(failing.Notice);
    var next = new CloudSecretsKeeper(root, "project-files"); next.Use(keys);
    Assert.True(new FileInfo(FileName).Length < original.Length / 3);
  }

  [Fact]
  public void APartThatDoesNotReadBackAbortsMigrationWithoutReplacingTheOldHolding()
  {
    var record = MakeOldForm(); var original = File.ReadAllBytes(FileName);
    var parts = Path.ChangeExtension(FileName, ".parts"); Directory.CreateDirectory(parts);
    var name = keys.Shared([.. "holding-item\n"u8, .. record.Canonical()]);
    var path = Path.Combine(parts, name + ".sealed");
    File.WriteAllBytes(path, CloudSecretsLocalSeal.Seal("different fixture"u8.ToArray(), keys.Local));
    var refused = new CloudSecretsKeeper(root, "project-files"); refused.Use(keys);
    Assert.True(File.ReadAllBytes(FileName).AsSpan().SequenceEqual(original));
    Assert.True(record.Same(refused.Newest(record.RecordId)!)); Assert.NotNull(refused.Notice);
    File.Delete(path);
    var retry = new CloudSecretsKeeper(root, "project-files"); retry.Use(keys);
    Assert.True(new FileInfo(FileName).Length < original.Length / 3);
  }

  [Fact]
  public void AValueRemovedForGoodLeavesNoRollbackOrUnreferencedPartAndOtherHeadsStay()
  {
    var record = MakeOldForm();
    var keeper = new CloudSecretsKeeper(root, "project-files"); keeper.Use(keys);
    var other = Record("file/project/other"); keeper.Remember(other);
    var item = new CloudDeleteItem(record.RecordId, "project-secret-files", "Example");
    var actor = new CloudDeleteActor(CloudDeleteBy.Person, "device", "PC", null, null, 1_800_000_000_000, Guid.NewGuid().ToString("D"));
    var removal = keeper.Prepare(record, item, CloudDeleteScope.Everywhere, actor); keeper.Finish(removal);
    keeper.ForgetBin([item]);
    Assert.False(File.Exists(FileName + ".before-light"));
    Assert.Single(Directory.GetFiles(Path.ChangeExtension(FileName, ".parts"), "*.sealed"));
    Assert.True(other.Same(keeper.Newest(other.RecordId)!));
  }

  [Fact]
  public void WholeFormRestoresTodaysCompleteHoldingAndAMissingItemIsNeverAnEmptyValue()
  {
    var first = MakeOldForm();
    var keeper = new CloudSecretsKeeper(root, "project-files"); keeper.Use(keys);
    var later = Record("file/project/later"); keeper.Remember(later);
    File.WriteAllText(Path.Combine(root, "whole-form"), "");
    var oldReader = new CloudSecretsKeeper(root, "project-files"); oldReader.Use(keys);
    var whole = (CloudJson.Object)CloudJson.Parse(CloudSecretsLocalSeal.Open(File.ReadAllBytes(FileName), keys.Local));
    Assert.Null(whole["holdingForm"]);
    Assert.True(first.Same(oldReader.Newest(first.RecordId)!)); Assert.True(later.Same(oldReader.Newest(later.RecordId)!));
    File.Delete(Path.Combine(root, "whole-form"));
    var light = new CloudSecretsKeeper(root, "project-files"); light.Use(keys);
    foreach (var part in Directory.GetFiles(Path.ChangeExtension(FileName, ".parts"), "*.sealed")) File.Delete(part);
    var missing = new CloudSecretsKeeper(root, "project-files"); missing.Use(keys);
    Assert.ThrowsAny<Exception>(() => missing.Newest(first.RecordId)!.Canonical());
  }
}
