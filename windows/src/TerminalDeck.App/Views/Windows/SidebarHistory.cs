using TerminalDeck.App.ViewModels;
namespace TerminalDeck.App.Shell;

public static class SidebarHistory
{
  public static TerminalDeck.Core.Projects.ProjectSession[] Running(IEnumerable<TerminalDeck.Core.Projects.ProjectSession> candidates,
    IReadOnlySet<string> open, Func<string, bool> visible) => candidates.Where(s => open.Contains(s.Id) && visible(s.Id)).DistinctBy(s => s.Id).ToArray();
  public static bool KeepsProject(bool listed, int running) => listed || running > 0;

  public static bool IsHistory(SessionDraft row, IReadOnlySet<string> completedJobs) => row.State is "ended" or "exited"
    || row.Presentation == SessionPresentation.Chat && row.State is "chat" or "ready" && completedJobs.Contains(row.Id);
}
