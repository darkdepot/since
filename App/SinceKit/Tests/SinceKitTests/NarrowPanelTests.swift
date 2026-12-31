import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

/// The page panel under the title in narrow panes, one «You», one length format, trimmed row labels.
@MainActor final class NarrowPanelTests: XCTestCase {
    func testNarrowPanelSitsUnderTheTitleBeforeTheTabs() throws {
        let panel = AnyView(Color.red.frame(width: 388, height: 120))
        let narrow = try measure(MeetNoteHeader(title: "Planning", date: "Nov 14").environment(\.meetNarrowPanel, panel).frame(width: 640))
        let cards = try XCTUnwrap(narrow["note-sidebar-below"])
        let title = try XCTUnwrap(narrow["note-title"])
        let tabs = try XCTUnwrap(narrow["note-tabs"])
        XCTAssertGreaterThan(cards.minY, title.maxY)
        XCTAssertLessThanOrEqual(cards.maxY, tabs.minY)
        XCTAssertEqual(cards.height, 120, accuracy: 1)
        // Wide panes (panel beside the column) leave no gap under the title.
        let wide = try measure(MeetNoteHeader(title: "Planning", date: "Nov 14").frame(width: 640))
        XCTAssertNil(wide["note-sidebar-below"])
        XCTAssertEqual(try XCTUnwrap(wide["note-tabs"]).minY + 120 + MeetSpace.s300, tabs.minY, accuracy: 1)
    }

    func testNarrowPanelNeverOutgrowsTheColumn() throws {
        let panel = AnyView(Color.red.frame(maxWidth: .infinity).frame(height: 40))
        let frames = try measure(MeetNarrowPanelSlot().environment(\.meetNarrowPanel, panel).environment(\.meetReadingWidth, 300).frame(width: 600))
        XCTAssertEqual(try XCTUnwrap(frames["note-sidebar-below"]).width, 300, accuracy: 1)
        let wide = try measure(MeetNarrowPanelSlot().environment(\.meetNarrowPanel, panel).environment(\.meetReadingWidth, 805).frame(width: 900))
        XCTAssertEqual(try XCTUnwrap(wide["note-sidebar-below"]).width, MeetNoteSidebarMetrics.width - MeetNoteSidebarMetrics.trailing, accuracy: 1)
    }

    func testOwnerRowSaysYouOnceWithoutAName() {
        let unnamed = PromisesModel(store: InMemoryPromisesStore(), timeZone: .gmt, now: { SpacesPreview.now })
        XCTAssertEqual(unnamed.ownerSelfLabel.name, "You")
        XCTAssertNil(unnamed.ownerSelfLabel.tag)
        let named = PromisesModel(store: InMemoryPromisesStore(), ownerName: "Alex Morgan", timeZone: .gmt, now: { SpacesPreview.now })
        XCTAssertEqual(named.ownerSelfLabel.name, "Alex Morgan")
        XCTAssertEqual(named.ownerSelfLabel.tag, "You")
    }

    func testOneRecordingLengthFormatEverywhere() {
        XCTAssertEqual(MeetDuration.text(6_600), "1 h 50 min")
        XCTAssertEqual(MeetDuration.text(3_600), "1 h")
        XCTAssertEqual(MeetDuration.text(2_160), "36 min")
        XCTAssertEqual([0, 1, 45, 59.4, 59.5, 60].map(MeetDuration.text), ["1 s", "1 s", "45 s", "59 s", "1 min", "1 min"])
        XCTAssertEqual(MeetDuration.text(microseconds: 200_000), "1 s")
        for seconds in [5, 2_160, 3_600, 6_600, 7_560, 25_260] {
            XCTAssertEqual(SpacesModel.duration(Double(seconds)), NoteFeedItem.length(seconds), "\(seconds)")
        }
    }

    func testPersonMeetingRowLabelIsTrimmed() {
        let meeting = PersonMeeting(id: UUID(), title: "Acquisition sync ", start: .now, end: .now, summary: nil)
        XCTAssertEqual(MeetNoteRow.spokenLabel(title: meeting.title, detail: meeting.detail, time: "21:00", summary: meeting.summary),
                       "Acquisition sync, 21:00")
        XCTAssertEqual(MeetSpoken.label(["Kate ", nil, " ", "Engineer"]), "Kate, Engineer")
    }

    private func measure<V: View>(_ view: V) throws -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        let content = view.fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
            .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
        let renderer = ImageRenderer(content: content); renderer.scale = 1
        _ = try XCTUnwrap(renderer.cgImage)
        return frames
    }
}
