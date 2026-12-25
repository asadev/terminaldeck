using System.Globalization;
using System.Text;
using TerminalDeck.Core.Platform;

namespace TerminalDeck.Core.Sessions;

// A terminal nobody sees: the rows a stream of output leaves, its history included, and the bytes that write
// those rows again somewhere else. It knows what Windows' console host sends and what Claude Code sends itself.
internal sealed class TerminalSheet
{
  internal sealed record Style(string Fore = "", string Back = "", string Marks = "", string Link = "")
  {
    public static readonly Style Plain = new();
    // Marks holds the plain attribute numbers in order ("1", "3", "7"), each once.
    public string Sgr => this is { Fore: "", Back: "", Marks: "" } ? "\u001b[m" : "\u001b[0" + (Marks.Length > 0 ? ";" + Marks : "") + (Fore.Length > 0 ? ";" + Fore : "") + (Back.Length > 0 ? ";" + Back : "") + "m";
    public Style With(int mark) => Marks.Split(';').Contains(Number(mark)) ? this : this with { Marks = Marks.Length == 0 ? Number(mark) : Marks + ";" + Number(mark) };
    public Style Without(params int[] marks) => this with { Marks = string.Join(';', Marks.Split(';').Where(m => m.Length > 0 && !marks.Select(Number).Contains(m))) };
    private static string Number(int value) => value.ToString(CultureInfo.InvariantCulture);
    // An erased cell keeps only the colour behind it.
    public Style Erased => Back.Length == 0 ? Plain : new(Back: Back);
    // A blank cell in this style can be seen.
    public bool Paints => Back.Length > 0 || Marks.Split(';').Any(m => m is "7" or "4" or "9" or "53");
  }
  // Text is null for an empty cell and "" for the right half of a wide character.
  internal struct Cell { public string? Text; public Style Style; }
  internal sealed class Row(int columns)
  {
    public readonly Cell[] Cells = Fill(columns, Style.Plain);
    // It continues the row above: the text ran on over the right edge.
    public bool Continues;
    public static Cell[] Fill(int columns, Style style) { var cells = new Cell[columns]; Array.Fill(cells, new Cell { Style = style }); return cells; }
    public string Text { get { var line = new StringBuilder(); foreach (var cell in Cells) line.Append(cell.Text ?? " "); return line.ToString().TrimEnd(); } }
    // Cells up to the last character, and up to the last one that shows anything.
    public int Written { get { var n = Cells.Length; while (n > 0 && Cells[n - 1].Text is null or " ") n--; return n; } }
    public int Painted { get { var n = Cells.Length; while (n > 0 && Cells[n - 1].Text is null or " " && !Cells[n - 1].Style.Paints) n--; return n; } }
  }

  public const int MostHistory = 20_000;
  private readonly int columns, height;
  private readonly List<Row> rows = [];
  private int first; // The row at the top of the screen.
  private int x, y, savedX, savedY, top, bottom;
  private bool full; // The last column was just written: the next character goes to the next row.
  private string last = "";
  public Style Pen { get; set; } = Style.Plain;
  public TerminalSheet(TerminalSize size)
  {
    columns = size.Columns; height = size.Rows; bottom = height - 1;
    for (var i = 0; i < height; i++) rows.Add(new(columns));
  }
  public IReadOnlyList<Row> Rows => rows;
  public IReadOnlyList<Row> Screen => rows.GetRange(first, height);
  public (int Column, int Row, bool Full) Cursor => (x, y, full);
  public bool Blank => rows.All(r => r.Written == 0);
  // How many rows have left the screen.
  public int Past => first;
  // History and screen, without the empty rows at the end.
  public List<Row> Filled { get { var n = rows.Count; while (n > 0 && rows[n - 1].Painted == 0) n--; return rows.GetRange(0, n); } }

