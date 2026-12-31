using System.Globalization;

namespace TerminalDeck.Core.Sessions;

// Which text stays above a fresh drawing (26 Dec: text vanished from a session's screen). After Claude Code has made its
// conversation shorter by itself, it draws its header and then only what came after that. The header's words stand at the
// very top of the old screen, so everything between the header and the newest part counted as drawn again and was thrown
// away. The rule since: a redraw takes a row away only when the drawing has it. The same checks in the same order as on
// the Mac (BackendTerminalRedrawText.swift).
public static partial class TerminalRedraw
{
  // One redraw in numbers, for the terminals' log. Never text.
  public sealed record Measure(int Old, int Drawing, int Kept, int Copies, bool Found)
  {
    public bool Complete { get; init; } = true;
    public int MinimumLetters { get; init; }
    // The two drawings do not tell how they belong together: the screen to start from when the program is asked for both once more.
    public Before? Again { get; init; }
    public string Line => string.Create(CultureInfo.InvariantCulture, $"old rows {Old}, drawing {Drawing}, kept above it {Kept}, taken away as copies {Copies}, its words {(Found ? "found" : "not found")}");
  }
  // Places next to each other, in rows or in letters: `To` is the first one after them.
  internal readonly record struct Span(int From, int To)
  {
    public int Count => To - From;
    public bool Has(int at) => at >= From && at < To;
  }
  // Rows of the old screen, oldest first; Copies: rows older than the drawing that went because it has them too.
  internal sealed record Staying(List<Span> Rows, bool Found, int Copies)
  {
    public int Count => Rows.Sum(r => r.Count);
    public List<int[]> Cut { get; init; } = [];
    public (int Row, int Letters)? Part { get; init; }
  }

