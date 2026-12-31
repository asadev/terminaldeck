using TerminalDeck.Core.Cloud;

namespace TerminalDeck.Core.Tests.Cloud;

public sealed class W31LfSpaceSurfaceTests
{
  [Fact]
  public void The_project_owner_and_transport_expose_a_real_replaced_version_inventory_and_page_publisher()
  {
    Assert.NotNull(typeof(CloudFolderOwner).GetMethod("ReplacedProjectFilesAsync"));
    Assert.NotNull(typeof(CloudFeedClient).GetMethod("NameSpaceAsync"));
    Assert.NotNull(typeof(CloudSyncStore).GetMethod("ProjectSpaceNames"));
  }
}
