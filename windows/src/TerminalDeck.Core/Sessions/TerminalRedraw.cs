using System.Globalization;
using System.Text;
using TerminalDeck.Core.Platform;

namespace TerminalDeck.Core.Sessions;

// A session must stay clean when a panel opens or closes, or the window changes its size (24 Dec).
//
// Proven with recordings of a real Claude Code behind Windows' own console host (build 19045):
// - Claude Code breaks every line itself, for the width it had, and draws only the rows of the screen again after a
//   new size. The console host first paints its old screen, cut again for the new size, and then what Claude drew.
//   The rows above keep their old breaks, and what was pushed up stays as a second copy, once for every size.
// - It draws as much of the conversation as the screen has rows, also through the console host: 1,000 rows took it
//   40 to 130 ms.
// So a new size is given in two steps: the new width on a very tall screen, then the real size. What Claude drew
// replaces the same stretch of the old text; what the drawing does not have stays as it was (TerminalRedrawText). The
// Mac does the same.
// - In its full-screen mode Claude Code keeps the conversation to itself: its box is on the last row of any screen, and
//   nothing goes into the terminal's history. The console host does not pass on that mode's own mark (?1049h), so it is
//   known by its drawing. Then the terminal holds the one screen, and history is only what was there before it.
public static partial class TerminalRedraw
{
  public const int MostRows = 1_000, MostCells = 250_000;
  // Longest wait for each of the two drawings (ms); together about a second.
  public const int TallCap = 900, RealCap = 400;

  // The one program known to draw its conversation again. Every other one gets its settled size and nothing else.
  public static bool Applies(string provider) => provider == "claude";
  // The tall screen for this size, or null when it would show no more than the real one.
  public static int? TallRows(TerminalSize size) => Math.Min(MostRows, MostCells / size.Columns) is var tall && tall > size.Rows ? tall : null;

  // Watches the output after a new size for the program's own drawing. The console host's repaint comes first, the
  // program's a moment later, each beginning at the top left corner; a newer console host sends the program's alone,
  // with the marks around it. Time is any millisecond clock.
  public sealed class Watch
  {
    private const string Home = "\u001b[H", Drawn = "\u001b[?2026l";
    private string tail = "";
    private int homes; private bool marked; private long latest, second;
    public void Feed(string text, long now)
    {
      latest = now; var seen = tail + text;
      for (var i = seen.IndexOf('\u001b'); i >= 0; i = i + 1 < seen.Length ? seen.IndexOf('\u001b', i + 1) : -1)
      {
        var here = seen.AsSpan(i);
        if (here.StartsWith(Home, StringComparison.Ordinal) || here.StartsWith("\u001b[1;1H", StringComparison.Ordinal)) { if (++homes == 2) second = now; }
        else if (homes > 0 && here.StartsWith(Drawn, StringComparison.Ordinal)) marked = true;
      }
      var cut = seen.LastIndexOf('\u001b');
      tail = cut >= 0 && seen.Length - cut < Drawn.Length && TerminalSheet.Sequence(seen, cut) < 0 ? seen[cut..] : "";
    }
    // The program drew, and its drawing is all here (it can go on printing, a timer for one).
    public bool Done(long now) => marked || homes >= 2 && (now - latest >= 30 || now - second >= 120);
    public bool Drew => marked || homes >= 2;
  }

  public sealed record Piece(string Text, TerminalSize Size);

  // The session's text before the new size, as the rows it left. Null when there is nothing to keep clean: the
  // program drew nothing yet.
  public sealed class Before
  {
    internal readonly List<TerminalSheet.Row> Rows = [];
    // How many of them had left the screen.
    internal int Past, End;
    internal List<int[]> Cut = [];
    private Piece[] pieces = [];
    // With what was printed after it, for the same size.
    internal Before With(string printed) => printed.Length == 0 ? this : Read([.. pieces[..^1], pieces[^1] with { Text = pieces[^1].Text + printed }]) ?? new();
    public static Before? Read(IReadOnlyList<Piece> pieces)
    {
      var before = new Before { pieces = [.. pieces] }; var blank = true;
      foreach (var piece in pieces)
      {
        var sheet = new TerminalSheet(piece.Size); sheet.Feed(piece.Text);
        var rows = sheet.Filled; before.Past = before.Rows.Count + Math.Min(rows.Count, sheet.Past);
        before.Rows.AddRange(rows); before.End = before.Past + piece.Size.Rows; blank = sheet.Blank;
        before.Cut = ReadCut(piece.Text, before.Cut);
      }
      return blank ? null : before;
    }
  }

