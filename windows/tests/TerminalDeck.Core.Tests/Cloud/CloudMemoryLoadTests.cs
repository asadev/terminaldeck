using System.Text;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class CloudMemoryLoadTests
{
  private const string StoreA = "2b7e1516-28ae-4d2a-a6d2-abf7158809cf", StoreB = "9c1d2e3f-4a5b-4c6d-9e7f-8a9b0c1d2e3f";
  private const string DeviceA = "e3c75f30-363e-4323-a592-cf07fe14c4a6", DeviceB = "8acf76f0-cb57-4f6e-b2fb-cef16fa3697e";
  private sealed class Writes : ICloudLedgerSlot
  {
    private byte[]? bytes;
    public int Count;
    public byte[]? Read() => bytes?.ToArray();
    public void Write(byte[] value) { bytes = value.ToArray(); Count++; }
  }
  private static async Task<IReadOnlyList<CloudOperation>> Capture(CloudMemoryAdapter adapter)
  {
    var capture = await adapter.CaptureAsync(() => 1_000, default);
    capture.Commit();
    return capture.Operations;
  }

  private sealed class CountedMemory(string id) : IDeckMemoryCloudStore
  {
    internal readonly InMemoryDeckMemoryStore Raw = new(id);
    internal int Looks, RowReads;
    internal Action? DuringList;
    public string StoreId => Raw.StoreId;
    public IReadOnlyList<DeckMemoryRow> Rows(string table) { RowReads++; return Raw.Rows(table); }
    public DeckMemoryRow? Find(string table, IReadOnlyList<DeckMemoryCell> keys) => Raw.Find(table, keys);
    public DeckMemoryRow? FindWhere(string table, string column, DeckMemoryCell value) => Raw.FindWhere(table, column, value);
    public void PutRow(DeckMemoryRow row, IReadOnlyList<DeckMemoryCell>? replacing) => Raw.PutRow(row, replacing);
    public long AllocateInteger(string table) => Raw.AllocateInteger(table);
    public IReadOnlyList<DeckMemoryFileInfo> ListFiles() { Looks++; var files = Raw.ListFiles(); DuringList?.Invoke(); return files; }
    public byte[]? ReadFile(string path) => Raw.ReadFile(path);
    public void WriteFile(string path, byte[] bytes) => Raw.WriteFile(path, bytes);
    public void RemoveFile(string path, string expectedHash) => Raw.RemoveFile(path, expectedHash);
    public void Flush() => Raw.Flush();
  }

  [Fact]
  public async Task A_tracked_unchanged_owner_skips_rows_files_and_state_writes_until_changed()
  {
    long now = 10_000;
    var counted = new CountedMemory(StoreA);
    var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    var slot = new Writes();
    using var adapter = new CloudMemoryAdapter(tracked, slot, DeviceA, localNow: () => now);
    adapter.FeedRead();
    Assert.Empty(await Capture(adapter));
    var looks = counted.Looks; var rowReads = counted.RowReads; var writes = slot.Count;
    now += 10_000;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(looks, counted.Looks); Assert.Equal(rowReads, counted.RowReads); Assert.Equal(writes, slot.Count);
    tracked.WriteFile("notes/tracked.md", Encoding.UTF8.GetBytes("one"));
    Assert.Single(await Capture(adapter));
    Assert.Equal(looks + 1, counted.Looks);
    tracked.PutRow(new("settings", [DeckMemoryCell.Text("hoot"), DeckMemoryCell.Text("tidy.on"), DeckMemoryCell.Text("1"), DeckMemoryCell.Real(1)]), null);
    Assert.Single(await Capture(adapter));
    // A table-only change still exports its row, without re-walking the unchanged files.
    Assert.Equal(looks + 1, counted.Looks);
    Assert.Same(tracked, adapter.Store);
  }

  [Fact]
  public async Task An_event_during_capture_is_not_marked_as_reconciled()
  {
    var counted = new CountedMemory(StoreA); var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Writes(), DeviceA);
    adapter.FeedRead();
    counted.DuringList = tracked.Invalidate;
    Assert.Empty(await Capture(adapter));
    var looks = counted.Looks;
    counted.DuringList = null;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(looks + 1, counted.Looks);
    Assert.Empty(await Capture(adapter));
    Assert.Equal(looks + 1, counted.Looks);
  }

  [Fact]
  public async Task The_full_fallback_finds_a_missed_event_and_watcher_errors_disable_skipping()
  {
    long now = 10_000;
    var counted = new CountedMemory(StoreA); var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Writes(), DeviceA, localNow: () => now);
    adapter.FeedRead();
    await Capture(adapter);
    counted.Raw.WriteFile("notes/missed.md", Encoding.UTF8.GetBytes("missed event"));
    now += 10 * 60_000;
    Assert.Single(await Capture(adapter));
    var looks = counted.Looks;
    tracked.LostEvents();
    Assert.Empty(await Capture(adapter));
    Assert.Empty(await Capture(adapter));
    Assert.Equal(looks + 2, counted.Looks);
    Assert.False(tracked.CanSkip);
  }

  [Fact]
  public async Task Disappearances_still_take_two_full_looks_and_only_make_a_local_mark()
  {
    long now = 10_000;
    var counted = new CountedMemory(StoreA); var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    using var adapter = new CloudMemoryAdapter(tracked, new Writes(), DeviceA, localNow: () => now);
    adapter.FeedRead();
    tracked.WriteFile("notes/gone.md", Encoding.UTF8.GetBytes("gone"));
    tracked.WriteFile("notes/stays.md", Encoding.UTF8.GetBytes("stays"));
    Assert.Equal(2, (await Capture(adapter)).Count);
    now += 10_000;
    Assert.Empty(await Capture(adapter));
    tracked.RemoveFile("notes/gone.md", CloudMemoryFormat.Hash(Encoding.UTF8.GetBytes("gone")));
    Assert.Empty(await Capture(adapter));
    Assert.Empty(await adapter.NotHereAsync());
    var looks = counted.Looks;
    now += 1_000;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(looks + 1, counted.Looks);
    Assert.Empty(await adapter.NotHereAsync());
    now += 3_000;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(CloudLocalMark.NotOnThisPc, Assert.Single(await adapter.NotHereAsync()).Mark);
  }

  [Fact]
  public async Task An_owner_without_a_change_mark_keeps_the_original_full_walk()
  {
    var counted = new CountedMemory(StoreA);
    using var adapter = new CloudMemoryAdapter(counted, new Writes(), DeviceA);
    adapter.FeedRead();
    await Capture(adapter); await Capture(adapter);
    Assert.Equal(2, counted.Looks);
  }

  [Fact]
  public void Disposing_the_adapter_stops_its_tracker_without_changing_memory()
  {
    var counted = new CountedMemory(StoreA); var tracked = new CloudMemoryAdapter.TrackedMemory(counted);
    tracked.WriteFile("notes/kept.md", Encoding.UTF8.GetBytes("kept"));
    var adapter = new CloudMemoryAdapter(tracked, new Writes(), DeviceA);
    adapter.Dispose(); adapter.Dispose();
    Assert.False(tracked.CanSkip);
    Assert.Equal("kept", Encoding.UTF8.GetString(tracked.ReadFile("notes/kept.md")!));
  }

  [Fact]
  public async Task The_recursive_watch_invalidates_direct_file_edits_and_is_released()
  {
    var root = Path.Combine(Path.GetTempPath(), "td-memory-watch-" + Guid.NewGuid().ToString("N"));
    CloudMemoryAdapter.TrackedMemory? tracked = null;
    try
    {
      Directory.CreateDirectory(Path.Combine(root, "nested"));
      tracked = new(new CountedMemory(StoreA), root);
      Assert.True(tracked.CanSkip);
      var before = tracked.ChangeMark;
      File.WriteAllText(Path.Combine(root, "nested", "changed.txt"), "fixture");
      var wait = System.Diagnostics.Stopwatch.StartNew();
      while (tracked.ChangeMark == before && wait.Elapsed < TimeSpan.FromSeconds(5)) await Task.Delay(10);
      Assert.True(tracked.ChangeMark > before, "A direct edit did not invalidate the recursive memory watch.");
      tracked.Dispose();
      Assert.False(tracked.CanSkip);
    }
    finally
    {
      tracked?.Dispose();
      if (Directory.Exists(root)) Directory.Delete(root, recursive: true);
    }
  }

  [Fact]
  public void An_unwatchable_root_falls_back_to_full_captures()
  {
    var missing = Path.Combine(Path.GetTempPath(), "td-memory-no-watch-" + Guid.NewGuid().ToString("N"));
    using var tracked = new CloudMemoryAdapter.TrackedMemory(new CountedMemory(StoreA), missing);
    Assert.False(tracked.CanSkip);
  }

  [Fact]
  public async Task An_idle_capture_keeps_the_last_look_without_writing_the_state_again()
  {
    long now = 10_000;
    var memory = new InMemoryDeckMemoryStore(StoreA); var state = new Writes();
    var adapter = new CloudMemoryAdapter(memory, state, DeviceA, localNow: () => now);
    adapter.FeedRead();
    var writes = state.Count;
    Assert.Empty(await Capture(adapter));
    now += 10_000;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(writes, state.Count);
    memory.WriteFile("notes/load.md", Encoding.UTF8.GetBytes("one"));
    Assert.Single(await Capture(adapter));
    Assert.Equal(writes + 1, state.Count);
    now += 10_000;
    Assert.Empty(await Capture(adapter));
    Assert.Equal(writes + 1, state.Count);
    memory.WriteFile("notes/load.md", Encoding.UTF8.GetBytes("two"));
    Assert.Single(await Capture(adapter));
    Assert.Equal(writes + 2, state.Count);
  }

  [Fact]
  public async Task The_waiting_index_is_cheap_and_updates_when_a_project_places_its_file()
  {
    var source = new InMemoryDeckMemoryStore(StoreA);
    source.WriteFile("projects/project/topics/one.md", Encoding.UTF8.GetBytes("held"));
    var sender = new CloudMemoryAdapter(source, new Writes(), DeviceA);
    sender.FeedRead();
    var operations = await Capture(sender);
    Assert.Single(operations);
    var target = new InMemoryDeckMemoryStore(StoreB); var saved = new Writes(); var matched = false;
    var receiver = new CloudMemoryAdapter(target, saved, DeviceB, projects: (_, _) => matched ? "local" : null);
    foreach (var operation in operations) await receiver.ApplyAsync(operation, new(DeviceA, 1, null, false), default);
    await receiver.SettleAsync(default);
    Assert.Equal(1, receiver.WaitingCount);
    var before = GC.GetAllocatedBytesForCurrentThread(); var counted = 0;
    for (var i = 0; i < 1_000; i++) counted += receiver.WaitingCount;
    var allocated = GC.GetAllocatedBytesForCurrentThread() - before;
    Assert.Equal(1_000, counted);
    Assert.True(allocated < 4_096, $"Waiting counts allocated {allocated} bytes.");
    matched = true;
    receiver.RetryProjects();
    Assert.Equal(0, receiver.WaitingCount);
    Assert.Equal("held", Encoding.UTF8.GetString(target.ReadFile("projects/local/topics/one.md")!));
    Assert.Equal(0, new CloudMemoryAdapter(target, saved, DeviceB).WaitingCount);
  }
}
