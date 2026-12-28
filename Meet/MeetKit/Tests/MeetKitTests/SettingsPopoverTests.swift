import XCTest
import SwiftUI
@testable import MeetKit

@MainActor final class SettingsPopoverTests: XCTestCase {
    func testPeriodAndOtherPopoverSurfacesStayInsideWindowAndVisibleScreen() {
        let parent = CGRect(x: 180, y: 200, width: 1024, height: 640)
        let screen = CGRect(x: 0, y: 40, width: 1440, height: 860)
        let inset: CGFloat = 56
        // Period, icon picker, link editor, menu, meeting selector, timezone list.
        for size in [CGSize(width: 656, height: 320), CGSize(width: 400, height: 540),
                     CGSize(width: 400, height: 250), CGSize(width: 260, height: 84),
                     CGSize(width: 400, height: 300), CGSize(width: 320, height: 332)] {
            for anchor in [CGRect(x: 420, y: 420, width: 180, height: 36),
                           CGRect(x: 1100, y: 250, width: 80, height: 36),
                           CGRect(x: 220, y: 760, width: 32, height: 32)] {
                for alignment in [HorizontalAlignment.leading, .trailing] {
                    let origin = MeetPopoverPresenter.origin(anchor: anchor,
                        panelSize: CGSize(width: size.width + 2 * inset, height: size.height + 2 * inset),
                        visible: screen, alignment: alignment, gap: 4, inset: inset, parentFrame: parent)
                    let surface = CGRect(x: origin.x + inset, y: origin.y + inset, width: size.width, height: size.height)
                    XCTAssertTrue(parent.contains(surface), "\(surface)")
                    XCTAssertTrue(screen.contains(surface))
                }
            }
        }
        let clippedParent = CGRect(x: -60, y: -100, width: 1024, height: 640)
        let origin = MeetPopoverPresenter.origin(anchor: CGRect(x: 20, y: 80, width: 120, height: 36), panelSize: CGSize(width: 768, height: 432), visible: screen, alignment: .leading, gap: 4, inset: inset, parentFrame: clippedParent)
        XCTAssertTrue(screen.intersection(clippedParent).contains(CGRect(x: origin.x + inset, y: origin.y + inset, width: 656, height: 320)))
    }

    func testRangeCapsIncludeMonthEndsWeekEdgesAndSingleDay() {
        let calendar = MeetRangeCalendar.make(timeZone: .gmt)
        let range = MeetDateRange(from: calendarDate("2026-09-01T00:00:00Z"), through: calendarDate("2026-11-05T00:00:00Z"), calendar: calendar)
        func ends(_ date: String, _ column: Int) -> (left: Bool, right: Bool) {
            MeetRangeBand.ends(date: calendarDate(date), range: range, calendar: calendar, column: column)
        }
        XCTAssertTrue(ends("2026-10-31T00:00:00Z", 5).right, "Saturday month end needs a rounded cap")
        XCTAssertTrue(ends("2026-10-01T00:00:00Z", 3).left)
        XCTAssertTrue(ends("2026-10-26T00:00:00Z", 0).left)
        XCTAssertTrue(ends("2026-10-25T00:00:00Z", 6).right)
        XCTAssertFalse(ends("2026-10-27T00:00:00Z", 1).left)
        XCTAssertFalse(ends("2026-10-27T00:00:00Z", 1).right)
        let day = calendarDate("2026-10-19T00:00:00Z")
        let single = MeetRangeBand.ends(date: day, range: MeetDateRange(from: day, through: day, calendar: calendar), calendar: calendar, column: 0)
        XCTAssertTrue(single.left && single.right)
    }
}
