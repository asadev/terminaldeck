using System.Globalization;

namespace TerminalDeck.Core.Cloud;

/// Metadata and event marks only: never opens a saved value. A lost watch disables skipping until the next owner.
internal sealed class CloudSecretsSourceMarks : IDisposable
{
  private readonly Dictionary<string, FileSystemWatcher> watches = new(StringComparer.OrdinalIgnoreCase);
  private readonly object gate = new();
  private long revision;
  private bool failed, disposed;
  internal void Invalidate() => Interlocked.Increment(ref revision);
  internal static string File(string path)
  {
    var item = new FileInfo(path);
    item.Refresh();
    return path + "|" + item.Exists + "|" + (item.Exists ? item.Length : 0).ToString(CultureInfo.InvariantCulture)
      + "|" + item.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture) + "|" + item.CreationTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture);
  }
  internal string? Roots(IEnumerable<string> roots)
  {
    lock (gate)
    {
      if (disposed) return null;
      var wanted = roots.Distinct(StringComparer.OrdinalIgnoreCase).ToHashSet(StringComparer.OrdinalIgnoreCase);
      foreach (var old in watches.Keys.Where(p => !wanted.Contains(p)).ToArray()) { watches[old].Dispose(); watches.Remove(old); Invalidate(); }
      foreach (var path in wanted.Where(p => !watches.ContainsKey(p)))
      {
        if (!Directory.Exists(path)) continue; // Root metadata still detects its arrival.
        FileSystemWatcher? made = null;
        try
        {
          made = new FileSystemWatcher(path) { IncludeSubdirectories = true,
            NotifyFilter = NotifyFilters.FileName | NotifyFilters.DirectoryName | NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.CreationTime };
          made.Changed += Changed; made.Created += Changed; made.Deleted += Changed; made.Renamed += Renamed; made.Error += Lost;
          made.EnableRaisingEvents = true; watches.Add(path, made); Invalidate();
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException or PlatformNotSupportedException
          or System.ComponentModel.Win32Exception or System.Security.SecurityException)
        { made?.Dispose(); failed = true; }
      }
      if (failed) return null;
      return Interlocked.Read(ref revision).ToString(CultureInfo.InvariantCulture) + "|" + string.Join("\n", wanted.Order(StringComparer.Ordinal).Select(p =>
      {
        var item = new DirectoryInfo(p); item.Refresh();
        return p + "|" + item.Exists + "|" + item.LastWriteTimeUtc.Ticks.ToString(CultureInfo.InvariantCulture);
      }));
    }
  }
  private void Changed(object sender, FileSystemEventArgs args) => Invalidate();
  private void Renamed(object sender, RenamedEventArgs args) => Invalidate();
  private void Lost(object sender, ErrorEventArgs args) { lock (gate) { failed = true; Invalidate(); } }
  public void Dispose()
  {
    lock (gate) { disposed = true; foreach (var watch in watches.Values) watch.Dispose(); watches.Clear(); }
  }
}
