using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LiPhoneHandoverTests
{
  private static async Task<(CloudSecretsFakeService Service, CloudSecretsTestDevice Pc, CloudSecretsTestDevice Target)> Once(string platform = "ios")
  {
    var service = new CloudSecretsFakeService(); var pc = new CloudSecretsTestDevice(service, "Desktop");
    await pc.Handover.SetupSilentlyAsync();
    var target = new CloudSecretsTestDevice(service, "Handset", platform); pc.Trust(target);
    await Request(service, target, target.Registration, target.Keys);
    Assert.NotNull(await pc.Handover.AnswerAutomaticallyAsync(service.Approvals.Last().Value.ApprovalId));
    Assert.NotNull(service.Devices[target.Id].Envelope);
    return (service, pc, target);
  }

  private static async Task<string> Request(CloudSecretsFakeService service, CloudSecretsTestDevice target, CloudDeviceRegistration registration, CloudDeviceKeys signer)
  {
    service.Devices[target.Id].Envelope = null; service.Devices[target.Id].Approved = false;
    service.Devices[target.Id].Registration = registration;
    // A browser's signed request is injected at the existing control boundary: the older fake's request route only allows phones/computers.
    var approval = new CloudApproval(Guid.NewGuid().ToString(), target.Id, CloudKeyWrap.KeyHash(registration), CloudBytes.Base64Url(new byte[32]), service.Now + 600_000);
    service.Approvals.Add(new() { Value = approval, Epoch = service.Epoch,
      TargetSignature = CloudBytes.Base64Url(signer.Sign(CloudSecretsProof.Request(CloudSecretsFakeService.Subject, approval, registration.WrapPublicJwk, service.Epoch))) });
    await Task.CompletedTask; return approval.ApprovalId;
  }

  [Theory] [InlineData("ios")] [InlineData("android")]
  public async Task The_same_phone_is_answered_again_and_the_book_has_one_mark(string platform)
  {
    var (service, pc, phone) = await Once(platform);
    var id = await Request(service, phone, phone.Registration, phone.Keys);
    Assert.NotNull(await pc.Handover.AnswerAutomaticallyAsync(id));
    Assert.Equal(2, service.Approvals.Count(a => a.State == "approved"));
    Assert.Single(pc.Local.Book()!.Answered);
  }

  [Theory] [InlineData(false)] [InlineData(true)]
  public async Task The_same_id_with_another_sealing_or_signing_key_waits(bool signing)
  {
    var (service, pc, phone) = await Once(); var fresh = CloudDeviceKeys.Fresh();
    var changed = signing ? phone.Registration with { SignPublicJwk = fresh.Registration("Handset", "0", "ios").SignPublicJwk }
      : phone.Registration with { WrapPublicJwk = fresh.Registration("Handset", "0", "ios").WrapPublicJwk };
    // Even if this PC has since pinned the replacement signing key, it is not the pair it answered before.
    if (signing) pc.Pinned[phone.Id] = new("Handset", changed.SignPublicJwk, "ios");
    var id = await Request(service, phone, changed, signing ? fresh : phone.Keys);
    Assert.Null(await pc.Handover.AnswerAutomaticallyAsync(id)); Assert.Null(service.Devices[phone.Id].Envelope);
    Assert.Single(service.Approvals, a => a.State == "approved");
  }

  [Theory] [InlineData("web")] [InlineData("windows")] [InlineData("macos")]
  public async Task Browsers_and_computers_still_wait_after_one_answer(string platform)
  {
    var (service, pc, target) = await Once(platform);
    var id = await Request(service, target, target.Registration, target.Keys);
    Assert.Null(await pc.Handover.AnswerAutomaticallyAsync(id)); Assert.Null(service.Devices[target.Id].Envelope);
  }

  [Theory] [InlineData("ask")] [InlineData("phones-off")] [InlineData("unreadable")] [InlineData("refused")]
  public async Task Stricter_choices_and_an_unreadable_record_still_hold(string reason)
  {
    var (service, pc, phone) = await Once();
    var id = await Request(service, phone, phone.Registration, phone.Keys);
    var book = pc.Local.Book()!;
    if (reason == "ask") book.AskOnNewDevice = true;
    if (reason == "phones-off") book.PhonesOff = true;
    if (reason == "refused")
    {
      book.NoteClick(false, phone.Id, service.Epoch);
    }
    pc.Local.SaveBook(book);
    if (reason == "unreadable") pc.Slots.Items["book"] = [0];
    Assert.Null(await pc.Handover.AnswerAutomaticallyAsync(id)); Assert.Null(service.Devices[phone.Id].Envelope);
    if (reason == "unreadable") Assert.Contains(pc.Lines, l => l.Contains("the hand-over record could not be read"));
    if (reason == "refused") Assert.Contains(pc.Lines, l => l.Contains("Don’t allow"));
  }

  [Fact]
  public async Task Allow_clears_a_kept_refusal_and_an_older_book_has_none()
  {
    var old = CloudSecretsHandOverBook.Decode(System.Text.Encoding.UTF8.GetBytes("{\"answered\":[],\"askOnNewDevice\":false,\"policyAt\":0}"));
    Assert.Empty(old.Refused);
    var (service, pc, phone) = await Once(); var book = pc.Local.Book()!;
    book.NoteClick(false, phone.Id.ToUpperInvariant(), service.Epoch); book.NoteClick(false, phone.Id, service.Epoch);
    pc.Local.SaveBook(book);
    Assert.Single(pc.Local.Book()!.Refused); Assert.False(book.HasRefused(phone.Id, service.Epoch + 1));
    var id = await Request(service, phone, phone.Registration, phone.Keys);
    Assert.Null(await pc.Handover.AnswerAutomaticallyAsync(id));
    book.NoteClick(true, phone.Id, service.Epoch); pc.Local.SaveBook(book);
    Assert.NotNull(await pc.Handover.AnswerAutomaticallyAsync(id)); Assert.Empty(pc.Local.Book()!.Refused);
  }
}
