import XCTest
import SwiftUI
import AppKit
import PDFKit
@testable import MeetKit

@MainActor final class CalendarRenderTests: XCTestCase {
    func model(_ access: CalendarAccess, events: [CalendarEvent] = []) async -> CalendarModel {
        let source = FakeCalendarSource(access: access, calendars: [.init(id: "a", title: "Work", account: "Google"), .init(id: "b", title: "Personal", account: "iCloud")], events: events)
        let defaults = UserDefaults(suiteName: "test-calendar-render-" + UUID().uuidString)!
        let model = CalendarModel(source: source, preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(calendarDate("2026-11-09T10:00:00Z")))
        await model.refresh(); return model
    }
    func testEmptyAndConnectKeepComingUpHeadingAboveCardInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for access in [CalendarAccess.fullAccess, .notDetermined] {
                let calendar = await model(access)
                let text = try render(CalendarHomeBlock(model: calendar).frame(width: 700).environment(\.colorScheme, scheme), "coming-up-heading-\(access)-\(scheme)")
                XCTAssertTrue(text.contains("Coming up"), "Every Home state needs the section heading")
                XCTAssertFalse(text.contains("Your upcoming calendar meetings will appear here."), "Empty is one row inside the card")
            }
        }
    }
    func testHomeAccessStatesAndFirstLaunchRenderActualActionsInBothThemes() async throws {
        let feed = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(Date()))
        for scheme in [ColorScheme.light, .dark] {
            for access in CalendarAccess.allCases {
                let calendar = await model(access)
                let text = try render(HomeScreen(model: feed, calendars: calendar).frame(width: 700).environment(\.colorScheme, scheme), "home-\(access)-\(scheme)")
                if access == .notDetermined {
                    XCTAssertTrue(text.contains("Connect your calendar")); XCTAssertTrue(text.contains("Allow access")); XCTAssertFalse(text.contains("No upcoming meetings"))
                } else if access == .fullAccess {
                    XCTAssertTrue(text.contains("No upcoming meetings")); XCTAssertFalse(text.contains("Allow access")); XCTAssertFalse(text.contains("Open System Settings"))
                } else {
                    XCTAssertTrue(text.contains("Calendar access is off")); XCTAssertTrue(text.contains("Open System Settings")); XCTAssertFalse(text.contains("No upcoming meetings"))
                }
                let settings = try render(CalendarsScreen(model: calendar).frame(width: 700).environment(\.colorScheme, scheme), "calendars-\(access)-\(scheme)")
                if access == .fullAccess {
                    XCTAssertTrue(settings.contains("Google")); XCTAssertTrue(settings.contains("iCloud")); XCTAssertTrue(settings.contains("Work")); XCTAssertTrue(settings.contains("Personal"))
                } else if access == .notDetermined { XCTAssertTrue(settings.contains("Allow access")) }
                else { XCTAssertTrue(settings.contains("Open System Settings")) }
            }
        }
    }
    func testComingUpRendersWeekdayTimeAndLongTitlesInBothThemes() async throws {
        let title = "Quarterly marketing planning with the agency team and regional providers"
        let calendar = await model(.fullAccess, events: [calendarEvent(title, "2026-11-10T09:05:00Z", "2026-11-10T10:30:00Z")])
        for scheme in [ColorScheme.light, .dark] {
            let text = try render(CalendarHomeBlock(model: calendar).frame(width: 668).environment(\.colorScheme, scheme), "coming-up-\(scheme)")
            XCTAssertTrue(text.contains("Coming up")); XCTAssertTrue(text.contains("Tue")); XCTAssertFalse(text.contains("tomorrow")); XCTAssertTrue(text.contains("November")); XCTAssertTrue(text.contains("10"))
            XCTAssertEqual(MeetUpcomingMeetingRow(event: calendar.days[0].events[0], timeZone: .gmt).timeRange, "09:05 – 10:30")
            XCTAssertEqual(MeetUpcomingMeetingRow(event: calendar.days[0].events[0], timeZone: TimeZone(identifier: "Etc/GMT-8")!).timeRange, "17:05 – 18:30")
            XCTAssertTrue(text.contains("Quarterly marketing planning"), text); XCTAssertFalse(text.contains("No upcoming meetings"))
        }
    }
    func testOneAndTwoDaysShareOneMeasuredCardAndInsetDividersInBothThemes() async throws {
        // One tomorrow-only day and today + tomorrow share the existing Wonder card geometry.
        let now = calendarDate("2026-10-28T08:00:00Z")
        let events = [calendarEvent("Planning", "2026-10-29T09:00:00Z", "2026-10-29T10:00:00Z"),
                      calendarEvent("Review", "2026-10-28T09:00:00Z", "2026-10-28T10:00:00Z"),
                      calendarEvent("Daily", "2026-10-31T09:00:00Z", "2026-10-31T10:00:00Z")]
        for count in [1, 2] {
            let calendar = await datedModel(now, events: Array(events.prefix(count)))
            for scheme in [ColorScheme.light, .dark] {
                let shot = try measured(CalendarHomeBlock(model: calendar), scheme)
                let heading = try frame("coming-up-heading", shot.frames)
                let card = try frame("coming-up-card", shot.frames)
                XCTAssertEqual(heading.height, 28, accuracy: 0.01)
                XCTAssertEqual(card.minY - heading.maxY, 14, accuracy: 0.01)
                XCTAssertEqual(card.width, 700, accuracy: 0.01)
                XCTAssertEqual(card.height, CGFloat(count * 78) + CGFloat(count - 1) * 0.5, accuracy: 0.01)
                XCTAssertEqual(shot.frames.keys.filter { $0.hasPrefix("coming-up-divider-") }.count, count - 1)
                XCTAssertTrue(shot.text.contains("29 October Thu"), shot.text)
                if count == 2 { XCTAssertTrue(shot.text.contains("28 October Wed"), shot.text) }
                for (index, day) in calendar.days.enumerated() {
                    let row = try frame("coming-up-day-\(day.id)", shot.frames)
                    let date = try frame("coming-up-date-\(day.id)", shot.frames)
                    let number = try frame("coming-up-number-\(day.id)", shot.frames)
                    let month = try frame("coming-up-month-\(day.id)", shot.frames)
                    let weekday = try frame("coming-up-weekday-\(day.id)", shot.frames)
                    let meetings = try frame("coming-up-meetings-\(day.id)", shot.frames)
                    XCTAssertEqual(row.height, 78, accuracy: 0.01)
                    XCTAssertEqual(date.width, 160, accuracy: 0.01)
                    XCTAssertEqual(number.width, 36, accuracy: 0.01)
                    XCTAssertEqual(number.height, 36, accuracy: 0.01)
                    XCTAssertEqual(month.height, 20, accuracy: 0.01)
                    XCTAssertEqual(weekday.height, 18, accuracy: 0.01)
                    XCTAssertEqual(month.minX - number.maxX, 10, accuracy: 0.01)
                    XCTAssertEqual(weekday.minY - month.maxY, 2, accuracy: 0.01)
                    XCTAssertEqual(date.minX - row.minX, 20, accuracy: 0.01)
                    XCTAssertEqual(date.minY - row.minY, 18, accuracy: 0.01)
                    XCTAssertEqual(row.maxY - meetings.maxY, 18, accuracy: 0.01)
                    XCTAssertEqual(meetings.minX - date.maxX, 20, accuracy: 0.01)
                    XCTAssertEqual(meetings.minY, date.minY, accuracy: 0.01)
                    XCTAssertEqual(row.maxX - meetings.maxX, 20, accuracy: 0.01)
                    if index > 0 {
                        let divider = try frame("coming-up-divider-\(day.id)", shot.frames)
                        XCTAssertEqual(divider.height, 0.5, accuracy: 0.01)
                        XCTAssertEqual(divider.minY, row.minY - 0.5, accuracy: 0.01)
                        // Insets stay surface-colored across the join: no day-card corners or doubled borders.
                        try assertColor(shot.bitmap, at: .init(x: 10, y: divider.midY), role: .bgSurface, scheme: scheme)
                        try assertColor(shot.bitmap, at: .init(x: 21, y: divider.midY), role: .borderSubtle, over: .bgSurface, scheme: scheme)
                        try assertColor(shot.bitmap, at: .init(x: 679, y: divider.midY), role: .borderSubtle, over: .bgSurface, scheme: scheme)
                        try assertColor(shot.bitmap, at: .init(x: 690, y: divider.midY), role: .bgSurface, scheme: scheme)
                    }
                }
                try assertColor(shot.bitmap, at: .init(x: 350, y: card.minY + 2), role: .bgSurface, scheme: scheme)
                try assertColor(shot.bitmap, at: .init(x: 350, y: card.minY + 0.25), role: .borderSubtle, over: .bgSurface, scheme: scheme)
                XCTAssertEqual(try pixel(shot.bitmap, at: .init(x: 0.25, y: card.minY + 0.25)).alphaComponent, 0, accuracy: 0.01)
            }
        }
        let today = await datedModel(calendarDate("2026-11-10T08:00:00Z"), events: [calendarEvent("Today", "2026-11-10T09:00:00Z", "2026-11-10T10:00:00Z")])
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertTrue(try measured(CalendarHomeBlock(model: today), scheme).text.contains("Tue"))
        }
        // Local day and POSIX formatting must follow the model, not the test host's zone/locale.
        let local = await datedModel(calendarDate("2026-11-09T17:00:00Z"), events: [calendarEvent("Local", "2026-11-09T18:00:00Z", "2026-11-09T19:00:00Z")], zone: TimeZone(identifier: "Etc/GMT-8")!)
        XCTAssertTrue(try measured(CalendarHomeBlock(model: local), .dark).text.contains("10 November Tue"))
    }
    func testEmptyCardHasSingleLeadingRowWithoutDescriptionInBothThemes() async throws {
        let calendar = await model(.fullAccess, events: [calendarEvent("Later meeting", "2026-11-11T09:00:00Z", "2026-11-11T10:00:00Z")])
        for scheme in [ColorScheme.light, .dark] {
            let shot = try measured(CalendarHomeBlock(model: calendar), scheme)
            let card = try frame("coming-up-card", shot.frames)
            let heading = try frame("coming-up-heading", shot.frames)
            let row = try frame("coming-up-empty", shot.frames)
            let icon = try frame("coming-up-empty-icon", shot.frames)
            let text = try frame("coming-up-empty-text", shot.frames)
            XCTAssertEqual(card.minY - heading.maxY, 14, accuracy: 0.01)
            XCTAssertEqual(card.height, 64, accuracy: 0.01)
            XCTAssertEqual(row, card)
            XCTAssertEqual(icon.width, 16, accuracy: 0.01); XCTAssertEqual(icon.height, 16, accuracy: 0.01)
            XCTAssertEqual(icon.minX - card.minX, 20, accuracy: 0.01)
            XCTAssertEqual(text.minX - icon.maxX, 12, accuracy: 0.01)
            XCTAssertEqual(text.minY - card.minY, 20, accuracy: 0.01)
            XCTAssertEqual(text.height, 24, accuracy: 0.01)
            XCTAssertEqual(shot.text, "Coming up No upcoming meetings")
            XCTAssertFalse(shot.frames.keys.contains { $0.hasPrefix("coming-up-divider-") })
            try assertColor(shot.bitmap, at: .init(x: 350, y: card.minY + 2), role: .bgSurface, scheme: scheme)
        }
    }
    func testAccessAndFailureUseMeasuredSetupRowsWithCorrectButtonFillsInBothThemes() async throws {
        for scheme in [ColorScheme.light, .dark] {
            for access in [CalendarAccess.notDetermined, .denied, .restricted, .writeOnly, .fullAccess] {
                let source = FakeCalendarSource(access: access)
                if access == .fullAccess { await source.setFailure(true) }
                let calendar = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(calendarDate("2026-11-09T10:00:00Z")))
                await calendar.refresh()
                let shot = try measured(CalendarHomeBlock(model: calendar), scheme)
                let card = try frame("coming-up-card", shot.frames)
                let heading = try frame("coming-up-heading", shot.frames)
                let tile = try frame("calendar-connection-tile", shot.frames)
                let text = try frame("calendar-connection-text", shot.frames)
                let button = try frame("calendar-connection-accessory", shot.frames)
                XCTAssertEqual(card.minY - heading.maxY, 14, accuracy: 0.01)
                XCTAssertEqual(tile.size, CGSize(width: 36, height: 36))
                XCTAssertEqual(tile.minX - card.minX, 20, accuracy: 0.01)
                XCTAssertEqual(text.minX - tile.maxX, 16, accuracy: 0.01)
                XCTAssertEqual(button.minX - text.maxX, 16, accuracy: 0.01)
                XCTAssertEqual(card.maxX - button.maxX, 20, accuracy: 0.01)
                XCTAssertEqual(text.minY - card.minY, 16, accuracy: 0.01)
                XCTAssertEqual(card.maxY - text.maxY, 16, accuracy: 0.01)
                XCTAssertEqual(button.height, 36, accuracy: 0.01)
                let primary = access == .notDetermined
                XCTAssertTrue(shot.text.contains(primary ? "Connect your calendar" : access == .fullAccess ? "Cannot read calendars" : "Calendar access is off"))
                XCTAssertTrue(shot.text.contains(primary ? "Allow access" : access == .fullAccess ? "Try again" : "Open System Settings"))
                if primary { XCTAssertFalse(shot.text.contains("Open System Settings")) }
                try assertColor(shot.bitmap, at: .init(x: button.midX, y: button.minY + 3), role: primary ? .buttonPrimaryBg : .bgHover, scheme: scheme)
                try assertColor(shot.bitmap, at: .init(x: tile.minX + 5, y: tile.midY), role: .bgHover, scheme: scheme)
                if primary {
                    // The shared row also reaches Settings › Calendars, keeping its surrounding layout.
                    let shared = try measured(CalendarsScreen(model: calendar), scheme)
                    XCTAssertEqual(try frame("calendar-connection-tile", shared.frames).size, CGSize(width: 36, height: 36))
                    let action = try frame("calendar-connection-accessory", shared.frames)
                    try assertColor(shared.bitmap, at: .init(x: action.midX, y: action.minY + 3), role: .buttonPrimaryBg, scheme: scheme)
                }
            }
        }
    }
    func testComingUpUsesWonderTokensAndAllSixGalleryStates() throws {
        XCTAssertEqual(MeetType.title2.size, 22); XCTAssertEqual(MeetType.title2.weight, 600)
        XCTAssertEqual(MeetType.title2.tracking, -0.396); XCTAssertEqual(MeetType.title2.lineHeight, 28)
        XCTAssertEqual(MeetType.numeral.size, 28); XCTAssertEqual(MeetType.numeral.weight, 300)
        XCTAssertEqual(MeetType.footnoteStrong.size, 14); XCTAssertEqual(MeetType.footnoteStrong.weight, 500)
        XCTAssertEqual(MeetType.caption.size, 13)
        XCTAssertEqual(MeetRadius.popover, 14); XCTAssertEqual(MeetBorder.hairline, 0.5)
        XCTAssertEqual(MeetColor.bgSurface.hex(dark: true), "#1a1a1b")
        XCTAssertEqual(MeetColor.borderSubtle.hex(dark: true), "#ffffff15")
        XCTAssertEqual(MeetColor.textTertiary.hex(dark: true), "#818283")
        XCTAssertEqual(MeetColor.textSecondary.hex(dark: true), "#959597")
        XCTAssertEqual(MeetColor.bgHover.hex(dark: true), "#232325")
        XCTAssertEqual(MeetColor.textBody.hex(dark: true), "#e3e4e6")
        let samples = MeetComponentSamples.calendarSamples.filter { $0.family == "Coming Up" }
        XCTAssertEqual(Set(samples.map(\.id)), Set(["one-day", "today-and-tomorrow", "empty", "connect", "denied", "failed"].map { "Coming Up/" + $0 }))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let paths = ["DesignSystem/Calendars.swift", "Screens/CalendarScreens.swift", "DesignSystem/Previews/ComponentGallery.swift"]
        let patterns = [#"\bColor\s*\("#, #"\.font\s*\("#, #"Image\s*\(\s*systemName"#, #"#[0-9a-fA-F]{6}"#,
                        #"\.padding\s*\([^\)]*\b\d+(?:\.\d+)?"#, #"(?:width|height|cornerRadius|spacing|lineWidth):\s*-?\d"#]
        for path in paths {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/MeetKit/" + path))
            for pattern in patterns { XCTAssertNil(source.range(of: pattern, options: .regularExpression), "\(path): \(pattern)") }
        }
    }
    private func datedModel(_ now: Date, events: [CalendarEvent], zone: TimeZone = .gmt) async -> CalendarModel {
        let model = CalendarModel(source: FakeCalendarSource(events: events), preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now, timeZone: zone))
        await model.refresh(); return model
    }
    private func frame(_ id: String, _ frames: [String: CGRect]) throws -> CGRect { try XCTUnwrap(frames[id], id) }
    private func measured<V: View>(_ view: V, _ scheme: ColorScheme) throws -> (frames: [String: CGRect], bitmap: NSBitmapImageRep, text: String) {
        var frames: [String: CGRect] = [:]
        let measured = view.environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
            .environment(\.colorScheme, scheme).frame(width: 700).fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        var result: Result<([String: CGRect], NSBitmapImageRep, String), Error>!
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            result = Result {
                let renderer = ImageRenderer(content: measured); renderer.scale = 2
                let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                XCTAssertGreaterThan(bitmap.pixelsWide, 0); XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
                let bitmapFrames = frames // Keep the 2x geometry; the PDF/text render uses 1x pixel rounding.
                let text = try render(measured, "calendar-measured-\(scheme)")
                return (bitmapFrames, bitmap, text)
            }
        }
        let (bitmapFrames, bitmap, text) = try result.get()
        XCTAssertFalse(bitmapFrames.isEmpty)
        return (bitmapFrames, bitmap, text)
    }
    private func pixel(_ bitmap: NSBitmapImageRep, at point: CGPoint) throws -> NSColor {
        try XCTUnwrap(bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB))
    }
    private func assertColor(_ bitmap: NSBitmapImageRep, at point: CGPoint, role: MeetColor, over background: MeetColor? = nil, scheme: ColorScheme, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try pixel(bitmap, at: point)
        // A reference swatch goes through the same color-managed renderer as the consumer.
        // Comparing raw sRGB channel values with ImageRenderer's display-space bitmap is invalid.
        let fill = Color(nsColor: MeetColor.nsColor(hex: try XCTUnwrap(role.hex(dark: scheme == .dark))))
        let base = background.map { Color(nsColor: MeetColor.nsColor(hex: $0.hex(dark: scheme == .dark)!)) } ?? .clear
        let swatch = ImageRenderer(content: Rectangle().fill(fill).background(base).frame(width: 4, height: 4))
        swatch.scale = 2
        let reference = NSBitmapImageRep(cgImage: try XCTUnwrap(swatch.cgImage))
        let expected = try pixel(reference, at: .init(x: 2, y: 2))
        for (value, target) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
            XCTAssertEqual(value, target, accuracy: 2.0 / 255, file: file, line: line)
        }
    }

    func testGeneralRendersStatusesAppearanceAndFixedValuesInBothThemes() async throws {
        let defaults = UserDefaults(suiteName: "test-calendar-render-" + UUID().uuidString)!
        let login = FakeLoginController()
        let model = GeneralSettingsModel(defaults: defaults, login: login)
        for scheme in [ColorScheme.light, .dark] {
            login.fails = false; await model.setLoginEnabled(false)
            for status in [LoginItemStatus.disabled, .enabled, .requiresApproval] {
                login.status = status; model.refreshLogin()
                let text = try render(GeneralScreen(model: model).frame(width: 668).environment(\.colorScheme, scheme), "general-\(status)-\(scheme)")
                for value in ["General", "Open at login", "Appearance", "System", "Light", "Dark", "Same as this Mac", "24-hour"] { XCTAssertTrue(text.contains(value), value) }
                XCTAssertEqual(text.contains("Waiting for approval in System Settings."), status == .requiresApproval)
            }
            login.fails = true; await model.setLoginEnabled(true)
            let text = try render(GeneralScreen(model: model).frame(width: 668).environment(\.colorScheme, scheme), "general-error-\(scheme)")
            XCTAssertTrue(text.contains(try XCTUnwrap(model.loginError).split(whereSeparator: \.isWhitespace).joined(separator: " ")), text)
        }
        XCTAssertEqual(MeetSettingsSection.allCases.map(\.rawValue), ["Profile", "General", "Storage", "Calendars", "Integrations", "Recording", "Summary", "Spaces", "Labels", "Promise statuses"])
    }
    func testCalendarSourceAndConfigurationStayReadOnlyAndIsolated() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("MeetKit/Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let imports = try files.filter { try String(contentsOf: $0).contains("import EventKit") }
        XCTAssertEqual(imports.map(\.lastPathComponent), ["EventKitCalendarSource.swift"])
        for file in files { XCTAssertFalse(try String(contentsOf: file).contains(".preferredColorScheme(.dark)"), file.path) }
        let adapter = try String(contentsOf: imports[0])
        XCTAssertTrue(adapter.contains("requestFullAccessToEvents()")); XCTAssertFalse(adapter.contains("cgColor")); XCTAssertFalse(adapter.contains("store.save")); XCTAssertFalse(adapter.contains("store.remove"))
        for name in ["CalendarSource.swift", "CalendarModel.swift"] {
            let source = try String(contentsOf: sources.appendingPathComponent("MeetKit/" + name))
            XCTAssertFalse(source.contains("MeetDatabase")); XCTAssertFalse(source.contains("hashValue"))
        }
        let info = try plist(root.appendingPathComponent("Meet/Info.plist"))
        XCTAssertFalse((info["NSCalendarsFullAccessUsageDescription"] as? String ?? "").isEmpty)
        let entitlements = try plist(root.appendingPathComponent("Meet/Meet.entitlements"))
        XCTAssertEqual(entitlements["com.apple.security.personal-information.calendars"] as? Bool, true)
        XCTAssertEqual(MeetCalendarActions.settingsURL.absoluteString, "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
        let view = try String(contentsOf: sources.appendingPathComponent("MeetKit/MeetView.swift"))
        XCTAssertTrue(view.contains("MeetSettingsSection = .general"))
    }
    private func plist(_ url: URL) throws -> [String: Any] { try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]) }
    private func render<V: View>(_ view: V, _ name: String) throws -> String {
        let renderer = ImageRenderer(content: view); renderer.scale = 1
        let image = try XCTUnwrap(renderer.cgImage, "Calendar render unavailable")
        let bitmap = NSBitmapImageRep(cgImage: image)
        XCTAssertGreaterThan(image.width, 0); XCTAssertGreaterThan(image.height, 0)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("calendar-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(name + ".png"))
        let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        renderer.render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension CalendarRenderTests {
    func testRecordingActionsAndTranscriptStatesRenderInBothThemes() async throws {
        let calendar = await model(.fullAccess, events: [
            calendarEvent("Blue", "2026-11-09T10:05:00Z", "2026-11-09T10:30:00Z"),
            calendarEvent("Green", "2026-11-09T11:05:00Z", "2026-11-09T11:30:00Z")
        ])
        for scheme in [ColorScheme.light, .dark] {
            let home = CalendarHomeBlock(model: calendar, open: { _ in }, record: { _ in })
            let text = try render(home.frame(width: 668).environment(\.colorScheme, scheme), "home-record-\(scheme)")
            XCTAssertEqual(text.components(separatedBy: "Record").count, 2)
            XCTAssertTrue(text.contains("Starting soon"))
            let release = try render(CalendarHomeBlock(model: calendar, open: { _ in }).frame(width: 668), "no-record")
            XCTAssertFalse(release.contains("Record"))
            // PDFKit extracts private font glyphs for monospaced digits.
            let pill = RecordingPill(progress: .init(elapsedUS: 724_000_000, paused: true), pause: {}, stop: {})
            XCTAssertEqual(pill.time, "12:04")
            let controls = VStack {
                MeetWindowTopBar(record: {})
                MeetNoteSidebar(date: "Nov 9", recordingLength: "42 min", recordedHere: true)
                pill
                ForEach([TranscriptStatus.recording, .processing, .failed], id: \.rawValue) { status in
                    RecordingTranscriptState(status: status, reason: "Speech models are not ready", retry: {})
                }
            }.frame(width: 668)
            let states = try render(controls.environment(\.colorScheme, scheme), "meeting-record-\(scheme)")
            for label in ["Record", "This Mac · 42 min", "Recording", "Recognizing speech",
                          "Couldn’t recognize speech", "Speech models are not ready", "Retry"] {
                XCTAssertTrue(states.contains(label), label)
            }
            let pause = RecordingTranscriptState(status: .recording, reason: "", paused: true, retry: {})
            let paused = try render(pause.frame(width: 668).environment(\.colorScheme, scheme), "transcript-paused-\(scheme)")
            XCTAssertTrue(paused.contains("Paused") && !paused.contains("Recording"), paused)
            let failure = RecordingTranscriptState(status: .failed, reason: "Couldn’t save the transcript in Meet",
                                                   failedUpdate: true, retry: {})
            let failed = try render(failure.frame(width: 668).environment(\.colorScheme, scheme), "sync-failed-\(scheme)")
            XCTAssertTrue(failed.contains("Couldn’t update recording"))
            XCTAssertTrue(failed.contains("Couldn’t save the transcript in Meet"))
            XCTAssertTrue(failed.contains("Retry"))
            XCTAssertFalse(failed.contains("recognize speech"))
        }
    }

    func testHomeHidesComingUpUntilFirstRefreshCompletesAndKeepsItOnLaterRefreshes() async throws {
        let now = calendarDate("2026-11-09T10:00:00Z"), meeting = calendarEvent("Standup", "2026-11-09T11:00:00Z", "2026-11-09T11:30:00Z")
        let feed = MeetModel(source: ImportSource([[]]), database: try MeetDatabase(url: nil), preferences: MemoryFeedPreferences(now))
        let cal = [MeetCalendar(id: "a", title: "Work", account: "Google")]
        func homeText(_ c: CalendarModel) throws -> String { try MeetUITestHelpers.renderedText(HomeScreen(model: feed, calendars: c).frame(width: 700, height: 400)) }
        func assertHidden(_ c: CalendarModel, _ label: String) throws {
            XCTAssertEqual(c.homeState, .loading, label)
            let text = try homeText(c)
            XCTAssertFalse(text.contains("Connect your calendar") || text.contains("No upcoming meetings") || text.contains("Coming up"), "\(label): \(text)")
        }
        for (access, fails, expected) in [(CalendarAccess.notDetermined, false, "Connect your calendar"), (.denied, false, "Calendar access is off"),
                                          (.restricted, false, "Calendar access is off"), (.writeOnly, false, "Calendar access is off"),
                                          (.fullAccess, false, "Standup"), (.fullAccess, true, "Cannot read calendars")] {
            let source = SuspendedAccessCalendarSource(access: access, calendars: cal, events: [meeting], holdAccess: true, failure: fails)
            let calendar = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
            let task = Task { await calendar.refresh() }
            for _ in 0..<200 where await !source.refreshStarted { await Task.yield() }
            try assertHidden(calendar, "\(access)")
            await source.finishRefresh(); await task.value
            XCTAssertTrue(try homeText(calendar).contains(expected), "\(access)")
        }
        let source = SuspendedAccessCalendarSource(access: .fullAccess, calendars: cal, events: [meeting], holdEvents: true)
        let calendar = CalendarModel(source: source, preferences: CalendarPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!), clock: FakeCalendarClock(now))
        let first = Task { await calendar.refresh() }
        for _ in 0..<200 where await !source.eventsStarted { await Task.yield() }
        XCTAssertEqual(calendar.access, .fullAccess); try assertHidden(calendar, "events")
        await source.finishEvents(); await first.value
        XCTAssertTrue(try homeText(calendar).contains("Standup"))
        await source.holdNextEventsRead()
        let second = Task { await calendar.refresh() }
        for _ in 0..<200 where await !source.eventsStarted { await Task.yield() }
        XCTAssertTrue(try homeText(calendar).contains("Standup"), "repeat refresh keeps Coming up")
        await source.finishEvents(); await second.value
    }
}