  // Returns how much was read: a sequence cut off at the end is left for the next piece.
  public int Feed(string text)
  {
    for (var i = 0; i < text.Length;)
    {
      var c = text[i];
      if (c == '\u001b')
      {
        var end = Sequence(text, i); if (end < 0) return i;
        Run(text, i, end); i = end; continue;
      }
      if (c < ' ' || c == '\u007f')
      {
        if (c == '\r') { x = 0; full = false; }
        else if (c is '\n' or '\u000b' or '\u000c') { full = false; Down(); }
        else if (c == '\b') { x = Math.Max(0, x - 1); full = false; }
        else if (c == '\t') { x = Math.Min(columns - 1, (x / 8 + 1) * 8); }
        i++; continue;
      }
      var size = char.IsHighSurrogate(c) ? 2 : 1;
      if (i + size > text.Length) return i;
      Put(text.Substring(i, size), Width(size == 2 && char.IsLowSurrogate(text[i + 1]) ? char.ConvertToUtf32(c, text[i + 1]) : c)); i += size;
    }
    return text.Length;
  }

  // The end of the escape sequence at `start`, or -1 when it is not all here.
  internal static int Sequence(string text, int start)
  {
    var i = start + 1; if (i >= text.Length) return -1;
    if (text[i] == '[')
    {
      for (i++; i < text.Length; i++) if (text[i] is >= '@' and <= '~') return i + 1; else if (text[i] is < ' ' or > '~') return i;
      return -1;
    }
    if (text[i] is ']' or 'P' or '_' or '^' or 'X')
    {
      for (i++; i < text.Length; i++)
      {
        if (text[i] == '\u0007') return i + 1;
        if (text[i] == '\u001b') return i + 1 >= text.Length ? -1 : text[i + 1] == '\\' ? i + 2 : i;
      }
      return -1;
    }
    while (i < text.Length && text[i] is >= ' ' and <= '/') i++;
    return i < text.Length ? i + 1 : -1;
  }

  private Row At(int row) => rows[first + row];
  private void Put(string character, int width)
  {
    if (width == 0)
    {
      // An accent or a joiner belongs to the character before it.
      var at = full ? x : x - 1; if (at < 0) return;
      ref var cell = ref At(y).Cells[at]; if (cell.Text == "" && at > 0) cell = ref At(y).Cells[at - 1];
      if (cell.Text is { Length: > 0 }) cell.Text += character; return;
    }
    if (full || x + width > columns) { x = 0; full = false; Down(); At(y).Continues = true; }
    var row = At(y).Cells; Split(row, x); if (x + width < columns) Split(row, x + width);
    row[x] = new() { Text = character, Style = Pen }; if (width == 2) row[x + 1] = new() { Text = "", Style = Pen };
    last = character; x += width; if (x >= columns) { x = columns - 1; full = true; }
  }
  // Half of a wide character cannot stay.
  private static void Split(Cell[] row, int at) { if (row[at].Text == "" && at > 0) { row[at - 1].Text = null; row[at].Text = null; } }
  private void Down()
  {
    // Going to a row on purpose ends what it continued: the console host visits its rows again at every new size.
    if (y == bottom) Scroll(top, bottom, 1); else if (y < height - 1) { y++; At(y).Continues = false; }
  }
  private void Scroll(int from, int to, int count)
  {
    count = Math.Min(count, to - from + 1);
    if (from == 0 && to == height - 1)
    {
      for (var i = 0; i < count; i++) { rows.Add(Empty()); first++; }
      if (first > MostHistory) { rows.RemoveRange(0, first - MostHistory); first = MostHistory; }
      return;
    }
    rows.RemoveRange(first + from, count); for (var i = 0; i < count; i++) rows.Insert(first + to - count + 1, Empty());
  }
  private void ScrollBack(int from, int to, int count)
  {
    count = Math.Min(count, to - from + 1);
    rows.RemoveRange(first + to - count + 1, count); for (var i = 0; i < count; i++) rows.Insert(first + from, Empty());
  }
  private Row Empty() { var row = new Row(columns); if (Pen.Back.Length > 0) Array.Fill(row.Cells, new() { Style = Pen.Erased }); return row; }
  private void Erase(int row, int from, int to)
  {
    var line = At(row); if (from == 0) line.Continues = false;
    for (var i = Math.Max(0, from); i < Math.Min(columns, to); i++) line.Cells[i] = new() { Style = Pen.Erased };
  }

