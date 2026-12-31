using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

// W31-PC 65/69/74: packing changes may change trips and scheduling, never the records or their wire format.
public sealed class W31PcEngineLoadTests
{
  private const string Device = "e3c75f30-363e-4323-a592-cf07fe14c4a6";
  private const string Domain = "brain/test";

  private sealed record Peer(CloudTestDevice Device, CloudFeedClient Client, CloudSyncStore Store, CloudSyncEngine Engine);
  private sealed record Pack(CloudChangeEntry Entry, byte[] Bytes, IReadOnlyList<CloudOperation> Operations);

  private static Peer Make(CloudFakeService service)
  {
    var device = new CloudTestDevice(Device, service);
    var store = new CloudSyncStore(new CloudMemorySlot(), new CloudMemorySlot(), CloudFakeService.Subject);
    var client = new CloudFeedClient(new CloudSyncEndpoint(CloudFakeService.Base, test: true), CloudFakeService.Subject,
      device, service, store, () => service.Now, new CloudSyncBackoff(store, () => service.Now, _ => 0));
    var trust = new CloudTestTrust(); trust.Trusted[Device] = device.Jwk;
    var engine = new CloudSyncEngine(CloudFakeService.Subject, Device, client, store, trust, device.Sign,
      [new CloudTestAdapter(Device), new CloudTestAdapter(Device, CloudProjectFoldersRules.Domain)], now: () => service.Now);
    return new(device, client, store, engine);
  }

  private static CloudOperation Operation(string entity, string text, string domain = Domain, long? offset = null) =>
    CloudOperation.Create(Device, domain, entity, [], "put", new("test-source", entity, offset), 1_763_000_000_000,
      CloudJson.Obj(("text", CloudJson.From(text))));

  private static string FileText(Random random)
  {
    var bytes = new byte[32 * 1024]; random.NextBytes(bytes);
    return Convert.ToBase64String(bytes);
  }

  private static async Task FlushAll(Peer peer)
  {
    for (var round = 0; peer.Store.QueuedCount > 0 && round < 32; round++)
    {
      var before = peer.Store.QueuedCount;
      await peer.Engine.FlushAsync(default);
      Assert.True(peer.Store.QueuedCount < before, "A bounded send must make progress while the fake service accepts it.");
    }
    Assert.Equal(0, peer.Store.QueuedCount);
    Assert.Empty(peer.Store.Parked);
  }

  private static async Task<IReadOnlyList<Pack>> Packs(Peer peer)
  {
    var page = await peer.Client.ChangesAsync(0, 128, default);
    Assert.False(page.HasMore);
    var packs = new List<Pack>();
    foreach (var entry in page.Segments)
    {
      var descriptor = Assert.IsType<CloudSegmentDescriptor>(entry.Descriptor);
      var url = Assert.IsType<Uri>(entry.GetUrl);
      Assert.Equal(CloudSignatureCheck.Valid, descriptor.Check(peer.Device.Jwk, CloudFakeService.Subject));
      var bytes = await peer.Client.DownloadAsync(url, CloudFeedClient.MaximumSegmentBytes, default);
      Assert.InRange(bytes.Length, 1, 262_144);
      Assert.Equal(bytes.LongLength, descriptor.Bytes);
      var plain = CloudBrainContent.Open(CloudContentEnvelope.Parse(bytes), CloudFakeService.Subject, CloudFakeService.BrainKey);
      var operations = CloudPackFormat.Decode(plain);
      Assert.Equal(operations.Count, descriptor.OpCount);
      packs.Add(new(entry, bytes, operations));
    }
    return packs;
  }

  private static void SameOperations(IReadOnlyList<CloudOperation> wanted, IReadOnlyList<Pack> packs)
  {
    var got = packs.SelectMany(p => p.Operations).ToArray();
    Assert.Equal(wanted.Count, got.Length);
    Assert.Equal(got.Length, got.Select(o => o.OpId).Distinct(StringComparer.Ordinal).Count());
    var byId = got.ToDictionary(o => o.OpId, StringComparer.Ordinal);
    foreach (var operation in wanted)
      Assert.Equal(CloudCanonical.Encode(operation.ToJson()), CloudCanonical.Encode(byId[operation.OpId].ToJson()));
  }

