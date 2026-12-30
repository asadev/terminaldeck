using System.Text;

namespace TerminalDeck.Core.Sessions;

// Replay control strings belong to terminals, never to text readers or search.
public static class TerminalReplayText
{
  public static string WithoutControlStrings(string text)
  {
    StringBuilder? clean = null; var from = 0;
    for (var at = 0; at + 1 < text.Length; at++)
    {
      if (text[at] != '\u001b' || text[at + 1] is not ('P' or ']' or '^' or '_' or 'X')) continue;
      clean ??= new(); clean.Append(text, from, at - from);
      var end = TerminalSheet.Sequence(text, at);
      from = end < 0 ? text.Length : end; at = from - 1;
    }
    return clean is null ? text : clean.Append(text, from, text.Length - from).ToString();
  }

  // Follows discarded bytes across PTY chunks. If a limit lands inside a control
  // string, discard through its end, even when that end arrives in a later chunk.
  internal sealed class Boundary
  {
    private bool escape, stringEscape;
    private char kind;
    public bool Pending => kind != '\0' || escape;
    public void Feed(ReadOnlySpan<char> text)
    {
      foreach (var c in text)
      {
        if (kind != '\0')
        {
          if (c == '\u0007' || stringEscape && c == '\\') { kind = '\0'; stringEscape = false; }
          else stringEscape = c == '\u001b';
        }
        else if (escape)
        {
          escape = c == '\u001b';
          if (c is 'P' or ']' or '^' or '_' or 'X') kind = c;
        }
        else escape = c == '\u001b';
      }
    }
  }
}