  private void Run(string text, int start, int end)
  {
    var kind = text[start + 1];
    if (kind == ']') { if (text.AsSpan(start + 2).StartsWith("8;")) Link(text[(start + 4)..end]); return; }
    if (kind != '[')
    {
      switch (kind)
      {
        case '7': savedX = x; savedY = y; break;
        case '8': x = Math.Min(savedX, columns - 1); y = Math.Min(savedY, height - 1); full = false; break;
        case 'D': Down(); break;
        case 'E': x = 0; full = false; Down(); break;
        case 'M': if (y == top) ScrollBack(top, bottom, 1); else y = Math.Max(0, y - 1); break;
        case 'c': for (var r = 0; r < height; r++) { Pen = Style.Plain; Erase(r, 0, columns); } x = y = top = 0; bottom = height - 1; full = false; break;
      }
      return;
    }
    var command = text[end - 1]; var body = text[(start + 2)..(end - 1)];
    if (body.Length > 0 && (body[0] is '?' or '>' or '<' or '=' || body[^1] is >= ' ' and <= '/')) return;
    if (command == 'm') { Pen = Paint(Pen, body); return; }
    var values = body.Split(';');
    int Number(int index = 0, int none = 1) => index < values.Length && int.TryParse(values[index], out var n) && n > 0 ? Math.Min(n, 100_000) : none;
    switch (command)
    {
      case 'H': case 'f': y = Math.Min(height, Number()) - 1; x = Math.Min(columns, Number(1)) - 1; break;
      case 'A': y = Math.Max(y >= top ? top : 0, y - Number()); break;
      case 'B': case 'e': y = Math.Min(y <= bottom ? bottom : height - 1, y + Number()); break;
      case 'C': case 'a': x = Math.Min(columns - 1, x + Number()); break;
      case 'D': x = Math.Max(0, x - Number()); break;
      case 'E': y = Math.Min(height - 1, y + Number()); x = 0; break;
      case 'F': y = Math.Max(0, y - Number()); x = 0; break;
      case 'G': case '`': x = Math.Min(columns, Number()) - 1; break;
      case 'd': y = Math.Min(height, Number()) - 1; break;
      case 'r': top = Math.Min(height, Number()) - 1; bottom = Math.Max(top, Math.Min(height, Number(1, height)) - 1); x = y = 0; break;
      case 'S': Scroll(top, bottom, Number()); return;
      case 'T': ScrollBack(top, bottom, Number()); return;
      case 'L': if (y >= top && y <= bottom) ScrollBack(y, bottom, Number()); break;
      case 'M':
        if (y >= top && y <= bottom)
        {
          var gone = Math.Min(Number(), bottom - y + 1);
          rows.RemoveRange(first + y, gone); for (var i = 0; i < gone; i++) rows.Insert(first + bottom - gone + 1, Empty());
        }
        break;
      case 'X': Erase(y, x, x + Number()); return;
      case 'P': case '@':
        var line = At(y).Cells; var count = Math.Min(Number(), columns - x);
        if (command == 'P') { Array.Copy(line, x + count, line, x, columns - x - count); Erase(y, columns - count, columns); }
        else { Array.Copy(line, x, line, x + count, columns - x - count); Erase(y, x, x + count); }
        break;
      case 'J':
        var part = Number(none: 0);
        if (part == 3) { rows.RemoveRange(0, first); first = 0; return; }
        if (part is 0 or 2) for (var r = part == 0 ? y + 1 : 0; r < height; r++) Erase(r, 0, columns);
        if (part == 0) Erase(y, x, columns);
        if (part == 1) { for (var r = 0; r < y; r++) Erase(r, 0, columns); Erase(y, 0, x + 1); }
        return;
      case 'K':
        var side = Number(none: 0);
        Erase(y, side == 0 ? x : 0, side == 1 ? x + 1 : columns); return;
      case 'b': for (var i = Math.Min(Number(), columns); i > 0 && last.Length > 0; i--) Put(last, 1); return;
      case 's': savedX = x; savedY = y; break;
      case 'u': x = Math.Min(savedX, columns - 1); y = Math.Min(savedY, height - 1); break;
      default: return;
    }
    full = false;
  }
  private void Link(string body)
  {
    // "8;parameters;address" up to its end mark.
    var split = body.IndexOf(';'); if (split < 0) return;
    var address = body[(split + 1)..].TrimEnd('\u0007', '\\', '\u001b');
    Pen = Pen with { Link = address.Length == 0 ? "" : body[..split] + ";" + address };
  }
  internal static Style Paint(Style pen, string body)
  {
    var values = body.Split(';');
    for (var i = 0; i < values.Length; i++)
    {
      var value = values[i]; var sub = value.IndexOf(':'); if (sub > 0 && value[..sub] is not ("38" or "48")) { if (value[..sub] == "4") pen = value[(sub + 1)..] == "0" ? pen.Without(4) : pen.With(4); continue; }
      if (!int.TryParse(sub > 0 ? value[..sub] : value, out var n)) n = 0;
      switch (n)
      {
        case 0: pen = Style.Plain with { Link = pen.Link }; break;
        case 1 or 2 or 3 or 4 or 5 or 7 or 8 or 9 or 53: pen = pen.With(n); break;
        case 21: pen = pen.With(4); break;
        case 22: pen = pen.Without(1, 2); break;
        case 23 or 24 or 25 or 27 or 28 or 29: pen = pen.Without(n - 20); break;
        case 55: pen = pen.Without(53); break;
        case >= 30 and <= 37 or >= 90 and <= 97: pen = pen with { Fore = value }; break;
        case >= 40 and <= 47 or >= 100 and <= 107: pen = pen with { Back = value }; break;
        case 39: pen = pen with { Fore = "" }; break;
        case 49: pen = pen with { Back = "" }; break;
        case 38 or 48 or 58:
          var colour = value;
          if (sub < 0)
          {
            var take = i + 1 < values.Length ? values[i + 1] == "2" ? 4 : values[i + 1] == "5" ? 2 : 0 : 0;
            if (take == 0 || i + take >= values.Length) return pen;
            colour = string.Join(';', values.Skip(i).Take(take + 1)); i += take;
          }
          if (n == 38) pen = pen with { Fore = colour }; else if (n == 48) pen = pen with { Back = colour };
          break;
      }
    }
    return pen;
  }

