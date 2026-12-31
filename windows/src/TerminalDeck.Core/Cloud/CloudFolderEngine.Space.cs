using System.Globalization;

namespace TerminalDeck.Core.Cloud;

public sealed partial class CloudFolderEngine
{
  private sealed record SpaceVersion(string Id, long At, long Bytes, string Hash, IReadOnlyList<string> Parents);

  internal IReadOnlyList<(string Path, CloudSpaceFile? File)> ReplacedProjectFiles(string? after, int limit)
  {
    var page = new List<(string, CloudSpaceFile?)>();
    foreach (var (path, current) in state.Files.Where(row => string.CompareOrdinal(row.Key, after ?? "") > 0)
      .OrderBy(row => row.Key, StringComparer.Ordinal).Take(limit))
    {
      CloudSpaceFile? file = null;
      if (!current.Archived && !current.Pending && !state.Journal.Any(version => version.Path == path && version.Seq > state.Cursor)
        && !state.Resources.Values.Any(version => version.Relative == path && version.Status == "waiting")
        && !state.Parts.Values.Any(part => part.Kind == "put" && !state.Resources.ContainsKey(part.Identity)
          && part.Identity.Split('\n') is [_, var key, _] && key == "file/" + sourceId + "/" + path))
      {
        var all = state.Journal.Where(version => version.Path == path && version.Kind == "put")
          .Select(version => new SpaceVersion(version.Version, version.CreatedAt, version.RawBytes, version.RawHash, version.Parents))
          .Concat(state.Resources.Values.Where(version => version.Relative == path && version.Kind == "put")
            .Select(version => new SpaceVersion(version.Version, version.CreatedAt, version.RawBytes, version.RawHash, version.Parents))).ToArray();
        var groups = all.GroupBy(version => version.Id).ToArray();
        var versions = groups.Select(group => group.First()).OrderByDescending(version => version.At).ToArray();
        var ids = versions.Select(version => version.Id).ToHashSet(StringComparer.Ordinal);
        // An uncertain order, a missing parent, a contradictory copy, or a current version with a known child is not
        // proof of replacement. Keep the whole path out, rather than guessing which older bytes may go.
        if (versions.Length > 1 && versions[0].Id == current.Version && versions[0].Hash == current.RawHash
          && versions.Select(version => version.At).Distinct().Count() == versions.Length
          && !versions.Any(version => version.Parents.Contains(current.Version))
          && versions.All(version => version.Parents.All(ids.Contains))
          && groups.All(group => group.All(version => version.At == group.First().At && version.Bytes == group.First().Bytes
            && version.Hash == group.First().Hash && version.Parents.SequenceEqual(group.First().Parents))))
          file = new(versions.Select(version => (IReadOnlyList<string>)Enumerable.Range(0, CloudMemoryFormat.PartCount(version.Bytes))
            .Select(index => CloudMemoryFormat.OperationId(version.Id + "\n" + index.ToString(CultureInfo.InvariantCulture))).ToArray()).ToArray());
      }
      page.Add((path, file));
    }
    return page;
  }
}
