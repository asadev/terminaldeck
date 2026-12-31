using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed partial class TerminalRedrawTests
{
  [Fact]
  public void NewWordsInAnUnfinishedSupersededFrameRemainOnce()
  {
    var saved = Printed([.. Header, .. Talk("before-partial", 4, 160)], 160);
    var interrupted = new TerminalRedraw.Piece("\u001b[?2026h\u001b[H\u001b[2J" +
      string.Join("\r\n", Header.Concat(new[] { "● NEW PARTIAL ANSWER: these words were printed before the next size." })), new(110, 1000));
    var after = PortPage([.. Note, .. Talk("after-partial", 3, 120)], 120);
    var made = Composed(saved, 120, 40, Drawn(after, 120, 1000, true), Drawn(after, 120, 40, true), [interrupted]);
    var rows = Texts(made);
    Assert.Equal(1, Rows("NEW PARTIAL ANSWER:", rows)); EachOnce("before-partial", 4, rows, "interrupted drawing"); EachOnce("after-partial", 3, rows, "final drawing");
  }
  [Fact]
  public void AStandaloneScreenClearThenADelayedPrintKeepsAValidReadableBase()
  {
    // The console can split its clear and the next frame/printing across reads.
    // A bare screen clear is not the person's explicit scrollback clear.
    var saved = Printed([.. Header, "ORIGINAL READABLE ANSWER remains here.", "VISIBLE LAST NOTE remains here.", ""], 160);
    var before = Assert.IsType<TerminalRedraw.Before>(TerminalRedraw.Before.Read([saved]));
    var size = new TerminalSize(90, 14);
    var readable = TerminalRedraw.Readable(before, size, printed:
      [new("\u001b[2J", saved.Size), new("\r\nLATE DISTINCT PRINT after the clear.", saved.Size)]);
    var rows = Shown(readable, size);
    Assert.Equal(1, Rows("ORIGINAL READABLE ANSWER", rows));
    Assert.Equal(1, Rows("VISIBLE LAST NOTE", rows));
    Assert.Equal(1, Rows("LATE DISTINCT PRINT", rows));
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public void NewWordsInsideAnOvertakenCompletedFrameSurviveTheFinalCompaction(bool marked)
  {
    var saved = Printed([.. Header, .. Talk("base", 2, 160)], 160);
    var middle = PortPage([.. Note, .. Talk("inside", 2, 110)], 110);
    var overtaken = new TerminalRedraw.Piece(WaitDrawing(middle, 110, 1000, marked), new(110, 1000));
    var final = PortPage([.. Note, .. Talk("final", 2, 90)], 90);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, new(90, 40), 1000,
      WaitDrawing(final, 90, 1000, marked), true, WaitDrawing(final, 90, 40, marked), "", out var rest, out var measure, [overtaken]);
    Assert.Equal("", rest); Assert.True(measure.Complete);
    var rows = Shown(Assert.IsType<string>(text), new(90, 40));
    EachOnce("base", 2, rows, "initial readable words");
    EachOnce("inside", 2, rows, "new words existed only inside the overtaken frame");
    EachOnce("final", 2, rows, "the final compacted frame");
    Assert.Equal(1, Rows("Claude Code v", rows));
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public void RelativePrintingAfterACompletedFrameUsesItsOwnGridAndPromptCursor(bool marked)
  {
    var saved = Printed([.. Header, "SAVED SENTINEL ONE remains.", "SAVED SENTINEL TWO remains.", ""], 160);
    var body = new[] { "SAVED SENTINEL ONE remains.", "SAVED SENTINEL TWO remains.", "" }
      .Concat(Enumerable.Range(0, 9).Select(number => "DRAWN UNIQUE ROW " + number + " stays intact.")).Append("").ToArray();
    var frame = WaitDrawing(PortPage(body, 110), 110, 60, marked);
    // More moves relative to the prompt in that 110x60 frame, not the old
    // 160x40 prompt or the narrower final reading surface.
    var suffix = More(["POST FRAME PRINT follows all nine new rows.", ""], 110);
    var size = new TerminalSize(90, 14);
    var text = TerminalRedraw.Readable(TerminalRedraw.Before.Read([saved])!, size,
      printed: [new(frame + suffix, new(110, 60))]);
    var rows = Shown(text, size);
    Assert.Equal(1, Rows("SAVED SENTINEL ONE", rows)); Assert.Equal(1, Rows("SAVED SENTINEL TWO", rows));
    for (var number = 0; number < 9; number++) Assert.Equal(1, Rows("DRAWN UNIQUE ROW " + number + " stays intact.", rows));
    Assert.Equal(1, Rows("POST FRAME PRINT", rows));
    Assert.True(Array.FindIndex(rows, row => row.Contains("POST FRAME PRINT", StringComparison.Ordinal)) >
      Array.FindIndex(rows, row => row.Contains("DRAWN UNIQUE ROW 8", StringComparison.Ordinal)));
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public void ACompletedFrameWithTheExplicitOneOneHomeIsAccepted(bool marked)
  {
    var saved = Printed([.. Header, .. Talk("before", 2, 160)], 160);
    var final = PortPage([.. Note, .. Talk("after", 2, 90)], 90);
    string ExplicitHome(int rows) => WaitDrawing(final, 90, rows, marked).Replace("\u001b[H", "\u001b[1;1H", StringComparison.Ordinal);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([saved])!, new(90, 40), 1000,
      ExplicitHome(1000), true, ExplicitHome(40), "", out var rest, out var measure);
    Assert.Equal("", rest); Assert.True(measure.Complete);
    var shown = Shown(Assert.IsType<string>(text), new(90, 40));
    EachOnce("before", 2, shown, "explicit home keeps the readable base");
    EachOnce("after", 2, shown, "explicit home completes the new frame");
  }
}
