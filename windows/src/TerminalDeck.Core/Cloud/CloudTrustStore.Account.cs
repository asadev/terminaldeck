namespace TerminalDeck.Core.Cloud;

// "Automatically, with my account" (owner, 13 Nov; the Mac's trustByAccount / stopTrusting / trustChangedKey).
public sealed partial class CloudTrustStore
{
  public sealed record HistoricalRegistration(string DeviceId, CloudPublicJwk SignPublicJwk, string Status, long? RegisteredAt = null,
    long? RemovedAt = null, string? SupersededBy = null, long? SupersededAt = null);
  private Dictionary<string, CloudHistoricalDeviceKey> historical = new(StringComparer.Ordinal);
  /// Retired registration history is bounded verification authority only; it never adds current trust.
  public void RememberHistoricalDevices(IReadOnlyList<HistoricalRegistration> rows)
  {
    lock (gate)
    {
      var stored = List(); var found = new Dictionary<string, CloudHistoricalDeviceKey>(StringComparer.Ordinal);
      var byId = rows.GroupBy(r => r.DeviceId).ToDictionary(g => g.Key, g => g.ToArray());
      var byKey = rows.GroupBy(r => CloudDeviceCode.KeyId(r.SignPublicJwk)).ToArray();
      foreach (var row in rows)
      {
        if (!CloudDeviceCode.IsDeviceId(row.DeviceId) || byId[row.DeviceId].Length != 1 || CloudDeviceCode.KeyId(row.SignPublicJwk) is not { } keyId
          || byKey.First(g => g.Key == keyId).Count() != 1 || stored.Devices.Any(d => d.DeviceId != row.DeviceId && d.KeyId == keyId)) continue;
        var known = stored.Devices.FirstOrDefault(d => d.DeviceId == row.DeviceId);
        if (known is not null && known.KeyId != keyId) continue;
        if (row.Status != "revoked" && row.RemovedAt is null && row.SupersededBy is null) continue;
        var stops = new List<long>();
        if (row.RemovedAt is { } removed) { if (removed <= 0) continue; stops.Add(removed); }
        else if (row.SupersededBy is null) continue;
        if (row.SupersededBy is { } replacement)
        {
          if (!byId.TryGetValue(replacement, out var newer) || newer.Length != 1 || newer[0].RegisteredAt is not > 0) continue;
          var replaced = row.SupersededAt ?? newer[0].RegisteredAt!.Value;
          if (replaced <= 0) continue;
          stops.Add(replaced);
        }
        if (known?.StopReason == "removed") { if (known.StoppedAt is not > 0) continue; stops.Add(known.StoppedAt.Value); }
        var stop = stops.Min();
        if (row.RegisteredAt is { } start && (start <= 0 || stop <= start)) continue;
        found[row.DeviceId] = new(row.SignPublicJwk, row.RegisteredAt, stop);
      }
      historical = found;
    }
  }
  public void ClearHistoricalDevices() { lock (gate) historical.Clear(); }
  public CloudHistoricalDeviceKey? HistoricalSigningKey(string deviceId)
  {
    lock (gate)
    {
      try
      {
        var stored = List();
        if (!historical.TryGetValue(deviceId, out var key)) return null;
        var known = stored.Devices.FirstOrDefault(d => d.DeviceId == deviceId);
        if (known is not null && known.SignKey != key.Key) return null;
        if (known?.StopReason == "removed")
          return known.StoppedAt is > 0 ? key with { StoppedAt = Math.Min(key.StoppedAt, known.StoppedAt.Value) } : null;
        return key;
      }
      catch (CloudTrustRefusal) { return null; }
    }
  }
  /// Every row a dialog could offer (new, readable key, no same-code or same-key alarm, not removed) that this PC has
  /// NEVER listed is added with the key the service reports, `how: account`. A device already listed (trusted, or
  /// stopped by the person's Remove) is never touched: a changed key is not re-trusted here and a removed device does
  /// not come back. Returns the ids added. Only the account's own status read calls it, and only in automatic mode.
  public IReadOnlyList<string> TrustByAccount(IReadOnlyList<CloudTrustRow> rows)
  {
    lock (gate)
    {
      var old = List();
      var devices = old.Devices.ToList();
      var added = new List<string>();
      foreach (var row in rows.Where(r => r.CanBeTrusted))
      {
        if (row.SignKey is not { } key || CloudDeviceCode.KeyId(key) is not { } keyId || keyId != row.KeyId || !CloudDeviceCode.IsDeviceId(row.DeviceId)) continue;
        if (devices.Any(d => d.DeviceId == row.DeviceId || d.KeyId == keyId) || devices.Count >= Limit) continue;
        devices.Add(new(row.DeviceId, key, keyId, PlainName(row.Name), "trusted", "account", now(), Platform: row.Platform));
        added.Add(row.DeviceId);
      }
      if (added.Count == 0) return [];
      Save(devices, old);
      return added;
    }
  }

