namespace TerminalDeck.Core.Remote;

/// Recorder process lifetime is independent of whichever page or AI started it.
public interface IAndroidScreenRecorder
{
  ValueTask StartRecordingAsync(string id, string lease, CancellationToken ct);
  ValueTask WaitRecordingAsync(string id, string lease, CancellationToken ct);
  ValueTask<byte[]> StopRecordingAsync(string id, string lease, CancellationToken ct);
  ValueTask CancelRecordingAsync(string id, string lease);
}
