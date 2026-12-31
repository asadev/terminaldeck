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
    }
    catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException or OverflowException) { return 0; }
    return 0;
  }
}
