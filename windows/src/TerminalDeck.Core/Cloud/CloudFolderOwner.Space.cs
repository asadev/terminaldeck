namespace TerminalDeck.Core.Cloud;

public sealed partial class CloudFolderOwner
{
  /// A bounded, stable path page. Pending arrivals/deletes/local marks never name an older version for reclamation.
  public async Task<CloudSpaceFilePage> ReplacedProjectFilesAsync(string? after, int limit, CancellationToken ct = default)
  {
    if (Profile.Domain != CloudFileKind.ProjectFolders.Domain || limit is < 1 or > 512) throw new CloudFailure("invalid_request");
    await busy.WaitAsync(ct);
    try
    {
      var page = Core().ReplacedProjectFiles(after, limit);
      var files = page.Where(row => row.File is not null && !state.Arrived.Contains(row.Path)
        && !state.ArrivalVersions.Values.Any(arrival => arrival.Path == row.Path) && !state.Gone.ContainsKey(row.Path)
        && !Book.Heads.ContainsKey(row.Path) && !Book.Applying.Contains(row.Path) && !Book.Sending.ContainsKey(row.Path)
        && DeleteState().Mark(row.Path) is null).Select(row => row.File!).ToArray();
      return new(files, page.Count == limit ? page[^1].Path : null, SpaceRevision);
    }
    finally { busy.Release(); }
  }
}
