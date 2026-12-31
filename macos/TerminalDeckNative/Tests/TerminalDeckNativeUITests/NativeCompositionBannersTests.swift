import XCTest
@testable import TerminalDeckNative

final class NativeCompositionBannersTests: XCTestCase {
    @MainActor func testAnUnbundledRunnerCanCloseABannerAndReceivesAPlainDeliveryFailure() async throws {
        let owner = NativeCompositionBanners()
        let banner = try XCTUnwrap(owner.make(title: "Fixture", body: "Fixture", silent: true) as? NativeCompositionBanner)
        var closes = 0
        banner.closed { closes += 1 }
        banner.close()
        XCTAssertEqual(closes, 1)
        let outcome = await owner.post(title: "Fixture", body: "Fixture")
        XCTAssertFalse(outcome.delivered)
    }
    @MainActor func testDismissReleasesCallbacksWithoutClicking() throws {
        let owner = NativeCompositionBanners()
        let banner = try XCTUnwrap(owner.make(title: "Done", body: "Answer", silent: true) as? NativeCompositionBanner)
        var clicks = 0, closes = 0
        banner.clicked { clicks += 1 }
        banner.closed { closes += 1 }
        owner.hold(banner)
        owner.dismissed(banner.identifier)
        owner.dismissed(banner.identifier)
        XCTAssertFalse(owner.clicked(banner.identifier))
        XCTAssertEqual(clicks, 0)
        XCTAssertEqual(closes, 1)
    }
}
