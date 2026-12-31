import XCTest
import SwiftUI
import AppKit
import PDFKit
import CryptoKit
import GRDB
@testable import MeetKit

@MainActor final class MeetingRenderTests: XCTestCase {
    let now = calendarDate("2026-11-10T12:00:00Z")
    func testEveryMeetingComponentStateRendersInBothThemes() throws {
        let samples = MeetComponentSamples.meetingSamples
        XCTAssertEqual(Set(samples.map(\.family)), ["Avatar Stack", "Option", "Meeting Picker", "Empty State"])
        for scheme in [ColorScheme.light, .dark] {
            for sample in samples {
                let (_, png) = try render(sample.view.environment(\.meetNativeControls,false).environment(\.colorScheme,scheme), sample.id.replacingOccurrences(of:"/",with:"-") + "-\(scheme)")
                XCTAssertGreaterThan(png.count,100)
            }
        }
    }
    func testHomeAndNoteStatesRenderMeetingPropertiesAndRealEmptyAction() async throws {
        let db = try MeetDatabase(url:nil)
        let event = meetingEvent("Утренняя планёрка",now.addingTimeInterval(-7200))
        let empty = meetingEvent("Providers",now.addingTimeInterval(-14400))
        let source = MeetingTestSource([event,empty])
        let defaults = UserDefaults(suiteName:UUID().uuidString)!
        let calendars = CalendarModel(source:source,preferences:CalendarPreferences(defaults:defaults),clock:FakeCalendarClock(now))
        let model = MeetModel(source:ImportSource([[]]),database:db,preferences:MemoryFeedPreferences(now.addingTimeInterval(-86_400)),timeZone:.gmt,now:{self.now})
        model.configureMeetings(calendars)
        let linked = try XCTUnwrap(db.save(recording:PlaudRecording(id:"linked",name:"Plaud title",start:event.start.addingTimeInterval(1260),duration:1200),transcript:"Readable transcript"))
        let plain = try XCTUnwrap(db.save(recording:PlaudRecording(id:"plain",name:"No calendar",start:now.addingTimeInterval(-3600),duration:1200),transcript:"Plain transcript"))
        await model.reconcileMeetings()
        await eventually { model.feedItems.count == 3 }
        for scheme in [ColorScheme.light,.dark] {
            let home = try render(HomeScreen(model:model).frame(width:700).environment(\.colorScheme,scheme),"home-\(scheme)").0
            XCTAssertTrue(home.contains("Утренняя планёрка"));XCTAssertTrue(home.contains("Providers"));XCTAssertTrue(home.contains("No calendar"))
            XCTAssertFalse(home.contains("No recording"));XCTAssertFalse(home.contains("Plaud title"));XCTAssertFalse(home.contains("Ellen"))
            for (id,expected) in [(linked.id,"Утренняя планёрка"),(plain.id,"No meeting"),(MeetMeeting(event:empty).id,"No recording for this meeting")] {
                model.selectedID=id
                let item=try XCTUnwrap(model.selectedNote)
                let text=try render(NoteScreen(model:model,note:item).frame(width:700).environment(\.colorScheme,scheme),"note-\(id)-\(scheme)").0
                    + " " + render(NotePageScreen(model:model,note:item).sidebar.environment(\.colorScheme,scheme),"sidebar-\(id)-\(scheme)").0
                XCTAssertTrue(text.contains(expected),text)
                if id == MeetMeeting(event:empty).id {
                    XCTAssertTrue(text.contains("Attach recording"));XCTAssertTrue(text.contains("starts around 08:00"), text);XCTAssertFalse(text.contains("Transcript is processing"))
                }
                if id == linked.id { XCTAssertTrue(text.contains("Nov 10 · 10:00 – 11:00"), text);XCTAssertTrue(text.contains("Ellen Parker"), text);XCTAssertFalse(text.contains("Tue")) }
            }
            model.selectedID=plain.id;model.openMeetingPicker()
            await eventually{!model.pickerEvents.isEmpty}
            let picker=try render(NotePickerScreen(model:model).environment(\.meetNativeControls,false).environment(\.colorScheme,scheme),"picker-\(scheme)").0
            XCTAssertTrue(picker.contains("Find a meeting"), picker)
            XCTAssertTrue(model.filteredMeetingOptions.contains { $0.title == "Утренняя планёрка" })
            // SwiftUI ScrollView text is rasterized in PDF. Compare its actual native pixels with an empty list.
            let populated = try nativePickerPixels(model, scheme: scheme)
            model.pickerQuery = "no-such-meeting"
            let empty = try nativePickerPixels(model, scheme: scheme)
            XCTAssertNotEqual(populated, empty)
            model.closeNotePicker()
        }
    }
    func testParticipantsAlwaysUseAvatars() throws {
        for scheme in [ColorScheme.light,.dark] {
            let one=try render(MeetAvatarStack(names:["Ellen Parker"]).environment(\.colorScheme,scheme),"one-\(scheme)").0
            XCTAssertFalse(one.contains("Ellen Parker")); XCTAssertTrue(one.contains("E")); XCTAssertFalse(one.contains("EP"))
            let multiple=try render(MeetAvatarStack(names:["Ellen Parker","Robin Montgomery"]).environment(\.colorScheme,scheme),"multiple-\(scheme)").0
            XCTAssertFalse(multiple.contains("Ellen Parker"));XCTAssertFalse(multiple.contains("Robin Montgomery"))
        }
    }
    func testNewScreensUseTokensAndApprovedHomeRowAndTileBytes() throws {
        let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        for name in ["Screens/NoteScreen.swift","Screens/HomeScreen.swift"] {
            let source=try String(contentsOf:root.appendingPathComponent(name))
            for literal in [#"Color\("#, #"\.system\("#, #"\.font\("#, #"Image\(systemName:"#, #"(?:spacing:|\.padding\([^,]*,|\.frame\((?:width|height):)\s*[1-9]"#] {
                XCTAssertNil(source.range(of:literal,options:.regularExpression),name + " " + literal)
            }
        }
        let rows = try String(contentsOf: root.appendingPathComponent("DesignSystem/IdentityRows.swift"))
        for (start, end, expected) in [
            ("struct MeetTile: View {", "enum MeetAvatarTone", "9ad8a1595d4a3a672500c4233a8559957c5d2b4b6ea033f311423ee2c298bf02"),
            // HomeFeed271Tests checks the rendered feed row contract.
            // Feed person avatars: linked people by id over the row; FeedPersonAvatarsTests checks it.
            // Feed row shows the space label left of the avatars, and a recording without a
            // calendar meeting draws the waveform; SpacesUITests checks both.
            // A recording's length appears after the title when its meeting has several recordings.
            // One trimmed VoiceOver label for the row; the drawing is unchanged.
            // The label joins through the shared `MeetSpoken`; the drawing is unchanged.
            // No 420 pt title cap; person, company and space pages draw this row with a summary under
            // the title and their own people; PageEdges336Tests checks the home row is unchanged otherwise.
            // Stable accessibility identifier for UI verification; the drawing is unchanged.
            ("struct MeetNoteRow: View {", "struct MeetGroupLabel", "f8092afa0bbc6f62fa7c9f521fc2a78fe3bf032cd95c6c941c4728f499521f77")
        ] {
            let lower = try XCTUnwrap(rows.range(of: start)?.lowerBound)
            let upper = try XCTUnwrap(rows.range(of: end)?.lowerBound)
            XCTAssertEqual(SHA256.hash(data: Data(rows[lower..<upper].utf8)).map { String(format: "%02x", $0) }.joined(), expected)
        }
        let components=try String(contentsOf:root.appendingPathComponent("DesignSystem/MeetingComponents.swift"))
        XCTAssertFalse(components.contains(".check"));XCTAssertTrue(components.contains("MeetColor.accentTint"));XCTAssertTrue(components.contains("MeetColor.bgActive"))
    }
    func testAvatarDisksReachTheirEdgesAndOverlapWithoutRingsInBothThemes() throws {
        let names = ["Ellen Parker", "Robin Montgomery"]
        for scheme in [ColorScheme.light, .dark] {
            let shot = try measured(MeetAvatarStack(names: names), scheme)
            let first = try bounds("avatar-0", shot), second = try bounds("avatar-1", shot)
            XCTAssertEqual(first.size, CGSize(width: 22, height: 22))
            XCTAssertEqual(second.size, CGSize(width: 22, height: 22))
            XCTAssertEqual(first.maxX - second.minX, 6, accuracy: 0.01)
            for offset in [-3.0, 0, 3.0] {
                // Inside the disk but within the old 2 pt inner ring, away from the initials.
                try assertPalettePixel(shot, .init(x: first.minX + 1.25, y: first.midY + offset), names[0])
                try assertPalettePixel(shot, .init(x: second.minX + 1.25, y: second.midY + offset), names[1])
                try assertPalettePixel(shot, .init(x: second.maxX - 1.25, y: second.midY + offset), names[1])
            }
        }
    }
    func testNoteSidebarMatchesWonderPropertiesAndParticipantsCards() throws {
        for scheme in [ColorScheme.light, .dark] {
            for names in [[], ["Ellen Parker"], ["Ellen Parker", "Robin Montgomery"]] {
                let event = CalendarEvent(calendarItemExternalID: "Quarry", calendarID: "a", title: "Quarry", start: now, end: now.addingTimeInterval(3600), attendees: names)
                let shot = try measured(MeetNoteSidebar(date: "Nov 10 · 10:00 – 11:00", meeting: MeetMeeting(event: event), recordingLength: "36 min", participants: names), scheme)
                let sidebar = try bounds("note-sidebar", shot), card = try bounds("sidebar-properties", shot)
                let date = try bounds("sidebar-date", shot), eventRow = try bounds("sidebar-event", shot), recording = try bounds("sidebar-recording", shot)
                XCTAssertEqual(sidebar.width, 388, accuracy: 0.01)
                XCTAssertEqual(card.width, 388, accuracy: 0.01)
                XCTAssertEqual(date.minY - card.minY, 4 + 32, accuracy: 0.01)
                XCTAssertEqual([date.height, eventRow.height, recording.height], [32, 32, 32])
                XCTAssertEqual(eventRow.minY, date.maxY, accuracy: 0.01)
                XCTAssertEqual(card.maxY - recording.maxY, 6, accuracy: 0.01)
                XCTAssertNil(shot.frames["note-details"])
                if names.isEmpty {
                    XCTAssertNil(shot.frames["sidebar-participants"])
                } else {
                    let people = try bounds("sidebar-participants", shot)
                    XCTAssertEqual(people.minY - card.maxY, 12, accuracy: 0.01)
                    XCTAssertEqual(people.height, 4 + 32 + 32 * CGFloat(names.count) + 6, accuracy: 0.01)
                }
            }
        }
        let empty = try measured(MeetNoteSidebar(date: "Nov 10"), .dark)
        XCTAssertNil(empty.frames["sidebar-recording"])
        XCTAssertNil(empty.frames["sidebar-participants"])
        XCTAssertNotNil(empty.frames["sidebar-event"])
    }
    func testNoteSidebarRendersOwnAndPlaudRecordingsWithOwnFirstInBothThemes() throws {
        let ownID = UUID(), plaudID = UUID()
        let event = CalendarEvent(calendarItemExternalID: "Sync", calendarID: "a", title: "Weekly Sync", start: now, end: now.addingTimeInterval(3600), attendees: ["Ellen Parker"])
        for viewingOwn in [true, false] {
            var opened: [UUID] = []
            let recordings = [
                MeetSidebarRecording(id: ownID, recordedHere: true, length: "36 min", isCurrent: viewingOwn),
                MeetSidebarRecording(id: plaudID, recordedHere: false, length: "48 min", isCurrent: !viewingOwn)
            ]
            for scheme in [ColorScheme.light, .dark] {
                let sidebarView = MeetNoteSidebar(date: "Nov 10 · 10:00 – 11:00", meeting: MeetMeeting(event: event),
                                                  recordings: recordings, openRecording: { opened.append($0) }, participants: ["Ellen Parker"])
                let shot = try measured(sidebarView, scheme)
                let block = try bounds("sidebar-recording", shot)
                let first = try bounds("sidebar-recording-0", shot)
                let second = try bounds("sidebar-recording-1", shot)
                XCTAssertEqual(block.height, 64, accuracy: 0.01)
                XCTAssertLessThan(first.minY, second.minY, "Own recording must appear above Plaud")
                let (text, png) = try render(sidebarView.environment(\.colorScheme, scheme), "sidebar-dual-\(viewingOwn)-\(scheme)")
                XCTAssertGreaterThan(png.count, 100)
                let ownRange = try XCTUnwrap(text.range(of: "This Mac · 36 min"), text)
                let plaudRange = try XCTUnwrap(text.range(of: "Plaud · 48 min"), text)
                XCTAssertLessThan(ownRange.lowerBound, plaudRange.lowerBound, "Own recording must be shown first: \(text)")
            }
            XCTAssertTrue(opened.isEmpty)
        }
    }
    func testNoteSidebarRecordingRowPressSwitchesBetweenOwnAndPlaudRecordings() async throws {
        struct SidebarRecordingHost: View {
            var model: MeetModel
            var onFrames: ([String: CGRect]) -> Void
            var body: some View {
                Group {
                    if let note = model.selectedNote {
                        NotePageScreen(model: model, note: note).sidebar
                    }
                }
                .padding(16)
                .frame(width: 440, height: 420, alignment: .topLeading)
                .environment(\.meetNativeControls, true)
                .environment(\.meetMeasureToolbarGlyphs, true)
                .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                    GeometryReader { proxy in
                        let _ = { onFrames(anchors.mapValues { proxy[$0] }) }()
                        Color.clear
                    }
                }
            }
        }
        let db = try MeetDatabase(url: nil)
        let event = CalendarEvent(calendarItemExternalID: "s427-sync", calendarID: "work", calendarTitle: "Work",
                                  title: "Weekly Sync", start: now.addingTimeInterval(-7200), end: now.addingTimeInterval(-3600),
                                  attendees: ["Ellen Parker"])
        let meeting = MeetMeeting(event: event)
        let recordingID = UUID()
        let ownID = RecordingNote.id(recordingID)
        try await db.writer.write { raw in
            try MeetDatabase.store(meeting, in: raw, profileColor: .blue)
            try raw.execute(sql: """
                INSERT INTO notes (id, plaudID, title, start, durationSeconds, transcriptStatus, transcript, transcriptSHA256)
                VALUES (?, ?, ?, ?, ?, 'ready', ?, ?)
                """, arguments: [ownID.uuidString, RecordingNote.source(recordingID), "Local Sync",
                                 MeetDatabase.timestamp(event.start), 2160, "Local transcript", MeetDatabase.hash("Local transcript")])
            try MeetDatabase.ensureProfile(ownID, color: .blue, in: raw)
        }
        try await db.link(noteID: ownID, to: event, kind: .manual)
        let plaudRecording = try PlaudRecording(id: "s427-plaud-sidebar", name: "Plaud Sync", start: event.start, duration: 2880)
        let plaudNote = try XCTUnwrap(db.save(recording: plaudRecording, transcript: "Plaud transcript"))
        try await db.link(noteID: plaudNote.id, to: event, kind: .auto)