  // The finished screen: older rows, the program's drawing, and the state its next output counts on. Null when the
  // program did not draw for the real size. `state`: what it switched on (TerminalModes). `rest`: a sequence cut off at
  // the end, to go in front of what follows. `overtaken`: what was printed for sizes that another one replaced before they
  // were finished, oldest first.
  public static string? Compose(Before before, TerminalSize size, int tall, string onTall, bool drewTall, string onReal, string state, out string rest, out Measure measure, IReadOnlyList<Piece>? overtaken = null, int mostBytes = SessionKeeper.MaximumReplayBytes)
  {
    rest = ""; measure = new(0, 0, 0, 0, false);
    var home = onReal.IndexOf("\u001b[H", StringComparison.Ordinal);
    var clear = onReal.IndexOf("\u001b[2J", StringComparison.Ordinal);
    if (home < 0 || clear >= 0 && clear < home) home = clear;
    if (home < 0) return null;
    // Output before the program's real drawing still belongs to the tall screen (the Mac's Drawing.realFrame).
    var mark = onReal.IndexOf("\u001b[?2026h", StringComparison.Ordinal);
    var frame = onReal.IndexOf("\u001b[H\u001b[2K", StringComparison.Ordinal);
    if (mark >= 0) home = mark;
    else if (frame >= 0) home = frame;
    // Judge the last wipe on the tall drawing first. A wipe with nothing behind it waits for the real drawing.
    var first = onTall + onReal[..home]; var second = onReal[home..];
    var old = new Letters(before.Rows, before.End);
    var cleared = false; var inReal = false;
    var wipedBefore = (overtaken ?? []).Any(p => Wipes(p.Text));
    if (wipedBefore || Wipes(first) || Wipes(second))
    {
      var last = first.LastIndexOf(Wipe, StringComparison.Ordinal); var aboveText = WithoutClear(last < 0 ? first : first[..last]);
      var knownScreen = new TerminalSheet(new(size.Columns, tall)); knownScreen.Feed(aboveText);
      var known = new Letters(knownScreen.Rows); if (Full(known)) known = null;
      var judged = new TerminalSheet(new(size.Columns, tall)); judged.Feed(first);
      var alone = last >= 0 && OnlyCodes(first[(last + Wipe.Length)..]);
      cleared = !alone && (last >= 0 || wipedBefore && drewTall) && Cleared(old, new(judged.Rows), known);
      if (!cleared && (alone || wipedBefore && !drewTall || Wipes(second)))
      {
        var realWipe = second.LastIndexOf(Wipe, StringComparison.Ordinal);
        if (realWipe < 0 || !OnlyCodes(second[(realWipe + Wipe.Length)..]))
        {
          var judgeReal = new TerminalSheet(size); judgeReal.Feed(second);
          inReal = cleared = Cleared(old, new(judgeReal.Rows), known);
        }
      }
    }
    if (!inReal)
    {
      first = LeaveOutWipes(first); second = second.Replace(Wipe, "", StringComparison.Ordinal);
    }
    var above = new TerminalSheet(new(size.Columns, tall)); above.Feed(first);
    var screen = new TerminalSheet(size) { Pen = above.Pen };
    rest = second[screen.Feed(second)..];
    var real = screen.Screen;
    IReadOnlyList<TerminalSheet.Row> drawn = drewTall && !inReal ? above.Filled : [];
    var upper = drawn.Take(Top(drawn, real)).ToList();
    var own = OwnScreen(before.Rows, drawn, upper, tall); if (own) upper.Clear();

    var paint = Lines(real, 0, real.Count, size.Columns); var history = new List<string>(); var cut = new List<int[]>();
    var fresh = new Letters([.. upper, .. real]); measure = measure with { Drawing = fresh.Count };
    if (own) { history = Lines(before.Rows, 0, before.Past, size.Columns); measure = measure with { Old = before.Rows.Count, Kept = before.Past }; }
    else if (!cleared)
    {
      void Keep(IReadOnlyList<TerminalSheet.Row> rows, List<Span> ranges) { foreach (var range in ranges) history.AddRange(Lines(rows, range.From, range.To, size.Columns)); }
      var laterRows = Later(before, overtaken is { Count: > 0 } ? overtaken[0] : new(drewTall ? onTall : onTall + onReal[..home], new(size.Columns, tall)));
      var later = laterRows == before.Rows ? old : new Letters(laterRows, Math.Max(laterRows.Count, tall));
      if (later == old || Added(old, later, fresh).Rows == 0)
      {
        var stays = Stays(later, fresh, before.Cut); Keep(laterRows, stays.Rows); cut = stays.Cut;
        measure = measure with { Old = later.Count, Kept = stays.Count, Copies = stays.Copies, Found = stays.Found };
      }
      else
      {
        var stays = Stays(old, fresh, before.Cut); Keep(before.Rows, stays.Rows); cut = stays.Cut; var added = Added(later, old, fresh); Keep(laterRows, added.Stays);
        measure = measure with { Old = old.Count + added.Rows, Kept = stays.Count + added.Stays.Sum(r => r.Count), Copies = stays.Copies, Found = stays.Found };
      }
    }
    history.AddRange(Lines(upper, 0, upper.Count, size.Columns));
    // The oldest lines go first when it is too much, with room left for what is printed next.
    var budget = mostBytes - mostBytes / 8 - paint.Sum(Bytes) - Encoding.UTF8.GetByteCount(state) - size.Rows;
    var memory = WriteCut(cut, Math.Min(7999, budget));
    var room = budget - Encoding.UTF8.GetByteCount(memory); var from = history.Count;
    while (from > 0 && room >= Bytes(history[from - 1])) room -= Bytes(history[--from]);
    var text = new StringBuilder("\u001b[m");
    for (var i = from; i < history.Count; i++) text.Append(history[i]).Append("\r\n");
    // All of the history goes up, so the screen begins at its own first row.
    text.Append('\n', size.Rows - 1).Append("\u001b[H").AppendJoin("\r\n", paint).Append(state);
    var (column, row, full) = screen.Cursor;
    if (full)
    {
      // The console host counts on the last column being just written: write it again.
      var cells = real[row].Cells; if (cells[column].Text == "") column--;
      text.Append(CultureInfo.InvariantCulture, $"\u001b[{row + 1};{column + 1}H").Append(cells[column].Style.Sgr).Append(cells[column].Text ?? " ");
    }
    else text.Append(CultureInfo.InvariantCulture, $"\u001b[{row + 1};{column + 1}H");
    return text.Append(screen.Pen.Sgr).Append(memory).ToString();
  }
  // The old screen with what was printed while the program had not drawn yet: it can have made its conversation shorter in
  // that time, so not all of it is in the drawing. (Text that came after a first tall drawing is not looked for: nothing
  // tells it from a list that shows more rows on a tall screen.)
  private static List<TerminalSheet.Row> Later(Before before, Piece waited)
  {
    if (Wipes(waited.Text)) return KeepingWipedText(before, waited);
    // The program's marked frame is a drawing, not new printing from the console host.
    var marked = waited.Text.IndexOf("\u001b[?2026h", StringComparison.Ordinal);
    var frame = waited.Text.IndexOf("\u001b[H\u001b[2K", StringComparison.Ordinal);
    var drawing = marked < 0 ? frame : frame < 0 ? marked : Math.Min(marked, frame);
    if (drawing >= 0) return drawing == 0 ? before.Rows : Later(before, waited with { Text = waited.Text[..drawing] });
    // Until the console host paints for the new size, it is printed on the old screen.
    var home = Home(waited.Text, 0); var later = before.With(home < 0 ? waited.Text : waited.Text[..home]); if (home < 0) return later.Rows;
    // Then the host paints that whole screen again, cut for the new size, and the program goes on there until it draws.
    var next = Home(waited.Text, home + 1); var sheet = new TerminalSheet(waited.Size); sheet.Feed(next < 0 ? waited.Text[home..] : waited.Text[home..next]);
    var old = new Letters(later.Rows); var painted = sheet.Filled; var letters = new Letters(painted); var box = letters.PaintedBox;
    ReadOnlySpan<int> shown = old.Part(new(old.Start(Math.Min(later.Past, old.Box)), old.Start(old.Box))), now = letters.Part(new(0, letters.Start(box)));
    // The text box as it was: on a wider screen the host writes the box's lines and the rows under them in one row.
    if (box < painted.Count && old.Box < old.Count) { painted = [.. painted.Take(box), .. later.Rows.Skip(old.Box)]; letters = new(painted); }
    // Nothing new on it: the rows as they were, not as the host cut them.
    var news = now.StartsWith(shown) ? now.Length > shown.Length : Added(letters, old, letters).Rows > 0;
    return news ? [.. later.Rows.Take(later.Past), .. painted] : later.Rows;
  }
  // Where the next painting begins: at the top left corner.
  private static int Home(string text, int from)
  {
    int a = text.IndexOf("\u001b[H", from, StringComparison.Ordinal), b = text.IndexOf("\u001b[1;1H", from, StringComparison.Ordinal);
    return a < 0 ? b : b < 0 ? a : Math.Min(a, b);
  }
  private static bool Wipes(string text) => text.Contains("\u001b[3J", StringComparison.Ordinal);
  private const string Wipe = "\u001b[3J";
  private static string WithoutClear(string text)
  {
    foreach (var code in new[] { "\u001b[2J", "\u001b[H", "\u001b[2J" }) if (text.EndsWith(code, StringComparison.Ordinal)) text = text[..^code.Length];
    return text;
  }
  private static bool ClearsScreen(string text, int at) => text[WithoutClear(text[..at]).Length..at].Contains("\u001b[2J", StringComparison.Ordinal) ||
    text.AsSpan(at + Wipe.Length).StartsWith("\u001b[2J", StringComparison.Ordinal) || text.AsSpan(at + Wipe.Length).StartsWith("\u001b[H\u001b[2J", StringComparison.Ordinal);
  private static bool OnlyCodes(string text)
  {
    for (var at = 0; at < text.Length;)
    {
      if (text[at] == '\u001b') { var end = TerminalSheet.Sequence(text, at); if (end < 0) return true; at = Math.Max(at + 1, end); }
      else if (text[at++] > ' ') return false;
    }
    return true;
  }
  private static string LeaveOutWipes(string text)
  {
    int at;
    while ((at = text.LastIndexOf(Wipe, StringComparison.Ordinal)) >= 0 && OnlyCodes(text[(at + Wipe.Length)..])) text = WithoutClear(text[..at]);
    at = text.LastIndexOf(Wipe, StringComparison.Ordinal);
    if (at >= 0 && ClearsScreen(text, at)) text = "\u001b[H\u001b[2J" + text[(at + Wipe.Length)..];
    return text.Replace(Wipe, "", StringComparison.Ordinal);
  }
  // A wipe used for the program's own drawing cannot erase what was just printed. Add only its new rows.
  private static List<TerminalSheet.Row> KeepingWipedText(Before before, Piece waited)
  {
    var parts = new List<string>(); int from = 0, at = 0;
    while ((at = waited.Text.IndexOf(Wipe, at, StringComparison.Ordinal)) >= 0)
    {
      if (ClearsScreen(waited.Text, at)) { parts.Add(WithoutClear(waited.Text[from..at])); from = at + Wipe.Length; }
      at += Wipe.Length;
    }
    parts.Add(waited.Text[from..]);
    var first = parts[0].Replace(Wipe, "", StringComparison.Ordinal);
    var later = Later(before, waited with { Text = first }); var rows = later;
    foreach (var part in parts.Skip(1))
    {
      var drawn = new TerminalSheet(waited.Size); drawn.Feed(part.Replace(Wipe, "", StringComparison.Ordinal));
      var fresh = drawn.Filled; var previous = new Letters(rows, before.End);
      var news = News(new(fresh, drawn.Past + waited.Size.Rows), previous);
      if (news.Count == 0) continue;
      var box = previous.Box;
      rows = [.. rows.Take(box), .. news.SelectMany(r => fresh.Skip(r.From).Take(r.Count))];
    }
    return rows;
  }
  private static bool Full(Letters rows) => Enumerable.Range(Math.Max(0, rows.Count - 3), Math.Min(3, rows.Count)).Any(r => !rows.Blank(r));
  // The session's first rows, no last text, no note or answer first, and nothing more on a full screen.
  private static bool Cleared(Letters old, Letters fresh, Letters? tall)
  {
    var shown = Enumerable.Range(0, fresh.Box).Where(r => !fresh.Empty(r)).ToArray(); var head = fresh.Head;
    if (shown.Length == 0) return fresh.Box == fresh.Count;
    var first = Enumerable.Range(head.From, head.Count).Where(r => !fresh.Empty(r)).Select(r => fresh.Part(fresh.Of(r)).ToArray()).ToArray();
    if (first.Length == 0) return false;
    var begins = first[0].AsSpan().StartsWith("ClaudeCodev".Select(c => (int)c).ToArray()) || new[] { old, tall }.Any(other =>
    {
      if (other is null || other.Head.Count < first.Length) return false;
      var theirs = Enumerable.Range(other.Head.From, other.Head.Count).Where(r => !other.Empty(r)).TakeLast(first.Length).ToArray();
      return theirs.Length == first.Length && theirs.Select((row, i) => other.Part(other.Of(row)).SequenceEqual(first[i])).All(same => same);
    });
    if (!begins || Full(fresh) && (fresh.Box == fresh.Count || shown.Any(r => !head.Has(r)))) return false;
    var next = shown.FirstOrDefault(r => fresh.IsMessage(r) && !fresh.IsStatus(r), -1);
    if (next >= 0 && (fresh.All[fresh.Starts[next]] != 0x276f || fresh.Part(fresh.Of(next)).StartsWith("❯/compact".Select(c => (int)c).ToArray()))) return false;
    var told = fresh.All.AsSpan(fresh.End(head.To - 1)); var asked = 0;
    for (var row = old.Box - 1; row >= 0 && asked < 10; row--)
    {
      if (old.Of(row).Count < Known.Least || old.IsStatus(row)) continue;
      asked++; if (told.IndexOf(old.Part(old.Of(row))) >= 0) return false;
    }
    return true;
  }
  // Replay is the Windows kept screen. An ignored control string carries its cut rows through the existing replay path.
  // Text readers remove control strings with TerminalReplayText. Keep this whole
  // string below the phone terminal's limit; forgetting an old cut can only duplicate a row.
  private const string CutMark = "\u001bP=terminaldeck-redraw;", CutEnd = "\u001b\\";
  private static string WriteCut(List<int[]> cut, int budget)
  {
    var rows = new List<string>(); var used = CutMark.Length + CutEnd.Length;
    for (var i = cut.Count - 1; i >= 0; i--)
    {
      var row = string.Join(',', cut[i].Select(c => c.ToString("X", CultureInfo.InvariantCulture)));
      var count = row.Length + (rows.Count > 0 ? 1 : 0);
      if (used + count > budget) break;
      rows.Add(row); used += count;
    }
    rows.Reverse(); return rows.Count == 0 ? "" : CutMark + string.Join('|', rows) + CutEnd;
  }
  private static List<int[]> ReadCut(string text, List<int[]> previous)
  {
    var at = text.LastIndexOf(CutMark, StringComparison.Ordinal);
    if (text.LastIndexOf(Wipe, StringComparison.Ordinal) > at) return [];
    if (at < 0) return previous;
    var end = text.IndexOf(CutEnd, at + CutMark.Length, StringComparison.Ordinal); if (end < 0) return [];
    var cut = new List<int[]>();
    foreach (var row in text[(at + CutMark.Length)..end].Split('|'))
    {
      var letters = new List<int>();
      foreach (var word in row.Split(','))
        if (int.TryParse(word, NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var code) && code is >= 0 and <= 0x10ffff) letters.Add(code); else return [];
      cut.Add([.. letters]);
    }
    return cut;
  }
  private static int Bytes(string line) => Encoding.UTF8.GetByteCount(line) + 2;
  private static List<string> Lines(IReadOnlyList<TerminalSheet.Row> rows, int from, int to, int width)
  {
    var lines = new List<string>();
    for (var i = from; i < to;)
    {
      var count = 1; while (i + count < to && rows[i + count].Continues && rows[i + count].Cells.Length == rows[i].Cells.Length) count++;
      lines.Add(TerminalSheet.Write(rows, i, count, width)); i += count;
    }
    return lines;
  }

