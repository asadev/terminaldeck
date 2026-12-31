using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using TerminalDeck.App.Views.Chat;
using TerminalDeck.Core.Chats;

namespace TerminalDeck.W12.Chat.Proof;

// The page's own private parts, read and pressed from outside the app. Nothing here ships.
internal static class ChatPageProof
{
  extension(ChatPage page)
  {
    public ContentDialog? ProofDialog => Dialog(page);
    public void ProofSearch(string text) { OpenSearch(page); SearchBox(page).Text = text; }
    public object ProofSearchState => new { count = Matches(page).Count, selectedMatch = Selected(page), findNavigationPending = Pending(page), Scroll(page).VerticalOffset, Scroll(page).ScrollableHeight, Scroll(page).ViewportHeight, targetY = Elements(page).TryGetValue("user:old", out var target) ? target.TransformToVisual(Scroll(page)).TransformPoint(new Windows.Foundation.Point(0, 0)).Y : double.NaN };
    public int ProofMatchCount => Matches(page).Count;
    public bool ProofOldMessageVisible
    {
      get
      {
        if (!Elements(page).TryGetValue("user:old", out var target)) return false;
        var box = target.TransformToVisual(Scroll(page)).TransformBounds(new(0, 0, target.ActualWidth, target.ActualHeight));
        return box.Bottom > 0 && box.Top < Scroll(page).ViewportHeight;
      }
    }
    public Task ProofSideQuestion() => ShowSideQuestion(page);
    public Task ProofInspector() => ShowInspector(page);
    public Task ProofHistory() => ShowHistory(page);
    public Task ProofChanges() => ShowChanges(page);
    public Task ProofUsage() => ShowUsage(page);
    public Task ProofEvents() => ShowEvents(page);
    public Task ProofPrompts() => ShowPromptSearch(page);
    public Task ProofRename() => ShowRename(page);
    public Task ProofEdit() => EditFullPrompt(page);
    public void ProofPermissions() => ShowPermissions(page);
    public void ProofCloseSearch() => CloseSearch(page);
    public bool ProofLateMessageVisible => Elements(page).TryGetValue("assistant:late", out var target) && target.TransformToVisual(Scroll(page)).TransformPoint(new Windows.Foundation.Point(0, 0)).Y < Scroll(page).ViewportHeight;
    public ScrollViewer ProofScroll => Scroll(page);
    public Button ProofUnread => Unread(page);
  }

  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "currentDialog")] private static extern ref ContentDialog? Dialog(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "searchBox")] private static extern ref TextBox SearchBox(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "matches")] private static extern ref IReadOnlyList<ChatMatch> Matches(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "selectedMatch")] private static extern ref int Selected(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "findNavigationPending")] private static extern ref bool Pending(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "scroll")] private static extern ref ScrollViewer Scroll(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "messageElements")] private static extern ref Dictionary<string, FrameworkElement> Elements(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "unread")] private static extern ref Button Unread(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "OpenSearch")] private static extern void OpenSearch(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "CloseSearch")] private static extern void CloseSearch(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowSideQuestionAsync")] private static extern Task ShowSideQuestion(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowInspectorAsync")] private static extern Task ShowInspector(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowHistoryAsync")] private static extern Task ShowHistory(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowChangesAsync")] private static extern Task ShowChanges(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowUsageAsync")] private static extern Task ShowUsage(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowEventsAsync")] private static extern Task ShowEvents(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowPromptSearchAsync")] private static extern Task ShowPromptSearch(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowRenameAsync")] private static extern Task ShowRename(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "EditFullPromptAsync")] private static extern Task EditFullPrompt(ChatPage page);
  [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ShowPermissions")] private static extern void ShowPermissions(ChatPage page);
}
