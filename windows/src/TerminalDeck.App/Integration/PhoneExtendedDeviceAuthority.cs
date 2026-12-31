using TerminalDeck.Core.Hoot;
using TerminalDeck.Core.Remote;

namespace TerminalDeck.App.Integration;

// The same live-device decision serves downloads, notifications and retirement.
internal static class PhoneExtendedDeviceAuthority
{
  private static ApprovedDevice? Current(DeviceTrust trust, string id) => trust.CurrentDevice(id);

  public static bool ArtifactAllowed(DeviceTrust trust, string id, Func<ApprovedDevice, bool> sharedFolder) =>
    Current(trust, id) is { } device && device.Access != PhoneAccess.Hoot &&
    (device.Access == PhoneAccess.Full || sharedFolder(device));

  public static bool MayHear(DeviceTrust trust, string id, PhonePushNotice notice,
    Func<ApprovedDevice, bool> hootAllowed, Func<ApprovedDevice, bool> sessionVisible)
  {
    var device = Current(trust, id); if (device is null) return false;
    return notice.Kind == "hoot" ? hootAllowed(device) : device.Access != PhoneAccess.Hoot && sessionVisible(device);
  }

  public static bool Retired(DeviceTrust trust, string id) => Current(trust, id) is null;

  public static bool ShouldStopHoot(DeviceTrust trust, HootState state, Func<ApprovedDevice, HootState, bool> hootAllowed)
  {
    var active = state.Active;
    return active?.Source.DeviceId is { } id && (Current(trust, id) is not { } device ||
      device.Access == PhoneAccess.Look || !active.Source.Restricted && device.Access != PhoneAccess.Full || !hootAllowed(device, state));
  }
}
