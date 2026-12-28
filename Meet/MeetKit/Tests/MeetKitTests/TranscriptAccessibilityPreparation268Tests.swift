import XCTest
import SwiftUI
@testable import MeetKit

@MainActor final class TranscriptAccessibilityPreparation268Tests: XCTestCase {
    private var sourceRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
    }

    func testSelectionWrapsAllUtterancesWhileEachRowKeepsOneAXElement() throws {
        let screen = try String(contentsOf: sourceRoot.appendingPathComponent("Screens/NoteScreen.swift"))
        let transcript = try XCTUnwrap(screen.components(separatedBy: "struct TranscriptScreenContent: View {").last)
        XCTAssertTrue(transcript.contains("}.textSelection(.enabled)"), "The list must enable selection for speaker, timecode and text across rows")
        let identity = try String(contentsOf: sourceRoot.appendingPathComponent("DesignSystem/IdentityRows.swift"))
        let row = try XCTUnwrap(identity.components(separatedBy: "struct MeetTranscriptUtterance: View {").last?
            .components(separatedBy: "struct MeetNoteHeader:").first)
        XCTAssertFalse(row.contains(".textSelection(.enabled)"), "Selection belongs to the whole transcript, not only its body Text")
        XCTAssertTrue(row.contains(".accessibilityElement(children: .ignore)"))
        XCTAssertTrue(row.contains(".accessibilityAction(named: \"Copy utterance\")"))
    }

    func testRecordingSelectionSpansRowsAndPlaybackUsesOnlyACompletedClick() throws {
        let source = try String(contentsOf: sourceRoot.appendingPathComponent("Screens/RecordingTranscriptView.swift"), encoding: .utf8)
        let parts = source.components(separatedBy: "private struct RecordingLine:")
        let list = try XCTUnwrap(parts.first)
        XCTAssertTrue(list.contains(".textSelection(.enabled)"), "Selection must span the transcript, not a single row")
        let row = try XCTUnwrap(parts.last?.components(separatedBy: "struct SpeakerMenu:").first)
        XCTAssertEqual(row.components(separatedBy: "Button(action: play)").count - 1, 1, "Only the time button owns a playback label")
        let start = try XCTUnwrap(row.range(of: "Text(line.turn.text)"))
        let text = row[start.upperBound...]
        XCTAssertTrue(text.contains(".simultaneousGesture(RecordingTextClick(play: play))"))
        XCTAssertTrue(text.contains("TapGesture().modifiers(.shift)"), "Shift-click extends selection before ordinary clicks are considered")
        XCTAssertTrue(text.contains(".accessibilityAddTraits(.isButton)"))
        XCTAssertTrue(text.contains(".accessibilityAction(.default, play)"))
        XCTAssertTrue(text.contains(".accessibilityHint(playing"))
    }

    func testWordAndParagraphSelectionNeverTogglePlayback() {
        var plays = 0
        let gesture = RecordingTextClick { plays += 1 }
        XCTAssertEqual(gesture.clicks.first.first.count, 3)
        XCTAssertEqual(gesture.clicks.first.second.count, 2)
        XCTAssertEqual(gesture.clicks.second.count, 1)
        gesture.finish(.first(.second(())))
        gesture.finish(.first(.first(())))
        XCTAssertEqual(plays, 0)
        gesture.finish(.second(()))
        XCTAssertEqual(plays, 1)
    }

    func testUtterancePreparationStoresTheCleanLabelAlongsideTheOriginalContent() throws {
        let text = "**Speaker 2** · 48:14\n**Hello** [world](https://example.com)\n\n**Anna** · 49:00\n# Next step"
        let utterances = try XCTUnwrap(TranscriptUtterance.parse(text))
        XCTAssertEqual(utterances.count, 2)
        XCTAssertEqual(storedLabel(utterances[0]), "Speaker 2, 48:14, Hello world")
        XCTAssertEqual(storedLabel(utterances[1]), "Anna, 49:00, Next step")
        XCTAssertEqual(utterances[0].content, "**Hello** [world](https://example.com)")
    }

    func testUtteranceAndSummaryLabelsAreStoredAndFallbackUsesItsLazyCache() {
        let row = MeetTranscriptUtterance(speaker: "Speaker 2", initials: "S2", timecode: "48:14", text: "**Hello**\nworld")
        let fallback = MeetTranscriptText(text: "# Heading\n\n**Hello** [world](https://example.com)")
        let summary = SummaryDocument(summary: .init(id: UUID(), body: "# Decisions\n\n**Next** step", writtenAt: "2026-11-05T12:00:00Z"), signature: "Written by your agent")
        XCTAssertEqual(storedLabel(row), "Speaker 2, 48:14, Hello world")
        XCTAssertEqual(fallback.accessibilityText, "Heading Hello world")
        XCTAssertEqual(storedLabel(summary), "Decisions Next step")

    }

    func testProductionBodiesConsumePreparedLabelsWithoutParsingAXMarkdown() throws {
        let identity = try String(contentsOf: sourceRoot.appendingPathComponent("DesignSystem/IdentityRows.swift"))
        for (start, end) in [("struct MeetTranscriptUtterance: View {", "struct MeetNoteHeader:"),
                             ("struct MeetTranscriptText: View {", "__end_of_file__")] {
            let component = try XCTUnwrap(identity.components(separatedBy: start).last?.components(separatedBy: end).first)
            let body = try XCTUnwrap(component.components(separatedBy: "var body: some View {").last)
            XCTAssertTrue(body.contains(".accessibilityLabel(accessibilityText)"))
            XCTAssertFalse(body.contains("SearchText("), "AX parsing must happen before view body is evaluated")
        }
        let summary = try String(contentsOf: sourceRoot.appendingPathComponent("Screens/SummaryScreen.swift"))
        let document = try XCTUnwrap(summary.components(separatedBy: "struct SummaryDocument: View {").last?
            .components(separatedBy: "struct SummaryEmptyState:").first)
        XCTAssertFalse(try XCTUnwrap(document.components(separatedBy: "var body: some View {").last).contains("SearchText("))
        let screen = try String(contentsOf: sourceRoot.appendingPathComponent("Screens/NoteScreen.swift"))
        let transcript = try XCTUnwrap(screen.components(separatedBy: "struct TranscriptScreenContent: View {").last)
        XCTAssertTrue(transcript.contains("accessibilityText: utterance.accessibilityText"))
        XCTAssertFalse(try XCTUnwrap(transcript.components(separatedBy: "var body: some View {").last).contains("MeetTranscriptText(text:"))
    }

    private func storedLabel(_ value: Any) -> String? {
        Mirror(reflecting: value).children.first { $0.label == "accessibilityText" }?.value as? String
    }
}
