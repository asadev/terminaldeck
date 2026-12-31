using System.Text.Json;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Integration;

public sealed record ComputerRouteIdentity(string Id, string HostId, byte[] HostKey);

// This is a presentation projection only. Connections, grants and callers keep their original route ids.
public static class OtherComputersIdentity
{
  public static IReadOnlyList<ComputerConnection> EachOnce(IEnumerable<ComputerConnection> connections,
    IEnumerable<ComputerRouteIdentity> identities, Func<string, ComputerServices> services)
  {
    var rows = connections.ToArray();
    var known = identities.ToDictionary(i => i.Id, StringComparer.Ordinal);
    var hidden = new HashSet<string>(StringComparer.Ordinal);
    foreach (var account in rows.Where(c => ReachGuest.IsReachLink(c.Id)))
    {
      if (!known.TryGetValue(account.Id, out var accountIdentity)) continue;
      foreach (var paired in rows.Where(c => !ReachGuest.IsReachLink(c.Id)))
      {
        if (!known.TryGetValue(paired.Id, out var pairedIdentity) || accountIdentity.HostId != pairedIdentity.HostId ||
            accountIdentity.HostKey.Length != 32 || !accountIdentity.HostKey.AsSpan().SequenceEqual(pairedIdentity.HostKey)) continue;
        // Account routes supply the live session list too. Prefer one when it covers the paired route completely.
        if (Covers(account, paired, services)) hidden.Add(paired.Id);
        else if (account.State != "Online" && Covers(paired, account, services)) hidden.Add(account.Id);
      }
    }
    return rows.Where(c => !hidden.Contains(c.Id)).OrderBy(c => c.Name).ToArray();
  }

  private static bool Covers(ComputerConnection keep, ComputerConnection other, Func<string, ComputerServices> services)
  {
    if (keep.State != "Online") return false;
    if (other.State != "Online") return other.State != "Connecting";
    var from = services(keep.Id); var redundant = services(other.Id);
    return other.Capabilities.All(keep.Capabilities.Contains) && redundant.Folders.All(from.Folders.Contains) &&
      redundant.Sessions.All(s => from.Sessions.Any(k => Text(k, "id") == Text(s, "id") && SameSession(k, s))) &&
      (!Granted(redundant.Hoot) || Granted(from.Hoot)) &&
      redundant.Ports.All(p => from.Ports.Any(k => k.GetRawText() == p.GetRawText())) &&
      other.Displays.All(p => keep.Displays.Any(k => k.GetRawText() == p.GetRawText()));
  }

  private static bool SameSession(JsonElement a, JsonElement b) => Text(a, "title") == Text(b, "title") &&
    Text(a, "provider") == Text(b, "provider") && Text(a, "cwd") == Text(b, "cwd") &&
    a.TryGetProperty("chat", out var ac) == b.TryGetProperty("chat", out var bc) &&
    (ac.ValueKind == JsonValueKind.Undefined || ac.GetRawText() == bc.GetRawText());
  private static string? Text(JsonElement row, string field) => row.ValueKind == JsonValueKind.Object && row.TryGetProperty(field, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
  private static bool Granted(JsonElement value) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty("granted", out var granted) && granted.ValueKind == JsonValueKind.True;
}
