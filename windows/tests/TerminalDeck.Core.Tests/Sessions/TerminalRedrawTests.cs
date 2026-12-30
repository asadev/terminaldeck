using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Core.Tests.Sessions;

// A panel opens, a panel closes: Claude Code's session holds every answer once, at the width it has now (24 Dec).
public sealed partial class TerminalRedrawTests
{
  private static readonly TerminalSize Wide = new(140, 40), Narrow = new(90, 40);
  private static readonly Dictionary<string, string> Recorded = Read("claude-panel.json");
  private static Dictionary<string, string> Read(string name) => JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", name)))!;

  private static string[] Shown(string text, TerminalSize size) { var sheet = new TerminalSheet(size); sheet.Feed(text); return sheet.Filled.Select(r => r.Text).ToArray(); }
  private static string Draw(string saved, TerminalSize from, TerminalSize to, string tall, string real, bool drew = true)
  {
    var modes = new TerminalModes(); modes.Scan(saved + tall + real);
    var screen = TerminalRedraw.Compose(TerminalRedraw.Before.Read([new(saved, from)])!, to, TerminalRedraw.TallRows(to)!.Value, tall, drew, real, modes.Bytes, out var rest, out _);
    Assert.Equal("", rest); return Assert.IsType<string>(screen);
  }
  private static string Opened(string saved) => Draw(saved, Wide, Narrow, Recorded["narrowTall"], Recorded["narrow"]);
  private static string Closed(string saved) => Draw(saved, Narrow, Wide, Recorded["wideTall"], Recorded["wide"]);
  private static void EveryAnswerOnce(string[] rows)
  {
    // Two questions with the same answer: each of its twelve marks stands twice, not more.
    var all = string.Join('\n', rows);
    for (var i = 1; i <= 12; i++) Assert.Equal(2, Regex.Count(all, $@"\(K{i:00}\)"));
    Assert.Single(rows, r => r.Contains("Claude Code v"));
    // No table row is cut: it ends with its own edge.
    Assert.All(rows.Where(r => r.TrimStart().StartsWith('│')), r => Assert.EndsWith("│", r));
    Assert.All(rows.Where(r => r.TrimStart().StartsWith('├')), r => Assert.EndsWith("┤", r));
  }

