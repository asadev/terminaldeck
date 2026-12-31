using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

// The secrets class in the real engine (the Mac's CloudSecretsSyncEngineTests, CloudSecretsKnownCanonicalTests and the
// engine half of SecretsDeleteRuleTests): saved values travel sealed twice, on their own position, never stall memory,
// an older key generation's pack is closed (never parked), "already sent" is per generation and per queue, and the
// delete rule's sealed Bin: removals everywhere, kept away after, back only by Put back, unreadable removals closed.
public sealed class CloudSecretsSyncEngineTests : IDisposable
{
  private readonly string root = Path.Combine(Path.GetTempPath(), "td-secrets-engine-" + Guid.NewGuid().ToString("N"));
  public void Dispose() { try { Directory.Delete(root, true); } catch (Exception) { } }

  internal sealed class Store(string source = "servers", string domain = CloudSecretsDomains.Server) : ICloudSecretsStore, ICloudSecretsTargetedStore, ICloudSecretsChangeTrackedStore, IDisposable
  {
    public readonly Dictionary<string, string> Values = new(StringComparer.Ordinal);
    public string SourceId => source; public string InventoryRow => "I14"; public string Domain => domain;
    public bool Locked { get; set; }
    public string? WaitingId { get; set; }
    public string? ValidateWaitingId, VerifyWaitingId;
    public bool RemoveWaits { get; set; }
    public int TargetReads, Captures;
    public int Disposals;
    public void Dispose() => Disposals++;
    public string? ChangeMark;
    public int Validations;
    public Task<string?> ChangeMarkAsync() => Task.FromResult(ChangeMark);
    public CloudSecretRecord Record(string id, string value) => new(SourceId, id, Domain, CloudJson.Obj(("password", CloudJson.From(value))));
    private static string Value(CloudSecretRecord r) => ((CloudJson.Object)r.Payload)["password"]!.AsString!;
    public Task<IReadOnlyList<CloudSecretRecord>> CaptureAsync()
    {
      Captures++;
      return Locked ? throw new CloudFailure("secrets_locked")
        : Task.FromResult<IReadOnlyList<CloudSecretRecord>>(Values.OrderBy(v => v.Key).Select(v => Record(v.Key, v.Value)).ToArray());
    }
    public Task<IReadOnlyList<CloudSecretRecord>> ReadAsync(IReadOnlySet<string> ids)
    { TargetReads++; return Task.FromResult<IReadOnlyList<CloudSecretRecord>>(Values.Where(v => ids.Contains(v.Key)).Select(v => Record(v.Key, v.Value)).ToArray()); }
    public Task ValidateAsync(CloudSecretRecord record)
    { Validations++; return record.RecordId == ValidateWaitingId ? throw new CloudFailure("unavailable") : Task.CompletedTask; }
    public Task<CloudApplyStatus> MergeAsync(CloudSecretRecord record)
    {
      if (record.RecordId == WaitingId) throw new CloudFailure("unavailable");
      if (!Values.TryGetValue(record.RecordId, out var old)) { Values[record.RecordId] = Value(record); return Task.FromResult(CloudApplyStatus.Applied); }
      return Task.FromResult(old == Value(record) ? CloudApplyStatus.AlreadyPresent : CloudApplyStatus.KeptBoth);
    }
    public Task<bool> VerifyAsync(CloudSecretRecord record, CloudApplyStatus outcome) => Task.FromResult(record.RecordId != VerifyWaitingId);
    public Task<bool> RemoveAsync(CloudSecretRecord record) =>
      RemoveWaits ? throw new CloudFailure("unavailable") : Task.FromResult(Values.TryGetValue(record.RecordId, out var v) && v == Value(record) && Values.Remove(record.RecordId));
  }

