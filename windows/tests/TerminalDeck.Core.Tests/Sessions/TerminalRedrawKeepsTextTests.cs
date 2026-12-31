using System.Text.RegularExpressions;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

// 26 Dec: Claude Code had made its conversation shorter by itself, and the next new size of the terminal took away everything
// from before that. A redraw only takes away rows that the fresh drawing has. The Mac's tests (TerminalRedrawKeepsTextTests),
// here behind both kinds of console host: one that paints its own cut screen first, and one that passes the marks on.
public sealed partial class TerminalRedrawTests
{
  // A made-up conversation, printed as Claude Code prints one.
  private static readonly string[] Header = ["▐▛███▜▌   Claude Code v2.1.355", "▝▜█████▛▘  Opus with medium effort · Max", "  ▘▘ ▝▝    ~/Projects/A Shop With A Long Name", ""];
  private static readonly string[] Note = ["✻ Conversation compacted (ctrl+o for history)", ""];
  private static string[] TextBox(int cols) => [new('─', cols), "❯ ", new('─', cols), "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"];
  private static string[] Wrapped(string text, int cols)
  {
    var rows = new List<string> { "" };
    foreach (var word in text.Split(' '))
    {
      if (rows[^1].Length + word.Length + 1 > cols - 4) rows.Add(" ");
      rows[^1] += (rows[^1].Length == 0 ? "" : " ") + word;
    }
    return [.. rows, ""];
  }
  private static string[] Tool(string name, int number, int cols) => Wrapped($"● Bash(S=/private/tmp/work/a-folder-with-a-long-name/scratchpad; python3 -I \"$S/step.py\" {name}-{number})", cols)[..^1];
  // Tool rows that all begin alike, a sentence now and then, one long answer with a table.
  private static string[] Talk(string name, int count, int cols) => Enumerable.Range(0, count).SelectMany(number => (string[])[.. Tool(name, number, cols), "  ⎿  (No output)", "     … +23 lines (ctrl+o to expand)", "",
    .. number % 4 == 1 ? (string[])["  Calling deck-control 3 times… (ctrl+o to expand)", ""] : [],
    .. number % 5 == 2 ? Wrapped($"● Sentence {name}-{number} says what was found in this step and what is done about it, long enough to be cut in two rows at a narrow width.", cols) : []]).ToArray();
  private static string[] Answer(int cols)
  {
    var wide = cols - 24; string Edge(char a, char b, char c) => a + new string('─', 12) + b + new string('─', wide) + c;
    var rows = new List<string>([.. Wrapped("● The long answer above the cut: everything that was found, in one table, with the next step at its end.", cols), Edge('┌', '┬', '┐')]);
    for (var number = 1; number <= 8; number++)
    {
      var parts = Wrapped($"Finding number {number} of the long answer, told in a whole sentence so that a narrow table needs several rows for it.", wide)[..^1];
      for (var at = 0; at < parts.Length; at++) rows.Add("│ " + (at == 0 ? $"Finding{number}" : "").PadRight(11) + "│ " + parts[at].Trim().PadRight(wide - 1) + "│");
      rows.Add(number < 8 ? Edge('├', '┼', '┤') : Edge('└', '┴', '┘'));
    }
    return [.. rows, "", .. Wrapped("The last sentence of the long answer.", cols)];
  }

