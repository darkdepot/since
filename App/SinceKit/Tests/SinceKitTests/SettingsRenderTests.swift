import XCTest
import SwiftUI
import PDFKit
import WhisprModels
@testable import MeetKit

@MainActor final class SettingsRenderTests: XCTestCase {
    func testFirstCalendarRowHasInsetHalfPointTopDividerInBothThemes() async throws {
        let defaults = UserDefaults(suiteName: "test-settings-first-divider-" + UUID().uuidString)!
        let model = CalendarModel(source: FakeCalendarSource(calendars: [
            .init(id: "first", title: "Work", account: "Google")
        ]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(calendarDate("2026-10-19T12:00:00Z")))
        await model.refresh()
        for scheme in [ColorScheme.light, .dark] {
            let appearance = try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
            var result: Result<Void, Error>!
            appearance.performAsCurrentDrawingAppearance {
                result = Result {
                    let renderer = ImageRenderer(content: CalendarsScreen(model: model)
                        .padding(.top, 18).frame(width: 700).environment(\.colorScheme, scheme))
                    renderer.scale = 2
                    let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                    // Wonder: title 36 + gap 8 + subtitle 40 + gap 24,
                    // then account pt 14 + caption 18 + pb 8. First border starts at 148.
                    for (point, role) in [(CGPoint(x: 350, y: 148.25), MeetColor.borderSubtle),
                                          (CGPoint(x: 350, y: 147.25), .bgSurface),
                                          (CGPoint(x: 350, y: 149.25), .bgSurface),
                                          (CGPoint(x: 10, y: 148.25), .bgSurface)] {
                        let reference = ImageRenderer(content: Rectangle().fill(role.color)
                            .background(MeetColor.bgSurface.color).frame(width: 4, height: 4)
                            .environment(\.colorScheme, scheme))
                        reference.scale = 2
                        let swatch = NSBitmapImageRep(cgImage: try XCTUnwrap(reference.cgImage))
                        let expected = try XCTUnwrap(swatch.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
                        let actual = try XCTUnwrap(bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB))
                        for (value, target) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent],
                                                   [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
                            XCTAssertEqual(value, target, accuracy: 2.0 / 255, "\(scheme), \(point), \(role)")
                        }
                    }
                }
            }
            try result.get()
        }
    }

    func testSettingsCopyAndOpenMenusRenderInBothThemes() async throws {
        let now = calendarDate("2026-10-19T12:00:00Z")
        let defaults = UserDefaults(suiteName: "test-settings-render-" + UUID().uuidString)!
        let general = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        let calendars = CalendarModel(source: FakeCalendarSource(calendars: [
            .init(id: "work", title: "Work", account: "Google"), .init(id: "personal", title: "Personal", account: "Google")
        ]), preferences: CalendarPreferences(defaults: defaults), clock: FakeCalendarClock(now))
        await calendars.refresh()
        await calendars.setEnabled(false, id: "personal")
        for scheme in [ColorScheme.light, .dark] {
            let generalText = try render(MeetPage(kind: .settings) { GeneralScreen(model: general) }.frame(width: 900, height: 700), scheme, "general",
                textView: AnyView(GeneralScreen(model: general).padding(.top, 18).frame(width: 700)))
            XCTAssertFalse(generalText.contains("Make Meet feel"))
            XCTAssertTrue(generalText.contains("Since starts with your Mac and syncs in the background."))
            XCTAssertTrue(generalText.contains("Times and days follow the Mac’s time zone"))
            let calendarText = try render(MeetPage(kind: .settings) { CalendarsScreen(model: calendars) }.frame(width: 900, height: 700), scheme, "calendars",
                textView: AnyView(CalendarsScreen(model: calendars).padding(.top, 18).frame(width: 700)))
            XCTAssertTrue(calendarText.contains("Since uses the calendars from the Calendar app on this Mac."))
            XCTAssertTrue(calendarText.contains("To add another Google account, open System Settings › Internet Accounts."))
            XCTAssertTrue(calendarText.contains("Google")); XCTAssertTrue(calendarText.contains("Work")); XCTAssertTrue(calendarText.contains("Personal"))
            let formats = MeetTimeFormat.allCases.map { MeetTimeZoneOption(id: $0.rawValue, title: $0.rawValue) }
            _ = try render(MeetSettingsSelectMenu(selection: .constant("12-hour"), options: formats, width: 160, dismiss: {}), scheme, "time-format-open")
            let zones = Array(MeetTimeZoneOption.options(at: now).prefix(6))
            _ = try render(MeetSettingsSelectMenu(selection: .constant(""), options: zones, width: 320, dismiss: {}), scheme, "time-zone-open")
            let calendar = MeetRangeCalendar.make(timeZone: .gmt)
            _ = try render(MeetDateRangePicker(value: MeetDateRange(from: calendarDate("2026-09-01T00:00:00Z"), through: calendarDate("2026-10-19T00:00:00Z"), calendar: calendar), now: now, calendar: calendar, onApply: { _ in }, onCancel: {}), scheme, "plaud-period")
        }
    }

