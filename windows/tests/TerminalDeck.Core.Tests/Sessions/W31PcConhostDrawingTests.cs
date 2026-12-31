using System.Text;
using System.Text.Json;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.Core.Tests.Sessions;

public sealed class W31PcConhostDrawingTests
{
  [Theory]
  [InlineData(true)]
  [InlineData(false)]
  public void Native_home_text_then_erase_is_captured_at_every_byte_and_keeps_both_invoice_references(bool marked)
  {
    using var fixture = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "Fixtures", "w31-pc-conhost-invoice.json")));
    var old = fixture.RootElement.GetProperty("before").GetString()!;
    var next = fixture.RootElement.GetProperty("drawing").GetString()!;
    if (!marked) next = next.Replace("\u001b[?2026h", "", StringComparison.Ordinal).Replace("\u001b[?2026l", "", StringComparison.Ordinal);
    var detector = new TerminalDrawingStart(); var prefix = new StringBuilder(); var drawing = new StringBuilder(); var captured = false;
    var decoder = Encoding.UTF8.GetDecoder(); var chars = new char[2];
    foreach (var value in Encoding.UTF8.GetBytes(next))
    {
      var text = new string(chars, 0, decoder.GetChars([value], chars, false));
      if (captured) { drawing.Append(text); continue; }
      var part = detector.Read(text); prefix.Append(part.Plain);
      if (part.Drawing is { } started) { captured = true; drawing.Append(started); }
    }
    Assert.True(captured, "Conhost puts printable heading text between Home and its end-of-line erase.");
    Assert.Equal("", detector.Flush());
    var size = new TerminalSize(180, 36);
    var before = TerminalRedraw.Before.Read([new(old + prefix, size)])!;
    var made = TerminalRedraw.Compose(before, size, TerminalRedraw.TallRows(size)!.Value, "", false, drawing.ToString(), "", out _, out _)
      ?? TerminalRedraw.Readable(before, size, "", [new(drawing.ToString(), size)]);
    var sheet = new TerminalSheet(size); sheet.Feed(made);
    var textKept = string.Join('\n', sheet.Filled.Select(r => r.Text));
    Assert.Contains("The archived invoice reference was 12345 and the agreed amount remains recorded for this customer.", textKept);
    Assert.Contains("The archived invoice reference was 67890 and the agreed amount remains recorded for this customer.", textKept);
  }

  [Fact]
  public void Native_paint_after_the_synchronized_end_must_settle_before_a_worker_takes_it()
  {
    var watch = new TerminalRedraw.Watch();
    watch.Feed("\u001b[?2026h\u001b[Hnative page\u001b[?2026l", 100);
    Assert.True(watch.Done(100));
    Assert.False(watch.Settled(100));
    watch.Feed("\r\nremaining console paint\u001b[K", 115);
    Assert.False(watch.Settled(144));
    Assert.True(watch.Settled(145));
    for (var at = 160; at <= 240; at += 20) watch.Feed("4s", at);
    Assert.True(watch.Settled(245));
  }
}
