import AppKit
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Asad, 24 Dec ("not able to send it to you"): the "Send to" list of the picture card drew every session's logo at its
/// full size and called his session "to start a session…" and Island "Session 2". Fixture rows only; nothing is sent.
@MainActor final class SendToListTests: XCTestCase {
    private let deck = "24241719-0000-4000-8000-000000000001", island = "24241719-0000-4000-8000-000000000002"

    /// The side panel's facts for two sessions, put back after the test.
    private func withSessions(_ body: (SIDEBARProjectStore) throws -> Void) rethrows {
        let store = SIDEBARProjectStore.shared
        let before = (store.projects, store.sessionTitles, store.sessionProjects)
        defer { (store.projects, store.sessionTitles, store.sessionProjects) = before }
        store.projects = [PROJProject(id: "desk-app", name: "Desk App", folders: ["/work/Desk App"]),
                          PROJProject(id: "island", name: "Island", folders: ["/work/island-app"]), PROJProjects.independent]
        store.sessionTitles[deck] = "Desk App"
        store.sessionTitles[island] = "island-app"
        store.sessionProjects[deck] = (projectID: nil, cwd: "/work/Desk App")
        store.sessionProjects[island] = (projectID: nil, cwd: "/work/island-app")
        try body(store)
    }

    func testTheRowsSayTheSidePanelsNames() throws {
        try SessionPictureFixture.prepare()    // names and pictures read the app model: a private one, never the installed app's
        withSessions { store in
            for (id, page, folder, name) in [(deck, "to start a session…", "/work/Desk App", "Desk App"), (island, "Session 2", "/work/island-app", "Island")] {
                let sidePanel = SIDEBARSessionLine.title(SidebarItem(id: id, title: page, kind: .session), store: store)
                XCTAssertEqual(sidePanel, name)
                XCTAssertEqual(SIDEBARSessionLine.name(of: id, page: page, store: store), sidePanel)
                let row = SendTargetButton.Session(id: id, name: name + " · Session 2", folder: folder)
                XCTAssertEqual(row.name, sidePanel)
                XCTAssertEqual(row.rowTitle, name, "the project is not said twice")
                XCTAssertEqual(BrowserSessionChoice(id: id, label: name + " · Session 2", cwd: folder).named.label, sidePanel)
            }
        }
    }

    /// 31 Dec: Hoot's @ list said "Desk App · Session 2" for a session the side panel calls "Desk App".
    func testHootsMentionListSaysTheSidePanelsNames() throws {
        try SessionPictureFixture.prepare()
        withSessions { store in
            let mentions = [HootMention(id: deck, kind: .session, name: "Desk App · Session 2"), HootMention(id: island, kind: .session, name: "island-app · Session 1"),
                            HootMention(id: "tasks", kind: .page, name: "Tasks")]
            let rows = DeckMentionRows.live(for: mentions)
            XCTAssertEqual(rows.map(\.title), ["Desk App", "Island", "Tasks"])
            XCTAssertEqual(rows.map(\.mention.name), ["Desk App", "Island", "Tasks"], "the chip in the message says the same")
            store.sessionTitles[island] = "Fix login"
            XCTAssertEqual(DeckMentionRows.live(for: mentions)[1].title, "Fix login", "a new name shows without reading the list again")
        }
    }

    func testANumberIsNeverAName() throws {
        try SessionPictureFixture.prepare()
        XCTAssertNil(SIDEBARSessionLine.name(of: "24241719-unknown", page: "Session 2", store: .shared))
        XCTAssertEqual(NativeBRBindings.sessionName("24241719-unknown", orLabel: "Desk App · Session 2"), "Desk App")
        XCTAssertEqual(NativeBRBindings.sessionName("24241719-unknown", orLabel: "Session 2"), "Untitled session")
        XCTAssertEqual(NativeBRBindings.sessionName("24241719-unknown", orLabel: "Fix login"), "Fix login")
    }

    func testTheProjectIsSaidOnlyWhenItAddsSomething() {
        func title(_ name: String, _ project: String) -> String {
            SendTargetButton.Session(id: "row", name: name, project: project, colour: .blue).rowTitle
        }
        XCTAssertEqual(title("Island", "Island"), "Island")
        XCTAssertEqual(title("Fix login", "Island"), "Fix login · Island")
        XCTAssertEqual(title("Marketing (Island)", "Island"), "Marketing (Island)")
        XCTAssertEqual(title("Notes", "Independent"), "Notes")
        XCTAssertEqual(title("Notes", ""), "Notes")
    }

    /// A macOS menu draws the image at its own size, so the image itself has to be small.
    func testARowsPictureIsSmall() throws {
        try SessionPictureFixture.prepare()
        withSessions { store in
            for image in [DeckRowIcon.session(id: deck, project: store.projects.first), DeckRowIcon.session(id: island), DeckRowIcon.hoot] {
                XCTAssertGreaterThan(image.size.width, 0)
                XCTAssertLessThanOrEqual(image.size.width, 22)
                XCTAssertLessThanOrEqual(image.size.height, 22)
            }
        }
    }

    /// 24 Dec: the marks stood almost black on the dark menu. Each look gets a mark that stands out from its menu.
    func testARowsPictureIsReadableInLightAndDark() throws {
        try SessionPictureFixture.prepare()
        try withSessions { store in
            for image in [DeckRowIcon.session(id: island), DeckRowIcon.session(id: deck, project: store.projects.first)] {
                XCTAssertGreaterThan(try strongestInk(image, .darkAqua), 0.6, "light on the dark menu")
                XCTAssertLessThan(try strongestInk(image, .aqua), 0.4, "dark on the light menu")
            }
        }
    }
    /// The brightness of the picture's most solid pixels, drawn as a menu of that look draws it.
    private func strongestInk(_ image: NSImage, _ name: NSAppearance.Name) throws -> CGFloat {
        let side = 32
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                 hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
        }
        let pixels = (0..<side).flatMap { x in (0..<side).compactMap { y in rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) } }
        let most = try XCTUnwrap(pixels.map(\.alphaComponent).max())
        XCTAssertGreaterThan(most, 0.5, "something solid is drawn")
        let solid = pixels.filter { $0.alphaComponent >= most * 0.9 }
        return solid.map(\.brightnessComponent).reduce(0, +) / CGFloat(solid.count)
    }

    /// Both rows of the menu come from the menu helper, never from a picture view with a frame.
    func testTheMenusRowsUseTheMenuHelper() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/TerminalDeckNative/SendTargetButton.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("DeckRowLabel(session.rowTitle, image: DeckRowIcon.session(id: session.id"))
        XCTAssertTrue(source.contains("DeckRowLabel(\"Hoot\", image: DeckRowIcon.hoot)"))
        XCTAssertFalse(source.contains(".picture(size:"))
    }
}
