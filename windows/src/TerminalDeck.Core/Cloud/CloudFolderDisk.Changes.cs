using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace TerminalDeck.Core.Cloud;

public static partial class CloudFolderDisk
{
  [StructLayout(LayoutKind.Sequential)]
  private struct BasicInformation
  {
    public long Creation, Access, Write, Change;
    public uint Attributes;
  }
  [DllImport("kernel32.dll", SetLastError = true)]
  [return: MarshalAs(UnmanagedType.Bool)]
  private static extern bool GetFileInformationByHandleEx(SafeFileHandle file, int informationClass, out BasicInformation information, uint bytes);

  // Darwin's stat layout; used by the portable Core tests as well as the Windows implementation above.
  [StructLayout(LayoutKind.Sequential)]
  private struct DarwinInformation
  {
    public int Device;
    public ushort Mode, Links;
    public ulong Inode;
    public uint User, Group;
    public int SpecialDevice;
    public long AccessSeconds, AccessNanoseconds, WriteSeconds, WriteNanoseconds, ChangeSeconds, ChangeNanoseconds, BirthSeconds, BirthNanoseconds;
    public long Size, Blocks;
    public int BlockSize;
    public uint Flags, Generation;
    public int Spare;
    public long Reserved1, Reserved2;
  }
  [DllImport("libSystem.B.dylib", EntryPoint = "lstat", SetLastError = true)]
  private static extern int DarwinLStat([MarshalAs(UnmanagedType.LPUTF8Str)] string path, out DarwinInformation information);

  // Fixed Linux statx UAPI layout, including its reserved space:
  // https://github.com/torvalds/linux/blob/master/include/uapi/linux/stat.h
  [StructLayout(LayoutKind.Explicit, Size = 256)]
  private struct LinuxInformation
  {
    [FieldOffset(0)] public uint Mask;
    [FieldOffset(28)] public ushort Mode;
    [FieldOffset(80)] public long BirthSeconds;
    [FieldOffset(88)] public uint BirthNanoseconds;
    [FieldOffset(96)] public long ChangeSeconds;
    [FieldOffset(104)] public uint ChangeNanoseconds;
  }
  [DllImport("libc.so.6", EntryPoint = "statx", SetLastError = true)]
  private static extern int LinuxStatx(int directory, [MarshalAs(UnmanagedType.LPUTF8Str)] string path, int flags, uint mask, out LinuxInformation information);

  // FileInfo's Unix creation-time fallback can change when a directory gains
  // children. A selected root needs the actual birth time, when available.
  internal static long BirthStamp(string path, long fallback)
  {
    if (!OperatingSystem.IsLinux()) return fallback;
    try
    {
      if (LinuxStatx(-100, path, 0x100, 0x801, out var linux) == 0 && (linux.Mask & 0x801) == 0x801
        && (linux.Mode & 0xf000) is 0x4000 or 0x8000 && linux.BirthNanoseconds < 1_000_000_000)
        return checked(DateTime.UnixEpoch.Ticks + linux.BirthSeconds * TimeSpan.TicksPerSecond + linux.BirthNanoseconds / 100);
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or OverflowException
      or DllNotFoundException or EntryPointNotFoundException) { return fallback; }
    return fallback;
  }

  /// The disk's change time, in UTC ticks. A hint to read again, never evidence of different content or delete intent.
  /// NTFS changes it even when a writer puts the original size and last-write time back. Zero means unavailable.
  public static long ChangeStamp(string path)
  {
    try
    {
      if (OperatingSystem.IsWindows())
      {
        using var file = File.OpenHandle(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        if (GetFileInformationByHandleEx(file, 0, out var info, (uint)Marshal.SizeOf<BasicInformation>())
          && (info.Attributes & (uint)(FileAttributes.Directory | FileAttributes.ReparsePoint)) == 0 && info.Change > 0)
          return DateTime.FromFileTimeUtc(info.Change).Ticks;
      }
      else if (OperatingSystem.IsMacOS() && DarwinLStat(path, out var info) == 0 && (info.Mode & 0xf000) == 0x8000)
        return checked(DateTime.UnixEpoch.Ticks + info.ChangeSeconds * TimeSpan.TicksPerSecond + info.ChangeNanoseconds / 100);
      else if (OperatingSystem.IsLinux() && LinuxStatx(-100, path, 0x100, 0x81, out var linux) == 0
        && (linux.Mask & 0x81) == 0x81 && (linux.Mode & 0xf000) == 0x8000 && linux.ChangeNanoseconds < 1_000_000_000)
        return checked(DateTime.UnixEpoch.Ticks + linux.ChangeSeconds * TimeSpan.TicksPerSecond + linux.ChangeNanoseconds / 100);
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or OverflowException
      or DllNotFoundException or EntryPointNotFoundException) { return 0; }
    return 0;
  }
}
