using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

// A made-up program that prints and draws as Claude Code does; every message has words of its own, so it is known how often each
// must stand in the text. Also behind a real console in the worker's own test (TerminalDeck.Windows.Tests).
internal static class Clo31MadeUpProgram
{
  // Edge: a row the program cuts at the pane's edge ("… about item-1…").
  internal abstract record Said;
  internal sealed record Say(string Words) : Said;
  internal sealed record Tool(string Title, string Out) : Said;
  internal sealed record Edge(string Row) : Said;
  internal sealed record NoteOf : Said;
  internal static readonly Said Note = new NoteOf();

  internal static List<string> Wrapped(string text, int cols)
  {
    var rows = new List<string> { "" };
    foreach (var word in text.Split(' ').SelectMany(w => w.Chunk(cols - 5).Select(c => new string(c))))
    {
      if (rows[^1].Length + word.Length + 1 > cols - 4) rows.Add(" ");
      rows[^1] += (rows[^1].Length == 0 ? "" : " ") + word;
    }
    return rows;
  }
  internal static string Cut(string row, int cols) => row.Length <= cols ? row : row[..(cols - 1)] + "…";
  internal static IEnumerable<string> Rows(Said said, int cols)
  {
    string[] rows = said switch
    {
      Say say => [.. Wrapped("⏺ " + say.Words, cols), ""],
      Tool tool => [.. Wrapped($"⏺ Bash({tool.Title})", cols), $"  ⎿  {tool.Out}", "     … +23 lines (ctrl+o to expand)", ""],
      Edge edge => [Cut("⏺ " + edge.Row, cols), ""],
      _ => ["✻ Conversation compacted (ctrl+o for history)", ""],
    };
    // Never a row wider than the pane.
    return rows.SelectMany(row => row.Length > cols ? (string[])[row[..(cols - 1)], "     " + row[(cols - 1)..]] : [row]);
  }
  internal static readonly string[] Header = ["▐▛███▜▌   Claude Code v2.1.355", "▝▜█████▛▘  Opus with medium effort · Max", "  ▘▘ ▝▝    ~/Projects/A Shop With A Long Name", ""];
  internal const string Back = "\r\n\u001b[2C\u001b[3A";
  internal static string[] TextBox(int cols) => [new('─', cols), "❯ ", new('─', cols), new([.. "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt".Take(cols)])];
  internal static string[] Page(IEnumerable<Said> talk, int cols) => [.. Header.Select(r => Cut(r, cols)), .. talk.SelectMany(s => Rows(s, cols)), .. TextBox(cols)];
  internal static string Drawing(IEnumerable<Said> talk, int cols, int rows) =>
    "\u001b[?2026h\u001b[H" + string.Concat(Enumerable.Repeat("\u001b[2K\u001b[1B", rows)) + "\u001b[H" + string.Join("\r\n", Page(talk, cols).TakeLast(rows - 1)) + Back + "\u001b[?2026l";
  internal static string More(IEnumerable<Said> talk, int cols) =>
    "\u001b[?2026h\u001b[1A\r\u001b[J" + string.Join("\r\n", talk.SelectMany(s => Rows(s, cols)).Concat(TextBox(cols))) + Back + "\u001b[?2026l";
  internal static TerminalRedraw.Piece Screen(IEnumerable<Said> talk, int cols) => new(string.Join("\r\n", Page(talk, cols)) + Back, new(cols, 40));
  internal static TerminalRedraw.Piece Add(TerminalRedraw.Piece kept, string text) => kept with { Text = kept.Text + text };
  internal static Said Step(string name) => new Tool($"S=/private/tmp/work/a-folder/scratchpad; python3 -I \"$S/step.py\" {name})", $"result of {name})");
  internal static Said Told(string name) => new Say($"Sentence {name}) says what was found in this step and what is done about it, long enough to be cut.");
  internal static Said[] Many(int from, int to, Func<int, Said> one) => Enumerable.Range(from, to - from).Select(one).ToArray();
  internal static string Text(TerminalRedraw.Piece kept)
  {
    var sheet = new TerminalSheet(kept.Size); sheet.Feed(kept.Text); return string.Concat(sheet.Filled.Select(r => r.Text)).Replace(" ", "");
  }
  internal static int Count(string words, string text) => text.Split(words.Replace(" ", "")).Length - 1;
  internal static void AssertCount(int times, string words, string text, string where) => Assert.True(Count(words, text) == times, $"{where}: \"{words}\" stands {Count(words, text)} times, not {times}");
}