  [Fact] public void APanelOpenedAndClosedLeavesEveryAnswerOnceAndTheSameTextAsBefore()
  {
    var open = Opened(Recorded["before"]); var narrow = Shown(open, Narrow);
    EveryAnswerOnce(narrow); Assert.All(narrow, r => Assert.True(r.Length <= 90));
    var wide = Shown(Closed(open), Wide);
    // The last row is Claude Code's own hint, which it changes by itself.
    EveryAnswerOnce(wide); Assert.Equal(Shown(Recorded["before"], Wide)[..^1], wide[..^1]);
  }
  // Claude Code's full-screen mode: its box is on the last row of any screen, and nothing goes into the history.
  [Fact] public void AProgramWithItsOwnFullScreenKeepsTheOneScreenAndItsDraft()
  {
    var own = Read("claude-own-screen.json"); TerminalSize wide = new(137, 47), narrow = new(64, 48);
    var older = "printed before Claude Code\r\n" + new string('\n', 60) + own["before"];
    foreach (var (saved, above) in new (string, int)[] { (own["before"], 0), (older, 1) })
    {
      var open = Draw(saved, wide, narrow, own["narrowTall"], own["narrow"]);
      var sheet = new TerminalSheet(narrow); sheet.Feed(open);
      Assert.Contains(sheet.Screen, r => r.Text.Contains("my draft that I have not sent yet")); Assert.StartsWith("  ⏸ manual mode on", sheet.Screen[^1].Text);
      Assert.Equal(above, sheet.Filled.Take(sheet.Past).Count(r => r.Text.Length > 0));
      var back = new TerminalSheet(wide); back.Feed(Draw(open, narrow, wide, own["wideTall"], own["wide"]));
      var before = new TerminalSheet(wide); before.Feed(own["before"]);
      Assert.Equal(before.Screen.Select(r => r.Text), back.Screen.Select(r => r.Text));
      Assert.Equal(above, back.Filled.Take(back.Past).Count(r => r.Text.Length > 0));
    }
  }
  [Fact] public void OlderRowsStayAboveOnceAndInOrder()
  {
    var older = string.Join("\r\n", Enumerable.Range(1, 60).Select(i => $"older line {i:00} that Claude Code does not draw again")) + "\r\n";
    var saved = older + new string('\n', 45) + "\u001b[H" + Recorded["before"][(Recorded["before"].IndexOf("\u001b[H", StringComparison.Ordinal) + 3)..];
    var narrow = Shown(Opened(saved), Narrow);
    Assert.Equal(Enumerable.Range(1, 60).Select(i => $"older line {i:00} that Claude Code does not draw again"), narrow.Where(r => r.StartsWith("older", StringComparison.Ordinal)));
    EveryAnswerOnce(narrow); Assert.True(Array.FindLastIndex(narrow, r => r.StartsWith("older", StringComparison.Ordinal)) < Array.FindIndex(narrow, r => r.Contains("Claude Code v")));
    EveryAnswerOnce(Shown(Closed(Opened(saved)), Wide));
  }
  [Fact] public void ALongLineAboveIsWholeAgainWhenWide()
  {
    var line = string.Join(' ', Enumerable.Range(100, 32)); // 127 letters: two rows on the narrow screen.
    var saved = line + "\r\n" + new string('\n', 45) + "\u001b[H" + Recorded["before"][(Recorded["before"].IndexOf("\u001b[H", StringComparison.Ordinal) + 3)..];
    var open = Opened(saved); Assert.DoesNotContain(line, Shown(open, Narrow)); Assert.Contains(line, Shown(Closed(open), Wide));
  }
  [Fact] public void AProgramThatDidNotDrawKeepsWhatIsThere()
  {
    var before = TerminalRedraw.Before.Read([new(Recorded["before"], Wide)])!;
    Assert.Null(TerminalRedraw.Compose(before, Narrow, 1000, "", false, "a few words", "", out _, out _));
    // Only the real size was drawn: that stretch is new, and nothing older is lost.
    var rows = Shown(Draw(Recorded["before"], Wide, Narrow, "", Recorded["narrow"], drew: false), Narrow);
    Assert.Contains(rows, r => r.Contains("tell me about the garden")); Assert.Contains(rows, r => r.Contains("Everything else waters by itself after"));
    Assert.Null(TerminalRedraw.Before.Read([new("\u001b[2J\u001b[m\u001b[H\u001b]0;claude\u0007", Wide)]));
  }
  [Fact] public void TheNextOutputLandsWhereTheConsoleHostCountsOnIt()
  {
    // A row with colours, a wide character, and the last column just written: the next letter starts the next row.
    var size = new TerminalSize(20, 5); var real = "\u001b[H\u001b[1;31mred \u001b[m漢字\u001b[K\r\n\u001b[44m" + new string('b', 20);
    var before = TerminalRedraw.Before.Read([new("old", Wide)])!;
    var text = TerminalRedraw.Compose(before, size, 1000, "", false, real + "\u001b[3", "\u001b[?2004h", out var rest, out _)!;
    Assert.Equal("\u001b[3", rest);
    TerminalSheet direct = new(size), again = new(size); direct.Feed(real); again.Feed(text);
    Assert.Equal(direct.Cursor, again.Cursor); Assert.Equal(direct.Pen, again.Pen);
    direct.Feed("next"); again.Feed("next");
    Assert.Equal(direct.Screen.Select(r => r.Text), again.Screen.Select(r => r.Text));
    Assert.Equal(direct.Screen.SelectMany(r => r.Cells).Select(c => c.Style), again.Screen.SelectMany(r => r.Cells).Select(c => c.Style));
    Assert.Contains("\u001b[?2004h", text);
  }
  [Fact] public void ATooLongHistoryLosesItsOldestLinesOnly()
  {
    var saved = string.Join("\r\n", Enumerable.Range(1, 5000).Select(i => $"line {i:0000}")) + "\r\n" + new string('\n', 45) + "\u001b[H" + Recorded["before"][(Recorded["before"].IndexOf("\u001b[H", StringComparison.Ordinal) + 3)..];
    var before = TerminalRedraw.Before.Read([new(saved, Wide)])!;
    var text = TerminalRedraw.Compose(before, Narrow, 1000, Recorded["narrowTall"], true, Recorded["narrow"], "", out _, out _, mostBytes: 60_000)!;
    Assert.True(Encoding.UTF8.GetByteCount(text) <= 60_000); var rows = Shown(text, Narrow); EveryAnswerOnce(rows);
    Assert.Contains("line 5000", rows); Assert.DoesNotContain("line 0001", rows);
  }
  [Fact] public void TheDrawingIsAwaitedNotTheConsoleHostsOwnRepaint()
  {
    var watch = new TerminalRedraw.Watch(); Assert.False(watch.Done(5_000));
    watch.Feed("\u001b[Hrepainted", 10); Assert.False(watch.Done(400)); Assert.False(watch.Drew);
    watch.Feed("\u001b[38;2;1;2;3m\u001b[", 400); watch.Feed("Hdrawn", 401); Assert.True(watch.Drew);
    Assert.False(watch.Done(420)); Assert.True(watch.Done(431));
    // A timer that goes on printing does not hold it up.
    for (var at = 420; at < 530; at += 20) watch.Feed("4s", at);
    Assert.True(watch.Done(525));
    var newer = new TerminalRedraw.Watch(); newer.Feed("\u001b[?2026h\u001b[Hdrawn\u001b[?20", 1); Assert.False(newer.Done(20)); newer.Feed("26l", 21); Assert.True(newer.Done(21));
    Assert.Equal(1000, TerminalRedraw.TallRows(new(140, 40))); Assert.Equal(500, TerminalRedraw.TallRows(new(500, 40)));
  }
  [Fact] public void ModesAreKeptAcrossCutSequences()
  {
    var modes = new TerminalModes(); foreach (var c in "\u001b]0;One\u0007\u001b[?2004h\u001b[?1004;25l\u001b[?2026h\u001b[>1u\u001b[>5u\u001b[<u\u001b[>4;2m\u001b[2 q\u001b]0;Two\u0007") modes.Scan(c.ToString());
    Assert.Equal("\u001b]0;Two\u0007\u001b[?25l\u001b[?1004l\u001b[?2004h\u001b[>4;2m\u001b[>1u\u001b[2 q", modes.Bytes);
    Assert.False(modes.WholeScreen); modes.Scan("\u001b[?1049h"); Assert.True(modes.WholeScreen); modes.Scan("\u001b[?1049l"); Assert.False(modes.WholeScreen);
  }
  [Fact] public async Task TheFinishedScreenReplacesTheSavedTextAndReachesEveryViewer()
  {
    var row = new SessionRecord(new(Guid.NewGuid().ToString(), "claude", Path.GetTempPath(), "Synthetic"), Guid.NewGuid().ToString("N"), SessionState.Running, "lease", HasStarted: true, ReplayPrefix: "before the update ", ReplaySize: Wide);
    var processes = new Processes(); var keeper = new SessionKeeper(new Store(row), processes); var id = row.Definition.Id;
    await keeper.RestoreWorkerReplayAsync(id, "lease", "old rows", false, null, replaySize: Wide); Assert.Equal("before the update old rows", keeper.Get(id).Replay);
    await using var watch = await keeper.AttachAsync(id);
    await keeper.ResizeAsync(id, keeper.Instance, Narrow);
    // Until the screen is there, the saved text and its size belong together.
    Assert.Equal(new[] { Narrow }, processes.Sizes); Assert.Equal(Wide, keeper.Get(id).ReplaySize);
    await keeper.RestoreWorkerReplayAsync(id, "lease", "clean rows", false, null, replaySize: Narrow, whole: true, redrawn: true);
    Assert.Equal("clean rows", keeper.Get(id).Replay); Assert.Equal(Narrow, keeper.Get(id).ReplaySize);
    using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(3)); await using var events = watch.Events(stop.Token).GetAsyncEnumerator();
    Assert.True(await events.MoveNextAsync()); Assert.Equal("reset", events.Current.Kind); Assert.True(events.Current.Redrawn); Assert.Equal("clean rows", events.Current.Text); Assert.Equal(Narrow, events.Current.ReplaySize);
  }
  private sealed class Store(SessionRecord row) : IStateStore<SessionLedger>
  {
    private SessionLedger state = new(1, 1, [row]);
    public SessionLedger Load() => state;
    public void Save(SessionLedger value) => state = value;
  }
  private sealed class Processes : ISessionProcessKeeper
  {
    public readonly List<TerminalSize> Sizes = [];
    public ValueTask<ProcessObservation> ObserveAsync(SessionRecord row, CancellationToken ct) => ValueTask.FromResult(new ProcessObservation(ProcessPresence.Unknown));
    public ValueTask<ProcessObservation> EnsureAsync(SessionRecord row, bool resume, CancellationToken ct) => throw new InvalidOperationException();
    public ValueTask ResizeAsync(string lease, TerminalSize size, CancellationToken ct) { Sizes.Add(size); return ValueTask.CompletedTask; }
    public ValueTask WriteAsync(string lease, ReadOnlyMemory<byte> bytes, CancellationToken ct) => ValueTask.CompletedTask;
    public ValueTask QuitAsync(string lease, CancellationToken ct) => ValueTask.CompletedTask;
  }
}
