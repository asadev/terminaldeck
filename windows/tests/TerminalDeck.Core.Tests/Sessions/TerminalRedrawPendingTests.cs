using System.Text;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class TerminalRedrawPendingTests
{
  private const string Open = "\u001b[?2026h", Close = "\u001b[?2026l";

  [Fact]
  public void OnlyTheLastUnmatchedMarkedFrameRemainsPending()
  {
    var tail = Open + "\u001b[Hnew unfinished rows";
    var piece = new TerminalRedraw.Piece(Open + "\u001b[Hfinished" + Close + " plain printing " + tail, new(90, 14)) { Drawing = true };
    var kept = TerminalRedraw.RetainUnfinished(piece);
    Assert.Equal(tail, kept.Text); Assert.Equal(piece.Size, kept.Size); Assert.False(kept.Drawing);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public void ACompletedFrameAndPlainPrintingLeaveNoPendingBytes(bool marked)
  {
    var frame = marked ? Open + "\u001b[H\u001b[2Kfinished" + Close : "\u001b[H\u001b[2K\u001b[1B\u001b[Hfinished\u001b[3A";
    Assert.Equal("", TerminalRedraw.RetainUnfinished(new(frame + " ordinary print", new(90, 14))).Text);
  }

  [Theory]
  [InlineData("\u001b[H")]
  [InlineData("\u001b[1;1H")]
  public void ABareFrameWaitsForItsCompleteCursorUpBoundary(string home)
  {
    var tail = home + "\u001b[2K\u001b[1B" + home + "rows still drawing";
    Assert.Equal(tail, TerminalRedraw.RetainUnfinished(new("old bytes" + tail, new(90, 14))).Text);
    Assert.Equal("", TerminalRedraw.RetainUnfinished(new(tail + "\u001b[3A", new(90, 14))).Text);
  }

  [Theory]
  [InlineData("\u001b")]
  [InlineData("\u001b[38;2;12;")]
  [InlineData("\u001b]8;;https://synthetic.invalid/unfinished")]
  public void AnIncompleteControlOrSurrogateIsRetainedExactly(string suffix)
  {
    Assert.Equal(suffix, TerminalRedraw.RetainUnfinished(new("fully processed text" + suffix, new(90, 14))).Text);
  }

  [Fact]
  public void ASplitSurrogateIsRetainedWithoutTestTransportReplacingIt()
  {
    var suffix = new string('\ud83d', 1);
    Assert.Equal(suffix, TerminalRedraw.RetainUnfinished(new("processed text" + suffix, new(90, 14))).Text);
  }

  [Fact]
  public void ANewEscapeTerminatesAnOscExactlyAsTheTerminalParserDoes()
  {
    var control = "\u001b]0;synthetic title " + Open + "\u0007";
    Assert.Equal(Open + "\u0007 plain", TerminalRedraw.RetainUnfinished(new(control + " plain", new(90, 14))).Text);
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public void AHugeOpenDrawingIsPressedWithoutChangingItsScreenCursorPenOrFuturePrinting(bool full)
  {
    var size = new TerminalSize(90, 14); const int budget = 4096;
    var recorded = Open + "\u001b[H\u001b[2J" + string.Join("\r\n", Enumerable.Range(0, 3000).Select(number =>
      $"\u001b[3{number % 7}mrecorded row {number:D4} " + new string('x', 65))) +
      "\u001b[6;1H\u001b[1;31;44m\u001b]8;id=proof;https://synthetic.invalid/cell\u0007" +
      (full ? new string('Q', size.Columns - 2) + "🦉" : "cursor position");
    var retained = TerminalRedraw.RetainUnfinished(new(recorded, size), budget);
    Assert.StartsWith(Open, retained.Text); Assert.DoesNotContain(Close, retained.Text);
    Assert.True(Encoding.UTF8.GetByteCount(retained.Text) < Encoding.UTF8.GetByteCount(recorded) / 4);
    Assert.InRange(Encoding.UTF8.GetByteCount(retained.Text), 0, budget + size.Columns * size.Rows * 32 + 512);
    var original = new TerminalSheet(size); Assert.Equal(recorded.Length, original.Feed(recorded));
    var pressed = new TerminalSheet(size); Assert.Equal(retained.Text.Length, pressed.Feed(retained.Text));
    SameVisibleState(original, pressed);
    Assert.Equal(original.Rows.Take(original.Past).TakeLast(3).Select(row => row.Text), pressed.Rows.Take(pressed.Past).TakeLast(3).Select(row => row.Text));
    var suffix = "Z\u001b[2A\u001b[4C\u001b[32mFUTURE PRINT" + Close;
    original.Feed(suffix); pressed.Feed(suffix); SameVisibleState(original, pressed);
  }

  [Fact]
  public void UnicodeAndASplitSurrogateRemainWholeAcrossPressAndContinuation()
  {
    var size = new TerminalSize(60, 9); const int budget = 2048;
    var recorded = Open + string.Join("\r\n", Enumerable.Range(0, 1800).Select(number => $"row {number:D4} 你好 e\u0301 🦉")) + "\ud83d";
    var retained = TerminalRedraw.RetainUnfinished(new(recorded, size), budget);
    Assert.EndsWith("\ud83d", retained.Text);
    Assert.InRange(Encoding.UTF8.GetByteCount(retained.Text), 0, budget + size.Columns * size.Rows * 32 + 512);
    var direct = new TerminalSheet(size); var directRest = recorded[direct.Feed(recorded)..];
    var pressed = new TerminalSheet(size); var pressedRest = retained.Text[pressed.Feed(retained.Text)..];
    var continuation = "\ude80 continued" + Close;
    direct.Feed(directRest + continuation); pressed.Feed(pressedRest + continuation);
    SameVisibleState(direct, pressed);
    Assert.DoesNotContain("\ufffd", string.Join('\n', pressed.Screen.Select(row => row.Text)));
  }

  [Fact]
  public void AnIndivisibleOversizedUnfinishedControlIsKeptWhole()
  {
    var control = "\u001b]8;;https://synthetic.invalid/" + new string('a', 3000);
    var retained = TerminalRedraw.RetainUnfinished(new(Open + "readable cells" + control, new(60, 9)), 128);
    Assert.EndsWith(control, retained.Text);
    Assert.True(Encoding.UTF8.GetByteCount(retained.Text) > 128); // Documented single-control exception.
  }

  private static void SameVisibleState(TerminalSheet expected, TerminalSheet actual)
  {
    Assert.Equal(expected.Cursor, actual.Cursor); Assert.Equal(expected.Pen, actual.Pen);
    Assert.Equal(expected.Screen.Count, actual.Screen.Count);
    for (var row = 0; row < expected.Screen.Count; row++)
      for (var column = 0; column < expected.Screen[row].Cells.Length; column++)
      {
        Assert.Equal(expected.Screen[row].Cells[column].Text, actual.Screen[row].Cells[column].Text);
        Assert.Equal(expected.Screen[row].Cells[column].Style, actual.Screen[row].Cells[column].Style);
      }
  }
}
