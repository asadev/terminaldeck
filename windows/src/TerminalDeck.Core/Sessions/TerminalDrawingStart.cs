namespace TerminalDeck.Core.Sessions;

/// Recognise a home redraw even when its first escape sequence spans pipe reads.
/// Conhost can print the first row before its erase; the known redraw owner must
/// retain the page before that row or the following numeric prose is overwritten.
/// Only a bounded possible prefix waits; ordinary output passes immediately.
public sealed class TerminalDrawingStart
{
  private static readonly string[] Starts = ["\u001b[H", "\u001b[1;1H"];
  private string prefix = "";
  private string markTail = "";
  private bool synchronized;
  public (string Plain, string? Drawing) Read(string text)
  {
    var all = prefix.Length == 0 ? text : prefix + text; prefix = "";
    var at = Starts.Select(start => all.IndexOf(start, StringComparison.Ordinal)).Where(index => index >= 0).DefaultIfEmpty(-1).Min();
    if (at >= 0)
    {
      var plain = all[..at]; ScanMarks(plain);
      var drawing = (synchronized ? "\u001b[?2026h" : "") + all[at..];
      synchronized = false; markTail = "";
      return (plain, drawing);
    }
    var held = 0;
    foreach (var start in Starts)
      for (var count = Math.Min(start.Length - 1, all.Length); count > held; count--)
        if (all.AsSpan(all.Length - count).SequenceEqual(start.AsSpan(0, count))) { held = count; break; }
    if (held == 0) { ScanMarks(all); return (all, null); }
    prefix = all[^held..]; var passed = all[..^held]; ScanMarks(passed); return (passed, null);
  }
  private void ScanMarks(string text)
  {
    if (text.Length == 0) return;
    var seen = markTail + text;
    var opened = seen.LastIndexOf("\u001b[?2026h", StringComparison.Ordinal);
    var closed = seen.LastIndexOf("\u001b[?2026l", StringComparison.Ordinal);
    if (opened >= 0 || closed >= 0) synchronized = opened > closed;
    markTail = seen[^Math.Min(7, seen.Length)..];
  }
  public string Flush() { var text = prefix; prefix = markTail = ""; synchronized = false; return text; }
  /// The helper's explicit row erases distinguish its tall layout from an overflowing real-size print.
  public static int ErasedRows(string text)
  {
    var rows = 0;
    for (var at = 0; (at = text.IndexOf("\u001b[2K", at, StringComparison.Ordinal)) >= 0; at += 4) rows++;
    return rows;
  }
}
