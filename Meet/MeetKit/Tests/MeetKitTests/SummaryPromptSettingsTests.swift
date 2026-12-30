import XCTest
import SwiftUI
@testable import MeetKit

@MainActor final class SummaryPromptSettingsTests: XCTestCase {
    private let id = UUID(uuidString: "ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB")!
    private let date = calendarDate("2026-10-28T23:30:00Z")
    private let legacyPrompt = "Read the meeting «Встреча Quarry» (2026-10-28, id: ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB) through the Since MCP: open it with get_meeting and read the transcript with get_transcript. Then write a summary of the meeting in GitHub-flavored markdown, in the language of the meeting, and save it with save_summary for this meeting (title: «Встреча Quarry», date: 2026-10-28, id: ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB). Saving replaces any earlier summary of this meeting. If the Since MCP is not available, tell me instead of guessing."

    func testSummarySectionIsBetweenPlaudAndStorageWithDocumentIcon() {
        XCTAssertEqual(MeetSettingsSection.allCases.map(\.rawValue), ["Profile", "General", "Storage", "Calendars", "Integrations", "Recording", "Summary", "Spaces", "Labels", "Promise statuses"])
        XCTAssertEqual(MeetSettingsSection.allCases.first { $0.rawValue == "Summary" }?.icon, .objectDocument)
    }

    func testDefaultThroughMeetingConsumerIsByteForByteLegacyPrompt() throws {
        let settings = settings()
        let model = try model(settings)
        XCTAssertFalse(settings.canResetSummaryPrompt)
        XCTAssertEqual(Array(model.summaryPrompt(for: note()).utf8), Array(legacyPrompt.utf8))
        XCTAssertEqual(Array(SummaryPresentation.prompt(title: "Встреча Quarry", date: "2026-10-28", id: id).utf8), Array(legacyPrompt.utf8))
    }

    func testEveryPlaceholderOccurrenceUsesCurrentSettingsAndMeetingDetails() throws {
        let settings = settings()
        let model = try model(settings)
        settings.summaryPrompt = "# {title}\n{date} | {id}\n{title} {date} {id}"
        XCTAssertEqual(model.summaryPrompt(for: note()), "# Встреча Quarry\n2026-10-28 | ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB\nВстреча Quarry 2026-10-28 ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB")
        settings.timeZoneIdentifier = "Etc/GMT-8"
        XCTAssertTrue(model.summaryPrompt(for: note()).contains("2026-10-29"), "Keep the existing display-zone yyyy-MM-dd date contract")
    }

    func testMeetingTitleIsLiteralEvenIfItContainsOtherPlaceholdersAndUnicode() throws {
        let settings = settings()
        let model = try model(settings)
        settings.summaryPrompt = "🙂 {title} / {date} / {id} / {title}"
        XCTAssertEqual(model.summaryPrompt(for: note(title: "Встреча 👩🏽‍💻 {date} {id}")), "🙂 Встреча 👩🏽‍💻 {date} {id} / 2026-10-28 / ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB / Встреча 👩🏽‍💻 {date} {id}")
    }

    func testPromptWithoutKnownPlaceholdersKeepsTextAndAppendsMeetingLine() throws {
        let settings = settings()
        let model = try model(settings)
        settings.summaryPrompt = "  Напиши итог.\nKeep {unknown}.  "
        XCTAssertEqual(model.summaryPrompt(for: note()), "  Напиши итог.\nKeep {unknown}.  \nMeeting: «Встреча Quarry» (2026-10-28, id: ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB)")
        settings.summaryPrompt = "Only {title}"
        XCTAssertEqual(model.summaryPrompt(for: note()), "Only Встреча Quarry", "One known label is sufficient; do not append a second meeting line")
    }

    func testEmptyAndWhitespaceOnlySettingsUseDefaultWithoutChangingTheDraft() throws {
        let settings = settings()
        let model = try model(settings)
        for value in ["", "  ", "\n\t\r  ", "\u{00a0}"] {
            settings.summaryPrompt = value
            XCTAssertEqual(model.summaryPrompt(for: note()), legacyPrompt)
            XCTAssertEqual(settings.summaryPrompt, value, "Do not replace text while the owner is editing")
        }
    }

    func testEditsPersistImmediatelyAcrossNewSettingsAndMeetingModelsInSameDomain() throws {
        let domain = defaults()
        let first = settings(domain)
        first.summaryPrompt = "Saved {title}\n{id}"
        let reopened = settings(domain)
        XCTAssertEqual(reopened.summaryPrompt, "Saved {title}\n{id}")
        XCTAssertEqual(try model(reopened).summaryPrompt(for: note()), "Saved Встреча Quarry\nABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB")
    }

    func testSeparateAppDefaultsDomainsDoNotSharePrompts() {
        let releaseDomain = defaults(), devDomain = defaults()
        let release = settings(releaseDomain), dev = settings(devDomain)
        release.summaryPrompt = "Release {id}"
        XCTAssertEqual(dev.summaryPrompt, SummaryPresentation.defaultPrompt)
        dev.summaryPrompt = "Dev {title}"
        XCTAssertEqual(settings(releaseDomain).summaryPrompt, "Release {id}")
        XCTAssertEqual(settings(devDomain).summaryPrompt, "Dev {title}")
    }

