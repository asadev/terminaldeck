using System.Security.Cryptography;

namespace TerminalDeck.Core.Cloud;

/// What the "Allow this device?" question shows (the Mac's CloudSecretsApprovalDisplay). `MatchingCode` is empty for a
/// request the device signed itself, unless "Ask me on each new device" is on: then both devices show the code.
public sealed record CloudSecretsApprovalDisplay(string DeviceName, string Platform, string MatchingCode, bool SignedOutBefore)
{
  public string Title => SignedOutBefore ? "Is this your " + DeviceName + "?" : "Allow this device?";
  public string AllowButton => SignedOutBefore ? "Yes, it’s mine" : "Allow this device";
  public const string RefuseButton = "Don’t allow";
  public string Text => (SignedOutBefore ? "It was signed out from another of your devices.\n\n" : "") + (MatchingCode.Length == 0
    ? DeviceName + " wants to open your saved passwords. Allow it only if you are setting it up now."
    : DeviceName + " · " + Platform + "\n\nMatching code: " + MatchingCode + "\n\nAllow only if the code is the same on your other device.");

  // The page's rows, and the notes for the other device (the Mac's words).
  public const string Waiting = "Another device is asking to open your saved passwords.", Review = "Review…";
  public const string CheckOtherTitle = "Check your other device", FinishTitle = "Finish on your other device";
  public static string CheckOtherText(string name, string platform, string code) =>
    name + " · " + platform + "\n\nMatching code: " + code + "\n\nOn an unlocked device, open Cloud and choose Allow this device when the codes match.";
  public static string FinishText(string name, string code) =>
    "Second code: " + code + "\n\nOn " + name + ", check that this second code matches, then choose Codes match. Keep this code visible until you finish there.";
}
/// The person's Allow went out and no answer to it arrived: the device can have been allowed or not.
public sealed class CloudAllowUnknown() : Exception("The answer to an Allow did not arrive.")
{
  public const string Words = "Cloud’s answer did not arrive. That device may have been allowed. Look at it in your list of devices.";
}
/// Closing the question refuses this request, but is not the person's lasting "Don't allow".
public enum CloudSecretsDecision { Allow, Refuse, Dismissed }

public sealed partial class CloudSecretsHandover
{
  /// The requests the Cloud page lists for the person's click: pending, not this PC's own, not run out, from a kind of
  /// device that may hold saved passwords, whose registered keys match the request, and never one whose signature is
  /// there and does not verify (the Mac's approvalsForPerson).
  public async Task<IReadOnlyList<CloudApproval>> ApprovalsForPersonAsync()
  {
    try
    {
      var key = await CurrentKeyAsync();
      var status = await control.StatusAsync();
      var listed = new List<CloudApproval>();
      foreach (var pending in status.Pending.Where(p => p.Approval.TargetDeviceId != Device.DeviceId && p.Approval.ExpiresAt > now()))
      {
        try
        {
          var target = await control.RegisteredDeviceAsync(pending.Approval.TargetDeviceId);
          if (CloudKeyWrap.KeyHash(target) != pending.Approval.TargetKeyHash || !await OfferedToPersonAsync(target)) continue;
          _ = SignedRequestAuthor(pending, target, key.Epoch);
          listed.Add(pending.Approval);
        }
        catch (CloudFailure) { }
      }
      return listed;
    }
    catch (CloudFailure) { return []; }
  }

  /// A computer; a phone or a browser only when THIS PC listed it with that key as that kind, and his switch does not
  /// keep saved passwords off them. The service's word can only hide a request.
  private async Task<bool> OfferedToPersonAsync(CloudDeviceRegistration target)
  {
    if (!await MayHoldAsync(target.Platform)) return false;
    if (automatic?.Pinned(target.DeviceId) is { Platform: not null } pinned && pinned.SameKey(target.SignPublicJwk))
      return await MayHoldAsync(pinned.Platform) && CloudSecretsKinds.SameKind(pinned.Platform, target.Platform);
    return CloudSecretsKinds.IsComputer(target.Platform);
  }

