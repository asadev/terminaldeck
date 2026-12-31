using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LlCloudAccountTests
{
  private sealed class Auth : ICloudSyncAuth
  {
    public string Subject = "first";
    public Action? DuringCredentials;
    public Task<CloudSyncCredentials> CredentialsAsync(CancellationToken ct)
    {
      DuringCredentials?.Invoke();
      return Task.FromResult(new CloudSyncCredentials(Subject, "fixture", 0, "device"));
    }
    public IReadOnlyDictionary<string, string> Proof(string method, string path, byte[] body, long time, string request) =>
      new Dictionary<string, string> { ["X-TD-Device"] = "device" };
  }
  private sealed class Http : ICloudSyncHttp
  {
    public int Calls;
    public Task<CloudSyncHttpResponse> SendAsync(CloudSyncHttpRequest request, CancellationToken ct)
    { Calls++; return Task.FromResult(new CloudSyncHttpResponse(200, [])); }
  }

  [Theory]
  [InlineData(true)]
  [InlineData(false)]
  public async Task A_delayed_chat_bin_request_cannot_use_a_replacement_account(bool sameSubject)
  {
    var auth = new Auth(); var http = new Http(); var active = true;
    auth.DuringCredentials = () => { if (sameSubject) active = false; else auth.Subject = "second"; };
    var client = new CloudChatsClient(new(new Uri("https://example.test/v1"), test: true), auth, http,
      expectedSubject: "first", accountActive: () => active);
    var failure = await Assert.ThrowsAsync<CloudFailure>(() => client.SendAsync("POST", "/chats/bin", []));
    Assert.Equal("account_ended", failure.Code); Assert.Equal(0, http.Calls);
  }
}
