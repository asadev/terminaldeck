using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LkKeySettingsTests
{
  private sealed class Slots(CloudSecretsTestDevice.MemorySlots inner) : ICloudSecretsSlots
  {
    internal bool FailBook;
    internal int Reads;
    internal int? FailFrom;
    public byte[]? Read(string name) => name == "book" && (FailBook || FailFrom is { } fail && ++Reads >= fail) ? throw new IOException("fixture") : inner.Read(name);
    public void Write(string name, byte[] bytes) => inner.Write(name, bytes);
    public void Remove(string name) => inner.Remove(name);
    public void RemoveAll() => inner.RemoveAll();
  }

  [Theory]
  [InlineData(false)]
  [InlineData(true)]
  public async Task A_key_change_preserves_unreadable_settings_then_retries_with_the_same_settings(bool failsAfterPlanning)
  {
    var service = new CloudSecretsFakeService(); var a = new CloudSecretsTestDevice(service, "Desk");
    var b = new CloudSecretsTestDevice(service, "Laptop"); a.Trust(b); b.Trust(a);
    await a.Handover.SetupSilentlyAsync(); await b.Handover.RequestApprovalAsync();
    await a.Handover.AnswerAllAsync(); Assert.True(await b.Handover.ReceiveApprovalAsync());
    await a.Handover.SetAskOnNewDeviceAsync(true); await a.Handover.SetPhonesOffAsync(true);
    var original = a.Slots.Items["book"].ToArray(); var book = a.Local.Book()!;
    var slots = new Slots(a.Slots) { FailBook = true }; var local = new CloudSecretsLocalKeys(slots);
    var lines = new List<string>();
    var handover = new CloudSecretsHandover(CloudSecretsFakeService.Subject, a.Registration, a.Keys.Sign, a.Keys.SharedSecret,
      local, new CloudSecretsControl(service.Call(a.Id), service.List()),
      new CloudSecretsAutoTrust(() => true, id => a.Pinned.GetValueOrDefault(id)), () => true, () => service.Now, lines.Add)
      { RotationJitter = () => 0, Sleep = _ => Task.CompletedTask };
    service.Due = new(service.Now, Guid.NewGuid().ToString("D"), "Old laptop", []);
    Assert.True(await handover.AskOnNewDeviceAsync()); Assert.True(await handover.PhonesOffAsync());
    if (failsAfterPlanning) { slots.FailBook = false; slots.FailFrom = 2; }
    await Assert.ThrowsAsync<CloudFailure>(() => handover.KeyChangeAsync());
    Assert.Equal(original, a.Slots.Items["book"]); Assert.Equal(1, service.Epoch);
    Assert.Equal("saved passwords: key change: settings_unreadable", Assert.Single(lines));
    slots.FailBook = false; slots.FailFrom = null;
    Assert.Equal(CloudSecretsKeyChange.Rotated, await handover.KeyChangeAsync());
    var after = local.Book()!;
    Assert.True(after.AskOnNewDevice); Assert.True(after.PhonesOff);
    Assert.Equal(book.PolicyAt, after.PolicyAt); Assert.Equal(book.PhonesOffAt, after.PhonesOffAt);
    Assert.Equal(2, local.Read()!.Epoch);
  }
}
