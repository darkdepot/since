import AppKit
import SwiftUI
import XCTest
@testable import MeetKit

@MainActor final class RecordingPanelTests: XCTestCase {
    func testReminderShowsCalendarTimeAndKeepsTheActionAndRecordingSuffixReadable() throws {
        let start = calendarDate("2026-12-18T14:00:00Z")
        let event = peopleEvent("Weekly sync", start, participants: [person("reed@example.test")])
        for title in [nil, "Telegram call", String(repeating: "Long meeting ", count: 10)] {
            let plate = MeetingReminderPlate(event: event, timeZone: .gmt, timeFormat: .twentyFourHour,
                                             recordingTitle: title, canRecord: true, record: {}, open: {}, dismiss: {})
            // Inter punctuation is extracted as private-use glyphs by PDFKit.
            let text = try renderedScreenText(plate)
                .replacingOccurrences(of: "\u{e092}", with: ":").replacingOccurrences(of: "\u{e089}", with: "–")
            XCTAssertTrue(text.contains("Weekly sync"), text)
            XCTAssertTrue(text.contains("14:00 – 14:30"), text)
            if let title {
                XCTAssertTrue(text.contains("Stop and record"), text)
                XCTAssertTrue(text.contains("is recording"), text)
                if title == "Telegram call" { XCTAssertTrue(text.contains(title), text) }
            } else {
                XCTAssertTrue(text.contains("Record"), text)
                XCTAssertFalse(text.contains("is recording"), text)
            }
        }
    }

    /// Snapshots of both plates as the panel shows them: the plate stays light under a dark system theme.
    func testMeetingAndCallPlatesWithACrossLookTheSameInLightAndDarkThemes() throws {
        _ = NSApplication.shared
        let event = peopleEvent("Weekly sync", calendarDate("2026-12-18T14:00:00Z"), participants: [person("reed@example.test")])
        let controller = MeetingRecording(database: try MeetDatabase(url: nil), settings: RecordingSettings(
            root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            preferences: RecordingPreferences(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            models: SpeechModels(inspect: { [] }, prepare: { _ in })))
        var dismissed: [String] = []
        let plates: [(String, RecordingPlate)] = [
            ("meeting", RecordingPlate(id: "meeting") {
                MeetingReminderPlate(event: event, timeZone: .gmt, timeFormat: .twentyFourHour, recordingTitle: nil,
                                     canRecord: true, record: {}, open: {}, dismiss: { dismissed.append("meeting") })
            }),
            ("call", RecordingPlate(id: "call") {
                CallPlate(controller: controller, title: "Discord call", calendarID: nil,
                          action: .hint(record: {}, dismiss: { dismissed.append("call") }))
            })
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recording-panel-plates", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let screen = NSRect(x: -8000, y: -8000, width: 800, height: 600)
        for (name, plate) in plates {
            var shots: [Data] = []
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let panel = RecordingPanel()
                defer { panel.orderOut(nil) }
                panel.appearance = NSAppearance(named: appearance)
                panel.layout(capsule: nil, plates: [plate], in: screen)
                panel.orderFrontRegardless()
                XCTAssertEqual(panel.frame.size, NSSize(width: 360, height: 64), name)
                let host = try XCTUnwrap(panel.contentView)
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let theme = appearance == .aqua ? "light" : "dark"
                try png.write(to: folder.appendingPathComponent("\(name)-\(theme).png"))
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "\(name)-\(theme)"
                attachment.lifetime = .keepAlways
                add(attachment)
                shots.append(bitmap.tiffRepresentation ?? Data())
                // The white surface and the dark capsule with its cross.
                XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 40, y: 4)?.usingColorSpace(.sRGB)).brightnessComponent, 1, accuracy: 0.02)
                let cross = try XCTUnwrap(bitmap.colorAt(x: Int(333 * bitmap.size.width / 360) , y: bitmap.pixelsHigh / 2))
                XCTAssertLessThan(try XCTUnwrap(cross.usingColorSpace(.sRGB)).brightnessComponent, 0.6, name)
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 333, y: 32),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                panel.sendEvent(event)
                panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 333, y: 32),
                    modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1)))
            }
            XCTAssertEqual(shots[0], shots[1], "\(name) must not follow the dark system theme")
        }
        XCTAssertEqual(dismissed, ["meeting", "meeting", "call", "call"])
    }

    func testOnlyVisibleForegroundWindowOwnsTheIndicator() {
        for (visible, active, expected) in [
            (true, true, RecordingIndicator.window),
            (true, false, .capsule),
            (false, true, .capsule),
            (false, false, .capsule)
        ] {
            XCTAssertEqual(RecordingIndicator(recording: true, windowVisible: visible, appActive: active), expected)
            XCTAssertEqual(RecordingIndicator(recording: false, windowVisible: visible, appActive: active), .none)
        }
    }

    func testPanelNeverBecomesKeyAndCanJoinFullScreenApps() {
        _ = NSApplication.shared
        let panel = RecordingPanel()
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.canHide)
        XCTAssertTrue(panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]))
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertFalse(panel.isVisible)
    }

    func testAddingPlatesLeavesCapsuleAnchoredBelowMenuBar() {
        let screen = NSRect(x: -640, y: 100, width: 640, height: 216)
        let panel = RecordingPanel()
        let capsule = RecordingCapsule(progress: .init(), pause: {}, stop: {}, notes: {})
        let plates = [RecordingPlate(id: "one") { Color.clear.frame(width: 400, height: 84) },
                      RecordingPlate(id: "two") { Color.clear.frame(width: 360, height: 64) }]
        panel.layout(capsule: AnyView(capsule), plates: [], in: screen)
        XCTAssertEqual(panel.frame, NSRect(x: -46, y: 158, width: 42, height: 146))
        panel.layout(capsule: AnyView(capsule), plates: plates, in: screen)
        XCTAssertEqual(panel.frame, NSRect(x: -454, y: 152, width: 450, height: 156))
        let host = panel.contentView
        panel.layout(capsule: nil, plates: plates, in: screen)
        XCTAssertTrue(host === panel.contentView)
        XCTAssertEqual(panel.frame, NSRect(x: -410, y: 152, width: 400, height: 156))
    }
}
