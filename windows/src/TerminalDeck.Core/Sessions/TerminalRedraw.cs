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
  public static bool Applies(string provider, string replay, TerminalSize size, TerminalModes modes)
  {
    if (Applies(provider)) return true;
    if (provider != "shell") return false;
    if (!modes.FocusReporting) return false;
    var sheet = new TerminalSheet(size); sheet.Feed(replay); var rows = new Letters(sheet.Rows);
    var draft = rows.Draft; var cursor = sheet.Past + sheet.Cursor.Row;
    return draft.Count > 0 && draft.Has(cursor);
  }
  // The tall screen for this size, or null when it would show no more than the real one.
  public static int? TallRows(TerminalSize size) => Math.Min(MostRows, MostCells / size.Columns) is var tall && tall > size.Rows ? tall : null;

  // Watches the output after a new size for the program's own drawing. The console host's repaint comes first, the
  // program's a moment later, each beginning at the top left corner; a newer console host sends the program's alone,
  // with the marks around it. Time is any millisecond clock.
  public sealed class Watch
  {
    private const string Home = "\u001b[H", Drawn = "\u001b[?2026l";
    private string tail = "";
    private int homes, letters; private bool marked, opened, nativePaint; private long latest, second, markedAt, nativeAt;
    private readonly int enough;
    public Watch(int enough = 1) { this.enough = Math.Max(1, enough); }
    public void Feed(string text, long now)
    {
      latest = now; var seen = tail + text;
      var at = 0;
      for (; at < seen.Length; at++)
      {
        if (seen[at] != '\u001b')
        { if (seen[at] > ' ' && seen[at] is not (>= '\u2500' and <= '\u259f')) letters++; continue; }
        var end = TerminalSheet.Sequence(seen, at); if (end < 0) break;
        var code = seen.AsSpan(at, end - at);
        if (code.SequenceEqual("\u001b[?2026h")) { homes = letters = 0; marked = nativePaint = false; opened = true; }
        else if (code.SequenceEqual(Home) || code.SequenceEqual("\u001b[1;1H")) { if (++homes == 2) { second = now; letters = 0; } if (nativePaint && homes == 1) nativeAt = now; }
        else if (code.SequenceEqual("\u001b[2J")) { letters = 0; marked = false; }
        else if (code.SequenceEqual(Drawn))
        {
          if (homes > 0) { marked = letters >= enough; if (marked) markedAt = now; }
          // Conhost can forward an empty pair, then paint its real page.
          else if (opened && letters == 0) nativePaint = true;
          opened = false;
        }
        at = Math.Max(at, end - 1);
      }
      tail = seen[at..];
    }
    // The program drew, and its drawing is all here (it can go on printing, a timer for one).
    public bool Done(long now) => marked || Drew &&
      (now - latest >= 30 || homes >= 2 && now - second >= 120 || nativePaint && now - nativeAt >= 120);
    // Windows may emit the synchronized-end mark before its remaining console
    // paint. Allow that tail to arrive, retaining the existing bounded wait for
    // programs whose timers continue printing.
    public bool Settled(long now) => Done(now) &&
      (now - latest >= 30 || marked && now - markedAt >= 120 || homes >= 2 && now - second >= 120 || nativePaint && now - nativeAt >= 120);
    public bool Drew => letters >= enough && (marked || homes >= 2 || nativePaint && homes > 0);
  }

  public sealed record Piece(string Text, TerminalSize Size, bool Drawing = false, bool Superseded = false);
  public static int MinimumDrawingLetters(Before before) => Math.Max(1, Math.Min(120, new Letters(before.Rows).All.Length));
  public static bool PaintComplete(Before before, TerminalSize size, string text)
  {
    if (new Letters(before.Rows).Draft.Count == 0) return true;
    var sheet = new TerminalSheet(size); sheet.Feed(text);
    var prompt = new Letters(sheet.Rows).Draft;
    return prompt.Count > 0 && prompt.Has(sheet.Past + sheet.Cursor.Row);
  }

  // The session's text before the new size, as the rows it left. Null when there is nothing to keep clean: the
  // program drew nothing yet.
  public sealed class Before
  {
    internal readonly List<TerminalSheet.Row> Rows = [];
    // How many of them had left the screen.
    internal int Past, End;
    internal List<int[]> Cut = [];
    private Piece[] pieces = [];
    private List<TerminalSheet.Row>? prefix;
    // With what was printed after it, for the same size.
    internal Before With(string printed)
    {
      if (printed.Length == 0) return this;
      if (prefix is null) return ReadRaw([.. pieces[..^1], pieces[^1] with { Text = pieces[^1].Text + printed }]) ?? this;
      var next = pieces[^1] with { Text = pieces[^1].Text + printed };
      var sheet = new TerminalSheet(next.Size); sheet.Feed(next.Text);
      if (sheet.Blank) return this;
      return From(prefix, sheet, next);
    }
    internal static Before From(List<TerminalSheet.Row> prefix, TerminalSheet sheet, Piece active)
    {
      var before = new Before { prefix = prefix, pieces = [active], Past = prefix.Count + sheet.Past, End = prefix.Count + sheet.Past + active.Size.Rows };
      before.Rows.AddRange(prefix); before.Rows.AddRange(sheet.Filled); return before;
    }
    public static Before? Read(IReadOnlyList<Piece> pieces)
    {
      Before? before = null;
      foreach (var piece in pieces)
      {
        if (piece.Drawing && !piece.Text.Contains("\u001b[?2026h", StringComparison.Ordinal) && before is not null)
        { before = MergeDrawing(before, piece); continue; }
        var first = true;
        foreach (var part in MarkedPieces(piece))
        {
          var drawing = part.Drawing && Home(part.Text, 0) >= 0;
          if (drawing && before is not null) before = MergeDrawing(before, part);
          else if (first) before = ReadRaw([.. (before?.pieces ?? []), part]) ?? before;
          else before = before?.With(part.Text) ?? ReadRaw([part]);
          first = false;
        }
      }
      return before;
    }
    private static Before? ReadRaw(IReadOnlyList<Piece> pieces)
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
  public static string? Compose(Before before, TerminalSize size, int tall, string onTall, bool drewTall, string onReal, string state, out string rest, out Measure measure, IReadOnlyList<Piece>? overtaken = null, int mostBytes = SessionKeeper.MaximumReplayBytes, int? minimumLetters = null)
    => Compose(before, size, tall, onTall, drewTall, onReal, state, out rest, out measure, overtaken, mostBytes, minimumLetters, asks: true);
  private static string? Compose(Before before, TerminalSize size, int tall, string onTall, bool drewTall, string onReal, string state, out string rest, out Measure measure, IReadOnlyList<Piece>? overtaken, int mostBytes, int? minimumLetters, bool asks)
  {
    rest = ""; measure = new(0, 0, 0, 0, false);
    var home = Home(onReal, 0);
    var clear = onReal.IndexOf("\u001b[2J", StringComparison.Ordinal);
    if (home < 0 || clear >= 0 && clear < home) home = clear;
    if (home < 0)
    {
      measure = measure with { Complete = false };
      if (!drewTall && onTall.Length == 0 && onReal.Length > 0 && !OnlyCodes(onReal)) return null;
      var readable = Printed(before, [.. (overtaken ?? []), new(onTall + onReal, new(size.Columns, tall))], out _, keepLastDrawing: drewTall);
      return Readable(readable, size, state, mostBytes: mostBytes);
    }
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
    var tallPaint = first;
    if (drewTall && onTall.LastIndexOf("\u001b[?2026h\u001b[?2026l", StringComparison.Ordinal) is var nativeMark && nativeMark >= 0 &&
        Home(onTall, nativeMark + 16) is var nativeHome && nativeHome >= 0)
      // The host's older buffer precedes this actual page. It remains evidence
      // of printing below, but it must not become the page's drawn scrollback.
      tallPaint = onTall[nativeHome..];
    var above = new TerminalSheet(new(size.Columns, tall)); above.Feed(tallPaint);
    var screen = new TerminalSheet(size) { Pen = above.Pen };
    rest = second[screen.Feed(second)..];
    var real = screen.Screen;
    var printing = (overtaken ?? []).Select(p => p with { Superseded = true }).Append(new Piece(onTall + onReal[..home], new(size.Columns, tall))).ToArray();
    var current = Printed(before, printing, out var clearedWhilePrinting);
    cleared |= clearedWhilePrinting;
    var realLetters = new Letters(real);
    var opened = second.LastIndexOf("\u001b[?2026h", StringComparison.Ordinal) > second.LastIndexOf("\u001b[?2026l", StringComparison.Ordinal);
    // A frame mark, a wipe and two home moves are not words. An unfinished marked frame is never a finished screen.
    // The bounded tail also permits a genuine /clear, whose complete first page is deliberately shorter.
    // A very low pane cannot hold 120 letters. Its real drawing needs half the visible tail of the completed tall one,
    // the same rule as the Mac. Without that known page, require the earlier screen's bounded amount of text.
    var prompt = new Letters(screen.Rows).Draft;
    var shortenedPage = drewTall && !inReal && prompt.Count > 0 && prompt.Has(screen.Past + screen.Cursor.Row) && IsShortened(above.Filled, real, size.Rows);
    // A complete shorter conversation has fewer words than the tall page it replaced. Its own first rows and the
    // final cursor in its prompt identify that page; the old tall-tail count cannot decide whether it has finished.
    var expected = drewTall && !shortenedPage ? new Letters(above.Filled.TakeLast(size.Rows).ToList()).All.Length / 2 : MinimumDrawingLetters(current);
    var enough = Math.Max(Math.Min(40, MinimumDrawingLetters(current)), minimumLetters ?? expected); measure = measure with { MinimumLetters = enough };
    var clearPage = cleared && Cleared(new(current.Rows, current.End), new(screen.Rows), null);
    if (opened || realLetters.All.Length < (clearPage ? 1 : Math.Max(1, enough)))
    {
      measure = measure with { Complete = false };
      // The real page may still be empty after its wipe. The completed tall
      // page is known readable and can contain words printed since the base.
      var readable = drewTall ? Printed(before, printing, out _, keepLastDrawing: true) : current;
      return Readable(readable, size, state, mostBytes: mostBytes);
    }
    IReadOnlyList<TerminalSheet.Row> drawn = drewTall && !inReal ? above.Filled : [];
    var realPast = screen.Filled.Take(screen.Past).ToList();
    var overflow = realPast.Any(row => row.Written > 0) && (!drewTall || realPast.Count >= size.Rows);
    var top = Top(drawn, real); var upper = overflow ? realPast : drawn.Take(top).ToList();
    var own = OwnScreen(before.Rows, drawn, upper, tall); if (own) upper.Clear();

    var shortened = !cleared && drewTall && IsShortened(drawn, real, size.Rows);
    // Its two drawings do not tell how they belong together: whoever has the program asks it for both once more. All of the
    // conversation it has by then is in the first of them.
    var isDoubtful = asks && !shortened && !cleared && drewTall && !own && !overflow && Full(realLetters) && !GoesOn(realLetters, new(drawn), top);
    if (shortened || isDoubtful)
    {
      // First preserve the tall page as earlier text; then compare the shorter complete page with that result.
      var tail = drawn.TakeLast(size.Rows - 1).ToList();
      var shown = "\u001b[?2026h\u001b[H\u001b[2J" + string.Join("\r\n", Lines(tail, 0, tail.Count, size.Columns)) + "\u001b[?2026l";
      var middle = Compose(before, size, tall, first, true, shown, state, out _, out _, overtaken, mostBytes, null, asks: false);
      if (middle is not null && Before.Read([new(middle, size)]) is { } earlier)
      {
        if (isDoubtful) measure = measure with { Again = earlier };
        else
        {
          RemoveDrawingHead(earlier, drawn);
          return Compose(earlier, size, tall, "", false, second, state, out rest, out measure, mostBytes: mostBytes);
        }
      }
    }

    var paint = Lines(real, 0, real.Count, size.Columns); var history = new List<string>(); var cut = new List<int[]>();
    var fresh = new Letters([.. upper, .. real]); measure = measure with { Drawing = fresh.Count };
    if (own) { history = Lines(before.Rows, 0, before.Past, size.Columns); measure = measure with { Old = before.Rows.Count, Kept = before.Past }; }
    else
    {
      void Keep(IReadOnlyList<TerminalSheet.Row> rows, List<Span> ranges, (int Row, int Letters)? part = null) { foreach (var range in ranges) history.AddRange(Lines(rows, range.From, range.To, size.Columns, part)); }
      // Every wait belongs to the same transaction, in order. A completed intermediate drawing is not new printing.
      var laterRows = current.Rows;
      var later = laterRows == before.Rows ? old : new Letters(laterRows, Math.Max(laterRows.Count, tall));
      if (cleared)
      {
        if (clearedWhilePrinting)
        {
          var added = Added(later, new Letters([]), fresh); Keep(laterRows, added.Stays);
          measure = measure with { Old = added.Rows, Kept = added.Stays.Sum(r => r.Count) };
        }
      }
      else if (later == old || Added(later, old, fresh).Rows == 0)
      {
        var stays = Stays(old, fresh, before.Cut); Keep(before.Rows, stays.Rows, stays.Part); cut = stays.Cut;
        measure = measure with { Old = old.Count, Kept = stays.Count, Copies = stays.Copies, Found = stays.Found };
      }
      else if (Added(old, later, fresh).Rows == 0)
      {
        var stays = Stays(later, fresh, current.Cut.Count > 0 ? current.Cut : before.Cut); Keep(laterRows, stays.Rows, stays.Part); cut = stays.Cut;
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
  private static Before Printed(Before before, IEnumerable<Piece> pieces, out bool cleared, bool keepLastDrawing = false)
  {
    var current = before; Before? latestDrawing = null; cleared = false; var wiped = false;
    foreach (var waited in pieces.SelectMany(MarkedPieces))
    {
      wiped |= Wipes(waited.Text);
      var open = waited.Text.LastIndexOf("\u001b[?2026h", StringComparison.Ordinal) > waited.Text.LastIndexOf("\u001b[?2026l", StringComparison.Ordinal);
      if (open && waited.Superseded)
      {
        // This size was replaced, so its unfinished page will not arrive. Its written cells are still evidence of
        // printing, never evidence that the person cleared the conversation. Keep new cells against the old page.
        current = MergeDrawing(latestDrawing ?? current, waited with { Text = waited.Text + "\u001b[?2026l" }, judgeClear: false); latestDrawing = null; continue;
      }
      if (!open && wiped)
      {
        var sheet = new TerminalSheet(waited.Size); sheet.Feed(waited.Text);
        if (Cleared(new(current.Rows, current.End), new(sheet.Rows), null))
        { current = Before.Read([waited]) ?? current; latestDrawing = null; cleared = true; wiped = false; continue; }
      }
      if (!open && (waited.Drawing || waited.Text.StartsWith("\u001b[?2026h", StringComparison.Ordinal)) && Home(waited.Text, 0) >= 0)
      {
        // The final tall frame is the drawing we compare with, not another batch of printing. Keep its cursor for
        // a following print; promote it only when a later frame overtakes it or genuinely new output follows it.
        if (latestDrawing is not null) current = latestDrawing;
        latestDrawing = MergeDrawing(current, waited);
        if (waited.Superseded) { current = latestDrawing; latestDrawing = null; }
        continue;
      }
      if (latestDrawing is null) current = LaterState(current, waited);
      else if (OnlyCodes(waited.Text)) latestDrawing = latestDrawing.With(waited.Text);
      else
      {
        var next = LaterState(latestDrawing, waited);
        if (Added(new(next.Rows, next.End), new(latestDrawing.Rows, latestDrawing.End), new Letters([])).Rows > 0)
        { current = next; latestDrawing = null; }
        else latestDrawing = next;
      }
    }
    return keepLastDrawing ? latestDrawing ?? current : current;
  }
  private static Before MergeDrawing(Before before, Piece drawing, bool judgeClear = true)
  {
    var text = drawing.Text;
    if (Home(text, 0) < 0) text = "\u001b[?2026h\u001b[H\u001b[2J" + text + "\u001b[?2026l";
    var opened = text.LastIndexOf("\u001b[?2026h", StringComparison.Ordinal) > text.LastIndexOf("\u001b[?2026l", StringComparison.Ordinal);
    if (opened) return before;
    var sheet = new TerminalSheet(drawing.Size); sheet.Feed(text);
    var fresh = new Letters(sheet.Filled, sheet.Past + drawing.Size.Rows); if (fresh.All.Length == 0) return before;
    var old = new Letters(before.Rows, before.End);
    if (judgeClear && Wipes(text) && Cleared(old, fresh, null)) return Before.Read([new(text, drawing.Size)]) ?? before;
    if (!judgeClear)
    {
      var retained = Before.From(before.Rows.Take(old.Box).ToList(), sheet, new(text, drawing.Size));
      retained.Cut = before.Cut; return retained;
    }
    var stays = Stays(old, fresh, before.Cut);
    // Keep earlier cells at their own width. Rendering them at this intermediate width would destroy their whole-row
    // identity (in particular the row beside a cut form) before the final comparison ever sees them.
    var prefix = new List<TerminalSheet.Row>();
    foreach (var range in stays.Rows)
    {
      for (var at = range.From; at < range.To; at++)
      {
        var row = before.Rows[at];
        if (stays.Part is { } part && part.Row == at) row = PrefixRow(row, part.Letters);
        if (at == range.From && row.Continues)
        {
          var first = new TerminalSheet.Row(row.Cells.Length); row.Cells.CopyTo(first.Cells, 0); prefix.Add(first);
        }
        else prefix.Add(row);
      }
    }
    var current = Before.From(prefix, sheet, new(text, drawing.Size)); current.Cut = stays.Cut; return current;
  }
  private static IEnumerable<Piece> MarkedPieces(Piece piece)
  {
    const string start = "\u001b[?2026h", end = "\u001b[?2026l";
    var from = 0;
    while (from < piece.Text.Length)
    {
      var next = piece.Text.IndexOf(start, from, StringComparison.Ordinal);
      var bare = BareFrame(piece.Text, from);
      if (bare is { } plain && (next < 0 || plain.Start < next))
      {
        if (plain.Start > from) yield return piece with { Text = piece.Text[from..plain.Start], Drawing = false };
        yield return piece with { Text = piece.Text[plain.Start..plain.End], Drawing = true }; from = plain.End; continue;
      }
      if (next < 0) { yield return piece with { Text = piece.Text[from..] }; yield break; }
      if (next > from) yield return piece with { Text = piece.Text[from..next] };
      var last = piece.Text.IndexOf(end, next + start.Length, StringComparison.Ordinal);
      if (last < 0) { yield return piece with { Text = piece.Text[next..] }; yield break; }
      last += end.Length; yield return piece with { Text = piece.Text[next..last], Drawing = true }; from = last;
    }
  }
  private static (int Start, int End)? BareFrame(string text, int from)
  {
    var first = text.IndexOf("\u001b[H\u001b[2K", from, StringComparison.Ordinal);
    var explicitHome = text.IndexOf("\u001b[1;1H\u001b[2K", from, StringComparison.Ordinal);
    if (first < 0 || explicitHome >= 0 && explicitHome < first) first = explicitHome;
    var wipe = text.IndexOf(Wipe, from, StringComparison.Ordinal);
    if (wipe >= 0)
    {
      var at = Math.Max(from, WithoutClear(text[..wipe]).Length);
      if (first < 0 || at < first) first = at;
    }
    if (first < 0) return null;
    var homes = 0;
    for (var at = first; at < text.Length; at++)
    {
      if (text[at] != '\u001b') continue;
      var end = TerminalSheet.Sequence(text, at); if (end < 0) return null;
      var code = text.AsSpan(at, end - at);
      if (code.SequenceEqual("\u001b[?2026h")) return null;
      if (code.SequenceEqual("\u001b[H") || code.SequenceEqual("\u001b[1;1H")) homes++;
      if (code.StartsWith("\u001b[") && code.EndsWith("A") && homes >= (wipe >= first && wipe < at ? 1 : 2)) return (first, end);
      at = Math.Max(at, end - 1);
    }
    return null;
  }
  public static string Readable(Before before, TerminalSize size, string state = "", IReadOnlyList<Piece>? printed = null, int mostBytes = SessionKeeper.MaximumReplayBytes)
  {
    var current = printed is null ? before : Printed(before, printed, out _);
    var text = string.Join("\r\n", Lines(current.Rows, 0, current.Rows.Count, size.Columns));
    var sheet = new TerminalSheet(size); sheet.Feed(text); var draft = new Letters(sheet.Rows).Draft;
    if (draft.Count > 0 && draft.From >= sheet.Past) text += $"\u001b[{draft.From - sheet.Past + 1};3H";
    var memory = WriteCut(current.Cut, Math.Min(7999, mostBytes - Encoding.UTF8.GetByteCount(text) - Encoding.UTF8.GetByteCount(state) - 3));
    return "\u001b[m" + text + state + memory;
  }
  private static bool IsShortened(IReadOnlyList<TerminalSheet.Row> drawn, IReadOnlyList<TerminalSheet.Row> real, int rows)
  {
    var below = new Letters(real); var name = Enumerable.Range(below.Head.From, below.Head.Count).FirstOrDefault(r => !below.Empty(r), -1);
    if (name < 0 || !(below.Frame is not null || below.Part(below.Of(name)).StartsWith(ClaudeCode))) return false;
    var above = new Letters(drawn); var end = drawn.Count; while (end > 0 && above.Blank(end - 1)) end--;
    // Not under the text box: his own status line there can read like the first row.
    var begin = Enumerable.Range(0, Math.Min(end, above.Box)).LastOrDefault(r => above.Part(above.Of(r)).SequenceEqual(below.Part(below.Of(name))), -1);
    return begin >= 0 ? end - begin > rows || HasOwn(above, new(begin, above.Box), below) : Full(above);
  }
  private static void RemoveDrawingHead(Before earlier, IReadOnlyList<TerminalSheet.Row> drawing)
  {
    // This is the head of the tall frame just written above, not a guessed heading in a person's message.
    // The complete shorter frame owns those session labels now. Remove one exact whole copy, nearest its own text.
    var known = new Letters(drawing); var head = known.Head;
    if (head.Count == 0) return;
    var wanted = known.Part(new(known.Start(head.From), known.Start(head.To))).ToArray(); if (wanted.Length == 0) return;
    var old = new Letters(earlier.Rows, earlier.End); var places = old.Places(wanted).Where(p => p.To <= old.Box).ToArray();
    if (places.Length == 0) return;
    var place = places[^1]; var from = place.From; var to = place.To;
    for (var row = head.From; row < head.To && known.Empty(row) && from > 0 && old.Empty(from - 1); row++) from--;
    for (var row = head.To - 1; row >= head.From && known.Empty(row) && to < old.Count && old.Empty(to); row--) to++;
    var removedPast = Math.Max(0, Math.Min(to, earlier.Past) - from); var height = earlier.End - earlier.Past;
    earlier.Rows.RemoveRange(from, to - from); earlier.Past -= removedPast; earlier.End = earlier.Past + height;
  }
  // The old screen with what was printed while the program had not drawn yet: it can have made its conversation shorter in
  // that time, so not all of it is in the drawing. (Text that came after a first tall drawing is not looked for: nothing
  // tells it from a list that shows more rows on a tall screen.)
  private static List<TerminalSheet.Row> Later(Before before, Piece waited)
    => LaterState(before, waited).Rows;
  private static Before LaterState(Before before, Piece waited)
  {
    if (waited.Text.Length == 0) return before;
    if (Wipes(waited.Text))
    {
      var page = new TerminalSheet(waited.Size); page.Feed(waited.Text); var pageBox = new Letters(page.Rows).Draft;
      if (Home(waited.Text, 0) >= 0 && pageBox.Count > 0 && pageBox.Has(page.Past + page.Cursor.Row)) return MergeDrawing(before, waited);
      var rows = KeepingWipedText(before, waited);
      // Keep the earlier words at their own width, then put the cursor back in the prompt.
      var columns = Math.Max(waited.Size.Columns, rows.Count == 0 ? 1 : rows.Max(r => r.Cells.Length));
      var replay = string.Join("\r\n", Lines(rows, 0, rows.Count, columns));
      var keptLetters = new Letters(rows); var prompt = keptLetters.Draft;
      if (prompt.Count > 0) replay += $"\u001b[{prompt.From + 1};3H";
      return Before.Read([new(replay, new(columns, Math.Max(rows.Count + 1, waited.Size.Rows)))]) ?? before;
    }
    // The program's marked frame is a drawing, not new printing from the console host.
    var marked = waited.Text.IndexOf("\u001b[?2026h", StringComparison.Ordinal);
    var frame = waited.Text.IndexOf("\u001b[H\u001b[2K", StringComparison.Ordinal);
    var drawing = marked < 0 ? frame : frame < 0 ? marked : Math.Min(marked, frame);
    if (drawing >= 0)
    {
      var previous = drawing == 0 ? before : LaterState(before, waited with { Text = waited.Text[..drawing] });
      // Printing after a marked drawing still belongs to this wait, including a shortening in the same read.
      var end = waited.Text.IndexOf("\u001b[?2026l", drawing, StringComparison.Ordinal);
      if (end >= 0)
      {
        end += "\u001b[?2026l".Length;
        var afterFrame = MergeDrawing(previous, waited with { Text = waited.Text[drawing..end] });
        return LaterState(afterFrame, waited with { Text = waited.Text[end..] });
      }
      if (marked < 0)
      {
        var bare = new TerminalSheet(waited.Size); bare.Feed(waited.Text[drawing..]); var rows = new Letters(bare.Rows); var draft = rows.Draft;
        if (draft.Count > 0 && draft.Has(bare.Past + bare.Cursor.Row)) return MergeDrawing(previous, waited with { Text = waited.Text[drawing..] });
      }
      return previous;
    }
    // Until the console host paints for the new size, it is printed on the old screen.
    var home = Home(waited.Text, 0); var later = before.With(home < 0 ? waited.Text : waited.Text[..home]); if (home < 0) return later;
    // Then the host paints that whole screen again, cut for the new size, and the program goes on there until it draws.
    var next = Home(waited.Text, home + 1); var sheet = new TerminalSheet(waited.Size); sheet.Feed(next < 0 ? waited.Text[home..] : waited.Text[home..next]);
    var old = new Letters(later.Rows); var painted = sheet.Filled; var letters = new Letters(painted); var box = letters.PaintedBox;
    ReadOnlySpan<int> shown = old.Part(new(old.Start(Math.Min(later.Past, old.Box)), old.Start(old.Box))), now = letters.Part(new(0, letters.Start(box)));
    // The text box as it was: on a wider screen the host writes the box's lines and the rows under them in one row.
    if (box < painted.Count && old.Box < old.Count) { painted = [.. painted.Take(box), .. later.Rows.Skip(old.Box)]; letters = new(painted); }
    // Nothing new on it: the rows as they were, not as the host cut them.
    var news = now.StartsWith(shown) ? now.Length > shown.Length : Added(letters, old, letters).Rows > 0;
    var current = news ? MergeDrawing(later, new(next < 0 ? waited.Text[home..] : waited.Text[home..next], waited.Size)) : later;
    return next < 0 ? current : LaterState(current, waited with { Text = waited.Text[next..] });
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
    if (shown.Length == 0) return false;
    if (fresh.Frame is not null) return fresh.IsLeftByClear(shown.Where(r => !head.Has(r)));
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
    var told = fresh.Part(new(fresh.End(head.To - 1), fresh.Start(fresh.Box))); var asked = 0;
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
  private static List<string> Lines(IReadOnlyList<TerminalSheet.Row> rows, int from, int to, int width, (int Row, int Letters)? part = null)
  {
    var lines = new List<string>();
    for (var i = from; i < to;)
    {
      var count = 1; while (i + count < to && rows[i + count].Continues && rows[i + count].Cells.Length == rows[i].Cells.Length) count++;
      if (part is { } cut && cut.Row >= i && cut.Row < i + count)
      {
        var selected = rows.Skip(i).Take(count).ToArray(); var row = rows[cut.Row];
        var prefix = PrefixRow(row, cut.Letters);
        selected[cut.Row - i] = prefix; lines.Add(TerminalSheet.Write(selected, 0, count, width));
      }
      else lines.Add(TerminalSheet.Write(rows, i, count, width));
      i += count;
    }
    return lines;
  }
  private static TerminalSheet.Row PrefixRow(TerminalSheet.Row row, int count)
  {
    var prefix = new TerminalSheet.Row(row.Cells.Length) { Continues = row.Continues }; var letters = 0;
    for (var column = 0; column < row.Cells.Length && letters < count; column++)
    {
      prefix.Cells[column] = row.Cells[column]; var text = row.Cells[column].Text;
      if (text is not { Length: > 0 }) continue;
      var code = char.IsHighSurrogate(text[0]) && text.Length > 1 ? char.ConvertToUtf32(text, 0) : text[0];
      if (code > ' ' && code != 0xa0 && code is not (>= 0x2500 and <= 0x259f)) letters++;
    }
    return prefix;
  }

  // The program has a full screen of its own (above). It drew down to the last row with nothing for a long stretch, or
  // what it drew above the real screen was never printed here.
  private static bool OwnScreen(IReadOnlyList<TerminalSheet.Row> oldRows, IReadOnlyList<TerminalSheet.Row> drawn, List<TerminalSheet.Row> upper, int tall)
  {
    if (drawn.Count < tall) return false;
    var layout = new Letters(drawn);
    var lastText = Enumerable.Range(0, drawn.Count).LastOrDefault(row => drawn[row].Text.Length > 0 && !layout.IsStatus(row), -1);
    var empty = 0; foreach (var row in drawn) { empty = row.Text.Length == 0 ? empty + 1 : 0; if (empty >= 10 && lastText >= tall - 8) return true; }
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
    var end = Math.Max(0, above.Length - Array.FindLastIndex(here, t => t.Length > 0) - 1); var best = (Matches: 0, Told: 0, At: end); var box = new Letters(real).Box;
    void Look(int at)
    {
      // Its text tells before the text box, which ends every screen: new rows above that moved it down.
      int matches = 0, told = 0;
      for (var i = 0; i < here.Length && at + i < above.Length; i++) if (here[i].Length > 0 && here[i] == above[at + i]) { matches++; if (i < box) told++; }
      // Of places alike the lower one: it covers no text of the first drawing.
      if (told > best.Told || told == best.Told && (matches > best.Matches || told > 0 && at > best.At)) best = (matches, told, at);
    }
    var near = Math.Max(0, above.Length - here.Length - 4);
    for (var at = near; at <= above.Length; at++) Look(at);
    // A helper spinner can paint far below the page. Search back only when its entire tail is blank/status;
    // unknown prose below a matching header is never padding and must remain.
    if (here.Any(t => t.Length > 0) && best.Matches < Math.Max(1, here.Count(t => t.Length > 0) / 2))
    {
      var words = new Letters(drawn);
      var lastText = Enumerable.Range(0, above.Length).LastOrDefault(row => above[row].Length > 0 && !words.IsStatus(row), -1);
      var lastHere = Array.FindLastIndex(here, t => t.Length > 0);
      for (var at = Math.Max(0, lastText - lastHere); at < near; at++)
      {
        var tail = Math.Min(above.Length, at + lastHere + 1);
        if (Enumerable.Range(tail, above.Length - tail).All(row => above[row].Length == 0 || words.IsStatus(row))) Look(at);
      }
    }
    return best.At;
  }

  // The second drawing (its first row stands at `start` of the first one) goes on from the first: what it covers there stands in it
  // too, and new rows only follow. If not, the program can have made its conversation shorter in between, or printed more than the
  // pane shows, a command it had run before among it.
  private static bool GoesOn(Letters below, Letters above, int start)
  {
    var head = below.Head; for (var row = head.From; row < head.To; row++) if (below.Part(below.Of(row)).StartsWith(ClaudeCode)) return true; // all of its conversation
    var told = Enumerable.Range(0, below.Box).Where(row => !below.Empty(row) && !below.IsStatus(row)).ToArray(); var box = above.Box;
    bool There(int row) => start + row >= 0 && start + row < above.Count && above.Part(above.Of(start + row)).SequenceEqual(below.Part(below.Of(row)));
    if (told.Length == 0) return true;
    if (!There(told[0])) return false;
    // The end of one paragraph can read like that of another: a row or two in common above new ones say little.
    var same = told.Count(There); if (same < 3 && same < told.Length) return false;
    foreach (var row in told)
    {
      // A short row in place of another one is a counter.
      if (There(row) || below.Of(row).Count < 12) continue;
      // The row he sees being written has become longer.
      if (start + row >= 0 && start + row < box && !above.Empty(start + row) && !above.IsStatus(start + row) && !below.Part(below.Of(row)).StartsWith(above.Part(above.Of(start + row)))) return false;
      // The same words again, elsewhere.
      if (!below.IsMore(row) && Enumerable.Range(0, box).Any(at => above.Part(above.Of(at)).SequenceEqual(below.Part(below.Of(row))))) return false;
    }
    return true;
  }

  // Where the fresh drawing begins on the old screen: how many of the old rows are above that. Both end with the same
  // text, so the drawing's length says where to look, and its first words where exactly. It says nothing about the rows
  // below: the program can have left some out (Stays). Found: the drawing's words are on the old screen; without them the
  // cut is only where its length says. As on the Mac.
  private static (int Keep, bool Found, (int Row, int Letters)? Part) Place(Letters fresh, Letters old)
  {
    var total = fresh.All.Length; if (total == 0) return (old.Count, false, null);
    var cut = Math.Max(0, old.All.Length - total); var known = false; var exact = false;
    // Its first rows, one by one, until one's words are found (a table's cells read in another order at another width).
    for (var row = 0; row < Math.Min(40, fresh.Count); row++)
    {
      if (fresh.Empty(row)) continue;
      var before = fresh.Starts[row]; var key = Math.Min(48, total - before);
      if (key < 16 && row > 0) break;
      var wanted = total - before; var found = -1; var alike = 0;
      // Commands that only differ at their end begin with the same words: the place where all of the paragraph is the same is
      // meant, and of places alike the one that the drawing's length says.
      var end = row + 1; while (end < fresh.Count && !fresh.Blank(end) && !fresh.IsMessage(end)) end++;
      end = fresh.Start(end);
      // A little new text can have come in between; a stretch that is on the old screen twice is longer.
      var latest = Math.Min(old.All.Length - Math.Min(wanted - wanted / 10, old.All.Length), old.All.Length - key);
      for (var at = latest; at >= Math.Max(0, old.All.Length - wanted * 3 - 20_000); at--)
      {
        if (!old.Same(at, fresh.All, before, key)) continue;
        var same = key; while (at + same < old.All.Length && before + same < end && old.All[at + same] == fresh.All[before + same]) same++;
        if (found >= 0 && (same < alike || same == alike && Math.Abs(old.All.Length - found - wanted) <= Math.Abs(old.All.Length - at - wanted))) continue;
        found = at; alike = same;
      }
      if (found < 0) continue;
      cut = Math.Max(0, found - before); known = true; exact = before == 0;
      // Rows above the match can read differently at another width (Claude Code's header shortens the folder's path):
      // the drawing begins where its own first row stands on the old screen.
      var top = 0; while (top < row && fresh.Empty(top)) top++;
      if (top < row && fresh.End(top) - fresh.Starts[top] >= 12)
        for (var same = old.Count - 1; same >= 0; same--)
          if (old.Starts[same] < found && old.Starts[same] + before + 400 >= found && Letters.IsCut(old.Part(old.Of(same)), fresh.Part(fresh.Of(top)))) { cut = old.Starts[same]; break; }
      break;
    }
    if (cut <= 0) return (0, known, null);
    // A row the cut goes through stays: a few words twice rather than any lost.
    var keep = 0; while (keep < old.Count && (old.Starts[keep] < cut || old.Empty(keep))) keep++;
    // Only near it: then the cut goes through no paragraph, whose rows are compared together.
    if (!exact) while (keep > 0 && keep < old.Count && !old.Blank(keep - 1) && !old.IsMessage(keep)) keep--;
    // Rows without letters just above it (a table's edge, a blank row) stay too, but for those the drawing begins with.
    var edges = 0; while (edges < fresh.Count && fresh.Empty(edges)) edges++;
    while (edges > 0 && keep > 0 && old.Empty(keep - 1)) { keep--; edges--; }
    var last = keep - 1; while (last >= 0 && old.Empty(last)) last--;
    if (exact && last >= 0 && old.Starts[last] < cut && cut < old.End(last) && !old.Barred[last] && fresh.All.AsSpan().StartsWith(old.Part(new(cut, old.End(last)))))
      return (keep, known, (last, cut - old.Starts[last]));
    return (keep, known, null);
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
  public bool FocusReporting => on.GetValueOrDefault(1004);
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
