using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

/// The person's own yes or no for a device that waits for the saved passwords (made-up accounts and keys).
public sealed class CloudSecretsApprovalTests
{
  private static async Task<(CloudSecretsFakeService Service, CloudSecretsTestDevice Pc, CloudSecretsTestDevice Other, string Id)> Waiting(string platform = "macos", bool listed = true)
  {
    var service = new CloudSecretsFakeService(); var pc = new CloudSecretsTestDevice(service, "Desktop");
    await pc.Handover.SetupSilentlyAsync();
    var book = pc.Local.Book() ?? new(); book.AskOnNewDevice = true; pc.Local.SaveBook(book);
    var other = new CloudSecretsTestDevice(service, "New Mac", platform); if (listed) pc.Trust(other); other.Trust(pc);
    await other.Handover.RequestApprovalAsync();
    var id = service.Approvals.Last().Value.ApprovalId;
    Assert.Null(await pc.Handover.AnswerAutomaticallyAsync(id));
    return (service, pc, other, id);
  }
  private static Func<CloudSecretsApprovalDisplay, Task<CloudSecretsDecision>> Say(CloudSecretsDecision decision, List<CloudSecretsApprovalDisplay>? seen = null) =>
    display => { seen?.Add(display); return Task.FromResult(decision); };

  [Fact]
  public async Task Allow_hands_the_key_on_with_the_code_both_devices_show_and_nothing_secret_in_the_log()
  {
    var (_, pc, other, id) = await Waiting(); var seen = new List<CloudSecretsApprovalDisplay>();
    Assert.Equal(id, Assert.Single(await pc.Handover.ApprovalsForPersonAsync()).ApprovalId);
    Assert.Equal(CloudSecretsDecision.Allow, await pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Allow, seen), (_, _) => throw new InvalidOperationException("a signed request needs no second code")));
    var display = Assert.Single(seen); Assert.Equal("New Mac", display.DeviceName); Assert.False(display.SignedOutBefore); Assert.NotEmpty(display.MatchingCode);
    Assert.True(await other.Handover.ReceiveApprovalAsync()); Assert.Equal(pc.Root, other.Root);
    Assert.Empty(await pc.Handover.ApprovalsForPersonAsync());
    Assert.DoesNotContain(pc.Lines.Concat(other.Lines), line => line.Contains(display.MatchingCode) || line.Contains(CloudBytes.Base64Url(pc.Root)));
  }

  [Theory] [InlineData(CloudSecretsDecision.Refuse)] [InlineData(CloudSecretsDecision.Dismissed)]
  public async Task A_no_or_a_closed_question_hands_nothing_on_and_only_his_no_is_remembered(CloudSecretsDecision decision)
  {
    var (service, pc, other, id) = await Waiting();
    Assert.Equal(decision, await pc.Handover.ApproveAsync(id, Say(decision)));
    Assert.Null(service.Devices[other.Id].Envelope); Assert.Equal("denied", service.Approvals.Last().State);
    Assert.Equal(decision == CloudSecretsDecision.Refuse, pc.Local.Book()!.HasRefused(other.Id, service.Epoch));
  }

  [Fact]
  public async Task Anything_that_changed_while_the_question_was_open_answers_nothing()
  {
    foreach (var change in new Action<CloudSecretsFakeService, CloudSecretsTestDevice>[] {
      (service, _) => service.Now += 700_000,
      (service, _) => service.Approvals.Clear(),
      (service, other) => service.Devices[other.Id].Registration = other.Registration with { WrapPublicJwk = CloudDeviceKeys.Fresh().Registration("New Mac", "0", "macos").WrapPublicJwk } })
    {
      var (service, pc, other, id) = await Waiting();
      await Assert.ThrowsAsync<CloudFailure>(() => pc.Handover.ApproveAsync(id, display => { change(service, other); return Task.FromResult(CloudSecretsDecision.Allow); }));
      Assert.Null(service.Devices[other.Id].Envelope); Assert.False(pc.Local.Book()!.WrapKeyVerified(other.Registration));
    }
  }

  [Fact]
  public async Task A_phone_this_PC_did_not_list_and_phones_that_are_switched_off_are_not_offered()
  {
    var (_, pc, _, id) = await Waiting("ios", listed: false);
    Assert.Empty(await pc.Handover.ApprovalsForPersonAsync());
    await Assert.ThrowsAsync<CloudFailure>(() => pc.Handover.ApproveAsync(id, _ => throw new InvalidOperationException("never asked")));
    var (_, second, _, again) = await Waiting("ios"); Assert.Single(await second.Handover.ApprovalsForPersonAsync());
    var book = second.Local.Book()!; book.PhonesOff = true; second.Local.SaveBook(book);
    Assert.Empty(await second.Handover.ApprovalsForPersonAsync());
    await Assert.ThrowsAsync<CloudFailure>(() => second.Handover.ApproveAsync(again, _ => throw new InvalidOperationException("never asked")));
  }

  [Theory] [InlineData(true)] [InlineData(false)]
  public async Task A_device_signed_out_before_is_told_to_the_account_first(bool taken)
  {
    var (service, pc, other, id) = await Waiting(); service.Devices[other.Id].SignedOutBefore = true; service.ConfirmMineTaken = taken; var seen = new List<CloudSecretsApprovalDisplay>();
    if (taken) Assert.Equal(CloudSecretsDecision.Allow, await pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Allow, seen)));
    else await Assert.ThrowsAsync<CloudFailure>(() => pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Allow, seen)));
    Assert.Equal("Is this your New Mac?", Assert.Single(seen).Title); Assert.Equal("Yes, it’s mine", seen[0].AllowButton);
    Assert.Equal(taken, service.Devices[other.Id].Envelope is not null);
  }

  // The key can already be handed over when the answer to Allow gets lost: that is said, never "Nothing was changed".
  [Fact]
  public async Task A_lost_answer_to_Allow_says_that_the_device_may_have_been_allowed()
  {
    var (service, pc, other, id) = await Waiting(); service.LoseAnswers = true;
    await Assert.ThrowsAsync<CloudAllowUnknown>(() => pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Allow)));
    Assert.NotNull(service.Devices[other.Id].Envelope); Assert.Contains("may have been allowed", CloudAllowUnknown.Words);
    // A refusal by the service itself did change nothing, and a lost "Don't allow" hands nothing over either.
    (service, pc, other, id) = await Waiting(); service.RefuseAnswers = true;
    await Assert.ThrowsAsync<CloudFailure>(() => pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Allow)));
    Assert.Null(service.Devices[other.Id].Envelope);
    (service, pc, other, id) = await Waiting(); service.LoseAnswers = true;
    await Assert.ThrowsAsync<CloudFailure>(() => pc.Handover.ApproveAsync(id, Say(CloudSecretsDecision.Refuse)));
    Assert.Null(service.Devices[other.Id].Envelope);
  }
}
