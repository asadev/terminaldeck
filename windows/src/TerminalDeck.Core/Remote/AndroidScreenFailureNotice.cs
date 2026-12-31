namespace TerminalDeck.Core.Remote;

/// One automatic-frame error per device outage; closing a notice is respected until recovery.
public sealed class AndroidScreenFailureNotice
{
  private readonly HashSet<string> failed = [];
  public bool Failed(string id) => failed.Add(id);
  public bool Recovered(string id) => failed.Remove(id);
}
