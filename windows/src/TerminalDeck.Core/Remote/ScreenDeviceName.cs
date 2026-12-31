using System.Globalization;

namespace TerminalDeck.Core.Remote;

public static class ScreenDeviceName
{
  public static string Fit(string name, double available, Func<string, double> measure, IReadOnlyList<string> peers)
  {
    var shown = Fit(name, available, measure);
    if (!double.IsFinite(available) || available <= 0 || shown == name || !peers.Any(other => other != name)) return shown;
    var elements = StringInfo.ParseCombiningCharacters(name);
    var tail = 1;
    foreach (var other in peers.Where(other => other != name))
    {
      var theirs = StringInfo.ParseCombiningCharacters(other); var shared = 0;
      while (shared < Math.Min(elements.Length, theirs.Length))
      {
        var ownFrom = elements[elements.Length - shared - 1]; var ownTo = shared == 0 ? name.Length : elements[elements.Length - shared];
        var theirFrom = theirs[theirs.Length - shared - 1]; var theirTo = shared == 0 ? other.Length : theirs[theirs.Length - shared];
        if (!name.AsSpan(ownFrom, ownTo - ownFrom).SequenceEqual(other.AsSpan(theirFrom, theirTo - theirFrom))) break;
        shared++;
      }
      tail = Math.Max(tail, shared + 1);
    }
    if (tail >= elements.Length) return shown;
    var suffix = name[elements[elements.Length - tail]..];
    string Candidate(int left) => name[..elements[left]] + "…" + suffix;
    if (measure(Candidate(0)) > available) return shown;
    var low = 0; var high = elements.Length - tail - 1;
    while (low < high) { var middle = (low + high + 1) / 2; if (measure(Candidate(middle)) <= available) low = middle; else high = middle - 1; }
    return Candidate(low);
  }
  // Keep both the shared model name and the distinguishing device suffix.
  // The view supplies its real font measurement in layout pixels.
  public static string Fit(string name, double available, Func<string, double> measure)
  {
    if (!double.IsFinite(available) || available <= 0) return "";
    if (measure(name) <= available) return name;
    if (measure("…") > available) return "";
    var elements = StringInfo.ParseCombiningCharacters(name);
    string Candidate(int keep)
    {
      var start = (keep + 1) / 2;
      var end = keep / 2;
      return name[..elements[start]] + "…" + (end == 0 ? "" : name[elements[elements.Length - end]..]);
    }
    var low = 0; var high = elements.Length - 1;
    while (low < high)
    {
      var middle = (low + high + 1) / 2;
      if (measure(Candidate(middle)) <= available) low = middle;
      else high = middle - 1;
    }
    return elements.Length == 0 ? "" : Candidate(low);
  }
}
