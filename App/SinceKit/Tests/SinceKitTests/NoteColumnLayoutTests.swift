import XCTest
@testable import SinceKit

/// The page stays centred in the window; the meeting panel
/// pushes it only when the centred column would run under the panel.
final class NoteColumnLayoutTests: XCTestCase {
    private let panel = DSNoteSidebarMetrics.width

    func testWideWindowKeepsTheColumnCentredBesideTheOpenPanel() {
        let open = DSNoteColumn.frame(paneWidth: 2556, reserved: panel)
        let closed = DSNoteColumn.frame(paneWidth: 2556, reserved: 0)
        XCTAssertEqual(open, closed, "Room to spare: opening the panel must not move the page")
        XCTAssertEqual(open.width, 805)
        XCTAssertEqual(open.x + open.width / 2, 2556 / 2)
    }

    func testPanelPushesTheColumnOnlyAsFarAsNeeded() {
        let column = DSNoteColumn.frame(paneWidth: 1600, reserved: panel)
        XCTAssertEqual(column.width, 805)
        XCTAssertEqual(column.x + column.width, 1600 - panel - DSLayout.pageGutter, "Right edge stops one gutter before the panel")
        XCTAssertLessThan(column.x, (1600 - 805) / 2)
    }

    func testNarrowWindowNarrowsTheColumnBetweenGutterAndPanel() {
        let column = DSNoteColumn.frame(paneWidth: 1280, reserved: panel)
        XCTAssertEqual(column.width, 1280 - panel - 2 * DSLayout.pageGutter)
        XCTAssertEqual(column.x, DSLayout.pageGutter)
        XCTAssertEqual(DSNoteColumn.frame(paneWidth: 1280, reserved: 0), DSNoteColumn(x: 237.5, width: 805))
    }
}