  // A whole row kept beside a cut drawing goes when a later drawing has it whole. Look above both text boxes only.
  internal static Staying Stays(Letters old, Letters fresh, IReadOnlyList<int[]> cut)
  {
    var gone = new HashSet<int>(); var drawn = new HashSet<int>(); var left = new List<int[]>();
    var takenOld = new List<int>(); var takenNew = new List<int>(); var older = new HashSet<int>();
    var groups = cut.GroupBy(row => string.Join(',', row)).Select(group => (Row: group.First(), Count: group.Count())).ToArray();
    var beside = groups.Select(group => (group.Row, Whole: old.Places(group.Row).Where(r => r.To <= old.Box).TakeLast(group.Count).ToArray())).ToArray();
    foreach (var (row, count) in groups)
    {
      var all = old.Places(row).Where(r => r.To <= old.Box).ToList(); var here = all.TakeLast(count).ToList();
      var there = fresh.Places(row).Where(r => r.To <= fresh.Box).ToList(); var whole = Math.Min(here.Count, there.Count);
      static IEnumerable<int> WithBlank(Span range, Letters all) => Enumerable.Range(range.From, range.Count + (range.To < all.Count && all.Blank(range.To) ? 1 : 0));
      void Take(Span range) { gone.UnionWith(WithBlank(range, old)); takenOld.AddRange(Enumerable.Range(range.From, range.Count).Where(r => !old.Empty(r))); }
      void TakeDrawn(Span range) { drawn.UnionWith(WithBlank(range, fresh)); takenNew.AddRange(Enumerable.Range(range.From, range.Count).Where(r => !fresh.Empty(r))); }
      if (whole > 0 && InOrder(row, beside, old, fresh) is { } order)
      {
        // It is known which row of the old text each one of the drawing is, and whose the whole ones beside the cut ones are.
        var went = here.FindAll(range => order.Whole.TryGetValue(range.From, out var form) && order.Drawn.ContainsValue(form));
        foreach (var range in went) Take(range);
        foreach (var range in there) if (order.Drawn.TryGetValue(range.From, out var at) && old.Cut(at) is not null) { Take(new(at, at + 1)); TakeDrawn(range); }
        foreach (var range in all) if (!went.Contains(range) && !order.Drawn.ContainsValue(range.From)) older.UnionWith(WithBlank(range, old));
        left.AddRange(Enumerable.Repeat(row, here.Count - went.Count)); continue;
      }
      foreach (var range in here.TakeLast(whole)) Take(range);
      var parts = Enumerable.Range(0, old.Count).Where(at => !gone.Contains(at) && old.Cut(at) is { } part && row.AsSpan().StartsWith(part)).ToList();
      var allDrawn = parts.Count <= Enumerable.Range(0, fresh.Box).Count(at => !drawn.Contains(at) && fresh.Cut(at) is null && parts.Any(part => fresh.Part(fresh.Of(at)).StartsWith(old.Cut(part))));
      var found = whole > 0 && allDrawn ? Math.Max(whole, Math.Min(parts.Count, there.Count)) : whole;
      foreach (var at in parts.TakeLast(found)) Take(new(at, at + 1));
      foreach (var range in there.TakeLast(found)) TakeDrawn(range);
      if (whole > 0 && found == there.Count && !Enumerable.Range(there[0].From, there[0].Count).Any(fresh.Head.Has))
        foreach (var range in all.Take(all.Count - whole)) older.UnionWith(WithBlank(range, old));
      if (whole == 0) left.AddRange(Enumerable.Repeat(row, here.Count));
    }
    var rows = Enumerable.Range(0, old.Count).Where(r => !gone.Contains(r)).ToArray();
    static int[] Places(List<int> taken, HashSet<int> gone, Letters all) => taken.Select(row => all.Starts[row] - gone.Where(at => at < row).Sum(at => all.Of(at).Count)).ToArray();
    var stays = Stays(gone.Count == 0 ? old : old.Only(rows), fresh,
      drawn.Count == 0 ? null : fresh.Only(Enumerable.Range(0, fresh.Count).Where(r => !drawn.Contains(r))),
      new(Places(takenOld, gone, old), Places(takenNew, drawn, fresh)),
      Enumerable.Range(0, rows.Length).Where(at => older.Contains(rows[at])).ToHashSet());
    var ranges = new List<Span>();
    foreach (var range in stays.Rows) for (var at = range.From; at < range.To; at++)
      if (ranges.Count > 0 && ranges[^1].To == rows[at]) ranges[^1] = ranges[^1] with { To = rows[at] + 1 }; else ranges.Add(new(rows[at], rows[at] + 1));
    foreach (var row in left) if (stays.Cut.Count(r => r.SequenceEqual(row)) < left.Count(r => r.SequenceEqual(row))) stays.Cut.Add(row);
    return stays with { Rows = ranges, Cut = stays.Cut.OrderBy(row => old.Places(row).LastOrDefault().From).ToList(),
      Part = stays.Part is { } part ? (rows[part.Row], part.Letters) : null };
  }
  // Rows that read alike as far as a narrow drawing had them ("… report abou…") are told apart by their order, which is the same
  // in the old text and in the drawing; the drawing has the last ones. `row`: one of those, whole; `whole`: the whole rows that
  // stay beside their cut forms, which stand in the order of those. Drawn: for the drawing's row the one of the old text. Whole:
  // for a whole row its cut form. Null when the order does not fit.
  private static (Dictionary<int, int> Drawn, Dictionary<int, int> Whole)? InOrder(int[] row, (int[] Row, Span[] Whole)[] whole, Letters old, Letters fresh)
  {
    var forms = Enumerable.Range(0, old.Box).Where(at => old.Cut(at) is { } part && row.AsSpan().StartsWith(part)).ToArray(); if (forms.Length == 0) return null;
    var words = forms.Select(at => old.Cut(at)!).DistinctBy(part => string.Join(',', part)).ToArray();
    bool Alike(ReadOnlySpan<int> text) { foreach (var part in words) if (text.StartsWith(part)) return true; return false; }
    var kept = whole.Where(one => Alike(one.Row)).SelectMany(one => one.Whole).OrderBy(range => range.From).ToArray();
    // Two different whole rows can stand at one place: one as wide as the terminal, and another that begins with all of it.
    if (kept.Length > forms.Length || kept.DistinctBy(range => range.From).Count() != kept.Length) return null;
    var mine = Enumerable.Range(0, old.Box).Where(at => !kept.Any(range => range.Has(at)) && Alike(old.Part(old.Of(at)))).ToArray();
    var theirs = Enumerable.Range(0, fresh.Box).Where(at => Alike(fresh.Part(fresh.Of(at)))).ToArray();
    var pairs = theirs.Zip(mine.Skip(Math.Max(0, mine.Length - theirs.Length))).ToArray();
    static ReadOnlySpan<int> Said(Letters all, int at) => all.Cut(at) is { } part ? part : all.Part(all.Of(at));
    foreach (var (there, here) in pairs) if (!Said(fresh, there).StartsWith(Said(old, here)) && !Said(old, here).StartsWith(Said(fresh, there))) return null;
    return (pairs.ToDictionary(pair => pair.First, pair => pair.Second), kept.Zip(forms).ToDictionary(pair => pair.First.From, pair => pair.Second));
  }
  internal sealed record Taken(int[] Old, int[] Fresh)
  {
    public static readonly Taken Empty = new([], []);
    public (int Old, int Fresh) Count(Span old, Span fresh)
    {
      static int Standing(int[] all, Span part, int[] others, Span there) => all.Count(at =>
        at == part.From ? !others.Contains(there.From) : at == part.To ? !others.Contains(there.To) : part.Has(at));
      return (Standing(Old, old, Fresh, fresh), Standing(Fresh, fresh, Old, old));
    }
  }
  internal static Staying Stays(Letters old, Letters fresh, Letters? known = null, Taken? taken = null, HashSet<int>? older = null)
  {
    var (keep, found, part) = Place(fresh, old); var text = new Known(fresh); var stays = new bool[old.Count]; var cut = new List<int[]>();
    var above = CopiesLeftOut(old, keep, text); foreach (var row in above) stays[row] = true;
    if (fresh.All.Length > 0)
    {
      var missing = Missing(old, new(keep, old.Count), known is null ? text : new(known), taken);
      foreach (var row in missing.Rows) stays[row] = true;
      foreach (var group in missing.Cut.GroupBy(row => string.Join(',', old.Part(old.Of(row)).ToArray())))
      {
        var row = old.Part(old.Of(group.First())).ToArray(); var all = old.Places(row); var here = all.Count(r => Enumerable.Range(r.From, r.Count).All(at => stays[at]));
        cut.AddRange(Enumerable.Repeat(row, Math.Min(group.Count(), Math.Max(0, 2 * here - all.Count))));
      }
    }
    foreach (var row in older ?? []) stays[row] = true;
    var moved = MovedBelow(old, known ?? fresh); foreach (var row in moved.Rows) stays[row] = false;
    foreach (var row in moved.Cut) if (stays[row] && old.Part(old.Of(row)).ToArray() is var whole && !cut.Exists(other => other.SequenceEqual(whole))) cut.Add(whole);
    // The session's own first rows are in every drawing, cut or broken for its width. When none of those on the old screen was
    // found again, the last ones are the drawing's: else they stood in the middle of the text once more for each shortening.
    var heads = old.HeadsLike(fresh);
    if (heads.Count > 0 && heads.TrueForAll(head => Enumerable.Range(head.From, head.Count).Any(row => stays[row]))) for (var row = heads[^1].From; row < heads[^1].To; row++) stays[row] = false;
    // Only the row right above the drawing: with another one between them its end would be missing there. The blank rows under it
    // are in the drawing.
    if (part is { } goesOn)
      if (stays[goesOn.Row] && !Enumerable.Range(goesOn.Row + 1, old.Count - goesOn.Row - 1).Any(row => stays[row] && !old.Blank(row))) for (var row = goesOn.Row + 1; row < old.Count; row++) stays[row] = false;
      else part = null;
    return new(Ranges(stays, old), found, keep - above.Count) { Cut = cut.OrderBy(row => old.Places(row).LastOrDefault().From).ToList(), Part = part };
  }
  private static readonly int[] ClaudeCode = "ClaudeCodev".Select(c => (int)c).ToArray();
  // When Claude Code makes its conversation shorter it keeps its last messages, and draws them behind the note that says so; on the
  // old screen they stand before that note. The drawing shows the session's own first rows and the note ("✻ …") right below them,
  // so its conversation begins there now, and what follows in the very order it stood before the note is not said again.
  private static (List<int> Rows, List<int> Cut) MovedBelow(Letters old, Letters fresh)
  {
    var head = fresh.Head; var name = Enumerable.Range(head.From, head.Count).FirstOrDefault(row => !fresh.Empty(row), -1);
    if (name < 0 || !fresh.Part(fresh.Of(name)).StartsWith(ClaudeCode)) return ([], []);
    var drawn = fresh.Blocks(new(head.To, fresh.Box)); if (drawn.Count < 2 || fresh.All[drawn[0].Letters.From] != 0x273b) return ([], []);
    // "… +23 lines (ctrl+o to expand)" can go on in the next row.
    static (int Rows, int[] Text) Said(Letters all, Letters.Block block)
    {
      var rows = Enumerable.Range(block.Rows.From, block.Rows.Count).TakeWhile(row => !all.IsMore(row)).Where(row => !all.Empty(row) && !all.IsStatus(row)).ToArray();
      return (rows.Length, [.. rows.SelectMany(row => all.Part(all.Of(row)).ToArray())]);
    }
    var here = old.Blocks(new(0, old.Box)); var told = drawn.ConvertAll(block => Said(fresh, block)); var were = here.ConvertAll(block => Said(old, block));
    bool Same(int a, int b) => were[a].Rows > 0 && told[b].Rows > 0 &&
      (were[a].Rows == 1 && told[b].Rows == 1 ? Letters.IsCut(were[a].Text, told[b].Text) : were[a].Text.AsSpan().SequenceEqual(told[b].Text));
    var note = here.Count - 1; while (note > 0 && !Same(note, 0)) note--; if (note <= 0) return ([], []);
    for (var count = Math.Min(note, drawn.Count - 1); count > 0; count--)
    {
      var before = note - count - 1; if (!Enumerable.Range(1, count).All(at => Same(before + at, at))) continue;
      // Whole here and cut there: it stays, like every such row.
      var cut = Enumerable.Range(1, count).Where(at => drawn[at].Rows.Count == 1 && fresh.Cut(drawn[at].Rows.From) is not null && old.Cut(here[before + at].Rows.From) is null).Select(at => here[before + at].Rows).ToArray();
      int from = here[note - count].Rows.From, to = here[note].Rows.To;
      return (Enumerable.Range(from, to - from).Where(row => !cut.Any(rows => rows.Has(row))).ToList(), cut.Select(rows => rows.From).ToList());
    }
    return ([], []);
  }
  // Some of these rows is text that the other one has not: no line about how far the program is, nor what it was cut to.
  private static bool HasOwn(Letters rows, Span part, Letters other)
  {
    var known = new Known(other);
    return Enumerable.Range(part.From, part.Count).Any(row => !rows.IsStatus(row) && !rows.IsMore(row) && rows.Cut(row) is null && known.Has(rows, row) == false);
  }
  // The rows of a later screen that the older one has not, and of those the ones that the drawing has not either.
  internal static (int Rows, List<Span> Stays) Added(Letters later, Letters before, Letters fresh)
  {
    var news = new bool[later.Count]; foreach (var row in Missing(later, new(0, later.Count), new(before)).Rows) news[row] = true;
    var rows = Ranges(news, later).Sum(r => r.Count); if (rows == 0) return (0, []);
    var stays = new bool[later.Count];
    foreach (var range in Stays(later, fresh).Rows) for (var row = range.From; row < range.To; row++) stays[row] = news[row];
    return (rows, Ranges(stays, later));
  }
  // Only the rows this screen has not yet.
  private static List<Span> News(Letters fresh, Letters before)
  {
    var news = new bool[fresh.Count]; foreach (var row in Missing(fresh, new(0, fresh.Count), new(before)).Rows) news[row] = true;
    return Ranges(news, fresh);
  }
  // "… +23 lines" is no text of its own: it stays only under a row that stays. Where a stretch goes, one of the blank rows
  // around it goes with it, or there would be more of them at every new size.
  private static List<Span> Ranges(bool[] rows, Letters old)
  {
    var ranges = new List<Span>(); var above = true; var gone = false;
    for (var row = 0; row < rows.Length; row++)
    {
      var stays = rows[row];
      if (!old.Empty(row)) { if (old.IsMore(row) && !above) stays = false; above = stays; }
      if (stays && gone && old.Blank(row) && ranges.Count > 0 && old.Blank(ranges[^1].To - 1)) stays = false;
      if (!stays) { gone |= !old.Blank(row); continue; }
      gone = false;
      if (ranges.Count > 0 && ranges[^1].To == row) ranges[^1] = ranges[^1] with { To = row + 1 }; else ranges.Add(new(row, row + 1));
    }
    return ranges;
  }

