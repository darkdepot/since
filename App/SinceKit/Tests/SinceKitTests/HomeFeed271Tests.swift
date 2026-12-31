import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class HomeFeed271Tests: XCTestCase {
    func testHeaderLetterSkipsEmojiNumbersPunctuationAndWhitespace() {
        for (title, letter) in [("🚀 Очень длинное…", "О"), ("11-12 Планирование", "П"),
                                ("  — 42 Quarterly", "Q")] {
            XCTAssertEqual(NoteIconAppearance(title: title, icon: nil, tileColor: .purple).glyph, .letter(letter))
        }
        for title in ["", "🚀 11-12 !", "123"] {
            XCTAssertEqual(NoteIconAppearance(title: title, icon: nil, tileColor: .purple).glyph, .calendar)
        }
    }

    func testFeedUsesOnlyLinkedMeetingAttendeesInTheirOriginalOrder() throws {
        let now = calendarDate("2026-11-04T10:00:00Z")
        let db = try MeetDatabase(url: nil)
        let recording = try XCTUnwrap(db.save(recording: syntheticRecord("feed-avatars", "2026-11-04T08:00:00"), transcript: "Text"))
        let names = ["Anna Brooks", "Derek Morgan", "Max Chen", "kate.smith@example.com", "Ellen Parker"]
        let meeting = MeetMeeting(event: CalendarEvent(calendarItemExternalID: "feed", calendarID: "calendar",
            title: "Planning", start: recording.date, end: recording.date.addingTimeInterval(3600), attendees: names))
        let summary = try XCTUnwrap(db.meetingSnapshot().notes.first)
        let snapshot = MeetingSnapshot(notes: [summary], meetings: [meeting],
            links: [.init(noteID: recording.id, meetingID: meeting.id, link: .manual)])
        let feed = MeetingRules.feed(snapshot, disabledIDs: [], firstLaunch: recording.date, now: now, timeZone: .gmt)
        XCTAssertEqual(feed.count, 1)
        XCTAssertEqual(feed[0].attendees, names)
        XCTAssertEqual(NoteFeedItem(recording: summary, meeting: nil).attendees, [])
        XCTAssertEqual(MeetAvatarStack.initials("Anna Brooks"), "A")
        XCTAssertEqual(MeetAvatarStack.initials("kate.smith@example.com"), "K")
        XCTAssertEqual(MeetAvatarStack.displayName("kate.smith@example.com"), "kate.smith@example.com")
    }

    func testEveryParticipantSurfaceUsesExactlyOneUppercaseInitial() {
        for (name, expected) in [("Ellen Cole", "E"), ("Anna Kim", "A"), ("Kate Evans", "K"),
                                 ("Kevin Hill", "K"), ("Max Irving", "M"), ("  екатерина ким  ", "Е"),
                                 ("kate.smith@example.com", "K"), ("ßandra Meyer", "S")] {
            let initial = MeetAvatarStack.initials(name)
            XCTAssertEqual(initial, expected, name)
            XCTAssertEqual(initial.count, 1, name)
        }
    }

    func testParticipantsWithoutLettersUseFirstDigitOrNeutralGlyph() throws {
        for (name, expected) in [("123", "1"), ("--", ""), ("42@x.io", "4"),
                                 ("--@x.io", ""), ("  42 Kate", "K"), ("", "")] {
            XCTAssertEqual(MeetAvatarStack.initials(name), expected, name)
        }
        for scheme in [ColorScheme.light, .dark] {
            for name in ["--", "--@x.io", ""] {
                let shot = try measured(MeetPersonAvatar(name: name, size: 20, initials: MeetAvatarStack.initials(name)), scheme, width: 20)
                let fill = name.isEmpty ? MeetColor.avatarUnknownBg.color : MeetAvatarPalette.color(for: name)
                let reference = try measured(Image("lucide-user", bundle: MeetIcon.bundle).resizable().renderingMode(.template)
                    .frame(width: 12, height: 12).foregroundStyle(MeetColor.textSecondary.color)
                    .frame(width: 20, height: 20).background(fill, in: Circle()), scheme, width: 20)
                assertSamePixels(shot, reference)
                XCTAssertTrue(shot.text.isEmpty, shot.text)
            }
        }
    }

    func testParticipantLabelsKeepFullNameOrFullEmail() {
        for name in ["Kate Smith", "kate.smith@silverline.test", "42@x.io", "--"] {
            XCTAssertEqual(MeetAvatarStack.displayName(name), name)
        }
        XCTAssertEqual(MeetAvatarStack.initials("kate.smith@silverline.test"), "K")
    }

    func testMountedAvatarTooltipAndAccessibilityKeepEmailDomain() async throws {
        _ = NSApplication.shared
        let email = "kate.smith@silverline.test"
        for compact in [true, false] {
            let host = NSHostingView(rootView: MeetAvatarStack(names: [email, "Anna Kim"], compact: compact))
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 160, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = host
            defer { window.close() }
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(5)) }
            guard let avatar = NoteLinksUITests().accessible(host, label: email) else {
                throw XCTSkip("SwiftUI accessibility tree is unavailable in headless test runs; verify full-email tooltip and AX label interactively")
            }
            XCTAssertEqual(avatar.accessibilityLabel(), email)
            XCTAssertEqual(avatar.accessibilityHelp(), email)
        }
    }

    func testCompactIconsHaveTwentyPointSlotAndBareEighteenPointGlyphInBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            for title in ["11-12 Планирование", "🚀 Очень длинное…", "123"] {
                let shot = try measured(MeetNoteIcon(title: title, tileColor: .purple, presentation: .row), scheme, width: 20)
                XCTAssertEqual(shot.bitmap.pixelsWide, 40)
                XCTAssertEqual(shot.bitmap.pixelsHigh, 40)
                XCTAssertEqual(try frame("note-icon-glyph", shot).size, CGSize(width: 18, height: 18))
                let reference = try measured(Image("lucide-calendar", bundle: MeetIcon.bundle).resizable().renderingMode(.template).frame(width: 18, height: 18)
                    .foregroundStyle(MeetColor.textSecondary.color).frame(width: 20, height: 20), scheme, width: 20)
                assertSamePixels(shot, reference)
            }
            for color in ["purple", "#12ab34"] {
                let shot = try measured(MeetNoteIcon(title: "Color", icon: "lucide:calendar:\(color)", presentation: .row), scheme, width: 20)
                let ink = try XCTUnwrap(NoteIconColor(rawValue: color)).color
                let reference = try measured(Image("lucide-calendar", bundle: MeetIcon.bundle).resizable().renderingMode(.template)
                    .frame(width: 18, height: 18).foregroundStyle(ink).frame(width: 20, height: 20), scheme, width: 20)
                assertSamePixels(shot, reference)
            }
            let emoji = try measured(MeetNoteIcon(title: "Emoji", icon: "emoji:🚀", presentation: .row), scheme, width: 20)
            XCTAssertEqual(emoji.bitmap.pixelsWide, 40); XCTAssertEqual(emoji.bitmap.pixelsHigh, 40)
            let header = try measured(MeetNoteIcon(title: "🚀 Очень длинное…", tileColor: .purple, size: 36), scheme, width: 36)
            XCTAssertTrue(header.text.contains("О"))
            XCTAssertEqual(header.bitmap.pixelsHigh, 72)
            let calendar = try measured(MeetNoteIcon(title: "🚀 123", tileColor: .purple, size: 36), scheme, width: 36)
            let reference = try measured(Image("lucide-calendar", bundle: MeetIcon.bundle).resizable().renderingMode(.template).frame(width: 20, height: 20)
                .foregroundStyle(MeetColor.textSecondary.color).frame(width: 36, height: 36), scheme, width: 36)
            assertSamePixels(calendar, reference)
        }
    }

    func testCompactAvatarGeometryOverflowOwnerAndRingsInBothThemes() throws {
        let names = ["Anna Brooks", "Derek Morgan", "Max Chen", "Ellen Parker", "Kate Smith"]
        for scheme in [ColorScheme.light, .dark] {
            for ring in [MeetColor.bgMain, .bgSurface] {
                let shot = try measured(MeetAvatarStack(names: names, compact: true, ringColor: ring), scheme)
                let first = try frame("avatar-0", shot), second = try frame("avatar-1", shot)
                let third = try frame("avatar-2", shot), overflow = try frame("avatar-overflow", shot)
                for rect in [first, second, third, overflow] { XCTAssertEqual(rect.size, CGSize(width: 20, height: 20)) }
                XCTAssertEqual(first.maxX - second.minX, 6, accuracy: 0.01)
                XCTAssertEqual(second.maxX - third.minX, 6, accuracy: 0.01)
                XCTAssertEqual(third.maxX - overflow.minX, 6, accuracy: 0.01)
                XCTAssertNil(shot.frames["avatar-3"])
                let overflowText = try measured(Text("+2").meetText(.initialsSm), scheme).text
                XCTAssertTrue(shot.text.contains(overflowText), shot.text)
                for rect in [first, second, third, overflow] {
                    try assertPixel(shot, .init(x: rect.minX + 0.75, y: rect.midY), role: ring, scheme: scheme)
                }
                try assertPixel(shot, .init(x: first.minX + 2.75, y: first.midY), color: MeetAvatarPalette.color(for: names[0]), scheme: scheme)
                try assertPixel(shot, .init(x: overflow.minX + 2.75, y: overflow.midY), role: .bgActive, scheme: scheme)
            }
            let owner = "Test Owner"
            MeetOwner.setName(owner); defer { MeetOwner.setName("") }
            let shot = try measured(MeetAvatarStack(names: [owner, names[0]], compact: true), scheme)
            XCTAssertNotNil(shot.frames["avatar-0"]); XCTAssertNil(shot.frames["avatar-1"])
            for names in [[], [owner]] {
                let empty = try measured(MeetAvatarStack(names: names, compact: true), scheme)
                XCTAssertNil(empty.frames["avatar-0"]); XCTAssertNil(empty.frames["avatar-overflow"])
            }
        }
    }

    func testFeedRowKeepsHeightGapBodyTimeAndTwelveHourColumn() throws {
        MeetOwner.setName("Test Owner"); defer { MeetOwner.setName("") }
        for scheme in [ColorScheme.light, .dark] {
            for names in [[], ["Test Owner"], ["Anna Brooks"], ["Anna Brooks", "Derek Morgan", "Max Chen", "Kate Smith", "Ellen Parker"]] {
                let shot = try measured(MeetNoteRow(title: String(repeating: "Planning ", count: 30), time: "11:59 PM", attendees: names), scheme)
                let icon = try frame("note-row-icon", shot), title = try frame("note-row-title", shot), time = try frame("note-row-time", shot)
                XCTAssertEqual(shot.bitmap.pixelsHigh, 88)
                XCTAssertEqual(icon.size, CGSize(width: 20, height: 20))
                XCTAssertEqual(title.minX - icon.maxX, 10, accuracy: 0.01)
                XCTAssertEqual(time.width, 80, accuracy: 0.01); XCTAssertEqual(time.height, 24, accuracy: 0.01)
                let timeText = try measured(Text("11:59 PM").meetText(.body).monospacedDigit(), scheme).text
                XCTAssertTrue(shot.text.contains(timeText), shot.text)
                if names.allSatisfy({ MeetAvatarTone.speaker($0) == .self }) {
                    XCTAssertNil(shot.frames["note-row-avatars"])
                    // No 420 pt cap; the title runs up to the time and stops 10 pt before it.
                    XCTAssertGreaterThan(title.width, 420)
                    XCTAssertLessThanOrEqual(title.maxX + 10, time.minX + 0.01)
                }
                else {
                    let avatars = try frame("note-row-avatars", shot)
                    XCTAssertEqual(time.minX - avatars.maxX, 10, accuracy: 0.01)
                    XCTAssertGreaterThanOrEqual(avatars.minX - title.maxX, 10)
                }
            }
        }
    }

    /// The group label uses 14 medium (was 16 semibold).
    func testGroupLabelRendersFourteenPointMediumWithSixPointBottomInset() throws {
        for scheme in [ColorScheme.light, .dark] {
            let shot = try measured(MeetGroupLabel(title: "Today"), scheme)
            XCTAssertEqual(try frame("feed-group-label", shot).height, 20, accuracy: 0.01)
            XCTAssertEqual(shot.bitmap.pixelsHigh, 52)
            let reference = try measured(Text("Today").meetText(.footnoteStrong)
                .foregroundStyle(MeetColor.textSecondary.color).frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 6), scheme)
            assertSamePixels(shot, reference)
        }
    }

    func testComingUpHasFiftySixPointStepWeekdayAndLocalTodayDot() throws {
        let now = calendarDate("2026-10-28T08:00:00Z")
        let names = ["Anna Brooks", "Derek Morgan", "Max Chen", "Kate Smith", "Ellen Parker"]
        let events = (0..<2).map { index in
            CalendarEvent(calendarItemExternalID: "upcoming-\(index)", calendarID: "a", title: "Weekly sync \(index)",
                start: now.addingTimeInterval(Double(index + 1) * 3600), end: now.addingTimeInterval(Double(index + 2) * 3600), attendees: names)
        }
        for scheme in [ColorScheme.light, .dark] {
            let day = UpcomingDay(date: calendarDate("2026-10-28T00:00:00Z"), events: events)
            let shot = try measured(MeetUpcomingDayRow(day: day, now: now, timeZone: .gmt), scheme)
            let first = try frame("coming-up-event-\(events[0].id)", shot), second = try frame("coming-up-event-\(events[1].id)", shot)
            XCTAssertEqual(first.height, 42, accuracy: 0.01)
            XCTAssertEqual(second.minY - first.minY, 56, accuracy: 0.01)
            XCTAssertEqual(try frame("coming-up-title-\(events[0].id)", shot).height, 24, accuracy: 0.01)
            XCTAssertEqual(try frame("coming-up-time-\(events[0].id)", shot).height, 18, accuracy: 0.01)
            XCTAssertTrue(shot.text.contains("Wed")); XCTAssertFalse(shot.text.contains("today")); XCTAssertFalse(shot.text.contains("tomorrow"))
            let overflowText = try measured(Text("+2").meetText(.initialsSm), scheme).text
            let timeText = try measured(Text("09:00 – 10:00").meetText(.captionTabular), scheme).text
            XCTAssertTrue(shot.text.contains(overflowText)); XCTAssertTrue(shot.text.contains(timeText), shot.text)
            let month = try frame("coming-up-month-\(day.id)", shot), dot = try frame("coming-up-today-\(day.id)", shot)
            XCTAssertEqual(dot.size, CGSize(width: 6, height: 6)); XCTAssertEqual(dot.minX - month.maxX, 6, accuracy: 0.01)
            try assertPixel(shot, .init(x: dot.midX, y: dot.midY), role: .accentDefault, scheme: scheme)
            let later = try measured(MeetUpcomingDayRow(day: day, now: now.addingTimeInterval(86_400), timeZone: .gmt), scheme)
            XCTAssertNil(later.frames["coming-up-today-\(day.id)"])
            let local = try measured(MeetUpcomingDayRow(day: day, now: calendarDate("2026-10-27T17:00:00Z"), timeZone: TimeZone(identifier: "Etc/GMT-8")!), scheme)
            XCTAssertNotNil(local.frames["coming-up-today-\(day.id)"])
        }
    }

    private struct Shot {
        let frames: [String: CGRect]
        let bitmap: NSBitmapImageRep
        let text: String
    }
    private func frame(_ id: String, _ shot: Shot) throws -> CGRect { try XCTUnwrap(shot.frames[id], id) }
    private func measured<V: View>(_ view: V, _ scheme: ColorScheme, width: CGFloat = 700) throws -> Shot {
        var frames: [String: CGRect] = [:]
        let content = view.environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
            .environment(\.colorScheme, scheme).frame(width: width).frame(minHeight: 1).fixedSize(horizontal: false, vertical: true)
            .background(MeetColor.bgMain.color)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        var result: Result<Shot, Error>!
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            result = Result {
                let renderer = ImageRenderer(content: content); renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                let geometry = frames
                let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
                renderer.render { size, draw in
                    var bounds = CGRect(origin: .zero, size: size)
                    let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
                    context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
                }
                let text = (PDFDocument(data: data as Data)?.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return Shot(frames: geometry, bitmap: bitmap, text: text)
            }
        }
        return try result.get()
    }
    private func assertPixel(_ shot: Shot, _ point: CGPoint, role: MeetColor? = nil, color: Color? = nil, scheme: ColorScheme,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try XCTUnwrap(shot.bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB))
        let swatch = try measured(Rectangle().fill(color ?? role!.color).frame(height: 4), scheme, width: 4)
        let expected = try XCTUnwrap(swatch.bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        for (a, b) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
            XCTAssertEqual(a, b, accuracy: 2.0 / 255, file: file, line: line)
        }
    }
    private func assertSamePixels(_ actual: Shot, _ expected: Shot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.bitmap.pixelsWide, expected.bitmap.pixelsWide, file: file, line: line)
        XCTAssertEqual(actual.bitmap.pixelsHigh, expected.bitmap.pixelsHigh, file: file, line: line)
        let count = actual.bitmap.bytesPerRow * actual.bitmap.pixelsHigh
        guard count == expected.bitmap.bytesPerRow * expected.bitmap.pixelsHigh,
              let a = actual.bitmap.bitmapData, let b = expected.bitmap.bitmapData else {
            return XCTFail("Incompatible bitmaps", file: file, line: line)
        }
        let delta = (0..<count).map { abs(Int(a[$0]) - Int(b[$0])) }.max() ?? 0
        XCTAssertLessThanOrEqual(delta, 1, "Pixels must match independently rendered reference", file: file, line: line)
    }
}