  private sealed class Peer
  {
    public required CloudSecretsTestDevice Secrets; public required CloudSyncEngine Engine; public required Store Store;
    public required CloudTestAdapter Memory; public required CloudSecretsDeleteOwner Owner; public required CloudSecretsLogicalAdapter Adapter;
    public required CloudSyncStore Sync; public required CloudMemorySlot SyncSlot, LedgerSlot;
    public Func<int> ReceiptReads = () => 0;
    public async Task Round() { await Engine.SettledRoundAsync(); }
  }
  private Peer Make(CloudFakeService feed, CloudSecretsFakeService service, CloudSecretsTestDevice secrets, CloudTestTrust trust)
  {
    var device = new CloudTestDevice(secrets.Id, feed);
    trust.Trusted[secrets.Id] = device.Jwk;
    var syncSlot = new CloudMemorySlot(); var ledgerSlot = new CloudMemorySlot();
    var store = new CloudSyncStore(syncSlot, ledgerSlot, CloudFakeService.Subject);
    var client = new CloudFeedClient(new CloudSyncEndpoint(CloudFakeService.Base, test: true), CloudFakeService.Subject, device, feed, store, () => feed.Now,
      new CloudSyncBackoff(store, () => feed.Now, _ => 0));
    var folder = Path.Combine(root, secrets.Id);
    var values = new Store();
    var owner = new CloudSecretsDeleteOwner(values, folder, () => true, r => r.RecordId, values.RemoveAsync, serviceClock: () => feed.Now, now: () => feed.Now);
    var content = new CloudSecretsContent(CloudFakeService.Subject, secrets.Id, secrets.Handover);
    CloudSyncEngine? engine = null;
    var receiptReads = 0;
    var adapter = new CloudSecretsLogicalAdapter(owner, content, secrets.Id, new CloudSecretsKnownStore(Path.Combine(folder, "known")), store.OutboxId,
      op => { receiptReads++; return engine!.StillQueued(op); });
    var memory = new CloudTestAdapter(secrets.Id);
    engine = new CloudSyncEngine(CloudFakeService.Subject, secrets.Id, client, store, trust, device.Sign, [memory], null, () => feed.Now,
      new CloudSecretsClass(content, [adapter], new CloudMemorySlot()));
    return new Peer { Secrets = secrets, Engine = engine, Store = values, Memory = memory, Owner = owner, Adapter = adapter, Sync = store, SyncSlot = syncSlot, LedgerSlot = ledgerSlot,
      ReceiptReads = () => receiptReads };
  }
  private async Task<(CloudFakeService Feed, CloudSecretsFakeService Service, Peer A, Peer B)> Two()
  {
    var feed = new CloudFakeService();
    var service = new CloudSecretsFakeService { Now = feed.Now };
    var sa = new CloudSecretsTestDevice(service, "Studio PC"); var sb = new CloudSecretsTestDevice(service, "Mac mini", "macos");
    sa.Trust(sb); sb.Trust(sa);
    await sa.Handover.SetupSilentlyAsync();
    await sb.Handover.RequestApprovalAsync(); await sa.Handover.AnswerAllAsync(); Assert.True(await sb.Handover.ReceiveApprovalAsync());
    var trust = new CloudTestTrust();
    return (feed, service, Make(feed, service, sa, trust), Make(feed, service, sb, trust));
  }

  [Fact]
  public async Task Temporary_validation_and_read_back_failures_hold_only_their_record()
  {
    foreach (var validating in new[] { true, false })
    {
      var (_, _, a, b) = await Two();
      a.Store.Values["srv-1"] = "fixture-one"; a.Store.Values["srv-2"] = "fixture-two";
      if (validating) b.Store.ValidateWaitingId = "srv-1"; else b.Store.VerifyWaitingId = "srv-1";
      await a.Round(); await b.Engine.PullAsync(default);
      Assert.True(b.Store.Values.ContainsKey("srv-2"));
      Assert.Null(b.Owner.LastExchanged("srv-1"));
      b.Store.ValidateWaitingId = b.Store.VerifyWaitingId = null;
      await b.Engine.PullAsync(default);
      Assert.Equal(2, b.Store.Values.Count);
      Assert.NotNull(b.Owner.LastExchanged("srv-1"));
    }
  }

  [Fact]
  public async Task A_replaced_key_keeps_local_marks_exchange_times_and_the_sealed_bin_after_reopening()
  {
    var store = new Store(); store.Values["srv-1"] = "fixture-one"; store.Values["srv-2"] = "fixture-two";
    var folder = Path.Combine(root, "rotation");
    CloudSecretsDeleteOwner Owner() => new(store, folder, () => true, r => r.RecordId, store.RemoveAsync,
      serviceClock: () => 1_800_000_000_000,
      vanished: new((_, _, _) => Task.FromResult(CloudDeleteWitnessAnswer.NotAi), () => "pc", () => "PC"));
    var old = new CloudSecretsStoreKeys(1, new byte[32], new byte[32]);
    var owner = Owner(); owner.UseKeys(old);
    var rows = await owner.CaptureAsync();
    owner.Queued("upload-1", rows[0], 1000); owner.Confirmed("upload-1");
    store.Values.Remove("srv-1"); await owner.CaptureAsync();
    await owner.DeleteItemsAsync(await owner.ItemsAsync(), CloudDeleteScope.Everywhere,
      new(CloudDeleteBy.Person, "pc", "PC", null, null, 1_800_000_000_000, Guid.NewGuid().ToString("D")));
    var current = new CloudSecretsStoreKeys(2, Enumerable.Repeat((byte)2, 32).ToArray(), Enumerable.Repeat((byte)3, 32).ToArray()) { Earlier = epoch => epoch == 1 ? old : null };
    // A fresh owner exercises the disk/archive path, not an in-memory copy of its old state.
    owner = Owner(); owner.UseKeys(current);
    Assert.Single(await owner.NotHereAsync());
    Assert.Equal(1000, owner.AgreedAt(rows[0]));
    Assert.Single(await owner.BinGroupsAsync());
    owner = Owner(); owner.UseKeys(current);
    Assert.Single(await owner.NotHereAsync());
    Assert.Single(await owner.BinGroupsAsync());
  }