  [Fact]
  public void AnOutboxRowReusesItsDecodedOperationAcrossStateOnlyCopies()
  {
    var operation = Operation("note", "first");
    var row = new CloudOutboxRow(operation.OpId, Domain, CloudCanonical.Encode(operation.ToJson()), CloudOutboxState.Queued);
    var decoded = row.Operation;
    Assert.Same(decoded, row.Operation);
    Assert.Same(decoded, (row with { State = CloudOutboxState.Sent }).Operation);
    Assert.Equal(CloudCanonical.Encode(operation.ToJson()), CloudCanonical.Encode(decoded.ToJson()));
  }

  [Fact]
  public void ChangingCanonicalBytesInvalidatesBothReplacementAndInPlaceDecodeCaches()
  {
    var original = Operation("note", "first");
    var row = new CloudOutboxRow(original.OpId, Domain, CloudCanonical.Encode(original.ToJson()), CloudOutboxState.Queued);
    var decoded = row.Operation;
    var payload = CloudJson.Obj(("text", CloudJson.From("other")));
    var changed = original with { Payload = payload, PayloadHash = CloudOperation.PayloadHashOf(payload) };
    var replacement = CloudCanonical.Encode(changed.ToJson());
    var copied = row with { Bytes = replacement };
    Assert.NotSame(decoded, copied.Operation);
    Assert.Equal("other", ((CloudJson.Object)copied.Operation.Payload)["text"]!.AsString);
    Assert.Same(copied.Operation, copied.Operation);
    Assert.Equal(row.Bytes.Length, replacement.Length);
    replacement.CopyTo(row.Bytes, 0);
    Assert.NotSame(decoded, row.Operation);
    Assert.Equal("other", ((CloudJson.Object)row.Operation.Payload)["text"]!.AsString);
    Assert.Same(row.Operation, row.Operation);
  }

  [Fact]
  public async Task Five32KiBFilePiecesFitOneReadableSignedPackWithinTheUnchangedServiceBound()
  {
    Assert.Equal(262_144, CloudFeedClient.MaximumSegmentBytes);
    var service = new CloudFakeService(); var peer = Make(service); var random = new Random(741);
    var operations = Enumerable.Range(0, 5).Select(i => Operation("part-" + i, FileText(random), offset: i * 32_768L)).ToArray();
    peer.Store.Enqueue(operations);
    await FlushAll(peer);
    var packs = await Packs(peer);
    var pack = Assert.Single(packs);
    Assert.Equal(5, pack.Operations.Count);
    Assert.Equal(CloudPackFormat.Name, pack.Entry.Descriptor!.Format);
    SameOperations(operations, packs);
  }

  [Fact]
  public void SendingStatusCountsOneLogicalFileRatherThanItsFivePieces()
  {
    var peer = Make(new CloudFakeService());
    var operations = Enumerable.Range(0, 5).Select(i => Operation("piece-" + i, "fixture", offset: i * 32768L) with
    { Source = new("files/I26/fixture", "one-file.txt", i * 32768L, "same-content-version") }).ToArray();
    peer.Store.Enqueue(operations);
    Assert.Equal(5, peer.Store.QueuedCount);
    Assert.Equal(CloudSyncPhase.Sending, peer.Engine.State().Phase);
    Assert.Equal(1, peer.Engine.State().Sending);
    Assert.Equal("Sending 1", peer.Engine.State().Line);
  }

  [Fact]
  public void AutomaticServiceWaitHasNoActionPromptWhileExpiredSignInDoes()
  {
    var service = new CloudFakeService(); var peer = Make(service);
    peer.Client.Backoff.Failed(new CloudFailure("rate_limited", 429, true));
    var automatic = peer.Engine.State();
    Assert.Equal(CloudSyncPhase.Waiting, automatic.Phase); Assert.False(automatic.NeedsAction);
    Assert.Contains("resumes by itself", automatic.Line); Assert.DoesNotContain("Waiting:", automatic.Line);
    peer.Client.Backoff.Failed(new CloudFailure("sign_in_required", 401));
    var signIn = peer.Engine.State();
    Assert.True(signIn.NeedsAction); Assert.Contains("sign in", signIn.Line);
  }

