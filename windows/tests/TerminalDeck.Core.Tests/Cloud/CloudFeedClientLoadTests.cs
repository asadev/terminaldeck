using System.Net;
using System.Security.Cryptography;
using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudFeedClientLoadTests
{
  [Fact]
  public async Task Object_deadlines_follow_size_pace_and_the_grants_remaining_life()
  {
    Assert.Equal(TimeSpan.FromSeconds(60), CloudTransferLoad.ForSize(0));
    Assert.Equal(TimeSpan.FromSeconds(1_340), CloudTransferLoad.ForSize(10 * 1024 * 1024));
    Assert.Equal(TimeSpan.FromMinutes(30), CloudTransferLoad.ForSize(100 * 1024 * 1024));
    Assert.Equal(TimeSpan.FromSeconds(1_084), CloudTransferLoad.ForSize(1024 * 1024, 2_048));
    Assert.Equal(TimeSpan.FromSeconds(25), CloudTransferLoad.ForSize(10 * 1024 * 1024, remaining: TimeSpan.FromSeconds(25)));
    var load = new CloudTransferLoad();
    var before = load.Deadline(1024 * 1024);
    // One slow successful transfer supplies the measured pace for the next deadline.
    var slot = await load.EnterAsync(default);
    load.Leave(slot.Width, TimeSpan.FromSeconds(512), 1024 * 1024, success: true, timedOut: false);
    Assert.True(load.Deadline(1024 * 1024) > before);
  }

  [Fact]
  public async Task A_timeout_reduces_transfer_width_once_and_fast_success_recovers_it()
  {
    var load = new CloudTransferLoad();
    var first = await load.EnterAsync(default);
    var second = await load.EnterAsync(default);
    load.Leave(first.Width, TimeSpan.FromMinutes(2), 0, success: false, timedOut: true);
    load.Leave(second.Width, TimeSpan.FromMinutes(2), 0, success: false, timedOut: true);
    Assert.Equal(1, load.Width);
    var slow = await load.EnterAsync(default);
    using var cancelled = new CancellationTokenSource();
    var waiting = load.EnterAsync(cancelled.Token);
    Assert.False(waiting.IsCompleted);
    cancelled.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiting);
    load.Leave(slow.Width, TimeSpan.FromSeconds(10), 1024, success: true, timedOut: false);
    Assert.Equal(2, load.Width);
    var restored = await load.EnterAsync(default);
    load.Leave(restored.Width, TimeSpan.FromSeconds(1), 0, success: false, timedOut: false);
  }

  private sealed class Auth(long expires) : ICloudSyncAuth
  {
    internal const string Device = "e3c75f30-363e-4323-a592-cf07fe14c4a6";
    public Task<CloudSyncCredentials> CredentialsAsync(CancellationToken ct) => Task.FromResult(new CloudSyncCredentials("fixture-user", "fixture-token", expires, Device));
    public IReadOnlyDictionary<string, string> Proof(string method, string pathAndQuery, byte[] body, long timeMs, string requestId) =>
      new Dictionary<string, string> { ["X-TD-Device"] = Device };
  }
  private sealed class Metadata : ICloudSyncMetadata
  {
    private readonly Dictionary<string, string> values = [];
    public string? Get(string key) => values.GetValueOrDefault(key);
    public void Set(string key, string? value) { if (value is null) values.Remove(key); else values[key] = value; }
  }
  private sealed class RecordingHttp : ICloudSyncHttp
  {
    internal readonly List<CloudSyncHttpRequest> Requests = [];
    public Task<CloudSyncHttpResponse> SendAsync(CloudSyncHttpRequest request, CancellationToken ct)
    {
      Requests.Add(request); return Task.FromResult(new CloudSyncHttpResponse(200, []));
    }
  }

  [Fact]
  public async Task Upload_deadlines_do_not_outlive_the_token_or_ticket_and_do_not_change_payloads()
  {
    const long now = 1_763_000_000_000;
    byte[] bytes = [8, 7, 6, 5];
    var md5 = Convert.ToBase64String(MD5.HashData(bytes));
    var upload = new CloudBlobUpload("fixture-upload", "fixture-blob", "brain", "file", 1, bytes.Length, CloudBytes.Sha256Hex(bytes), md5);
    var metadata = new Metadata();
    metadata.Set("prepared-upload:" + upload.UploadId, Encoding.UTF8.GetString(CloudCanonical.Encode(upload.ToJson())));
    var http = new RecordingHttp();
    var client = new CloudFeedClient(new(new("https://cloud.td.test/v1"), true), "fixture-user", new Auth(now + 90_000), http, metadata, () => now);
    var ticket = new CloudBlobTicket(upload.UploadId, upload.BlobId, new("https://cloud.td.test/v1/transfers/fixture"),
      new Dictionary<string, string> { ["Content-Type"] = "application/octet-stream", ["Content-MD5"] = md5 }, "fixture-ticket", now + 600_000, false);
    await client.UploadAsync(bytes, ticket, default);
    Assert.Equal(TimeSpan.FromSeconds(90), Assert.Single(http.Requests).MaximumDuration);
    Assert.Equal(bytes, http.Requests[0].Body);
    Assert.Equal(CloudBytes.Sha256Hex(bytes), http.Requests[0].Headers["X-TD-Content-SHA256"]);
    await client.UploadAsync(bytes, ticket with { ExpiresAt = now + 30_000 }, default);
    Assert.Equal(TimeSpan.FromSeconds(30), http.Requests[1].MaximumDuration);
  }

  private sealed class HoldingHttp : HttpMessageHandler
  {
    internal readonly TaskCompletionSource Entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal readonly TaskCompletionSource Release = new(TaskCreationOptions.RunContinuationsAsynchronously);
    internal byte[]? Body;
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
    {
      if (request.RequestUri!.AbsolutePath.StartsWith("/v1/transfers/", StringComparison.Ordinal))
      {
        Body = request.Content is null ? [] : await request.Content.ReadAsByteArrayAsync(ct);
        Entered.TrySetResult();
        await Release.Task.WaitAsync(ct);
      }
      return new(HttpStatusCode.OK) { Content = new ByteArrayContent([1, 2, 3]) };
    }
  }

  [Fact]
  public async Task Control_calls_do_not_wait_for_a_transfer_and_transfer_bytes_stay_exact()
  {
    var handler = new HoldingHttp();
    using var http = new HttpClientCloudSyncHttp(handler);
    var headers = new Dictionary<string, string>();
    byte[] bytes = [8, 7, 6, 5];
    var transfer = http.SendAsync(new("PUT", new("https://cloud.td.test/v1/transfers/fixture"), headers, bytes, 3), default);
    await handler.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
    var control = await http.SendAsync(new("GET", new("https://cloud.td.test/v1/changes"), headers, [], 3), default);
    Assert.Equal(200, control.Status);
    Assert.False(transfer.IsCompleted);
    Assert.Equal(bytes, handler.Body);
    handler.Release.TrySetResult();
    Assert.Equal(new byte[] { 1, 2, 3 }, (await transfer).Body);
  }

  [Fact]
  public async Task Caller_cancellation_releases_the_slot_without_reducing_width()
  {
    var handler = new HoldingHttp();
    using var http = new HttpClientCloudSyncHttp(handler);
    using var stop = new CancellationTokenSource();
    var transfer = http.SendAsync(new("GET", new("https://cloud.td.test/v1/transfers/fixture"), new Dictionary<string, string>(), [], 3), stop.Token);
    await handler.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5));
    stop.Cancel();
    await Assert.ThrowsAnyAsync<OperationCanceledException>(() => transfer);
    Assert.Equal(2, http.Transfers.Width);
    handler.Release.TrySetResult();
    Assert.Equal(200, (await http.SendAsync(new("GET", new("https://cloud.td.test/v1/transfers/next"), new Dictionary<string, string>(), [], 3), default)).Status);
  }
}