    func testRecordingShowsPermissionChangesProgressAndStorageWithoutOpeningSettings() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let suite = "RecordingRender-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reported = expectation(description: "download progress")
        let models = SpeechModels(inspect: { [] }, prepare: { report in
            await report("sample.bin", 42, 100)
            reported.fulfill()
            try await Task.sleep(for: .seconds(10))
        })
        let preferences = RecordingPreferences(defaults: defaults)
        preferences.outputUID = "speakers"
        let settings = RecordingSettings(root: root, preferences: preferences, models: models)
        await settings.measure()
        var devices = RecordingDevices(microphones: [.init(id: 3, uid: "mic", name: "Test microphone")],
                                       outputs: [.init(id: 8, uid: "speakers", name: "Test speakers")],
                                       microphoneAccess: .allowed, macAccess: 0)
        settings.refreshDevices(devices)
        var page: AnyView { AnyView(RecordingPane(model: settings).frame(width: 640)) }
        await models.check()
        for theme in [ColorScheme.light, .dark] {
            let ready = try renderedText(page, theme)
            for label in ["Meetings and calls", "Test microphone", "Test speakers", "Mac audio", "Allowed",
                          "Speech models", "Ready", "Recordings", "0 KB", "Meetings"] {
                XCTAssertTrue(ready.contains(label), label)
            }
            XCTAssertFalse(ready.contains("Zero KB"))
            XCTAssertFalse(ready.contains("Allow in System Settings"))
        }
        devices.macAccess = 1
        devices.microphoneAccess = .denied
        settings.refreshDevices(devices)
        let denied = try renderedText(page, .light)
        XCTAssertTrue(denied.contains("Mac audio access denied"))
        XCTAssertTrue(denied.contains("Microphone access denied"))
        XCTAssertTrue(denied.contains("Allow in System Settings"))
        XCTAssertFalse(denied.contains("Allowed"))
        XCTAssertEqual(RecordingScreen.macSettings.query, "Privacy_ScreenCapture")
        XCTAssertEqual(RecordingScreen.microphoneSettings.query, "Privacy_Microphone")
        devices.macAccess = nil
        devices.microphoneAccess = .allowed
        settings.refreshDevices(devices)
        let download = try XCTUnwrap(models.prepare())
        defer { models.cancel() }
        await fulfillment(of: [reported], timeout: 2)
        let preparing = try renderedText(page, .light)
        XCTAssertTrue(preparing.contains("Allow in System Settings"))
        XCTAssertTrue(preparing.contains("42%"))
        XCTAssertFalse(preparing.contains("Ready"))
        models.cancel()
        await download.value
        devices.macAccess = 0
        settings.refreshDevices(devices)
        let restored = try renderedText(page, .dark)
        XCTAssertTrue(restored.contains("Allowed"))
        XCTAssertTrue(restored.contains("Preparation cancelled"))
        XCTAssertTrue(restored.contains("Try again"))
    }

    func testPromiseStatusesCopyOmitsLinearInBothThemes() throws {
        let promises = PromisesPreview.model()
        let screen = AnyView(PromiseStatusesSettingsScreen(promises: promises).frame(width: 640))
        let expected = "Drag to reorder within a stage."
        for theme in [ColorScheme.light, .dark] {
            let text = try renderedText(screen, theme)
            XCTAssertTrue(text.contains(expected), "Missing updated Promise statuses copy in \(theme): \(text)")
            XCTAssertFalse(text.contains("Statuses are grouped by stage."), "Old repeated copy must be removed in \(theme): \(text)")
            XCTAssertFalse(text.contains("Linear"), "Promise statuses copy must not mention Linear in \(theme): \(text)")
        }
    }

    func testStatusRenameFailureRendersSingleErrorUnderItsRowInFirstGroup() throws {
        let promises = PromisesPreview.model()
        XCTAssertFalse(promises.renameStatus("new", to: "Backlog"))
        let expectedError = try XCTUnwrap(promises.statusError)
        for theme in [ColorScheme.light, .dark] {
            var frames: [String: CGRect] = [:]
            let measured = PromiseStatusesSettingsScreen(promises: promises)
                .frame(width: 640)
                .environment(\.meetNativeControls, false)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .environment(\.colorScheme, theme)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let text = try renderedText(AnyView(measured), theme)
            let occurrences = text.components(separatedBy: expectedError).count - 1
            XCTAssertEqual(occurrences, 1, "Rename error must appear exactly once in \(theme): \(text)")
            let row = try XCTUnwrap(frames["status-row-new"], "Missing first-group row in \(theme)")
            let error = try XCTUnwrap(frames["status-rename-error-new"], "Missing inline error under row in \(theme)")
            let backlogStage = try XCTUnwrap(frames["status-stage-backlog"], "Missing second stage in \(theme)")
            XCTAssertGreaterThanOrEqual(error.minY, row.maxY - 0.5, "Error must sit below its row in \(theme)")
            XCTAssertLessThanOrEqual(error.maxY, backlogStage.minY + 0.5, "Error must stay in the first group in \(theme)")
            XCTAssertNil(frames["status-page-error"], "Page-bottom error must stay hidden during row rename refusal in \(theme)")
        }
    }

    func testLabelRenameFailureRendersSingleErrorUnderItsRow() throws {
        let companies = CompaniesPreview.model()
        let first = try XCTUnwrap(companies.labels.first)
        let second = try XCTUnwrap(companies.labels.dropFirst().first)
        XCTAssertFalse(companies.renameLabel(first.id, to: second.name))
        let expectedError = try XCTUnwrap(companies.editError)
        for theme in [ColorScheme.light, .dark] {
            var frames: [String: CGRect] = [:]
            let measured = LabelsSettingsScreen(companies: companies)
                .frame(width: 640)
                .environment(\.meetNativeControls, false)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .environment(\.colorScheme, theme)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { frames = anchors.mapValues { proxy[$0] } }()
                        Color.clear
                    }
                }
            let text = try renderedText(AnyView(measured), theme)
            let occurrences = text.components(separatedBy: expectedError).count - 1
            XCTAssertEqual(occurrences, 1, "Label rename error must appear exactly once in \(theme): \(text)")
            let row = try XCTUnwrap(frames["label-row-" + first.name.lowercased()])
            let error = try XCTUnwrap(frames["label-rename-error-" + first.name.lowercased()])
            let nextRow = try XCTUnwrap(frames["label-row-" + second.name.lowercased()])
            XCTAssertGreaterThanOrEqual(error.minY, row.maxY - 0.5)
            XCTAssertLessThanOrEqual(error.maxY, nextRow.minY + 0.5)
        }
    }

    func testStorageScreenShowsZeroKBForEmptyDatabase() throws {
        let screen = AnyView(MeetSettingsRow(title: "Size", detail: StorageUsage.text(0)) { EmptyView() }.frame(width: 640))
        for theme in [ColorScheme.light, .dark] {
            let text = try renderedText(screen, theme)
            XCTAssertTrue(text.contains("0 KB"), "Expected 0 KB in \(theme): \(text)")
            XCTAssertFalse(text.contains("Zero KB"), "Zero KB must not appear in \(theme): \(text)")
        }
    }

    func testControlsKeepApprovedSizesAndHomeTitleStartsAtSamePosition() throws {
        let formats = MeetTimeFormat.allCases.map { MeetTimeZoneOption(id: $0.rawValue, title: $0.rawValue) }
        let select = ImageRenderer(content: MeetSelectValue(selection: .constant("24-hour"), options: formats, label: "Time format"))
        XCTAssertEqual(try XCTUnwrap(select.cgImage).height, 36)
        let appearance = ImageRenderer(content: MeetAppearanceControl(selection: .constant(.system)))
        XCTAssertEqual(try XCTUnwrap(appearance.cgImage).height, 36)
        for time in ["23:59", "11:59 PM"] {
            var titleFrame = CGRect.zero
            let view = MeetNoteRow(title: "Same title", time: time).frame(width: 700)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { titleFrame = anchors["note-row-title"].map { proxy[$0] } ?? .zero }()
                        Color.clear
                    }
                }
            XCTAssertNotNil(ImageRenderer(content: view).cgImage)
            XCTAssertEqual(titleFrame.minX, 30, accuracy: 0.01) // Bare 20 pt slot + 10 pt gap.
        }
    }

    func testMonthEndBandHasRoundCapAndMiddleDaysFillCellEdges() throws {
        let calendar = MeetRangeCalendar.make(timeZone: .gmt)
        let range = MeetDateRange(from: calendarDate("2026-09-01T00:00:00Z"), through: calendarDate("2026-11-05T00:00:00Z"), calendar: calendar)
        for (date, column, rounded) in [("2026-10-31T00:00:00Z", 5, true), ("2026-10-27T00:00:00Z", 1, false)] {
            let view = MeetCalendarDay(date: calendarDate(date), range: range, calendar: calendar, column: column, today: range.from, action: {})
                .background(MeetColor.glassSheet.color).environment(\.colorScheme, .dark)
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
            let corner = try XCTUnwrap(bitmap.colorAt(x: 31, y: 0))
            let middle = try XCTUnwrap(bitmap.colorAt(x: 31, y: 16))
            XCTAssertEqual(corner == middle, !rounded)
        }
    }

    private func render<V: View>(_ view: V, _ scheme: ColorScheme, _ name: String, textView: AnyView? = nil) throws -> String {
        let host = NSHostingView(rootView: view.background(MeetColor.bgMain.color).environment(\.colorScheme, scheme).environment(\.meetNativeControls, false))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        var colors = Set<String>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                if let color = bitmap.colorAt(x: x, y: y) { colors.insert(color.description) }
            }
        }
        XCTAssertGreaterThan(colors.count, 10, "\(name) must contain rendered controls and text")
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("settings-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("\(name)-\(scheme).png"))
        // ImageRenderer omits ScrollView contents. Text assertions use the same
        // settings content outside its scrolling page; screenshots use NSHostingView.
        guard let textView else { return "" }
        return try renderedText(textView, scheme)
    }

    private func renderedText(_ textView: AnyView, _ scheme: ColorScheme) throws -> String {
        let renderer = ImageRenderer(content: textView.environment(\.colorScheme, scheme))
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        renderer.render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        return try XCTUnwrap(PDFDocument(data: data as Data)?.string)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    func testSettingsPagesShareWidthHeaderAndGroupAlignmentInMeetPage() throws {
        let suite = "test-settings-layout-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let general = GeneralSettingsModel(defaults: defaults, login: FakeLoginController())
        let recording = RecordingSettings(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                          preferences: RecordingPreferences(defaults: defaults),
                                          models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        recording.refreshDevices(.init(microphones: [.init(id: 1, uid: "mic-1", name: "Built-in Mic")],
                                       outputs: [.init(id: 2, uid: "out-1", name: "Built-in Output")],
                                       microphoneAccess: .allowed, macAccess: 0))
        let cases: [(name: String, title: String, group: String?, detail: String?, scanY: Int, view: AnyView)] = [
            ("General", "General", nil, nil, 130, AnyView(GeneralScreen(model: general))),
            ("Recording", "Recording", "Meetings and calls", nil, 160, AnyView(RecordingPane(model: recording).padding(.top, MeetSettingsMetrics.top - MeetLayout.pageTop))),
            ("Promise statuses", "Promise statuses", "Triage", "Drag to reorder within a stage.", 200, AnyView(PromiseStatusesSettingsScreen(promises: PromisesPreview.model()))),
            ("Spaces", "Spaces", "Sidebar order", "Drag to reorder.", 200, AnyView(SpacesSettingsScreen(spaces: SpacesPreview.model()))),
            ("Labels", "Labels", nil, "Labels you put on people", 200, AnyView(LabelsSettingsScreen(companies: CompaniesPreview.model()))),
        ]
        var titles: [String: CGRect] = [:], details: [String: CGRect] = [:], cards: [String: (Int, Int)] = [:], shellTitles: Set<String> = []
        for item in cases {
            var frames: [String: CGRect] = [:]
            let host = NSHostingView(rootView: MeetPage(kind: .settings) { item.view }
                .frame(width: 1100, height: 800).background(MeetColor.bgMain.color)
                .environment(\.colorScheme, .light).environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { a in GeometryReader { p in let _ = { frames = a.mapValues { p[$0] } }(); Color.clear } })
            host.appearance = NSAppearance(named: .aqua); host.frame = CGRect(x: 0, y: 0, width: 1100, height: 800); host.layoutSubtreeIfNeeded()
            if frames["settings-page-title"] != nil { shellTitles.insert(item.name) }
            let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let bg = try XCTUnwrap(bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB))
            let xs = (0..<bitmap.pixelsWide).filter { x in
                guard let c = bitmap.colorAt(x: x, y: item.scanY)?.usingColorSpace(.sRGB) else { return false }
                return abs(c.redComponent - bg.redComponent) + abs(c.greenComponent - bg.greenComponent) + abs(c.blueComponent - bg.blueComponent) > 0.015
            }
            let minX = try XCTUnwrap(xs.first), maxX = try XCTUnwrap(xs.last)
            cards[item.name] = (minX, maxX - minX + 1)

            let pdfData = NSMutableData()
            let column = item.view.frame(maxWidth: MeetLayout.content, alignment: .leading).padding(.horizontal, MeetLayout.pageGutter)
                .padding(.vertical, MeetLayout.pageTop).frame(width: 1100, alignment: .top)
                .environment(\.colorScheme, .light).environment(\.meetNativeControls, false)
            ImageRenderer(content: column).render { size, draw in
                var bounds = CGRect(origin: .zero, size: size)
                let ctx = CGContext(consumer: CGDataConsumer(data: pdfData)!, mediaBox: &bounds, nil)!
                ctx.beginPDFPage(nil); draw(ctx); ctx.endPDFPage(); ctx.closePDF()
            }
            let pdf = try XCTUnwrap(PDFDocument(data: pdfData as Data)), page = try XCTUnwrap(pdf.page(at: 0)), h = page.bounds(for: .mediaBox).height
            func topRect(_ s: String) throws -> CGRect {
                let r = try XCTUnwrap(pdf.findString(s, withOptions: []).first?.bounds(for: page), "Missing '\(s)' on \(item.name)")
                return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
            }
            let titleRect = try topRect(item.title)
            titles[item.name] = titleRect
            if let group = item.group { XCTAssertEqual(try topRect(group).minX, titleRect.minX, accuracy: 1.0, item.name) }
            if let detail = item.detail { details[item.name] = try topRect(detail) }
        }
        let refTitle = try XCTUnwrap(titles["General"]), refCard = try XCTUnwrap(cards["General"])
        for name in ["Recording", "Promise statuses", "Spaces"] {
            XCTAssertTrue(shellTitles.contains(name), "\(name) must use MeetSettingsPageHeader")
            let t = try XCTUnwrap(titles[name]), c = try XCTUnwrap(cards[name])
            XCTAssertEqual(t.minX, refTitle.minX, accuracy: 1.0, name); XCTAssertEqual(t.minY, refTitle.minY, accuracy: 1.0, name)
            XCTAssertEqual(Double(c.0), Double(refCard.0), accuracy: 2.0, name); XCTAssertEqual(Double(c.1), Double(refCard.1), accuracy: 2.0, name)
        }
        let labelsDetail = try XCTUnwrap(details["Labels"])
        for name in ["Promise statuses", "Spaces"] { XCTAssertEqual(try XCTUnwrap(details[name]).minY, labelsDetail.minY, accuracy: 1.0, name) }
    }

    func testCardDividerRendersBetweenRowsAtScale1And2InBothThemes() throws {
        for scheme in [ColorScheme.light, .dark] {
            var result: Result<Void, Error>!
            try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
                result = Result {
                    for scale: CGFloat in [1, 2] {
                        for rowHeight: CGFloat in [40, 40.5] {
                            let renderer = ImageRenderer(content: MeetSettingsCard {
                                ForEach(0..<3, id: \.self) { i in if i > 0 { MeetCardDivider() }; Color.clear.frame(height: rowHeight) }
                            }.frame(width: 200).environment(\.colorScheme, scheme))
                            renderer.scale = scale
                            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                            let surface = try XCTUnwrap(bitmap.colorAt(x: Int(10 * scale), y: Int(20 * scale))?.usingColorSpace(.sRGB))
                            let dividerH = 1 / scale
                            for i in 1..<3 {
                                let yPx = Int(((CGFloat(i) * rowHeight + CGFloat(i - 1) * dividerH + dividerH / 2) * scale).rounded(.down))
                                let found = (max(0, yPx - 1)...min(bitmap.pixelsHigh - 1, yPx + 1)).contains { y in
                                    guard let c = bitmap.colorAt(x: Int(100 * scale), y: y)?.usingColorSpace(.sRGB) else { return false }
                                    return abs(c.redComponent - surface.redComponent) + abs(c.greenComponent - surface.greenComponent) + abs(c.blueComponent - surface.blueComponent) > 0.015
                                }
                                XCTAssertTrue(found, "Missing divider #\(i) at scale=\(scale) rowHeight=\(rowHeight) scheme=\(scheme)")
                            }
                        }
                    }
                }
            }
            try result.get()
        }
    }

    func testSpeechModelsOmitsFilenamesAndRecordingPickersCoverAllCases() async throws {
        let suite = "test-settings-recording-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = "coremldata.bin"
        let models = SpeechModels(inspect: { ["Speech recognition · \(file) is missing"] },
                                  prepare: { _ in throw ModelPreparationError.integrity("/tmp/models/\(file)") })
        let prefs = RecordingPreferences(defaults: defaults)
        let settings = RecordingSettings(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                         preferences: prefs, models: models)
        await models.check()
        let missingText = try renderedText(AnyView(RecordingPane(model: settings).frame(width: 805)), .light)
        XCTAssertTrue(missingText.contains("Models unavailable"), missingText); XCTAssertFalse(missingText.contains(file), missingText)
        await models.prepare()?.value
        let damagedText = try renderedText(AnyView(RecordingPane(model: settings).frame(width: 805)), .dark)
        XCTAssertTrue(damagedText.contains("Damaged download"), damagedText); XCTAssertFalse(damagedText.contains(file), damagedText)

        let longName = "Studio Display Audio Interface With Extended Channel Description 0123456789"
        let missingUID = "usb-disconnected-uid-999"
        let mic = RecordingDevices.Device(id: 1, uid: "mic-uid-1", name: "Built-in Mic")
        let out = RecordingDevices.Device(id: 2, uid: "out-uid-2", name: "Desk Speakers")
        let longOut = RecordingDevices.Device(id: 3, uid: "out-uid-long", name: longName)
        let cases: [(String, [RecordingDevices.Device], [RecordingDevices.Device], String?, String?, [String], [String])] = [
            ("selected", [mic], [out], mic.uid, out.uid, ["Built-in Mic", "Desk Speakers"], [mic.uid, out.uid]),
            ("default-output", [mic], [out], mic.uid, nil, ["Built-in Mic", "System default"], [mic.uid, out.uid]),
            ("missing-selected", [mic], [out], missingUID, missingUID, ["Unavailable", "Microphone unavailable", "Output unavailable"], [missingUID]),
            ("empty-mics", [], [out], nil, nil, ["Unavailable", "Microphone unavailable", "System default"], [out.uid]),
            ("long-name", [mic], [longOut], mic.uid, longOut.uid, ["Built-in Mic"], [longOut.uid]),
        ]
        for (name, mics, outs, micUID, outUID, expect, forbid) in cases {
            prefs.microphoneUID = micUID; prefs.outputUID = outUID
            let ready = RecordingSettings(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                          preferences: prefs, models: SpeechModels(inspect: { [] }, prepare: { _ in }))
            await ready.models.check()
            ready.refreshDevices(.init(microphones: mics, outputs: outs, microphoneAccess: .allowed, macAccess: 0))
            let text = try renderedText(AnyView(RecordingPane(model: ready).frame(width: 805)), .light)
            for v in expect { XCTAssertTrue(text.contains(v), "\(name): missing \(v) in \(text)") }
            for v in forbid { XCTAssertFalse(text.contains(v), "\(name): leaked \(v) in \(text)") }
            XCTAssertFalse(text.contains("Speech is recognized on this Mac"), name)
        }
        let longImg = try XCTUnwrap(ImageRenderer(content: MeetSelectValue(selection: .constant(longOut.uid),
            options: [.init(id: longOut.uid, title: longName)], label: "Output", menuWidth: MeetSelectMetrics.timeZoneWidth)).cgImage)
        XCTAssertLessThanOrEqual(longImg.width, Int(MeetSelectMetrics.timeZoneWidth)); XCTAssertEqual(longImg.height, Int(MeetSize.controlMd))
        let (window, host) = MeetUITestHelpers.mount(VStack {
            MeetSelectValue(selection: .constant(""), options: [], label: "Microphone")
            MeetSelectValue(selection: .constant(longOut.uid), options: [.init(id: longOut.uid, title: longName)], label: "Output")
        }, width: 360, height: 100)
        let prevAX = NSApp.value(forKey: "accessibilityEnhancedUserInterface")
        defer { NSApp.setValue(prevAX, forKey: "accessibilityEnhancedUserInterface"); window.close() }
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        window.orderFront(nil); window.displayIfNeeded(); host.displayIfNeeded()
        await MeetUITestHelpers.settle(host)
        let emptyBtn = try XCTUnwrap(axButton(in: host, label: "Microphone"))
        XCTAssertEqual(emptyBtn.value(forKey: "accessibilityValue") as? String, "Unavailable")
        XCTAssertEqual(emptyBtn.value(forKey: "accessibilityEnabled") as? Bool, false)
        let longBtn = try XCTUnwrap(axButton(in: host, label: "Output"))
        XCTAssertEqual(longBtn.value(forKey: "accessibilityValue") as? String, longName)
        let model = try await MeetUITestHelpers.signedInModel()
        XCTAssertFalse(try renderedText(AnyView(StorageScreen(model: model).frame(width: 805)), .light).contains("Notes are stored in Meet on this Mac."))
        XCTAssertFalse(try renderedText(AnyView(PlaudScreen(model: model).frame(width: 805)), .light).contains("New recordings from Plaud appear in Meet on their own."))
        let spacesText = try renderedText(AnyView(SpacesSettingsScreen(spaces: SpacesPreview.model()).frame(width: 805)), .light)
        XCTAssertTrue(spacesText.contains("Drag to reorder.")); XCTAssertFalse(spacesText.contains("Spaces show in the sidebar in this order"))
    }

    func testSelectValueStaysClosedAfterOptionsDisappearAndReturn() async throws {
        let state = SelectValueProbeState()
        let (window, host) = MeetUITestHelpers.makeWindow(rootView: SelectValueProbeView(state: state).frame(width: 240, height: 80), width: 240, height: 80)
        let prevAX = NSApp.value(forKey: "accessibilityEnhancedUserInterface")
        defer { NSApp.setValue(prevAX, forKey: "accessibilityEnhancedUserInterface"); MeetUITestHelpers.tearDownWindow(window) }
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        window.displayIfNeeded(); host.displayIfNeeded(); await MeetUITestHelpers.settle(host)
        func press() throws { _ = try XCTUnwrap(axButton(in: host, label: "Microphone")).perform(NSSelectorFromString("accessibilityPerformPress")) }
        try press(); await MeetUITestHelpers.settle(host)
        XCTAssertTrue(MeetOpenPopovers.hasOpenPopover(in: window), "Click opens menu")
        state.options = []; await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.15)
        XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window), "Empty options close menu")
        state.options = [MeetTimeZoneOption(id: "mic-1", title: "External Mic")]
        await MeetUITestHelpers.settle(host); MeetUITestHelpers.drain(0.15)
        XCTAssertFalse(MeetOpenPopovers.hasOpenPopover(in: window), "Returning options must not reopen menu")
        try press(); await MeetUITestHelpers.settle(host)
        XCTAssertTrue(MeetOpenPopovers.hasOpenPopover(in: window), "Clicking opens menu again")
    }

    private func axButton(in root: NSObject, label: String) -> NSObject? {
        if (root.value(forKey: "accessibilityRole") as? String) == NSAccessibility.Role.button.rawValue,
           (root.value(forKey: "accessibilityLabel") as? String) == label { return root }
        return ((root.value(forKey: "accessibilityChildren") as? [NSObject]) ?? []).lazy.compactMap { self.axButton(in: $0, label: label) }.first
    }
}