  // The words of some rows of a drawing.
  private sealed class Words
  {
    private const int Piece = 5;
    private readonly HashSet<ulong> whole = [], pieces = [];
    // The words of a table's rows, and what has a colon behind it, without that.
    private readonly HashSet<ulong> cells = [], names = [];
    public Words(Letters rows, int from, int to, Span? without = null)
    {
      for (var row = from; row < to; row++) if (without?.Has(row) != true) foreach (var word in rows.Words(row))
      {
        var key = Hash(rows.All, word); whole.Add(key); if (rows.Barred[row]) cells.Add(key);
        if (Name(rows, word) is { } name) names.Add(Hash(rows.All, name));
        pieces.UnionWith(Hashes(rows.All, word, Piece));
      }
    }
    private static Span? Name(Letters rows, Span word) => word.Count > 1 && rows.All[word.To - 1] == ':' ? word with { To = word.To - 1 } : null;
    // In a narrow terminal a table is a list: its column's name "What" is "What:" there. And the dot between two parts of a
    // row is gone where they stand in two rows. All: the row's words are here as they are, but for that; a word that is cut
    // or only alike does not count. Outside of `part` both texts are the same. Other: it has a word in its other form.
    public (bool All, bool Other) Shows(Letters rows, int row, Span part)
    {
      var own = rows.Words(row); var other = false;
      foreach (var word in own)
      {
        if (word.To <= part.From || word.From >= part.To || whole.Contains(Hash(rows.All, word))) continue;
        var isDot = own.Count > 1 && word.Count == 1 && rows.All[word.From] == 0xb7;
        if (!isDot && !(rows.Barred[row] && names.Contains(Hash(rows.All, word))) && !(Name(rows, word) is { } name && cells.Contains(Hash(rows.All, name)))) return (false, false);
        other = true;
      }
      return (true, other);
    }
    // A long word can be broken in two in a narrow table: half of its pieces are enough.
    public bool Has(Letters rows, Span word)
    {
      if (whole.Contains(Hash(rows.All, word))) return true;
      // A numbered step cannot be identified by a shared part of its long name or argument.
      // Exact flattened rows still match across widths; uncertain broken identifiers stay.
      if (rows.Part(word).ContainsAnyInRange('0', '9')) return false;
      var own = Hashes(rows.All, word, Piece); return own.Length > 0 && own.Count(pieces.Contains) * 2 >= own.Length;
    }
  }
  private sealed class Known
  {
    public const int Least = 12;
    public readonly Letters Rows;
    private readonly Span typed;
    private readonly Words words;
    private readonly Dictionary<ulong, List<int>> places = [];
    public Known(Letters rows)
    {
      var draft = rows.Draft;
      Rows = rows; words = new(rows, 0, rows.Count, draft); typed = draft.Count == 0 ? new(0, 0) : new(rows.Start(draft.From), rows.Start(draft.To));
      var keys = Hashes(rows.All, new(0, rows.All.Length), Least);
      for (var at = 0; at < keys.Length; at++) { if (!places.TryGetValue(keys[at], out var here)) places[keys[at]] = here = []; here.Add(at); }
    }
    // The drawing has this whole row; null for a row too short to tell. A table's cells stand in another order at another width.
    public bool? Has(Letters old, int row)
    {
      var all = old.Of(row); if (all.Count < Least) return null;
      if (places.TryGetValue(Hash(old.All, new(all.From, all.From + Least)), out var here))
        foreach (var at in here) if (at + all.Count <= Rows.All.Length && !(at < typed.To && at + all.Count > typed.From) && Rows.Part(new(at, at + all.Count)).SequenceEqual(old.Part(all))) return true;
      return old.Barred[row] && old.Words(row).All(word => words.Has(old, word));
    }
    // What of this stretch is no copy; null when the stretch is not the drawing's text. It is when three quarters of its
    // rows are the drawing's own. In a long one a row cut again by the terminal (words broken at its ends) is then known by
    // its words; one with a word or a number of its own stays. A longer stretch that was written for another width than it
    // was read at has hardly a whole row left (words broken anywhere): nearly every row must consist of the drawing's words.
    public List<int>? NotCopied(Letters old, List<int> stretch)
    {
      var has = stretch.ConvertAll(row => Has(old, row)); int all = has.Count(h => h is not null), known = has.Count(h => h == true);
      if (known > 0 && known * 4 >= all * 3) return stretch.Where((row, at) => has[at] != true && !(known >= 12 && Consists(old, row, anywhere: false))).ToList();
      var written = stretch.FindAll(row => !old.Empty(row)); if (written.Count < 12) return null;
      var own = new List<int>();
      foreach (var row in written) if (!Consists(old, row, anywhere: true)) { own.Add(row); if (own.Count * 10 > written.Count) return null; }
      return own;
    }
    // The row has no word that the drawing has not; `anywhere`: every word can be a part of one, else the first and last.
    private bool Consists(Letters old, int row, bool anywhere)
    {
      var own = old.Words(row);
      for (var at = 0; at < own.Count; at++)
      {
        if (words.Has(old, own[at])) continue;
        if (!anywhere && at > 0 && at < own.Count - 1) return false;
        var part = old.Part(own[at]);
        if (part.ContainsAnyInRange('0', '9') || !(Rows.All.AsSpan(0, typed.From).IndexOf(part) >= 0 || Rows.All.AsSpan(typed.To).IndexOf(part) >= 0)) return false;
      }
      return true;
    }
  }
  private const ulong Prime = 0x9E37_79B9_7F4A_7C15;
  private static ulong Hash(int[] letters, Span part)
  {
    var value = 0UL; for (var i = part.From; i < part.To; i++) value = unchecked(value * Prime + (ulong)letters[i] + 1);
    return value;
  }
  // The hash of every stretch of `length` letters.
  private static ulong[] Hashes(int[] letters, Span part, int length)
  {
    if (part.Count < length) return [];
    var top = 1UL; for (var i = 1; i < length; i++) top = unchecked(top * Prime);
    var all = new ulong[part.Count - length + 1]; all[0] = Hash(letters, new(part.From, part.From + length));
    for (var i = 1; i < all.Length; i++)
      all[i] = unchecked((all[i - 1] - ((ulong)letters[part.From + i - 1] + 1) * top) * Prime + (ulong)letters[part.From + i - 1 + length] + 1);
    return all;
  }

