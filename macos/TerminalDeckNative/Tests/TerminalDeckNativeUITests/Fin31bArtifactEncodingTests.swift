import AppKit
import CryptoKit
import WebKit
import XCTest
@testable import TerminalDeckNative

@MainActor
final class Fin31bArtifactEncodingTests: XCTestCase {
    func testThumbnailLoaderUsesUTF8EvenWithoutAMetaTag() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        let delegate = LoadedPage()
        view.navigationDelegate = delegate
        defer { view.navigationDelegate = nil; view.stopLoading() }
        let text = "A page — a dash – and café"
        NativeArtifactsPageCamera.loadPage(Data(("<html><body>" + text + "</body></html>").utf8),
            file: URL(fileURLWithPath: "/fixture/page.html"), in: view)
        await fulfillment(of: [delegate.loaded], timeout: 6)
        let actual = try await view.evaluateJavaScript("document.body.textContent") as? String
        XCTAssertEqual(actual, text)
        let encoding = try await view.evaluateJavaScript("document.characterSet") as? String
        XCTAssertEqual(encoding, "UTF-8")
    }

    func testProductionCameraAcceptsItsDataDocumentAndMakesAPicture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("artifact-encoding-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("page.html")
        try "<html><body>A page — a dash</body></html>".write(to: file, atomically: true, encoding: .utf8)
        let image = await NativeArtifactsPageCamera().picture(of: file)
        XCTAssertNotNil(image, "The production navigation policy must accept its own UTF-8 data load")
    }

    func testOldMisdecodedPicturesAreNotReused() {
        let file = URL(fileURLWithPath: "/fixture/page.html")
        let old = SHA256.hash(data: Data((file.path + "\u{0}1000").utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
        XCTAssertNotEqual(NativeArtifactsPageThumbnails.key(file, modifiedAt: 1000), old)
    }

    private final class LoadedPage: NSObject, WKNavigationDelegate {
        let loaded = XCTestExpectation(description: "Fixture HTML loaded")
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            XCTFail("Fixture page did not load: \(error.localizedDescription)")
            loaded.fulfill()
        }
    }
}
