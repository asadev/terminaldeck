using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

// Recorded made-up bytes: these waits never launch a provider or touch a real session.
public sealed partial class TerminalRedrawTests
{
  private static string WaitDrawing(IEnumerable<string> rows, int cols, int height, bool marked)
  {
    if (marked) return Drawn(rows, cols, height, true);
    // Legacy hosts pass the complete bare drawing, with a cleared row for each
    // row of the page, and the final cursor move into the prompt.
    return "\u001b[H" + string.Concat(Enumerable.Repeat("\u001b[2K\u001b[1B", height)) + "\u001b[H" +
      string.Join("\r\n", rows.TakeLast(height - 1).Select(row => Wiped(row, cols))) + "\u001b[J" + BackUp;
  }

  [Theory] [InlineData(false)] [InlineData(true)]
  public void EveryOvertakenSizeKeepsItsDistinctPrintedTextExactlyOnce(bool marked)
  {
    var saved = Printed([.. Header, .. Talk("base", 4, 160)], 160);
    string[] First(int cols) => PortPage([.. Note, .. Talk("base", 4, cols), .. Talk("first", 2, cols)], cols);
    string[] Second(int cols) => PortPage([.. Note, .. Talk("base", 4, cols), .. Talk("first", 2, cols), .. Talk("second", 2, cols)], cols);
    var first = new TerminalRedraw.Piece(More(Talk("first", 2, 160), 160) + WaitDrawing(First(110), 110, 1000, marked), new(110, 1000));
    var second = new TerminalRedraw.Piece(More(Talk("second", 2, 110), 110) + WaitDrawing(Second(90), 90, 1000, marked), new(90, 1000));
    string[] final = PortPage([.. Note, .. Talk("final", 3, 120)], 120);
    var tall = More(Talk("third", 2, 90), 90) + WaitDrawing(final, 120, 1000, marked);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, new(120, 40), 1000,
      tall, true, WaitDrawing(final, 120, 40, marked), "", out var rest, out var measure, [first, second]);
    Assert.Equal("", rest); Assert.True(measure.Complete);
    var rows = Shown(Assert.IsType<string>(text), new(120, 40));
    foreach (var (name, count) in new[] { ("base", 4), ("first", 2), ("second", 2), ("third", 2), ("final", 3) })
      EachOnce(name, count, rows, $"two overtaken sizes, marked {marked}");
    Assert.Equal(1, Rows("Claude Code v", rows));
  }

  [Theory] [InlineData(false)] [InlineData(true)]
  public void PrintingAfterAGenuineClearSurvivesALaterCompactionWithoutRestoringPreclearText(bool marked)
  {
    var saved = Printed([.. Header, .. Talk("preclear", 6, 160)], 160);
    foreach (var wipe in Wipes)
    {
      string[] cleared = [.. Header, .. TextBox(110)];
      var first = new TerminalRedraw.Piece(wipe + WaitDrawing(cleared, 110, 1000, marked) + More(Talk("postclear", 3, 110), 110), new(110, 1000));
      var second = new TerminalRedraw.Piece(WaitDrawing(PortPage([.. Note, .. Talk("middle", 2, 90)], 90), 90, 1000, marked), new(90, 1000));
      // The program compacted away postclear before its final drawing. Those
      // printed words remain ours; none of the old preclear words do.
      var final = PortPage([.. Note, .. Talk("final", 2, 120)], 120);
      var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, new(120, 40), 1000,
        WaitDrawing(final, 120, 1000, marked), true, WaitDrawing(final, 120, 40, marked), "", out var rest, out var measure, [first, second]);
      Assert.Equal("", rest); Assert.True(measure.Complete);
      var rows = Shown(Assert.IsType<string>(text), new(120, 40));
      Assert.Equal(0, Rows("preclear-", rows)); EachOnce("postclear", 3, rows, "printed after clear"); EachOnce("final", 2, rows, "after compaction");
    }
  }

  private static TerminalRedraw.Piece WaitReadableBase() => Printed([.. Header, .. Talk("earlier", 12, 160),
    "● A complete answer was already readable before the resize.", "VISIBLE LAST NOTE: keep this line on the screen.", ""], 160);

  [Theory] [InlineData(false)] [InlineData(true)]
  public void AnEmptyOrFiveCharacterRealFrameKeepsTheLastReadableVisibleRows(bool marked)
  {
    var saved = WaitReadableBase();
    foreach (var height in new[] { 9, 14, 40 })
    {
      string[] partials = ["", "\u001b[H\u001b[2J", (marked ? "\u001b[?2026h" : "") + "\u001b[H\u001b[2JABCDE" + (marked ? "\u001b[?2026l" : "")];
      foreach (var partial in partials)
      {
        var size = new TerminalSize(90, height);
        var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, size, 1000, "", false, partial,
          "\u001b[?1004h", out var rest, out var measure);
        Assert.Equal("", rest); Assert.False(measure.Complete);
        var kept = Assert.IsType<string>(text); var rows = Shown(kept, size);
        EachOnce("earlier", 12, rows, $"unfinished real frame, {height} rows, marked {marked}");
        Assert.Equal(1, Rows("VISIBLE LAST NOTE:", rows)); Assert.Equal(1, Rows("A complete answer was already readable", rows));
        var screen = new TerminalSheet(size); screen.Feed(kept);
        Assert.Contains(screen.Screen, row => row.Text.Contains("VISIBLE LAST NOTE:", StringComparison.Ordinal));
        Assert.DoesNotContain(rows, row => row == "ABCDE"); Assert.Contains("\u001b[?1004h", kept);
      }
    }
  }

  [Fact] public void AnOpenMarkedFrameKeepsTheReadableScreenEvenAfterItHasEnoughLetters()
  {
    var saved = WaitReadableBase(); var size = new TerminalSize(90, 40);
    var unfinished = WaitDrawing(PortPage(Talk("unfinished", 3, 90), 90), 90, 40, true).Replace("\u001b[?2026l", "", StringComparison.Ordinal);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, size, 1000, "", false, unfinished, "", out var rest, out var measure);
    Assert.Equal("", rest); Assert.False(measure.Complete);
    var rows = Shown(Assert.IsType<string>(text), size);
    EachOnce("earlier", 12, rows, "an open frame"); Assert.Equal(1, Rows("VISIBLE LAST NOTE:", rows)); Assert.Equal(0, Rows("unfinished-", rows));
  }

  [Theory] [InlineData(false)] [InlineData(true)]
  public void ALaterCompletedFrameRepairsAnUnfinishedWaitExactlyOnce(bool marked)
  {
    var saved = WaitReadableBase(); var size = new TerminalSize(90, 40);
    var partial = (marked ? "\u001b[?2026h" : "") + "\u001b[H\u001b[2JABCDE" + (marked ? "\u001b[?2026l" : "");
    var fallback = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, size, 1000, "", false, partial, "", out _, out var waiting);
    Assert.False(waiting.Complete); var kept = new TerminalRedraw.Piece(Assert.IsType<string>(fallback), size);
    var finished = PortPage([.. Note, .. Talk("after", 3, 90)], 90);
    for (var turn = 0; turn < 2; turn++)
    {
      var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, 1000,
        WaitDrawing(finished, 90, 1000, marked), true, WaitDrawing(finished, 90, 40, marked), "", out var rest, out var measure);
      Assert.Equal("", rest); Assert.True(measure.Complete);
      kept = new(Assert.IsType<string>(text), size); var rows = Texts(kept);
      EachOnce("earlier", 12, rows, "completed late drawing"); EachOnce("after", 3, rows, "completed late drawing");
      Assert.Equal(1, Rows("VISIBLE LAST NOTE:", rows)); Assert.Equal(1, Rows("Claude Code v", rows)); Assert.DoesNotContain(rows, row => row == "ABCDE");
    }
  }

  [Fact] public void AHandStartedClaudeInAShellRequiresFocusReportingAndTheCursorInItsPrompt()
  {
    var size = new TerminalSize(90, 14);
    var replay = WaitDrawing(PortPage(["● A synthetic Claude reply.", ""], 90), 90, size.Rows, true);
    var modes = new TerminalModes(); modes.Scan("\u001b[?1004h");
    Assert.True(TerminalRedraw.Applies("shell", replay, size, modes));
    Assert.False(TerminalRedraw.Applies("shell", replay + "\u001b[1;1H", size, modes));
    Assert.False(TerminalRedraw.Applies("shell", "PS C:\\Workspace> ", size, modes));
    foreach (var provider in new[] { "codex", "gemini", "unknown" }) Assert.False(TerminalRedraw.Applies(provider, replay, size, modes));
    Assert.True(TerminalRedraw.Applies("claude", replay, size, modes));
    modes.Scan("\u001b[?1004l"); Assert.False(TerminalRedraw.Applies("shell", replay, size, modes));
    Assert.False(TerminalRedraw.Applies("shell", replay, size, new TerminalModes()));
  }
}
