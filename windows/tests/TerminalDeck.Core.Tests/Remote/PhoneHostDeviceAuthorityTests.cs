using System.Security.Cryptography;
using TerminalDeck.App.Integration;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhoneHostDeviceAuthorityTests
{
  [Fact]
  public async Task SignedInOwnerCanReadAnUploadedAttachmentWithoutBecomingPaired()
  {
    var (trust, owner) = Owner();
    Assert.Empty(trust.List());
    var folder = Path.Combine(OperatingSystem.IsMacOS() ? "/private/tmp" : Path.GetTempPath(), "phone-owner-" + Guid.NewGuid().ToString("N"));
    Directory.CreateDirectory(folder);
    try
    {
      var path = Path.Combine(folder, "sample.pdf"); var bytes = "%PDF-1.7\nsynthetic"u8.ToArray();
      await File.WriteAllBytesAsync(path, bytes);
      var ledger = new PhoneUploadedFiles(); ledger.Remember(owner, path, bytes.Length, Convert.ToHexString(SHA256.HashData(bytes)));
      var checks = 0;
      var result = await ledger.ReadAsync(owner, [path], (captured, _) =>
      {
        checks++; return PhoneHostDeviceAuthority.Attachment(trust, captured).IsOwner;
      }, default);
      Assert.Equal(bytes, Assert.Single(result).Data); Assert.Equal(2, checks);
      trust.DropReachDevices(null);
      await Assert.ThrowsAsync<PhoneRefusal>(async () => await ledger.ReadAsync(owner, [path], (captured, _) =>
        PhoneHostDeviceAuthority.Attachment(trust, captured).IsOwner, default));
    }
    finally { Directory.Delete(folder, true); }
  }

  [Fact]
  public async Task AnnotationResumesForLiveOwnerAndRejectsLostAccountAdmission()
  {
    var (trust, owner) = Owner(); var admitted = true; trust.SetReachJudge(this, _ => admitted);
    await Task.Yield();
    Assert.True(PhoneHostDeviceAuthority.Annotation(trust, owner).IsOwner);
    admitted = false;
    Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Annotation(trust, owner));
  }

  [Fact]
  public async Task ResumedAnnotationRejectsDowngradeAndChangedCapturedOwnership()
  {
    var trust = new DeviceTrust(new TestTrustStore()); using var key = NoiseIdentity.Generate();
    var receipt = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", key.PublicKey);
    trust.Approve(receipt.DeviceId, PhoneAccess.Full); var guest = trust.CurrentDevice(receipt.DeviceId)!;
    Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Annotation(trust, guest with { IsOwner = true }));
    await Task.Yield(); trust.Approve(guest.Id, PhoneAccess.Work);
    Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Annotation(trust, guest));
    Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Attachment(trust, guest));
    trust.Revoke(guest.Id);
    Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Annotation(trust, guest));
  }

  [Theory]
  [InlineData(PhoneAccess.Full, true, true)]
  [InlineData(PhoneAccess.Work, true, true)]
  [InlineData(PhoneAccess.Hoot, true, false)]
  [InlineData(PhoneAccess.Look, false, false)]
  public void ExistingAttachmentAndAnnotationTiersArePreserved(PhoneAccess access, bool attachment, bool annotation)
  {
    var trust = new DeviceTrust(new TestTrustStore()); using var key = NoiseIdentity.Generate();
    var receipt = trust.Redeem(trust.Pairing.Create().Code, "Guest", "ios", key.PublicKey);
    trust.Approve(receipt.DeviceId, access); var guest = trust.CurrentDevice(receipt.DeviceId)!;
    if (attachment) Assert.Equal(guest, PhoneHostDeviceAuthority.Attachment(trust, guest));
    else Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Attachment(trust, guest));
    if (annotation) Assert.Equal(guest, PhoneHostDeviceAuthority.Annotation(trust, guest));
    else Assert.Throws<PhoneRefusal>(() => PhoneHostDeviceAuthority.Annotation(trust, guest));
  }

  private static (DeviceTrust Trust, ApprovedDevice Owner) Owner()
  {
    var trust = new DeviceTrust(new TestTrustStore());
    var admission = new ReachAdmission("fixture-owner", "Own phone", "ios", Enumerable.Repeat((byte)8, 32).ToArray(), false);
    trust.AdmitReachChannel("owner", admission);
    return (trust, trust.AuthenticateReach("owner", admission.HelloToken, admission.ReachKey));
  }
}
