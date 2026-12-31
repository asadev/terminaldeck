using System.Security.Cryptography;

namespace TerminalDeck.Core.Cloud;

/// Device-local holding only. The wire always asks CloudSecretRecord.Payload for the verified whole record.
internal sealed class CloudSecretsKeptParts(string folder, CloudSecretsStoreKeys keys)
{
  private static bool PartName(string name) => name.Length == 64 && name.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');
  private string PathFor(string name)
  {
    if (!PartName(name)) throw new CloudFailure("invalid_request");
    if (Directory.Exists(folder) && new DirectoryInfo(folder).LinkTarget is not null) throw new CloudFailure("unavailable");
    return Path.Combine(folder, name + ".sealed");
  }
  internal CloudSecretRecord Read(CloudJson value)
  {
    if (value is not CloudJson.Object reference || reference["localPart"]?.AsString is not { } part) return CloudSecretRecord.FromJson(value);
    var header = CloudSecretRecord.FromJson(value);
    var digest = CloudFields.Text(reference, "localHash");
    _ = PathFor(part);
    return header.InHolding(reference, this, () =>
    {
      var file = PathFor(part);
      var info = new FileInfo(file);
      if (!info.Exists || info.LinkTarget is not null || info.Length > CloudPackFormat.MaximumPlainChunkBytes) throw new CloudFailure("unavailable");
      var bytes = CloudSecretsLocalSeal.Open(File.ReadAllBytes(file), keys.Local);
      if (CloudBytes.Sha256Hex(bytes) != digest) throw new CloudFailure("checksum_mismatch");
      var whole = CloudSecretRecord.FromJson(CloudJson.Parse(bytes));
      if (whole.SourceId != header.SourceId || whole.RecordId != header.RecordId || whole.Domain != header.Domain) throw new CloudFailure("checksum_mismatch");
      return whole.Payload;
    });
  }
  internal CloudJson Write(CloudSecretRecord record)
  {
    if (record.HoldingOwner == this && record.HoldingReference is { } existing
      && existing["recordId"]?.AsString == record.RecordId && existing["sourceId"]?.AsString == record.SourceId && existing["domain"]?.AsString == record.Domain) return existing;
    if (record.Domain != CloudSecretsDomains.Project || record.Payload is not CloudJson.Object payload || payload["data"]?.AsString is not { Length: >= 1024 }) return record.ToJson();
    var bytes = record.Canonical();
    var part = keys.Shared([.. "holding-item\n"u8, .. bytes]);
    var path = PathFor(part);
    Directory.CreateDirectory(folder);
    if (File.Exists(path))
    {
      if (new FileInfo(path).LinkTarget is not null) throw new CloudFailure("unavailable");
      if (!CloudSecretsLocalSeal.Open(File.ReadAllBytes(path), keys.Local).AsSpan().SequenceEqual(bytes)) throw new CloudFailure("checksum_mismatch");
    }
    else
    {
      new CloudFileSlot(path).Write(CloudSecretsLocalSeal.Seal(bytes, keys.Local));
      if (!CloudSecretsLocalSeal.Open(File.ReadAllBytes(path), keys.Local).AsSpan().SequenceEqual(bytes)) throw new CloudFailure("checksum_mismatch");
    }
    // Old readers keep the complete local rules/Bin and can refill an ordinary head from its project file.
    // The explicit whole-form file restores the exact old representation before a downgrade.
    return new CloudJson.Object(record.ToJson().Without("payload").Members.Concat(CloudJson.Obj(
      ("payload", new CloudJson.Object(payload.Without("data").Members.Append(new("data", CloudJson.From(""))).ToArray())),
      ("localPart", CloudJson.From(part)), ("localHash", CloudJson.From(CloudBytes.Sha256Hex(bytes)))).Members).ToArray());
  }
  internal void DropUnused(IEnumerable<CloudSecretRecord> records)
  {
    if (!Directory.Exists(folder)) return;
    _ = PathFor(new string('0', 64));
    var kept = records.Where(r => r.HoldingOwner == this).Select(r => r.HoldingReference?["localPart"]?.AsString).OfType<string>().ToHashSet(StringComparer.Ordinal);
    foreach (var file in Directory.EnumerateFiles(folder, "*.sealed"))
    {
      var name = Path.GetFileNameWithoutExtension(file);
      if (PartName(name) && !kept.Contains(name) && new FileInfo(file).LinkTarget is null) File.Delete(file);
    }
  }
}
