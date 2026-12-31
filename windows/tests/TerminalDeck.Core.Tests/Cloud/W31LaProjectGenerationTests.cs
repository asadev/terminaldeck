using System.Security.Cryptography;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LaProjectGenerationTests
{
  [Fact]
  public async Task AConfirmedProjectFileKeepsItsServiceChangeTimeAcrossRotationAndRestart()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC"); f.Write("PC", ".env", string.Concat(Enumerable.Repeat("FIXTURE=value\n", 128)));
    var record = Assert.Single(await store.CaptureAsync());
    var exchanges = Assert.IsAssignableFrom<ICloudSecretsExchangedStore>(store);
    var op = Guid.NewGuid().ToString("D"); const long changedAt = 1_800_000_123_000;
    exchanges.Queued(op, record, changedAt); exchanges.Confirmed(op);
    Assert.Equal(changedAt, exchanges.AgreedAt(record));
    var receiver = f.Mac("Other");
    var previousTime = CloudSecretsArriving.ChangedAt.Value;
    CloudSecretsArriving.ChangedAt.Value = changedAt;
    try { await CloudProjectSecretFilesFixture.Deliver([record], receiver); }
    finally { CloudSecretsArriving.ChangedAt.Value = previousTime; }
    Assert.Equal(changedAt, Assert.IsAssignableFrom<ICloudSecretsExchangedStore>(receiver).AgreedAt(record));
    ((object)receiver as IDisposable)?.Dispose();
    var old = f.Keys("PC");
    var next = new CloudSecretsStoreKeys(2, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? old : null };
    store.UseKeys(next); var rebound = Assert.Single(await store.CaptureAsync());
    Assert.Equal(changedAt, exchanges.AgreedAt(rebound));
    ((object)store as IDisposable)?.Dispose();
    var reopened = f.Mac("PC"); reopened.UseKeys(next);
    Assert.Equal(changedAt, Assert.IsAssignableFrom<ICloudSecretsExchangedStore>(reopened).AgreedAt(Assert.Single(await reopened.CaptureAsync())));
    ((object)reopened as IDisposable)?.Dispose();
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task AnUnchangedOldBaselineCanReceiveTheNewGenerationButALocalEditStillWins(bool locallyEdited)
  {
    using var f = new CloudProjectSecretFilesFixture();
    var a = f.Mac("A"); var b = f.Mac("B");
    f.Write("A", ".env", "FIXTURE=one\n");
    await CloudProjectSecretFilesFixture.Deliver(await a.CaptureAsync(), b);
    f.Advance(); f.Write("A", ".env", "FIXTURE=two\n"); await a.CaptureAsync();
    if (locallyEdited) f.Write("B", ".env", "FIXTURE=local\n");
    var shared = RandomNumberGenerator.GetBytes(32); var oldA = f.Keys("A"); var oldB = f.Keys("B");
    a.UseKeys(new CloudSecretsStoreKeys(2, shared, RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? oldA : null });
    b.UseKeys(new CloudSecretsStoreKeys(2, shared, RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? oldB : null });
    var arrival = Assert.Single(await a.CaptureAsync());
    var outcome = await b.MergeAsync(arrival);
    Assert.Equal(locallyEdited ? CloudApplyStatus.KeptBoth : CloudApplyStatus.Applied, outcome);
    Assert.True(f.Read("B", ".env") == (locallyEdited ? "FIXTURE=local\n" : "FIXTURE=two\n"));
    ((object)a as IDisposable)?.Dispose(); ((object)b as IDisposable)?.Dispose();
  }

  [Fact]
  public async Task AFailedLedgerRebindExposesNoMixedGenerationAndCanRetry()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC"); f.Write("PC", ".env", "FIXTURE=one\n");
    var before = Assert.Single(await store.CaptureAsync()); var old = f.Keys("PC");
    var path = Path.Combine(f.Base, "PC", "state", "files-" + old.Shared("ledger\n"u8)[..24] + ".json");
    var saved = File.ReadAllBytes(path); File.WriteAllText(path, "damaged fixture");
    var next = new CloudSecretsStoreKeys(2, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? old : null };
    Assert.Throws<CloudFailure>(() => store.UseKeys(next));
    await Assert.ThrowsAsync<CloudFailure>(() => store.CaptureAsync());
    File.WriteAllBytes(path, saved); store.UseKeys(next);
    var after = Assert.Single(await store.CaptureAsync());
    Assert.NotEqual(before.RecordId, after.RecordId);
    Assert.Equal(CloudProjectSecretFileValue.Decode(before).At, CloudProjectSecretFileValue.Decode(after).At);
    ((object)store as IDisposable)?.Dispose();
  }

  [Fact]
  public async Task ABranchSwitchAfterRotationStillRecognizesAnOlderSuppressedFile()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC"); f.Write("PC", ".env", "FIXTURE=one\n"); await store.CaptureAsync();
    f.Advance(); f.Write("PC", ".env", "FIXTURE=two\n"); await store.CaptureAsync();
    await f.Absent("PC", store);
    var old = f.Keys("PC");
    store.UseKeys(new CloudSecretsStoreKeys(2, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? old : null });
    f.Write("PC", ".env", "FIXTURE=one\n"); await store.CaptureAsync();
    Assert.True(f.Read("PC", ".env") == "FIXTURE=two\n");
    ((object)store as IDisposable)?.Dispose();
  }

  [Fact]
  public async Task ADeletedOldVersionDoesNotReturnAfterItsRecordIdIsRekeyed()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC"); f.Write("PC", ".env", "FIXTURE=one\n");
    var oldest = Assert.Single(await store.CaptureAsync());
    f.Advance(); f.Write("PC", ".env", "FIXTURE=two\n"); await store.CaptureAsync();
    await store.DeleteItemsAsync([f.Item(store)], CloudDeleteScope.Everywhere, f.Actor());
    var old = f.Keys("PC");
    var next = new CloudSecretsStoreKeys(2, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32)) { Earlier = epoch => epoch == 1 ? old : null };
    store.UseKeys(next);
    var value = CloudProjectSecretFileValue.Decode(oldest);
    var bytes = value.Bytes() ?? throw new InvalidOperationException("Invalid fixture.");
    var recordId = "file/" + value.ProjectId + "/" + next.Shared(System.Text.Encoding.UTF8.GetBytes("id\n" + value.ProjectId + "\n" + value.Folder + "\n" + value.Path));
    var rebound = (value with { Mark = next.Shared([.. "content\n"u8, .. bytes]) }).Record(recordId);
    Assert.Equal(CloudApplyStatus.AlreadyPresent, await store.MergeAsync(rebound));
    Assert.Null(f.Read("PC", ".env")); Assert.Single(await store.BinGroupsAsync());
    ((object)store as IDisposable)?.Dispose();
  }

  [Fact]
  public async Task ANewGenerationRebindsTheLedgerAndLocalMarksWithoutChangingServiceDates()
  {
    using var f = new CloudProjectSecretFilesFixture();
    var store = f.Mac("PC");
    var incoming = f.Forged(".env", "FIXTURE=one\n", from: "Other PC");
    await CloudProjectSecretFilesFixture.Deliver([incoming], store);
    f.Write("PC", ".env.other", "FIXTURE=two\n");
    var before = await store.CaptureAsync();
    var first = before.Single(r => CloudProjectSecretFileValue.Decode(r).Path == ".env");
    await f.Absent("PC", store, ".env.other");
    Assert.Single(await store.NotHereAsync());
    var old = f.Keys("PC");
    var next = new CloudSecretsStoreKeys(2, RandomNumberGenerator.GetBytes(32), RandomNumberGenerator.GetBytes(32))
      { Earlier = epoch => epoch == 1 ? old : null };
    store.UseKeys(next);
    var after = Assert.Single(await store.CaptureAsync());
    Assert.NotEqual(first.RecordId, after.RecordId);
    var oldValue = CloudProjectSecretFileValue.Decode(first);
    var newValue = CloudProjectSecretFileValue.Decode(after);
    Assert.Equal(oldValue.At, newValue.At);
    Assert.Equal(oldValue.From, newValue.From);
    Assert.NotEqual(oldValue.Mark, newValue.Mark);
    var mark = Assert.Single(await store.NotHereAsync());
    Assert.DoesNotContain(before, r => r.RecordId == mark.Item.Id);
    Assert.Equal(".env.other", mark.Item.Name);
    ((object)store as IDisposable)?.Dispose();
    var reopened = f.Mac("PC"); reopened.UseKeys(next);
    Assert.Equal(after.RecordId, Assert.Single(await reopened.CaptureAsync()).RecordId);
    Assert.Single(await reopened.NotHereAsync());
    ((object)reopened as IDisposable)?.Dispose();
  }
}