  // Columns a character takes. The console host counts the same way for everything Claude Code draws with.
  internal static int Width(int code)
  {
    if (code < 0x300) return 1;
    if (code is 0x200b or 0x200c or 0x200d or 0x2060 or 0xfeff || code is >= 0xfe00 and <= 0xfe0f or >= 0xe0100 and <= 0xe01ef or >= 0x1f3fb and <= 0x1f3ff) return 0;
    if (code <= 0xffff && CharUnicodeInfo.GetUnicodeCategory((char)code) is UnicodeCategory.NonSpacingMark or UnicodeCategory.EnclosingMark) return 0;
    return code is >= 0x1100 and <= 0x115f or 0x231a or 0x231b or 0x2329 or 0x232a or >= 0x23e9 and <= 0x23ec or 0x23f0 or 0x23f3 or 0x25fd or 0x25fe or 0x2614 or 0x2615 or >= 0x2648 and <= 0x2653
      or 0x267f or 0x2693 or 0x26a1 or 0x26aa or 0x26ab or 0x26bd or 0x26be or 0x26c4 or 0x26c5 or 0x26ce or 0x26d4 or 0x26ea or 0x26f2 or 0x26f3 or 0x26f5 or 0x26fa or 0x26fd or 0x2705 or 0x270a or 0x270b
      or 0x2728 or 0x274c or 0x274e or >= 0x2753 and <= 0x2755 or 0x2757 or >= 0x2795 and <= 0x2797 or 0x27b0 or 0x27bf or 0x2b1b or 0x2b1c or 0x2b50 or 0x2b55
      or >= 0x2e80 and <= 0x303e or >= 0x3041 and <= 0xa4cf or >= 0xa960 and <= 0xa97f or >= 0xac00 and <= 0xd7a3 or >= 0xf900 and <= 0xfaff or >= 0xfe30 and <= 0xfe6f or >= 0xff00 and <= 0xff60 or >= 0xffe0 and <= 0xffe6
      or 0x1f004 or 0x1f0cf or 0x1f18e or >= 0x1f191 and <= 0x1f19a or >= 0x1f200 and <= 0x1f320 or >= 0x1f32d and <= 0x1f335 or >= 0x1f337 and <= 0x1f37c or >= 0x1f37e and <= 0x1f393 or >= 0x1f3a0 and <= 0x1f3ca
      or >= 0x1f3cf and <= 0x1f3d3 or >= 0x1f3e0 and <= 0x1f3f0 or 0x1f3f4 or >= 0x1f3f8 and <= 0x1f43e or 0x1f440 or >= 0x1f442 and <= 0x1f4fc or >= 0x1f4ff and <= 0x1f53d or >= 0x1f54b and <= 0x1f567 or 0x1f57a
      or 0x1f595 or 0x1f596 or 0x1f5a4 or >= 0x1f5fb and <= 0x1f64f or >= 0x1f680 and <= 0x1f6c5 or 0x1f6cc or >= 0x1f6d0 and <= 0x1f6d7 or >= 0x1f6dc and <= 0x1f6df or 0x1f6eb or 0x1f6ec or >= 0x1f6f4 and <= 0x1f6fc
      or >= 0x1f7e0 and <= 0x1f7eb or >= 0x1f90c and <= 0x1f9ff or >= 0x1fa70 and <= 0x1faff or >= 0x20000 and <= 0x3fffd ? 2 : 1;
  }

