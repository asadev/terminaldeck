using System.Collections.Concurrent;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

// W31-PC 63/64: barriers hold only fake owners/HTTP answers; no service, sleep or live account is involved.
public sealed class W31PcSchedulingTests
{
  private const string A = "e3c75f30-363e-4323-a592-cf07fe14c4a6", B = "8acf76f0-cb57-4f6e-b2fb-cef16fa3697e";
  private const string Slow = "brain/slow", Fast = "brain/fast";
  private static readonly TimeSpan Deadline = TimeSpan.FromSeconds(20);
  private static TaskCompletionSource<T> Signal<T>() => new(TaskCreationOptions.RunContinuationsAsynchronously);

  private sealed class OwnerClock(long initial)
  {
    private long value = initial;
    private TaskCompletionSource<long>? nextRead;
    public long Now()
    {
      var stamp = Interlocked.Read(ref value);
      Interlocked.Exchange(ref nextRead, null)?.TrySetResult(stamp);
      return stamp;
    }
    public async Task ExpireWaitAsync()
    {
      var read = Signal<long>();
      Assert.Null(Interlocked.CompareExchange(ref nextRead, read, null));
      var stamp = await read.Task.WaitAsync(Deadline);
      Interlocked.Exchange(ref value, stamp + (long)CloudSyncEngine.OwnerSlice.TotalMilliseconds);
    }
  }

  private sealed class Owner(string device, string domain) : ICloudSyncAdapter
  {
    private readonly object gate = new();
    private readonly List<CloudOperation> queued = [];
    private readonly List<string> applied = [];
    public Func<int, CancellationToken, Task<CloudCapture>>? Capture;
    public Func<CloudOperation, CancellationToken, Task>? BeforeApply;
    public int CaptureCalls, Commits, FeedReads;
    public readonly ConcurrentQueue<string> Started = new();
    public IReadOnlyCollection<string> Domains => [domain];
    public IReadOnlyList<string> Applied { get { lock (gate) return applied.ToArray(); } }
    public void Add(string name) { lock (gate) queued.Add(Op(device, domain, name)); }
    public Task<CloudCapture> CaptureAsync(Func<long> stampNow, CancellationToken ct)
    {
      var call = Interlocked.Increment(ref CaptureCalls);
      if (Capture is { } custom) return custom(call, ct);
      CloudOperation[] batch; lock (gate) batch = queued.ToArray();
      return Task.FromResult(new CloudCapture(batch, () =>
      {
        lock (gate) queued.RemoveAll(op => batch.Contains(op));
        Interlocked.Increment(ref Commits);
      }));
    }
    public async Task ApplyAsync(CloudOperation operation, CloudImportOrigin origin, CancellationToken ct)
    {
      Started.Enqueue(operation.EntityId);
      if (BeforeApply is { } before) await before(operation, ct);
      lock (gate) if (!applied.Contains(operation.EntityId)) applied.Add(operation.EntityId);
    }
    public bool FeedRead() { Interlocked.Increment(ref FeedReads); return false; }
  }

  /// Serializes the existing in-memory fake when engine jobs overlap. Optional per-read barriers exercise the
  /// pipeline without altering signed requests or the fake's normal proof/idempotency checks.
  private sealed class Http(CloudFakeService service) : ICloudSyncHttp
  {
    private readonly object gate = new();
    public readonly ConcurrentDictionary<int, TaskCompletionSource<bool>> ReleaseRead = new();
    public readonly ConcurrentDictionary<int, TaskCompletionSource<bool>> ReadEntered = new();
    public readonly ConcurrentDictionary<int, TaskCompletionSource<bool>> ReadDone = new();
    public readonly ConcurrentDictionary<int, TaskCompletionSource<bool>> CommitDone = new();
    public bool HoldReadbacks;
    public int FailReadback;
    public int Readbacks, Commits, ActiveChecks, MaximumChecks, FeedPages;
    public readonly TaskCompletionSource<bool> FeedRequested = Signal<bool>();

