using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Cloud;

// Devices join by signing in; the pairing code is retired on Windows. Devices paired earlier keep working.
public sealed class S26WindowsPairingTests
{
  private sealed class Store : IDeviceTrustPersistence
  {
    private IReadOnlyList<StoredDevice> rows = [];
    public IReadOnlyList<StoredDevice> Load() => rows;
    public void Save(IReadOnlyList<StoredDevice> devices) => rows = devices;
  }

  [Fact]
  public void TheDevicesPageSaysHowADeviceJoinsInEveryState()
  {
    static string? Line(bool signedIn, bool? entitled, bool enabled) =>
      new ReachPage(new ReachStatus(signedIn, entitled, enabled, ReachPresenceStatus.Off, false, [], [])).JoinLine;
    Assert.Equal(ReachPage.JoinSignedOut, Line(false, null, false));
    Assert.Equal(ReachPage.JoinSignedIn, Line(true, null, true));
    Assert.Equal(ReachPage.JoinSignedIn, Line(true, false, false));
    Assert.Equal(ReachPage.JoinSwitchOff, Line(true, true, false));
    Assert.Null(Line(true, true, true)); // the switch's own line says it
    foreach (var line in new[] { ReachPage.JoinSignedOut, ReachPage.JoinSignedIn, ReachPage.JoinSwitchOff })
    {
      Assert.StartsWith("Devices join by signing in", line);
      Assert.DoesNotContain("code", line, StringComparison.OrdinalIgnoreCase);
    }
  }

  // The window cannot run here, so its source is read: outside the proof helpers nothing makes or shows a code, and the
  // AI tool answers with the sentence instead of one.
  [Fact]
  public void NothingInTheAppMakesOrShowsAPairingCode()
  {
    var app = Path.Combine(WindowsFolder(), "src", "TerminalDeck.App");
    var shipped = Directory.EnumerateFiles(app, "*.cs", SearchOption.AllDirectories)
      .Where(f => !Path.GetRelativePath(app, f).Split(Path.DirectorySeparatorChar).Any(p => p is "bin" or "obj" or "Verification") && !f.EndsWith("Proof.cs", StringComparison.Ordinal)).ToArray();
    Assert.NotEmpty(shipped);
    string[] retired = ["Pairing.Create(", "RendezvousBeacon", "ForRendezvous", "\"Show code\"", "\"Pair a device\""];
    Assert.Empty(shipped.SelectMany(f => { var text = File.ReadAllText(f); return retired.Where(r => text.Contains(r, StringComparison.Ordinal)).Select(r => Path.GetFileName(f) + ": " + r); }));
    Assert.Contains("case \"show-code\": throw new McpRefusal(TerminalDeck.Core.Remote.ReachPage.JoinBySigningIn);", File.ReadAllText(Path.Combine(app, "Integration", "AppRuntime.cs")));
  }

  [Fact]
  public void ADevicePairedEarlierStillOpensThisPc()
  {
    var store = new Store(); using var phone = NoiseIdentity.Generate();
    var before = new DeviceTrust(store);
    var receipt = before.Redeem(before.Pairing.Create().Code, "Earlier phone", "ios", phone.PublicKey);
    before.Approve(receipt.DeviceId, PhoneAccess.Full);
    var now = new DeviceTrust(store); // the app after its update
    Assert.False(now.Pairing.IsOpen);
    Assert.Equal(receipt.DeviceId, now.Authenticate(receipt.Credential, phone.PublicKey).Id);
  }

  private static string WindowsFolder()
  {
    for (var at = new DirectoryInfo(AppContext.BaseDirectory); at is not null; at = at.Parent)
      if (Directory.Exists(Path.Combine(at.FullName, "src", "TerminalDeck.App"))) return at.FullName;
    throw new DirectoryNotFoundException("The windows folder was not found above the tests.");
  }
}