  [Fact]
  public async Task Many_missing_items_write_their_local_marks_once_and_never_send_deletes()
  {
    var store = new Store("mcp-user", CloudSecretsDomains.Mcp);
    for (var i = 0; i <= 100; i++) store.Values["item-" + i] = "fixture";
    var owner = new CloudSecretsDeleteOwner(store, Path.Combine(root, "marks"), () => true, r => r.RecordId, store.RemoveAsync,
      vanished: new((_, _, _) => Task.FromResult(CloudDeleteWitnessAnswer.NotAi), () => "pc", () => "PC"));
    var keys = new CloudSecretsStoreKeys(1, new byte[32], new byte[32]); owner.UseKeys(keys);
    await owner.CaptureAsync();
    for (var i = 0; i < 100; i++) store.Values.Remove("item-" + i);
    var writes = owner.Keeper.MarkWrites;
    Assert.Single(await owner.CaptureAsync());
    Assert.Equal(1, owner.Keeper.MarkWrites - writes);
    Assert.Equal(100, (await owner.NotHereAsync()).Count);
    Assert.Empty(await owner.CaptureRemovalsAsync());
    var reopened = new CloudSecretsDeleteOwner(store, Path.Combine(root, "marks"), () => true, r => r.RecordId, store.RemoveAsync);
    reopened.UseKeys(keys);
    Assert.Equal(100, (await reopened.NotHereAsync()).Count);
  }

  [Fact]
  public async Task An_unchanged_source_is_read_once_until_its_mark_changes_or_the_slow_look_is_due()
  {
    var (_, _, a, _) = await Two();
    var raw = new Store { ChangeMark = "one" }; raw.Values["srv-1"] = "fixture-one";
    long ticks = 0;
    var content = new CloudSecretsContent(CloudFakeService.Subject, a.Secrets.Id, a.Secrets.Handover);
    var adapter = new CloudSecretsLogicalAdapter(raw, content, a.Secrets.Id, null, () => "queue", _ => true, monotonicNow: () => ticks);
    await adapter.CaptureAsync(() => 1000, default);
    await adapter.CaptureAsync(() => 1001, default);
    Assert.Equal((1, 1), (raw.Captures, raw.Validations));
    raw.Values["srv-1"] = "fixture-two"; raw.ChangeMark = "two";
    await adapter.CaptureAsync(() => 1002, default);
    Assert.Equal((2, 2), (raw.Captures, raw.Validations));
    ticks = CloudSecretsLogicalAdapter.WholeLookMilliseconds;
    await adapter.CaptureAsync(() => 1003, default);
    Assert.Equal((3, 3), (raw.Captures, raw.Validations));
    adapter.Seal();
    await adapter.CaptureAsync(() => 1004, default);
    Assert.Equal((4, 4), (raw.Captures, raw.Validations));
  }

