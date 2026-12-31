using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudSyncStoreLoadTests
{
  private const string Subject = "38fdae8d-01e6-432d-b2c9-d40fe9996b5f", Device = "e3c75f30-363e-4323-a592-cf07fe14c4a6";
  private const string Files = "brain/files/i01", Notes = "brain/test";
  private sealed class Slot : ICloudLedgerSlot
  {
    private byte[]? bytes;
    internal int Writes;
    internal bool FailNext;
    public byte[]? Read() => bytes?.ToArray();
    public void Write(byte[] value)
    {
      if (FailNext) { FailNext = false; throw new IOException("fixture write failed"); }
      bytes = value.ToArray(); Writes++;
    }
  }
  private static CloudSyncStore Make(Slot slot) => new(slot, new Slot(), Subject);
  private static CloudOperation Op(string record, string domain = Notes, long? offset = null, string? hash = null, string text = "fixture") =>
    CloudOperation.Create(Device, domain, record, [], "put", new("fixture-source", record, offset, hash), 1_763_000_000_000,
      CloudJson.Obj(("text", CloudJson.From(text))));
  private static CloudSealedSegment Seal(params CloudOperation[] operations)
  {
    var descriptor = new CloudSegmentDescriptor(CloudBytes.NewTransportId(), CloudBytes.NewTransportId(), "brain", "brain",
      operations.Select(o => o.Domain).Distinct().ToArray(), 1, CloudBytes.Sha256Hex([1, 2, 3]), 3, operations.Length, CloudPackFormat.Name, "fixture");
    return new(descriptor, [1, 2, 3], operations.Select(o => o.OpId).ToArray());
  }
  private static long Bytes(params CloudOperation[] operations) => operations.Sum(o => (long)CloudCanonical.Encode(o.ToJson()).Length);

  [Fact]
  public void Carried_counts_follow_parts_parking_sealing_receipts_drops_and_restart()
  {
    var slot = new Slot(); var store = Make(slot);
    var parts = Enumerable.Range(0, 3).Select(i => Op("notes/file.md", Files, i * 32_768L, "version-a")).ToArray();
    var note = Op("note"); var other = Op("other", "brain/other");
    Assert.Equal(5, store.Enqueue([.. parts, note, other]));
    Assert.Equal(5, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount); Assert.Equal(5, store.OperationCount);
    Assert.Equal(Bytes(parts), store.QueuedBytes([Files]));
    Assert.Equal(Bytes(parts) + Bytes(note, other), store.QueuedBytes([Files, Notes, "brain/other", Files]));
    Assert.Equal(Bytes(parts), store.QueuedBytes(new HashSet<string>(StringComparer.OrdinalIgnoreCase) { Files.ToUpperInvariant() }));
    store.MarkAlone([parts[1].OpId]);
    store.Park(parts[0].OpId, "fixture", 1_000);
    Assert.Equal(4, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount);
    Assert.Equal(Bytes(parts), store.QueuedBytes([Files]));
    Assert.DoesNotContain(store.Pending(2_000), r => r.OpId == parts[0].OpId);
    Assert.Contains(store.Pending(61_000), r => r.OpId == parts[0].OpId);
    var first = Seal(parts[1], parts[2]);
    store.SaveSegment(first);
    Assert.Equal(4, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount);
    store.Acknowledge(first.Descriptor.SegmentId, 1);
    Assert.Equal(2, store.QueuedCount); Assert.Equal(2, store.LogicalQueuedCount); Assert.Equal(3, store.OperationCount);
    Assert.Equal(Bytes(parts[0]), store.QueuedBytes([Files]));
    var retry = Seal(parts[0]);
    store.SaveSegment(retry);
    Assert.Equal(3, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount);
    store.RetireSegment(retry.Descriptor.SegmentId);
    Assert.Equal(3, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount);
    store.DropQueued(r => r.OpId == note.OpId);
    Assert.Equal(2, store.QueuedCount); Assert.Equal(2, store.LogicalQueuedCount);
    var nextVersion = Op("notes/file.md", Files, 0, "version-b");
    store.Enqueue([nextVersion]);
    Assert.Equal(3, store.QueuedCount); Assert.Equal(3, store.LogicalQueuedCount);
    var again = Make(slot);
    Assert.Equal(store.QueuedCount, again.QueuedCount); Assert.Equal(store.LogicalQueuedCount, again.LogicalQueuedCount);
    Assert.Equal(store.OperationCount, again.OperationCount); Assert.Equal(store.QueuedBytes([Files, "brain/other"]), again.QueuedBytes([Files, "brain/other"]));
    Assert.Equal(store.Outbox.Select(r => r.OpId), again.Outbox.Select(r => r.OpId));
    Assert.True(again.IsApplied(note.OpId));
  }

  [Fact]
  public void Empty_duplicate_and_already_set_bookkeeping_does_not_write_or_encode_the_whole_queue()
  {
    var slot = new Slot(); var store = Make(slot);
    var op = Op("large-note", text: new string('x', 16_000));
    store.Enqueue([op]); store.Set("fixture", "same"); store.MarkAlone([op.OpId]); store.WaitForKind(new(5, Device, [Notes])); store.NoteOtherClass(8);
    var writes = slot.Writes;
    Assert.Equal(0, store.Enqueue([])); Assert.Equal(0, store.Enqueue([op]));
    store.Set("fixture", "same"); store.Set("absent", null); store.MarkAlone([op.OpId, "unknown"]);
    store.Park("unknown", "fixture", 1); store.DropQueued(_ => false); store.MarkSentOnce("unknown");
    store.WaitForKind(new(5, Device, ["ignored-duplicate"])); store.KindTaken(99); store.NoteOtherClass(8);
    store.MarkApplied([op.OpId]); store.MarkApplied([]);
    Assert.Equal(writes, slot.Writes);
    var before = GC.GetAllocatedBytesForCurrentThread();
    store.MarkApplied([op.OpId]);
    var allocated = GC.GetAllocatedBytesForCurrentThread() - before;
    Assert.True(allocated < 8_192, $"A no-op rebuilt the queue with {allocated} allocated bytes.");
    var segment = Seal(op);
    store.SaveSegment(segment); store.MarkSentOnce(segment.Descriptor.SegmentId);
    writes = slot.Writes;
    store.MarkSentOnce(segment.Descriptor.SegmentId);
    Assert.Equal(writes, slot.Writes);
    store.RetireSegment(segment.Descriptor.SegmentId); writes = slot.Writes;
    store.RetireSegment(segment.Descriptor.SegmentId);
    Assert.Equal(writes, slot.Writes);
    var retry = Seal(op); store.SaveSegment(retry); store.Acknowledge(retry.Descriptor.SegmentId, 10); writes = slot.Writes;
    store.Acknowledge(retry.Descriptor.SegmentId, 10);
    Assert.Equal(writes, slot.Writes);
    Assert.Equal(0, store.OperationCount); Assert.Equal(0, store.QueuedCount); Assert.Equal(0, store.LogicalQueuedCount);
  }

  [Fact]
  public void Failed_writes_rebuild_every_index_from_the_last_durable_state()
  {
    var slot = new Slot(); var store = Make(slot);
    var first = Op("notes/file.md", Files, 0, "version-a"); var second = Op("notes/file.md", Files, 32_768, "version-a");
    store.Enqueue([first, second]);
    void Fails(Action change) { slot.FailNext = true; Assert.Throws<IOException>(change); }
    Fails(() => store.Park(first.OpId, "fixture", 1));
    Assert.Equal(2, store.QueuedCount); Assert.Equal(1, store.LogicalQueuedCount); Assert.Empty(store.Parked);
    var added = Op("not-saved");
    Fails(() => store.Enqueue([added]));
    Assert.False(store.IsApplied(added.OpId)); Assert.Equal(2, store.OperationCount);
    Fails(() => store.DropQueued(_ => true));
    Assert.Equal(2, store.QueuedCount); Assert.Equal(Bytes(first, second), store.QueuedBytes([Files]));
    Fails(() => store.Set("not-saved", "value")); Assert.Null(store.Get("not-saved"));
    Fails(() => store.MarkApplied([added.OpId])); Assert.False(store.IsApplied(added.OpId));
    Fails(() => store.WaitForKind(new(1, Device, [Files]))); Assert.Empty(store.KindWaiting);
    var segment = Seal(first, second);
    Fails(() => store.SaveSegment(segment));
    Assert.Null(store.Unacknowledged()); Assert.All(store.Outbox, r => Assert.Equal(CloudOutboxState.Queued, r.State));
    store.SaveSegment(segment);
    Fails(() => store.Acknowledge(segment.Descriptor.SegmentId, 1));
    Assert.NotNull(store.Unacknowledged()); Assert.All(store.Outbox, r => Assert.Equal(CloudOutboxState.Sealed, r.State));
    Assert.Equal(2, store.QueuedCount); Assert.Equal(1, store.LogicalQueuedCount); Assert.Equal(Bytes(first, second), store.QueuedBytes([Files]));
    store.Acknowledge(segment.Descriptor.SegmentId, 1);
    Assert.Equal(0, store.QueuedCount); Assert.Equal(0, store.LogicalQueuedCount); Assert.Equal(0, store.QueuedBytes([Files]));
    Assert.Equal(0, Make(slot).OperationCount);
  }

  [Fact]
  public void Parts_without_a_content_hash_do_not_guess_that_different_revisions_are_one()
  {
    var store = Make(new Slot());
    var first = Op("same-source", Files, 0); var second = Op("same-source", Files, 32_768);
    var recordA = Op("ordinary"); var recordB = Op("ordinary");
    store.Enqueue([first, second, recordA, recordB]);
    Assert.Equal(4, store.LogicalQueuedCount);
    var id = store.OutboxId();
    Assert.Equal(id, store.OutboxId());
  }

  [Fact]
  public async Task Concurrent_receipt_readers_share_one_decoded_operation_and_its_matching_bytes()
  {
    var operation = Op("concurrent", text: new string('x', 16_000));
    var row = new CloudOutboxRow(operation.OpId, Notes, CloudCanonical.Encode(operation.ToJson()), CloudOutboxState.Queued);
    var start = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var ready = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
    var waiting = 0;
    var readers = Enumerable.Range(0, 16).Select(_ => Task.Run(async () =>
    {
      if (Interlocked.Increment(ref waiting) == 16) ready.TrySetResult();
      await start.Task;
      return row.Operation;
    })).ToArray();
    await ready.Task.WaitAsync(TimeSpan.FromSeconds(10));
    start.TrySetResult();
    var decoded = await Task.WhenAll(readers);
    Assert.All(decoded, value => Assert.Same(decoded[0], value));
    Assert.Equal(operation.OpId, decoded[0].OpId);
    Assert.Same(decoded[0], (row with { State = CloudOutboxState.Sealed }).Operation);
  }
}
