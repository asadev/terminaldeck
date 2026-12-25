using System.Text.Json;

namespace TerminalDeck.Core.Computers;

/// What an error frame from another computer means for a connection that is already welcomed (the Mac's rule).
public static class ComputerRefusal
{
  /// After the welcome "unauthorized" is always about one message, also without a `rid`: a computer that gave this PC
  /// Work or Look only answers that way to each kind it does not permit, and a free account's computer to a paid kind.
  /// Only "unauthenticated" (the hello itself no longer counts) ends the connection. A computer that removed this PC
  /// closes the connection itself.
  public static bool EndsConnection(JsonElement frame) =>
    RemoteSessionReading.Text(frame, "t") == "error" && RemoteSessionReading.Text(frame, "code") == "unauthenticated"
    && RemoteSessionReading.Field(frame, "rid").ValueKind == JsonValueKind.Undefined;
}
