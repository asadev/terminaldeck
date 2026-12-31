using System.Text;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

// Mac lane/fin31-redraw, 31 December: synthetic recorded screen bytes only.
public sealed partial class TerminalRedrawTests
{
  private static string PortEdge(string row, int cols) => row.Length <= cols ? row : row[..(cols - 1)] + "…";
  private static string[] PortSaid(string name, int cols) => Wrapped($"● Sentence {name} says what was found in this step and what is done about it.", cols);
  private static string[] PortPage(IEnumerable<string> body, int cols) => [.. Header.Select(r => PortEdge(r, cols)), .. body, .. TextBox(cols).Select(r => PortEdge(r, cols))];

  [Fact] public void AWipeWithNothingBehindItIsNoClear()
  {
    var kept = Shortened(false);
    foreach (var codes in Wipes) foreach (var height in new[] { 9, 14, 40 })
    {
      string[] whole = [.. Header, .. Newest(160), .. Talk("more", 5, 160), .. TextBox(160)];
      var tall = Drawn(whole, 160, 1000, true); var real = Drawn(whole, 160, height, true);
      var framed = "\u001b[?2026h" + codes + "\u001b[?2026l";
      var rows = Texts(Composed(kept, 160, height, tall + framed, real));
      foreach (var (name, count) in new[] { ("early", 40), ("late", 6), ("new", 30), ("more", 5) }) EachOnce(name, count, rows, $"empty frame, {height} rows");
      rows = Texts(Composed(kept, 160, height, tall + framed, Drawn([.. Header, .. TextBox(160)], 160, height, true)));
      Assert.DoesNotContain(rows, r => r.Contains("early-") || r.Contains("late-") || r.Contains("new-") || r.Contains("more-") || r.Contains("Finding"));
      foreach (var drawn in Both)
      {
        // Windows exposes the two completed buffers rather than Mac's Flow:
        // an empty real buffer with only wipe codes is the timed-out drawing.
        var size = new TerminalSize(160, height);
        var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, 1000, drawn ? tall : "", drawn, codes, "", out var rest, out _);
        Assert.Equal("", rest); rows = Shown(Assert.IsType<string>(text), size);
        foreach (var (name, count) in new[] { ("early", 40), ("late", 6), ("new", 30), ("more", drawn ? 5 : 0) })
          EachOnce(name, count, rows, $"nothing after wipe, tall drawn {drawn}, {height} rows");
      }
    }
  }

  [Fact] public void LinesBesideRowsThatWereCutStay()
  {
    string[] names = ["shop-alpha", "shop-beta", "shop-gamma", "shop-delta"];
    string[] Tree(int cols, string day) => [.. PortSaid("before", cols), $"  Lamp one is lit ({day}-0)",
      .. names.Select(name => PortEdge($"  Wrote the long report about {name}", cols)),
      $"  Lamp two is lit ({day}-1)", $"  Lamp three is lit ({day}-2)", "", .. PortSaid("behind", cols)];
    foreach (var height in new[] { 14, 40 })
    {
      var kept = Printed([.. Header, .. Tree(120, "day")], 120);
      var narrow = PortPage(Tree(29, "day"), 29); var wide = PortPage(Tree(120, "eve"), 120);
      var made = Composed(kept, 29, height, Drawn(narrow, 29, 1000, true), Drawn(narrow, 29, height, true));
      var cut = TerminalRedraw.Before.Read([made])!.Cut;
      Assert.Equal(4, cut.Count(row => names.Any(name => row.SequenceEqual(("Wrotethelongreportabout" + name).EnumerateRunes().Select(r => r.Value)))));
      var rows = Texts(Composed(made, 120, height, Drawn(wide, 120, 1000, true), Drawn(wide, 120, height, true)));
      foreach (var day in new[] { "day", "eve" }) Assert.Equal(new[] { 1, 1, 1 }, Times(day, 3, rows));
      foreach (var name in names) Assert.Equal(1, Rows("report about " + name, rows));
    }
  }

  [Fact] public void AWholeRowIsNotReplacedByItsOwnCutForm()
  {
    string[] Tree(int cols) => [.. PortSaid("before", cols), PortEdge("● Wrote the long report about shop-alpha", cols), "", .. PortSaid("behind", cols)];
    foreach (var height in new[] { 9, 14, 40 })
    {
      var kept = Printed([.. Header, .. Tree(120)], 120); var narrow = PortPage(Tree(29), 29);
      var made = Composed(kept, 29, height, Drawn(narrow, 29, 1000, true), Drawn(narrow, 29, height, true));
      Assert.Equal(1, string.Concat(Texts(made)).Replace(" ", "").Split("Wrotethelongreportaboutshop-alpha").Length - 1);
      foreach (var body in new[] { Tree(120), [.. Note, .. Talk("new", 3, 120)] })
      {
        var wide = PortPage(body, 120);
        var rows = Texts(Composed(made, 120, height, Drawn(wide, 120, 1000, true), Drawn(wide, 120, height, true)));
        Assert.Equal(1, Rows("report about shop-alpha", rows));
      }
    }
  }

  [Fact] public void AnOlderRowWithTheSameWordsAsACutOneStays()
  {
    const string row = "● Wrote the long report about shop-alpha", words = "Wrotethelongreportaboutshop-alpha";
    foreach (var height in new[] { 9, 14, 40 })
    {
      var kept = Printed([.. Header, row, "", .. PortSaid("before", 120), row, "", .. PortSaid("behind", 120)], 120);
      var before = TerminalRedraw.Before.Read([kept])!;
      before.Cut = [("●" + words).EnumerateRunes().Select(r => r.Value).ToArray()];
      var wide = PortPage(["● Wrote the long report about shop-omega", "", .. PortSaid("before", 120), row, "", .. PortSaid("behind", 120)], 120);
      var size = new TerminalSize(120, height);
      var result = TerminalRedraw.Compose(before, size, 1000, Drawn(wide, 120, 1000, true), true, Drawn(wide, 120, height, true), "", out var rest, out _);
      Assert.Equal("", rest); var rows = Shown(Assert.IsType<string>(result), size);
      Assert.Equal(2, Rows("report about shop-alpha", rows)); Assert.Equal(1, Rows("report about shop-omega", rows));
    }
    foreach (var height in new[] { 9, 14, 40 })
    {
      string[] Tree(int cols, int count)
      {
        string[] one = [PortEdge(row, cols), ""];
        string[] whole = [.. Note, .. PortSaid("before", cols), .. one, .. PortSaid("behind", cols)];
        return count > 1 ? [.. whole, .. one] : whole;
      }
      var kept = Printed([.. Header, row, "", .. Tree(120, 1)], 120);
      var narrow = PortPage(Tree(29, 1), 29); var wide = PortPage(Tree(120, 2), 120);
      var made = Composed(kept, 29, height, Drawn(narrow, 29, 1000, true), Drawn(narrow, 29, height, true));
      string[] third = [PortEdge(row, 29), "", .. TextBox(29).Select(r => PortEdge(r, 29))];
      made = Add(made, "\u001b[?2026h\u001b[1A\r\u001b[J" + string.Join("\r\n", third) + BackUp + "\u001b[?2026l");
      var rows = Texts(Composed(made, 120, height, Drawn(wide, 120, 1000, true), Drawn(wide, 120, height, true)));
      Assert.Equal(3, Rows("report about shop-alpha", rows)); Assert.Equal(0, Rows("abou…", rows));
    }
  }

  [Fact] public void AnOldMessageThatStandsInHisTextBoxAgainStays()
  {
    const string message = "❯ look at all of the lamps by the path once more";
    var line = new string('─', 160);
    string[] typing = [line, message, line, "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"];
    foreach (var height in new[] { 9, 14, 40 })
    {
      var kept = Printed([.. Header, message, "", .. Header, .. Note, .. Talk("new", 3, 160)], 160);
      string[] whole = [.. Header, .. Note, .. Talk("new", 3, 160), .. typing];
      var rows = Texts(Composed(kept, 160, height, Drawn(whole, 160, 1000, true), Drawn(whole, 160, height, true)));
      Assert.Equal(2, Rows(message, rows)); Assert.Equal(1, Rows("Claude Code v", rows)); EachOnce("new", 3, rows, $"old message, {height} rows");
      kept = Printed([.. Header, .. Talk("early", 20, 160), message, ""], 160);
      string[] before = [.. Header, .. Talk("early", 20, 160), message, "", .. TextBox(160)];
      foreach (var codes in Wipes)
      {
        rows = Texts(Composed(kept, 160, height, Drawn(before, 160, 1000, true) + codes, Drawn([.. Header, .. typing], 160, height, true)));
        Assert.Equal(0, Rows("early-", rows));
      }
    }
  }

  [Fact] public void HisClearInAVeryOldClaudeCodeClears()
  {
    static string[] Framed(string[] rows, int wide) => ["╭" + new string('─', wide) + "╮", .. rows.Select(row => "│" + row.PadRight(wide) + "│"), "╰" + new string('─', wide) + "╯"];
    string[] head = [.. Framed([" ✻ Welcome to Claude Code!", "", "   /help for help, /status for your current setup", "", "   cwd: C:\\Projects\\A Shop"], 52), ""];
    string[] box = [.. Framed([" > "], 156), "  ? for shortcuts"];
    var old = Talk("early", 20, 160);
    var kept = new TerminalRedraw.Piece(string.Join("\r\n", head.Concat(old).Concat(box)) + BackUp, new(160, 40));
    string[] left = ["> /clear", "  ⎿  (no content)", ""];
    string[] tips = [" Tips for getting started:", "", " 1. Run /init to create a CLAUDE.md file with instructions for Claude", " 2. Be as specific as you would with another engineer", ""];
    foreach (var codes in Wipes) foreach (var height in new[] { 9, 14, 40 }) foreach (var moment in new[] { Moment.InTheTall, Moment.Between, Moment.InTheReal })
    {
      string[] At(string[] now)
      {
        string[] before = [.. head, .. old, .. box], after = [.. head, .. now, .. box];
        string Wiping(int rows) => "\u001b[?2026h" + codes + string.Join("\r\n", after.TakeLast(rows - 1)) + BackUp + "\u001b[?2026l";
        return Texts(moment switch
        {
          Moment.InTheTall => Composed(kept, 160, height, Wiping(1000), Drawn(after, 160, height, true)),
          Moment.Between => Composed(kept, 160, height, Drawn(before, 160, 1000, true) + codes, Drawn(after, 160, height, true)),
          _ => Composed(kept, 160, height, Drawn(before, 160, 1000, true), Wiping(height))
        });
      }
      foreach (var now in new[] { Array.Empty<string>(), left, tips }.Where(now => now.Length == 0 || height == 40 || moment == Moment.InTheTall))
      {
        var rows = At(now); Assert.Equal(0, Rows("early-", rows)); Assert.True(Rows("Welcome to Claude Code!", rows) <= 1, $"{height} rows, {moment}");
      }
      foreach (var now in new string[][] { ["> /compact", "  ⎿  Compacted. ctrl+r to see full summary", ""], Talk("new", 6, 160) })
        Assert.DoesNotContain(0, Times("early", 20, At(now)));
    }
  }

  [Fact] public void LinesAcrossAPageWithoutATextBoxStayAtEveryHeightAndTableEdge()
  {
    var line = new string('─', 120);
    string[] page = [.. Header, "● The report of the first day, with its end between two lines.", "", line,
      "  The total of the first day is told here (total-0)", line, "  And a last word under it (total-1)"];
    static string Edge(string a, string b, string c) => a + new string('─', 12) + b + new string('─', 40) + c;
    static string Cells(string a, string b) => "│ " + a.PadRight(11) + "│ " + b.PadRight(39) + "│";
    string[] table = [.. Header, "● The report of the first day, with a table at its end.", "", Edge("┌", "┬", "┐"),
      Cells("Morning", "eleven lamps were lit (total-0)"), Edge("├", "┼", "┤"), Cells("Evening", "nine lamps were lit (total-1)"), Edge("└", "┴", "┘")];
    string[] drawn = [.. Header, .. Note, .. Talk("new", 3, 120), .. TextBox(120)];
    foreach (var body in new[] { page, table }) foreach (var height in new[] { 14, 24, 40, 70 })
    {
      var kept = new TerminalRedraw.Piece(string.Join("\r\n", body), new(120, height));
      var rows = Texts(Composed(kept, 120, height, Drawn(drawn, 120, 1000, true), Drawn(drawn, 120, height, true)));
      Assert.Equal(new[] { 1, 1 }, Times("total", 2, rows)); EachOnce("new", 3, rows, $"page without text box, {height} rows");
    }
  }

  [Fact] public void AShorteningBetweenTheTwoDrawingsLeavesNoTitleTwice()
  {
    string[] start = [.. Header, .. Note, .. Talk("early", 6, 160)]; var kept = Printed(start, 160);
    string[] first = [.. start, .. Talk("ready", 1, 160), .. Talk("mid", 12, 160), .. TextBox(160)];
    string[] second = [.. Header, .. Note, .. Talk("ready", 1, 160), .. TextBox(160)];
    foreach (var marks in Both)
    {
      var rows = Texts(Composed(kept, 160, 40, Drawn(first, 160, 1000, marks), Drawn(second, 160, 40, marks)));
      EachOnce("ready", 1, rows, "shortening between drawings"); EachOnce("early", 6, rows, "shortening between drawings");
      EachOnce("mid", 12, rows, "shortening between drawings"); Assert.Equal(1, Rows("Claude Code v", rows));
    }
  }

  [Fact] public void ALongCommandAtTheTopOfTheTallScreenStandsOnce()
  {
    static string[] LongTool(int number, int cols)
    {
      var rest = $"Bash(S=/private/tmp/work/a-folder-with-a-rather-long-name-of-its-own/scratchpad/steps/step.py; echo \"$S\" result long-{number})";
      var first = Math.Min(rest.Length, cols - 3); var rows = new List<string> { "● " + rest[..first] }; rest = rest[first..];
      while (rest.Length > 0)
      {
        var count = Math.Min(rest.Length, cols - 7); rows.Add("      " + rest[..count]); rest = rest[count..];
      }
      return [.. rows, "  ⎿  (No output)", ""];
    }
    foreach (var marks in Both) for (var more = 0; more < 7; more++)
    {
      string[] Tree(int cols) => [.. Enumerable.Range(0, 170).SelectMany(n => LongTool(n, cols)), .. Enumerable.Range(0, more).Select(n => $"  row {n} of the end"), ""];
      var kept = Printed([.. Header, .. Tree(137)], 137); var before = Texts(kept).Count(r => r.Length > 0);
      foreach (var cols in new[] { 37, 45, 137 })
      {
        kept = Redraw(kept, cols, Tree, marks).Kept;
        EachOnce("long", 170, Texts(kept), $"{more} end rows, {cols} columns, marks {marks}");
      }
      Assert.Equal(before, Texts(kept).Count(r => r.Length > 0));
    }
  }

  [Fact] public void ADrawingAfterTheRedrawGaveUpDoublesNothing()
  {
    var saved = Printed([.. Header, .. Note, .. Talk("early", 20, 160)], 160);
    foreach (var height in new[] { 40, 1000 })
    {
      string[] lateRows = [.. Header, .. Note, .. Talk("early", 20, 90), .. TextBox(90)];
      var late = new TerminalRedraw.Piece(Drawn(lateRows, 90, height, true) + More([.. Note, .. Talk("new", 3, 90)], 90), new(90, 40));
      // A timeout kept the original readable screen. The complete late drawing
      // is recorded separately, as well as after a replay has been rendered.
      var sheet = new TerminalSheet(late.Size); sheet.Feed(late.Text);
      var filled = sheet.Filled;
      // Rendering removes the frame delimiters; retain the known drawing's
      // provenance instead of guessing whether repeated words were new work.
      var rendered = new TerminalRedraw.Piece(string.Join("\r\n", filled.Select((_, row) => TerminalSheet.Write(filled, row, 1, late.Size.Columns))), late.Size, Drawing: true);
      // Legacy raw replay could flatten a late frame into the same-width
      // stream. Its complete marked frame still identifies its own bytes.
      var sameWidth = Printed([.. Header, .. Note, .. Talk("early", 20, 90)], 90);
      IReadOnlyList<TerminalRedraw.Piece>[] recordings = [[saved, late], [saved, rendered], [new(sameWidth.Text + late.Text, late.Size)]];
      foreach (var recorded in recordings)
      {
        var before = TerminalRedraw.Before.Read(recorded)!;
        string[] next = [.. Header, .. Note, .. Talk("new", 3, 90), .. TextBox(90)];
        var text = TerminalRedraw.Compose(before, new(90, 40), 1000, Drawn(next, 90, 1000, true), true, Drawn(next, 90, 40, true), "", out var rest, out _);
        Assert.Equal("", rest); var rows = Shown(Assert.IsType<string>(text), new(90, 40));
        EachOnce("early", 20, rows, $"late drawing of {height} rows"); EachOnce("new", 3, rows, $"late drawing of {height} rows");
      }
    }
  }
}
