namespace TerminalDeck.Core.Remote;

/// The page's timers share one visibility decision. Recording belongs to the controller.
public static class AndroidScreenActivity
{
  public static bool CanWork(bool loaded, bool hostVisible, bool minimized, bool pageVisible) => loaded && hostVisible && !minimized && pageVisible;
}