    private static TaskCompletionSource<bool> At(ConcurrentDictionary<int, TaskCompletionSource<bool>> signals, int number) =>
      signals.GetOrAdd(number, static _ => Signal<bool>());
    public Task Entered(int number) => At(ReadEntered, number).Task.WaitAsync(Deadline);
    public Task Completed(int number) => At(ReadDone, number).Task.WaitAsync(Deadline);
    public Task Committed(int number) => At(CommitDone, number).Task.WaitAsync(Deadline);
    public void Release(int number) => At(ReleaseRead, number).TrySetResult(true);
    public void ReleaseAll() { HoldReadbacks = false; foreach (var held in ReleaseRead.Values) held.TrySetResult(true); }

    private Task<CloudSyncHttpResponse> Inner(CloudSyncHttpRequest request, CancellationToken ct)
    { lock (gate) return service.SendAsync(request, ct); }

    public async Task<CloudSyncHttpResponse> SendAsync(CloudSyncHttpRequest request, CancellationToken ct)
    {
      var changes = request.Url.AbsolutePath == "/v1/changes";
      if (changes && request.Method == "GET" && request.Url.Query.EndsWith("&limit=100", StringComparison.Ordinal))
      {
        Interlocked.Increment(ref FeedPages);
        FeedRequested.TrySetResult(true);
      }
      if (changes && request.Method == "POST")
      {
        var answer = await Inner(request, ct);
        At(CommitDone, Interlocked.Increment(ref Commits)).TrySetResult(true);
        return answer;
      }
      if (!HoldReadbacks || !changes || request.Method != "GET" || !request.Url.Query.EndsWith("&limit=1", StringComparison.Ordinal))
        return await Inner(request, ct);
      var number = Interlocked.Increment(ref Readbacks);
      lock (gate) { ActiveChecks++; MaximumChecks = Math.Max(MaximumChecks, ActiveChecks); }
      var release = At(ReleaseRead, number);
      At(ReadEntered, number).TrySetResult(true);
      try
      {
        await release.Task.WaitAsync(ct);
        if (number == FailReadback) throw new HttpRequestException("fixture receipt read failed");
        return await Inner(request, ct);
      }
      finally
      {
        lock (gate) ActiveChecks--;
        At(ReadDone, number).TrySetResult(true);
      }
    }
  }

  private sealed record Peer(CloudTestDevice Device, CloudFeedClient Client, CloudSyncStore Store, CloudMemorySlot State, CloudMemorySlot Ledger,
    CloudTestTrust Trust, CloudSyncEngine Engine);

  private static Peer Make(CloudFakeService service, Http http, string id, IEnumerable<ICloudSyncAdapter> owners,
    CloudTestDevice? device = null, CloudMemorySlot? state = null, CloudMemorySlot? ledger = null, Func<long>? ownerClock = null)
  {
    device ??= new CloudTestDevice(id, service); state ??= new(); ledger ??= new();
    var store = new CloudSyncStore(state, ledger, CloudFakeService.Subject);
    var client = new CloudFeedClient(new CloudSyncEndpoint(CloudFakeService.Base, test: true), CloudFakeService.Subject,
      device, http, store, () => service.Now, new CloudSyncBackoff(store, () => service.Now, _ => 0));
    var trust = new CloudTestTrust(); trust.Trusted[id] = device.Jwk;
    var engine = new CloudSyncEngine(CloudFakeService.Subject, id, client, store, trust, device.Sign, owners,
      now: ownerClock ?? (() => service.Now));
    return new(device, client, store, state, ledger, trust, engine);
  }

  private static CloudOperation Op(string device, string domain, string name) => CloudOperation.Create(device, domain, name, [],
    "put", new("fixture", name), 1_763_000_000_000, CloudJson.Obj(("text", CloudJson.From(name))));

  private static async Task Put(Peer peer, params CloudOperation[] operations)
  {
    peer.Store.Enqueue(operations); peer.Store.MarkAlone(operations.Select(o => o.OpId));
    for (var turn = 0; peer.Store.QueuedCount > 0 && turn < 32; turn++) await peer.Engine.FlushAsync(default).WaitAsync(Deadline);
    Assert.Equal(0, peer.Store.QueuedCount); Assert.Empty(peer.Store.Parked);
  }

