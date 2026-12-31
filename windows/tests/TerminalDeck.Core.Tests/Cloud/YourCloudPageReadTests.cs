using TerminalDeck.App.Views.Settings;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

// W31-PC 50/73: real page-reader behavior without WinUI, disk, an account or a service.
public sealed class YourCloudPageReadTests
{
  private static CloudContents Contents() => new(() => false,
    () => new(CloudDeleteBy.Person, "test-device", "Test PC", null, null, 1, "test-action"));

  private static CloudContentsSnapshot Page(string name = "Note", int binCount = 3) => new(
    [new(CloudContentsKind.Memory, "Memory", 1, true, true)],
    [new("note", CloudContentsKind.Memory, name, ["Project"], 12, "Test PC", 34, CloudItemState.InSync)], binCount);

  private static TaskCompletionSource<T> Completion<T>() => new(TaskCreationOptions.RunContinuationsAsynchronously);

  [Fact]
  public async Task Leaving_releases_the_page_preview_and_a_late_read_cannot_refill_it()
  {
    var contents = Contents();
    var release = Completion<CloudContentsSnapshot>(); var entered = Completion<bool>(); var later = false;
    var reader = new YourCloudPageRead(contents, _ =>
    {
      if (!later) return Task.FromResult(Page("Kept"));
      entered.SetResult(true); return release.Task;
    });
    await reader.RefreshAsync(); Assert.NotNull(reader.LastKnown); later = true;
    var pending = reader.RefreshAsync(); await entered.Task.WaitAsync(TimeSpan.FromSeconds(10));
    reader.Release(); Assert.Null(reader.LastKnown);
    release.SetResult(Page("Late")); Assert.Null(await pending); Assert.Null(reader.LastKnown);
    Assert.Null(new YourCloudPageRead(contents).LastKnown);
  }

  [Fact]
  public async Task TheEntireSynchronousReadRunsAwayFromTheCallingThread()
  {
    var done = Completion<(int Caller, int Read, CloudContentsSnapshot? Snapshot)>();
    var thread = new Thread(() =>
    {
      try
      {
        var caller = Environment.CurrentManagedThreadId;
        var readThread = caller;
        var reader = new YourCloudPageRead(Contents(), _ =>
        {
          readThread = Environment.CurrentManagedThreadId;
          return Task.FromResult(Page());
        });
        var result = reader.RefreshAsync().GetAwaiter().GetResult();
        done.SetResult((caller, readThread, result));
      }
      catch (Exception error) { done.SetException(error); }
    }) { IsBackground = true };
    thread.Start();
    var result = await done.Task.WaitAsync(TimeSpan.FromSeconds(10));
    Assert.NotEqual(result.Caller, result.Read);
    Assert.Equal("Note", Assert.Single(result.Snapshot!.Rows).Name);
  }

  [Fact]
  public async Task ACompletedViewOwnsReadOnlyCopiesWithoutChangingAnyKindOrRow()
  {
    var folders = new List<string> { "Project" };
    var rows = Enum.GetValues<CloudContentsKind>().Select(kind =>
      new CloudContentsRow(kind.ToString(), kind, "Name", folders, 12, "Test PC", 34, CloudItemState.OnlyOnThisPc, "Detail", true, kind == CloudContentsKind.Passwords)).ToList();
    var places = rows.Select(r => new CloudContentsPlace(r.Kind, r.Kind.ToString(), 1, true, true)).ToList();
    var expectedRows = rows.ToArray();
    var expectedPlaces = places.ToArray();
    var reader = new YourCloudPageRead(Contents(), _ => Task.FromResult(new CloudContentsSnapshot(places, rows, 7)));
    var shown = await reader.RefreshAsync();
    Assert.NotNull(shown);
    Assert.Equal(expectedPlaces, shown.Places);
    for (var index = 0; index < expectedRows.Length; index++)
    {
      Assert.Equal(expectedRows[index] with { Folder = shown.Rows[index].Folder }, shown.Rows[index]);
      Assert.Equal(folders, shown.Rows[index].Folder);
    }
    Assert.Equal(7, shown.BinCount);
    folders[0] = "Changed"; rows.Clear(); places.Clear();
    Assert.Equal(Enum.GetValues<CloudContentsKind>().Length, shown.Rows.Count);
    Assert.All(shown.Rows, row => Assert.Equal(["Project"], row.Folder));
    Assert.Throws<NotSupportedException>(() => ((IList<CloudContentsRow>)shown.Rows).Clear());
    Assert.Throws<NotSupportedException>(() => ((IList<string>)shown.Rows[0].Folder)[0] = "Changed again");
  }

