using System.Text.Json;

namespace TerminalDeck.Core.Cloud;

// Sign-out (owner, 13 Nov): one confirmation on the page ("Sign out of Cloud on this PC?"), then this PC is removed
// from the account at the service and its key is dropped here.
public sealed partial class CloudAccountClient
{
  /// The person's Sign out press, after the page's one confirmation. Asks the service to remove this PC from the account
  /// (`POST /v1/devices/remove`, signed by this PC, with the vault version read just before), then drops the protected
  /// record (sign-in and this PC's private keys) and ends the session. Signing out never waits on the network for long:
  /// when the service cannot be reached the local sign-out still happens and one plain line says so in the log.
  /// Nothing but Cloud's own record is removed here; the trusted-device list is kept.
  public async Task SignOutAsync(CancellationToken ct = default)
  {
    await work.WaitAsync(ct);
    try
    {
      Interlocked.Increment(ref generation);
      bool signedIn;
      try { signedIn = Load(); } catch (Exception) { signedIn = false; }
      if (signedIn && saved is { } record && keys is { } own)
      {
        // A retained token's authenticated issue time is safe even after restart with a wildly wrong PC clock.
        // The leave route accepts old signatures, but correctly rejects a future signedAt.
        using var claims = JsonDocument.Parse(CloudWire.FromBase64Url(record.Session.AccessToken.Split('.')[1]));
        var at = checked((long)(claims.RootElement.GetProperty("iat").GetDouble() * 1000)).ToString(System.Globalization.CultureInfo.InvariantCulture);
        var text = System.Text.Encoding.UTF8.GetBytes("TD-CLOUD-LEAVE-1\n" + record.Session.User.Id + "\n" + record.DeviceId + "\n" + at);
        var note = new LeaveNote(record.Session.User.Id, record.DeviceId, at, CloudWire.Base64Url(own.Sign(text)));
        // Durable before any network call or key deletion; contains removal authority only, never a login/key.
        leaveNotes.RemoveAll(n => n.DeviceId == record.DeviceId); leaveNotes.Add(note);
        Save(record);
        if (await RemoveThisPcAsync(record, ct)) leaveNotes.RemoveAll(n => n.DeviceId == record.DeviceId);
      }
      await ClearSignInAsync();
    }
    finally { work.Release(); }
  }

  private async Task<bool> RemoveThisPcAsync(Saved record, CancellationToken ct)
  {
    if (!record.Registered || keys is null) return true;
    using var limit = CancellationTokenSource.CreateLinkedTokenSource(ct);
    limit.CancelAfter(TimeSpan.FromSeconds(15));
    try
    {
      if (record.Session.ExpiresAt <= Now + 60_000) record = await RefreshTokenAsync(record, limit.Token);
      for (var attempt = 0; ; attempt++)
      {
        string vaultVersion;
        if (!Snapshot.Subscription.AllowsCloudServices) vaultVersion = "0";
        else using (var state = JsonDocument.Parse(await SignedAsync(record, HttpMethod.Get, "/state", [], limit.Token)))
          vaultVersion = state.RootElement.TryGetProperty("vaultVersion", out var v) && v.ValueKind == JsonValueKind.String ? v.GetString()! : throw new CloudFailure("invalid_response");
        var body = CloudWire.Canonical(new Dictionary<string, string> { ["deviceId"] = record.DeviceId, ["expectedVaultVersion"] = vaultVersion });
        try
        {
          using var answer = JsonDocument.Parse(await SignedAsync(record, HttpMethod.Post, "/devices/remove", body, limit.Token));
          if (answer.RootElement.GetProperty("deviceId").GetString() != record.DeviceId || answer.RootElement.GetProperty("status").GetString() != "revoked")
            throw new CloudFailure("invalid_response");
          Log("cloud sign-out: remove this PC ok");
          return true;
        }
        // The vault moved between the two requests: read it once more.
        catch (CloudFailure failure) when (failure.Code == "version_changed" && attempt == 0) { }
      }
    }
    catch (Exception error) when (error is not OutOfMemoryException) { Log("cloud sign-out: remove this PC failed: " + Kind(error)); return false; }
  }

  private async Task SendLeaveNotesAsync(CancellationToken ct)
  {
    foreach (var note in leaveNotes.ToArray())
    {
      using var limit = CancellationTokenSource.CreateLinkedTokenSource(ct);
      limit.CancelAfter(TimeSpan.FromSeconds(10));
      try
      {
        var response = await http.SendAsync(new(HttpMethod.Post, configuration.Endpoints.Cloud("/devices/leave"), Json(), CloudWire.Canonical(note)), limit.Token);
        var code = response.Status is >= 200 and < 300 ? null : CloudFailure.From(response.Status, response.Body).Code;
        if (response.Status is >= 200 and < 300 or 404 || code is "bad_device_proof" or "invalid_request")
        {
          leaveNotes.RemoveAll(n => n.DeviceId == note.DeviceId);
          if (saved is { } record) Save(record); else if (flow is { } pending) SavePendingFlow(pending); else SaveSignedOut();
        }
        else Log("cloud sign-out: leave note kept for retry");
      }
      catch (Exception error) when (error is not OutOfMemoryException && !ct.IsCancellationRequested) { Log("cloud sign-out: leave note kept: " + Kind(error)); }
    }
  }
}
