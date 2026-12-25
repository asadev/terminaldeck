using System.Text.Json;
using TerminalDeck.Core.Computers;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Tests.Remote;

namespace TerminalDeck.Core.Tests.Cloud;

// Another computer that gave this PC Work or Look only refuses single messages; that must not cut the connection.
public sealed class CloudComputerRefusalTests
{
  private static JsonElement Json(string json) => JsonSerializer.Deserialize<JsonElement>(json);

  [Theory]
  // Below Full control, with no request id (what a Mac answers right after every welcome) and with one.
  [InlineData("""{"t":"error","code":"unauthorized","message":"This device's current host access does not permit that action."}""")]
  [InlineData("""{"t":"error","code":"unauthorized","message":"Needs Full control.","rid":"7"}""")]
  [InlineData("""{"t":"error","code":"unauthenticated","message":"Needs Full control.","rid":"7"}""")]
  [InlineData("""{"t":"error","code":"unavailable","message":"That did not work on this computer."}""")]
  [InlineData("""{"t":"sessions","sessions":[]}""")]
  public void OneRefusedMessageLeavesTheConnectionUp(string frame) => Assert.False(ComputerRefusal.EndsConnection(Json(frame)));

  [Fact]
  public void AFreeAccountsRefusalLeavesTheConnectionUp() =>
    Assert.False(ComputerRefusal.EndsConnection(Json(RemoteFreePlan.Refusal(null).ToJsonString())));

  [Fact]
  public void ARefusalOfTheConnectionItselfEndsIt() =>
    Assert.True(ComputerRefusal.EndsConnection(Json("""{"t":"error","code":"unauthenticated","message":"Say hello before opening a session."}""")));

  // The other half of the rule: the computer that removed a device ends the connection, it does not only answer an error.
  [Theory]
  [InlineData(PhoneAccess.Look)]
  [InlineData(PhoneAccess.Work)]
  public async Task ARemovedComputerIsStillCutOffByItsHost(PhoneAccess access)
  {
    using var peer = NoiseIdentity.Generate(); var trust = new DeviceTrust(new TestTrustStore());
    var receipt = trust.Redeem(trust.Pairing.Create().Code, "Other computer", "win32", peer.PublicKey);
    trust.Approve(receipt.DeviceId, access);
    var host = new PhoneLink(trust, "Host", "test", new NoSessions());
    var list = JsonSerializer.SerializeToUtf8Bytes(new { t = "list" });
    await host.ReceiveAsync("link", peer.PublicKey, JsonSerializer.SerializeToUtf8Bytes(new { t = "hello", protocol = 1, token = receipt.Credential, device = new { name = "Other computer", platform = "win32" } }), CancellationToken.None);
    Assert.False((await host.ReceiveAsync("link", peer.PublicKey, list, CancellationToken.None)).Close);
    trust.Revoke(receipt.DeviceId);
    // RelayHostConnection answers a ProtocolException by closing the channel.
    await Assert.ThrowsAsync<ProtocolException>(async () => await host.ReceiveAsync("link", peer.PublicKey, list, CancellationToken.None));
  }

  private sealed class NoSessions : IPhoneSessionView { public IReadOnlyList<JsonElement> Read(ApprovedDevice device) => []; }
}
