using System.Text;
using TerminalDeck.Core.Cloud;
using Xunit.Abstractions;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LmMemoryCaptureTests(ITestOutputHelper output)
{
  private const string Store = "2b7e1516-28ae-4d2a-a6d2-abf7158809cf";
  private const string Device = "e3c75f30-363e-4323-a592-cf07fe14c4a6";
  private sealed class Slot : ICloudLedgerSlot
  {
    private byte[]? bytes;
    public byte[]? Read() => bytes;
    public void Write(byte[] value) => bytes = value;
  }
  private sealed class Counted(IDeckMemoryCloudStore inner) : IDeckMemoryCloudStore
  {
    internal int Walks, Examined, Inspections, Reads;
    internal Action? DuringInspect { get; set; }
    public string StoreId => inner.StoreId;
    public IReadOnlyList<DeckMemoryRow> Rows(string table) => inner.Rows(table);
    public DeckMemoryRow? Find(string table, IReadOnlyList<DeckMemoryCell> keys) => inner.Find(table, keys);
    public DeckMemoryRow? FindWhere(string table, string column, DeckMemoryCell value) => inner.FindWhere(table, column, value);
    public void PutRow(DeckMemoryRow row, IReadOnlyList<DeckMemoryCell>? replacing) => inner.PutRow(row, replacing);
    public long AllocateInteger(string table) => inner.AllocateInteger(table);
    public IReadOnlyList<DeckMemoryFileInfo> ListFiles() { Walks++; var files = inner.ListFiles(); Examined += files.Count; return files; }
    public bool TryInspectFile(string path, out DeckMemoryFileInfo? file)
    {
      Inspections++;
      var supported = inner.TryInspectFile(path, out file);
      DuringInspect?.Invoke();
      return supported;
    }
    public byte[]? ReadFile(string path) { Reads++; return inner.ReadFile(path); }
    public void WriteFile(string path, byte[] bytes) => inner.WriteFile(path, bytes);
    public void RemoveFile(string path, string expectedHash) => inner.RemoveFile(path, expectedHash);
    public void Flush() => inner.Flush();
    internal void Reset() { Walks = Examined = Inspections = Reads = 0; }
  }

  private static async Task<IReadOnlyList<CloudOperation>> Capture(CloudMemoryAdapter adapter)
  {
    var capture = await adapter.CaptureAsync(() => 1_000, default);
    capture.Commit();
    return capture.Operations;
  }
  private static InMemoryDeckMemoryStore Notes()
  {
    var raw = new InMemoryDeckMemoryStore(Store);
    for (var i = 0; i < 41; i++) raw.WriteFile($"notes/topic-{i}.md", Encoding.UTF8.GetBytes("before"));
    return raw;
  }

  [Fact]
  public async Task Saving_one_indexed_topic_examines_one_file_and_keeps_every_other_topic()
  {
    var raw = Notes(); var counted = new Counted(raw);
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device);
    adapter.FeedRead(); Assert.Equal(41, (await Capture(adapter)).Count);
    counted.Reset();
    tracked.WriteFile("notes/topic-0.md", Encoding.UTF8.GetBytes("after"));
    var operations = await Capture(adapter);
    output.WriteLine($"One indexed save: full walks={counted.Walks}; enumerated files={counted.Examined}; direct inspections={counted.Inspections}; byte reads={counted.Reads}; exports={operations.Count}");
    Assert.Equal(0, counted.Walks); Assert.Equal(0, counted.Examined);
    Assert.Equal(1, counted.Inspections); Assert.Equal(1, counted.Reads); Assert.Single(operations);
    Assert.Equal(41, raw.ListFiles().Count);
    Assert.Equal("before", Encoding.UTF8.GetString(raw.ReadFile("notes/topic-40.md")!));
    counted.Reset(); Assert.Empty(await Capture(adapter));
    Assert.Equal(0, counted.Walks + counted.Inspections + counted.Reads);
  }

  [Fact]
  public async Task An_index_row_saved_with_a_topic_does_not_force_a_file_walk()
  {
    var counted = new Counted(Notes());
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device);
    adapter.FeedRead(); await Capture(adapter); counted.Reset();
    tracked.PutRow(new("settings", [DeckMemoryCell.Text("hoot"), DeckMemoryCell.Text("tidy.on"), DeckMemoryCell.Text("1"), DeckMemoryCell.Real(1)]), null);
    tracked.WriteFile("notes/topic-0.md", Encoding.UTF8.GetBytes("after"));
    Assert.Equal(2, (await Capture(adapter)).Count);
    Assert.Equal(0, counted.Walks); Assert.Equal(1, counted.Inspections); Assert.Equal(1, counted.Reads);
  }

  [Fact]
  public async Task An_unindexed_file_and_unknown_events_keep_the_full_fallback()
  {
    var counted = new Counted(Notes());
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device);
    adapter.FeedRead(); await Capture(adapter); counted.Reset();
    tracked.WriteFile("notes/new.md", Encoding.UTF8.GetBytes("new"));
    Assert.Single(await Capture(adapter));
    Assert.Equal(1, counted.Walks); Assert.Equal(42, counted.Examined);
    counted.Reset(); tracked.Invalidate(); Assert.Empty(await Capture(adapter));
    Assert.Equal(1, counted.Walks); Assert.Equal(42, counted.Examined);
    counted.Reset(); tracked.LostEvents(); Assert.Empty(await Capture(adapter)); Assert.Empty(await Capture(adapter));
    Assert.Equal(2, counted.Walks);
  }

  [Fact]
  public async Task Repeated_precise_saves_do_not_postpone_the_full_reconciliation()
  {
    long now = 10_000;
    var raw = Notes(); var counted = new Counted(raw);
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device, localNow: () => now);
    adapter.FeedRead(); await Capture(adapter); counted.Reset();
    now += 5 * 60_000;
    tracked.WriteFile("notes/topic-0.md", Encoding.UTF8.GetBytes("after"));
    Assert.Single(await Capture(adapter)); Assert.Equal(0, counted.Walks);
    raw.WriteFile("notes/missed.md", Encoding.UTF8.GetBytes("missed event"));
    now += 5 * 60_000;
    Assert.Single(await Capture(adapter)); Assert.Equal(1, counted.Walks); Assert.Equal(42, counted.Examined);
    output.WriteLine($"Reconciliation at 10 minutes: full walks={counted.Walks}; enumerated files={counted.Examined}; missed file exported=1");
  }

  [Fact]
  public async Task A_change_during_a_precise_read_is_not_lost_and_an_uncommitted_capture_is_retried()
  {
    var raw = Notes(); var counted = new Counted(raw);
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device);
    adapter.FeedRead(); await Capture(adapter); counted.Reset();
    tracked.WriteFile("notes/topic-0.md", Encoding.UTF8.GetBytes("after"));
    var uncommitted = await adapter.CaptureAsync(() => 1_000, default);
    Assert.Single(uncommitted.Operations);
    counted.DuringInspect = () => tracked.WriteFile("notes/topic-40.md", Encoding.UTF8.GetBytes("concurrent"));
    Assert.Single(await Capture(adapter));
    counted.DuringInspect = null;
    Assert.Single(await Capture(adapter)); Assert.Equal(1, counted.Walks);
    Assert.Empty(await Capture(adapter));
    Assert.Equal("concurrent", Encoding.UTF8.GetString(raw.ReadFile("notes/topic-40.md")!));
  }

  [Fact]
  public async Task Removing_a_known_file_still_takes_full_looks_and_keeps_the_other_files()
  {
    long now = 10_000;
    var raw = Notes(); var counted = new Counted(raw);
    using var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device, localNow: () => now);
    adapter.FeedRead(); await Capture(adapter); counted.Reset();
    tracked.RemoveFile("notes/topic-0.md", CloudMemoryFormat.Hash(Encoding.UTF8.GetBytes("before")));
    Assert.Empty(await Capture(adapter)); Assert.Empty(await adapter.NotHereAsync());
    now += 4_000;
    Assert.Empty(await Capture(adapter)); Assert.Single(await adapter.NotHereAsync());
    Assert.Equal(2, counted.Walks); Assert.Equal(80, counted.Examined); Assert.Equal(40, raw.ListFiles().Count);
  }

  [Fact]
  public async Task Real_atomic_memory_saves_and_external_edits_keep_the_watcher_precise()
  {
    var root = Path.Combine(Path.GetTempPath(), "memory-capture-" + Guid.NewGuid().ToString("N"));
    try
    {
      var disk = FileDeckMemoryStore.At(root);
      for (var i = 0; i < 41; i++) disk.WriteFile($"notes/topic-{i}.md", Encoding.UTF8.GetBytes("before"));
      var counted = new Counted(disk);
      using var tracked = new CloudMemoryAdapter.TrackedMemory(counted, root);
      using var adapter = new CloudMemoryAdapter(tracked, new Slot(), Device);
      Assert.True(tracked.CanSkip);
      adapter.FeedRead(); await Capture(adapter); counted.Reset();
      tracked.WriteFile("notes/topic-0.md", Encoding.UTF8.GetBytes("after"));
      await SettleWatch(tracked);
      Assert.Single(await Capture(adapter));
      output.WriteLine($"Atomic disk save after watcher delivery: full walks={counted.Walks}; enumerated files={counted.Examined}; direct inspections={counted.Inspections}; byte reads={counted.Reads}");
      Assert.Equal(0, counted.Walks); Assert.Equal(1, counted.Inspections); Assert.Equal(1, counted.Reads);
      counted.Reset();
      var before = tracked.ChangeMark;
      File.WriteAllText(Path.Combine(disk.FilesFolder, "notes", "topic-40.md"), "outside edit");
      await WaitForWatch(tracked, before); await SettleWatch(tracked);
      Assert.Single(await Capture(adapter)); Assert.Equal(0, counted.Walks); Assert.Equal(1, counted.Inspections);
      // Directory creation and rename remain unknown changes, even though a
      // folder timestamp notification during an ordinary save is redundant.
      counted.Reset(); before = tracked.ChangeMark;
      Directory.CreateDirectory(Path.Combine(disk.FilesFolder, "new-folder"));
      await WaitForWatch(tracked, before); await SettleWatch(tracked);
      Assert.Empty(await Capture(adapter)); Assert.Equal(1, counted.Walks);
      counted.Reset(); before = tracked.ChangeMark;
      Directory.Move(Path.Combine(disk.FilesFolder, "new-folder"), Path.Combine(disk.FilesFolder, "renamed-folder"));
      await WaitForWatch(tracked, before); await SettleWatch(tracked);
      Assert.Empty(await Capture(adapter)); Assert.Equal(1, counted.Walks);
      // A directory disappearing cannot be mistaken for an absent temporary file.
      counted.Reset(); before = tracked.ChangeMark;
      Directory.Delete(Path.Combine(disk.FilesFolder, "notes"), recursive: true);
      await WaitForWatch(tracked, before); await SettleWatch(tracked);
      Assert.Empty(await Capture(adapter)); Assert.Equal(1, counted.Walks);
    }
    finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
  }

  private static async Task WaitForWatch(CloudMemoryAdapter.TrackedMemory tracked, long before)
  {
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    while (tracked.ChangeMark == before) await Task.Delay(10, timeout.Token);
  }
  private static async Task SettleWatch(CloudMemoryAdapter.TrackedMemory tracked)
  {
    using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
    long before;
    do { before = tracked.ChangeMark; await Task.Delay(150, timeout.Token); } while (before != tracked.ChangeMark);
  }
}