  // The program has a full screen of its own (above). It drew down to the last row with nothing for a long stretch, or
  // what it drew above the real screen was never printed here.
  private static bool OwnScreen(IReadOnlyList<TerminalSheet.Row> oldRows, IReadOnlyList<TerminalSheet.Row> drawn, List<TerminalSheet.Row> upper, int tall)
  {
    if (drawn.Count < tall) return false;
    var empty = 0; foreach (var row in drawn) { empty = row.Text.Length == 0 ? empty + 1 : 0; if (empty >= 10) return true; }
    var old = new Letters(oldRows); var rows = new Letters(upper); int asked = 0, found = 0;
    for (var row = 0; row < upper.Count; row += Math.Max(1, upper.Count / 40))
    {
      var length = rows.End(row) - rows.Starts[row]; if (length < 12) continue;
      asked++; if (old.Holds(rows.All, rows.Starts[row], length)) found++;
    }
    // A table's cells are cut elsewhere at another width, so not every row is found.
    return asked > 0 && found * 4 < asked;
  }

  // How many rows of the tall drawing are above the real screen: where the two drawings are the same text.
  private static int Top(IReadOnlyList<TerminalSheet.Row> drawn, IReadOnlyList<TerminalSheet.Row> real)
  {
    var above = drawn.Select(r => r.Text).ToArray(); var here = real.Select(r => r.Text).ToArray();
    var end = Math.Max(0, above.Length - Array.FindLastIndex(here, t => t.Length > 0) - 1); var best = (Matches: 0, At: end);
    for (var at = Math.Max(0, above.Length - here.Length - 4); at <= above.Length; at++)
    {
      var matches = 0;
      for (var i = 0; i < here.Length && at + i < above.Length; i++) if (here[i].Length > 0 && here[i] == above[at + i]) matches++;
      if (matches > best.Matches) best = (matches, at);
    }
    return best.At;
  }

