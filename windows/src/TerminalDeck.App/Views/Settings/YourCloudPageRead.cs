using System.Runtime.CompilerServices;
using TerminalDeck.Core.Cloud;

namespace TerminalDeck.App.Views.Settings;

/// The page's worker read and read-only last view. The contents owner supplies the account identity and folder.
internal sealed class YourCloudPageRead
{
  private sealed class Remembered
  {
    internal readonly object Gate = new();
    internal readonly SemaphoreSlim Saves = new(1, 1);
    internal long Turn;
  }

  private static readonly ConditionalWeakTable<CloudContents, Remembered> LastPages = new();
  private readonly CloudContents contents;
  private readonly Func<CancellationToken, Task<CloudContentsSnapshot>> read;
  private readonly Remembered remembered;
  private CloudContentsSnapshot? preview;
  private int generation;

  internal YourCloudPageRead(CloudContents contents, Func<CancellationToken, Task<CloudContentsSnapshot>>? read = null)
  {
    this.contents = contents;
    this.read = read ?? contents.ReadAsync;
    remembered = LastPages.GetValue(contents, static _ => new());
  }

  /// A preview carries no Bin or action authority. A new live read has to establish those again.
  internal CloudContentsSnapshot? LastKnown
  {
    get
    {
      lock (remembered.Gate)
      {
        if (!contents.HasAccess) preview = null;
        return preview;
      }
    }
  }

  internal void Invalidate() => Interlocked.Increment(ref generation);
  internal void Release()
  {
    Invalidate();
    lock (remembered.Gate) preview = null;
    contents.ReleasePageDetails();
  }
  internal async Task<CloudContentsSnapshot?> LoadPreviewAsync(CancellationToken cancel = default)
  {
    var turn = Volatile.Read(ref generation);
    if (LastKnown is { } known) return known;
    var loaded = await contents.LoadPreviewAsync(cancel).ConfigureAwait(false);
    if (cancel.IsCancellationRequested || turn != Volatile.Read(ref generation) || !contents.HasAccess) return null;
    lock (remembered.Gate)
    {
      if (cancel.IsCancellationRequested || turn != Volatile.Read(ref generation) || !contents.HasAccess) return null;
      preview ??= loaded;
    }
    return LastKnown;
  }

  internal async Task<CloudContentsSnapshot?> RefreshAsync(CancellationToken cancel = default)
  {
    var ownTurn = Interlocked.Increment(ref generation);
    if (!contents.HasAccess) return null;
    long sharedTurn;
    lock (remembered.Gate) sharedTurn = ++remembered.Turn;

    // Some providers return completed Tasks after doing synchronous disk work. Move the entire call, including
    // those synchronous prefixes and the defensive copy, away from the dispatcher.
    var made = await Task.Run(async () => Freeze(await read(cancel).ConfigureAwait(false)), cancel).ConfigureAwait(false);
    if (cancel.IsCancellationRequested || ownTurn != Volatile.Read(ref generation)) return null;
    if (!contents.HasAccess)
    {
      lock (remembered.Gate) preview = null;
      return null;
    }
    var kept = made with
    {
      Places = Array.AsReadOnly(made.Places.Select(p => p with { CanBinCloud = false, CanBinEverywhere = false }).ToArray()),
      Rows = Array.AsReadOnly(made.Rows.Select(r => r with { CanOpen = false }).ToArray()),
      BinCount = 0
    };
    lock (remembered.Gate)
    {
      if (sharedTurn != remembered.Turn || ownTurn != Volatile.Read(ref generation)) return null;
      preview = kept;
    }
    await remembered.Saves.WaitAsync(cancel).ConfigureAwait(false);
    try
    {
      lock (remembered.Gate) if (sharedTurn != remembered.Turn || ownTurn != Volatile.Read(ref generation)) return null;
      await contents.SavePreviewAsync(kept, cancel).ConfigureAwait(false);
    }
    finally { remembered.Saves.Release(); }
    if (cancel.IsCancellationRequested || ownTurn != Volatile.Read(ref generation) || !contents.HasAccess) return null;
    return made;
  }

  /// Providers own their mutable lists. The UI gets detached, read-only collections, including each row's folders.
  private static CloudContentsSnapshot Freeze(CloudContentsSnapshot source) => new(
    Array.AsReadOnly(source.Places.ToArray()),
    Array.AsReadOnly(source.Rows.Select(r => r with { Folder = Array.AsReadOnly(r.Folder.ToArray()) }).ToArray()),
    source.BinCount);
}
