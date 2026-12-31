using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class AuthenticationBudgetTests
{
  [Fact]
  public void DistributedFailuresHitTheHostBudgetWhileOwnAccountDevicesStillConnect()
  {
    var clock = new TestClock(); var trust = new DeviceTrust(new TestTrustStore(), clock);
    for (var peer = 0; peer < 5; peer++)
    {
      var key = Enumerable.Repeat((byte)(peer + 1), 32).ToArray();
      var receipt = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", key); trust.Approve(receipt.DeviceId, PhoneAccess.Work);
      for (var failure = 0; failure < 4; failure++) Assert.Throws<ProtocolException>(() => trust.Authenticate("not.a-credential", key));
    }
    var nextKey = Enumerable.Repeat((byte)20, 32).ToArray();
    var next = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", nextKey); trust.Approve(next.DeviceId, PhoneAccess.Work);
    Assert.Contains("Too many", Assert.Throws<ProtocolException>(() => trust.Authenticate(next.Credential, nextKey)).Message);
    trust.AdmitReachChannel("owner", new("owner", "Own phone", "ios", nextKey, false));
    Assert.Equal("reach-owner", trust.AuthenticateReach("owner", "reach:owner", nextKey).Id);
    clock.Now += TimeSpan.FromMinutes(1);
    Assert.Contains("Too many", Assert.Throws<ProtocolException>(() => trust.Authenticate(next.Credential, nextKey)).Message);
    clock.Now += TimeSpan.FromMinutes(14);
    Assert.Equal(next.DeviceId, trust.Authenticate(next.Credential, nextKey).Id);
  }
  [Fact]
  public void OneStaleDirectBrowserCannotLockOutAnotherBrowserOrTheOwnersPhone()
  {
    var trust = new DeviceTrust(new TestTrustStore());
    var stale = trust.EnrollLocalWeb("Stale test browser"); var current = trust.EnrollLocalWeb("Current test browser");
    var wrong = stale.DeviceId + "." + Convert.ToBase64String(new byte[32]).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    for (var i = 0; i < 30; i++) Assert.Throws<ProtocolException>(() => trust.LocalWebBinding(wrong));
    Assert.Equal(32, trust.LocalWebBinding(current.Credential).Length);
    var key = new byte[32]; trust.AdmitReachChannel("owner", new("owner", "Own phone", "ios", key, false));
    Assert.Equal(PhoneAccess.Full, trust.AuthenticateReach("owner", "reach:owner", key).Access);
  }
}