  // Where the fresh drawing begins on the old screen: how many of the old rows are above that. Both end with the same
  // text, so the drawing's length says where to look, and its first words where exactly. It says nothing about the rows
  // below: the program can have left some out (Stays). Found: the drawing's words are on the old screen; without them the
  // cut is only where its length says. As on the Mac.
  private static (int Keep, bool Found) Place(Letters fresh, Letters old)
  {
    var total = fresh.All.Length; if (total == 0) return (old.Count, false);
    var cut = Math.Max(0, old.All.Length - total); var known = false;
    // Its first rows, one by one, until one's words are found (a table's cells read in another order at another width).
    for (var row = 0; row < Math.Min(40, fresh.Count); row++)
    {
      if (fresh.Empty(row)) continue;
      var before = fresh.Starts[row]; var key = Math.Min(48, total - before);
      if (key < 16 && row > 0) break;
      var wanted = total - before; var found = -1;
      // A little new text can have come in between; a stretch that is on the old screen twice is longer.
      var latest = Math.Min(old.All.Length - Math.Min(wanted - wanted / 10, old.All.Length), old.All.Length - key);
      for (var at = latest; at >= Math.Max(0, old.All.Length - wanted * 3 - 20_000); at--)
      {
        if (!old.Same(at, fresh.All, before, key)) continue;
        if (found >= 0 && Math.Abs(old.All.Length - found - wanted) <= Math.Abs(old.All.Length - at - wanted)) break;
        found = at;
      }
      if (found < 0) continue;
      cut = Math.Max(0, found - before); known = true;
      // Rows above the match can read differently at another width (Claude Code's header shortens the folder's path):
      // the drawing begins where its own first row stands on the old screen.
      var top = 0; while (top < row && fresh.Empty(top)) top++;
      if (top < row && fresh.End(top) - fresh.Starts[top] is >= 12 and var length)
        for (var same = old.Count - 1; same >= 0; same--)
          if (old.Starts[same] < found && old.Starts[same] + before + 400 >= found && old.End(same) - old.Starts[same] == length && old.Same(old.Starts[same], fresh.All, fresh.Starts[top], length)) { cut = old.Starts[same]; break; }
      break;
    }
    if (cut <= 0) return (0, known);
    // A row the cut goes through stays: a few words twice rather than any lost.
    var keep = 0; while (keep < old.Count && (old.Starts[keep] < cut || old.Empty(keep))) keep++;
    // Rows without letters just above it (a table's edge, a blank row) stay too, but for those the drawing begins with.
    var edges = 0; while (edges < fresh.Count && fresh.Empty(edges)) edges++;
    while (edges > 0 && keep > 0 && old.Empty(keep - 1)) { keep--; edges--; }
    return (keep, known);
  }
}