    func testResetRestoresAndPersistsDefaultAndDisablesItself() throws {
        let domain = defaults()
        let settings = settings(domain)
        let model = try model(settings)
        for custom in ["Custom {id}", " \n "] {
            settings.summaryPrompt = custom
            XCTAssertTrue(settings.canResetSummaryPrompt)
            settings.resetSummaryPrompt()
            XCTAssertEqual(settings.summaryPrompt, SummaryPresentation.defaultPrompt)
            XCTAssertFalse(settings.canResetSummaryPrompt)
            XCTAssertFalse(self.settings(domain).canResetSummaryPrompt)
            XCTAssertEqual(model.summaryPrompt(for: note()), legacyPrompt)
        }
    }

    func testSummarySettingsRenderAndNativeMultilineEditsSaveInBothThemes() throws {
        for scheme in [ColorScheme.dark, .light] {
            let domain = defaults()
            let settings = settings(domain)
            let host = NSHostingView(rootView: SummarySettingsScreen(model: settings)
                .padding(.top, 18).frame(width: 700)
                .background(MeetColor.bgMain.color).environment(\.colorScheme, scheme))
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(textView(in: host))
            XCTAssertEqual(editor.string, SummaryPresentation.defaultPrompt)
            XCTAssertFalse(editor.isRichText)
            XCTAssertEqual(editor.textContainerInset, .zero)
            XCTAssertEqual(editor.textContainer?.lineFragmentPadding, 0)
            XCTAssertEqual(editor.bounds.width, 636, accuracy: 1)
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("summary-prompt-renders")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("summary-\(scheme).png"))

            let initialHeight = host.fittingSize.height
            editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
            editor.insertText("Custom {title}", replacementRange: editor.selectedRange())
            editor.insertNewline(nil)
            editor.insertText("Second line", replacementRange: editor.selectedRange())
            XCTAssertEqual(settings.summaryPrompt, "Custom {title}\nSecond line")
            XCTAssertEqual(self.settings(domain).summaryPrompt, settings.summaryPrompt)
            editor.insertText(String(repeating: "\nMore text", count: 30), replacementRange: editor.selectedRange())
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, initialHeight, "The outer Settings page must grow rather than clip a long prompt")
        }
    }

    func testFieldFocusChangesBeforeTypingAndClearsOnResign() async throws {
        var focused = false
        let host = NSHostingView(rootView: SummaryPromptField(text: .constant("Prompt"), focused: Binding(get: { focused }, set: { focused = $0 }))
            .frame(width: 636, height: 168))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(textView(in: host))
        XCTAssertTrue(window.makeFirstResponder(editor))
        await drainFocusUpdates()
        XCTAssertTrue(focused, "Show focus on entry, before the first text edit")
        XCTAssertTrue(window.makeFirstResponder(nil))
        await drainFocusUpdates()
        XCTAssertFalse(focused)
    }

    func testFocusBindingUpdatesAfterCallbackAndPreservesChangesWithoutDuplicateWrites() async throws {
        var focused = false
        var writes: [Bool] = []
        let host = NSHostingView(rootView: SummaryPromptField(text: .constant("Prompt"), focused: Binding(
            get: { focused }, set: { focused = $0; writes.append($0) }))
            .frame(width: 636, height: 168))
        host.layoutSubtreeIfNeeded()
        let editor = try XCTUnwrap(textView(in: host) as? SummaryPromptField.TextView)

        editor.focusChanged(true)
        XCTAssertFalse(focused, "The AppKit callback must return before mutating SwiftUI state")
        XCTAssertTrue(writes.isEmpty)
        await drainFocusUpdates()
        XCTAssertTrue(focused)
        XCTAssertEqual(writes, [true])

        editor.focusChanged(true)
        await drainFocusUpdates()
        XCTAssertEqual(writes, [true], "Do not write an unchanged focus value")

        editor.focusChanged(false)
        editor.focusChanged(true)
        editor.focusChanged(false)
        XCTAssertTrue(focused)
        await drainFocusUpdates()
        XCTAssertFalse(focused)
        XCTAssertEqual(writes, [true, false, true, false], "Queued focus changes must retain their order")
    }

    private func drainFocusUpdates() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func defaults() -> UserDefaults {
        let name = "test-summary-prompt-" + UUID().uuidString
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }
    private func settings(_ defaults: UserDefaults? = nil) -> GeneralSettingsModel {
        GeneralSettingsModel(defaults: defaults ?? self.defaults(), login: FakeLoginController())
    }
    private func model(_ settings: GeneralSettingsModel) throws -> MeetModel {
        let model = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(date), timeZone: .gmt, now: { self.date })
        model.configureTimeSettings(settings)
        model.configureSummarySettings(settings)
        return model
    }
    private func note(title: String = "Встреча Quarry") -> NoteFeedItem {
        NoteFeedItem(recording: MeetNoteSummary(id: id, plaudID: "sample-recording", title: title, plaudTitle: title, manualTitle: nil,
            start: "2026-10-28T23:30:00Z", durationSeconds: 600, transcriptStatus: .ready), meeting: nil)
    }
    private func textView(in view: NSView) -> NSTextView? {
        if let view = view as? NSTextView { return view }
        return view.subviews.lazy.compactMap { self.textView(in: $0) }.first
    }
}
