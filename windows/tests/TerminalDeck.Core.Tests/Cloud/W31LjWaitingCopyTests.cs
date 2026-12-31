using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LjWaitingCopyTests
{
  private static async Task<(CloudSecretsFakeService Service, CloudSecretsTestDevice Author, CloudSecretsTestDevice Pc)> LostCopy()
  {
    var service = new CloudSecretsFakeService();
    var author = new CloudSecretsTestDevice(service, "Other computer", "macos");
    await author.Handover.SetupSilentlyAsync();
    var pc = new CloudSecretsTestDevice(service, "Test PC");
    pc.Trust(author); author.Trust(pc);
    await pc.Handover.RequestApprovalAsync();
    await author.Handover.AnswerAllAsync();
    Assert.True(await pc.Handover.ReceiveApprovalAsync());
    pc.Slots.Remove("key");
    service.Calls.Clear(); pc.Lines.Clear();
    return (service, author, pc);
  }

  [Fact]
  public async Task A_lost_local_key_takes_its_waiting_copy_without_asking_again()
  {
    var (service, author, pc) = await LostCopy();
    var pokes = 0;
    var lane = new CloudSecretsLane(pc.Handover, [], () => pokes++, () => service.Now);
    await lane.CatchUpAsync();
    Assert.Equal(CloudSecretsProtection.Protected, pc.Handover.Protection());
    Assert.Equal(author.Root, pc.Root);
    Assert.True(pokes > 0);
    Assert.DoesNotContain("POST /secrets/approval/request", service.Calls);
    Assert.Null(pc.Handover.WaitingRequest);
    Assert.Contains("saved passwords: waiting copy: taken", pc.Lines);
  }

  [Theory]
  [InlineData("inactive", "author_inactive")]
  [InlineData("not_pinned", "author_not_trusted")]
  [InlineData("changed_key", "author_not_trusted")]
  [InlineData("phone", "author_not_trusted")]
  [InlineData("listed_phone", "author_not_trusted")]
  [InlineData("wrong_device", "wrong_device")]
  [InlineData("signature", "signature_or_seal")]
  [InlineData("another_sealing_key", "signature_or_seal")]
  [InlineData("another_account", "signature_or_seal")]
  [InlineData("recovery_generation", "version_changed")]
  [InlineData("old_generation", "old_generation")]
  [InlineData("damaged_generation", "generation_unreadable")]
  [InlineData("own", "not_other_computer")]
  [InlineData("recovery", "not_other_computer")]
  [InlineData("automatic_off", "automatic_off")]
  [InlineData("unreadable", "local_unreadable")]
  [InlineData("read_failure", "copy_unavailable")]
  public async Task An_unacceptable_copy_stays_sealed_and_says_a_fixed_reason(string change, string reason)
  {
    var (service, author, pc) = await LostCopy();
    var envelope = service.Devices[pc.Id].Envelope!;
    switch (change)
    {
      case "inactive": service.Devices[author.Id].Status = "revoked"; break;
      case "not_pinned": pc.Pinned.Remove(author.Id); break;
      case "changed_key":
        service.Devices[author.Id].Registration = author.Registration with { SignPublicJwk = CloudDeviceKeys.Fresh().Registration("Other", "0", "macos").SignPublicJwk }; break;
      case "phone": pc.Trust(author, "ios"); break;
      case "listed_phone": service.Devices[author.Id].Registration = author.Registration with { Platform = "ios" }; break;
      case "wrong_device": service.Devices[pc.Id].Envelope = envelope with { TargetDeviceId = author.Id }; break;
      case "signature": service.Devices[pc.Id].Envelope = envelope with { Signature = CloudBytes.Base64Url(new byte[64]) }; break;
      case "another_sealing_key":
        var other = CloudDeviceKeys.Fresh().Registration("Other", "0", "windows");
        service.Devices[pc.Id].Envelope = CloudKeyWrap.Wrap(author.Root, CloudSecretsFakeService.Subject,
          pc.Registration with { WrapPublicJwk = other.WrapPublicJwk }, service.Epoch, service.RecoveryVersion, author.Id, author.Keys.Sign).Envelope; break;
      case "another_account":
        service.Devices[pc.Id].Envelope = CloudKeyWrap.Wrap(author.Root, Guid.NewGuid().ToString(), pc.Registration,
          service.Epoch, service.RecoveryVersion, author.Id, author.Keys.Sign).Envelope; break;
      case "recovery_generation": service.Recovery = service.Recovery! with { Epoch = service.Epoch + 1 }; break;
      case "old_generation": pc.Local.SaveSeenCloudEpoch(service.Epoch + 1); break;
      case "damaged_generation": pc.Slots.Write("seen", "damaged"u8.ToArray()); break;
      case "own": service.Devices[pc.Id].Envelope = envelope with { AuthorDeviceId = pc.Id }; break;
      case "recovery": service.Devices[pc.Id].Envelope = envelope with { AuthorDeviceId = "recovery" }; break;
      case "automatic_off": pc.Automatic = false; break;
      case "unreadable": pc.Slots.FailReads = true; break;
      case "read_failure": service.FailEnvelopeReads = true; break;
    }
    await new CloudSecretsLane(pc.Handover, [], () => { }, () => service.Now).CatchUpAsync();
    Assert.Equal(CloudSecretsProtection.Locked, pc.Handover.Protection());
    pc.Slots.FailReads = false;
    Assert.Null(pc.Local.Read());
    Assert.Contains("saved passwords: waiting copy: " + reason, pc.Lines);
    Assert.DoesNotContain(pc.Lines, line => line.Contains(envelope.Signature, StringComparison.Ordinal));
    Assert.DoesNotContain("POST /secrets/possession", service.Calls);
  }

  [Theory]
  [InlineData("/secrets/envelope")]
  [InlineData("/secrets/recovery/challenge")]
  public async Task A_version_race_never_installs_a_copy(string changedPath)
  {
    var (service, _, pc) = await LostCopy();
    var call = service.Call(pc.Id);
    var control = new CloudSecretsControl(async (method, path, body, id, ct) =>
    {
      var result = await call(method, path, body, id, ct);
      return path == changedPath && result is CloudJson.Object value
        ? CloudJson.Obj(value.Members.Select(pair => (pair.Key, (CloudJson?)(pair.Key == "version" ? CloudJson.From("999") : pair.Value))).ToArray()) : result;
    }, service.List());
    var handover = new CloudSecretsHandover(CloudSecretsFakeService.Subject, pc.Registration, pc.Keys.Sign, pc.Keys.SharedSecret,
      pc.Local, control, new CloudSecretsAutoTrust(() => true, id => pc.Pinned.GetValueOrDefault(id)), () => true, () => service.Now, pc.Lines.Add);
    await new CloudSecretsLane(handover, [], () => { }, () => service.Now).CatchUpAsync();
    Assert.Null(pc.Local.Read());
    Assert.Contains("saved passwords: waiting copy: version_changed", pc.Lines);
    Assert.DoesNotContain("POST /secrets/possession", service.Calls);
  }

  [Fact]
  public async Task A_transient_copy_read_failure_keeps_the_service_copy_for_the_next_round()
  {
    var (service, author, pc) = await LostCopy();
    var envelope = service.Devices[pc.Id].Envelope;
    service.FailEnvelopeReads = true;
    var lane = new CloudSecretsLane(pc.Handover, [], () => { }, () => service.Now);
    await lane.CatchUpAsync();
    Assert.Same(envelope, service.Devices[pc.Id].Envelope);
    service.FailEnvelopeReads = false;
    await lane.RoundAsync();
    Assert.Equal(author.Root, pc.Root);
    Assert.Equal(CloudSecretsProtection.Protected, pc.Handover.Protection());
  }

  [Fact]
  public async Task A_status_read_never_lowers_the_highest_key_generation_seen()
  {
    var (service, _, pc) = await LostCopy();
    pc.Local.SaveSeenCloudEpoch(service.Epoch + 1);
    await pc.Handover.StatusAsync();
    Assert.Equal(service.Epoch + 1, pc.Local.SeenCloudEpoch());
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task An_unconfirmed_copy_is_retried_on_a_normal_round_or_reconnect(bool reconnect)
  {
    var (service, author, pc) = await LostCopy();
    var call = service.Call(pc.Id); var fail = true;
    var control = new CloudSecretsControl((method, path, body, id, ct) =>
    {
      if (path == "/secrets/possession" && fail) { fail = false; throw new HttpRequestException("Synthetic dropped call"); }
      return call(method, path, body, id, ct);
    }, service.List());
    var handover = Reader(service, pc, pc.Local, control);
    var lane = new CloudSecretsLane(handover, [], () => { }, () => service.Now);
    await lane.CatchUpAsync();
    Assert.Equal(CloudSecretsProtection.WaitingForCloud, handover.Protection());
    Assert.Equal(author.Root, pc.Root);
    Assert.Contains("saved passwords: waiting copy: save_or_acknowledgement_failed", pc.Lines);
    if (reconnect) await lane.EventAsync("hello", CloudJson.Obj()); else await lane.RoundAsync();
    Assert.Equal(CloudSecretsProtection.Protected, handover.Protection());
    Assert.Equal(author.Root, pc.Root);
    Assert.DoesNotContain("POST /secrets/approval/request", service.Calls);
  }

  [Fact]
  public async Task A_failed_local_write_keeps_the_service_copy_and_retries_without_replacing_it()
  {
    var (service, author, pc) = await LostCopy();
    var original = service.Devices[pc.Id].Envelope;
    var slots = new FailingWrite(pc.Slots);
    var local = new CloudSecretsLocalKeys(slots);
    var handover = Reader(service, pc, local, new CloudSecretsControl(service.Call(pc.Id), service.List()));
    var lane = new CloudSecretsLane(handover, [], () => { }, () => service.Now);
    await lane.CatchUpAsync();
    Assert.Equal(CloudSecretsProtection.Locked, handover.Protection());
    Assert.Same(original, service.Devices[pc.Id].Envelope);
    Assert.Contains("saved passwords: waiting copy: save_or_acknowledgement_failed", pc.Lines);
    slots.Fail = false;
    await lane.RoundAsync();
    Assert.Equal(CloudSecretsProtection.Protected, handover.Protection());
    Assert.Equal(author.Root, pc.Root);
    Assert.Same(original, service.Devices[pc.Id].Envelope);
  }

  private static CloudSecretsHandover Reader(CloudSecretsFakeService service, CloudSecretsTestDevice pc, CloudSecretsLocalKeys local, CloudSecretsControl control) =>
    new(CloudSecretsFakeService.Subject, pc.Registration, pc.Keys.Sign, pc.Keys.SharedSecret, local, control,
      new CloudSecretsAutoTrust(() => true, id => pc.Pinned.GetValueOrDefault(id)), () => true, () => service.Now, pc.Lines.Add);

  private sealed class FailingWrite(ICloudSecretsSlots inner) : ICloudSecretsSlots
  {
    public bool Fail = true;
    public byte[]? Read(string name) => inner.Read(name);
    public void Write(string name, byte[] bytes) { if (Fail && name == "key") throw new IOException("Synthetic write failure"); inner.Write(name, bytes); }
    public void Remove(string name) => inner.Remove(name);
    public void RemoveAll() => inner.RemoveAll();
  }
}