        let model = MeetModel(source: ImportSource([[]]), database: db,
                              preferences: MemoryFeedPreferences(now.addingTimeInterval(-86_400 * 30)),
                              timeZone: .gmt, now: { self.now })
        await eventually { model.feedItems.map(\.id) == [ownID] }
        model.selectedID = ownID
        XCTAssertEqual(model.selectedNote?.id, ownID)

        var frames: [String: CGRect] = [:]
        let (window, host) = MeetUITestHelpers.makeWindow(
            rootView: SidebarRecordingHost(model: model, onFrames: { frames = $0 }),
            width: 440,
            height: 420
        )
        defer { MeetUITestHelpers.tearDownWindow(window) }
        window.makeKeyAndOrderFront(nil)
        await MeetUITestHelpers.settle(host)

        func click(_ frame: CGRect) async throws {
            let location = NSPoint(x: frame.midX, y: host.bounds.height - frame.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
                ))
                NSApp.sendEvent(event)
            }
            await MeetUITestHelpers.settle(host)
        }

        // Viewing own recording: clicking the current own row stays on own; clicking the Plaud row opens Plaud.
        let ownFrame = try XCTUnwrap(frames["sidebar-recording-0"], "Missing own recording row frame")
        let plaudFrame = try XCTUnwrap(frames["sidebar-recording-1"], "Missing Plaud recording row frame")
        try await click(ownFrame)
        XCTAssertEqual(model.selectedID, ownID)
        try await click(plaudFrame)
        await eventually { model.selectedID == plaudNote.id && model.selectedNote?.id == plaudNote.id }
        await MeetUITestHelpers.settle(host)

        // Now viewing Plaud recording: clicking Plaud stays on Plaud; clicking own row switches back to own.
        let updatedOwnFrame = try XCTUnwrap(frames["sidebar-recording-0"], "Missing own recording row frame on Plaud page")
        let updatedPlaudFrame = try XCTUnwrap(frames["sidebar-recording-1"], "Missing Plaud recording row frame on Plaud page")
        try await click(updatedPlaudFrame)
        XCTAssertEqual(model.selectedID, plaudNote.id)
        try await click(updatedOwnFrame)
        await eventually { model.selectedID == ownID && model.selectedNote?.id == ownID }
    }
    func testChipsGalleryIsGroupedAndModifiedComponentsUseTokens() throws {
        let chips = Set(MeetComponentSamples.chipSamples.map(\.id))
        for id in ["Avatar Stack/2"] {
            XCTAssertTrue(chips.contains(id), id)
        }
        XCTAssertEqual(MeetType.footnote.size, 14)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/MeetKit")
        for path in ["DesignSystem/MeetingComponents.swift", "DesignSystem/Buttons.swift", "DesignSystem/IdentityRows.swift", "DesignSystem/Previews/ComponentGallery.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(path))
                .replacingOccurrences(of: #"//[^\n]*"#, with: "", options: .regularExpression)
            for pattern in [#"\bColor\s*\("#, #"\.font\s*\("#, #"Image\s*\(\s*systemName"#, #"#[0-9a-fA-F]{6}"#,
                            #"\.padding\s*\([^\)]*\b[1-9]\d*(?:\.\d+)?"#, #"(?:width|height|cornerRadius|spacing|lineWidth):\s*-?[1-9]\d*"#] {
                XCTAssertNil(source.range(of: pattern, options: .regularExpression), "\(path): \(pattern)")
            }
        }
        let source = try String(contentsOf: root.appendingPathComponent("DesignSystem/MeetingComponents.swift"))
        let chip = try XCTUnwrap(source.components(separatedBy: "struct MeetMeetingOption: View {").last?.components(separatedBy: "struct MeetOption:").first)
        XCTAssertFalse(chip.contains(".pencil"))
    }
    private struct ChipShot { let frames: [String: CGRect]; let bitmap: NSBitmapImageRep }
    private func bounds(_ id: String, _ shot: ChipShot) throws -> CGRect { try XCTUnwrap(shot.frames[id], id) }
    private func measured<V: View>(_ view: V, _ scheme: ColorScheme) throws -> ChipShot {
        var frames: [String: CGRect] = [:]
        let content = view.frame(maxWidth: .infinity, alignment: .leading).padding(16).frame(width: 732)
            .fixedSize(horizontal: false, vertical: true).background(MeetColor.bgSurface.color)
            .environment(\.meetNativeControls, false).environment(\.meetMeasureToolbarGlyphs, true)
            .environment(\.colorScheme, scheme)
            .overlayPreferenceValue(MeetShellBounds.self) { anchors in
                GeometryReader { proxy in
                    let _ = { frames = anchors.mapValues { proxy[$0] } }()
                    Color.clear
                }
            }
        var image: CGImage?
        try XCTUnwrap(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: content); renderer.scale = 2; image = renderer.cgImage
        }
        let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(image))
        XCTAssertGreaterThan(bitmap.pixelsWide, 0); XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-row-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: directory.appendingPathComponent("\(scheme)-\(UUID().uuidString).png"))
        return ChipShot(frames: frames, bitmap: bitmap)
    }
    private func referenceColor(_ role: MeetColor, _ scheme: ColorScheme) throws -> NSColor {
        let hex = try XCTUnwrap(WonderReference.colors[role.rawValue]?[scheme == .dark ? "dark" : "light"])
        let fill = Color(nsColor: MeetColor.nsColor(hex: hex))
        let renderer = ImageRenderer(content: Rectangle().fill(fill).frame(width: 4, height: 4)); renderer.scale = 2
        return try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
    }
    private func pixel(_ shot: ChipShot, _ point: CGPoint) throws -> NSColor {
        try XCTUnwrap(shot.bitmap.colorAt(x: Int(point.x * 2), y: Int(point.y * 2))?.usingColorSpace(.sRGB))
    }
    private func assertPalettePixel(_ shot: ChipShot, _ point: CGPoint, _ key: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try pixel(shot, point)
        let renderer = ImageRenderer(content: Rectangle().fill(MeetAvatarPalette.color(for: key)).frame(width: 4, height: 4)); renderer.scale = 2
        let expected = try XCTUnwrap(NSBitmapImageRep(cgImage: XCTUnwrap(renderer.cgImage)).colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB))
        for (a, e) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent]) {
            XCTAssertEqual(a, e, accuracy: 2.0 / 255, "palette(\(key)) at \(point)", file: file, line: line)
        }
    }
    private func assertPixel(_ shot: ChipShot, _ point: CGPoint, _ role: MeetColor, _ scheme: ColorScheme, file: StaticString = #filePath, line: UInt = #line) throws {
        let actual = try pixel(shot, point), expected = try referenceColor(role, scheme)
        for (a, e) in zip([actual.redComponent, actual.greenComponent, actual.blueComponent, actual.alphaComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent, expected.alphaComponent]) {
            XCTAssertEqual(a, e, accuracy: 2.0 / 255, "\(role) at \(point)", file: file, line: line)
        }
    }
    private func assertContainsColor(_ shot: ChipShot, _ frame: CGRect, _ role: MeetColor, _ scheme: ColorScheme, file: StaticString = #filePath, line: UInt = #line) throws {
        let expected = try referenceColor(role, scheme)
        var matches = 0
        for y in Int(frame.minY * 2)..<Int(frame.maxY * 2) {
            for x in Int(frame.minX * 2)..<Int(frame.maxX * 2) {
                guard let color = shot.bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if zip([color.redComponent, color.greenComponent, color.blueComponent], [expected.redComponent, expected.greenComponent, expected.blueComponent]).allSatisfy({ abs($0 - $1) <= 2.0 / 255 }) { matches += 1 }
            }
        }
        XCTAssertGreaterThan(matches, 1, "Missing \(role) ink in \(frame)", file: file, line: line)
    }
    private func assertStaticSurface(_ shot: ChipShot, _ frame: CGRect, _ scheme: ColorScheme) throws {
        for point in [CGPoint(x: frame.midX, y: frame.minY + 0.25), .init(x: frame.minX + 2, y: frame.midY), .init(x: frame.maxX - 2, y: frame.midY)] {
            try assertPixel(shot, point, .bgSurface, scheme)
        }
    }
    func eventually(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 { if condition(){return};try? await Task.sleep(for:.milliseconds(5)) };XCTAssertTrue(condition())
    }
    private func nativePickerPixels(_ model: MeetModel, scheme: ColorScheme) throws -> Data {
        let host = NSHostingView(rootView: NotePickerScreen(model: model).environment(\.meetNativeControls, false)
            .environment(\.colorScheme, scheme).frame(width: 400, height: 200, alignment: .top))
        host.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        host.layoutSubtreeIfNeeded()
        // Exclude the search field: the comparison must detect list content, not the changed query.
        let region = CGRect(x: 0, y: 40, width: 400, height: 160)
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: region))
        host.cacheDisplay(in: region, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }
    func render<V:View>(_ view:V,_ name:String) throws -> (String,Data) {
        let host = NSHostingView(rootView: view.environment(\.meetNativeControls, false))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.bounds.width, 0); XCTAssertGreaterThan(host.bounds.height, 0)
        let bitmap = try XCTUnwrap(host.oneXBitmapForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: directory.appendingPathComponent(name + ".png"))
        let renderer = ImageRenderer(content: view.environment(\.meetNativeControls, false)); renderer.scale = 1
        let data = NSMutableData(); let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        renderer.render { size, draw in
            var bounds = CGRect(origin: .zero, size: size)
            let context = CGContext(consumer: consumer, mediaBox: &bounds, nil)!
            context.beginPDFPage(nil); draw(context); context.endPDFPage(); context.closePDF()
        }
        // Inter's tabular colon and dash are encoded as private-use glyphs in PDF text extraction.
        let text = try XCTUnwrap(PDFDocument(data: data as Data)?.string)
            .replacingOccurrences(of: "\u{e092}", with: ":").replacingOccurrences(of: "\u{e089}", with: "–")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (text, png)
    }
}
