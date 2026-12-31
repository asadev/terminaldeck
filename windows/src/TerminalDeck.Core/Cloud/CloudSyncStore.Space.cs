using System.Globalization;

namespace TerminalDeck.Core.Cloud;

public sealed record CloudSpaceFile(IReadOnlyList<IReadOnlyList<string>> Versions);
public sealed record CloudSpaceFilePage(IReadOnlyList<CloudSpaceFile> Files, string? Next, string Revision);

public sealed partial class CloudSyncStore
{
  private sealed record ReceiptPack(CloudSegmentDescriptor Descriptor, IReadOnlyList<string> OpIds);
  private readonly Dictionary<string, ulong> receipts = new(StringComparer.Ordinal);
  private readonly SortedDictionary<ulong, ReceiptPack> receiptPacks = [];

  private CloudJson SpaceEvidence() => CloudJson.Obj(
    ("receipts", CloudJson.Obj(receipts.Select(row => (row.Key, (CloudJson?)S(row.Value))).ToArray())),
    ("packs", CloudJson.Arr(receiptPacks.Select(row => (CloudJson)CloudJson.Obj(("seq", S(row.Key)),
      ("descriptor", row.Value.Descriptor.ToJson()), ("ops", CloudJson.Arr(row.Value.OpIds.Select(CloudJson.From))))))));

  private void LoadSpaceEvidence(CloudJson? value)
  {
    if (value is null) return; // Older builds have no evidence; absence never proves that a pack may go.
    var saved = Obj(value);
    foreach (var row in Arr(saved["packs"]))
    {
      var seq = ulong.Parse(Text(row, "seq"), CultureInfo.InvariantCulture);
      var descriptor = CloudSegmentDescriptor.FromJson(row["descriptor"]!); var ids = Strings(row["ops"]);
      if (seq == 0 || ids.Length != descriptor.OpCount || ids.Distinct(StringComparer.Ordinal).Count() != ids.Length
        || !receiptPacks.TryAdd(seq, new(descriptor, ids))) throw new CloudFailure("invalid_request");
    }
    foreach (var row in Obj(saved["receipts"]).Members)
    {
      var seq = ulong.Parse(row.Value.AsString ?? throw new CloudFailure("invalid_request"), CultureInfo.InvariantCulture);
      if (!receiptPacks.TryGetValue(seq, out var pack) || !pack.OpIds.Contains(row.Key)) throw new CloudFailure("invalid_request");
      receipts.Add(row.Key, seq);
    }
  }

  private void RecordPackReceipt(CloudSegmentDescriptor descriptor, ulong seq, IReadOnlyList<string> ids)
  {
    if (descriptor.StorageClass != "brain" || descriptor.Purpose != "brain" || descriptor.Domains.Count != 1
      || descriptor.Domains[0] != CloudFileKind.ProjectFolders.Domain) return;
    if (seq == 0 || descriptor.OpCount != ids.Count || ids.Distinct(StringComparer.Ordinal).Count() != ids.Count) throw new CloudFailure("invalid_request");
    if (receiptPacks.TryGetValue(seq, out var previous))
    {
      if (previous.Descriptor.SegmentId != descriptor.SegmentId || previous.Descriptor.Sha256 != descriptor.Sha256
        || !previous.OpIds.SequenceEqual(ids)) throw new CloudFailure("id_reused");
      return;
    }
    receiptPacks.Add(seq, new(descriptor, ids.ToArray()));
    foreach (var id in ids) receipts.TryAdd(id, seq);
    dirty = true;
  }

  /// Only after signature, complete decode and every owner's durable settlement. Kept independently of the 64-pack
  /// own-download cache: a pack's complete record list and every receipt survive restart and cache trimming.
  public void NoteReceivedPack(CloudSegmentDescriptor descriptor, ulong seq, IReadOnlyList<string> ids) =>
    Change(() => RecordPackReceipt(descriptor, seq, ids));
  internal bool HasPackReceipt(ulong seq) { lock (gate) return receiptPacks.ContainsKey(seq); }

  /// Every named pack consists entirely of proved replaced parts, under the current brain key. Missing receipts,
  /// partial packs, mixed domains, refused records and set-aside sequences never become reclaimable evidence.
  public IReadOnlyList<ulong> ProjectSpaceNames(IReadOnlyList<CloudSpaceFile> files, ulong through, IReadOnlySet<ulong>? setAside = null, int? keyEpoch = null)
  {
    lock (gate)
    {
      var replaced = new HashSet<string>(StringComparer.Ordinal); var stayingEverywhere = new HashSet<string>(StringComparer.Ordinal);
      foreach (var file in files)
      {
        var whole = -1;
        for (var i = 0; i < file.Versions.Count; i++)
        {
          var version = file.Versions[i];
          if (version.Count > 0 && version.All(id => receipts.TryGetValue(id, out var seq) && seq <= through)) { whole = i; break; }
        }
        if (whole < 0) { stayingEverywhere.UnionWith(file.Versions.SelectMany(version => version)); continue; }
        var staying = file.Versions.Take(whole + 1).SelectMany(version => version).ToHashSet(StringComparer.Ordinal);
        stayingEverywhere.UnionWith(staying);
        foreach (var id in file.Versions.Skip(whole + 1).SelectMany(version => version)) if (!staying.Contains(id)) replaced.Add(id);
      }
      replaced.ExceptWith(stayingEverywhere);
      return receiptPacks.Where(row => row.Key <= through && setAside?.Contains(row.Key) != true
        && row.Value.Descriptor is { StorageClass: "brain", Purpose: "brain", Domains.Count: 1 } descriptor
        && descriptor.Domains[0] == "project-folders" && (keyEpoch is null || descriptor.KeyEpoch == keyEpoch)
        && row.Value.OpIds.Count > 0 && row.Value.OpIds.All(id => replaced.Contains(id) && !outboxAt.ContainsKey(id) && receipts.GetValueOrDefault(id) == row.Key
          && !metadata.ContainsKey(CloudSyncEngine.RefusedRecordPrefix + id))).Select(row => row.Key).ToArray();
    }
  }
}
