using System.Text;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31LkRecordingTests
{
  private const string Earlier = "An earlier answer must remain exactly once.";
  private const string Heading = "Usage report - Prompt cache main";
  private static string[] Page(int columns, int age = 10)
  {
    var words = $"This cache paragraph describes the current readout with a stable introductory anchor and an age of {age} minutes followed by the same exact explanatory ending that must remain complete.".Split(' ');
    var paragraph = new List<string> { "        " };
    foreach (var word in words)
    {
      if (paragraph[^1].Length + word.Length + 1 > columns - 2) paragraph.Add("        ");
      paragraph[^1] += (paragraph[^1].Length == 8 ? "" : " ") + word;
    }
    return [Heading, "", .. paragraph, "", .. Enumerable.Range(0, 72).Select(i => $"Usage detail {i:00}: one distinct retained value"),
      "End of usage report", "", new string('─', columns), "❯ ", new string('─', columns), "  ⏵⏵ auto mode on"];
  }
  private static string Frame(IEnumerable<string> lines, int columns, bool marked = true) => (marked ? "\u001b[?2026h" : "")
    + "\u001b[H" + string.Join("\r\n", lines.Select(line => "\u001b[2K" + line)) + "\u001b[J\r\n\u001b[2C\u001b[3A" + (marked ? "\u001b[?2026l" : "");
  private static string Initial(TerminalSize size) => Earlier + "\r\n" + string.Join("\r\n", Page(size.Columns)) + "\r\n\u001b[2C\u001b[3A";
  private static string[] Rows(string text, TerminalSize size)
  {
    var sheet = new TerminalSheet(size); sheet.Feed(text); return sheet.Filled.Select(row => row.Text).ToArray();
  }
  private static string Compose(string saved, TerminalSize old, TerminalSize next, string high, string real, bool drewHigh = true)
  {
    var before = TerminalRedraw.Before.Read([new(saved, old)]); Assert.NotNull(before);
    var result = TerminalRedraw.Compose(before, next, TerminalRedraw.TallRows(next) ?? next.Rows, high, drewHigh, real, "", out var rest, out var measure);
    Assert.NotNull(result); Assert.True(measure.Complete); Assert.Equal("", rest); return result;
  }
  private static void Once(string saved, TerminalSize size)
  {
    var rows = Rows(saved, size); var text = string.Join('\n', rows);
    Assert.Equal(1, text.Split(Earlier).Length - 1); Assert.Equal(1, text.Split(Heading).Length - 1);
    for (var i = 0; i < 72; i++) Assert.Equal(1, text.Split($"Usage detail {i:00}:").Length - 1);
  }

  [Fact]
  public void Height_only_changes_and_overflowing_real_pages_keep_every_page_and_earlier_answer_once()
  {
    var size = new TerminalSize(65, 36); var saved = Initial(size);
    foreach (var next in new[] { new TerminalSize(65, 57), new(65, 61), new(65, 36), new(140, 36), new(65, 36) })
    {
      var frame = Frame(Page(next.Columns), next.Columns);
      saved = Compose(saved, size, next, frame, frame); size = next; Once(saved, size);
    }
  }

  [Fact]
  public void A_distant_helper_spinner_does_not_turn_its_padding_into_history()
  {
    var size = new TerminalSize(65, 36); var page = Page(65); var high = Frame(page, 65) + "\u001b[1000;1H✻ Unravelling…";
    var saved = Compose(Initial(size), size, size, high, Frame(page.TakeLast(size.Rows - 1), 65));
    Once(saved, size);
    var rows = Rows(saved, size); var first = Array.FindIndex(rows, row => row.Contains(Heading));
    var last = Array.FindLastIndex(rows, row => row.Length > 0);
    Assert.True(rows.Skip(first).Take(last - first + 1).Count(row => row.Length == 0) < 12);
  }

  [Fact]
  public void An_unknown_tail_below_a_matching_page_is_kept()
  {
    var size = new TerminalSize(65, 36); var page = Page(65);
    var high = Frame(page, 65) + "\u001b[500;1HAn unknown later answer is valuable and must stay.\u001b[1000;1H✻ Unravelling…";
    var saved = Compose(Initial(size), size, size, high, Frame(page.TakeLast(size.Rows - 1), 65));
    Assert.Contains("An unknown later answer is valuable and must stay.", string.Join('\n', Rows(saved, size)));
  }

  [Fact]
  public void A_matching_heading_never_discards_an_older_invoice_reference()
  {
    var size = new TerminalSize(180, 36);
    const string sentence = "        The archived invoice reference was 12345 and the agreed amount remains recorded for this customer.";
    string[] first = [Heading, "", sentence, "", new string('─', size.Columns), "❯ ", new string('─', size.Columns), "  ⏵⏵ auto mode on"];
    var later = first.Select(row => row.Replace("12345", "67890")).ToArray();
    var saved = Compose(string.Join("\r\n", first) + "\r\n\u001b[2C\u001b[3A", size, size, Frame(later, size.Columns), Frame(later, size.Columns));
    var text = string.Join('\n', Rows(saved, size));
    Assert.Contains(sentence, text);
    Assert.Contains(sentence.Replace("12345", "67890"), text);
  }

  [Fact]
  public void An_ambiguous_changed_indented_counter_and_changed_prose_both_stay()
  {
    var old = new TerminalSize(140, 36); var size = new TerminalSize(65, 36);
    var saved = Compose(Initial(old), old, size, Frame(Page(65, 11), 65), Frame(Page(65, 11), 65));
    Once(saved, size);
    var words = string.Concat(Rows(saved, size)).Replace(" ", "");
    Assert.Contains("ageof10minutes", words); Assert.Contains("ageof11minutes", words);
    var original = "An unknown earlier paragraph has different wording and must stay.\r\n" + Initial(old);
    var changed = Compose(original, old, size, Frame(Page(65, 11), 65), Frame(Page(65, 11), 65));
    Assert.Contains("Anunknownearlierparagraphhasdifferentwordingandmuststay.", string.Concat(Rows(changed, size)).Replace(" ", ""));
  }

  [Theory]
  [InlineData(true)]
  [InlineData(false)]
  public void An_unsolicited_page_split_at_every_byte_is_one_replacement_with_a_matching_cursor(bool marked)
  {
    var size = new TerminalSize(65, 36); var saved = Initial(size); var detector = new TerminalDrawingStart();
    var held = new StringBuilder(); var prefix = new StringBuilder(); var captured = false;
    var frame = Frame(Page(65), 65, marked);
    var decoder = Encoding.UTF8.GetDecoder(); var decoded = new char[2];
    foreach (var value in Encoding.UTF8.GetBytes(frame))
    {
      var count = decoder.GetChars([value], decoded, flush: false); var text = new string(decoded, 0, count);
      if (captured) { held.Append(text); continue; }
      var piece = detector.Read(text); prefix.Append(piece.Plain);
      if (piece.Drawing is { } drawing) { captured = true; held.Append(drawing); }
    }
    Assert.True(captured); Assert.Equal("", detector.Flush());
    if (marked)
    {
      var pending = held.ToString()[..^"\u001b[?2026l".Length];
      var before = TerminalRedraw.Before.Read([new(saved + prefix, size)])!;
      TerminalRedraw.Compose(before, size, TerminalRedraw.TallRows(size)!.Value, "", false, pending, "", out _, out var unfinished);
      Assert.False(unfinished.Complete);
    }
    saved = Compose(saved + prefix, size, size, "", held.ToString(), drewHigh: false); Once(saved, size);
    var sheet = new TerminalSheet(size); sheet.Feed(saved);
    var cursor = sheet.Cursor; sheet.Feed("spinner");
    Assert.Contains("spinner", sheet.Screen[cursor.Row].Text);
    Assert.True(TerminalDrawingStart.ErasedRows(frame) < TerminalRedraw.TallRows(size));
    var helper = Frame(Enumerable.Range(0, TerminalRedraw.TallRows(size)!.Value).Select(i => i == 999 ? "✻ Unravelling…" : ""), 65);
    Assert.Equal(1000, TerminalDrawingStart.ErasedRows(helper));
  }
}