@MainActor @Observable private final class SelectValueProbeState {
    var selection = "mic-1"; var options = [MeetTimeZoneOption(id: "mic-1", title: "External Mic")]
}
private struct SelectValueProbeView: View {
    @Bindable var state: SelectValueProbeState
    var body: some View { MeetSelectValue(selection: $state.selection, options: state.options, label: "Microphone") }
}

// Notifications sit between the call sources and this Mac, with shared rows and toggles.
extension SettingsRenderTests {
    func testRecordingPageNotificationsGroupInLightAndDark() throws {
        let suite = "test-settings-storage-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = RecordingPreferences(defaults: defaults)
        let settings = RecordingSettings(root: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
                                         preferences: prefs, models: SpeechModels(inspect: { [] }, prepare: { _ in }))
        settings.refreshDevices(.init(microphones: [.init(id: 1, uid: "mic-1", name: "Built-in Mic")],
                                      outputs: [.init(id: 2, uid: "out-1", name: "Built-in Output")],
                                      microphoneAccess: .allowed, macAccess: 0))
        let directory = FileManager.default.temporaryDirectory.appending(path: "settings-storage-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let order = ["Meetings and calls", "Mac audio", "Notifications",
                     "Meeting reminders", "1 minute before a meeting starts",
                     "Call detection", "Offers to record when a call starts",
                     "Stop automatically", "When a call ends or after 10 minutes of silence", "On this Mac"]
        for scheme in [ColorScheme.light, .dark] {
            let text = try renderedText(AnyView(RecordingPane(model: settings).frame(width: 805)), scheme)
            var cursor = text.startIndex
            for label in order {
                let found = try XCTUnwrap(text.range(of: label, range: cursor..<text.endIndex), "\(scheme): \(label) in \(text)")
                cursor = found.upperBound
            }
            prefs.stopAutomatically = true
            let allOn = try toggleInk(settings, scheme, saveAs: directory.appending(path: "recording-\(scheme).png"))
            prefs.stopAutomatically = false
            let oneOff = try toggleInk(settings, scheme, saveAs: directory.appending(path: "recording-stop-off-\(scheme).png"))
            prefs.stopAutomatically = true
            XCTAssertGreaterThan(oneOff, 0, "\(scheme)")
            // One of three switches loses its on colour.
            XCTAssertEqual(Double(oneOff) / Double(allOn), 2.0 / 3.0, accuracy: 0.05, "\(scheme)")
        }
    }

    private func toggleInk(_ settings: RecordingSettings, _ scheme: ColorScheme, saveAs url: URL) throws -> Int {
        func bitmap(_ view: some View) throws -> NSBitmapImageRep {
            let host = NSHostingView(rootView: AnyView(view.environment(\.colorScheme, scheme).environment(\.meetNativeControls, false)))
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        let swatch = try bitmap(Rectangle().fill(MeetColor.toggleOn.color).frame(width: 4, height: 4))
        let on = try XCTUnwrap(swatch.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
        let page = try bitmap(RecordingPane(model: settings).frame(width: 805).padding(MeetSpace.s300)
            .background(MeetColor.bgMain.color))
        try XCTUnwrap(page.representation(using: .png, properties: [:])).write(to: url)
        var count = 0
        for y in 0..<page.pixelsHigh {
            for x in 0..<page.pixelsWide {
                guard let color = page.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if abs(color.redComponent - on.redComponent) + abs(color.greenComponent - on.greenComponent)
                    + abs(color.blueComponent - on.blueComponent) < 0.02 { count += 1 }
            }
        }
        return count
    }
}
