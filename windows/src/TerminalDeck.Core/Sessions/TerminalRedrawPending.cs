using System.Globalization;
using System.Text;

namespace TerminalDeck.Core.Sessions;

public static partial class TerminalRedraw
{
  // Only unfinished drawing/control bytes stay in the pending transaction.
  // An oversized drawing is pressed into cells, never cut through ANSI or a
  // character. One indivisible unfinished control string can exceed the cap;
  // retaining its exact continuation is preferable to inventing its meaning.
  public static Piece RetainUnfinished(Piece piece, int mostBytes = SessionKeeper.MaximumReplayBytes)
  {
    ArgumentOutOfRangeException.ThrowIfNegativeOrZero(mostBytes);
    var start = UnfinishedStart(piece.Text);
    if (start < 0) return piece with { Text = "", Drawing = false };
    var tail = piece.Text[start..];
    if ((long)Encoding.UTF8.GetByteCount(tail) <= (long)mostBytes * 2)
      return piece with { Text = tail, Drawing = false };

    var sheet = new TerminalSheet(piece.Size);
    var consumed = sheet.Feed(tail);
    var rest = tail[consumed..];
    var columns = piece.Size.Columns;
    // Budget whole physical rows first. Lines then restores their natural
    // wrapping, including when the oldest retained row continued a lost row.
    var from = sheet.Past; var room = mostBytes;
    while (from > 0)
    {
      var cost = Bytes(TerminalSheet.Write(sheet.Rows, from - 1, 1, columns));
      if (cost > room) break;
      room -= cost; from--;
    }
    var history = Lines(sheet.Rows, from, sheet.Past, columns);
    var paint = Lines(sheet.Screen, 0, piece.Size.Rows, columns);
    var text = new StringBuilder("\u001b[?2026h\u001b[m\u001b]8;;\u0007\u001b[H\u001b[2J");
    foreach (var line in history) text.Append(line).Append("\r\n");
    // Push retained history above an exact full screen, then paint that screen
    // without letting a short last line change where the next input lands.
    text.Append('\n', piece.Size.Rows - 1).Append("\u001b[H").AppendJoin("\r\n", paint);
    var (column, row, full) = sheet.Cursor;
    if (full)
    {
      var cells = sheet.Screen[row].Cells;
      if (cells[column].Text == "" && column > 0) column--;
      var cell = cells[column];
      text.Append(CultureInfo.InvariantCulture, $"\u001b[{row + 1};{column + 1}H");
      AppendPendingStyle(text, cell.Style);
      text.Append(cell.Text ?? " "); // Recreate delayed wrap, including a wide final character.
    }
    else text.Append(CultureInfo.InvariantCulture, $"\u001b[{row + 1};{column + 1}H");
    AppendPendingStyle(text, sheet.Pen);
    text.Append(rest);
    return piece with { Text = text.ToString(), Drawing = false };
  }

  private static void AppendPendingStyle(StringBuilder text, TerminalSheet.Style style) =>
    text.Append(style.Sgr).Append("\u001b]8;").Append(style.Link.Length == 0 ? ";" : style.Link).Append('\u0007');

  private static int UnfinishedStart(string text)
  {
    const string opened = "\u001b[?2026h", closed = "\u001b[?2026l";
    var mark = -1; var bare = -1; var incomplete = -1;
    for (var at = 0; at < text.Length;)
    {
      if (text[at] == '\u001b')
      {
        var end = TerminalSheet.Sequence(text, at);
        if (end < 0) { incomplete = at; break; }
        var code = text.AsSpan(at, end - at);
        if (code.SequenceEqual(opened)) { mark = at; bare = -1; }
        else if (code.SequenceEqual(closed)) { mark = bare = -1; }
        else if (mark < 0 && (code.SequenceEqual("\u001b[H") || code.SequenceEqual("\u001b[1;1H")) &&
          text.AsSpan(end).StartsWith("\u001b[2K"))
        {
          if (BareFrame(text, at) is { } complete && complete.Start == at)
          { bare = -1; at = complete.End; continue; }
          bare = at;
        }
        at = Math.Max(at + 1, end);
      }
      else if (char.IsHighSurrogate(text[at]) && at + 1 == text.Length)
      { incomplete = at; break; }
      else at += at + 1 < text.Length && char.IsSurrogatePair(text[at], text[at + 1]) ? 2 : 1;
    }
    return mark >= 0 ? mark : bare >= 0 ? bare : incomplete;
  }
}
