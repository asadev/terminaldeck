using TerminalDeck.Core.Accounts;
using TerminalDeck.Core.Chats;

namespace TerminalDeck.Core.Sessions;

public static class SessionRunning
{
  /// Open sessions, not busy AI turns. Retained ended/refused chats contribute zero.
  public static IReadOnlySet<string> Ids(IEnumerable<SessionRecord> terminals, IEnumerable<ChatRecord> chats)
  {
    var localChats = chats.DistinctBy(c => c.Definition.Id).ToArray();
    var chatIds = localChats.Select(c => c.Definition.Id).ToHashSet(StringComparer.Ordinal);
    return terminals.DistinctBy(s => s.Definition.Id).Where(s => !chatIds.Contains(s.Definition.Id)
        && s.ExitCode is null && s.State is SessionState.Starting or SessionState.Running).Select(s => s.Definition.Id)
      .Concat(localChats.Where(c => !c.Ended && (c.Problem is null || AccountRefusals.Reason(c.Problem) is null)).Select(c => c.Definition.Id))
      .ToHashSet(StringComparer.Ordinal);
  }
}
