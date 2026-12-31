using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfRecoveryTests
{
  [Fact]
  public async Task A_missing_primary_is_recovered_before_a_new_queue_identity_can_be_created()
  {
    using var f = new CloudFolderFixture(); var account = Path.Combine(f.Base, "account");
    var sync = CloudSyncStore.InFolder(account, CloudFakeService.Subject); var queue = sync.OutboxId();
    var owner = new CloudTestAdapter(f.DeviceA); owner.Add("waiting-version");
    var capture = await owner.CaptureAsync(() => f.Clock.Ms, default); sync.Enqueue(capture.Operations); capture.Commit();
    File.Delete(Path.Combine(account, "sync", "state.json"));
    var recovered = CloudSyncStore.InFolder(account, CloudFakeService.Subject);
    Assert.Equal(queue, recovered.OutboxId());
    Assert.Equal(CloudCanonical.Encode(capture.Operations[0].ToJson()), Assert.Single(recovered.Outbox).Bytes);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task A_checksum_checked_journal_repairs_valid_json_damage_and_a_healthy_primary_repairs_a_damaged_journal(bool damageJournal)
  {
    using var f = new CloudFolderFixture(); var account = Path.Combine(f.Base, "account");
    var sync = CloudSyncStore.InFolder(account, CloudFakeService.Subject);
    var owner = new CloudTestAdapter(f.DeviceA); owner.Add("waiting-version");
    var capture = await owner.CaptureAsync(() => f.Clock.Ms, default); sync.Enqueue(capture.Operations); capture.Commit();
    var path = Path.Combine(account, "sync", "state.json");
    if (damageJournal)
    {
      var bytes = File.ReadAllBytes(path + ".capture-journal"); bytes[^1] ^= 1; File.WriteAllBytes(path + ".capture-journal", bytes);
    }
    else
    {
      var saved = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(path))!; saved["outbox"]![0]!["bytes"] = "AAAA";
      File.WriteAllText(path, saved.ToJsonString());
    }
    Assert.Equal(CloudCanonical.Encode(capture.Operations[0].ToJson()), Assert.Single(CloudSyncStore.InFolder(account, CloudFakeService.Subject).Outbox).Bytes);
    File.WriteAllText(path, "now broken");
    Assert.Equal(CloudCanonical.Encode(capture.Operations[0].ToJson()), Assert.Single(CloudSyncStore.InFolder(account, CloudFakeService.Subject).Outbox).Bytes);
  }

  [Fact]
  public async Task A_failed_replay_write_prevents_the_owner_capture_from_committing()
  {
    using var f = new CloudFolderFixture(); var account = Path.Combine(f.Base, "account");
    var sync = CloudSyncStore.InFolder(account, CloudFakeService.Subject); sync.OutboxId();
    var journal = Path.Combine(account, "sync", "state.json.capture-journal"); File.Delete(journal); Directory.CreateDirectory(journal);
    var owner = new CloudTestAdapter(f.DeviceA); owner.Add("waiting-version");
    var capture = await owner.CaptureAsync(() => f.Clock.Ms, default);
    // Replacing a directory with a file is access denied on Windows; Unix
    // reports an I/O error. Keep the journal-only obstruction and exact checks.
    if (OperatingSystem.IsWindows()) Assert.Throws<UnauthorizedAccessException>(() => sync.Enqueue(capture.Operations));
    else Assert.ThrowsAny<IOException>(() => sync.Enqueue(capture.Operations));
    Assert.Empty(sync.Outbox); Assert.Single((await owner.CaptureAsync(() => f.Clock.Ms, default)).Operations);
  }

  [Fact]
  public async Task Damaged_mixed_outbox_recovers_every_exact_version_after_all_three_owners_committed()
  {
    using var f = new CloudFolderFixture(); var account = Path.Combine(f.Base, "account");
    var sync = CloudSyncStore.InFolder(account, CloudFakeService.Subject); var queue = sync.OutboxId();
    var memory = new InMemoryDeckMemoryStore(Guid.NewGuid().ToString("D"));
    using var notes = new CloudMemoryAdapter(memory, new CloudMemorySlot(), f.DeviceA); notes.FeedRead();
    var bootRoot = Path.Combine(f.Base, "instructions"); Directory.CreateDirectory(bootRoot);
    var boot = new CloudBootFilesAdapter(new CloudMemorySlot(), Path.Combine(f.Base, "boot-retained"), f.DeviceA,
      () => new Dictionary<string, string> { ["project"] = bootRoot }); boot.FeedRead();
    var folder = f.Mac("a", f.DeviceA);
    var expected = new List<byte[]>();
    foreach (var version in new[] { "first", "second" })
    {
      memory.WriteFile("hoot/notes/example.md", System.Text.Encoding.UTF8.GetBytes(version));
      File.WriteAllText(Path.Combine(bootRoot, "CLAUDE.md"), version);
      File.SetLastWriteTimeUtc(Path.Combine(bootRoot, "CLAUDE.md"), DateTime.UnixEpoch.AddMilliseconds(f.Clock.Ms));
      f.Write("a", "notes/example.md", version); await f.Settle(folder); await folder.SendNowAsync();
      foreach (var owner in new ICloudSyncAdapter[] { notes, boot, folder })
      {
        var capture = await owner.CaptureAsync(() => f.Clock.Ms, default);
        Assert.True(capture.Operations.Count > 0, owner.GetType().Name + ": " + version); sync.Enqueue(capture.Operations); capture.Commit();
        expected.AddRange(capture.Operations.Select(op => CloudCanonical.Encode(op.ToJson())));
      }
      f.Clock.Advance(10_000);
    }
    Assert.True(folder.Core().Cursor > 0);
    var path = Path.Combine(account, "sync", "state.json"); var damaged = "{damaged mixed queue"u8.ToArray();
    File.WriteAllBytes(path, damaged);
    var recovered = CloudSyncStore.InFolder(account, CloudFakeService.Subject);
    Assert.Equal(queue, recovered.OutboxId());
    Assert.Equal(expected.Count, recovered.Outbox.Count);
    for (var i = 0; i < expected.Count; i++) Assert.Equal(expected[i], recovered.Outbox[i].Bytes);
    Assert.Equal(damaged, File.ReadAllBytes(path + ".damaged"));
    Assert.Equal(expected.Count, CloudSyncStore.InFolder(account, CloudFakeService.Subject).Outbox.Count);
  }

  [Fact]
  public async Task Recovery_keeps_sealed_identity_and_receipts_and_never_resets_when_both_copies_are_unreadable()
  {
    using var f = new CloudFolderFixture(); var account = Path.Combine(f.Base, "account");
    var sync = CloudSyncStore.InFolder(account, CloudFakeService.Subject);
    var owner = new CloudTestAdapter(f.DeviceA); owner.Add("first");
    var capture = await owner.CaptureAsync(() => f.Clock.Ms, default); sync.Enqueue(capture.Operations); capture.Commit();
    var descriptor = new CloudSegmentDescriptor(CloudBytes.NewTransportId(), CloudBytes.NewTransportId(), "brain", "brain", ["brain/test"], 1,
      new string('a', 64), 3, 1, CloudPackFormat.Name, "fixture-signature");
    sync.SaveSegment(new(descriptor, [1, 2, 3], capture.Operations.Select(op => op.OpId).ToArray()));
    var path = Path.Combine(account, "sync", "state.json"); File.WriteAllText(path, "broken");
    var recovered = CloudSyncStore.InFolder(account, CloudFakeService.Subject);
    var held = Assert.IsType<CloudSealedSegment>(recovered.Unacknowledged());
    Assert.Equal(CloudCanonical.Encode(descriptor.ToJson()), CloudCanonical.Encode(held.Descriptor.ToJson()));
    Assert.Equal(new byte[] { 1, 2, 3 }, held.Ciphertext);
    recovered.Acknowledge(descriptor.SegmentId, 7);
    File.WriteAllText(path, "broken again");
    Assert.Empty(CloudSyncStore.InFolder(account, CloudFakeService.Subject).Outbox);
    foreach (var file in Directory.GetFiles(Path.GetDirectoryName(path)!, "*")) File.WriteAllText(file, "unreadable");
    Assert.Equal("sync_state_damaged", Assert.Throws<CloudFailure>(() => CloudSyncStore.InFolder(account, CloudFakeService.Subject)).Code);
    Assert.Equal("unreadable", File.ReadAllText(path));
  }
}
