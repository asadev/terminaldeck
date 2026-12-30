import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// What the Screens page reads from a device (27 Dec): the tools' own words, turned into rows. No device is touched.
@Suite("Screens page, what it reads")
struct BackendAppDevicePageTests {
    typealias Page = BackendAppDevicePage

    @Test func settingsAreReadAsTheToolsSayThem() {
        #expect(Page.firstLanguage("(\n    \"en-US\",\n    ar\n)\n") == "en-US")
        #expect(Page.firstLanguage("(\n    ar\n)") == "ar" && Page.firstLanguage("") == nil)
        #expect(Page.nightMode("Night mode: yes\n") == "dark" && Page.nightMode("Night mode: no") == "light")
        #expect(Page.nightMode("Night mode: auto") == nil && Page.nightMode("error") == nil)
        #expect(Page.fontScale("null") == "1.0" && Page.fontScale("1.16\n") == "1.15" && Page.fontScale("x") == nil)
        #expect(Set(Page.simulatorSizes).count == 12)
    }

    @Test func appsHaveTheirVersionAndPicture() throws {
        let plist: [String: Any] = ["b.app": ["ApplicationType": "User", "CFBundleDisplayName": "zebra", "CFBundleIdentifier": "b.app", "CFBundleShortVersionString": "2.1", "Path": "/x/B.app"],
                                    "a.app": ["ApplicationType": "User", "CFBundleDisplayName": "Apple", "CFBundleIdentifier": "a.app", "Path": "/x/A.app"]]
        let text = String(decoding: try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0), as: UTF8.self)
        let rows = Page.simulatorApps(text) { $0 == "/x/B.app" ? ["AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png", "Info.plist"] : [] }
        #expect(rows.map { $0["app"].string } == ["a.app", "b.app"])
        #expect(rows[0]["icon"].string == nil && rows[1]["icon"].string == "/x/B.app/AppIcon60x60@2x.png")
        #expect(rows[1]["version"].string == "2.1")
        #expect(Page.versions("Package [com.a] (1):\n  versionName=1.2\n  versionName=0.9\nPackage [com.b] (2):\n  x=1") == ["com.a": "1.2"])
    }

    @Test func theScreenIsItsOwnFirstDisplay() {
        #expect(Page.screen(["capabilities": ["displays": [["width": 1206, "height": 2622], ["width": 720, "height": 480]]]]) == "1206 × 2622")
        #expect(Page.screen([:]) == nil)
        #expect(Page.config("hw.lcd.width = 1080\nhw.lcd.height=2400\n")["hw.lcd.width"] == "1080")
    }

    @Test func theSessionPanelsCannotAskForThePagesRequests() {
        #expect(BackendAppDeviceChannels.pageChannels.isSubset(of: BackendAppDeviceChannels.channels))
        #expect(BackendAppDeviceChannels.pageChannels.count == 7)
    }
}
