namespace TerminalDeck.Core.Cloud;

/// Only name verdicts are reused. Every read, arrival and write still checks the current receiving path and links.
internal sealed class CloudBootFilesNameCache
{
  private sealed record Source(string Root, Dictionary<(CloudBootFilesPlaceKind Kind, string Path), CloudBootFilesRefusal?> Answers);
  private readonly Dictionary<string, Source> sources = new(StringComparer.Ordinal);
  private string? rules;
  internal long Checks { get; private set; }

  internal void Prepare(IReadOnlyDictionary<string, string> places, string ruleMark)
  {
    if (rules != ruleMark) { sources.Clear(); rules = ruleMark; }
    foreach (var id in sources.Keys.Where(id => !places.ContainsKey(id)).ToArray()) sources.Remove(id);
    foreach (var (id, root) in places)
      if (!sources.TryGetValue(id, out var old) || old.Root != root) sources[id] = new(root, []);
  }

  internal Func<string, CloudBootFilesRefusal?> ForSource(string source, CloudBootFilesPlaceKind kind) => path =>
  {
    var answers = sources[source].Answers;
    if (answers.TryGetValue((kind, path), out var known)) return known;
    Checks++;
    var verdict = CloudBootFilesFormat.Refusal(kind, path);
    // Excluded names can be unbounded even though the travelling list is bounded.
    if (answers.Count < CloudBootFilesFormat.MaximumFilesPerPlace * 4) answers[(kind, path)] = verdict;
    return verdict;
  };
}