  // A program that draws it, and the console host between it and the session.
  private const string BackUp = "\r\n\u001b[2C\u001b[3A";
  // The rest of the row is wiped, but not behind its last column: that would wipe the last letter.
  private static string Wiped(string row, int cols) => row.Length < cols ? row + "\u001b[K" : row;
  private static string Drawn(IEnumerable<string> rows, int cols, int height, bool marks) => (marks ? "\u001b[?2026h" : "") + "\u001b[H" + string.Join("\r\n", rows.TakeLast(height - 1).Select(r => Wiped(r, cols))) + "\u001b[J" + BackUp + (marks ? "\u001b[?2026l" : "");
  // Rows that are printed above the text box.
  private static string More(IEnumerable<string> rows, int cols) => "\u001b[1A\r\u001b[J" + string.Join("\r\n", rows.Concat(TextBox(cols))) + BackUp;
  private static TerminalRedraw.Piece Printed(IEnumerable<string> rows, int cols) => new(string.Join("\r\n", rows.Concat(TextBox(cols))) + BackUp, new(cols, 40));
  private static TerminalRedraw.Piece Add(TerminalRedraw.Piece kept, string text) => kept with { Text = kept.Text + text };
  private static string[] Texts(TerminalRedraw.Piece kept) => Shown(kept.Text, kept.Size);
  // What the console host has of it: the screen, never the history.
  private static string[] Screen(TerminalRedraw.Piece kept) { var sheet = new TerminalSheet(kept.Size); sheet.Feed(kept.Text); return [.. sheet.Filled.Skip(sheet.Past).Select(r => r.Text)]; }
  // The console host's own painting: the rows of its screen, cut where the new width ends. A row written up to its last
  // column runs on into the next one, so on a wider screen both stand in one row.
  private static string Painted(IEnumerable<string> screen, int from, int cols, int height)
  {
    var lines = new List<string>(); var runs = false;
    foreach (var row in screen) { if (runs) lines[^1] += row; else lines.Add(row); runs = row.Length == from; }
    // The cursor is behind the box's mark again.
    var rows = lines.SelectMany(r => r.Length == 0 ? [""] : r.Chunk(cols).Select(c => new string(c))).TakeLast(height - 1).ToList(); var at = rows.FindLastIndex(r => r.Contains('❯'));
    return "\u001b[H" + string.Join("\r\n", rows.Select(r => Wiped(r, cols))) + "\u001b[J" + $"\u001b[{at + 1};{rows[at].LastIndexOf('❯') + 3}H";
  }
  // early: printed before the console host paints for the new size. between: after that, before the program draws.
  private static (TerminalRedraw.Piece Kept, TerminalRedraw.Measure Measure) Redraw(TerminalRedraw.Piece kept, int cols, Func<int, IEnumerable<string>> tree, bool marks = false, string early = "", string between = "", IReadOnlyList<TerminalRedraw.Piece>? overtaken = null)
  {
    var size = new TerminalSize(cols, 40); var tall = TerminalRedraw.TallRows(size)!.Value; string[] rows = [.. Header, .. tree(cols), .. TextBox(cols)];
    var onTall = early + (marks ? "" : Painted(Screen(Add(kept, early)), kept.Size.Columns, cols, tall)) + between + Drawn(rows, cols, tall, marks);
    var onReal = (marks ? "" : Painted(rows.TakeLast(39), cols, cols, 40)) + Drawn(rows, cols, 40, marks);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, tall, onTall, true, onReal, "", out var rest, out var measure, overtaken);
    Assert.Equal("", rest); return (new(Assert.IsType<string>(text), size), measure);
  }
  // How often each step's own words are there.
  private static int[] Times(string name, int count, string[] rows) { var all = string.Concat(rows).Replace(" ", ""); return Enumerable.Range(0, count).Select(n => all.Split($"{name}-{n})").Length - 1).ToArray(); }
  private static int Rows(string words, string[] rows) => rows.Count(r => r.Contains(words));
  private static void EachOnce(string name, int count, string[] rows, string what) => Assert.True(Times(name, count, rows).All(n => n == 1), $"{what}, {name}: {string.Join(' ', Times(name, count, rows))}");
  private static readonly bool[] Both = [false, true];

  // A session drawn before (its header at the top), a long answer, a shortening, the newest part. again: the header is
  // printed once more at the shortening.
  private static TerminalRedraw.Piece Shortened(bool again) => Add(Add(Printed([.. Header, .. Note, .. Talk("early", 40, 160), .. Answer(160), .. Talk("late", 6, 160)], 160),
    More([.. again ? Header : [], .. Note], 160)), More(Talk("new", 30, 160), 160));
  private static string[] Newest(int cols) => [.. Note, .. Talk("new", 30, cols)];
  private static void AllThere(TerminalRedraw.Piece kept, string what)
  {
    var rows = Texts(kept); EachOnce("early", 40, rows, what); EachOnce("late", 6, rows, what); EachOnce("new", 30, rows, what);
    Assert.Equal(1, Rows("The long answer above the cut", rows)); Assert.Equal(1, Rows("The last sentence of the long answer", rows));
    for (var number = 1; number <= 8; number++) Assert.Equal(1, Rows($"Finding{number}", rows));
    var places = new[] { "early-0)", "The long answer above", "late-0)", "new-0)", "new-29)" }.Select(w => Array.FindIndex(rows, r => r.Contains(w))).ToArray();
    Assert.Equal(places.Order(), places); Assert.Equal(1, Rows("⏵⏵ auto mode", rows)); Assert.Equal(1, rows.Count(r => r.Trim() == "❯"));
  }

  [Fact] public void TextFromBeforeAShorteningStays()
  {
    foreach (var marks in Both) foreach (var again in Both)
    {
      var (kept, measure) = Redraw(Shortened(again), 160, Newest, marks); AllThere(kept, $"marks {marks}, header again {again}");
      Assert.True(measure.Found); Assert.True(measure.Kept > 200); Assert.Equal(0, measure.Copies);
      AllThere(Redraw(Shortened(again), 200, Newest, marks).Kept, $"wider, marks {marks}, header again {again}");
      // Narrower the old rows are cut by the terminal; their words are all there.
      var rows = Texts(Redraw(Shortened(again), 90, Newest, marks).Kept);
      EachOnce("early", 40, rows, "narrow"); EachOnce("late", 6, rows, "narrow"); EachOnce("new", 30, rows, "narrow"); Assert.Equal(8, Regex.Count(string.Concat(rows), @"Finding\d"));
    }
  }
  // Narrow and wide again, more text and one more; and a panel that is opened and closed all day adds nothing.
  [Fact] public void ManyRedrawsAfterAShorteningKeepItAndAddNothing()
  {
    foreach (var marks in Both) foreach (var again in Both)
    {
      var kept = Redraw(Redraw(Shortened(again), 90, Newest, marks).Kept, 160, Newest, marks).Kept; AllThere(kept, "narrow and wide");
      kept = Add(kept, More(Talk("after", 5, 160), 160)); string[] Tree(int cols) => [.. Newest(cols), .. Talk("after", 5, cols)];
      kept = Redraw(kept, 160, Tree, marks).Kept; AllThere(kept, "and once more"); var rows = Texts(kept).Length;
      for (var turn = 0; turn < 4; turn++) { kept = Redraw(Redraw(kept, 90, Tree, marks).Kept, 160, Tree, marks).Kept; Assert.Equal(rows, Texts(kept).Length); }
      AllThere(kept, "a panel opened and closed"); EachOnce("after", 5, Texts(kept), "a panel opened and closed");
    }
  }
  [Fact] public void SeveralShorteningsKeepEveryPart()
  {
    foreach (var marks in Both) foreach (var between in Both)
    {
      var kept = Shortened(false); if (between) kept = Redraw(kept, 160, Newest, marks).Kept;
      kept = Redraw(Add(kept, More([.. Note, .. Talk("third", 7, 160)], 160)), 160, cols => [.. Note, .. Talk("third", 7, cols)], marks).Kept;
      AllThere(kept, $"a redraw between {between}"); EachOnce("third", 7, Texts(kept), $"a redraw between {between}");
    }
  }
  // A few short words of his own just before the shortening, all of which stand somewhere in the newest part too.
  [Fact] public void AShortMessageBeforeAShorteningStays()
  {
    var kept = Add(Printed([.. Header, .. Note, "❯ do this step", "", "❯ what", ""], 160), More([.. Note, .. Talk("new", 30, 160)], 160));
    foreach (var marks in Both) foreach (var cols in new[] { 160, 90 })
    {
      var rows = Texts(Redraw(kept, cols, Newest, marks).Kept);
      Assert.Equal(1, Rows("❯ do this step", rows)); Assert.Equal(1, Rows("❯ what", rows)); EachOnce("new", 30, rows, $"{cols}");
    }
  }
  // The drawing's words are nowhere on the old screen: nothing is known of what it replaces, so nothing goes.
  [Fact] public void ADrawingWithOtherWordsTakesNothingAway()
  {
    foreach (var marks in Both) { var kept = Redraw(Shortened(false), 160, cols => Talk("other", 30, cols), marks).Kept; AllThere(kept, "other words"); EachOnce("other", 30, Texts(kept), "other words"); }
  }

  // Tools whose rows begin alike, of whose output another number of rows is shown at every width.
  private static string[] Tools(string name, int count, int cols) => Enumerable.Range(0, count).SelectMany(number =>
  {
    var shown = cols < 120 ? 1 + number % 2 : 3;
    return (string[])[.. Tool(name, number, cols), .. Enumerable.Range(0, shown).Select(at => (at == 0 ? "  ⎿  " : "     ") + $"output {at} of {name} number {number}"), $"     … +{30 + number % 3 - shown} lines (ctrl+o to expand)", ""];
  }).ToArray();
  [Fact] public void OutputShownShorterAtAnotherWidthAddsNothing()
  {
    foreach (var marks in Both)
    {
      string[] Tree(int cols) => [.. Note, .. Tools("now", 25, cols)];
      var kept = Redraw(Add(Printed([.. Header, .. Tools("old", 12, 160)], 160), More(Tree(160), 160)), 160, Tree, marks).Kept; var first = Texts(kept).Length;
      for (var turn = 1; turn <= 4; turn++)
      {
        var narrow = Redraw(kept, 90, Tree, marks).Kept; EachOnce("now", 25, Texts(narrow), $"narrow {turn}");
        kept = Redraw(narrow, 160, Tree, marks).Kept; Assert.Equal(first, Texts(kept).Length);
      }
      var rows = Texts(kept); Assert.Equal(37, Rows("lines (ctrl+o", rows));
      foreach (var (name, count) in new[] { ("old", 12), ("now", 25) })
      {
        EachOnce(name, count, rows, "wide");
        for (var number = 0; number < count; number++) for (var at = 0; at < 3; at++) Assert.Equal(1, rows.Count(r => r.EndsWith($"output {at} of {name} number {number}", StringComparison.Ordinal)));
      }
    }
  }

  // The same few commands before and after the shortening, each with its own output: one from before it is not taken for the
  // newer one with the same title, whose output the drawing has. Also in a long session.
  [Fact] public void CommandsWithTheSameTitleKeepTheirOwnOutput()
  {
    string[] titles = ["git status", "ls -la", "python3 -I check.py", "swift build 2>&1 | tail -5"];
    string[] Commands(string name, int count) => Enumerable.Range(0, count).SelectMany(n => (string[])[$"● Bash({titles[(n * 7_919 + n / 3 * 104_729) / 7 % titles.Length]})", $"  ⎿  value ({name}-{n})", $"     and ({name}-more-{n})", "",
      .. n % 3 == 1 ? (string[])[$"● Then ({name}-said-{n}) was clear, {name.Length * 1_000 + n}{n * 62_710_561L}.", ""] : []]).ToArray();
    var news = More(Note, 160) + More(Commands("now", 9), 160);
    foreach (var (earlier, cols) in new[] { (0, 160), (0, 200), (900, 160) })
    {
      var kept = Printed([.. Header, .. Commands("first", earlier), .. Commands("old", 14)], 160);
      foreach (var marks in Both) foreach (var (what, saved, early, between) in new[] { ("before", Add(kept, news), "", ""), ("while it waits", kept, news, ""), ("after the console host painted", kept, "", news) })
      {
        var (after, measure) = Redraw(saved, cols, _ => [.. Note, .. Commands("now", 9)], marks, early, between); var rows = Texts(after); var here = $"{what}, {cols}, {earlier} before, marks {marks}";
        foreach (var (name, count) in new[] { ("old", 14), ("now", 9), ("first", earlier) })
        {
          EachOnce(name, count, rows, here); EachOnce(name + "-more", count, rows, here);
          Assert.Equal(Enumerable.Range(0, count).Select(n => n % 3 == 1 ? 1 : 0), Times(name + "-said", count, rows));
        }
        Assert.Equal(earlier + 23, Rows("● Bash(", rows)); Assert.True(measure.Found, here);
      }
    }
  }
  // Text and a shortening while a redraw waits, before and after the console host painted.
  [Fact] public void TextPrintedWhileARedrawWaitsStays()
  {
    var kept = Printed([.. Header, .. Talk("early", 40, 160), .. Answer(160)], 160); var late = More(Talk("late", 6, 160), 160); var rest = More(Note, 160) + More(Talk("new", 30, 160), 160);
    foreach (var marks in Both) foreach (var cols in new[] { 160, 200, 90 }) foreach (var (early, between) in new[] { (late + rest, ""), ("", late + rest), (late, rest) })
    {
      var (after, measure) = Redraw(kept, cols, Newest, marks, early, between); var here = $"{cols}, marks {marks}, early {early.Length}";
      if (cols >= 160) AllThere(after, here);
      foreach (var (name, count) in new[] { ("early", 40), ("late", 6), ("new", 30) }) EachOnce(name, count, Texts(after), here);
      Assert.True(measure.Old > Texts(kept).Length); Assert.True(measure.Kept > 200);
    }
  }
  // Another size came before the first was finished: what was printed for the first one is asked too.
  [Fact] public void TextPrintedForAnOvertakenSizeStays()
  {
    var kept = Printed([.. Header, .. Talk("early", 40, 160), .. Answer(160)], 160); var rest = More(Talk("late", 6, 160), 160) + More(Note, 160) + More(Talk("new", 30, 160), 160);
    foreach (var painted in Both)
    {
      var tall = Painted(Screen(kept), 160, 200, 1000); var text = painted ? tall + rest : rest + tall;
      AllThere(Redraw(kept, 160, Newest, overtaken: [new(text, new(200, 1000))]).Kept, $"painted {painted}");
    }
  }
  // Without a shortening the drawing has all of it: nothing stands twice.
  [Fact] public void TextFromInBetweenThatIsDrawnStandsOnce()
  {
    var kept = Printed([.. Header, .. Talk("early", 10, 160)], 160);
    foreach (var marks in Both) foreach (var cols in new[] { 160, 90 }) foreach (var painted in Both)
    {
      var news = More(Talk("late", 6, 160), 160) + More(Talk("new", 4, 160), 160);
      var rows = Texts(Redraw(kept, cols, c => [.. Talk("early", 10, c), .. Talk("late", 6, c), .. Talk("new", 4, c)], marks, painted ? "" : news, painted ? news : "").Kept);
      foreach (var (name, count) in new[] { ("early", 10), ("late", 6), ("new", 4) }) EachOnce(name, count, rows, $"{cols}, marks {marks}, painted {painted}");
      Assert.Equal(1, Rows("⏵⏵ auto mode", rows)); Assert.Equal(1, Rows("Claude Code v", rows)); Assert.Equal(1, rows.Count(r => r.Trim() == "❯"));
    }
  }

  // The same text a second and a third time, at two widths, as older versions left it.
  [Fact] public void RealCopiesStillGo()
  {
    string[] Tree(int cols) => [.. Talk("new", 30, cols), .. Answer(cols)];
    foreach (var marks in Both) foreach (var widths in new int[][] { [160, 160], [90, 160], [160, 90, 160] })
    {
      var (kept, measure) = Redraw(Printed(widths.SelectMany(w => (string[])[.. Header, .. Tree(w)]), 160), 160, Tree, marks); var rows = Texts(kept);
      EachOnce("new", 30, rows, string.Join(' ', widths)); Assert.Equal(1, Rows("Claude Code v", rows)); Assert.Equal(1, Rows("Finding1 ", rows)); Assert.True(measure.Copies > 100);
    }
  }
  // A counter and a tool's line that changed since are not kept as text.
  [Fact] public void ALineThatOnlyToldHowFarItIsGoes()
  {
    var kept = Add(Printed([.. Header, .. Talk("new", 30, 160)], 160), More(["  Calling some-tool 3 times… (ctrl+o to expand)", "", "✻ Working… (12s · ↓ 2.3k tokens)", "  ⎿  Tip: a word of advice", ""], 160));
    foreach (var marks in Both)
    {
      var (after, measure) = Redraw(kept, 160, cols => [.. Talk("new", 30, cols), "  Called some-tool 5 times (ctrl+o to expand)", "", "✻ Working… (13s · ↓ 2.4k tokens)", ""], marks); var rows = Texts(after);
      Assert.Equal(0, measure.Kept); Assert.Equal(1, Rows("some-tool", rows)); Assert.Equal(1, Rows("Working…", rows)); Assert.Equal(0, Rows("Tip:", rows));
    }
  }
  // He cleared the conversation himself, before a redraw or while one waits, in both orders of the two codes.
  [Fact] public void HisClearStillClears()
  {
    foreach (var marks in Both) foreach (var codes in new[] { "\u001b[2J\u001b[3J\u001b[H", "\u001b[H\u001b[3J\u001b[2J" })
    {
      var clear = codes + string.Join("\r\n", Header.Concat(TextBox(160))) + BackUp; var kept = Shortened(false);
      foreach (var (saved, early, between) in new[] { (Add(kept, clear), "", ""), (kept, clear, ""), (kept, "", clear), (kept, More(Talk("late", 6, 160), 160) + clear, "") }) foreach (var cols in new[] { 160, 90 })
      {
        var (after, measure) = Redraw(saved, cols, _ => [], marks, early, between); var rows = Texts(after);
        Assert.DoesNotContain(rows, r => r.Contains("early-") || r.Contains("new-") || r.Contains("late-") || r.Contains("Finding")); Assert.Equal(1, Rows("Claude Code v", rows)); Assert.Equal(0, measure.Kept);
      }
    }
  }
  // The same in a low pane: the header and the text box fill it. And in a short conversation, whose last rows are not far
  // from the header.
  [Fact] public void HisClearInALowPaneStillClears()
  {
    foreach (var kept in new[] { Shortened(false), Printed([.. Header, .. Talk("new", 1, 160)], 160) }) foreach (var marks in Both) foreach (var height in new[] { 40, 14, 11, 9 }) foreach (var inDrawing in Both)
    {
      const string wipe = "\u001b[2J\u001b[3J\u001b[H"; var size = new TerminalSize(160, height); var tall = TerminalRedraw.TallRows(size)!.Value; string[] rows = [.. Header, .. TextBox(160)];
      string Draw(int high) => (inDrawing ? wipe : "") + Drawn(rows, 160, high, marks);
      var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, tall, (inDrawing ? "" : wipe) + Draw(tall), true, Draw(height), "", out _, out var measure);
      var after = Shown(Assert.IsType<string>(text), size); var here = $"{height} rows, marks {marks}, in the drawing {inDrawing}";
      Assert.True(!after.Any(r => r.Contains("early-") || r.Contains("new-") || r.Contains("Finding")), here); Assert.Equal(1, Rows("Claude Code v", after)); Assert.Equal(0, measure.Kept);
    }
  }

  // The six cases added by Mac lane/fix30-m3, through the Windows redraw's two drawings.
  private enum Moment { BeforeTheTall, InTheTall, Between, InTheReal }
  private static readonly string[] Wipes = ["\u001b[2J\u001b[3J\u001b[H", "\u001b[H\u001b[2J\u001b[3J"];
  private static TerminalRedraw.Piece Composed(TerminalRedraw.Piece kept, int cols, int height, string tall, string real, IReadOnlyList<TerminalRedraw.Piece>? overtaken = null)
  {
    var size = new TerminalSize(cols, height);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, 1000, tall, true, real, "", out var rest, out _, overtaken);
    Assert.Equal("", rest); return new(Assert.IsType<string>(text), size);
  }
  private static string[] Wiping(TerminalRedraw.Piece kept, int height, Moment moment, string codes, bool marks, string[] printing, bool again, string[] old, string[] now)
  {
    const int cols = 160;
    string Draw(string[] tree, int rows, bool wipe, bool marked) => (marked ? "\u001b[?2026h" : "") +
      (wipe ? codes : "\u001b[H" + string.Concat(Enumerable.Repeat("\u001b[2K\u001b[1B", rows)) + "\u001b[H") +
      string.Join("\r\n", tree.TakeLast(rows - 1)) + BackUp + (marked ? "\u001b[?2026l" : "");
    string[] before = [.. Header, .. old, .. printing, .. TextBox(cols)], after = [.. Header, .. now, .. TextBox(cols)];
    var tall = (printing.Length == 0 ? "" : More(printing, cols)) + (moment == Moment.BeforeTheTall ? Draw(after, 1000, true, false) : "") +
      Draw(moment is Moment.BeforeTheTall or Moment.InTheTall ? after : before, 1000, moment == Moment.InTheTall, marks);
    var real = (moment == Moment.Between ? Draw(after, height, true, false) : "") + Draw(after, height, moment == Moment.InTheReal, marks);
    IReadOnlyList<TerminalRedraw.Piece>? overtaken = null;
    if (again && moment != Moment.BeforeTheTall)
    {
      overtaken = [new(tall, new(cols, 1000))];
      tall = Draw(moment == Moment.InTheTall ? after : before, 1000, false, marks); height++;
      real = (moment == Moment.Between ? Draw(after, height, true, false) : "") + Draw(after, height, moment == Moment.InTheReal, marks);
    }
    return Texts(Composed(kept, cols, height, tall, real, overtaken));
  }
  [Fact] public void HisClearAtAnyMomentOfANewSizeClears()
  {
    foreach (var (name, count, cutTop) in new[] { ("long", 40, 0), ("long without its top", 40, 7), ("short", 1, 0) })
    {
      var old = Talk("early", count, 160); var kept = Printed(Header.Concat(old).Skip(cutTop), 160);
      foreach (var height in new[] { 7, 9, 11, 40 }) foreach (var moment in Enum.GetValues<Moment>()) foreach (var codes in Wipes)
      foreach (var (marks, printing, again) in new[] { (true, Array.Empty<string>(), false), (false, Array.Empty<string>(), false), (true, Talk("late", 2, 160), false), (true, Array.Empty<string>(), true) })
      {
        var rows = Wiping(kept, height, moment, codes, marks, printing, again, old, []);
        var here = $"{name}, {height}, {moment}, marks {marks}, {printing.Length} printed, again {again}, home first {codes.StartsWith("\u001b[H", StringComparison.Ordinal)}";
        Assert.True(!rows.Any(r => r.Contains("early-") || r.Contains("late-")), here); Assert.True(Rows("Claude Code v", rows) <= 1, here);
      }
    }
  }
  [Fact] public void AShorteningWithAWipeAtAnyMomentOfANewSizeKeepsTheText()
  {
    foreach (var now in new string[][] { Note, [.. Note, .. Talk("new", 6, 160)], Talk("new", 6, 160), ["❯ /compact", "  ⎿  Compacted", ""] })
    {
      var old = Talk("early", 20, 160); var kept = Printed([.. Header, .. old], 160);
      foreach (var height in new[] { 9, 14, 40 }) foreach (var moment in Enum.GetValues<Moment>()) foreach (var codes in Wipes)
      foreach (var (marks, printing) in new[] { (true, Array.Empty<string>()), (false, Array.Empty<string>()), (true, Talk("late", 2, 160)) })
      {
        var rows = Wiping(kept, height, moment, codes, marks, printing, false, old, now);
        var here = $"{height}, {moment}, marks {marks}, {printing.Length} printed, {now[0]}"; var times = Times("early", 20, rows);
        Assert.True(times.All(n => n > 0), here); Assert.True(times.Sum() <= (moment == Moment.InTheReal ? 21 : 20), here + $": {string.Join(' ', times)}");
        if (printing.Length > 0) EachOnce("late", 2, rows, here);
        if (now.Length > 3 && (height == 40 || moment is Moment.BeforeTheTall or Moment.InTheTall)) EachOnce("new", 6, rows, here);
      }
    }
  }
  [Fact] public void ARowCutAtTheEdgeStandsOnceWhenItIsWideAgain()
  {
    string[] names = ["shop-alpha", "shop-beta", "shop-gamma", "shop-delta", "shop-omega"];
    foreach (var older in Both) foreach (var (height, cols) in new[] { (40, 29), (9, 29), (40, 48) })
    {
      static string Edge(string row, int width) => row.Length <= width ? row : row[..(width - 1)] + "…";
      static string[] Said(string name, int count, int width) => Enumerable.Range(0, count).SelectMany(n => Wrapped($"● Sentence {name}-{n}) says what was found in this step and what is done about it.", width)).ToArray();
      string[] Tree(int width) => [.. older ? Note : [], .. Said("early", 5, width), .. names.SelectMany(name => (string[])[Edge($"● Wrote the long report about {name}", width), ""]), .. Said("late", 2, width)];
      string[] before = older ? ["● Wrote the long report about shop-alpha", "", "● That was before it became shorter.", ""] : [];
      var kept = Printed([.. Header, .. before, .. Tree(120)], 120); var first = Texts(kept).Count(r => r.Length > 0);
      for (var turn = 1; turn <= 3; turn++) foreach (var width in new[] { cols, 120 })
      {
        string[] rows = [.. Header.Select(r => Edge(r, width)), .. Tree(width), .. TextBox(width).Select(r => Edge(r, width))];
        kept = Composed(kept, width, height, Drawn(rows, width, 1000, true), Drawn(rows, width, height, true));
        var after = Texts(kept); var all = string.Concat(after).Replace(" ", ""); var here = $"{width}x{height}, older {older}, turn {turn}";
        foreach (var name in names)
        {
          var times = all.Split("Wrotethelongreportabout" + name).Length - 1;
          Assert.True(width == 120 ? times == (older && name == names[0] ? 2 : 1) : times > 0, here + ": " + name + $" ({times})");
        }
        if (width == 120) Assert.True(after.Count(r => r.Length > 0) <= first + (cols == 29 ? 3 : 0), here + ": no extra row");
      }
    }
  }
  [Fact] public void AWipeSentByItselfIsJudgedByTheDrawingAfterIt()
  {
    var kept = Shortened(false);
    foreach (var codes in Wipes) foreach (var height in new[] { 9, 14, 40 }) foreach (var cols in new[] { 160, 200 })
    {
      string[] whole = [.. Header, .. Newest(cols), .. Talk("more", 5, cols), .. TextBox(cols)]; var here = $"{cols}x{height}";
      var rows = Texts(Composed(kept, cols, height, Drawn(whole, cols, 1000, true), codes + Drawn(whole, cols, height, true)));
      foreach (var (name, count) in new[] { ("early", 40), ("late", 6), ("new", 30), ("more", 5) }) EachOnce(name, count, rows, here);
      var cleared = Texts(Composed(kept, cols, height, Drawn(whole, cols, 1000, true), codes + Drawn([.. Header, .. TextBox(cols)], cols, height, true)));
      Assert.DoesNotContain(cleared, r => r.Contains("early-") || r.Contains("late-") || r.Contains("new-") || r.Contains("more-") || r.Contains("Finding"));
    }
  }
  [Fact] public void ACutRowWhoseWordsStandOnlyInHisDraftStays()
  {
    const string row = "● Wrote the long report about the shop and all of its lamps, and where each one hangs by the path: shop-alpha";
    static string[] Said(string name, int cols) => Wrapped($"● Sentence {name} says what was found in this step and what is done about it.", cols);
    var kept = Printed([.. Header, .. Said("before", 120), row, "", .. Said("behind", 120)], 120);
    string[] narrow = [.. Header, .. Said("before", 90), row[..89] + "…", "", .. Said("behind", 90), .. TextBox(90)]; var line = new string('─', 120);
    string[] wide = [.. Header, .. Note, .. Talk("new", 3, 120), line, "❯ look at this again", "  " + row, line, "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"];
    foreach (var height in new[] { 40, 14 })
    {
      var made = Composed(kept, 90, height, Drawn(narrow, 90, 1000, true), Drawn(narrow, 90, height, true));
      Assert.NotEmpty(TerminalRedraw.Before.Read([made])!.Cut);
      var rows = Texts(Composed(made, 120, height, Drawn(wide, 120, 1000, true), Drawn(wide, 120, height, true)));
      Assert.Equal(2, Rows("hangs by the path: shop-alpha", rows));
    }
  }
  [Fact] public void LinesAcrossAPageWithoutATextBoxAreNoTextBox()
  {
    var line = new string('─', 120);
    string[] page = [.. Header, "● The report of the first day, with its end between two lines.", "", line, "  The total of the first day is told here (total-0)", line, "  And a last word under it (total-1)"];
    var kept = new TerminalRedraw.Piece(string.Join("\r\n", page), new(120, 70));
    string[] drawn = [.. Header, .. Note, .. Talk("new", 3, 120), .. TextBox(120)];
    var rows = Texts(Composed(kept, 120, 70, Drawn(drawn, 120, 1000, true), Drawn(drawn, 120, 70, true)));
    Assert.Equal(new[] { 1, 1 }, Times("total", 2, rows)); EachOnce("new", 3, rows, "no text box");
  }
  // A narrow drawing holds rows cut at the edge. Such a row does not tell which of the old ones it is: they stay.
  [Fact] public void ARowCutAtTheEdgeTakesNoOtherRowAway()
  {
    string[] names = ["shop-alpha", "shop-beta"];
    foreach (var marks in Both) foreach (var (cols, height) in new[] { (29, 40), (29, 9), (48, 40) })
    {
      var kept = Printed([.. Header, .. Talk("early", 5, 120), .. names.SelectMany(name => (string[])[$"● Wrote the report {name}", ""]), .. Talk("late", 2, 120)], 120);
      string[] rows = [.. Header, .. Talk("early", 5, cols), "● Wrote the report shop-…", "", .. Talk("late", 2, cols), .. TextBox(cols)];
      var size = new TerminalSize(cols, height); var tall = TerminalRedraw.TallRows(size)!.Value;
      var onTall = (marks ? "" : Painted(Screen(kept), 120, cols, tall)) + Drawn(rows, cols, tall, marks); var onReal = (marks ? "" : Painted(rows.TakeLast(height - 1), cols, cols, height)) + Drawn(rows, cols, height, marks);
      var after = string.Concat(Shown(Assert.IsType<string>(TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, tall, onTall, true, onReal, "", out _, out _)), size)).Replace(" ", "");
      foreach (var name in names) Assert.True(after.Contains("Wrotethereport" + name), $"{cols}x{height}, marks {marks}: {name}");
    }
  }
  // The program wiped the screen for its own drawing: that is no /clear.
  [Fact] public void AWipeForADrawingTakesNothingAway()
  {
    foreach (var marks in Both) AllThere(Redraw(Shortened(false), 160, Newest, marks, between: "\u001b[2J\u001b[3J\u001b[H").Kept, $"marks {marks}");
  }
  // A program that wipes the history for every drawing of its own, and prints a lot (or stands in a low pane) meanwhile: nothing
  // of the last text is on the real screen any more, but that is no /clear.
  [Fact] public void AWipeForADrawingIsNoClearWhenMuchIsPrintedMeanwhile()
  {
    const string wipe = "\u001b[2J\u001b[3J\u001b[H";
    foreach (var height in new[] { 40, 9 }) foreach (var cols in new[] { 160, 90 }) foreach (var lots in new[] { 3, 20 }) foreach (var overtaken in Both)
    {
      var size = new TerminalSize(cols, height); var tall = TerminalRedraw.TallRows(size)!.Value;
      string[] tree = [.. Header, .. Newest(cols), .. Talk("lots", lots, cols), .. TextBox(cols)];
      string Draw(int rows) => "\u001b[?2026h" + wipe + string.Join("\r\n", tree.TakeLast(rows - 1)) + BackUp + "\u001b[?2026l";
      var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([Shortened(false)])!, size, tall, Draw(tall), true, Draw(height), "", out _, out var measure, overtaken ? [new(Draw(tall), new(cols + 40, tall))] : null);
      var rows = Shown(Assert.IsType<string>(text), size); var here = $"{cols}x{height}, {lots} more, overtaken {overtaken}";
      EachOnce("early", 40, rows, here); EachOnce("late", 6, rows, here); EachOnce("new", 30, rows, here); EachOnce("lots", lots, rows, here); Assert.True(measure.Kept > 200, here);
    }
  }
  // In a narrow pane Claude Code writes a table as a list and cuts its header's rows: seen on Windows 10 with Claude Code
  // 2.1.358, where every way there and back left the table's names once more.
  [Fact] public void ATableThatIsAListWhenNarrowStandsOnce()
  {
    string[] Lamps(string name, int count, int cols) => Enumerable.Range(1, count).SelectMany(number => (string[])[.. Wrapped($"● Step {number} of {name} came before the lamps ({name}-{number - 1})", cols), $"● Bash(look at {name} {number})", $"  ⎿  value {number * 31 + 7}", $"     … +{(cols < 100 ? 9 : 7)} lines (ctrl+o to expand)", "", .. cols >= 60
      ? (string[])["  ┌─────────┬" + new string('─', cols - 20) + "┐", "  │ What    │ " + $"Told in {name}".PadRight(cols - 21) + "│", "  ├─────────┼" + new string('─', cols - 20) + "┤",
        "  │ Lamp " + $"{number}".PadRight(3) + "│ " + $"It hung by the path all night and was looked at twice before the rain came down on it ({name}-lamp-{number - 1})".PadRight(cols - 21) + "│", "  └─────────┴" + new string('─', cols - 20) + "┘", ""]
      : [$"  What: Lamp {number}", .. Wrapped($"  Told in {name}: It hung by the path all night and was looked at twice before the rain came down on it ({name}-lamp-{number - 1})", cols)]]).ToArray();
    // What the header's second row still shows, and what stands in a row of its own then.
    string[] Head(int cols) => cols >= 60 ? ["▐▛███▛█   Claude Code v2.1.358", "▝▜██████▀  Opus 5.5 with xhigh effort · Usage Billing", ""] : ["           Claude Code v2.1.358", " ▐▛███▛█   Opus 5.5 with xhigh e…", "▝▜██████▀  Usage Billing", ""];
    var saved = Add(Printed([.. Head(137), .. Lamps("old", 6, 137)], 137), More([.. Head(137), .. Note, .. Lamps("now", 6, 137)], 137));
    foreach (var marks in Both) foreach (var narrow in new[] { 37, 48 })
    {
      TerminalRedraw.Piece To(TerminalRedraw.Piece from, int cols)
      {
        var size = new TerminalSize(cols, 40); var tall = TerminalRedraw.TallRows(size)!.Value; string[] rows = [.. Head(cols), .. Note, .. Lamps("now", 6, cols), .. TextBox(cols)];
        var onTall = (marks ? "" : Painted(Screen(from), from.Size.Columns, cols, tall)) + Drawn(rows, cols, tall, marks); var onReal = (marks ? "" : Painted(rows.TakeLast(39), cols, cols, 40)) + Drawn(rows, cols, 40, marks);
        return new(TerminalRedraw.Compose(TerminalRedraw.Before.Read([from])!, size, tall, onTall, true, onReal, "", out _, out _)!, size);
      }
      var kept = To(To(saved, narrow), 137); var first = Texts(kept).Length; Assert.True(first <= Texts(saved).Length + 3); // the narrow header's own rows, once
      for (var turn = 0; turn < 3; turn++)
      {
        kept = To(To(kept, narrow), 137); var rows = Texts(kept); var here = $"{narrow}, turn {turn}, marks {marks}"; Assert.Equal(first, rows.Length);
        foreach (var name in new[] { "old", "now", "old-lamp", "now-lamp" }) EachOnce(name, 6, rows, here);
        Assert.Equal(6, Rows("Told in now", rows)); Assert.Equal(0, Rows("What:", rows));
      }
    }
  }
  [Fact] public void ARedrawIsOneLineOfNumbers()
  {
    var line = Redraw(Shortened(false), 160, Newest).Measure.Line;
    Assert.Matches(@"^old rows \d+, drawing \d+, kept above it \d+, taken away as copies 0, its words found$", line);
    // Real recordings through the console host: its own painting is not taken for new text.
    var before = TerminalRedraw.Before.Read([new(Recorded["before"], Wide)])!;
    TerminalRedraw.Compose(before, Narrow, 1000, Recorded["narrowTall"], true, Recorded["narrow"], "", out _, out var measure);
    Assert.True(measure.Kept == 0, measure.Line); Assert.Equal(0, measure.Copies); Assert.Equal(Shown(Recorded["before"], Wide).Length, measure.Old);
  }
}
