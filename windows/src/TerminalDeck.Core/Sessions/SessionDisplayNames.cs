namespace TerminalDeck.Core.Sessions;

public static class SessionDisplayNames
{
  /// Same legacy projection as the Mac: title first, then the recorded starter and worker. Display only.
  public static string For(string title, bool explicitlyNamed = false)
  {
    if (explicitlyNamed) return title;
    var arrow = title.IndexOf(" → ", StringComparison.Ordinal);
    if (arrow < 0) return title;
    var separator = title.IndexOf(" · ", arrow + 3, StringComparison.Ordinal);
    return separator >= 0 && separator + 3 < title.Length
      ? title[(separator + 3)..] + " · " + title[..separator] : title;
  }
}