  // The rows above the drawing's place without the copies an earlier size left there. Only when the session begins as the
  // drawing does, only in a stretch from such a beginning to the next one that is mostly the drawing's text, and there only
  // the rows the drawing has.
  private static List<int> CopiesLeftOut(Letters old, int keep, Known text)
  {
    var all = Enumerable.Range(0, keep).ToList(); int begins = text.Rows.FirstWritten, top = old.FirstWritten;
    if (begins < 0 || top < 0 || top >= keep || text.Rows.Of(begins).Count < Known.Least) return all;
    bool Head(int row) => old.Part(old.Of(row)).SequenceEqual(text.Rows.Part(text.Rows.Of(begins)));
    if (!Head(top)) return all;
    var heads = all.FindAll(Head); heads.Add(keep); var stays = new List<int>();
    for (var i = 0; i + 1 < heads.Count; i++) { var stretch = all.GetRange(heads[i], heads[i + 1] - heads[i]); stays.AddRange(text.NotCopied(old, stretch) ?? stretch); }
    return stays;
  }

  // The rows from the drawing's place on that it does not have. Both texts are laid beside each other, first by their
  // blocks (a paragraph, a tool's row with its output), then between those by their letters: where the old one has
  // something between two places they share and the drawing has not, that stays.
  private static (List<int> Rows, List<int> Cut) Missing(Letters old, Span range, Known text, Taken? taken = null)
  {
    const int length = 48; var fresh = text.Rows; var found = new List<int>(); var cut = new List<int>();
    // The program's own text box and the lines under it are drawn anew each time.
    Span rows = new(range.From, Math.Max(range.From, old.Box)), freshRows = new(0, fresh.Box);
    if (rows.Count == 0) return (found, cut);
    int from = old.Start(rows.From), to = old.Start(rows.To), end = fresh.Start(freshRows.To);
    List<Letters.Block> blocks = old.Blocks(rows), drawnBlocks = fresh.Blocks(freshRows);

    var shared = new List<(Span Old, Span Fresh)>(); (int Old, int Fresh) here = (from, 0); var next = rows.From;
    foreach (var pair in Same(blocks, drawnBlocks, old, fresh).Select(p => (Old: blocks[p.Old].Letters, Fresh: drawnBlocks[p.Fresh].Letters)).Append((Old: new Span(to, to), Fresh: new Span(end, end))))
    {
      // Between two blocks: stretches that each has exactly once there, in the order both have them.
      var keys = new List<(int At, ulong Key)>(); var times = new Dictionary<ulong, int>(); var places = new Dictionary<ulong, int>();
      for (; next < rows.To && (old.Starts[next] < pair.Old.From || old.Empty(next)); next++)
      {
        var first = old.Starts[next]; if (first < here.Old || first + length > pair.Old.From || old.Empty(next)) continue;
        var key = Hash(old.All, new(first, first + length)); keys.Add((first, key)); times[key] = times.GetValueOrDefault(key) + 1;
      }
      if (keys.Count > 0)
      {
        var drawn = Hashes(fresh.All, new(here.Fresh, pair.Fresh.From), length);
        for (var at = 0; at < drawn.Length; at++) places[drawn[at]] = places.ContainsKey(drawn[at]) ? -1 : here.Fresh + at;
      }
      var once = new List<(int Old, int Fresh)>();
      foreach (var (at, key) in keys)
        if (times[key] == 1 && places.TryGetValue(key, out var there) && there >= 0 && old.Part(new(at, at + length)).SequenceEqual(fresh.Part(new(there, there + length)))) once.Add((at, there));
      foreach (var (at, there) in InOrder(once)) shared.Add((new(at, at), new(there, there)));
      shared.Add(pair); here = (pair.Old.To, pair.Fresh.To);
    }

    var begin = new HashSet<int> { to }; for (var row = rows.From; row < rows.To; row++) begin.Add(old.Starts[row]);
    here = (from, 0); var heads = old.HeadsLike(fresh); bool Head(int row) => heads.Exists(head => head.Has(row));
    foreach (var place in shared) { Between(here, place.Old.From, place.Fresh.From); here = (place.Old.To, place.Fresh.To); }
    return (found, cut);

    // These rows, and all of a paragraph or a tool that has a row of its own among them (of a tool its title): what it has in common
    // with another one is its text too. A title that the drawing only cut is the drawing's. Only the program's own messages: other
    // text can be a whole page with one changed row: of it only what is in `between`.
    IEnumerable<int> Entire(HashSet<int> stay, List<int>? between = null)
    {
      var all = new List<int>(stay);
      foreach (var block in blocks)
      {
        if (!stay.Any(row => block.Rows.Has(row) && !Head(row) && old.Starts[row] < block.Title.To && (old.Of(row).Count >= Known.Least || old.Part(old.Of(row)).ContainsAnyInRange('0', '9')))) continue;
        if (block.IsTool && drawnBlocks.Exists(other => other.IsTool && Letters.IsCut(old.Part(block.Title), fresh.Part(other.Title)))) continue;
        var whole = old.All[old.Starts[block.Rows.From]] is 0x23fa or 0x25cf;
        for (var row = block.Rows.From; row < block.Rows.To; row++)
          if ((whole || between?.Contains(row) == true) && !stay.Contains(row) && !Head(row) && !old.Empty(row) && !old.IsStatus(row)) all.Add(row);
      }
      return all;
    }
    // Old letters a to c stand where the drawing has b to d.
    void Between((int Old, int Fresh) start, int c, int freshEnd)
    {
      var (a, b) = start; var d = freshEnd;
      // From both sides as far as they are the same.
      while (a < c && b < d && old.All[a] == fresh.All[b]) { a++; b++; }
      while (c > a && d > b && old.All[c - 1] == fresh.All[d - 1]) { c--; d--; }
      if (a >= c)
      {
        // The drawing has more in the middle of a word ("file3", "file13"): that is another word, and the row of this one is not there.
        if (b < d && a > 0 && old.RowsOf(new(a - 1, a), rows) is [var row, ..] && old.Starts[row] < a && a < old.End(row) && (!old.Begins(a) || d < fresh.All.Length && !fresh.Begins(d)) &&
            !old.IsStatus(row) && !old.IsMore(row) && !old.IsSummary(row) && !old.Barred[row]) found.AddRange(Entire([row]));
        return;
      }
      // All of the drawing is used: what the old text has more begins at a row, not in the middle of one that only begins
      // like the row after the gap.
      if (b == d && !(begin.Contains(a) && begin.Contains(c)))
        for (var back = 1; b - back >= start.Fresh && a - back >= start.Old && old.All[c - back] == fresh.All[b - back]; back++)
          if (begin.Contains(a - back) && begin.Contains(c - back)) { a -= back; c -= back; b -= back; d -= back; break; }
      List<int> between = old.RowsOf(new(a, c), rows), drawn = fresh.RowsOf(new(b, d), freshRows); if (between.Count == 0) return;
      int top = between[0], bottom = between[^1];
      // Matching anchors and changed digits do not identify a transient page.
      // Numeric prose is history too; keep it whenever replacement is uncertain.
      var words = drawn.Count > 0 ? new Words(fresh, drawn[0], drawn[^1] + 1) : new Words(fresh, 0, 0);
      var lines = between.Count(row => !old.IsStatus(row));
      var more = drawn.Count == 0 ? (Old: 0, Fresh: 0) : (taken ?? Taken.Empty).Count(new(old.Starts[top], old.End(bottom)), new(fresh.Starts[drawn[0]], fresh.End(drawn[^1])));
      var replaced = lines + more.Old <= 3 && drawn.Count(row => !fresh.IsStatus(row)) + more.Fresh >= lines + more.Old;
      var cutHere = drawn.Where(at => !fresh.Head.Has(at)).Select(fresh.Cut).OfType<int[]>().ToList();
      // The first rows as they were at another width, where the drawing has its own.
      var hasHead = drawn.Exists(fresh.Head.Has); var left = new HashSet<int>();
      foreach (var row in between)
      {
        if (old.IsStatus(row) || old.IsMore(row) || hasHead && Head(row)) continue;
        if (old.Cut(row) is { } part && drawn.Any(at => fresh.Part(fresh.Of(at)).StartsWith(part) && (fresh.Cut(at) is not { } shorter || shorter.Length > part.Length))) continue;
        // What is behind the edge is not in the drawing, however much of its last word is ("item-10)", "item-1…").
        if (old.Cut(row) is null && cutHere.Exists(part => old.Part(old.Of(row)).StartsWith(part))) { left.Add(row); continue; }
        var own = old.Words(row); var has = own.Count(word => words.Has(old, word));
        // One short line of the program's own in place of another: its newer wording ("Calling a tool 3 times… (ctrl+o to expand)",
        // "Called ... 5 times"), or a counter's. A message is never one: "Looked at step-1" is not an older "Looked at step-10".
        var isProgram = old.IsSummary(row) || old.Of(row).Count < Known.Least && !blocks.Exists(block => block.Rows.Has(row) && old.IsMessage(block.Rows.From));
        if (has < own.Count && !(replaced && isProgram && old.Of(row).Count <= 60 && has * 2 >= own.Count)) left.Add(row);
      }
      if (left.Count == 0) return;
      var before = found.Count; Stretch();
      // A table that is a list there: of what stays here, the rows that the drawing shows in that form go.
      var forms = between.ConvertAll(row => (Row: row, Shown: words.Shows(old, row, new(a, c))));
      if (forms.Exists(form => form.Shown.Other))
      {
        var stay = found.Skip(before).Where(row => !old.Empty(row)).ToHashSet(); stay.ExceptWith(forms.Where(form => form.Shown.All).Select(form => form.Row));
        bool Stay(int row)
        {
          if (!old.Empty(row)) return stay.Contains(row);
          int above = row, below = row; while (above >= rows.From && old.Empty(above)) above--; while (below < rows.To && old.Empty(below)) below++;
          return stay.Contains(above) || stay.Contains(below);
        }
        var kept = found.Skip(before).Where(Stay).ToList(); found.RemoveRange(before, found.Count - before); found.AddRange(kept);
      }
      var parts = drawn.Select(fresh.Cut).OfType<int[]>().ToList(); var open = new List<int[]>(parts);
      if (parts.Count > 0) foreach (var row in found.Skip(before).Distinct().OrderDescending())
      {
        var own = old.Part(old.Of(row)).ToArray(); var at = open.FindLastIndex(part => own.AsSpan().StartsWith(part));
        if (at >= 0) { open.RemoveAt(at); cut.Add(row); }
        else if (parts.Exists(part => own.AsSpan().StartsWith(part)) && old.Places(own).Count == 1) cut.Add(row);
      }

      void Stretch()
      {
        // Another copy of what the drawing has elsewhere.
        if (text.NotCopied(old, between.FindAll(row => !old.IsStatus(row))) is { } copied) { found.AddRange(Entire(copied.Where(left.Contains).ToHashSet(), between)); return; }
        // A tool's output goes or stays with the tool's row: how much of it is shown is another matter at every width.
        foreach (var block in blocks)
        {
          if (!block.IsTool || block.Rows.From > bottom || block.Rows.To <= top || !Enumerable.Range(block.Rows.From, block.Rows.Count).Any(left.Contains)) continue;
          var isDrawn = drawnBlocks.Exists(other => other.IsTool && other.Letters.To > b && other.Letters.From < d && Letters.IsCut(old.Part(block.Title), fresh.Part(other.Title)));
          for (var row = block.Rows.From; row < block.Rows.To; row++)
            if (old.Empty(row)) continue; else if (isDrawn) left.Remove(row); else if (!old.IsStatus(row)) left.Add(row);
        }
        if (left.Count == 0) return;
        // A stretch of its own stays whole, with its blank rows and edges, but for whole rows at its ends that the drawing
        // has right here; else only what the drawing has not.
        found.AddRange(Entire(left)); if (left.Count * 2 < lines) return;
        bool Here(int row) => !left.Contains(row) && old.Of(row) is { Count: >= Known.Least } own && start.Fresh + own.Count <= freshEnd && fresh.Part(new(start.Fresh, freshEnd)).IndexOf(old.Part(own)) >= 0;
        var first = between.FindIndex(row => !Here(row)) is >= 0 and var one ? between[one] : top;
        var last = (between.FindLastIndex(row => !Here(row)) is >= 0 and var other ? between[other] : bottom) + 1;
        while (first > rows.From && old.Empty(first - 1)) first--;
        while (last < rows.To && old.Empty(last)) last++;
        for (var row = first; row < last; row++) found.Add(row);
      }
    }
  }
  // The blocks that both have, in order: first those each has once, then between them as many letters as possible, the
  // latest ones where there is a choice (both texts end alike).
  private static List<(int Old, int Fresh)> Same(List<Letters.Block> a, List<Letters.Block> b, Letters old, Letters fresh)
  {
    var ka = a.ConvertAll(block => Hash(old.All, block.Title)); var kb = b.ConvertAll(block => Hash(fresh.All, block.Title));
    // A tool that has only begun does not stand for one that is done.
    bool Equal(int i, int j) => ka[i] == kb[j] && a[i].IsTool == b[j].IsTool && !(b[j].IsRunning && !a[i].IsRunning) && old.Part(a[i].Title).SequenceEqual(fresh.Part(b[j].Title));
    var once = new Dictionary<ulong, int>(); var times = new Dictionary<ulong, int>();
    for (var j = 0; j < kb.Count; j++) once[kb[j]] = once.ContainsKey(kb[j]) ? -1 : j;
    foreach (var key in ka) times[key] = times.GetValueOrDefault(key) + 1;
    var pairs = new List<(int Old, int Fresh)>();
    for (var i = 0; i < ka.Count; i++) if (times[ka[i]] == 1 && once.TryGetValue(ka[i], out var j) && j >= 0 && Equal(i, j)) pairs.Add((i, j));
    var same = new List<(int Old, int Fresh)>(); (int Old, int Fresh) here = (0, 0);
    foreach (var next in InOrder(pairs).Append((Old: a.Count, Fresh: b.Count)))
    {
      var theirs = kb.GetRange(here.Fresh, next.Fresh - here.Fresh).ToHashSet(); var mine = Enumerable.Range(here.Old, next.Old - here.Old).Where(i => theirs.Contains(ka[i])).ToArray();
      var ours = mine.Select(i => ka[i]).ToHashSet(); var other = Enumerable.Range(here.Fresh, next.Fresh - here.Fresh).Where(j => ours.Contains(kb[j])).ToArray();
      var wide = other.Length + 1;
      if (mine.Length > 0 && other.Length > 0 && (long)mine.Length * wide <= 8_000_000)
      {
        var best = new int[(mine.Length + 1) * wide];
        for (var i = 1; i <= mine.Length; i++)
          for (var j = 1; j < wide; j++)
          {
            var most = Math.Max(best[(i - 1) * wide + j], best[i * wide + j - 1]);
            if (Equal(mine[i - 1], other[j - 1])) most = Math.Max(most, best[(i - 1) * wide + j - 1] + a[mine[i - 1]].Title.Count);
            best[i * wide + j] = most;
          }
        var found = new List<(int, int)>();
        for (int i = mine.Length, j = other.Length; i > 0 && j > 0;)
        {
          var all = best[i * wide + j];
          if (Equal(mine[i - 1], other[j - 1]) && all == best[(i - 1) * wide + j - 1] + a[mine[i - 1]].Title.Count) { i--; j--; found.Add((mine[i], other[j])); }
          else if (all == best[i * wide + j - 1]) j--; else i--;
        }
        found.Reverse(); same.AddRange(found);
      }
      if (next.Old < a.Count) same.Add(next);
      here = (next.Old + 1, next.Fresh + 1);
    }
    return same;
  }
  // The most pairs whose places grow in both.
  private static List<(int Old, int Fresh)> InOrder(List<(int Old, int Fresh)> pairs)
  {
    var ends = new List<int>(); var before = new int[pairs.Count];
    for (var i = 0; i < pairs.Count; i++)
    {
      int low = 0, high = ends.Count; while (low < high) { var middle = (low + high) / 2; if (pairs[ends[middle]].Fresh < pairs[i].Fresh) low = middle + 1; else high = middle; }
      before[i] = low > 0 ? ends[low - 1] : -1;
      if (low == ends.Count) ends.Add(i); else ends[low] = i;
    }
    var order = new List<(int, int)>(); for (var at = ends.Count > 0 ? ends[^1] : -1; at >= 0; at = before[at]) order.Add(pairs[at]);
    order.Reverse(); return order;
  }

