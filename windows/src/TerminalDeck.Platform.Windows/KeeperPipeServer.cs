using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using TerminalDeck.Core.Sessions;
using TerminalDeck.Core.Storage;

namespace TerminalDeck.Platform.Windows;

// Listener lifetime is separate from session lifetime. Stopping this listener
// closes its own streams only; it never stops a process or another keeper.
public sealed class KeeperPipeServer(AppDataRoot root, KeeperEndpoint endpoint)
{
  private readonly SemaphoreSlim slots = new(KeeperWire.MaximumConnections);
  private readonly ConcurrentDictionary<Guid, Task> clients = [];
  private int running;
  public async Task RunAsync(CancellationToken stopToken)
  {
    if (Interlocked.Exchange(ref running, 1) != 0) throw new InvalidOperationException("This keeper listener is already running.");
    using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stopToken);
    var cancellationToken = lifetime.Token;
    try
    {
      while (!cancellationToken.IsCancellationRequested)
      {
        await slots.WaitAsync(cancellationToken);
        NamedPipeServerStream? pipe = null;
        try
        {
          pipe = new NamedPipeServerStream("terminaldeck-" + root.NamespaceId, PipeDirection.InOut, KeeperWire.MaximumConnections,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly, 65536, 65536);
          await pipe.WaitForConnectionAsync(cancellationToken);
          var id = Guid.NewGuid(); var accepted = pipe;
          // Start after publication so even immediate completion removes the right entry.
          var start = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
          var task = ServeAfterStartAsync(id, accepted, start.Task, cancellationToken); clients[id] = task; start.SetResult(); pipe = null;
        }
        catch { if (pipe is not null) await pipe.DisposeAsync(); slots.Release(); throw; }
      }
    }
    catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { }
    finally { lifetime.Cancel(); await Task.WhenAll(clients.Values); Interlocked.Exchange(ref running, 0); }
  }
  private async Task ServeAfterStartAsync(Guid id, NamedPipeServerStream pipe, Task start, CancellationToken ct)
  {
    await start;
    try
    {
      await using (pipe)
      {
        // The Windows user and the protocol credential are necessary, but not
        // program identity. Hold the actual client's process handle throughout
        // this connection so process-id reuse cannot replace the checked peer.
        using var program = KeeperProgramTrust.Require(pipe);
        while (pipe.IsConnected && !ct.IsCancellationRequested)
        {
          // A stalled unauthenticated client cannot occupy a slot forever.
          using var readDeadline = CancellationTokenSource.CreateLinkedTokenSource(ct); readDeadline.CancelAfter(TimeSpan.FromSeconds(15));
          var request = await KeeperWire.ReadAsync<KeeperRequest>(pipe, cancellationToken: readDeadline.Token);
          if (request.Operation == "watch")
          {
            await using var attachment = await endpoint.WatchAsync(request, ct);
            await KeeperWire.WriteAsync(pipe, new KeeperResponse(Snapshot: attachment.Snapshot), response: true, ct);
            await foreach (var change in attachment.Events(ct)) await KeeperWire.WriteAsync(pipe, new KeeperResponse(Event: change), response: true, ct);
            break;
          }
          var response = RunningVersion(await endpoint.HandleAsync(request, ct));
          await KeeperWire.WriteAsync(pipe, response, response: true, ct);
        }
      }
    }
    catch (Exception ex) when (ex is IOException or OperationCanceledException or UnauthorizedAccessException or InvalidOperationException or ArgumentException or KeyNotFoundException)
    { /* Close silently. No credentials, launch input or peer text goes to logs. */ }
    finally { clients.TryRemove(id, out _); slots.Release(); }
  }
  internal static KeeperResponse RunningVersion(KeeperResponse response) => response.Hello is { } hello
    ? response with { Hello = hello with { HostVersion = TerminalDeck.Core.Mcp.McpAppVersion.Current } } : response;
}

// Only Windows' registered, non-development MSIX payloads establish program
// identity. A copied executable, an arbitrary same-user process, a same-named
// file and an unsigned development registration do not. No caller-supplied path
// or claim is consulted. Helpers launched without package identity still work:
// their OS-reported image must be inside the registered package's own payload.
public static class KeeperProgramTrust
{
  public sealed record Program(string Family, string Root, string Image, bool Development = false);

  public static bool Allows(Program? server, Program? client)
    => server is not null && client is not null && !server.Development && !client.Development && server.Family.Length > 0 &&
      string.Equals(server.Family, client.Family, StringComparison.OrdinalIgnoreCase) && Component(server) && Component(client);

