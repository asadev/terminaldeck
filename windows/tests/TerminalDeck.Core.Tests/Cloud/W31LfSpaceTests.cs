using System.Globalization;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfSpaceTests
{
  private static CloudSegmentDescriptor Descriptor(IReadOnlyList<string> ids, string domain = "project-folders", int epoch = 1) =>
    new(CloudBytes.NewTransportId(), CloudBytes.NewTransportId(), "brain", "brain", [domain], epoch, new string('a', 64), 1, ids.Count, CloudPackFormat.Name, "fixture-signature");

  [Fact]
  public void Only_wholly_replaced_complete_packs_are_named_and_receipts_survive_the_64_pack_cache_and_restart()
  {
    var slot = new CloudMemorySlot(); var ledger = new CloudMemorySlot();
    var store = new CloudSyncStore(slot, ledger, CloudFakeService.Subject);
    string[] old = ["old-0", "old-1"], current = ["current-0", "current-1"];
    CloudSpaceFile file = new([current, old]);
    store.NoteReceivedPack(Descriptor(old), 1, old);
    store.NoteReceivedPack(Descriptor([current[0]]), 2, [current[0]]);
    Assert.Empty(store.ProjectSpaceNames([file], 100)); // one part of its replacement is not proof
    store.NoteReceivedPack(Descriptor([current[1]]), 3, [current[1]]);
    Assert.Equal([1UL], store.ProjectSpaceNames([file], 3));
    Assert.Empty(store.ProjectSpaceNames([file], 2));
    Assert.Empty(store.ProjectSpaceNames([file], 3, new HashSet<ulong> { 1 }));
    Assert.Empty(store.ProjectSpaceNames([file], 3, keyEpoch: 2));
    var device = Guid.NewGuid().ToString("D");
    for (ulong seq = 4; seq < 75; seq++)
    {
      var op = CloudOperation.Create(device, "brain/test", "record-" + seq, [], "put", new("test", "record-" + seq), 100, CloudJson.Obj());
      store.Enqueue([op]); var descriptor = Descriptor([op.OpId], "brain/test");
      store.SaveSegment(new(descriptor, [1], [op.OpId])); store.Acknowledge(descriptor.SegmentId, seq);
    }
    Assert.Equal([1UL], new CloudSyncStore(slot, ledger, CloudFakeService.Subject).ProjectSpaceNames([file], 74));
  }

  [Fact]
  public void Mixed_record_packs_missing_receipts_refusals_and_current_records_stay_out()
  {
    var store = new CloudSyncStore(new CloudMemorySlot(), new CloudMemorySlot(), CloudFakeService.Subject);
    store.NoteReceivedPack(Descriptor(["old", "unrelated"]), 1, ["old", "unrelated"]);
    store.NoteReceivedPack(Descriptor(["new"]), 2, ["new"]);
    Assert.Empty(store.ProjectSpaceNames([new([new[] { "new" }, new[] { "old" }])], 2));
    Assert.Throws<CloudFailure>(() => store.NoteReceivedPack(Descriptor(["a", "b"]), 3, ["a"]));
    var clean = new CloudSyncStore(new CloudMemorySlot(), new CloudMemorySlot(), CloudFakeService.Subject);
    clean.NoteReceivedPack(Descriptor(["old"]), 1, ["old"]); clean.NoteReceivedPack(Descriptor(["new"]), 2, ["new"]);
    Assert.Equal([1UL], clean.ProjectSpaceNames([new([new[] { "new" }, new[] { "old" }])], 2));
    clean.Set(CloudSyncEngine.RefusedRecordPrefix + "old", "invalid_request");
    Assert.Empty(clean.ProjectSpaceNames([new([new[] { "new" }, new[] { "old" }])], 2));
  }

  private static (CloudFolderOwner Owner, string Project, string State) ProjectOwner(CloudFolderFixture f, string peer)
  {
    var project = Path.Combine(f.Base, peer, "project"); var state = Path.Combine(f.Base, peer, "state"); Directory.CreateDirectory(project);
    var owner = new CloudFolderOwner(f.DeviceA, Path.Combine(f.Base, peer, "unused"), state, f.Keeper(peer), () => true,
      CloudFileKind.ProjectFolders, freeDisk: () => 500_000_000_000, now: () => f.Clock.Ms,
      roots: new CloudFolderRoots(new Dictionary<string, string> { [CloudProjectFoldersRules.Key("fixture")] = project }));
    owner.MarkCloudRead(); return (owner, project, state);
  }
  private static async Task<IReadOnlyList<CloudOperation>> CaptureVersion(CloudFolderFixture f, CloudFolderOwner owner, string project, string text)
  {
    CloudFolderFixture.WriteAt(project, "notes/example.md", text, f.Clock.Ms); f.Clock.Advance(4_000); await owner.SendNowAsync();
    var capture = await owner.CaptureAsync(() => f.Clock.Ms, default); Assert.NotEmpty(capture.Operations); capture.Commit();
    f.Clock.Advance(10_000); return capture.Operations;
  }

  [Fact]
  public async Task The_owner_lists_the_actual_record_ids_but_keeps_pending_and_missing_chain_paths_out()
  {
    using var f = new CloudFolderFixture(); var (owner, project, _) = ProjectOwner(f, "source");
    var first = await CaptureVersion(f, owner, project, "first"); var second = await CaptureVersion(f, owner, project, "second");
    var page = await owner.ReplacedProjectFilesAsync(null, 1);
    var file = Assert.Single(page.Files); Assert.Equal(second.Select(op => op.OpId), file.Versions[0]); Assert.Equal(first.Select(op => op.OpId), file.Versions[1]);
    Assert.NotNull(page.Next); Assert.Empty((await owner.ReplacedProjectFilesAsync(page.Next, 1)).Files);
    // An uncommitted new local cursor may not be counted as settled.
    CloudFolderFixture.WriteAt(project, "notes/example.md", "third", f.Clock.Ms); await owner.SendNowAsync();
    Assert.Empty((await owner.ReplacedProjectFilesAsync(null, 128)).Files);
    (await owner.CaptureAsync(() => f.Clock.Ms, default)).Commit();
    Assert.Single((await owner.ReplacedProjectFilesAsync(null, 128)).Files);
    var key = CloudProjectFoldersRules.Key("fixture");
    // A newer partial incoming version keeps this path out, even before it has an assembled resource row.
    var incomingCopy = Path.Combine(f.Base, "incoming-copy");
    CloudFolderFixture.WriteAt(incomingCopy, key + "/notes/example.md", new string('x', 70_000), f.Clock.Ms);
    var engine = new CloudFolderEngine(Path.Combine(f.Base, "incoming-state"), incomingCopy, f.DeviceB, "I26", "projects", () => f.Clock.Ms);
    engine.SetNextParents(key + "/notes/example.md", [Guid.NewGuid().ToString("D")]); engine.ReconcileAll();
    var incoming = engine.JournalAfter(0).SelectMany(engine.Operations).ToArray();
    await owner.ApplyAsync(incoming[0], new(f.DeviceB, 5, null, false), default); await owner.SettleAsync(default);
    Assert.Empty((await owner.ReplacedProjectFilesAsync(null, 128)).Files);
    foreach (var op in incoming.Skip(1)) await owner.ApplyAsync(op, new(f.DeviceB, 5, null, false), default);
    await owner.SettleAsync(default);
    Assert.Empty((await owner.ReplacedProjectFilesAsync(null, 128)).Files); // missing ancestry remains unknown
  }

  private sealed class SpaceHttp(CloudFakeService service) : ICloudSyncHttp
  {
    public readonly List<CloudJson.Object> Pages = [];
    public bool MissingRoute;
    public Task<CloudSyncHttpResponse> SendAsync(CloudSyncHttpRequest request, CancellationToken ct)
    {
      if (request.Url.AbsolutePath != "/v1/space/may-go") return service.SendAsync(request, ct);
      if (MissingRoute) return Task.FromResult(new CloudSyncHttpResponse(404, CloudCanonical.Encode(CloudJson.Obj(("error", CloudJson.Obj(("code", CloudJson.From("not_found"))))))));
      Assert.Equal("POST", request.Method); Assert.True(request.Headers.ContainsKey("X-TD-Device"));
      var body = Assert.IsType<CloudJson.Object>(CloudJson.Parse(request.Body)); Pages.Add(body);
      var waiting = body["state"]?.AsString == "waiting";
      Assert.DoesNotContain(body.Members, field => field.Key == "state" && field.Value.AsString == "off");
      ulong? next = null;
      if (!waiting)
      {
        var from = ulong.Parse(body["from"]!.AsString!, CultureInfo.InvariantCulture); var through = ulong.Parse(body["through"]!.AsString!, CultureInfo.InvariantCulture);
        Assert.True(through > 0); Assert.Equal(0UL, (from - 1) % 4096);
        Assert.True(Assert.IsType<CloudJson.Array>(body["packs"]).Items.Count <= 2048);
        if (through - from >= 4096) next = from + 4096;
      }
      return Task.FromResult(new CloudSyncHttpResponse(200, CloudCanonical.Encode(CloudJson.Obj(("next", next is { } n ? CloudJson.From(n.ToString(CultureInfo.InvariantCulture)) : CloudJson.Null.Value),
        ("named", CloudJson.From(waiting ? 0 : 1)), ("refused", CloudJson.From(0))))));
    }
  }

  [Theory]
  [InlineData("Arrived")]
  [InlineData("ArrivalVersions")]
  [InlineData("Heads")]
  [InlineData("Applying")]
  [InlineData("Gone")]
  [InlineData("LocalMark")]
  public async Task An_owner_wait_or_removal_mark_keeps_the_whole_path_out(string waiting)
  {
    using var f = new CloudFolderFixture(); var (owner, project, state) = ProjectOwner(f, "waiting");
    await CaptureVersion(f, owner, project, "first"); await CaptureVersion(f, owner, project, "second");
    Assert.Single((await owner.ReplacedProjectFilesAsync(null, 128)).Files);
    var path = CloudProjectFoldersRules.Key("fixture") + "/notes/example.md";
    if (waiting == "LocalMark") new CloudDeleteState(new CloudFileSlot(Path.Combine(state, "delete-state.json"))).PutMark(new(path, CloudLocalMark.NotOnThisPc, f.Clock.Ms));
    else
    {
      var statePath = Path.Combine(state, "folder.json");
      var saved = System.Text.Json.Nodes.JsonNode.Parse(File.ReadAllText(statePath))!;
      if (waiting == "Arrived") saved[waiting] = new System.Text.Json.Nodes.JsonArray(path);
      else if (waiting == "ArrivalVersions") saved[waiting] = new System.Text.Json.Nodes.JsonObject { ["fixture"] = new System.Text.Json.Nodes.JsonObject { ["Path"] = path } };
      else if (waiting == "Gone") saved[waiting] = new System.Text.Json.Nodes.JsonObject { [path] = f.Clock.Ms };
      else if (waiting == "Applying") saved["Delete"]![waiting] = new System.Text.Json.Nodes.JsonArray(path);
      else saved["Delete"]![waiting] = new System.Text.Json.Nodes.JsonObject { [path] = new System.Text.Json.Nodes.JsonObject { ["Place"] = path } };
      File.WriteAllText(statePath, saved.ToJsonString());
    }
    var (reopened, _, _) = ProjectOwner(f, "waiting");
    Assert.Empty((await reopened.ReplacedProjectFilesAsync(null, 128)).Files);
  }

  [Fact]
  public async Task A_round_sends_only_two_real_pages_and_the_existing_wake_continues_the_third()
  {
    using var f = new CloudFolderFixture(); var (owner, project, _) = ProjectOwner(f, "pages");
    var first = await CaptureVersion(f, owner, project, "first"); var second = await CaptureVersion(f, owner, project, "second");
    var service = new CloudFakeService { FirstSeq = 8194 }; var http = new SpaceHttp(service);
    var device = new CloudTestDevice(f.DeviceA, service); var trust = new CloudTestTrust(); trust.Trusted[f.DeviceA] = device.Jwk;
    var ledger = new CloudMemorySlot(); new CloudFeedLedger(ledger).Pass(8193);
    var store = new CloudSyncStore(new CloudMemorySlot(), ledger, CloudFakeService.Subject);
    store.Set("space.historyTarget", "8193"); store.Set("space.historyCursor", "8193");
    var oldIds = first.Select(op => op.OpId).ToArray(); var newIds = second.Select(op => op.OpId).ToArray();
    store.NoteReceivedPack(Descriptor(oldIds), 1, oldIds); store.NoteReceivedPack(Descriptor(newIds), 8193, newIds);
    var client = new CloudFeedClient(new(CloudFakeService.Base, test: true), CloudFakeService.Subject, device, http, store, () => service.Now);
    var engine = new CloudSyncEngine(CloudFakeService.Subject, f.DeviceA, client, store, trust, device.Sign, [owner], now: () => service.Now);
    var wakes = 0; engine.WorkReady += () => wakes++;
    try
    {
      await engine.SyncAsync(default); Assert.Equal(2, http.Pages.Count); Assert.True(engine.HasScheduledWork); Assert.True(wakes > 0);
      await engine.SyncAsync(default); Assert.Equal(3, http.Pages.Count); Assert.False(engine.HasScheduledWork);
      Assert.Equal(["1", "4097", "8193"], http.Pages.Select(page => page["from"]?.AsString));
    }
    finally { engine.Forget(); }
  }

  [Fact]
  public async Task Real_capture_receipts_publish_the_replaced_pack_and_a_disabled_route_never_stops_record_sync()
  {
    using var f = new CloudFolderFixture(); var service = new CloudFakeService(); var http = new SpaceHttp(service);
    var device = new CloudTestDevice(f.DeviceA, service); var trust = new CloudTestTrust(); trust.Trusted[f.DeviceA] = device.Jwk;
    var store = CloudSyncStore.InFolder(Path.Combine(f.Base, "account"), CloudFakeService.Subject);
    var client = new CloudFeedClient(new(CloudFakeService.Base, test: true), CloudFakeService.Subject, device, http, store, () => service.Now);
    var (owner, project, _) = ProjectOwner(f, "producer");
    var engine = new CloudSyncEngine(CloudFakeService.Subject, f.DeviceA, client, store, trust, device.Sign, [owner], now: () => service.Now);
    await CaptureVersion(f, owner, project, "first");
    // The fixture above committed the cursor: enqueue its retained journal exactly as a prior capture did.
    var first = CloudFolderFixture.Journal(owner); store.Enqueue(first);
    await engine.SettledRoundAsync(); Assert.Empty(http.Pages);
    var second = await CaptureVersion(f, owner, project, "second"); store.Enqueue(second);
    await engine.SettledRoundAsync();
    var page = Assert.Single(http.Pages); Assert.Equal("level", page["state"]?.AsString);
    Assert.Equal("1", Assert.Single(Assert.IsType<CloudJson.Array>(page["packs"]).Items).AsString);
    store.Set("secrets.waitingRecords", "{\"fixture\":{\"seq\":\"1\"}}");
    await engine.SettledRoundAsync();
    Assert.Equal("waiting", http.Pages[^1]["state"]?.AsString); Assert.Contains(1UL, engine.WaitingSecretSequences);
    store.Set("secrets.waitingRecords", null); await engine.SettledRoundAsync();
    Assert.Equal("level", http.Pages[^1]["state"]?.AsString);
    // An upgrade with a pre-existing feed position and no receipt inventory rebuilds it from signed whole packs.
    var statePath = Path.Combine(f.Base, "account", "sync", "state.json");
    var saved = Assert.IsType<CloudJson.Object>(CloudJson.Parse(File.ReadAllBytes(statePath)));
    var metadata = Assert.IsType<CloudJson.Object>(saved["metadata"]);
    var legacy = new CloudJson.Object(saved.Members.Where(field => field.Key is not ("spaceEvidence" or "segments" or "metadata"))
      .Concat(new[] { KeyValuePair.Create("segments", (CloudJson)CloudJson.Arr([])),
        KeyValuePair.Create("metadata", (CloudJson)new CloudJson.Object(metadata.Members.Where(field => !field.Key.StartsWith("space.", StringComparison.Ordinal)).ToArray())) }).ToArray());
    engine.Forget(); File.WriteAllBytes(statePath, CloudCanonical.Encode(legacy)); File.Delete(statePath + ".capture-journal");
    var listsBeforeUpgrade = http.Pages.Count; var readsBeforeUpgrade = service.Log.Count(line => line.Contains("/transfers/", StringComparison.Ordinal));
    var reopened = CloudSyncStore.InFolder(Path.Combine(f.Base, "account"), CloudFakeService.Subject);
    var renewedClient = new CloudFeedClient(new(CloudFakeService.Base, test: true), CloudFakeService.Subject, device, http, reopened, () => service.Now);
    engine = new(CloudFakeService.Subject, f.DeviceA, renewedClient, reopened, trust, device.Sign, [owner], now: () => service.Now);
    await engine.SettledRoundAsync(); Assert.Equal("level", http.Pages[^1]["state"]?.AsString);
    Assert.Equal(listsBeforeUpgrade + 1, http.Pages.Count); Assert.True(service.Log.Count(line => line.Contains("/transfers/", StringComparison.Ordinal)) > readsBeforeUpgrade);
    Assert.Equal(reopened.Get("space.historyTarget"), reopened.Get("space.historyCursor"));
    Assert.Equal("1", Assert.Single(Assert.IsType<CloudJson.Array>(http.Pages[^1]["packs"]).Items).AsString);
    Assert.Equal(2, service.Segments); // verification never reapplies or uploads the old file
    service.Now += 86_400_001; http.MissingRoute = true;
    await engine.SettledRoundAsync(); Assert.True(renewedClient.Backoff.MaySend); Assert.Null(renewedClient.Backoff.Blocked);
    engine.Forget();
  }

  [Fact]
  public async Task Pages_are_bounded_and_cleared_service_positions_are_passed_without_a_password_wait()
  {
    var pages = CloudSpaceNames.Pages([1, 4096, 4097, 8193], 8193, Guid.NewGuid().ToString("D")).ToArray();
    Assert.Equal([1UL, 4097UL, 8193UL], pages.Select(page => page.From)); Assert.Equal(["1", "4096"], pages[0].Packs);
    Assert.Equal(["4097"], pages[1].Packs); Assert.Equal(["8193"], pages[2].Packs);
    var cleared = CloudFeedClient.ParseEntry(CloudJson.Obj(("seq", CloudJson.From("1")), ("class", CloudJson.From("secrets")),
      ("locked", CloudJson.From(true)), ("keyEpoch", CloudJson.From(0))));
    Assert.True(cleared.Cleared);
    var ordinary = CloudFeedClient.ParseEntry(CloudJson.Obj(("seq", CloudJson.From("1")), ("class", CloudJson.From("secrets")), ("locked", CloudJson.From(true))));
    Assert.False(ordinary.Cleared);
    var ledger = new CloudFeedLedger(new CloudMemorySlot());
    var feed = new CloudJudgedFeed(CloudFakeService.Subject, "secrets", new OneFeed(cleared.ToFeedEntry()), new NoSink(), new CloudTestTrust(), ledger);
    await feed.PullAsync(default); Assert.Equal(1UL, ledger.Cursor); Assert.Empty(ledger.Refused); Assert.Empty(ledger.Deferred);
  }
  private sealed class OneFeed(CloudFeedEntry entry) : ICloudFeed
  { public Task<IReadOnlyList<CloudFeedEntry>> ChangesAsync(ulong after, int limit, CancellationToken ct) => Task.FromResult<IReadOnlyList<CloudFeedEntry>>(after == 0 ? [entry] : []); }
  private sealed class NoSink : ICloudPackSink
  { public Task ApplyAsync(CloudFeedEntry entry, CloudSegmentDescriptor descriptor, string signer, bool late, CancellationToken ct) => throw new InvalidOperationException("A cleared position has no pack."); }
}