  // Rows as the letters they show, spaces and box drawing left out, so the same text reads the same at every width.
  internal sealed class Letters
  {
    public int Indent(int row) => indents[row];
    public readonly int[] All, Starts;
    // A table's row: it has more than one upright line.
    public readonly bool[] Barred;
    // The letter begins a word; the row is a line across the screen, or begins with one; how many empty cells the row
    // begins with.
    private readonly bool[] begins, ruled, lined, blank; private readonly int[] indents; private readonly int screenEnd;
    public Letters(IReadOnlyList<TerminalSheet.Row> rows, int screenEnd = 0)
    {
      this.screenEnd = Math.Max(rows.Count, screenEnd);
      Starts = new int[rows.Count]; Barred = new bool[rows.Count]; ruled = new bool[rows.Count]; lined = new bool[rows.Count]; blank = new bool[rows.Count]; indents = new int[rows.Count];
      var all = new List<int>(); var first = new List<bool>();
      for (var r = 0; r < rows.Count; r++)
      {
        Starts[r] = all.Count; var cells = rows[r].Cells; var word = false; int across = 0, upright = 0; indents[r] = cells.Length;
        for (var column = 0; column < cells.Length; column++)
        {
          // The empty half of a wide letter ends no word.
          if (cells[column].Text is not { } text) { word = false; continue; }
          if (text.Length == 0) continue;
          var code = char.IsHighSurrogate(text[0]) && text.Length > 1 ? char.ConvertToUtf32(text, 0) : text[0];
          if (code <= ' ' || code == 0xa0) { word = false; continue; }
          if (indents[r] == cells.Length) indents[r] = column;
          if (code is >= 0x2500 and <= 0x259f) { word = false; if (code == 0x2500) across++; else if (code == 0x2502) upright++; continue; }
          if (across >= 20 && upright == 0 && all.Count == Starts[r]) lined[r] = true;
          all.Add(code); first.Add(!word); word = true;
        }
        blank[r] = indents[r] == cells.Length; ruled[r] = across >= 10 && upright == 0 && all.Count == Starts[r]; Barred[r] = upright > 1;
      }
      All = [.. all]; begins = [.. first];
    }
    public int Count => Starts.Length;
    // This letter begins a word.
    public bool Begins(int letter) => begins[letter];
    public int Start(int row) => row < Starts.Length ? Starts[row] : All.Length;
    public int End(int row) => Start(row + 1);
    public Span Of(int row) => new(Starts[row], End(row));
    public ReadOnlySpan<int> Part(Span part) => All.AsSpan(part.From, part.Count);
    public bool Empty(int row) => End(row) == Starts[row];
    // Not even a line of a table.
    public bool Blank(int row) => blank[row];
    public int FirstWritten { get { for (var row = 0; row < Count; row++) if (!Empty(row)) return row; return -1; } }
    public bool Holds(int[] other, int from, int count) => All.AsSpan().IndexOf(other.AsSpan(from, count)) >= 0;
    public bool Same(int at, int[] other, int from, int count) => at >= 0 && at + count <= All.Length && All.AsSpan(at, count).SequenceEqual(other.AsSpan(from, count));

