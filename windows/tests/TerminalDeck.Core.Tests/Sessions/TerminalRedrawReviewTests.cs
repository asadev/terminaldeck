using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed partial class TerminalRedrawTests
{
  private static TerminalRedraw.Piece ReviewCutScreen(int count = 5)
  {
    string[] Reports(int cols) => Enumerable.Range(0, count).SelectMany(n => {
      var text = $"● Wrote the long report about shop-{n:D3} and all its lamps hanging along the garden path";
      return new[] { text.Length > cols ? text[..(cols - 1)] + "…" : text, "" };
    }).ToArray();
    var kept = Printed([.. Header, .. Talk("early", 5, 120), .. Reports(120), .. Talk("late", 2, 120)], 120);
    string[] rows = [.. Header.Select(r => r.Length > 48 ? r[..47] + "…" : r), .. Talk("early", 5, 48), .. Reports(48), .. Talk("late", 2, 48), .. TextBox(48).Select(r => r.Length > 48 ? r[..47] + "…" : r)];
    return Composed(kept, 48, 40, Drawn(rows, 48, 1000, true), Drawn(rows, 48, 40, true));
  }

  [Fact] public void Review_cut_screen_allows_controls_only_at_the_empty_prompt()
  {
    var kept = ReviewCutScreen();
    Assert.NotEmpty(TerminalRedraw.Before.Read([kept])!.Cut);
    var row = new SessionRecord(new("review", "claude", "C:/work", "Review"), "test", SessionState.Running, Replay: kept.Text, ReplaySize: kept.Size);
    Assert.Equal("/model opus\r", TerminalControls.Command(row, "model", "opus"));
    Assert.Equal("/effort high\r", TerminalControls.Command(row, "effort", "high"));
    Assert.Equal("/fast off\r", TerminalControls.Command(row, "fast", "off"));
    Assert.Throws<InvalidOperationException>(() => TerminalControls.Command(row with { Replay = kept.Text + "draft" }, "model", "opus"));
  }

  [Fact] public void Review_cut_list_fits_the_phone_and_keeps_the_newest_rows()
  {
    var kept = ReviewCutScreen(80);
    var at = kept.Text.IndexOf("\u001bP", StringComparison.Ordinal);
    Assert.True(at >= 0);
    Assert.InRange(kept.Text.Length - at, 1, 7999);
    var cut = TerminalRedraw.Before.Read([kept])!.Cut;
    Assert.InRange(cut.Count, 1, 79);
    Assert.Contains(cut, r => string.Concat(r.Select(char.ConvertFromUtf32)).Contains("shop-079"));
    var shown = string.Concat(Texts(kept)).Replace(" ", "");
    for (var n = 0; n < 80; n++) Assert.Contains($"reportaboutshop-{n:D3}andallitslamps", shown);
  }

  [Fact] public void Review_replay_budget_drops_a_cut_list_whole()
  {
    var kept = ReviewCutScreen();
    var before = TerminalRedraw.Before.Read([kept])!;
    var drawn = Drawn([.. Header, .. TextBox(48).Select(r => r.Length > 48 ? r[..47] + "…" : r)], 48, 40, true);
    var replay = TerminalRedraw.Compose(before, kept.Size, 1000, drawn, true, drawn, "", out _, out _, mostBytes: 200);
    Assert.True(!Assert.IsType<string>(replay).Contains("\u001bP"), replay!.Replace("\u001b", "<ESC>"));
  }

  [Fact] public void Review_empty_real_wipe_waits_for_the_delayed_rows()
  {
    var kept = Shortened(false);
    foreach (var wipe in Wipes)
    {
      var size = new TerminalDeck.Core.Platform.TerminalSize(160, 40);
      string[] rows = [.. Header, .. Newest(160), .. TextBox(160)];
      var real = wipe + "\u001b[?25h";
      var after = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, 1000,
        Drawn(rows, 160, 1000, true), true, real, "", out var rest, out _);
      Assert.Equal("", rest);
      Assert.DoesNotContain("\u001b[3J", Assert.IsType<string>(after));
      var delayed = new TerminalRedraw.Piece(after + Drawn(rows, 160, 40, true), size);
      var shown = Texts(delayed);
      EachOnce("early", 40, shown, "delayed real drawing");
      EachOnce("late", 6, shown, "delayed real drawing");
      Assert.Equal(1, Rows("The last sentence of the long answer", shown));
    }
  }

  [Fact] public void Review_wiped_text_uses_the_height_before_treating_lines_as_a_text_box()
  {
    var line = new string('─', 120);
    var kept = new TerminalRedraw.Piece(string.Join("\r\n", Header), new(120, 70));
    string[] report = ["● The report ends between two lines.", line, "  The first total (total-0)", line, "  The last word (total-1)"];
    string[] drawn = [.. Header, .. Note, .. Talk("new", 3, 120), .. TextBox(120)];
    foreach (var wipe in Wipes)
    {
      var tall = "\r\n" + string.Join("\r\n", report) + wipe + Drawn(drawn, 120, 1000, true);
      var rows = Texts(Composed(kept, 120, 70, tall, Drawn(drawn, 120, 70, true)));
      Assert.Equal(new[] { 1, 1 }, Times("total", 2, rows));
      EachOnce("new", 3, rows, "report printed before a drawing wipe");
    }
  }
}