// What a program switched on in its terminal (pasting, focus, mouse, keys, title), so that a finished screen can switch
// it on again. Fed with everything it prints from the start.
public sealed class TerminalModes
{
  private readonly SortedDictionary<int, bool> on = [];
  private readonly List<string> keys = [];
  private string title = "", cursor = "", others = "", tail = "";
  public bool WholeScreen { get; private set; }
  public void Scan(string text)
  {
    text = tail + text; tail = "";
    for (var i = text.IndexOf('\u001b'); i >= 0;)
    {
      var end = TerminalSheet.Sequence(text, i);
      if (end < 0) { if (text.Length - i <= 4096) tail = text[i..]; return; }
      Read(text[i..end]); i = end < text.Length ? text.IndexOf('\u001b', end) : -1;
    }
  }
  private void Read(string sequence)
  {
    if (sequence == "\u001bc") { on.Clear(); keys.Clear(); cursor = others = ""; WholeScreen = false; return; }
    if (sequence.StartsWith("\u001b]0;", StringComparison.Ordinal) || sequence.StartsWith("\u001b]2;", StringComparison.Ordinal)) { title = sequence; return; }
    if (sequence.Length < 4 || sequence[1] != '[') return;
    var body = sequence[2..^1];
    switch (sequence[^1])
    {
      case 'h' or 'l' when body[0] == '?':
        foreach (var part in body[1..].Split(';'))
          if (int.TryParse(part, out var mode))
          {
            if (mode is 47 or 1047 or 1049) WholeScreen = sequence[^1] == 'h';
            // Not a mode to go back to: a frame's own marks, and the console host's own way of sending keys.
            else if (mode is not (2026 or 9001 or 1048)) on[mode] = sequence[^1] == 'h';
          }
        break;
      case 'u' when body[0] == '>': keys.Add(sequence); if (keys.Count > 32) keys.RemoveAt(0); break;
      case 'u' when body[0] == '=': if (keys.Count > 0) keys.RemoveAt(keys.Count - 1); keys.Add("\u001b[>" + body[1..].Split(';')[0] + "u"); break;
      case 'u' when body[0] == '<':
        var gone = int.TryParse(body.AsSpan(1), out var count) ? count : 1;
        keys.RemoveRange(Math.Max(0, keys.Count - gone), Math.Min(keys.Count, Math.Max(0, gone))); break;
      case 'm' when body[0] == '>': others = sequence; break;
      case 'q' when body[^1] == ' ': cursor = sequence; break;
    }
  }
  public string Bytes => title + string.Concat(on.Select(m => "\u001b[?" + m.Key.ToString(CultureInfo.InvariantCulture) + (m.Value ? "h" : "l"))) + others + string.Concat(keys) + cursor;
}