  [Fact]
  public async Task Owner_budget_uses_the_supplied_clock_and_completion_still_wakes_the_next_round()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var entered = Signal<bool>(); var release = Signal<CloudCapture>(); var ready = Signal<bool>();
    var owner = new Owner(B, Slow);
    owner.Capture = (call, ct) =>
    {
      if (call != 1) return Task.FromResult(CloudCapture.None);
      entered.TrySetResult(true); return release.Task.WaitAsync(ct);
    };
    var peer = Make(service, http, B, [owner]);
    peer.Engine.WorkReady += () => ready.TrySetResult(true);
    var round = peer.Engine.SyncAsync(default);
    try
    {
      await entered.Task.WaitAsync(Deadline);
      await Task.Delay(CloudSyncEngine.OwnerSlice + CloudSyncEngine.OwnerSlice);
      Assert.False(round.IsCompleted); // Real time alone cannot expire a frozen fixture budget.
      service.Now += (long)CloudSyncEngine.OwnerSlice.TotalMilliseconds;
      await round.WaitAsync(Deadline);
      Assert.True(peer.Engine.HasScheduledWork); Assert.False(ready.Task.IsCompleted);
      release.SetResult(new([Op(B, Slow, "clock-controlled")], () => Interlocked.Increment(ref owner.Commits)));
      await ready.Task.WaitAsync(Deadline);
      await peer.Engine.SettledRoundAsync();
      Assert.Equal(1, owner.Commits); Assert.Equal(1, service.Segments);
      Assert.Equal(0, peer.Store.QueuedCount); Assert.False(peer.Engine.HasScheduledWork);
    }
    finally { release.TrySetResult(CloudCapture.None); peer.Engine.Forget(); }
  }

  [Fact]
  public async Task ATimedOutCaptureLetsOtherOwnersSendAndReceiveThenCollectsTheSameTaskWithOneWake()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var sender = Make(service, http, A, [new Owner(A, Fast)]);
    await Put(sender, Op(A, Fast, "incoming"));
    var release = Signal<CloudCapture>(); var ready = Signal<bool>(); var entered = Signal<bool>();
    var clock = new OwnerClock(service.Now);
    var slow = new Owner(B, Slow); var fast = new Owner(B, Fast); fast.Add("outgoing");
    slow.Capture = (call, ct) => { entered.TrySetResult(true); return call == 1 ? release.Task.WaitAsync(ct) : Task.FromResult(CloudCapture.None); };
    var receiver = Make(service, http, B, [slow, fast], ownerClock: clock.Now); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    var notices = 0;
    receiver.Engine.WorkReady += () => { Interlocked.Increment(ref notices); ready.TrySetResult(true); };
    try
    {
      var round = receiver.Engine.SyncAsync(default);
      await entered.Task.WaitAsync(Deadline); await clock.ExpireWaitAsync(); await round.WaitAsync(Deadline);
      Assert.Equal(2, service.Segments);
      Assert.Equal(["incoming"], fast.Applied);
      Assert.Equal(1, slow.CaptureCalls); Assert.Equal(0, slow.Commits); Assert.Equal(0, notices);
      round = receiver.Engine.SyncAsync(default);
      await clock.ExpireWaitAsync(); await round.WaitAsync(Deadline);
      Assert.Equal(1, slow.CaptureCalls); Assert.Equal(0, notices);
      release.SetResult(new([Op(B, Slow, "slow-outgoing")], () => Interlocked.Increment(ref slow.Commits)));
      await ready.Task.WaitAsync(Deadline);
      Assert.Equal(1, notices);
      await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      Assert.Equal(3, service.Segments); Assert.Equal(1, slow.CaptureCalls); Assert.Equal(1, slow.Commits);
      await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      Assert.Equal(1, notices); // ordinary immediate/empty captures never schedule completion wakes
    }
    finally { release.TrySetResult(CloudCapture.None); }
  }

  [Fact]
  public async Task ACanceledCollectorCannotCommitItsLateCaptureOrStrandTheOwnersNextCapture()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var entered = Signal<bool>(); var release = Signal<CloudCapture>(); var retryCommitted = Signal<bool>();
    var abandoned = Op(B, Slow, "canceled-capture"); var retry = Op(B, Slow, "retry-capture");
    var abandonedCommits = 0; var retryCommits = 0;
    using var cancel = new CancellationTokenSource();
    var owner = new Owner(B, Slow);
    owner.Capture = (call, _) =>
    {
      if (call == 1)
      {
        cancel.Cancel(); entered.TrySetResult(true);
        return release.Task; // cancellation is exact at owner entry; the owner deliberately ignores it
      }
      return Task.FromResult(call == 2 ? new CloudCapture([retry], () =>
      {
        Interlocked.Increment(ref retryCommits); retryCommitted.TrySetResult(true);
      }) : CloudCapture.None);
    };
    var peer = Make(service, http, B, [owner]);
    var collecting = peer.Engine.CaptureAsync(cancel.Token);
    try
    {
      await entered.Task.WaitAsync(Deadline);
      await Assert.ThrowsAnyAsync<OperationCanceledException>(() => collecting.WaitAsync(Deadline));
      release.SetResult(new([abandoned], () => Interlocked.Increment(ref abandonedCommits)));
      var added = await peer.Engine.CaptureAsync(default).WaitAsync(Deadline);
      await retryCommitted.Task.WaitAsync(Deadline);
      if (added == 0) added += await peer.Engine.CaptureAsync(default).WaitAsync(Deadline);
      Assert.Equal(1, added); Assert.Equal(2, owner.CaptureCalls);
      Assert.Equal(0, abandonedCommits); Assert.Equal(1, retryCommits);
      Assert.False(peer.Store.IsApplied(abandoned.OpId));
      Assert.Equal(retry.OpId, Assert.Single(peer.Store.Outbox).OpId);
      await peer.Engine.FlushAsync(default).WaitAsync(Deadline);
      Assert.Equal(1, service.Segments); Assert.Equal(0, peer.Store.QueuedCount);
    }
    finally { release.TrySetResult(CloudCapture.None); }
  }

  [Fact]
  public async Task ABusyApplyPreservesItsKindsOrderWhileAnotherKindAppliesAndLocalChangesSend()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var sender = Make(service, http, A, [new Owner(A, Slow), new Owner(A, Fast)]);
    await Put(sender, Op(A, Slow, "first"), Op(A, Slow, "second"), Op(A, Fast, "unrelated"));
    var release = Signal<bool>(); var ready = Signal<bool>(); var entered = Signal<bool>();
    var clock = new OwnerClock(service.Now);
    var slow = new Owner(B, Slow); var fast = new Owner(B, Fast); fast.Add("local-outgoing");
    slow.BeforeApply = (operation, ct) => { if (operation.EntityId != "first") return Task.CompletedTask; entered.TrySetResult(true); return release.Task.WaitAsync(ct); };
    var receiver = Make(service, http, B, [slow, fast], ownerClock: clock.Now); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    receiver.Engine.WorkReady += () => ready.TrySetResult(true);
    try
    {
      var round = receiver.Engine.SyncAsync(default);
      await entered.Task.WaitAsync(Deadline); await clock.ExpireWaitAsync(); await round.WaitAsync(Deadline);
      Assert.Equal(4, service.Segments); Assert.Equal(0, receiver.Store.QueuedCount);
      Assert.Equal(["unrelated"], fast.Applied);
      Assert.Equal(["first"], slow.Started.ToArray()); Assert.Empty(slow.Applied);
      Assert.Equal([1UL, 2UL], receiver.Engine.Ledger.Deferred.Select(r => r.Seq));
      Assert.Equal(0, slow.FeedReads);
      release.SetResult(true); await ready.Task.WaitAsync(Deadline);
      await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      Assert.Equal(["first", "second"], slow.Applied);
      Assert.Equal(["first", "second"], slow.Started.ToArray());
      Assert.Empty(receiver.Engine.Ledger.Deferred); Assert.True(slow.FeedReads > 0);
    }
    finally { release.TrySetResult(true); }
  }

  [Fact]
  public async Task AReceiveSliceStopsAtTwoPagesAndFeedReadWaitsForTheActualEnd()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var sender = Make(service, http, A, [new Owner(A, Fast)]);
    var count = 2 * CloudJudgedFeed.PageLimit + 5;
    var operations = Enumerable.Range(0, count).Select(i => Op(A, Fast, "incoming-" + i)).ToArray();
    await Put(sender, operations);
    var owner = new Owner(B, Fast); owner.Add("outgoing-during-catchup");
    var receiver = Make(service, http, B, [owner]); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    var pages = http.FeedPages; var notices = 0;
    receiver.Engine.WorkReady += () => Interlocked.Increment(ref notices);
    await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
    Assert.Equal(2 * CloudJudgedFeed.PageLimit, owner.Applied.Count);
    Assert.Equal((ulong)(2 * CloudJudgedFeed.PageLimit), receiver.Engine.Ledger.Cursor);
    Assert.Equal(2, http.FeedPages - pages); Assert.Equal(0, owner.FeedReads);
    Assert.Equal(1, notices); Assert.True(receiver.Engine.Feed.CatchUpPending);
    Assert.Equal(count + 1, service.Segments); Assert.Equal(0, receiver.Store.QueuedCount);
    // The unfinished slice must not turn a sign-in wait into a self-waking loop.
    receiver.Client.Backoff.Failed(new CloudFailure("sign_in_required", 401));
    Assert.False(receiver.Client.Backoff.MaySend);
    var requestsWhileBlocked = service.Requests; var noticesWhileBlocked = notices;
    await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
    Assert.Equal(requestsWhileBlocked, service.Requests); Assert.Equal(noticesWhileBlocked, notices);
    Assert.Equal(2 * CloudJudgedFeed.PageLimit, owner.Applied.Count); Assert.Equal(0, owner.FeedReads);
    Assert.True(receiver.Engine.Feed.CatchUpPending);
    receiver.Client.Backoff.Resume(signedIn: true); Assert.True(receiver.Client.Backoff.MaySend);
    await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
    Assert.Equal(count, owner.Applied.Count);
    Assert.Equal((ulong)(count + 1), receiver.Engine.Ledger.Cursor);
    Assert.Equal(operations.Select(o => o.EntityId), owner.Applied);
    Assert.Equal(1, owner.FeedReads); Assert.True(receiver.Engine.Feed.ReachedEnd);
    Assert.False(receiver.Engine.Feed.CatchUpPending); Assert.Equal(1, notices);
  }

  [Fact]
  public async Task FourReceiptReadsCanOverlapButTheirAcknowledgementsStayInCommitOrder()
  {
    var service = new CloudFakeService(); var http = new Http(service) { HoldReadbacks = true };
    var peer = Make(service, http, A, [new Owner(A, Fast)]);
    var operations = Enumerable.Range(0, 5).Select(i => Op(A, Fast, "outgoing-" + i)).ToArray();
    peer.Store.Enqueue(operations); peer.Store.MarkAlone(operations.Select(o => o.OpId));
    var flush = peer.Engine.FlushAsync(default);
    try
    {
      await http.Entered(4);
      Assert.Equal(4, service.Segments); Assert.Equal(4, http.MaximumChecks);
      Assert.False(flush.IsCompleted); Assert.All(peer.Store.Outbox, r => Assert.NotEqual(CloudOutboxState.Sent, r.State));
      http.Release(3); await http.Completed(3);
      Assert.All(peer.Store.Outbox, r => Assert.NotEqual(CloudOutboxState.Sent, r.State));
      http.Release(1); await http.Committed(5);
      Assert.DoesNotContain(peer.Store.Outbox, row => row.OpId == operations[0].OpId);
      Assert.Equal(1UL, peer.Store.Segment(service.SegmentIds[0])?.ReceiptSeq);
      Assert.Equal(CloudOutboxState.Sealed, Assert.Single(peer.Store.Outbox, row => row.OpId == operations[2].OpId).State);
      http.Release(2); http.Release(4); http.Release(5);
      await flush.WaitAsync(Deadline);
      Assert.Equal(5, service.Segments); Assert.Equal(0, peer.Store.QueuedCount);
      Assert.All(peer.Store.Outbox, r => Assert.Equal(CloudOutboxState.Sent, r.State));
      Assert.InRange(http.MaximumChecks, 2, 4);
    }
    finally { http.ReleaseAll(); }
  }

  [Fact]
  public async Task AFailedReceiptReadLeavesTheExactPacksDurableForIdempotentRetryAfterRestart()
  {
    var service = new CloudFakeService(); var http = new Http(service) { HoldReadbacks = true, FailReadback = 1 };
    var peer = Make(service, http, A, [new Owner(A, Fast)]);
    var operations = new[] { Op(A, Fast, "first"), Op(A, Fast, "second") };
    peer.Store.Enqueue(operations); peer.Store.MarkAlone(operations.Select(o => o.OpId));
    var flush = peer.Engine.FlushAsync(default);
    try
    {
      await http.Entered(2); http.Release(2); await http.Completed(2); http.Release(1);
      await Assert.ThrowsAsync<CloudFailure>(() => flush.WaitAsync(Deadline));
      var segmentIds = service.SegmentIds.ToArray(); Assert.Equal(2, segmentIds.Length);
      Assert.All(segmentIds, id =>
      {
        var segment = Assert.IsType<CloudSealedSegment>(peer.Store.Segment(id));
        Assert.Null(segment.ReceiptSeq); Assert.True(segment.SentOnce); Assert.NotEmpty(segment.Ciphertext);
      });
      http.ReleaseAll();
      var restarted = Make(service, http, A, [new Owner(A, Fast)], peer.Device, peer.State, peer.Ledger);
      Assert.Equal(2, restarted.Store.QueuedCount);
      await restarted.Engine.FlushAsync(default).WaitAsync(Deadline);
      Assert.Equal(segmentIds, service.SegmentIds); Assert.Equal(2, service.Segments);
      Assert.Equal(0, restarted.Store.QueuedCount); Assert.Empty(restarted.Store.Parked);
      Assert.Empty(restarted.Store.Outbox);
      Assert.All(operations, op => Assert.True(restarted.Store.IsApplied(op.OpId)));
      Assert.Equal(new ulong?[] { 1, 2 }, segmentIds.Select(id => restarted.Store.Segment(id)?.ReceiptSeq));
    }
    finally { http.ReleaseAll(); }
  }

  [Fact]
  public async Task ForgetCancelsBackgroundOwnerAfterTheBoundedRoundAndItsCallersLinkedTokenHaveEnded()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var entered = Signal<CancellationToken>(); var canceled = Signal<bool>(); var release = Signal<CloudCapture>();
    var late = Op(B, Slow, "must-not-commit-after-signout"); var commits = 0;
    var owner = new Owner(B, Slow);
    owner.Capture = (_, ct) =>
    {
      ct.Register(() => canceled.TrySetResult(true)); entered.TrySetResult(ct);
      return release.Task; // Deliberately ignores cancellation; engine must still refuse its late commit.
    };
    var clock = new OwnerClock(service.Now);
    var peer = Make(service, http, B, [owner], ownerClock: clock.Now);
    var finished = Signal<bool>(); peer.Engine.WorkReady += () => finished.TrySetResult(true);
    using var stopping = new CancellationTokenSource();
    try
    {
      using (var round = CancellationTokenSource.CreateLinkedTokenSource(stopping.Token))
      {
        var syncing = peer.Engine.SyncAsync(round.Token);
        await entered.Task.WaitAsync(Deadline); await clock.ExpireWaitAsync(); await syncing.WaitAsync(Deadline);
      }
      var capturedToken = await entered.Task.WaitAsync(Deadline);
      Assert.False(capturedToken.IsCancellationRequested); Assert.Equal(0, commits);
      stopping.Cancel(); peer.Engine.Forget();
      await canceled.Task.WaitAsync(Deadline);
      Assert.True(capturedToken.IsCancellationRequested);
      release.SetResult(new([late], () => Interlocked.Increment(ref commits)));
      await finished.Task.WaitAsync(Deadline);
      Assert.Equal(0, commits); Assert.False(peer.Store.IsApplied(late.OpId)); Assert.Empty(peer.Store.Outbox);
    }
    finally { release.TrySetResult(CloudCapture.None); peer.Engine.Forget(); }
  }

  [Fact]
  public async Task APlacementQueuedBehindCaptureRechecksTrustBeforeWritingItsOwnersFiles()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var sender = Make(service, http, A, [new Owner(A, Slow)]);
    await Put(sender, Op(A, Slow, "first"), Op(A, Slow, "second"));
    var releaseCapture = Signal<CloudCapture>(); var completedJobs = Signal<bool>(); var entered = Signal<bool>(); var notices = 0;
    var clock = new OwnerClock(service.Now);
    var owner = new Owner(B, Slow);
    owner.Capture = (call, _) => { entered.TrySetResult(true); return call == 1 ? releaseCapture.Task : Task.FromResult(CloudCapture.None); };
    var receiver = Make(service, http, B, [owner], ownerClock: clock.Now); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    receiver.Engine.WorkReady += () => { if (Interlocked.Increment(ref notices) >= 2) completedJobs.TrySetResult(true); };
    try
    {
      var round = receiver.Engine.SyncAsync(default);
      await entered.Task.WaitAsync(Deadline); await clock.ExpireWaitAsync();
      await http.FeedRequested.Task.WaitAsync(Deadline); await clock.ExpireWaitAsync(); await round.WaitAsync(Deadline);
      Assert.Empty(owner.Started); Assert.Equal([1UL, 2UL], receiver.Engine.Ledger.Deferred.Select(r => r.Seq));
      receiver.Trust.Trusted.Remove(A);
      releaseCapture.SetResult(CloudCapture.None);
      await completedJobs.Task.WaitAsync(Deadline);
      await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      Assert.Empty(owner.Started); Assert.Empty(owner.Applied);
      Assert.Equal([1UL, 2UL], receiver.Engine.Ledger.Deferred.Select(r => r.Seq));
      receiver.Trust.Trusted[A] = sender.Device.Jwk;
      for (var turn = 0; turn < 3 && owner.Applied.Count < 2; turn++) await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
      Assert.Equal(["first", "second"], owner.Applied);
      Assert.Empty(receiver.Engine.Ledger.Deferred);
    }
    finally { releaseCapture.TrySetResult(CloudCapture.None); }
  }

  private static async Task<IReadOnlyList<CloudChangeEntry>> AllEntries(Peer peer)
  {
    var entries = new List<CloudChangeEntry>(); ulong after = 0;
    while (true)
    {
      var page = await peer.Client.ChangesAsync(after, CloudFeedClient.FeedPageLimit, default);
      entries.AddRange(page.Segments);
      if (!page.HasMore) return entries;
      after = page.NextAfter;
    }
  }

  [Fact]
  public async Task TwoHundredFutureDeferredRowsDoNotHideADueUnrelatedKindFromTheRetryBudget()
  {
    var service = new CloudFakeService(); var http = new Http(service);
    var sender = Make(service, http, A, [new Owner(A, Slow), new Owner(A, Fast)]);
    var operations = Enumerable.Range(0, 200).Select(i => Op(A, Slow, "future-" + i)).Append(Op(A, Fast, "due-now")).ToArray();
    await Put(sender, operations);
    var slow = new Owner(B, Slow); var fast = new Owner(B, Fast);
    var receiver = Make(service, http, B, [slow, fast]); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    var entries = await AllEntries(receiver);
    foreach (var entry in entries)
      receiver.Engine.Ledger.Defer(entry.ToFeedEntry(), entry.Seq <= 200 ? "checksum_mismatch" : "owner_busy", advance: true, failed: true);
    Assert.Equal(201, receiver.Engine.Ledger.Deferred.Count);
    await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
    Assert.Equal(["due-now"], fast.Applied); Assert.Empty(slow.Applied);
    Assert.Equal(200, receiver.Engine.Ledger.Deferred.Count);
    Assert.All(receiver.Engine.Ledger.Deferred, row => Assert.True(row.RetryAt > service.Now));
  }

  [Fact]
  public async Task TwoHundredUnsupportedKindRowsDoNotHideALaterSupportedKindFromTheRetryBudget()
  {
    var service = new CloudFakeService(); var http = new Http(service); const string unavailable = "brain/not-taken";
    var sender = Make(service, http, A, [new Owner(A, unavailable), new Owner(A, Fast)]);
    var operations = Enumerable.Range(0, 200).Select(i => Op(A, unavailable, "waiting-" + i)).Append(Op(A, Fast, "supported-now")).ToArray();
    await Put(sender, operations);
    var fast = new Owner(B, Fast); var receiver = Make(service, http, B, [fast]); receiver.Trust.Trusted[A] = sender.Device.Jwk;
    foreach (var entry in await AllEntries(receiver)) receiver.Store.WaitForKind(new(entry.Seq, A, entry.Descriptor!.Domains));
    receiver.Engine.Ledger.Pass(201);
    await receiver.Engine.SyncAsync(default).WaitAsync(Deadline);
    Assert.Equal(["supported-now"], fast.Applied);
    Assert.Equal(200, receiver.Store.KindWaiting.Count);
    Assert.All(receiver.Store.KindWaiting, row => Assert.Contains(unavailable, row.Domains));
  }
}
