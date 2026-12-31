import AppKit
import SwiftUI
import XCTest
@testable import SinceKit

@MainActor
final class CopyButtonTests: XCTestCase {
    func testCopiedStateHugsTheShorterLabel() {
        func size(_ copied: Bool) -> CGSize {
            NSHostingView(rootView: DSCopyButton(title: "Copy prompt", copied: copied) {}).fittingSize
        }
        // No empty space after «Copied»; the pill takes the label's own width.
        XCTAssertLessThan(size(true).width, size(false).width - 10)
        XCTAssertEqual(size(false).height, size(true).height, accuracy: 0.5)
    }

    func testSummaryEmptyStateUsesCopyButtonAndTwoSecondConfirmation() throws {
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/SinceKit/Screens/SummaryScreen.swift").standardized, encoding: .utf8)
        XCTAssertTrue(source.contains("button: \"Copy prompt\", copied: feedback.copied"))
        XCTAssertEqual(SummaryCopyFeedback.duration, .milliseconds(2000))
    }
}
