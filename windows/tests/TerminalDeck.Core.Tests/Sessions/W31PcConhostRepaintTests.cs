using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using System.Text.Json;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31PcConhostRepaintTests
{
  [Fact]
  public void A_recognised_native_tall_page_does_not_keep_the_console_hosts_old_paint_as_history()
  {
    using var fixture=JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory,"Fixtures","w31-pc-conhost-resize.json")));
    var root=fixture.RootElement;var old=root.GetProperty("beforeSize").Deserialize<TerminalSize>();var size=root.GetProperty("size").Deserialize<TerminalSize>();
    var before=TerminalRedraw.Before.Read([new(root.GetProperty("before").GetString()!,old)])!;
    var made=TerminalRedraw.Compose(before,size,root.GetProperty("tall").GetInt32(),root.GetProperty("onTall").GetString()!,true,root.GetProperty("onReal").GetString()!,root.GetProperty("state").GetString()!,out _,out _)!;
    var text=string.Join('\n',Shown(made,size));
    for(int i=0;i<72;i++)Assert.Equal(1,text.Split($"Usage detail {i:00}:",StringSplitOptions.None).Length-1);
    Assert.Equal(1,text.Split(Earlier,StringSplitOptions.None).Length-1);
  }
  [Fact]
  public void Native_empty_frame_marks_precede_the_real_tall_page_and_that_page_is_recognised()
  {
    using var fixture = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory,"Fixtures","w31-pc-conhost-resize.json")));
    var root=fixture.RootElement;
    var old=root.GetProperty("beforeSize").Deserialize<TerminalSize>();
    var tall=new TerminalSize(root.GetProperty("size").GetProperty("Columns").GetInt32(),root.GetProperty("tall").GetInt32());
    var before=TerminalRedraw.Before.Read([new(root.GetProperty("before").GetString()!,old)])!;
    var paint=root.GetProperty("onTall").GetString()!;
    Assert.Contains("\u001b[?2026h\u001b[?2026l\u001b[H",paint);
    var watch=new TerminalRedraw.Watch(TerminalRedraw.MinimumDrawingLetters(before));watch.Feed(paint,1000);
    Assert.True(watch.Settled(1031));
    Assert.True(TerminalRedraw.PaintComplete(before,tall,paint));
  }
  [Fact]
  public void A_known_prompt_page_is_not_finished_by_an_early_closed_partial_paint()
  {
    var size=new TerminalSize(65,36);
    var before=TerminalRedraw.Before.Read([new(string.Join("\r\n",Page(65))+"\r\n\u001b[2C\u001b[3A",size)])!;
    var partial="\u001b[?2026h\u001b[?2026l\u001b[H"+new string('x',160);
    Assert.False(TerminalRedraw.PaintComplete(before,new(65,1000),partial));
  }
  private const string Earlier = "An earlier answer must remain exactly once.";
  private static string[] Page(int columns) => ["Usage report - Prompt cache main", "",
    .. Enumerable.Range(0, 72).Select(i => $"Usage detail {i:00}: one distinct retained value"),
    "End of usage report", "", new string('─', columns), "❯ ", new string('─', columns), "  ⏵⏵ auto mode on"];
  private static string[] Shown(string text, TerminalSize size)
  { var sheet = new TerminalSheet(size); sheet.Feed(text); return sheet.Filled.Select(r => r.Text).ToArray(); }

  [Fact]
  public void An_exact_old_visible_tail_repaint_is_not_new_printing_on_the_tall_screen()
  {
    var size = new TerminalSize(65, 36);
    var old = Earlier + "\r\n" + string.Join("\r\n", Page(65)) + "\r\n\u001b[2C\u001b[3A";
    var before = TerminalRedraw.Before.Read([new(old, size)])!;
    // Native Conhost exposes more of its older buffer when the window grows.
    // It uses end-of-line erases after the text, with no program frame mark.
    var paint = "\u001b[H" + string.Join("\r\n", Page(65).Skip(24).Select(r => r + "\u001b[K")) + "\u001b[J\r\n\u001b[2C\u001b[3A";
    var text = string.Join('\n', Shown(TerminalRedraw.Readable(before, size, "", [new(paint, new(65, 1000))]), size));
    Assert.Equal(1, text.Split(Earlier, StringSplitOptions.None).Length - 1);
    for (var i = 0; i < 72; i++) Assert.Equal(1, text.Split($"Usage detail {i:00}:", StringSplitOptions.None).Length - 1);
  }

  [Fact]
  public void A_new_paragraph_in_an_old_tail_repaint_still_stays()
  {
    var size = new TerminalSize(65, 36);
    var before = TerminalRedraw.Before.Read([new(string.Join("\r\n", Page(65)), size)])!;
    const string added = "An unknown later answer is valuable and must stay.";
    var rows = Page(65).Skip(24).ToList();
    // Put authored text above the program's input box, not below its status footer.
    rows.Insert(rows.Count - 5, added);
    var paint = "\u001b[H" + string.Join("\r\n", rows.Select(r => r + "\u001b[K")) + "\u001b[J\r\n\u001b[2C\u001b[3A";
    Assert.Contains(added, string.Join('\n', Shown(TerminalRedraw.Readable(before, size, "", [new(paint, new(65, 1000))]), size)));
  }

  [Fact]
  public void A_repeated_plain_answer_is_still_new_output()
  {
    var size = new TerminalSize(65, 36);
    var before = TerminalRedraw.Before.Read([new(Earlier + "\r\n", size)])!;
    var shown = string.Join('\n', Shown(TerminalRedraw.Readable(before, size, "", [new(Earlier + "\r\n", size)]), size));
    Assert.Equal(2, shown.Split(Earlier, StringSplitOptions.None).Length - 1);
  }
}
