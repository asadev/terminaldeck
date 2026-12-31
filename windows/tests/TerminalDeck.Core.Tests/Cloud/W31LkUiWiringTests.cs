using System.Runtime.CompilerServices;

namespace TerminalDeck.Core.Tests.Cloud;

// Source-only WinUI wiring checks supplement the behavioural Core/Shell fixtures; they do not claim a native render.
public sealed class W31LkUiWiringTests
{
  private static string Source(string relative, [CallerFilePath] string file = "")
  {
    var root = new DirectoryInfo(Path.GetDirectoryName(file)!);
    while (root.Name != "windows") root = root.Parent ?? throw new InvalidOperationException("Windows source is missing.");
    return File.ReadAllText(Path.Combine(root.FullName, relative));
  }

  [Fact]
  public void C1_applies_the_actual_result_before_starting_a_complete_read()
  {
    var page = Source("src/TerminalDeck.App/Views/Settings/YourCloudPage.cs");
    var action = page[page.IndexOf("private async Task RunAsync", StringComparison.Ordinal)..];
    Assert.Contains("YourCloudRules.ApplyResult(current, result)", action);
    Assert.True(action.IndexOf("YourCloudRules.ApplyResult", StringComparison.Ordinal) < action.IndexOf("await ReadAsync()", StringComparison.Ordinal));
  }

  [Fact]
  public void C2_opens_the_existing_chat_page_and_reads_both_saved_and_open_conversations()
  {
    Assert.Contains("item.Conversation", Source("src/TerminalDeck.App/Views/Settings/YourCloudPage.cs"));
    Assert.Contains("row => OpenCloudChat", Source("src/TerminalDeck.App/Views/Windows/ShellSidebar.cs"));
    Assert.Contains("earlier: true", Source("src/TerminalDeck.App/Integration/AppRuntime.CloudChats.cs"));
    Assert.Contains("CloudChats.ConversationChangedAt", Source("src/TerminalDeck.Core/Cloud/CloudChatsDriver.cs"));
  }

  [Fact]
  public void C4_leaving_clears_the_snapshot_reader_and_opened_pane()
  {
    var page = Source("src/TerminalDeck.App/Views/Settings/YourCloudPage.cs");
    var unload = page[page.IndexOf("Unloaded +=", StringComparison.Ordinal)..page.IndexOf("Visit(placeKey, []);", StringComparison.Ordinal)];
    Assert.Contains("reader?.Release()", unload); Assert.Contains("snapshot = null", unload); Assert.Contains("ClosePane()", unload);
    Assert.Contains("list.Items.Clear()", unload); Assert.Contains("listArea.Children.Remove(child)", unload);
    var reader = Source("src/TerminalDeck.App/Views/Settings/YourCloudPageRead.cs");
    Assert.DoesNotContain("CloudContentsSnapshot? Preview;", reader);
  }

  [Fact]
  public void T1_the_chat_header_uses_the_same_name_rule_and_respects_explicit_names()
  {
    Assert.Contains("SessionDisplayNames.For(Model.Snapshot.Definition.Title, Model.Snapshot.HasCustomTitle)", Source("src/TerminalDeck.App/Views/Chat/ChatPage.cs"));
    Assert.Contains("t.CustomTitle", Source("src/TerminalDeck.App/Views/ShellWindow.xaml.cs"));
    var remote = Source("src/TerminalDeck.App/Views/Computers/RemoteSessionHeader.cs");
    Assert.Contains("SessionDisplayNames.For(known", remote); Assert.Contains("known == explicitTitle", remote);
  }

  [Fact]
  public void T2_the_count_and_its_list_share_one_membership_and_projects_stay_while_running()
  {
    var sidebar = Source("src/TerminalDeck.App/Views/Windows/ShellSidebar.cs");
    Assert.Contains("ProjectRunningCount(string id) => ProjectRunningSessions(id).Length", sidebar);
    Assert.Contains("foreach (var session in ProjectRunningSessions(projectId))", sidebar);
    Assert.Contains("SidebarHistory.KeepsProject(p.IsOpen, counts[p.Id])", Source("src/TerminalDeck.App/Views/Windows/ShellWindows.cs"));
    var start = sidebar.IndexOf("private TerminalDeck.Core.Projects.ProjectSession[] ProjectRunningSessions", StringComparison.Ordinal);
    var end = sidebar.IndexOf("private void InitializeSidebarSessionDrag", start, StringComparison.Ordinal);
    Assert.DoesNotContain("SessionPins", sidebar[start..end]);
  }

  [Fact]
  public void T4_Shell_has_no_heading_and_the_account_menu_uses_folded_choices()
  {
    Assert.Contains("if (NewSessionPresets.UsesAccount(provider)) menu.Items.Add", Source("src/TerminalDeck.App/Views/Agents/NewSessionPage.cs"));
    var wiring = Source("src/TerminalDeck.App/Views/Windows/ShellWindow.NewSession.cs");
    Assert.Contains("provider => NewSessionAccountRows(provider).Rows", wiring);
    Assert.Contains("CanonicalAccount = CanonicalNewSessionAccount", wiring);
  }
}