  [Fact]
  public async Task APreviewBelongsOnlyToItsPageAndCarriesNoActionAuthority()
  {
    var contents = Contents();
    var first = new YourCloudPageRead(contents, _ => Task.FromResult(Page()));
    Assert.Null(first.LastKnown);
    await first.RefreshAsync();
    var reopened = new YourCloudPageRead(contents);
    Assert.Null(reopened.LastKnown);
    var last = first.LastKnown;
    Assert.NotNull(last);
    Assert.Equal("Note", Assert.Single(last.Rows).Name);
    Assert.False(last.Rows[0].CanOpen);
    Assert.All(last.Places, p => { Assert.False(p.CanBinCloud); Assert.False(p.CanBinEverywhere); });
    Assert.Equal(0, last.BinCount);
    Assert.Null(new YourCloudPageRead(Contents()).LastKnown);
  }

  [Fact]
  public async Task AFailedRefreshKeepsTheLastCompletedView()
  {
    var contents = Contents();
    var fail = false;
    var failing = new YourCloudPageRead(contents, _ => fail ? throw new IOException("test failure") : Task.FromResult(Page("Kept")));
    await failing.RefreshAsync(); fail = true;
    await Assert.ThrowsAsync<IOException>(() => failing.RefreshAsync());
    Assert.Equal("Kept", Assert.Single(failing.LastKnown!.Rows).Name);
  }

  [Fact]
  public async Task AReadFinishedAfterThePageLeavesCannotReplaceItsLastView()
  {
    var contents = Contents();
    var entered = Completion<bool>();
    var release = Completion<CloudContentsSnapshot>();
    var reader = new YourCloudPageRead(contents, _ => { entered.SetResult(true); return release.Task; });
    var pending = reader.RefreshAsync();
    await entered.Task.WaitAsync(TimeSpan.FromSeconds(10));
    reader.Invalidate(); release.SetResult(Page("Too late"));
    Assert.Null(await pending);
    Assert.Null(reader.LastKnown);
  }

  [Fact]
  public async Task OnlyTheNewestReadForThisContentsInstanceCanPublish()
  {
    var contents = Contents();
    var entered = Completion<bool>();
    var release = Completion<CloudContentsSnapshot>();
    var old = new YourCloudPageRead(contents, _ => { entered.SetResult(true); return release.Task; });
    var pending = old.RefreshAsync();
    await entered.Task.WaitAsync(TimeSpan.FromSeconds(10));
    var newer = new YourCloudPageRead(contents, _ => Task.FromResult(Page("Newer")));
    Assert.NotNull(await newer.RefreshAsync());
    release.SetResult(Page("Older"));
    Assert.Null(await pending);
    Assert.Equal("Newer", Assert.Single(newer.LastKnown!.Rows).Name);
  }

  [Fact]
  public async Task CancellationCannotSaveAnUncooperativeProvidersLateAnswer()
  {
    var entered = Completion<bool>();
    var release = Completion<CloudContentsSnapshot>();
    var reader = new YourCloudPageRead(Contents(), _ => { entered.SetResult(true); return release.Task; });
    using var cancel = new CancellationTokenSource();
    var pending = reader.RefreshAsync(cancel.Token);
    await entered.Task.WaitAsync(TimeSpan.FromSeconds(10));
    cancel.Cancel(); release.SetResult(Page());
    Assert.Null(await pending);
    Assert.Null(reader.LastKnown);
  }

  [Fact]
  public async Task AccessLostDuringTheReadPreventsBothPublishAndCachedView()
  {
    var contents = Contents();
    var allowed = true;
    contents.AccessAllowed = () => allowed;
    await new YourCloudPageRead(contents, _ => Task.FromResult(Page("Kept"))).RefreshAsync();
    var entered = Completion<bool>();
    var release = Completion<CloudContentsSnapshot>();
    var reader = new YourCloudPageRead(contents, _ => { entered.SetResult(true); return release.Task; });
    var pending = reader.RefreshAsync();
    await entered.Task.WaitAsync(TimeSpan.FromSeconds(10));
    allowed = false; release.SetResult(Page("Denied"));
    Assert.Null(await pending);
    Assert.Null(reader.LastKnown);
    allowed = true;
    Assert.Null(reader.LastKnown);
  }

  [Fact]
  public async Task AccessDeniedAtTheStartDoesNotReadAnything()
  {
    var contents = Contents(); contents.AccessAllowed = () => false;
    var reads = 0;
    var reader = new YourCloudPageRead(contents, _ => { reads++; return Task.FromResult(Page()); });
    Assert.Null(await reader.RefreshAsync());
    Assert.Equal(0, reads);
  }
}