  [Fact]
  public void UnsupportedSavedKindIsAnHonestAutomaticWaitRatherThanLevel()
  {
    var peer = Make(new CloudFakeService());
    peer.Store.WaitForKind(new(1, Device, ["brain/future-kind"]));
    var state = peer.Engine.State();
    Assert.Equal(CloudSyncPhase.Waiting, state.Phase); Assert.Equal(1, state.KindWaiting);
    Assert.False(state.NeedsAction); Assert.Contains("does not read yet", state.Line);
  }

  [Fact]
  public async Task AFullPlainCandidateThatExceedsTheSealedBoundIsCutSmallerWithoutLosingOrParkingRecords()
  {
    var service = new CloudFakeService(); var peer = Make(service); var random = new Random(742);
    var empty = Enumerable.Range(0, 6).Select(i => Operation("part-" + i, "", offset: i * 32_768L)).ToArray();
    var roomPerPart = (CloudSyncEngine.MaximumPackPlainBytes - CloudPackFormat.Encode(empty).Length) / empty.Length;
    // All JSON-safe single-byte characters, including DEL. Uniform data here compresses worse than base64 and
    // makes the signed envelope, rather than the plain-size estimate, decide the safe cut.
    var alphabet = Enumerable.Range(32, 96).Select(n => (char)n).Where(c => c is not ('"' or '\\')).ToArray();
    var operations = empty.Select(op =>
    {
      var text = new string(Enumerable.Range(0, roomPerPart).Select(_ => alphabet[random.Next(alphabet.Length)]).ToArray());
      var payload = CloudJson.Obj(("text", CloudJson.From(text)));
      return op with { Payload = payload, PayloadHash = CloudOperation.PayloadHashOf(payload) };
    }).ToArray();
    var candidate = CloudPackFormat.Encode(operations);
    Assert.InRange(candidate.Length, 1, CloudSyncEngine.MaximumPackPlainBytes);
    var tooLarge = CloudBrainContent.Seal(candidate, CloudBytes.NewTransportId(), "brain", 1, "gzip", CloudFakeService.Subject, CloudFakeService.BrainKey).Canonical();
    Assert.True(tooLarge.Length > CloudFeedClient.MaximumSegmentBytes, "The fixture must exercise the sealed-size fallback.");
    peer.Store.Enqueue(operations);
    await FlushAll(peer);
    var packs = await Packs(peer);
    Assert.True(packs.Count > 1);
    SameOperations(operations, packs);
  }

  [Fact]
  public async Task OrdinaryRecordsOvertakeOlderFilePartsAndProjectFilesAlternateWithTheBacklog()
  {
    var service = new CloudFakeService(); var peer = Make(service); var random = new Random(651);
    var oldFiles = Enumerable.Range(0, 12).Select(i => Operation("old-file-" + i, FileText(random), offset: i * 32_768L)).ToArray();
    var projectFiles = Enumerable.Range(0, 11).Select(i => Operation("project-file-" + i, FileText(random), CloudProjectFoldersRules.Domain, i * 32_768L)).ToArray();
    var ordinary = Operation("recent-note", "A small edit behind both older file queues.");
    CloudOperation[] operations = [.. oldFiles, .. projectFiles, ordinary];
    peer.Store.Enqueue(operations);
    await FlushAll(peer);
    var packs = await Packs(peer);
    Assert.Equal(ordinary.OpId, Assert.Single(packs[0].Operations).OpId);
    Assert.Null(packs[0].Operations[0].Source.Offset);
    var fileDomains = packs.Skip(1).Select(p => Assert.Single(p.Entry.Descriptor!.Domains)).ToArray();
    Assert.Equal([CloudProjectFoldersRules.Domain, Domain, CloudProjectFoldersRules.Domain, Domain, CloudProjectFoldersRules.Domain, Domain], fileDomains);
    Assert.All(packs.Skip(1), p => Assert.All(p.Operations, op => Assert.NotNull(op.Source.Offset)));
    SameOperations(operations, packs);
  }
}
