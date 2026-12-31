using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Integration;

// Kept independent of WinUI so the authority decision runs in portable tests.
internal static class PhoneHostDeviceAuthority
{
  public static ApprovedDevice Attachment(DeviceTrust trust, ApprovedDevice captured)
  {
    var current = trust.RequireSameAuthority(captured);
    if (current.Access is not (PhoneAccess.Full or PhoneAccess.Work or PhoneAccess.Hoot))
      throw new PhoneRefusal("unauthorized", "This phone no longer has permission to send attachments.");
    return current;
  }

  public static ApprovedDevice Annotation(DeviceTrust trust, ApprovedDevice captured)
  {
    var current = trust.RequireSameAuthority(captured);
    if (current.Access is not (PhoneAccess.Full or PhoneAccess.Work))
      throw new PhoneRefusal("unauthorized", "This phone no longer has permission to send an annotation.");
    return current;
  }
}