  /// Automatic mode: a device the account itself now reports as removed stops being trusted here (removed devices leave
  /// the list). Only entries the account added; this PC itself and devices the person trusted by a press are left as
  /// they are. Takes trust away only, so no press is needed. Returns the ids stopped.
  public IReadOnlyList<string> StopRemovedFromAccount(IEnumerable<string> removedIds)
  {
    lock (gate)
    {
      var removed = removedIds.ToHashSet(StringComparer.Ordinal);
      var old = List();
      var devices = old.Devices.ToList();
      var stopped = new List<string>();
      for (var i = 0; i < devices.Count; i++)
      {
        var was = devices[i];
        if (!was.Trusted || was.How != "account" || !removed.Contains(was.DeviceId)) continue;
        devices[i] = was with { Trust = "stopped", StoppedAt = now(), StopReason = "left account" };
        stopped.Add(was.DeviceId);
      }
      if (stopped.Count == 0) return [];
      Save(devices, old);
      return stopped;
    }
  }

  /// "Remove" on the notice of a device that joined by itself: this PC stops taking its changes. The entry stays,
  /// stopped, so automatic trust never adds it again. A press in this PC's window only; never this PC itself.
  public void StopTrusting(string deviceId)
  {
    lock (gate)
    {
      RequirePress();
      var old = List();
      var index = old.Devices.ToList().FindIndex(d => d.DeviceId == deviceId);
      if (index < 0 || old.Devices[index].How == "self") throw new CloudFailure("invalid_request");
      var was = old.Devices[index];
      if (!was.Trusted) return;
      var devices = old.Devices.ToList();
      devices[index] = was with { Trust = "stopped", StoppedAt = now(), StopReason = "removed" };
      Save(devices, old);
    }
  }

  /// "Trust it again" for a device whose reported key CHANGED (automatic mode): the person's press stores the key the
  /// row showed when it was drawn (R1), in place of the old one. A press in this PC's window only.
  public void TrustChangedKey(CloudTrustRow row)
  {
    lock (gate)
    {
      RequirePress();
      if (!row.KeyChanged || row.SameKey || row.SameCode || row.Removed || row.SignKey is not { } key || CloudDeviceCode.KeyId(key) is not { } keyId || keyId != row.KeyId)
        throw new CloudTrustRefusal(CloudTrustRefusalKind.ListChanged);
      var old = List();
      var index = old.Devices.ToList().FindIndex(d => d.DeviceId == row.DeviceId);
      if (index < 0 || old.Devices[index].How == "self" || !old.Devices[index].Trusted) throw new CloudTrustRefusal(CloudTrustRefusalKind.ListChanged);
      if (old.Devices.Any(d => d.DeviceId != row.DeviceId && d.KeyId == keyId)) throw new CloudTrustRefusal(CloudTrustRefusalKind.SameKey);
      var devices = old.Devices.ToList();
      devices[index] = new(row.DeviceId, key, keyId, PlainName(row.Name), "trusted", "click", now(), Platform: old.Devices[index].Platform ?? row.Platform);
      Save(devices, old);
    }
  }

  /// Saved passwords (the Mac's notePlatforms, PASSWORDS-2 review blocker 1): an entry stored before the kind of device
  /// was kept gets it ONCE, from a row that reports the very key stored here. A kind once kept never changes. Only fills
  /// a missing fact (it trusts nothing new), so it needs no press. Returns the ids filled.
  public IReadOnlyList<string> NotePlatforms(IReadOnlyList<CloudTrustRow> rows)
  {
    lock (gate)
    {
      var old = List();
      var devices = old.Devices.ToList();
      var filled = new List<string>();
      for (var i = 0; i < devices.Count; i++)
      {
        var was = devices[i];
        if (was.Platform is not null || rows.FirstOrDefault(r => r.DeviceId == was.DeviceId) is not { KeyChanged: false, Platform: { } kind } row || row.KeyId != was.KeyId) continue;
        devices[i] = was with { Platform = kind };
        filled.Add(was.DeviceId);
      }
      if (filled.Count == 0) return [];
      Save(devices, old);
      return filled;
    }
  }

  /// Passwords in the browser (the Mac's pruneRemovedBrowsers): a browser entry (kind "web") stopped because it was
  /// removed is dropped from the list 30 days after it was stopped. A browser never comes back under the same id, so
  /// nothing can return by itself; it only keeps cleared browsers from filling the list. Computers and phones never.
  public const long BrowserKeptDays = 30;
  public IReadOnlyList<string> PruneRemovedBrowsers()
  {
    lock (gate)
    {
      var old = List();
      var cutoff = now() - BrowserKeptDays * 86_400_000;
      var dropped = old.Devices.Where(d => d.Platform == "web" && !d.Trusted && d.How != "self" && d.StopReason is "removed" or "left account"
        && (d.StoppedAt ?? long.MaxValue) <= cutoff).Select(d => d.DeviceId).ToArray();
      if (dropped.Length == 0) return [];
      Save(old.Devices.Where(d => !dropped.Contains(d.DeviceId)).ToList(), old);
      return dropped;
    }
  }
}
