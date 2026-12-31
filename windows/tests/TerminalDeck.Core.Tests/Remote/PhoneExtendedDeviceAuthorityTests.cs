using TerminalDeck.App.Integration;
using TerminalDeck.Core.Hoot;
using TerminalDeck.Core.Integration;
using TerminalDeck.Core.Remote;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneExtendedDeviceAuthorityTests
{
  private sealed class Store<T>(T initial) : IStateStore<T>
  {
    private T value = initial;
    public T? Load() => value;
    public void Save(T next) => value = next;
  }
  private static readonly HootState Hoot = HootState.Empty with
  { Settings = new("claude", "fixture-account", Path.GetTempPath(), new()) };
  private static W9PhoneHootGrants Grants() => new(new Store<W9PhoneHootGrantState>(new([])));
  private static HootState Active(ApprovedDevice device, bool restricted = false) => Hoot with
  { Turns = [new("turn", "synthetic", new HootSource("person") { DeviceId = device.Id, Restricted = restricted }, HootTurnState.Running, DateTimeOffset.UtcNow)] };

  [Fact]
  public void SignedInOwnerCanAuthorizeArtifactsWithoutPairedOrFolderGrants()
  {
    var (trust, owner) = Owner(); Assert.Empty(trust.List());
    Assert.True(PhoneExtendedDeviceAuthority.ArtifactAllowed(trust, owner.Id, _ => false));
    trust.DropReachDevices(null);
    Assert.False(PhoneExtendedDeviceAuthority.ArtifactAllowed(trust, owner.Id, _ => true));
  }

  [Fact]
  public void SignedInOwnerReceivesHootAndVisibleSessionPushWithoutGuestGrant()
  {
    var (trust, owner) = Owner(); var grants = Grants();
    Assert.True(PhoneExtendedDeviceAuthority.MayHear(trust, owner.Id, new("hoot", "hoot", "Hoot", "Hoot", ""), d => grants.Allows(d, Hoot), _ => false));
    Assert.True(PhoneExtendedDeviceAuthority.MayHear(trust, owner.Id, new("finished", "chat", "AI", "Chat", ""), _ => false, _ => true));
    Assert.False(PhoneExtendedDeviceAuthority.MayHear(trust, owner.Id, new("finished", "hidden", "AI", "Chat", ""), _ => true, _ => false));
    trust.SetReachJudge(this, _ => false);
    Assert.False(PhoneExtendedDeviceAuthority.MayHear(trust, owner.Id, new("hoot", "hoot", "Hoot", "Hoot", ""), _ => true, _ => true));
  }

  [Fact]
  public void UnrelatedTrustChangesKeepOwnerRegistrationAndRunningTurnUntilAccountIsRetired()
  {
    var (trust, owner) = Owner(); var grants = Grants(); var active = Active(owner);
    var forgotten = false; var stopped = false; var changes = 0;
    trust.Changed += () =>
    {
      changes++; forgotten = PhoneExtendedDeviceAuthority.Retired(trust, owner.Id);
      stopped = PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, active, grants.Allows);
    };
    using var key = NoiseIdentity.Generate();
    var guest = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", key.PublicKey);
    trust.Approve(guest.DeviceId, PhoneAccess.Work); trust.Revoke(guest.DeviceId);
    Assert.True(changes >= 3); Assert.False(forgotten); Assert.False(stopped);
    trust.DropReachDevices(null);
    Assert.True(forgotten); Assert.True(stopped);
  }

  [Theory]
  [InlineData(PhoneAccess.Full)]
  [InlineData(PhoneAccess.Work)]
  [InlineData(PhoneAccess.Look)]
  [InlineData(PhoneAccess.Hoot)]
  public void GuestFolderVisibilityAndHootGrantsStillApplyAndRevocationRetires(PhoneAccess access)
  {
    var trust = new DeviceTrust(new TestTrustStore()); using var key = NoiseIdentity.Generate();
    var receipt = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", key.PublicKey);
    trust.Approve(receipt.DeviceId, access); var guest = trust.CurrentDevice(receipt.DeviceId)!; var grants = Grants();
    Assert.False(guest.IsOwner);
    Assert.Equal(access == PhoneAccess.Full, PhoneExtendedDeviceAuthority.ArtifactAllowed(trust, guest.Id, _ => false));
    Assert.Equal(access != PhoneAccess.Hoot, PhoneExtendedDeviceAuthority.ArtifactAllowed(trust, guest.Id, _ => true));
    var hoot = new PhonePushNotice("hoot", "hoot", "Hoot", "Hoot", "");
    Assert.False(PhoneExtendedDeviceAuthority.MayHear(trust, guest.Id, hoot, d => grants.Allows(d, Hoot), _ => true));
    Assert.True(PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, Active(guest, true), grants.Allows));
    grants.Set(new(guest.Id, Hoot.Settings!.Folder, Hoot.Settings.AccountId, true));
    Assert.True(PhoneExtendedDeviceAuthority.MayHear(trust, guest.Id, hoot, d => grants.Allows(d, Hoot), _ => false));
    Assert.Equal(access == PhoneAccess.Look, PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, Active(guest, true), grants.Allows));
    Assert.Equal(access != PhoneAccess.Full, PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, Active(guest), grants.Allows));
    grants.Set(new(guest.Id, Hoot.Settings.Folder, "different-account", true));
    Assert.True(PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, Active(guest, true), grants.Allows));
    trust.Revoke(guest.Id);
    Assert.True(PhoneExtendedDeviceAuthority.Retired(trust, guest.Id));
    Assert.False(PhoneExtendedDeviceAuthority.ArtifactAllowed(trust, guest.Id, _ => true));
    Assert.True(PhoneExtendedDeviceAuthority.ShouldStopHoot(trust, Active(guest, true), (_, _) => true));
  }

  private static (DeviceTrust Trust, ApprovedDevice Owner) Owner()
  {
    var trust = new DeviceTrust(new TestTrustStore());
    var admission = new ReachAdmission("fixture-owner", "Own phone", "ios", Enumerable.Repeat((byte)8, 32).ToArray(), false);
    trust.AdmitReachChannel("owner", admission);
    return (trust, trust.AuthenticateReach("owner", admission.HelloToken, admission.ReachKey));
  }
}