  [Fact]
  public async Task Settling_an_import_uses_one_targeted_read_and_no_full_capture()
  {
    var (_, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "fixture-one";
    await a.Round();
    await b.Engine.PullAsync(default);
    Assert.Equal(0, b.Store.Captures);
    Assert.Equal(1, b.Store.TargetReads);
  }

  [Fact]
  public async Task One_waiting_owner_does_not_hold_later_records_and_retries_without_a_new_pack()
  {
    var (feed, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "fixture-one"; a.Store.Values["srv-2"] = "fixture-two";
    b.Store.WaitingId = "srv-1";
    await a.Round(); await b.Round();
    Assert.False(b.Store.Values.ContainsKey("srv-1"));
    Assert.True(b.Store.Values.ContainsKey("srv-2"));
    var reopened = new CloudSyncStore(b.SyncSlot, b.LedgerSlot, CloudFakeService.Subject);
    var retained = reopened.Get("secrets.waitingRecords");
    Assert.NotNull(retained);
    Assert.False(retained.Contains("fixture-one", StringComparison.Ordinal));
    Assert.Equal(CloudSyncPhase.Waiting, b.Engine.State().Phase);
    Assert.Contains("saved items", b.Engine.State().Waiting);
    var saved = (CloudJson.Object)CloudJson.Parse(retained);
    var row = (CloudJson.Object)Assert.Single(saved.Members).Value;
    var sequence = long.Parse(CloudFields.Text(row, "seq"), System.Globalization.CultureInfo.InvariantCulture);
    Assert.True(b.Sync.GetLong("reportedSecretsSeq") < sequence);
    var count = feed.Segments;
    b.Store.WaitingId = null;
    await b.Engine.PullAsync(default);
    Assert.Equal(2, b.Store.Values.Count);
    Assert.Null(b.Sync.Get("secrets.waitingRecords"));
    Assert.Equal(count, feed.Segments);
  }

  [Fact]
  public async Task A_passing_remove_failure_retries_and_does_not_leave_an_intent()
  {
    var (feed, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "fixture-one";
    await a.Round(); await b.Round();
    await a.Owner.DeleteItemsAsync(await a.Owner.ItemsAsync(), CloudDeleteScope.Everywhere,
      new(CloudDeleteBy.Person, a.Secrets.Id, "PC A", null, null, feed.Now, Guid.NewGuid().ToString("D")));
    b.Store.RemoveWaits = true;
    await a.Round(); await b.Round();
    Assert.Single(b.Store.Values);
    Assert.Empty(await b.Owner.BinGroupsAsync());
    b.Store.RemoveWaits = false;
    await b.Engine.PullAsync(default);
    Assert.Empty(b.Store.Values);
    Assert.Single(await b.Owner.BinGroupsAsync());
  }

  [Fact]
  public async Task ForgetDisposesTheSecretSourcesOnce()
  {
    var (_, _, a, _) = await Two();
    a.Engine.Forget(); Assert.Equal(1, a.Store.Disposals);
    a.Engine.Forget(); Assert.Equal(1, a.Store.Disposals);
  }

  [Fact]
  public async Task NeverSentValuesHaveNoReceiptLookupsAtLaterLooks()
  {
    var (_, _, a, _) = await Two();
    a.Store.Values["too-large"] = string.Concat(Enumerable.Repeat("fixture ", 12_000));
    await a.Round(); await a.Round();
    Assert.Equal(0, a.ReceiptReads());
  }

  [Fact]
  public async Task A_saved_value_travels_sealed_in_a_saved_passwords_pack_and_memory_is_untouched()
  {
    var (feed, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "hunter2-fixture";
    await a.Round(); await b.Round();
    Assert.Equal("hunter2-fixture", b.Store.Values["srv-1"]);
    var page = await new CloudFeedClient(new CloudSyncEndpoint(CloudFakeService.Base, test: true), CloudFakeService.Subject,
      new CloudTestDevice(Guid.NewGuid().ToString("D"), feed), feed, new CloudSyncStore(new CloudMemorySlot(), new CloudMemorySlot(), CloudFakeService.Subject)).ChangesAsync(0, 128, default);
    var entry = Assert.Single(page.Segments);
    Assert.Equal("secrets", entry.StorageClass); Assert.Equal("secret", entry.Descriptor!.Purpose);
    Assert.Empty(b.Memory.Applied);
    // Nothing changed: nothing is sent again (the mark was written once the Cloud took it).
    await a.Round();
    Assert.Equal(1, feed.Segments);
  }

  [Fact]
  public async Task While_saved_passwords_are_locked_here_nothing_of_them_is_sent_and_memory_goes_on()
  {
    var (feed, _, a, _) = await Two();
    a.Secrets.Slots.Items.Remove("key");
    a.Store.Values["srv-1"] = "x";
    a.Memory.Add("note");
    await a.Round();
    Assert.Equal(1, feed.Segments);
    Assert.DoesNotContain(a.Engine.State().Phase, new[] { CloudSyncPhase.Sending });
    // The key arrives again: what waited goes now.
    a.Secrets.Handover.ForgetAfterRemoteSignOut();
    Assert.Equal(CloudSecretsProtection.Locked, a.Secrets.Handover.Protection());
  }

  [Fact]
  public async Task A_pack_of_an_older_key_generation_is_closed_not_parked_and_every_value_goes_again_under_the_new_key()
  {
    var (feed, service, a, b) = await Two();
    var lost = new CloudSecretsTestDevice(service, "Old");
    service.Due = new(service.Now, lost.Id, "Old", []);
    a.Store.Values["srv-1"] = "one";
    await a.Round();
    Assert.Equal(CloudSecretsKeyChange.Rotated, await a.Secrets.Handover.KeyChangeAsync());
    Assert.Equal(CloudSecretsKeyChange.TookCopy, await b.Secrets.Handover.KeyChangeAsync());
    await b.Round();
    Assert.False(b.Store.Values.ContainsKey("srv-1"));
    Assert.Contains(b.Engine.SecretsFeed!.Ledger.Refused, r => r.Reason == CloudSyncEngine.Superseded);
    await a.Round(); await b.Round();
    Assert.Equal("one", b.Store.Values["srv-1"]);
  }

  [Fact]
  public async Task A_removal_everywhere_travels_the_value_is_kept_away_after_and_comes_back_only_by_put_back()
  {
    var (feed, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "leaked";
    await a.Round(); await b.Round(); await a.Round();
    var actor = new CloudDeleteActor(CloudDeleteBy.Person, a.Secrets.Id, "Studio PC", null, null, feed.Now, Guid.NewGuid().ToString("D"));
    await a.Owner.DeleteItemsAsync([new("srv-1", "saved-passwords", "srv-1", "servers")], CloudDeleteScope.Everywhere, actor);
    Assert.False(a.Store.Values.ContainsKey("srv-1"));
    await a.Round(); await b.Round();
    Assert.False(b.Store.Values.ContainsKey("srv-1"));
    Assert.Single(await b.Owner.BinGroupsAsync());
    // The same value showing up again (a restore of an old folder) is kept away; it never travels back.
    b.Store.Values["srv-1"] = "leaked";
    await b.Round(); await a.Round();
    Assert.False(a.Store.Values.ContainsKey("srv-1"));
    var group = Assert.Single(await a.Owner.BinGroupsAsync());
    Assert.Single(await a.Owner.PutBackGroupAsync(group.Id));
    Assert.Equal("leaked", a.Store.Values["srv-1"]);
  }

  [Fact]
  public async Task A_removal_whose_value_changed_here_is_not_applied_and_a_put_relabelled_as_a_removal_is_never_authority()
  {
    var (feed, _, a, b) = await Two();
    a.Store.Values["srv-1"] = "v1";
    await a.Round(); await b.Round();
    b.Store.Values["srv-1"] = "v2-his-own";
    var actor = new CloudDeleteActor(CloudDeleteBy.Ai, a.Secrets.Id, "Studio PC", "s", null, feed.Now, Guid.NewGuid().ToString("D"));
    await a.Owner.DeleteItemsAsync([new("srv-1", "saved-passwords", "srv-1", "servers")], CloudDeleteScope.Everywhere, actor);
    await a.Round(); await b.Round();
    Assert.Equal("v2-his-own", b.Store.Values["srv-1"]);
    // A put sealed under the key but sent as an "archive": closed as not applied, nothing removed.
    var forged = a.Store.Record("srv-2", "x");
    b.Store.Values["srv-2"] = "x";
    var content = new CloudSecretsContent(CloudFakeService.Subject, a.Secrets.Id, a.Secrets.Handover);
    var env = content.Seal(forged.Canonical(), Guid.NewGuid().ToString("D"), "secret", a.Secrets.Local.Read()!.Epoch, "identity");
    var op = new CloudOperation(1, Guid.NewGuid().ToString("D"), a.Secrets.Id, CloudSecretsDomains.Server, "srv-2", "x", [], "archive", null, null, new("servers", "srv-2"),
      feed.Now, env.ToJson(), CloudOperation.PayloadHashOf(env.ToJson()));
    op = op with { Revision = op.OpId };
    await b.Adapter.ApplyAsync(op, new(a.Secrets.Id, 9, null, false), default);
    Assert.Equal("x", b.Store.Values["srv-2"]);
    Assert.Contains(CloudSecretsLogicalAdapter.NotAppliedWords, b.Adapter.Notices().Keys);
  }

  [Fact]
  public async Task Marks_kept_on_disk_are_keyed_and_name_no_value_id_or_source()
  {
    var (feed, _, a, _) = await Two();
    a.Store.Values["srv-1"] = "very-secret-value";
    await a.Round();
    var marks = Directory.GetFiles(Path.Combine(root, a.Secrets.Id, "known"));
    Assert.NotEmpty(marks);
    foreach (var file in marks)
    {
      var text = File.ReadAllText(file);
      Assert.DoesNotContain("very-secret-value", text); Assert.DoesNotContain("srv-1", text); Assert.DoesNotContain("servers", text);
    }
  }
}