  /// The person's own answer to one waiting request (the Mac's approve(id:)). `ask` shows the question; nothing leaves
  /// this PC before it returns, and everything is read again after it. `finish` shows the second code when the request
  /// was not signed by the device. Only the Cloud page calls this, never a tool.
  public async Task<CloudSecretsDecision> ApproveAsync(string id, Func<CloudSecretsApprovalDisplay, Task<CloudSecretsDecision>> ask, Func<string, string, Task>? finish = null)
  {
    using var _ = await EnterAsync();
    var key = await CurrentKeyAsync();
    var state = await control.StatusAsync();
    if (state.State != CloudSecretsStatus.Ready || state.Epoch != key.Epoch || state.Pending.FirstOrDefault(p => p.Approval.ApprovalId == id) is not { } pending
      || pending.Approval.TargetDeviceId == Device.DeviceId || pending.Approval.ExpiresAt <= now() || pending.Approval.ExpiresAt > now() + 600_000) throw new CloudFailure("approval_expired");
    var approval = pending.Approval;
    var target = await control.RegisteredDeviceAsync(approval.TargetDeviceId);
    if (CloudKeyWrap.KeyHash(target) != approval.TargetKeyHash) throw new CloudFailure("checksum_mismatch");
    if (!await OfferedToPersonAsync(target)) throw new CloudFailure("invalid_request");
    var signedBy = SignedRequestAuthor(pending, target, key.Epoch); // A signature that does not verify is never shown.
    var strict = await AskOnNewDeviceAsync();
    var name = signedBy?.Name ?? CloudTrustStore.PlainName(target.Label);
    var decision = await ask(new(name, target.Platform, signedBy is null || strict ? CloudKeyWrap.MatchingCode(approval) : "", pending.SignedOutBefore));
    var allow = decision == CloudSecretsDecision.Allow;
    // The question can stay open for minutes: the request, the device's keys and this PC's key must all still be the same.
    Permitted();
    var fresh = await control.StatusAsync();
    var freshTarget = await control.RegisteredDeviceAsync(target.DeviceId);
    if (fresh.Version != state.Version || fresh.Epoch != state.Epoch || fresh.State != CloudSecretsStatus.Ready || !fresh.Pending.Contains(pending) || freshTarget != target
      || approval.ExpiresAt <= now() || allow && !await OfferedToPersonAsync(target)) throw new CloudFailure("version_changed");
    CloudDeviceKeyEnvelope? envelope = null; string? canaryHash = null;
    if (allow)
    {
      // "Yes, it's mine" is told to the account first; if the Cloud does not take it, nothing is answered.
      if (pending.SignedOutBefore) { await control.ConfirmMineAsync(target.DeviceId); log("you said “Yes, it's mine” for " + name); }
      (envelope, canaryHash) = CloudKeyWrap.Wrap(key.Root, subject, target, key.Epoch, key.Version, Device.DeviceId, sign);
    }
    else if (decision == CloudSecretsDecision.Refuse)
    {
      // Kept before the refusal goes out: this device is not answered by itself for this key. A book that cannot be
      // read or written also stops every automatic answer, so nothing slips through.
      if (!KeepClick(false, target, key.Epoch)) log("saved passwords: your “Don’t allow” could not be kept on this PC");
    }
    var signature = Sign(CloudSecretsProof.Approval(approval, allow, state.Version, envelope, canaryHash));
    try
    {
      if (await control.AnswerAsync(id, allow, state.Version, envelope, canaryHash, Device.DeviceId, signature) != (allow ? "approved" : "denied")) throw new CloudFailure("checksum_mismatch");
    }
    // Only the service's own refusal says that nothing was handed over.
    catch (Exception error) when (allow && error is not (CloudFailure { Status: >= 400 and < 500 } or OutOfMemoryException))
    {
      log("saved passwords: no answer to your Allow for " + name + "; it may have been allowed"); throw new CloudAllowUnknown();
    }
    log("saved passwords: " + (allow ? "answered a request from " + name + " after your click"
      : "refused a request from " + name + (decision == CloudSecretsDecision.Refuse ? " by your click" : ": the question was closed")));
    // His Allow, with the device's own signature checked here or the code compared by him: this wrapping key is the
    // device's own. Best effort: without it that device just asks again.
    if (allow) KeepClick(true, target, key.Epoch);
    if (allow && signedBy is null && finish is not null)
      await finish(name, CloudKeyWrap.TransferCode(CloudWire.Issuer, subject, approval, target, Device.SignPublicJwk, envelope!));
    return decision;
  }
  private bool KeepClick(bool allow, CloudDeviceRegistration target, int epoch)
  {
    try
    {
      if (ReadBook() is not { } book) return false;
      book.NoteClick(allow, target.DeviceId, epoch); if (allow) book.NoteWrapKeyVerified(target);
      local.SaveBook(book); return true;
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or CloudFailure or CryptographicException) { return false; }
  }
}
