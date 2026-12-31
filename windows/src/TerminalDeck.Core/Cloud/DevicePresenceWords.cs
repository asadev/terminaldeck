using System.Globalization;

namespace TerminalDeck.Core.Cloud;

/// The shared second line for every kind of account device.
public static class DevicePresenceWords
{
  public static string For(CloudDeviceRow device, DateTimeOffset now, TimeZoneInfo timeZone, bool connected = false)
  {
    if (device.ThisDevice) return "This PC";
    if (device.Trust is { CanBeTrusted: true }) return "Waiting for you";
    if (connected) return "On";
    if (device.LastSeen is not { } seen || seen <= DateTimeOffset.UnixEpoch) return "Off";
    var age = now - seen;
    if (age < TimeSpan.FromMinutes(5)) return "On";
    if (age >= TimeSpan.FromDays(1))
      return "Off · last seen " + TimeZoneInfo.ConvertTime(seen, timeZone).ToString("d MMM yyyy", CultureInfo.InvariantCulture);
    var minutes = (int)age.TotalMinutes;
    var count = minutes < 60 ? minutes : minutes / 60;
    var unit = minutes < 60 ? "minute" : "hour";
    return $"Off · last seen {count.ToString(CultureInfo.InvariantCulture)} {unit}{(count == 1 ? "" : "s")} ago";
  }
}