  private static bool Component(Program program)
  {
    var root = program.Root.Replace('\\', '/').TrimEnd('/'); var image = program.Image.Replace('\\', '/');
    if (root.Length == 0 || !image.StartsWith(root + "/", StringComparison.OrdinalIgnoreCase)) return false;
    var parts = image[(root.Length + 1)..].Split('/');
    if (parts.Any(p => p is "" or "." or ".." || p.Contains(':'))) return false;
    bool Is(int at, string name) => parts[at].Equals(name, StringComparison.OrdinalIgnoreCase);
    if (parts.Length == 1) return Is(0, "TerminalDeck.App.exe");
    if (parts.Length is not (3 or 4) || !Is(0, "keeper") || parts[1].Length != 17 || !parts[1].All(char.IsAsciiDigit)) return false;
    return parts.Length == 3 ? Is(2, "TerminalDeck.Keeper.exe") :
      Is(2, "tools-bridge") && Is(3, "TerminalDeck.ToolBridge.exe") || Is(2, "askpass") && Is(3, "TerminalDeck.Servers.Askpass.exe");
  }

  public static SafeProcessHandle Require(NamedPipeServerStream pipe)
  {
    if (!OperatingSystem.IsWindows() || !GetNamedPipeClientProcessId(pipe.SafePipeHandle, out var pid)) throw Refused();
    var client = OpenProcess(0x1000 | 0x00100000, false, pid); // query-limited + synchronize
    try
    {
      if (client.IsInvalid || WaitForSingleObject(client, 0) != 258) throw Refused();
      var own = new StringBuilder(32768); uint ownLength = (uint)own.Capacity;
      var peer = new StringBuilder(32768); uint peerLength = (uint)peer.Capacity;
      if (!QueryFullProcessImageName(GetCurrentProcess(), 0, own, ref ownLength) || !QueryFullProcessImageName(client, 0, peer, ref peerLength) ||
        !Allows(InstalledProgram(own.ToString()), InstalledProgram(peer.ToString()))) throw Refused();
      return client;
    }
    catch { client.Dispose(); throw; }
  }

  private static Program? InstalledProgram(string image)
  {
    var parent = Path.GetDirectoryName(image);
    // The app and every bundled helper are at most four levels below the
    // package root. Asking Windows also handles an old and new version alive
    // together during update: identity is the family, never a versioned path.
    for (var depth = 0; parent is not null && depth < 8; depth++, parent = Path.GetDirectoryName(parent))
    {
      if (OpenPackageInfoByFullName(Path.GetFileName(parent), 0, out var info) != 0) continue;
      try
      {
        uint bytes = 0;
        if (GetPackageInfo(info, 0x10, ref bytes, IntPtr.Zero, out _) != 122 || bytes is < 32 or > 1_048_576) continue; // head only
        var buffer = Marshal.AllocHGlobal(checked((int)bytes));
        try
        {
          if (GetPackageInfo(info, 0x10, ref bytes, buffer, out var count) != 0 || count != 1) continue;
          var head = Marshal.PtrToStructure<PackageHead>(buffer);
          var path = Marshal.PtrToStringUni(head.Path); var family = Marshal.PtrToStringUni(head.Family);
          if (path is null || family is null || !Path.TrimEndingDirectorySeparator(path).Equals(parent, StringComparison.OrdinalIgnoreCase)) continue;
          return new(family, path, image, (head.Flags & 0x00010000) != 0);
        }
        finally { Marshal.FreeHGlobal(buffer); }
      }
      finally { _ = ClosePackageInfo(info); }
    }
    return null;
  }

  private static UnauthorizedAccessException Refused() => new("Only installed Terminal Deck programs may connect to this session host.");
  [StructLayout(LayoutKind.Sequential)] private struct PackageHead { public uint Reserved; public uint Flags; public IntPtr Path; public IntPtr FullName; public IntPtr Family; }
  [DllImport("kernel32.dll", SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);
  [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeProcessHandle OpenProcess(uint access, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint pid);
  [DllImport("kernel32.dll")] private static extern uint WaitForSingleObject(SafeProcessHandle process, uint milliseconds);
  [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
  [DllImport("kernel32.dll", EntryPoint = "QueryFullProcessImageNameW", CharSet = CharSet.Unicode, SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool QueryFullProcessImageName(IntPtr process, uint flags, StringBuilder image, ref uint size);
  [DllImport("kernel32.dll", EntryPoint = "QueryFullProcessImageNameW", CharSet = CharSet.Unicode, SetLastError = true)] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder image, ref uint size);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true)] private static extern int OpenPackageInfoByFullName(string name, uint reserved, out IntPtr info);
  [DllImport("kernel32.dll")] private static extern int GetPackageInfo(IntPtr info, uint flags, ref uint size, IntPtr buffer, out uint count);
  [DllImport("kernel32.dll")] private static extern int ClosePackageInfo(IntPtr info);
}
