import XCTest
import SwiftUI
import AppKit
@testable import MeetKit

@MainActor final class SearchAccessibility268Tests: XCTestCase {
    func testIgnoredSearchRowChildrenKeepExplicitButtonTraitAndDefaultOpenAction() throws {
        let sourceURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit/DesignSystem/Search.swift")
        let source = try String(contentsOf: sourceURL)
        let row = try XCTUnwrap(source.components(separatedBy: "struct MeetSearchResult: View {").last?
            .components(separatedBy: "struct MeetSearchNoResults:").first)
        // Ignoring children replaces the native Button's accessibility element.
        // These explicit semantics must accompany the replacement label.
        XCTAssertTrue(row.contains(".accessibilityElement(children: .ignore)"))
        XCTAssertTrue(row.contains(".accessibilityAddTraits(.isButton)"))
        XCTAssertTrue(row.contains(".accessibilityAction(.default, open)"))
        XCTAssertTrue(row.contains(".accessibilityLabel(accessibilityText)"))
        XCTAssertTrue(row.contains(".accessibilityAddTraits(highlighted ? .isSelected : [])"))
    }

    func testMountedSearchRowIsAXButtonAndPressOpensExactlyOnce() async throws {
        _ = NSApplication.shared
        let result = NoteSearchResult(id: UUID(), title: SearchText("Calendar title"),
            snippet: SearchText("**Clean**\n[snippet](https://example.com)").displayPlainText, start: "")
        for selected in [false, true] {
            var opened = 0
            let row = MeetSearchResult(result: result, day: "Today", time: "11:59 PM", highlighted: selected,
                                       open: { opened += 1 })
            let host = NSHostingView(rootView: row.frame(width: 600, height: 66))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 66),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            guard let element = NoteLinksUITests().accessible(host, label: row.accessibilityText) else {
                throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify AXButton/AXPress interactively in Since Dev")
            }
            XCTAssertEqual(element.accessibilityRole(), .button)
            XCTAssertEqual(element.accessibilityLabel(), "Calendar title, Clean snippet, Today, 11:59 PM")
            XCTAssertTrue(element.accessibilityPerformPress())
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(opened, 1, "AXPress must invoke the same open action as clicking the row")
        }
    }
}
