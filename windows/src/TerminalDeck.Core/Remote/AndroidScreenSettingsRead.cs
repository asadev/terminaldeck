namespace TerminalDeck.Core.Remote;

/// A settings read owned by one inspector selection. The page supplies its existing tick;
/// this class never starts a timer and never substitutes a value Android has not returned.
public sealed class AndroidScreenSettingsRead
{
  private int reading;
  public AndroidScreenSettings? Value { get; private set; }
  public bool Pending => Value is not { Appearance: not null, TextSize: not null };

  public async Task<bool> RefreshAsync(Func<CancellationToken, ValueTask<AndroidScreenSettings>> read, CancellationToken ct)
  {
    if (!Pending || Interlocked.CompareExchange(ref reading, 1, 0) != 0) return false;
    try {
      var value = await read(ct);
      ct.ThrowIfCancellationRequested();
      var changed = value != Value;
      Value = value;
      return changed;
    }
    finally { Volatile.Write(ref reading, 0); }
  }
}
