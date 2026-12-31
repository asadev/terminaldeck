using TerminalDeck.Core.Platform;
using TerminalDeck.Core.Sessions;
using static TerminalDeck.Core.Tests.Sessions.Clo31MadeUpProgram;

namespace TerminalDeck.Core.Tests.Sessions;

// 31 Dec: "same line shows twice". The Mac's tests (Clo31DoubledRowsTests),
// with a made-up program (Clo31MadeUpProgram).
public sealed class Clo31DoubledRowsTests
{
  // One new size, both drawings of it.
  private static TerminalRedraw.Piece Size(TerminalRedraw.Piece kept, int cols, int rows, Said[] talk)
  {
    var size = new TerminalSize(cols, rows);
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([kept])!, size, 1000, Drawing(talk, cols, 1000), true, Drawing(talk, cols, rows), "", out var rest, out _);
    Assert.Equal("", rest); return new(Assert.IsType<string>(text), size);
  }

  // The program's conversation changes between its two drawings; asked once more, it draws what it has by then (as the session's
  // worker does). `answers`: how many times it draws at all.
  private static (string Text, int Asked) Asked(Said[] talk, int from, int cols, int rows, Said[]? between, int answers = 4)
  {
    var size = new TerminalSize(cols, rows); var later = between ?? talk;
    var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([Screen(talk, from)])!, size, 1000, Drawing(talk, cols, 1000), true, Drawing(later, cols, rows), "", out _, out var measure);
    Assert.True(measure.Complete); Assert.NotNull(text);
    if (measure.Again is not { } again) return (Text(new(text, size)), 0);
    if (answers > 2) text = TerminalRedraw.Compose(again, size, 1000, Drawing(later, cols, 1000), true, Drawing(later, cols, rows), "", out _, out measure);
    Assert.True(measure.Complete);
    return (Text(new(Assert.IsType<string>(text), size)), 1);
  }

  // The program makes its conversation shorter exactly between its two drawings, in a pane that shows only its last rows. Those
  // could as well be the same command run again, so the program is asked for both once more, before anybody sees anything.
  [Fact] public void AShorteningBetweenTheDrawingsOfALowPaneLeavesNothingTwice()
  {
    Said[] early = Many(0, 6, n => Step($"early-{n}")), mid = Many(0, 12, n => Step($"mid-{n}")), ready = [Step("ready-0")];
    foreach (var rows in new[] { 9, 12, 14 })
    {
      var (text, asked) = Asked([.. early, .. ready, .. mid], 160, 160, rows, [Note, .. ready]);
      foreach (var step in early.Concat(ready).Concat(mid).Cast<Tool>()) { AssertCount(1, $"Bash({step.Title})", text, $"{rows} rows"); AssertCount(1, step.Out, text, $"{rows} rows"); }
      AssertCount(1, "Claude Code v", text, $"{rows} rows"); Assert.Equal(1, asked);
    }
  }
  // The same last rows, and this time it really ran the command again: both stay.
  [Fact] public void ACommandReallyRunAgainBetweenTheDrawingsStandsTwice()
  {
    Said[] mid = Many(0, 12, n => Step($"mid-{n}")), ready = [Step("ready-0")];
    foreach (var rows in new[] { 9, 14 })
    {
      var (text, _) = Asked([.. ready, .. mid], 160, 160, rows, [.. ready, .. mid, .. ready]);
      AssertCount(2, "step.py\" ready-0)", text, $"{rows} rows");
      for (var n = 0; n < 12; n++) AssertCount(1, $"step.py\" mid-{n})", text, $"{rows} rows");
    }
  }
  // More was printed in between than the pane shows: nothing of it is missing, and the drawings are not put on top of each other.
  [Fact] public void MoreThanThePaneShowsBetweenTheDrawingsIsAllThereOnce()
  {
    Said[] first = Many(0, 8, n => Step($"first-{n}")), more = Many(0, 4, n => Told($"more-{n}"));
    var (text, _) = Asked(first, 100, 60, 9, [.. first, .. more]);
    for (var n = 0; n < 8; n++) AssertCount(1, $"step.py\" first-{n})", text, "");
    for (var n = 0; n < 4; n++) AssertCount(1, $"Sentence more-{n})", text, "");
  }
  // It does not answer when it is asked once more: what it drew the first time is shown.
  [Fact] public void AProgramThatIsAskedOnceMoreAndIsSilentKeepsWhatItDrew()
  {
    var mid = Many(0, 12, n => Step($"mid-{n}"));
    var (text, _) = Asked(mid, 160, 160, 9, [.. mid, .. Many(0, 3, n => Step($"new-{n}"))], answers: 2);
    for (var n = 0; n < 12; n++) AssertCount(1, $"step.py\" mid-{n})", text, "");
    Assert.True(Count("result of new-2)", text) > 0);
  }
  // Asked once more it draws only the tall screen: that one has all it printed, and is what is shown meanwhile.
  [Fact] public void WhatItDrawsWhileItIsAskedOnceMoreIsShownAtOnce()
  {
    Said[] mid = Many(0, 12, n => Step($"mid-{n}")), later = [.. mid, .. Many(0, 3, n => Step($"new-{n}"))]; var size = new TerminalSize(160, 9);
    _ = TerminalRedraw.Compose(TerminalRedraw.Before.Read([Screen(mid, 160)])!, size, 1000, Drawing(mid, 160, 1000), true, Drawing(later, 160, 9), "", out _, out var measure);
    var shown = TerminalRedraw.Compose(measure.Again!, size, 1000, Drawing(later, 160, 1000), true, "", "", out _, out measure);
    Assert.False(measure.Complete); var text = Text(new(Assert.IsType<string>(shown), size));
    for (var n = 0; n < 12; n++) AssertCount(1, $"step.py\" mid-{n})", text, "");
    for (var n = 0; n < 3; n++) AssertCount(1, $"step.py\" new-{n})", text, "");
  }
  // An ordinary new size asks for nothing more, also while the program goes on printing.
  [Fact] public void NothingIsAskedTwiceWhenTheDrawingsFit()
  {
    var talk = Many(0, 12, n => Step($"mid-{n}"));
    foreach (var next in new Said[]?[] { null, [.. talk, Told("new-0")] }) Assert.Equal(0, Asked(talk, 160, 90, 30, next).Asked);
  }

  // A narrow pane cuts the row, the conversation becomes shorter, and one with the same words is said again: wide again both stand.
  [Fact] public void AnOlderRowWithTheSameWordsStaysAfterAShortening()
  {
    const string words = "Wrote the long report about shop-alpha"; var row = new Edge(words);
    foreach (var rows in new[] { 9, 24, 40 })
    {
      Said[] before = [Told("one-0"), row, Told("two-0")], after = [Note, Told("three-0"), row, Told("four-0")];
      var kept = Add(Size(Screen(before, 120), 29, rows, before), More(after, 29));
      kept = Size(Size(kept, 82, rows, after), 120, 40, after);
      AssertCount(2, words, Text(kept), $"{rows} rows");
    }
  }
  // Many such rows, some of them said while the pane was narrow already: each stands once when it is wide again.
  [Fact] public void RowsThatReadAlikeWhenNarrowStandOnceWhenWide()
  {
    static Said Row(int number) => new Edge($"Wrote the long report about item-{number})");
    Said[] first = Enumerable.Range(0, 6).SelectMany(n => (Said[])[Row(n), Told($"first-{n}")]).ToArray(), then = Enumerable.Range(6, 3).SelectMany(n => (Said[])[Row(n), Told($"then-{n}")]).ToArray();
    foreach (var rows in new[] { 9, 24 })
    {
      var kept = Add(Size(Screen(first, 120), 29, rows, first), More(then, 29));
      foreach (var cols in new[] { 37, 120, 29, 120 }) kept = Size(kept, cols, rows, [.. first, .. then]);
      var text = Text(kept);
      for (var n = 0; n < 9; n++) AssertCount(1, $"about item-{n})", text, $"{rows} rows");
      AssertCount(0, "…⏺", text, "no cut one is left");
    }
  }
  // A row that fills a narrow pane exactly two or three times, and another one that begins with all of it: both are found at the same
  // place of the old text.
  [Fact] public void ARowOfExactlyTwoOrThreePanesAndOneThatBeginsWithItIsNoFault()
  {
    foreach (var (cols, panes) in new[] { (29, 2), (29, 3), (37, 2), (37, 3) })
    {
      var whole = ("Wrote the long report about the lamps by the path and the rain that came down on them all night " + new string('x', 40))[..(cols * panes - 2)];
      Said brief = new Edge(whole), wide = new Edge(whole + " and more of it"), told = Told("one-0");
      foreach (var talk in new Said[][] { [brief, told, wide], [wide, told, brief], [brief, wide, brief, told, wide] }) foreach (var rows in new[] { 9, 24, 40 })
      {
        var kept = Screen(talk, 160); foreach (var next in new[] { cols, 160, cols, cols + 8, 160 }) kept = Size(kept, next, rows, talk);
        var text = Text(kept); var where = $"{cols} times {panes}, {rows} rows";
        Assert.True(Count(whole, text) >= talk.Count(s => s != told), where); Assert.True(Count("and more of it", text) >= talk.Count(s => s == wide), where); AssertCount(1, "Sentence one-0)", text, where);
      }
    }
  }
  // "item-10)" is not "item-1…": the number is behind the edge, and the conversation is shorter when the pane is wide again.
  [Fact] public void TheEndOfARowThatWasCutIsNotLost()
  {
    Said[] rows = [Told("one-0"), .. Many(10, 14, n => new Edge($"Wrote the long report about item-{n})"))];
    var kept = Size(Size(Screen(rows, 120), 37, 24, rows), 120, 40, [Note, Told("two-0")]);
    for (var n = 10; n < 14; n++) Assert.True(Count($"about item-{n})", Text(kept)) > 0, $"{n}");
  }
  // Sentences that differ in a number only: the older one keeps all of its rows, those it shares with the newer one too.
  [Fact] public void AParagraphKeepsTheRowsItSharesWithAnotherOne()
  {
    Said[] old = Many(10, 16, n => Told($"number-{n}")), fresh = [Note, .. Many(20, 23, n => Told($"number-{n}"))];
    foreach (var (from, to) in new[] { (37, 48), (120, 29), (29, 120), (48, 82) })
    {
      var text = Text(Size(Size(Add(Screen(old, from), More(fresh, from)), to, 24, fresh), 120, 40, fresh));
      foreach (var n in new[] { 10, 11, 12, 13, 14, 15, 20, 21, 22 })
        AssertCount(1, $"Sentence number-{n}) says what was found in this step and what is done about it, long enough to be cut.", text, $"{from} to {to}");
    }
  }

  // Names that share most of their letters, and the number too: the older ones, that the drawing does not have, stay.
  [Fact] public void StepsWithSimilarNamesAreNotTakenForEachOther()
  {
    (string[] Old, string[] New)[] names = [
      ([.. Enumerable.Range(0, 4).Select(n => $"before-partial-{n})")], [.. Enumerable.Range(0, 3).Select(n => $"after-partial-{n})")]),
      (["step-1)", "step-2)"], ["step-10)", "step-21)", "step-12)"]), (["step-10)", "step-11)"], ["step-1)", "step-0)"]),
      (["Sources/file2.swift)", "Sources/file3.swift)"], ["Sources/file12.swift)", "Sources/file13.swift)"]), (["Sources/file12.swift)"], ["Sources/file2.swift)", "Sources/file1.swift)"]),
      (["3 of 10)", "4 of 10)"], ["13 of 10)", "14 of 10)"]), (["13 of 10)"], ["3 of 10)", "1 of 10)"])];
    (Func<string, Said> Make, Func<string, string> Words)[] kinds = [
      (n => new Tool($"S=/private/tmp/work/a-folder/scratchpad; python3 -I \"$S/step.py\" {n}", "(No output)"), n => "step.py\" " + n),
      (n => new Say("Looked at " + n), n => "⏺ Looked at " + n),
      (n => new Say($"Sentence {n} says what was found in this step and what is done about it, long enough to be cut."), n => $"⏺ Sentence {n} says what was found in this step and what is done about it, long enough to be cut.")];
    var wrong = new List<string>();
    foreach (var (old, fresh) in names) foreach (var (make, words) in kinds) foreach (var (from, to) in new[] { (160, 120), (120, 120), (120, 37), (37, 120), (48, 64) }) foreach (var noted in new[] { true, false })
    {
      Said[] later = [Note, .. fresh.Select(make)]; var kept = Screen(old.Select(make), from); if (noted) kept = Add(kept, More(later, from));
      var text = Text(Size(Size(kept, to, 40, later), 160, 24, later));
      foreach (var one in old.Concat(fresh)) if (Count(words(one), text) is var times and not 1) wrong.Add($"{words(one)}: {times} times, {from} to {to}, noted {noted}");
    }
    Assert.True(wrong.Count == 0, wrong.Count + "\n" + string.Join("\n", wrong.Take(40)));
  }
  // His own status line under the text box can read like the session's first row.
  [Fact] public void AStatusLineThatReadsLikeTheFirstRowIsNoFault()
  {
    Said[] talk = [Told("one-0"), Told("one-1")]; var size = new TerminalSize(100, 40);
    static string Own(string text) => text.Replace("⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt", "Claude Code v2.1.355", StringComparison.Ordinal);
    foreach (var later in new Said[][] { talk, [Note, talk[1]] })
    {
      var text = TerminalRedraw.Compose(TerminalRedraw.Before.Read([new(Own(Screen(talk, 120).Text), new(120, 40))])!, size, 1000, Own(Drawing(talk, 100, 1000)), true, Own(Drawing(later, 100, 40)), "", out _, out _);
      var shown = Text(new(Assert.IsType<string>(text), size)); for (var n = 0; n < 2; n++) AssertCount(1, $"Sentence one-{n})", shown, "");
    }
  }

  // The session's own first rows are cut in a narrow pane; they stand once at every width, however often it became shorter.
  [Fact] public void TheFirstRowsStandOnceAfterShorteningsAtAnotherWidth()
  {
    var kept = Screen([Told("one-0"), Step("one-1")], 120); var turn = 0;
    foreach (var cols in new[] { 37, 82, 29, 120 })
    {
      Said[] talk = [Note, Told($"turn-{turn}")];
      kept = Size(Add(kept, More(talk, kept.Size.Columns)), cols, 24, talk);
      AssertCount(1, "Claude Code v", Text(kept), $"{cols} columns, turn {turn++}");
    }
    for (turn = 0; turn < 4; turn++) AssertCount(1, $"Sentence turn-{turn})", Text(kept), "");
  }
  // Claude Code keeps its last messages when it makes its conversation shorter, and draws them behind the note. On the old screen
  // they stand before it.
  [Fact] public void MessagesThatAShorteningKeepsStandOnce()
  {
    Said[] old = Many(0, 8, n => Step($"old-{n}")), last = [Told("last-0"), Step("last-1"), new Edge("Wrote the long report about item-7)")], fresh = [Told("new-0")];
    foreach (var (from, cols) in new[] { (120, 120), (120, 60), (120, 29), (48, 120) })
    {
      var kept = Add(Add(Screen([.. old, .. last], from), More([Note], from)), More(fresh, from));
      foreach (var next in new[] { cols, 120 }) kept = Size(kept, next, 24, [Note, .. last, .. fresh]);
      var text = Text(kept);
      foreach (var words in new[] { "Sentence last-0)", "step.py\" last-1)", "result of last-1)", "about item-7)", "Sentence new-0)", "Claude Code v", "Conversation compacted" }) AssertCount(1, words, text, $"{from} to {cols}");
      for (var n = 0; n < 8; n++) AssertCount(1, $"step.py\" old-{n})", text, $"{from} to {cols}");
    }
  }
  // Said twice before the shortening and once after it: only the ones the program kept are moved.
  [Fact] public void WhatWasReallySaidTwiceStaysAfterAShortening()
  {
    Said again = Told("again-0"); Said[] kept = [Note, Step("old-1")];
    var text = Text(Size(Size(Add(Screen([again, Step("old-0"), again, Step("old-1")], 120), More([Note], 120)), 60, 24, kept), 120, 40, kept));
    AssertCount(2, "Sentence again-0)", text, ""); AssertCount(1, "result of old-1)", text, "");
  }

  // Random conversations with narrow and wide panes, shortenings and new text: at the end every message stands once.
  [Fact] public void RandomTripsNeitherDoubleNorLoseAMessage()
  {
    for (var seed = 0; seed < 40; seed++)
    {
      var dice = new Random(seed); var number = 0; var all = new List<Said>();
      Said[] New(int count)
      {
        var said = Enumerable.Range(0, count).Select(_ => { number++; return dice.Next(2) == 0 ? Told($"number-{number}") : Step($"run-{number}"); }).ToArray();
        all.AddRange(said); return said;
      }
      Said[] talk = New(dice.Next(4, 13)); var kept = Screen(talk, 120);
      for (var turn = 0; turn < 4; turn++)
      {
        if (dice.Next(3) == 0) { talk = [Note, .. talk.Where(s => s != Note).TakeLast(dice.Next(0, 3))]; kept = Add(kept, More([Note], kept.Size.Columns)); }
        var said = New(dice.Next(1, 4)); talk = [.. talk, .. said]; kept = Add(kept, More(said, kept.Size.Columns));
        kept = Size(kept, dice.GetItems([29, 37, 48, 64, 82], 1)[0], dice.GetItems([9, 14, 24, 40], 1)[0], talk);
      }
      var text = Text(Size(kept, 120, 40, talk));
      foreach (var one in all)
        if (one is Say say) AssertCount(1, say.Words, text, $"run {seed}");
        else if (one is Tool tool) { AssertCount(1, $"Bash({tool.Title})", text, $"run {seed}"); AssertCount(1, tool.Out, text, $"run {seed}"); }
      AssertCount(1, "Claude Code v", text, $"run {seed}");
    }
  }
}