  // One row and those that continue it, as bytes. A coloured bar with nothing written at its end stops at `width`,
  // so it does not run on into empty rows on a narrower screen.
  public static string Write(IReadOnlyList<Row> rows, int start, int count, int width)
  {
    var line = new StringBuilder(); var pen = Style.Plain; var lastRow = start + count - 1;
    var written = 0; for (var r = start; r <= lastRow; r++) if (rows[r].Written is > 0 and var n) written = (r - start) * rows[start].Cells.Length + n;
    var painted = (lastRow - start) * rows[start].Cells.Length + rows[lastRow].Painted;
    var left = Math.Max(written, Math.Min(width, painted));
    for (var r = start; r <= lastRow && left > 0; r++)
    {
      var cells = rows[r].Cells;
      for (var i = 0; i < Math.Min(left, cells.Length); i++)
      {
        if (cells[i].Text == "") continue;
        if (cells[i].Style != pen)
        {
          if (cells[i].Style.Link != pen.Link) line.Append("\u001b]8;").Append(cells[i].Style.Link.Length == 0 ? ";" : cells[i].Style.Link).Append('\u0007');
          if ((cells[i].Style with { Link = "" }) != (pen with { Link = "" })) line.Append(cells[i].Style.Sgr);
          pen = cells[i].Style;
        }
        line.Append(cells[i].Text ?? " ");
      }
      left -= cells.Length;
    }
    if (pen.Link.Length > 0) line.Append("\u001b]8;;\u0007");
    if ((pen with { Link = "" }) != Style.Plain) line.Append("\u001b[m");
    return line.ToString();
  }
}
