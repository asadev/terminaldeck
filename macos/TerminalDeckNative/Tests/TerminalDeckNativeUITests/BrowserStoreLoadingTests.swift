import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor @Suite
struct BrowserStoreLoadingTests {
    @Test func storeRowsReuseDecodedLogos() throws {
        let id = try #require(StoreLogoData.assets.keys.sorted().first { StoreLogoView.image($0) != nil })
        let first = try #require(StoreLogoView.image(id))
        let next = try #require(StoreLogoView.image(id))
        #expect(first === next)
        #expect(StoreLogoView.image("missing-logo") == nil)
    }

    @Test func departmentLoadsOnlyBrowserTools() async {
        let model = NativeBrowserStoreModel()
        var channels: [String] = []
        model.invoke = { channel, _ in
            channels.append(channel)
            #expect(channel == "browser-store:list")
            return .parse(#"{"view":{"tools":[{"id":"read-page","name":"Read page"}]}}"#)
        }
        await model.load()
        #expect(channels == ["browser-store:list"])
        #expect(model.loaded && !model.extensionsLoading)
        #expect(model.extProblem.isEmpty && model.ext.extensions.isEmpty)
        #expect(model.facetRows.map(\.id) == ["read-page"])
        var filter = StoreFilter()
        filter.query = "Read page"
        #expect(model.facetRows.filter { StoreRules.matches($0, filter) }.map(\.id) == ["read-page"])
    }

    @Test func retiredExtensionFailureCannotBecomeAStoreError() async {
        enum Failure: Error { case retired }
        let model = NativeBrowserStoreModel()
        model.invoke = { channel, _ in
            if channel.hasPrefix("browser-extension:") { throw Failure.retired }
            return .parse(#"{"view":{"tools":[{"id":"read-page"}]}}"#)
        }
        await model.load()
        #expect(model.loaded && model.extProblem.isEmpty && model.toolsProblem.isEmpty)
        #expect(model.tools.tools.map(\.id) == ["read-page"])
    }
}
