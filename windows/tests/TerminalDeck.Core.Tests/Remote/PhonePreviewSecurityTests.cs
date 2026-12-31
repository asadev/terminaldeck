using TerminalDeck.Core.Remote;

namespace TerminalDeck.Core.Tests.Remote;

public sealed class PhonePreviewSecurityTests
{
  [Theory]
  [InlineData("{\"password\":\"short horse\"}", "short horse")]
  [InlineData("{\"api_key\":\"a\\\"b\"}", "a\\\"b")]
  [InlineData("deploy --password 'tiny horse'", "tiny horse")]
  [InlineData("curl -u demo:tiny https://example.test", "tiny")]
  [InlineData("mysql -ptiny", "tiny")]
  [InlineData("docker login -p tiny", "tiny")]
  [InlineData("sshpass -p 'tiny' ssh example.test", "tiny")]
  [InlineData("https://demo:tiny/horse@example.test/path", "tiny/horse")]
  [InlineData("Password: correct horse battery staple", "correct horse battery staple")]
  [InlineData("Authorization: Basic dGVzdDp0ZXN0", "dGVzdDp0ZXN0")]
  [InlineData("{\"Authorization\":\"tiny\"}", "tiny")]
  [InlineData("{\"Cookie\":\"short=value\"}", "short=value")]
  public void ExportedPreviewRefusesCredentialValues(string input, string hidden)
    => Assert.DoesNotContain(hidden, PhonePushFeatures.Redact(input));

  [Theory]
  [InlineData("The password is missing. Open Coding AIs.")]
  [InlineData("Use --password $PASSWORD")]
  [InlineData("Read password.txt and connect to https://example.test:8080/path")]
  public void OrdinaryOwnerMessageRemainsReadable(string input) => Assert.Equal(input, PhonePushFeatures.Redact(input));
}