    // A paragraph, or a tool's row with its output.
    internal sealed class Block
    {
      // Letters: all of it. Title: what tells it from others (of a tool its own row, without the output).
      public Span Rows, Letters, Title;
      // IsRunning: a tool without any output yet.
      public bool IsTool, IsRunning;
    }
    public List<Block> Blocks(Span range)
    {
      var blocks = new List<Block>(); var apart = true;
      for (var row = range.From; row < range.To; row++)
      {
        if (Empty(row)) { apart = true; continue; }
        var first = All[Starts[row]]; var block = blocks.Count > 0 ? blocks[^1] : null;
        // A tool's output is set in, also after a blank row of its own.
        var starts = first is 0x23fa or 0x25cf or 0x276f || apart && !(block is { IsTool: true } && indents[row] >= 4);
        apart = false;
        if (starts || block is null) { blocks.Add(new() { Rows = new(row, row + 1), Letters = Of(row), Title = Of(row) }); continue; }
        if (first == 0x23bf && !block.IsTool) block.IsTool = block.IsRunning = true;
        block.Rows = block.Rows with { To = row + 1 }; block.Letters = block.Letters with { To = End(row) };
        if (!block.IsTool) block.Title = block.Letters; else if (!IsStatus(row)) block.IsRunning = false;
      }
      return blocks;
    }
    // The rows in `range` that have some of these letters.
    public List<int> RowsOf(Span part, Span range)
    {
      int low = range.From, high = range.To; while (low < high) { var middle = (low + high) / 2; if (End(middle) > part.From) high = middle; else low = middle + 1; }
      var rows = new List<int>(); for (; low < range.To && Starts[low] < part.To; low++) if (!Empty(low)) rows.Add(low);
      return rows;
    }
    public Letters Only(IEnumerable<int> rows)
    {
      var selected = rows.ToArray(); var all = new List<int>(); var words = new List<bool>(); var starts = new List<int>();
      foreach (var row in selected) { starts.Add(all.Count); all.AddRange(Part(Of(row)).ToArray()); words.AddRange(begins[Starts[row]..End(row)]); }
      return new([.. all], [.. starts], [.. words], selected.Select(r => ruled[r]).ToArray(), selected.Select(r => lined[r]).ToArray(),
        selected.Select(r => blank[r]).ToArray(), selected.Select(r => Barred[r]).ToArray(), selected.Select(r => indents[r]).ToArray());
    }
    private Letters(int[] all, int[] starts, bool[] begins, bool[] ruled, bool[] lined, bool[] blank, bool[] barred, int[] indents)
    { All = all; Starts = starts; this.begins = begins; this.ruled = ruled; this.lined = lined; this.blank = blank; Barred = barred; this.indents = indents; screenEnd = starts.Length; }
    public int[]? Cut(int row) => Of(row) is { Count: > 12 } own && All[own.To - 1] == 0x2026 ? Part(own)[..^1].ToArray() : null;
    public List<Span> Places(int[] wanted)
    {
      var places = new List<Span>();
      for (var first = 0; first < Count; first++)
      {
        if (Empty(first) || !Same(Starts[first], wanted, 0, wanted.Length)) continue;
        var last = first; while (last < Count && End(last) < Starts[first] + wanted.Length) last++;
        if (last < Count && End(last) == Starts[first] + wanted.Length) places.Add(new(first, last + 1));
      }
      return places;
    }
    public bool IsMessage(int row) => !Empty(row) && All[Starts[row]] is 0x23fa or 0x25cf or 0x276f or 0x273b;
    public Span Head
    {
      get
      {
        var first = 0; while (first < Count && Blank(first)) first++;
        if (first >= Box) return new(0, 0);
        if (Frame is { } frame && frame.To <= Box) return frame;
        var end = first; while (end < Math.Min(first + 4, Box) && !Blank(end) && !IsMessage(end)) end++;
        return new(first, end);
      }
    }
    public Span? Frame
    {
      get
      {
        var first = 0; while (first < Count && Blank(first)) first++;
        int[] welcome = "WelcometoClaudeCode".Select(c => (int)c).ToArray();
        if (first + 1 >= Count || !ruled[first]) return null;
        var line = Part(Of(first + 1));
        if (!line.StartsWith(welcome) && !(line.Length > 0 && line[1..].StartsWith(welcome))) return null;
        for (var row = first + 2; row < Math.Min(first + 20, Count); row++) if (ruled[row]) return new(first, row + 1);
        return null;
      }
    }
    public bool IsLeftByClear(IEnumerable<int> rows)
    {
      var tips = false;
      bool Begins(int row, string words) => Part(Of(row)).StartsWith(words.Select(c => (int)c).ToArray());
      foreach (var row in rows)
      {
        if (Begins(row, "Tipsforgettingstarted")) { tips = true; continue; }
        var text = Part(Of(row));
        if (tips && text.Length >= 2 && text[0] is >= '1' and <= '9' && text[1] == '.') continue;
        if (!(Begins(row, ">/clear") || Begins(row, "⎿(nocontent)") || Begins(row, "※Tip:"))) return false;
      }
      return true;
    }
    // The places where this text has the same first rows as that drawing, each as wide as it was then: a row can be cut at the edge
    // ("with medium …") or in its middle ("/…/shop"), broken in two, or two of them be one. Another version, model or folder is not the same.
    public List<Span> HeadsLike(Letters fresh)
    {
      var head = Enumerable.Range(fresh.Head.From, fresh.Head.Count).Where(row => !fresh.Empty(row)).ToArray(); var places = new List<Span>();
      if (head.Length == 0 || !fresh.Part(fresh.Of(head[0])).StartsWith(ClaudeCode)) return places;
      static List<int[]> Parts(ReadOnlySpan<int> text)
      {
        var parts = new List<int[]>(); while (text.IndexOf(0x2026) is >= 0 and var at) { if (at > 0) parts.Add(text[..at].ToArray()); text = text[(at + 1)..]; }
        if (text.Length > 0) parts.Add(text.ToArray()); return parts;
      }
      var box = Box;
      for (var row = 0; row < box; row++)
      {
        if (Empty(row) || !IsCut(Part(Of(row)), fresh.Part(fresh.Of(head[0])))) continue;
        var end = row + 1; while (end < Math.Min(row + 8, box) && !Blank(end) && !IsMessage(end)) end++;
        if (end == Math.Min(row + 8, box)) end = Math.Min(row + 4, box);
        var all = Part(new(Starts[row], End(end - 1))).ToArray(); var from = row;
        if (Array.TrueForAll(head[1..], there =>
        {
          var own = fresh.Part(fresh.Of(there)).ToArray(); if (Parts(own).TrueForAll(part => all.AsSpan().IndexOf(part) >= 0)) return true;
          for (var at = from; at < end; at++)
            if (Part(Of(at)).Contains(0x2026) && Parts(Part(Of(at))) is var parts && parts.Sum(part => part.Length) >= 8 && parts.TrueForAll(part => own.AsSpan().IndexOf(part) >= 0)) return true;
          return false;
        })) places.Add(new(row, end));
      }
      return places;
    }
    // The same tool's row, one of them cut shorter ("…").
    public static bool IsCut(ReadOnlySpan<int> a, ReadOnlySpan<int> b)
    {
      static int Open(ReadOnlySpan<int> text) { var at = text.LastIndexOf(0x2026); return at >= 12 && text.Length - at <= 2 ? at : -1; }
      return Open(a) is >= 0 and var x && b.StartsWith(a[..x]) || Open(b) is >= 0 and var y && a.StartsWith(b[..y]) || a.SequenceEqual(b);
    }
    public List<Span> Words(int row)
    {
      var words = new List<Span>(); int first = Starts[row], end = End(row); if (first == end) return words;
      for (var i = first + 1; i < end; i++) if (begins[i]) { words.Add(new(first, i)); first = i; }
      words.Add(new(first, end)); return words;
    }
    // Where the program's text box begins: the second last line across the screen, near the end. Without one: all rows. The
    // console host cuts a line that is too long for a narrower screen: what runs on in the next row is the same line.
    public int Box => BoxOf(row => ruled[row], false);
    // The same on a screen the console host painted: there a line can have the next row's text behind it.
    public int PaintedBox => BoxOf(row => ruled[row] || lined[row], true);
    public Span Draft
    {
      get
      {
        var box = Box; if (box >= Count) return new(0, 0);
        for (var row = box + 1; row < Count; row++) if (ruled[row]) return new(box + 1, row);
        return new(0, 0);
      }
    }
    private bool IsTyping(int row) => row < Count && !Empty(row) &&
      (All[Starts[row]] == 0x276f || All[Starts[row]] == '>' && Barred[row] && !(row > 1 && Barred[row - 2]));
    private int BoxOf(Func<int, bool> isLine, bool painted)
    {
      var end = Count - 1; while (end >= 0 && Empty(end)) end--;
      int Begins(int before)
      {
        int last = -1, second = -1;
        for (var row = Math.Max(0, before - 40); row < Math.Min(before, Count); row++) if (isLine(row) && !(row > 0 && ruled[row - 1])) (second, last) = (last, row);
        return second >= 0 && last + 8 > end ? second : Count;
      }
      bool Prompt(int box)
      {
        var next = box + 1;
        // The host can wrap one ruled line over several rows, or append the prompt to a painted line.
        if (painted && lined[box] && IsTyping(box)) return true;
        while (next < Count && ruled[next]) next++;
        return IsTyping(next);
      }
      var box = Begins(screenEnd); if (box < Count && Prompt(box)) return box;
      var written = Count - 1; while (written >= 0 && Blank(written)) written--;
      box = Begins(written + 1);
      return box < Count && Prompt(box) ? box : Count;
    }
    // A line that sums up what tools did: it is not finished ("…") or can be opened.
    public bool IsSummary(int row) => Part(Of(row)).Contains(0x2026) || Part(Of(row)).IndexOf(Hint) >= 0;
    private static readonly int[] Hint = "(ctrl+o".Select(c => (int)c).ToArray();
    // The line that says how much of a long output is not shown.
    public bool IsMore(int row) => Part(Of(row)).StartsWith([0x2026, '+']);
    // A line that tells how far the program is, true for a moment only: "✻ Working… (12s)", its tip, "Running…".
    public bool IsStatus(int row)
    {
      if (Empty(row)) return false;
      var text = Part(Of(row)); text = text[..Math.Min(60, text.Length)];
      if (text[0] == 0x23bf) return text[1..].StartsWith(Tip) || text[1..].StartsWith(Running);
      return text[0] is 0xb7 or 0x2722 or 0x2733 or 0x2736 or 0x273b or 0x273d or '*' && text.Contains(0x2026);
    }
    private static readonly int[] Tip = ['T', 'i', 'p', ':'], Running = ['R', 'u', 'n', 'n', 'i', 'n', 'g', 0x2026];
  }
}
