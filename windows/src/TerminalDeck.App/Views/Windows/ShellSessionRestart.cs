using TerminalDeck.App.ViewModels;
using TerminalDeck.Core.Sessions;

namespace TerminalDeck.App.Views;

public sealed partial class ShellWindow
{
  private async Task StartAgainHereAsync(SessionDraft draft)
  {
    var previous = Runtime.Sessions.FirstOrDefault(row => row.Definition.Id == draft.Id) ?? throw new InvalidOperationException("This session is no longer available.");
    if (previous.State == SessionState.Held)
    {
      if ((await Runtime.ReopenHeldSessionAsync(draft.Id)).State == SessionState.Held) throw new InvalidOperationException("This session's process is not answering yet. Its saved conversation is kept; try again.");
      SyncSessions(); return;
    }
    if (previous.State != SessionState.Exited) throw new InvalidOperationException("This session has not ended.");
    if (previous.Definition.AccountId is { } accountId)
    {
      var account = await Runtime.Accounts.RequireSignedInAsync(accountId);
      if (account.Refusal is not null) throw new InvalidOperationException(TerminalDeck.Core.Chats.ChatErrors.ForAccount(
        TerminalDeck.Core.Accounts.AccountRefusals.Line(account.Refusal.Reason) ?? "Choose another account.", account));
    }
    Runtime.PrepareTerminalLaunch(previous.Definition);
    var started = (await Runtime.Keeper.StartAgainAsync(draft.Id)).Session ?? throw new IOException("The program did not start.");
    await Runtime.RefreshSessionsAsync(); SyncSessions();
    if (sessionPanes.TryGetValue(draft.Id, out var pane)) pane.RestoreFirstMessage(started.RestartDraft);
  }
}
